import Foundation

extension GMEnvelope {
    // Only replay and authenticated output need storage. Keep the first MiB
    // resident even after spilling. File operations run on a dispatch queue
    // outside the caller's actor and the cooperative executor.
    actor Replay {
        private let queue = DispatchSerialQueue(label: "PDFCore.GMReplay")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        private var prefix = Data()
        private var file: FileHandle?
        private var offset = 0
        private var count = 0

        func append(_ bytes: Data) throws {
            try Task.checkCancellation()
            guard bytes.count <= Int.max - count else { throw PDFObjectError.limit }
            let kept = min(bytes.count, (1 << 20) - prefix.count)
            prefix.append(bytes.prefix(kept))
            if kept < bytes.count {
                if file == nil { file = try scratch() }
                try file?.write(contentsOf: bytes.dropFirst(kept))
            }
            count += bytes.count
        }

        func next() throws -> Data? {
            try Task.checkCancellation()
            if offset == count { return nil }
            let part: Data
            if offset < prefix.count {
                part = prefix[offset..<min(prefix.count, offset + GMStream.block)]
            } else {
                guard let file else { throw PDFObjectError.invalid }
                if offset == prefix.count { try file.seek(toOffset: 0) }
                guard let bytes = try file.read(upToCount: min(GMStream.block, count - offset)),
                      !bytes.isEmpty else { throw PDFObjectError.invalid }
                part = bytes
            }
            offset += part.count
            return Data(part)
        }
    }
}
