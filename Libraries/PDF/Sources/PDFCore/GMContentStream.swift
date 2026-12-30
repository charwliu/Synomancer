import Foundation
import PDFObjectStore
import os

extension PDFGMEnvelope {
    /// A single-pass, demand-driven stream. Copies share cancellation and
    /// only the first iterator owns the output. Dropping it ends the stream.
    public struct ContentStream: AsyncSequence, Sendable {
        public typealias Element = Data
        private let owner: Owner

        init(_ pull: @escaping @Sendable () async throws -> Data?) {
            owner = Owner(pull)
        }

        public func cancel() { owner.cancel() }

        public func makeAsyncIterator() -> Iterator {
            Iterator(owner.claim() ? owner : nil)
        }

        /// Each loop owns a standard stream iterator. Keeping this adapter
        /// alive does not keep the iterator or unread segments alive.
        public var throwingStream: ThrowingStreamAdapter { ThrowingStreamAdapter(source: self) }

        /// Use this scope when a client requires the concrete standard type.
        /// A stream saved by the client ends when the scope returns or throws.
        public func withThrowingStream<T: Sendable>(
            isolation: isolated (any Actor)? = #isolation,
            _ body: (ByteStream) async throws -> T
        ) async rethrows -> T {
            let iterator = makeAsyncIterator()
            defer { iterator.cancel() }
            return try await body(ByteStream(unfolding: { try await iterator.next() }))
        }

        fileprivate var standardStream: ByteStream {
            let iterator = makeAsyncIterator()
            return ByteStream(unfolding: { try await iterator.next() })
        }

        public final class Iterator: AsyncIteratorProtocol, Sendable {
            private let owner: Owner?
            fileprivate init(_ owner: Owner?) { self.owner = owner }
            deinit { owner?.cancel() }

            public func cancel() { owner?.cancel() }
            public func next() async throws -> Data? { try await owner?.next() }
        }

        fileprivate final class Owner: Sendable {
            typealias Pull = @Sendable () async throws -> Data?
            private struct State: Sendable {
                var pull: Pull?
                var active: Task<Data?, Error>?
                var claimed = false
                var cancelled = false
            }

            private let state: OSAllocatedUnfairLock<State>
            init(_ pull: @escaping Pull) { state = .init(initialState: State(pull: pull)) }

            func claim() -> Bool {
                state.withLock {
                    guard !$0.claimed else { return false }
                    $0.claimed = true
                    return true
                }
            }

            // Release captured iterators outside the lock. Their deinit may
            // in turn cancel another stream or invoke a termination handler.
            func cancel() {
                let old = state.withLock { value -> State in
                    let previous = value
                    if value.pull != nil {
                        value.pull = nil
                        value.cancelled = true
                    }
                    return previous
                }
                old.active?.cancel()
            }

            func next() async throws -> Data? {
                try await withTaskCancellationHandler {
                    let task = try state.withLock { value -> Task<Data?, Error>? in
                        guard value.active == nil else { throw PDFObjectError.invalid }
                        if value.cancelled {
                            value.cancelled = false
                            throw CancellationError()
                        }
                        guard let pull = value.pull else { return nil }
                        // One cancellable read per demand. No task is running
                        // while the consumer is processing the previous chunk.
                        let task = Task {
                            try Task.checkCancellation()
                            return try await pull()
                        }
                        value.active = task
                        return task
                    }
                    guard let task else { return nil }
                    let result = await task.result
                    let previous = state.withLock { value -> State in
                        let previous = value
                        value.active = nil
                        value.cancelled = false
                        switch result {
                        case .success(.some): break
                        case .success(nil), .failure: value.pull = nil
                        }
                        return previous
                    }
                    guard !previous.cancelled else { throw CancellationError() }
                    try Task.checkCancellation()
                    return try result.get()
                } onCancel: {
                    self.cancel()
                }
            }
        }
    }

    public struct ThrowingStreamAdapter: AsyncSequence, Sendable {
        fileprivate let source: ContentStream

        public func makeAsyncIterator() -> ByteStream.Iterator {
            source.standardStream.makeAsyncIterator()
        }

        public func cancel() { source.cancel() }
    }
}

// Preserve explicitly typed standard-stream calls. A bare standard stream
// shares its context with its iterator. Prefer the scoped API if it escapes.
extension AsyncSequence where Self == PDFGMEnvelope.ContentStream {
    public var throwingStream: PDFGMEnvelope.ByteStream { self.standardStream }
}
