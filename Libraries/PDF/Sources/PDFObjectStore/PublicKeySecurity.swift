import CryptoKit
import Foundation
import Security

/// Keep selectors as well as cipher names. Two AESV3 filters can have
/// different file keys even if the same identity opens both.
struct PublicKeySecurity {
    private(set) var dictionary: Data
    let permissions: Int32
    let metadata: Bool
    private var keys: [String: Data]
    private let strings: String
    private let streams: String
    private let files: String
    let legacy: Bool
    let sm4: Bool
    private struct Material {
        let seed: Data
        let entries: [Data]
        let secret: Data?
    }
    private var materials = [String: Material]()
    var names: [String] { keys.keys.sorted() }
    var key: Data { keys[streams] ?? Data() }
    var single: Bool { keys.count == 1 && strings == streams && files == streams }

    init(_ fields: PDFDictionary, filters: PDFCryptFilters, recipients: [PDFRecipient]) throws {
        sm4 = fields["Filter"]?.name == "Synomancer.SM4"
        guard sm4 || fields["Filter"]?.name == "Adobe.PubSec", let version = fields["V"]?.integer,
              let sub = fields["SubFilter"]?.name, (1...16).contains(recipients.count)
        else { throw PDFObjectError.unsupported }
        func direct(_ item: PDFValue) -> Bool {
            switch item.kind {
            case .reference: return false
            case .array(let values): return values.allSatisfy(direct)
            case .dictionary(let d): return d.values.allSatisfy(direct)
            default: return true
            }
        }
        guard fields.values.allSatisfy(direct) else { throw PDFObjectError.unsupported }
        metadata = filters.metadata
        legacy = version < 4
        let specs: [String: PDFDictionary]
        if sm4 {
            guard version == 5, fields["Length"]?.integer == 128, fields["KDFSalt"] != nil,
                  metadata, filters.attachmentName == nil, fields["CF"]?.dictionary?.count == 1,
                  filters.strings == .sm4, fields["StmF"]?.name == fields["StrF"]?.name, fields["EFF"] == nil
            else { throw PDFObjectError.unsupported }
        }
        if legacy {
            guard ["adbe.pkcs7.s3", "adbe.pkcs7.s4"].contains(sub), [1, 2].contains(version)
            else { throw PDFObjectError.unsupported }
            strings = "Default"
            streams = "Default"
            files = "Default"
            specs = ["Default": fields]
        } else {
            guard sub == (sm4 ? "Synomancer.GM1" : "adbe.pkcs7.s5"), fields["Recipients"] == nil,
                  let cf = fields["CF"]?.dictionary, (1...32).contains(cf.count),
                  let str = fields["StrF"]?.name, let stm = fields["StmF"]?.name
            else { throw PDFObjectError.unsupported }
            strings = str
            streams = stm
            files = fields["EFF"]?.name ?? stm
            specs = cf.compactMapValues(\.dictionary)
            guard (filters.attachmentName != nil || (str != "Identity" && stm != "Identity" && files != "Identity")),
                  Set([str, stm, files]).subtracting(["Identity"]).isSubset(of: Set(specs.keys)), cf.count == specs.count
            else { throw PDFObjectError.unsupported }
        }
        var unlocked = [String: Data]()
        var rights = UInt32.max
        var budget = 8 << 20
        for (name, spec) in specs {
            let isDefault = name == strings || name == streams
            guard legacy || spec["CFM"]?.name == (sm4 ? "Synomancer.SM4GCM" : version == 5 ? "AESV3" : "AESV2"),
                  let list = spec["Recipients"] else { throw PDFObjectError.unsupported }
            let entries = list.array ?? [list]
            guard (1...128).contains(entries.count) else { throw PDFObjectError.limit }
            guard isDefault || entries.count == 1 else { throw PDFObjectError.unsupported }
            var original = [Data]()
            var secret: Data?
            var material = Data()
            var grant: Data?
            for entry in entries {
                try Task.checkCancellation()
                let bytes = try entry.stringBytes(limit: 2 << 20)
                budget -= bytes.count
                guard budget >= 0 else { throw PDFObjectError.limit }
                for identity in recipients {
                    if sm4 {
                        if let value = try GMEnvelope.open(bytes, with: identity) {
                            guard grant == nil || grant == value else { throw PDFObjectError.unsupported }
                            grant = value
                        }
                    } else if let value = try identity.open(bytes) {
                        guard grant == nil || grant == value.grant else { throw PDFObjectError.unsupported }
                        grant = value.grant
                        if !isDefault { secret = value.secret }
                    }
                }
                material.append(bytes)
                original.append(bytes)
            }
            guard let grant, grant.count == (isDefault ? 24 : 20) else { throw PDFObjectError.protectedDocument }
            if isDefault {
                rights &= grant.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            }
            materials[name] = Material(seed: grant.prefix(20), entries: original, secret: secret)
            material.insert(contentsOf: grant.prefix(20), at: 0)
            if !metadata && name == streams { material.append(contentsOf: [255, 255, 255, 255]) }
            if version == 5 {
                unlocked[name] = Data(SHA256.hash(data: material))
            } else {
                let bits = legacy ? fields["Length"]?.integer ?? 40 : 128
                guard (40...128).contains(bits), bits % 8 == 0, version != 1 || bits == 40
                else { throw PDFObjectError.invalid }
                unlocked[name] = Data(Insecure.SHA1.hash(data: material).prefix(bits / 8))
            }
        }
        guard !sm4 || rights & 4096 == 0 else { throw PDFObjectError.invalid }
        guard rights & 4096 != 0 || fields["KDFSalt"] != nil else { throw PDFObjectError.protectedDocument }
        permissions = Int32(bitPattern: rights)
        keys = unlocked
        dictionary = try PDFObjectStore.encode(fields, replacing: [:])
    }

