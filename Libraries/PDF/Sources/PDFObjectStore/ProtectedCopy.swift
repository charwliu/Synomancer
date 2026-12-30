import Foundation
import Security

extension PDFProtection {
    package enum Mode { case certificate, standardPassword, packedPassword, authenticatedPassword, embeddedPassword, embeddedCertificate }

    package static func specialMode(_ data: Data) -> Mode? {
        // CGPDF can report Adobe.PubSec as unencrypted. Use the effective
        // trailer, including escaped names and previous revisions.
        guard let index = try? PDFObjectStore(data, permissionsOnly: true) else {
            // A damaged authenticated document must never reach a reader
            // that could expose its contents without checking the MAC.
            if data.range(of: Data("/Adobe.PubSec".utf8)) != nil ||
                data.range(of: Data("/Synomancer.SM4".utf8)) != nil { return .certificate }
            if data.range(of: Data("/AuthCode".utf8)) != nil || data.range(of: Data("/KDFSalt".utf8)) != nil {
                return .authenticatedPassword
            }
            return nil
        }
        guard let encryption = index.trailer["Encrypt"] else {
            return index.trailer["AuthCode"] == nil ? nil : .authenticatedPassword
        }
        guard let fields = try? index.dictionary(encryption) else { return .certificate }
        if fields["Filter"]?.name == "Synomancer.SM4" { return .certificate }
        let certificate = fields["Filter"]?.name == "Adobe.PubSec"
        if !certificate && (index.trailer["AuthCode"] != nil || fields["KDFSalt"] != nil ||
            (fields["R"]?.integer == 6 && (fields["P"]?.integer ?? 0) & 4096 == 0)) {
            return .authenticatedPassword
        }
        if (try? PDFCryptFilters.attachmentFilter(fields)) != nil {
            return certificate ? .embeddedCertificate : .embeddedPassword
        }
        // CGPDF probes the page tree before authentication. If the catalog
        // or Pages lives in an encrypted ObjStm it has no default filter yet.
        if fields["Filter"]?.name == "Standard", let root = index.trailer["Root"],
           let revision = fields["R"]?.integer, (2...6).contains(revision) {
            if let ref = root.reference, index.isPacked(ref) { return .packedPassword }
            if let pages = try? index.dictionary(root)["Pages"]?.reference, index.isPacked(pages) {
                return .packedPassword
            }
        }
        if fields["Filter"]?.name == "Standard" { return .standardPassword }
        return certificate ? .certificate : nil
    }

    package static func preview(_ data: Data) throws -> Data {
        let store = try PDFObjectStore(data, permissionsOnly: true)
        return try ProtectedCopy(store: store, protection: store.prepare(recipient: nil)).write()
    }

    package static func open(_ data: Data, credentials: [PDFRecipient]) throws -> (Self, Data) {
        let store = try PDFObjectStore(data, permissionsOnly: true)
        guard (1...16).contains(credentials.count) else { throw PDFObjectError.limit }
        let security = try store.prepare(recipient: credentials)
        return try security.session(store)
    }

    private func session(_ store: PDFObjectStore) throws -> (Self, Data) {
        if mac != nil, store.trailer["AuthCode"]?.dictionary?["MACLocation"]?.name == "AttachedToSig" {
            // The MAC and signature were verified over the original bytes.
            // Only expose a read-only rendering view. Export the original file.
            let preview = signedPreview()
            let clear = try ProtectedCopy(store: store, protection: preview).write()
            let view = try Self(userBytes: Data(), ownerBytes: Self.random(32), permissions: (permissions & ~3) | 4096)
            let index = try PDFObjectStore(clear, permissionsOnly: true)
            return (preview, try ProtectedCopy(store: index, protection: view).write())
        }
        let copy = ProtectedCopy(store: store, protection: self)
        let clear = try copy.write()
        let clearIndex = try PDFObjectStore(clear)
        if readOnly {
            // Bind all page, copy and print APIs to the recipient's permissions.
            // Keep the original ciphertext as the sole exportable revision.
            let view = try Self(userBytes: Data(), ownerBytes: Self.random(32), permissions: (permissions & ~3) | 4096)
            // This is a transient rendering of the same revision. Host print
            // permissions are matched against both identifiers, not just ID[0].
            let ids = store.trailer["ID"]?.array
            let revision = ids?.count == 2 ? try? ids?[1].stringBytes() : nil
            return (self, try ProtectedCopy(store: clearIndex, protection: view).write(revision: revision))
        }
        if let recipient, recipient.legacy {
            return (try Self(recipient: recipient.upgraded()), clear)
        }
        var result = self
        result.selectors = copy.selectors
        return (result, clear)
    }

