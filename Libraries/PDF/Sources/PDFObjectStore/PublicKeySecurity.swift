import CryptoKit
import Foundation
import Security

/// Keep selectors as well as cipher names. Two AESV3 filters can have
/// different file keys even if the same identity opens both.
struct PublicKeySecurity {
    let dictionary: Data
    let permissions: Int32
    let metadata: Bool
    private let keys: [String: Data]
    private let strings: String
    private let streams: String
    private let files: String
    let legacy: Bool
    private let seed: Data
    private let envelopes: [Data]
    var key: Data { keys[streams] ?? Data() }
    var single: Bool { keys.count == 1 && strings == streams && files == streams }

    init(_ fields: PDFDictionary, filters: PDFCryptFilters, recipients: [PDFRecipient]) throws {
        guard fields["Filter"]?.name == "Adobe.PubSec", let version = fields["V"]?.integer,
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
        if legacy {
            guard ["adbe.pkcs7.s3", "adbe.pkcs7.s4"].contains(sub), [1, 2].contains(version)
            else { throw PDFObjectError.unsupported }
            strings = "Default"
            streams = "Default"
            files = "Default"
            specs = ["Default": fields]
        } else {
            guard sub == "adbe.pkcs7.s5", fields["Recipients"] == nil,
                  let cf = fields["CF"]?.dictionary, (1...3).contains(cf.count),
                  let str = fields["StrF"]?.name, let stm = fields["StmF"]?.name
            else { throw PDFObjectError.unsupported }
            strings = str
            streams = stm
            files = fields["EFF"]?.name ?? stm
            specs = cf.compactMapValues(\.dictionary)
            guard (filters.attachmentName != nil || (str != "Identity" && stm != "Identity" && files != "Identity")),
                  Set([str, stm, files]).subtracting(["Identity"]) == Set(specs.keys)
            else { throw PDFObjectError.unsupported }
        }
        var unlocked = [String: Data]()
        var rights = UInt32.max
        var original = [Data]()
        var primary = Data()
        var budget = 8 << 20
        for (name, spec) in specs {
            let isDefault = name == strings || name == streams
            guard legacy || spec["CFM"]?.name == (version == 5 ? "AESV3" : "AESV2"),
                  let list = spec["Recipients"] else { throw PDFObjectError.unsupported }
            let entries = list.array ?? [list]
            guard (1...128).contains(entries.count) else { throw PDFObjectError.limit }
            var material = Data()
            var grant: Data?
            for entry in entries {
                try Task.checkCancellation()
                let bytes = try entry.stringBytes(limit: 2 << 20)
                budget -= bytes.count
                guard budget >= 0 else { throw PDFObjectError.limit }
                for identity in recipients {
                    if let value = try identity.open(bytes) {
                        guard grant == nil || grant == value else { throw PDFObjectError.unsupported }
                        grant = value
                    }
                }
                material.append(bytes)
                if name == streams { original.append(bytes) }
            }
            guard let grant, grant.count == (isDefault ? 24 : 20) else { throw PDFObjectError.protectedDocument }
            if isDefault {
                rights &= grant.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            }
            if name == streams { primary = grant.prefix(20) }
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
        guard rights & 4096 != 0 || fields["KDFSalt"] != nil else { throw PDFObjectError.protectedDocument }
        seed = primary
        envelopes = original
        permissions = Int32(bitPattern: rights)
        keys = unlocked
        dictionary = try PDFObjectStore.encode(fields, replacing: [:])
    }

    func objectKey(_ ref: PDFObjectReference, stream: Bool, type: String?, explicit: String? = nil) throws -> Data {
        let name = stream ? (type == "EmbeddedFile" ? files : streams) : strings
        // Never move a payload to a different recipient set on rewrite.
        guard explicit == nil || explicit == name, let key = keys[name] else { throw PDFObjectError.unsupported }
        if key.count == 32 { return key }
        return try LegacySecurity.objectKey(key, at: ref, aes: !legacy)
    }

    func upgraded() throws -> Self {
        guard legacy else { throw PDFObjectError.invalid }
        return try Self(seed: seed, entries: envelopes, permissions: permissions, salt: nil)
    }

    private init(seed: Data, entries: [Data], permissions: Int32, salt: Data?) throws {
        guard (1...128).contains(entries.count) else { throw PDFObjectError.limit }
        var material = seed
        var bytes = Data("<< /Filter /Adobe.PubSec /SubFilter /adbe.pkcs7.s5 /V 5 /Length 256".utf8)
        if let salt {
            bytes.append(Data(" /KDFSalt ".utf8))
            bytes.appendHexString(salt)
        }
        bytes.append(Data(" /StrF /DefaultCryptFilter /StmF /DefaultCryptFilter /CF << /DefaultCryptFilter << /CFM /AESV3 /Length 256 /Recipients [".utf8))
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
        self.seed = seed
        envelopes = entries
    }

    static func make(_ list: [(SecCertificate, Int32)], addingTo prior: Self?, salt: Data?) throws -> Self {
        guard (1...128).contains(list.count), prior != nil || list.contains(where: { $0.1 & 0xf3e == 0xf3e })
        else { throw PDFObjectError.invalid }
        let seed = try prior?.seed ?? PDFProtection.random(20)
        var entries = prior?.envelopes ?? []
        var ids = Set<Data>()
        for (cert, flags) in list {
            let id = try DER.identifier(cert)
            guard ids.insert(id).inserted, !entries.contains(where: { $0.range(of: id) != nil })
            else { throw PDFObjectError.invalid }
            var rights = (salt == nil ? flags : flags & ~4096).bigEndian
            let grant = withUnsafeBytes(of: &rights) { seed + Data($0) }
            entries.append(try DER.envelope(grant, for: cert))
        }
        return try Self(seed: seed, entries: entries, permissions: -1, salt: salt)
    }
}

extension PDFProtection {
    package static func publicKey(_ list: [(SecCertificate, Int32)], current: Self?, append: Bool) throws -> Self {
        guard current == nil || current?.recipient?.single == true, !append || current != nil
        else { throw PDFObjectError.unsupported }
        let salt = try append && current?.mac == nil ? nil : random(32)
        var result = try Self(recipient: PublicKeySecurity.make(list, addingTo: append ? current?.recipient : nil, salt: salt))
        if let salt { result.mac = try PDFMAC(key: result.recipient!.key, salt: salt) }
        return result
    }
}