    func objectKey(_ ref: PDFObjectReference, stream: Bool, type: String?, explicit: String? = nil) throws -> Data {
        let name = stream ? (type == "EmbeddedFile" ? files : streams) : strings
        // Never move a payload to a different recipient set on rewrite.
        guard let key = keys[explicit ?? name] else { throw PDFObjectError.unsupported }
        if key.count == 32 { return key }
        return try LegacySecurity.objectKey(key, at: ref, aes: !legacy)
    }

    func changing(_ changes: [String: [(SecCertificate, Int32)]], append: Bool, mac: Bool) throws -> Self {
        guard !legacy, !changes.isEmpty, Set(changes.keys).isSubset(of: keys.keys) else {
            throw PDFObjectError.unsupported
        }
        var parser = PDFScanner(bytes: dictionary)
        guard let fields = try parser.value().dictionary, let filters = fields["CF"]?.dictionary else {
            throw PDFObjectError.invalid
        }
        var result = self
        var patches = [String: Data]()
        var budget = 8 << 20
        for (name, old) in materials {
            try Task.checkCancellation()
            guard let list = changes[name] else {
                for entry in old.entries { budget -= entry.count }
                continue
            }
            let isDefault = name == strings || name == streams
            guard let spec = filters[name]?.dictionary, (1...128).contains(list.count),
                  !isDefault || append || list.contains(where: { $0.1 & 0xf3e == 0xf3e }),
                  isDefault || list.allSatisfy({ $0.1 == -1 }) else { throw PDFObjectError.invalid }
            let seed = try append ? old.seed : PDFProtection.random(20)
            var entries = append ? old.entries : []
            var ids = Set<Data>()
            for (cert, flags) in list {
                try Task.checkCancellation()
                let id = try DER.identifier(cert)
                guard ids.insert(id).inserted, !entries.contains(where: { $0.range(of: id) != nil })
                else { throw PDFObjectError.invalid }
                if isDefault {
                    var rights = (mac ? flags & ~4096 : flags).bigEndian
                    let grant = withUnsafeBytes(of: &rights) { seed + Data($0) }
                    entries.append(try sm4 ? GMEnvelope.seal(grant, for: [cert]) : DER.envelope(grant, for: [cert]))
                }
            }
            if !isDefault {
                let previous = append ? old.secret.map { (old.entries[0], $0) } : nil
                guard !append || previous != nil else { throw PDFObjectError.invalid }
                entries = [try DER.envelope(seed, for: list.map { $0.0 }, retaining: previous)]
            }
            guard entries.count <= 128 else { throw PDFObjectError.limit }
            var recipients = Data()
            var material = seed
            for entry in entries {
                budget -= entry.count
                guard budget >= 0, entry.count <= 1 << 20 else { throw PDFObjectError.limit }
                recipients.appendHexString(entry)
                material.append(entry)
            }
            if isDefault { recipients = Data([91]) + recipients + Data([93]) }
            patches[name] = try PDFObjectStore.encode(spec, replacing: ["Recipients": recipients])
            if !metadata && name == streams { material.append(contentsOf: [255, 255, 255, 255]) }
            result.keys[name] = keys[name]?.count == 32 ? Data(SHA256.hash(data: material))
                : Data(Insecure.SHA1.hash(data: material).prefix(16))
        }
        guard budget >= 0 else { throw PDFObjectError.limit }
        let cf = try PDFObjectStore.encode(filters, replacing: patches)
        result.dictionary = try PDFObjectStore.encode(fields, replacing: ["CF": cf])
        // This transient policy is used for one export only.
        result.materials.removeAll()
        return result
    }

