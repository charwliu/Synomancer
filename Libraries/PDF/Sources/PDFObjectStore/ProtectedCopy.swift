import Foundation
import Security

extension PDFProtection {
    package enum Mode { case certificate, authenticatedPassword, embeddedPassword, embeddedCertificate }

    package static func specialMode(_ data: Data) -> Mode? {
        // CGPDF can report Adobe.PubSec as unencrypted. Use the effective
        // trailer, including escaped names and previous revisions.
        guard let index = try? PDFObjectStore(data, permissionsOnly: true) else {
            return data.range(of: Data("/Adobe.PubSec".utf8)) == nil ? nil : .certificate
        }
        guard let encryption = index.trailer["Encrypt"] else { return nil }
        guard let fields = try? index.dictionary(encryption) else { return .certificate }
        let certificate = fields["Filter"]?.name == "Adobe.PubSec"
        if !certificate && (index.trailer["AuthCode"] != nil || fields["KDFSalt"] != nil ||
            (fields["R"]?.integer == 6 && (fields["P"]?.integer ?? 0) & 4096 == 0)) {
            return .authenticatedPassword
        }
        if (try? PDFCryptFilters.attachmentFilter(fields)) != nil {
            return certificate ? .embeddedCertificate : .embeddedPassword
        }
        return certificate ? .certificate : nil
    }

    package static func preview(_ data: Data) throws -> Data {
        let store = try PDFObjectStore(data, permissionsOnly: true)
        return try ProtectedCopy(store: store, protection: store.prepare(recipient: nil)).write()
    }

    package static func open(_ data: Data, credentials: [(SecCertificate, SecKey)]) throws -> (Self, Data) {
        let store = try PDFObjectStore(data, permissionsOnly: true)
        guard (1...16).contains(credentials.count) else { throw PDFObjectError.limit }
        let security = try store.prepare(recipient: credentials.map { try PDFRecipient(certificate: $0, privateKey: $1) })
        return try security.session(store)
    }

    private func session(_ store: PDFObjectStore) throws -> (Self, Data) {
        let clear = try ProtectedCopy(store: store, protection: self).write()
        _ = try PDFObjectStore(clear)
        if readOnly {
            // Bind all page, copy and print APIs to the recipient's permissions.
            // Keep the original ciphertext as the sole exportable revision.
            let view = try Self(userBytes: Data(), ownerBytes: Self.random(32), permissions: (permissions & ~3) | 4096)
            return (self, try view.seal(clear))
        }
        if let recipient, recipient.legacy {
            return (try Self(recipient: recipient.upgraded()), clear)
        }
        return (self, clear)
    }

    /// Always rewrite the reachable graph. An incremental trailer would leave
    /// previous plaintext revisions and deleted objects in the exported file.
    package func seal(_ data: Data) throws -> Data {
        try ProtectedCopy(store: PDFObjectStore(data), protection: self).write()
    }

    package static func openForEditing(_ data: Data, ownerPassword: PDFCredential) throws -> (PDFProtection, Data) {
        let index = try PDFObjectStore(data, permissionsOnly: true)
        let handler: PDFProtection
        do {
            handler = try index.authenticate(ownerPassword: ownerPassword)
        } catch {
            guard let encoded = ownerPassword.pdfDocEncoding(for: data),
                  try PDFCryptFilters.attachmentFilter(index.encryptionFields()) != nil else { throw error }
            handler = try index.authenticate(ownerPassword: encoded)
        }
        return try handler.session(index)
    }
}

private final class ProtectedCopy {
    private let store: PDFObjectStore
    private let protection: PDFProtection
    private var opening: Bool { store.opening != nil }
    private var ids = [PDFObjectReference: Int]()
    private var pending = [PDFObjectReference]()
    private var outputRef = PDFObjectReference(number: 0, generation: 0)
    private var remaining = 8_000_000

    init(store: PDFObjectStore, protection: PDFProtection) {
        self.store = store
        self.protection = protection
    }

    private func reference(_ ref: PDFObjectReference) throws -> Int {
        if let id = ids[ref] { return id }
        guard pending.count < 2_000_000 else { throw PDFObjectError.limit }
        pending.append(ref)
        ids[ref] = pending.count
        return pending.count
    }

    private func encode(_ item: PDFValue, at ref: PDFObjectReference, to out: inout Data, streamLength: Int? = nil) throws {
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
            guard fields["ByteRange"] == nil, fields["Type"]?.name != "Sig",
                  fields["Type"]?.name != "XRef", fields["Type"]?.name != "ObjStm"
            else { throw PDFObjectError.unsupported }
            out.append(contentsOf: [60, 60])
            for (name, value) in fields {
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

    func write() throws -> Data {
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

        while offsets.count < pending.count {
            let ref = pending[offsets.count]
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
                    if type == "EmbeddedFile", let name = protection.attachmentName {
                        try store.insertCrypt(name, fields: &fields)
                    }
                    result = try protection.encrypt(bytes, at: outputRef, stream: true, type: type)
                } else if store.opening?.preview == true && type == "EmbeddedFile" {
                    // No attachment data or filter parameters in the page preview.
                    fields = fields.filter { ["Type", "Length"].contains($0.key) }
                    result = Data()
                } else {
                    result = try store.openStream(bytes, at: ref, fields: &fields)
                }
                item = PDFValue(bytes: item.bytes, range: item.range, kind: .dictionary(fields))
                return result
            }
            guard (payload?.count ?? 0) <= 64 << 20 else { throw PDFObjectError.limit }
            beginObject()
            try encode(item, at: ref, to: &output, streamLength: payload?.count)
            if let payload {
                guard payload.count <= (1 << 30) - output.count else { throw PDFObjectError.limit }
                output.append(Data("\nstream\n".utf8))
                output.append(payload)
                output.append(Data("\nendstream".utf8))
            }
            output.append(Data("\nendobj\n".utf8))
        }
        if !opening {
            beginObject()
            trailer["Encrypt"] = Data("\(offsets.count) 0 R".utf8)
            output.append(try protection.dictionary())
            output.append(Data("\nendobj\n".utf8))
        }
        var id = Data([91])
        let original = try store.trailer["ID"]?.array?.first?.stringBytes()
        id.appendHexString(try original ?? PDFProtection.random(16))
        id.appendHexString(try PDFProtection.random(16))
        id.append(93)
        trailer["ID"] = id
        let start = output.count, size = offsets.count + 1
        output.append(Data("xref\n0 \(size)\n0000000000 65535 f \n".utf8))
        for (index, offset) in offsets.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            output.append(Data(String(format: "%010d 00000 n \n", offset).utf8))
        }
        trailer["Size"] = Data(String(size).utf8)
        if !opening, protection.mac != nil { trailer["AuthCode"] = PDFMAC.placeholder }
        output.append(Data("trailer\n".utf8))
        output.append(try PDFObjectStore.encode([:], replacing: trailer))
        output.append(Data("\nstartxref\n\(start)\n%%EOF\n".utf8))
        guard output.count <= 1 << 30 else { throw PDFObjectError.limit }
        if !opening { try protection.mac?.sign(&output, trailer: start) }
        return output
    }
}
