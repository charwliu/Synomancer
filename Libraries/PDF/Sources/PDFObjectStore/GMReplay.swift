import Compression
import Foundation

extension GMEnvelope {
    // Only full blocks beyond the first MiB need disk. Grow anonymous
    // segments geometrically and release each one as the consumer advances.
    actor Replay {
        private let queue = DispatchSerialQueue(label: "PDFCore.GMReplay")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        private var prefix = Data()
        private var pending = Data()
        private var files = ArraySlice<Segment>()
        private var capacity = 1
        private var available = 0
        private var reading = false

        // One signed length per block. Full length means raw, positive
        // shorter lengths mean LZ4 and negative lengths mean LZFSE.
        // The table is private and never parsed from the container.
        private final class Segment {
            let file: FileHandle
            var lengths = [Int32]()
            var index = 0

            init() throws { file = try scratch() }

            func append(_ block: Data) throws {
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
                    return size == 0 ? nil : encoded.prefix(size)
                }

                let fast = compress(COMPRESSION_LZ4, below: block.count) ?? block
                if let smaller = compress(COMPRESSION_LZFSE, below: fast.count) {
                    try file.write(contentsOf: smaller)
                    lengths.append(-Int32(smaller.count))
                } else {
                    try file.write(contentsOf: fast)
                    lengths.append(Int32(fast.count))
                }
            }

            func next() throws -> Data {
                if index == 0 { try file.seek(toOffset: 0) }
                let entry = lengths[index]
                let size = abs(Int(entry))
                var bytes = Data()
                while bytes.count < size {
                    guard let part = try file.read(upToCount: size - bytes.count), !part.isEmpty
                    else { throw PDFObjectError.invalid }
                    bytes.append(part)
                }
                index += 1
                if size == GMStream.block { return bytes }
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

        func append(_ bytes: Data) throws {
            try Task.checkCancellation()
            guard !reading else { throw PDFObjectError.invalid }
            let kept = min(bytes.count, (1 << 20) - prefix.count)
            prefix.append(bytes.prefix(kept))
            var rest = bytes.dropFirst(kept)
            while !rest.isEmpty {
                let part = rest.prefix(GMStream.block - pending.count)
                pending.append(part)
                rest = rest.dropFirst(part.count)
                if pending.count == GMStream.block {
                    if available == 0 {
                        files.append(try Segment())
                        available = capacity
                        capacity *= 2
                    }
                    guard let file = files.last else { throw PDFObjectError.invalid }
                    try file.append(pending)
                    available -= 1
                    pending.removeAll(keepingCapacity: true)
                }
            }
        }

        func next() throws -> Data? {
            try Task.checkCancellation()
            reading = true
            if !prefix.isEmpty {
                let part = prefix.prefix(GMStream.block)
                prefix = part.count == prefix.count ? Data() : prefix.dropFirst(part.count)
                return Data(part)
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