    /// Always rewrite the reachable graph. An incremental trailer would leave
    /// previous plaintext revisions and deleted objects in the exported file.
    package func seal(_ data: Data) throws -> Data {
        try ProtectedCopy(store: PDFObjectStore(data), protection: self).write()
    }

    package static func session(for index: PDFObjectStore) throws -> (PDFProtection, Data) {
        guard let handler = index.opening?.output else { throw PDFObjectError.protectedDocument }
        return try handler.session(index)
    }

    package static func openForEditing(_ data: Data, ownerPassword: PDFCredential) throws -> (PDFProtection, Data) {
        try session(for: PDFObjectStore.authenticatedIndex(data, credential: ownerPassword))
    }
}

private final class ProtectedCopy {
    private let store: PDFObjectStore
    private let protection: PDFProtection
    private var opening: Bool { store.opening != nil }
    private var ids = [PDFObjectReference: Int]()
    private var pending = [PDFObjectReference]()
    private var outputRef = PDFObjectReference(number: 0, generation: 0)
    // A session-local token travels with the clear stream through object
    // renumbering. Never accept a selector name from an editable dictionary.
    private static let marker = "PDFCoreCryptSelector"
    private(set) var selectors = [String: String]()
    private var reserved: Int { protection.signer == nil ? 0 : 2 }
    private var remaining = 8_000_000

    init(store: PDFObjectStore, protection: PDFProtection) {
        self.store = store
        self.protection = protection
    }

    private func reference(_ ref: PDFObjectReference) throws -> Int {
        if let id = ids[ref] { return id }
        guard pending.count < 2_000_000 else { throw PDFObjectError.limit }
        pending.append(ref)
        ids[ref] = pending.count + reserved
        return pending.count + reserved
    }

