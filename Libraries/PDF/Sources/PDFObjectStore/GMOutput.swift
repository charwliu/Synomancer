import Foundation

extension GMEnvelope {
    // One consumer advances the cipher. There is no producer task, yield
    // buffer or suspended continuation to outlive the stream.
    actor Output {
        private var header: Data
        private var tail: Data
        private var transform: Transform?
        private var read: Read?
        private var replay: Replay?
        private var remaining: Int
        private var busy = false

        init(header: Data = Data(), tail: Data = Data(), transform: sending Transform? = nil,
             read: Read? = nil, replay: Replay?, count: Int = 0) {
            self.header = header
            self.tail = tail
            self.transform = transform
            self.read = read
            self.replay = replay
            self.remaining = count
        }

        nonisolated var stream: AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream(unfolding: { try await self.next() })
        }

        private static func split(_ bytes: inout Data) -> Data {
            let part = bytes.prefix(GMStream.block)
            bytes = bytes.count == part.count ? Data() : bytes.dropFirst(part.count)
            return Data(part)
        }

        func next() async throws -> Data? {
            guard !busy else { throw PDFObjectError.invalid }
            busy = true
            defer { busy = false }
            do {
                try Task.checkCancellation()
                if !header.isEmpty { return Self.split(&header) }
                while read != nil || replay != nil {
                    let part: Data
                    if let read, remaining > 0 {
                        let size = min(GMStream.block, remaining)
                        part = try await read(size)
                        guard !part.isEmpty, part.count <= size else { throw PDFObjectError.invalid }
                        remaining -= part.count
                        if remaining == 0 { self.read = nil }
                    } else if let replay, let bytes = try await replay.next() {
                        part = bytes
                    } else {
                        read = nil
                        replay = nil
                        break
                    }
                    try Task.checkCancellation()
                    let bytes = try transform?.update(part) ?? part
                    if !bytes.isEmpty { return bytes }
                }
                try Task.checkCancellation()
                if let transform {
                    self.transform = nil
                    let bytes = try transform.finish(tag: nil)
                    if !bytes.isEmpty { return bytes }
                }
                return tail.isEmpty ? nil : Self.split(&tail)
            } catch {
                read = nil
                replay = nil
                transform = nil
                header = Data()
                tail = Data()
                throw error
            }
        }
    }
}
