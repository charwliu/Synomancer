import Foundation
import Security

// Slices of a forward-only DER value share one position. Only the next tag
// may be inspected twice. An accidental second pass fails instead of silently
// reading bytes from the next field.
final class GMSequential {
    private let input: InputStream
    private var position = 0
    private var pending: UInt8?
    private var ended = false
    private var readSize = GMStream.block

    init(_ input: InputStream) { self.input = input }

    private func pull(_ maximum: Int) throws -> Data {
        let size = min(maximum, readSize)
        try Task.checkCancellation()
        if ended { return Data() }
        var bytes = Data(count: size)
        let n = bytes.withUnsafeMutableBytes { raw in
            input.read(raw.bindMemory(to: UInt8.self).baseAddress!, maxLength: size)
        }
        guard (0...size).contains(n) else { throw input.streamError ?? PDFObjectError.invalid }
        if n == 0 {
            if input.streamStatus == .error { throw input.streamError ?? PDFObjectError.invalid }
            ended = true
        }
        // Adapt to short transfers without allocating a full block per byte.
        if n < size || size == readSize {
            readSize = min(GMStream.block, max(256, n * 2))
        }
        bytes.count = n
        return bytes
    }

    func peek(at offset: Int) throws -> UInt8? {
        guard offset == position else { throw PDFObjectError.invalid }
        if pending == nil { pending = try pull(1).first }
        return pending
    }

    func read(at offset: Int, maximum: Int) throws -> Data {
        guard offset == position, maximum > 0 else { throw PDFObjectError.invalid }
        if let pending {
            self.pending = nil
            position += 1
            return Data([pending])
        }
        let result = try pull(maximum)
        position += result.count
        return result
    }

    func finish() throws {
        guard try peek(at: position) == nil else { throw PDFObjectError.invalid }
    }
}

extension GMEnvelope {
    // Foundation streams are synchronous here. Leave caller-opened streams
    // open. Streams opened by this operation are closed on all exit paths.
    private static func using<T>(_ stream: Stream, _ body: () throws -> T) throws -> T {
        let owned = stream.streamStatus == .notOpen
        if owned { stream.open() }
        defer { if owned { stream.close() } }
        guard stream.streamStatus == .open || stream.streamStatus == .atEnd else {
            throw stream.streamError ?? PDFObjectError.invalid
        }
        return try body()
    }

    static func output(_ stream: OutputStream, _ body: ((Data) throws -> Void) throws -> Void) throws {
        try Task.checkCancellation()
        try using(stream) {
            try body { bytes in
                try bytes.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        try Task.checkCancellation()
                        let count = min(GMStream.block, raw.count - offset)
                        let n = stream.write(raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset),
                                             maxLength: count)
                        guard n > 0, n <= count else { throw stream.streamError ?? PDFObjectError.invalid }
                        offset += n
                    }
                }
            }
        }
    }

    package static func write(_ input: InputStream, to destination: OutputStream, recipients: [SecCertificate]? = nil,
                              cipher: Cipher = .sm4GCM, signing: Signing?, detached: Bool = false,
                              contentLength: Int? = nil) throws {
        guard contentLength ?? 0 >= 0 else { throw PDFObjectError.invalid }
        try using(input) {
            let reader = GMSequential(input)
            var source = GMStream(reader, count: contentLength)
            if !detached && (signing != nil || contentLength == nil) {
                source = try snapshot(source)
            }
            try output(destination) { write in
                if let recipients {
                    try seal(source, for: recipients, cipher: cipher, signing: signing, write: write)
                } else if let signing {
                    try sign(source, using: signing, detached: detached, write: write)
                } else { throw PDFObjectError.invalid }
            }
        }
    }

    package static func process(_ input: InputStream, with credential: PDFRecipient? = nil,
                                cipher: Cipher = .sm4GCM, policy: Policy?, detached: InputStream? = nil,
                                export: Bool = true) throws -> FileResult {
        try using(input) {
            let reader = GMSequential(input)
            func run(_ content: GMStream?) throws -> FileResult {
                let result = try process(GMStream(reader), with: credential, cipher: cipher, policy: policy,
                                         detached: content, export: export)
                try reader.finish()
                return result
            }
            if let detached {
                guard detached !== input else { throw PDFObjectError.invalid }
                return try using(detached) { try run(GMStream(GMSequential(detached))) }
            }
            return try run(nil)
        }
    }
}