    private func encode(_ item: PDFValue, at ref: PDFObjectReference, to out: inout Data, streamLength: Int? = nil, top: Bool = false) throws {
        remaining -= 1
        guard remaining >= 0 else { throw PDFObjectError.limit }
        if remaining.isMultiple(of: 512) { try Task.checkCancellation() }
        switch item.kind {
        case .reference(let ref):
            out.append(Data("\(try reference(ref)) 0 R".utf8))
        case .array(let items):
            out.append(91)
            for value in items {
                try encode(value, at: ref, to: &out)
                out.append(32)
            }
            out.append(93)
        case .dictionary(let fields):
            if top, opening, protection.mac != nil, protection.readOnly,
               store.trailer["AuthCode"]?.dictionary?["SigObjRef"]?.reference == ref {
                out.append(Data("null".utf8))
                return
            }
            guard fields["ByteRange"] == nil, fields["Type"]?.name != "Sig",
                  fields["Type"]?.name != "XRef", fields["Type"]?.name != "ObjStm"
            else { throw PDFObjectError.unsupported }
            out.append(contentsOf: [60, 60])
            let first = top && reserved != 0 && ref == store.pages.first
            if top, reserved != 0, ref == store.catalogReference {
                if let form = fields["AcroForm"] {
                    let original = try store.dictionary(form)
                    guard original.keys.allSatisfy({ $0 == "Fields" }),
                          try original.isEmpty || original["Fields"].map(store.resolve)?.array?.isEmpty == true
                    else { throw PDFObjectError.unsupported }
                }
                out.append(Data(" /AcroForm << /Fields [2 0 R] /SigFlags 3 >>".utf8))
            }
            if first {
                out.append(Data(" /Annots [2 0 R ".utf8))
                if let value = fields["Annots"] {
                    guard let entries = try store.resolve(value).array else { throw PDFObjectError.invalid }
                    for entry in entries {
                        try encode(entry, at: ref, to: &out)
                        out.append(32)
                    }
                }
                out.append(93)
            }
            for (name, value) in fields {
                if first && name == "Annots" { continue }
                if top && reserved != 0 && ref == store.catalogReference && name == "AcroForm" { continue }
                out.append(32)
                PDFObjectStore.appendName(name, to: &out)
                out.append(32)
                if name == "Length", let streamLength {
                    out.append(Data(String(streamLength).utf8))
                } else {
                    try encode(value, at: ref, to: &out)
                }
            }
            out.append(contentsOf: [32, 62, 62])
        case .scalar where item.bytes[item.range.lowerBound] == 40 || item.bytes[item.range.lowerBound] == 60:
            // Encrypted strings are hexadecimal, with an IV and up to a
            // block of padding. Keep the same decoded limit on both passes.
            let value = try item.stringBytes(limit: 2 * (65536 + 32) + 2)
            let transformed: Data
            if let handler = store.opening {
                // A packed value already passed through its container's cipher.
                transformed = store.isPacked(ref) ? value : try handler.decrypt(value, at: ref, method: handler.filters.strings)
            } else {
                transformed = try protection.encrypt(value, at: outputRef)
            }
            guard (opening ? transformed : value).count <= 65536 else { throw PDFObjectError.limit }
            out.appendHexString(transformed)
        default:
            out.append(item.raw)
        }
        guard out.count <= 1 << 30 else { throw PDFObjectError.limit }
    }

