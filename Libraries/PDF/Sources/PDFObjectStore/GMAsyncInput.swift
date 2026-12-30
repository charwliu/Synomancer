import Foundation

extension GMEnvelope {
    package typealias Read = @Sendable (Int) async throws -> Data
    package typealias Write = @Sendable (Data) async throws -> Void

    // Keep only the current DER header. Every nested value must fit inside
    // its enclosing range, including the signature trailer after the payload.
    final class AsyncInput {
        private let read: Read
        private(set) var position = 0

        init(_ read: @escaping Read) { self.read = read }

        func next(_ maximum: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Data {
            try Task.checkCancellation()
            let bytes = try await read(maximum)
            try Task.checkCancellation()
            guard bytes.count <= maximum, bytes.count <= Int.max - position else { throw PDFObjectError.invalid }
            position += bytes.count
            return bytes
        }

        func chunk(until end: Int?, isolation: isolated (any Actor)? = #isolation) async throws -> Data? {
            if position == end { return nil }
            let size = min(GMStream.block, (end ?? Int.max) - position)
            guard size > 0 else { throw PDFObjectError.invalid }
            let bytes = try await next(size)
            if !bytes.isEmpty { return bytes }
            guard end == nil else { throw PDFObjectError.invalid }
            return nil
        }

        func exact(_ count: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Data {
            guard count >= 0, count <= Int.max - position else { throw PDFObjectError.invalid }
            var bytes = Data()
            let end = position + count
            while let part = try await chunk(until: end) { bytes.append(part) }
            return bytes
        }

        func field(_ tag: UInt8, within end: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Int {
            guard end - position >= 2 else { throw PDFObjectError.invalid }
            guard try await exact(1).first == tag else { throw PDFObjectError.invalid }
            return try await boundary(within: end)
        }

        private func boundary(within end: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Int {
            guard position < end, let byte = try await exact(1).first else { throw PDFObjectError.invalid }
            var size = Int(byte)
            if byte >= 128 {
                let n = Int(byte & 127)
                guard (1...MemoryLayout<Int>.size).contains(n), n <= end - position else { throw PDFObjectError.invalid }
                let octets = try await exact(n)
                guard octets.first != 0 else { throw PDFObjectError.invalid }
                size = 0
                for byte in octets {
                    guard size <= Int.max >> 8 else { throw PDFObjectError.invalid }
                    size = size << 8 | Int(byte)
                }
                guard size >= 128 else { throw PDFObjectError.invalid }
            }
            guard size <= end - position else { throw PDFObjectError.invalid }
            return position + size
        }

        func value(_ tag: UInt8, within end: Int, limit: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Data {
            let boundary = try await field(tag, within: end)
            guard boundary - position <= limit else { throw PDFObjectError.limit }
            return try await exact(boundary - position)
        }

        func expect(_ tag: UInt8, _ bytes: [UInt8], within end: Int, isolation: isolated (any Actor)? = #isolation) async throws {
            guard try await value(tag, within: end, limit: bytes.count).elementsEqual(bytes)
            else { throw PDFObjectError.invalid }
        }

        // Only the certificate set, CRLs and signer infos follow the content.
        // Reject unrelated trailing fields before buffering their values.
        func signatureFields(until end: Int, isolation: isolated (any Actor)? = #isolation) async throws -> GMStream {
            var fields = Data()
            var last = 0
            while position < end {
                guard let tag = try await exact(1).first else { throw PDFObjectError.invalid }
                let limit: Int
                switch tag {
                case 160 where last == 0: limit = 2 << 20
                case 161 where last < 161: limit = Int.max
                case 49: limit = 16 * ((3 << 20) + 10)
                default: throw PDFObjectError.invalid
                }
                let next = try await boundary(within: end)
                guard next - position <= limit, tag != 49 || next == end else { throw PDFObjectError.invalid }
                fields.append(DER.header(tag, count: next - position))
                while let bytes = try await chunk(until: next) { fields.append(bytes) }
                last = Int(tag)
            }
            return GMStream(fields)
        }

        func unwrap(_ kind: Kind, isolation: isolated (any Actor)? = #isolation) async throws -> Int {
            let end = try await field(48, within: Int.max)
            try await expect(6, prefix + [kind.rawValue], within: end)
            guard try await field(160, within: end) == end, try await field(48, within: end) == end
            else { throw PDFObjectError.invalid }
            try await expect(2, [1], within: end)
            return end
        }
    }
}
