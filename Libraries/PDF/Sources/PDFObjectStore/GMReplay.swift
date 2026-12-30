import Compression
import Foundation

extension GMEnvelope {
    // Budget resident storage by encoded size. Spill only whole blocks
    // beyond that budget and keep the final partial block in memory.
    actor Replay {
        private let queue = DispatchSerialQueue(label: "PDFCore.GMReplay")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        private var resident = [Frame?]()
        private var budget = 1 << 20
        private var pending = Data()
        private var files = ArraySlice<Segment>()
        private var capacity = 1
        private var available = 0
        private var index = 0
        private var reading = false

        // Full length denotes raw data. Positive shorter lengths denote LZ4,
        // negative lengths LZFSE. Lengths never come from the container.
        private struct Frame {
            let bytes: Data
            let entry: Int32

            static func encode(_ block: Data) -> Frame {
                func compress(_ algorithm: compression_algorithm, below limit: Int) -> Data? {
                    guard limit > 1 else { return nil }
                    var encoded = Data(count: limit - 1)
                    let size = encoded.withUnsafeMutableBytes { dst in
                        block.withUnsafeBytes { src in
                            compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                                      src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                                      nil, algorithm)
                        }
                    }
                    guard size > 0 else { return nil }
                    // A Data slice could retain a full block for a tiny frame.
                    return encoded.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: size) }
                }

                let fast = compress(COMPRESSION_LZ4, below: block.count) ?? block
                if let smaller = compress(COMPRESSION_LZFSE, below: fast.count) {
                    return Frame(bytes: smaller, entry: -Int32(smaller.count))
                }
                return Frame(bytes: fast, entry: Int32(fast.count))
            }

            func decode() throws -> Data {
                if bytes.count == GMStream.block { return bytes }
                var decoded = Data(count: GMStream.block)
                let count = decoded.withUnsafeMutableBytes { dst in
                    bytes.withUnsafeBytes { src in
                        compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                                  src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                                  nil, entry < 0 ? COMPRESSION_LZFSE : COMPRESSION_LZ4)
                    }
                }
                guard count == GMStream.block else { throw PDFObjectError.invalid }
                return decoded
            }
        }

        private final class Segment {
            let file: FileHandle
            var lengths = [Int32]()
            private var head = Data()
            var index = 0

            init() throws { file = try scratch() }

            func append(_ frame: Frame, keeping count: Int) throws {
                // Split the first overflow frame so unused resident space
                // is not wasted on partially compressible PDF documents.
                if count > 0 {
                    guard lengths.isEmpty, count < frame.bytes.count else { throw PDFObjectError.invalid }
                    head = frame.bytes.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) }
                }
                try file.write(contentsOf: frame.bytes.dropFirst(count))
                lengths.append(frame.entry)
            }

            func next() throws -> Data {
                if index == 0 { try file.seek(toOffset: 0) }
                let entry = lengths[index]
                let size = abs(Int(entry))
                var bytes = head
                head = Data()
                while bytes.count < size {
                    guard let part = try file.read(upToCount: size - bytes.count), !part.isEmpty
                    else { throw PDFObjectError.invalid }
                    bytes.append(part)
                }
                index += 1
                return try Frame(bytes: bytes, entry: entry).decode()
            }
        }

        private func store(_ frame: Frame) throws {
            if files.isEmpty, frame.bytes.count <= budget, resident.count < 1024 {
                resident.append(frame)
                budget -= frame.bytes.count
                return
            }
            if available == 0 {
                files.append(try Segment())
                available = capacity
                capacity *= 2
            }
            guard let file = files.last else { throw PDFObjectError.invalid }
            try file.append(frame, keeping: resident.count < 1024 ? budget : 0)
            budget = 0
            available -= 1
        }

        func append(_ bytes: Data) throws {
            try Task.checkCancellation()
            guard !reading else { throw PDFObjectError.invalid }
            var rest = bytes
            while !rest.isEmpty {
                let part = rest.prefix(GMStream.block - pending.count)
                pending.append(part)
                rest = rest.dropFirst(part.count)
                if pending.count == GMStream.block {
                    try store(Frame.encode(pending))
                    pending = Data()
                }
            }
        }

        func next() throws -> Data? {
            try Task.checkCancellation()
            reading = true
            if index < resident.count {
                guard let frame = resident[index] else { throw PDFObjectError.invalid }
                resident[index] = nil
                index += 1
                return try frame.decode()
            }
            if let segment = files.first {
                let bytes = try segment.next()
                if segment.index == segment.lengths.count {
                    try segment.file.close()
                    files.removeFirst()
                }
                return bytes
            }
            guard !pending.isEmpty else { return nil }
            defer { pending = Data() }
            return pending
        }
    }
}