    func write(revision: Data? = nil) throws -> Data {
        guard let root = store.catalogReference else { throw PDFObjectError.invalid }
        var trailer = ["Root": Data("\(try reference(root)) 0 R".utf8)]
        if let info = store.trailer["Info"]?.reference {
            trailer["Info"] = Data("\(try reference(info)) 0 R".utf8)
        }
        var output = Data("%PDF-2.0\n%".utf8)
        output.append(contentsOf: [226, 227, 207, 211, 10])
        var offsets = [Int]()
        func beginObject() {
            offsets.append(output.count)
            output.append(Data("\(offsets.count) 0 obj\n".utf8))
        }

        var range = 0..<0, gap = 0..<0
        if reserved != 0 {
            guard let page = store.pages.first, protection.signatureOnly || protection.mac != nil
            else { throw PDFObjectError.invalid }
            beginObject()
            output.append(Data("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [".utf8))
            range = output.count..<(output.count + SignedMAC.slot.count)
            output.append(SignedMAC.slot)
            output.append(Data("] /Contents ".utf8))
            gap = output.count..<(output.count + SignedMAC.capacity * 2 + 2)
            output.appendHexString(Data(count: SignedMAC.capacity))
            output.append(Data(" >>\nendobj\n".utf8))
            beginObject()
            let name = try protection.encrypt(Data("Signature1".utf8), at: .init(number: 2, generation: 0))
            output.append(Data("<< /Type /Annot /Subtype /Widget /FT /Sig /F 132 /Rect [0 0 0 0] /T ".utf8))
            output.appendHexString(name)
            output.append(Data(" /V 1 0 R /P \(try reference(page)) 0 R >>\nendobj\n".utf8))
            if protection.mac != nil {
                trailer["AuthCode"] = Data("<< /MACLocation /AttachedToSig /SigObjRef 1 0 R >>".utf8)
            }
        }
        while offsets.count - reserved < pending.count {
            let ref = pending[offsets.count - reserved]
            outputRef = PDFObjectReference(number: offsets.count + 1, generation: 0)
            var item = try store.object(ref)
            let stream = try store.encodedStream(ref, value: item)
            if !opening, stream != nil, let filter = item.dictionary?["Filter"] {
                let resolved = try store.resolve(filter)
                for f in resolved.array ?? [resolved] {
                    guard let name = try store.resolve(f).name, name != "Crypt" else { throw PDFObjectError.unsupported }
                }
            }
            let payload = try stream.map { bytes in
                guard var fields = item.dictionary else { throw PDFObjectError.invalid }
                let type = try fields["Type"].map(store.resolve)?.name
                let result: Data
                if !opening {
                    var selected: String?
                    if !protection.selectors.isEmpty, let marker = fields.removeValue(forKey: Self.marker) {
                        guard let id = marker.name, let name = protection.selectors[id] else { throw PDFObjectError.invalid }
                        selectors[id] = name
                        selected = name
                    }
                    if let name = selected ?? (type == "EmbeddedFile" ? protection.attachmentName : nil) {
                        try store.insertCrypt(name, fields: &fields)
                    }
                    result = try protection.encrypt(bytes, at: outputRef, stream: true, type: type, explicit: selected)
                } else if store.opening?.preview == true && type == "EmbeddedFile" {
                    // No attachment data or filter parameters in the page preview.
                    fields = fields.filter { ["Type", "Length"].contains($0.key) }
                    result = Data()
                } else {
                    var selected: String?
                    result = try store.openStream(bytes, at: ref, fields: &fields) { selected = $0 }
                    if let selected, !protection.readOnly, !protection.attachmentsOnly {
                        guard fields[Self.marker] == nil else { throw PDFObjectError.invalid }
                        let id = UUID().uuidString
                        selectors[id] = selected
                        var parser = PDFScanner(bytes: Data("/\(id)".utf8))
                        fields[Self.marker] = try parser.value()
                    }
                }
                item = PDFValue(bytes: item.bytes, range: item.range, kind: .dictionary(fields))
                return result
            }
            guard (payload?.count ?? 0) <= 64 << 20 else { throw PDFObjectError.limit }
            beginObject()
            try encode(item, at: ref, to: &output, streamLength: payload?.count, top: true)
            if let payload {
                guard payload.count <= (1 << 30) - output.count else { throw PDFObjectError.limit }
                output.append(Data("\nstream\n".utf8))
                output.append(payload)
                output.append(Data("\nendstream".utf8))
            }
            output.append(Data("\nendobj\n".utf8))
        }
        if !opening {
            guard selectors == protection.selectors else { throw PDFObjectError.unsupported }
            if !protection.signatureOnly {
                beginObject()
                trailer["Encrypt"] = Data("\(offsets.count) 0 R".utf8)
                output.append(try protection.dictionary())
                output.append(Data("\nendobj\n".utf8))
            }
        }
        var id = Data([91])
        let original = try store.trailer["ID"]?.array?.first?.stringBytes()
        id.appendHexString(try original ?? PDFProtection.random(16))
        id.appendHexString(try revision ?? PDFProtection.random(16))
        id.append(93)
        trailer["ID"] = id
        let start = output.count, size = offsets.count + 1
        output.append(Data("xref\n0 \(size)\n0000000000 65535 f \n".utf8))
        for (index, offset) in offsets.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            output.append(Data(String(format: "%010d 00000 n \n", offset).utf8))
        }
        trailer["Size"] = Data(String(size).utf8)
        if !opening, reserved == 0, protection.mac != nil { trailer["AuthCode"] = PDFMAC.placeholder }
        output.append(Data("trailer\n".utf8))
        output.append(try PDFObjectStore.encode([:], replacing: trailer))
        output.append(Data("\nstartxref\n\(start)\n%%EOF\n".utf8))
        guard output.count <= 1 << 30 else { throw PDFObjectError.limit }
        if let signer = protection.signer {
            try SignedMAC.sign(&output, range: range, gap: gap, identity: signer, mac: protection.mac)
        } else if !opening {
            try protection.mac?.sign(&output, trailer: start)
        }
        return output
    }
}
