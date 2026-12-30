import Foundation
internal import OpenSSL

// A seekable view of one DER value. File slices retain only a descriptor,
// an offset and a length, including for values larger than UInt32.max.
struct GMStream {
    private let file: FileHandle?
    private let data: Data
    private var start: Int
    private let end: Int
    var count: Int { end - start }
    static let block = 256 << 10

    init(_ data: Data) {
        file = nil
        self.data = data
        start = data.startIndex
        end = data.endIndex
    }

    init(_ file: FileHandle) throws {
        guard let size = try Int(exactly: file.seekToEnd()) else { throw PDFObjectError.limit }
        self.init(file: file, data: Data(), start: 0, end: size)
    }

    private init(file: FileHandle?, data: Data, start: Int, end: Int) {
        self.file = file
        self.data = data
        self.start = start
        self.end = end
    }

    mutating func take(_ size: Int) throws -> GMStream {
        guard size >= 0, size <= count else { throw PDFObjectError.invalid }
        defer { start += size }
        return GMStream(file: file, data: data, start: start, end: start + size)
    }

    func chunks(_ consume: (Data) throws -> Void) throws {
        try Task.checkCancellation()
        if count == 0 { try consume(Data()); return }
        try file?.seek(toOffset: UInt64(start))
        var pos = start
        while pos < end {
            try Task.checkCancellation()
            let size = min(Self.block, end - pos)
            // Foundation can autorelease the NSData backing each read.
            // Drain here even when the caller has no surrounding run loop.
            try autoreleasepool {
                if let file {
                    guard let chunk = try file.read(upToCount: size), !chunk.isEmpty else { throw PDFObjectError.invalid }
                    try consume(chunk)
                    pos += chunk.count
                } else {
                    try consume(data[pos..<(pos + size)])
                    pos += size
                }
            }
        }
    }

    func bytes(maximum: Int) throws -> Data {
        guard count <= maximum else { throw PDFObjectError.limit }
        if file == nil { return data[start..<end] }
        var result = Data()
        try chunks { result.append($0) }
        return result
    }

    func first() throws -> UInt8? {
        var copy = self
        return count == 0 ? nil : try copy.take(1).bytes(maximum: 1).first
    }

    mutating func field(_ tag: UInt8) throws -> GMStream {
        let head = try take(2).bytes(maximum: 2)
        guard head.first == tag, let length = head.last else { throw PDFObjectError.invalid }
        if length < 128 { return try take(Int(length)) }
        let n = Int(length & 127)
        guard (1...MemoryLayout<Int>.size).contains(n) else { throw PDFObjectError.invalid }
        let octets = try take(n).bytes(maximum: n)
        guard octets.first != 0 else { throw PDFObjectError.invalid }
        var size = 0
        for byte in octets {
            guard size <= Int.max >> 8 else { throw PDFObjectError.invalid }
            size = size << 8 | Int(byte)
        }
        guard size >= 128 else { throw PDFObjectError.invalid }
        return try take(size)
    }

    mutating func expect(_ tag: UInt8, _ value: [UInt8]) throws {
        guard try field(tag).bytes(maximum: value.count).elementsEqual(value) else { throw PDFObjectError.invalid }
    }

    func digest() throws -> Data {
        guard let ctx = EVP_MD_CTX_new() else { throw PDFObjectError.limit }
        defer { EVP_MD_CTX_free(ctx) }
        guard EVP_DigestInit_ex(ctx, EVP_sm3(), nil) == 1 else { throw PDFObjectError.unsupported }
        try chunks { chunk in
            guard chunk.withUnsafeBytes({ EVP_DigestUpdate(ctx, $0.baseAddress, $0.count) }) == 1
            else { throw PDFObjectError.invalid }
        }
        var output = [UInt8](repeating: 0, count: 32)
        var length: UInt32 = 0
        guard EVP_DigestFinal_ex(ctx, &output, &length) == 1, length == 32 else { throw PDFObjectError.invalid }
        return Data(output)
    }
}

extension GMEnvelope {
    // Prefix length includes the bytes following the streamed content, e.g.
    // signer infos, but those bytes are emitted only after the content.
    static func header(_ tag: UInt8, _ prefix: Data, remaining: Int) throws -> Data {
        guard remaining >= 0, remaining <= Int.max - prefix.count - 10 else { throw PDFObjectError.limit }
        return DER.header(tag, count: prefix.count + remaining) + prefix
    }

    static func wrap(_ prefixFields: Data, as kind: Kind, remaining: Int) throws -> Data {
        let body = try header(48, SignedMAC.version + prefixFields, remaining: remaining)
        let explicit = try header(160, body, remaining: remaining)
        return try header(48, DER.oid(prefix + [kind.rawValue]) + explicit, remaining: remaining)
    }

    static func unwrap(_ input: GMStream, as kind: Kind) throws -> GMStream {
        var der = input
        var info = try der.field(48)
        try info.expect(6, prefix + [kind.rawValue])
        var explicit = try info.field(160)
        var body = try explicit.field(48)
        try body.expect(2, [1])
        guard der.count == 0, info.count == 0, explicit.count == 0 else { throw PDFObjectError.invalid }
        return body
    }
}