    func upgraded() throws -> Self {
        guard legacy, let material = materials[streams] else { throw PDFObjectError.invalid }
        return try Self(seed: material.seed, entries: material.entries, permissions: permissions, salt: nil)
    }

    private init(seed: Data, entries: [Data], permissions: Int32, salt: Data?, sm4: Bool = false) throws {
        self.sm4 = sm4
        guard (1...128).contains(entries.count) else { throw PDFObjectError.limit }
        var material = seed
        let handler = sm4 ? "/Synomancer.SM4 /SubFilter /Synomancer.GM1" : "/Adobe.PubSec /SubFilter /adbe.pkcs7.s5"
        let method = sm4 ? "Synomancer.SM4GCM" : "AESV3"
        let bits = sm4 ? 128 : 256
        var bytes = Data("<< /Filter \(handler) /V 5 /Length \(bits)".utf8)
        if let salt {
            bytes.append(Data(" /KDFSalt ".utf8))
            bytes.appendHexString(salt)
        }
        bytes.append(Data(" /StrF /DefaultCryptFilter /StmF /DefaultCryptFilter /CF << /DefaultCryptFilter << /CFM /\(method) /Length \(bits) /Recipients [".utf8))
        for entry in entries {
            material.append(entry)
            guard material.count <= 8 << 20 else { throw PDFObjectError.limit }
            bytes.appendHexString(entry)
        }
        bytes.append(Data("] >> >> >>".utf8))
        dictionary = bytes
        keys = ["DefaultCryptFilter": Data(SHA256.hash(data: material))]
        strings = "DefaultCryptFilter"
        streams = strings
        files = strings
        legacy = false
        metadata = true
        self.permissions = permissions
        materials[streams] = Material(seed: seed, entries: entries, secret: nil)
    }

    static func make(_ list: [(SecCertificate, Int32)], addingTo prior: Self?, salt: Data?, sm4: Bool) throws -> Self {
        guard (1...128).contains(list.count), prior != nil || list.contains(where: { $0.1 & 0xf3e == 0xf3e })
        else { throw PDFObjectError.invalid }
        let original = prior.flatMap { $0.materials[$0.streams] }
        let seed = try original?.seed ?? PDFProtection.random(20)
        var entries = original?.entries ?? []
        var ids = Set<Data>()
        for (cert, flags) in list {
            let id = try DER.identifier(cert)
            guard ids.insert(id).inserted, !entries.contains(where: { $0.range(of: id) != nil })
            else { throw PDFObjectError.invalid }
            var rights = (salt == nil ? flags : flags & ~4096).bigEndian
            let grant = withUnsafeBytes(of: &rights) { seed + Data($0) }
            entries.append(try sm4 ? GMEnvelope.seal(grant, for: [cert]) : DER.envelope(grant, for: [cert]))
        }
        return try Self(seed: seed, entries: entries, permissions: -1, salt: salt, sm4: sm4)
    }
}

extension PDFProtection {
    package var filterNames: [String] { recipient?.names ?? [] }

    package func changingRecipients(_ changes: [String: [(SecCertificate, Int32)]], append: Bool) throws -> Self {
        guard let recipient, !readOnly, !attachmentsOnly else { throw PDFObjectError.unsupported }
        let changed = try recipient.changing(changes, append: append, mac: mac != nil)
        var result = Self(recipient: changed)
        result.selectors = selectors
        if let mac { result.mac = try PDFMAC(key: changed.key, salt: mac.salt) }
        return result
    }

    package static func publicKey(_ list: [(SecCertificate, Int32)], current: Self?, append: Bool, sm4: Bool = false) throws -> Self {
        guard current == nil || current?.recipient?.single == true, !append || current != nil
        else { throw PDFObjectError.unsupported }
        let useSM4 = sm4 || current?.recipient?.sm4 == true
        guard !append || current?.recipient?.sm4 == useSM4 else { throw PDFObjectError.unsupported }
        let salt = try append && current?.mac == nil ? nil : random(32)
        var result = try Self(recipient: PublicKeySecurity.make(list, addingTo: append ? current?.recipient : nil, salt: salt, sm4: useSM4))
        result.selectors = current?.selectors.mapValues { _ in "DefaultCryptFilter" } ?? [:]
        if let salt { result.mac = try PDFMAC(key: result.recipient!.key, salt: salt) }
        return result
    }
}
