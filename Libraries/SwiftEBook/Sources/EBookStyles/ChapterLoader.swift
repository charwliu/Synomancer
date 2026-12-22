import PublicationCore
import Foundation

/// Shares parsed chapters among callers of one open publication revision.
@MainActor
public final class EBookChapterLoader {
    private typealias Waiter = CheckedContinuation<EBookChapter, any Error>

    private struct Read {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }

    private let read: @MainActor (Int) async throws -> EBookChapter
    private var inFlight: [Int: Read] = [:]
    private var completed: [EBookChapter] = []
    private var closed = false
    #if READER_LIBRARY_TESTS
    public private(set) var finishedReads = 0
    #endif

    public init(read: @escaping @MainActor (Int) async throws -> EBookChapter) {
        self.read = read
    }

    public func chapter(at section: Int) async throws -> EBookChapter {
        try Task.checkCancellation()
        let waiter = UUID()
        let chapter: EBookChapter = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !closed, !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // A completion cannot publish between the cache lookup and waiter registration.
                if let chapter = completed.first(where: { $0.spineIndex == section }) {
                    continuation.resume(returning: chapter)
                    return
                }
                if inFlight[section] != nil {
                    inFlight[section]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task { [weak self, read] in
                    do {
                        try Task.checkCancellation()
                        let chapter = try await read(section)
                        guard chapter.spineIndex == section else { throw PublicationReadError.invalidPackage }
                        self?.finish(section, id: id, with: .success(chapter))
                    } catch {
                        self?.finish(section, id: id, with: .failure(error))
                    }
                }
                inFlight[section] = Read(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor in self.cancel(waiter, in: section) }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return chapter
    }

    private func finish(_ section: Int, id: UUID, with result: Result<EBookChapter, any Error>) {
        #if READER_LIBRARY_TESTS
        finishedReads += 1
        #endif
        guard inFlight[section]?.id == id, let request = inFlight.removeValue(forKey: section) else { return }
        if case .success(let chapter) = result {
            completed.append(chapter)
            if completed.count > 2 { completed.removeFirst() }
        }
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    private func cancel(_ waiter: UUID, in section: Int) {
        guard let continuation = inFlight[section]?.waiters.removeValue(forKey: waiter) else { return }
        if inFlight[section]?.waiters.isEmpty == true {
            inFlight.removeValue(forKey: section)?.task.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    public func close() {
        closed = true
        completed.removeAll()
        let requests = inFlight.values
        inFlight.removeAll()
        for request in requests {
            request.task.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }

    #if READER_LIBRARY_TESTS
    public func pendingRead(in section: Int) -> (id: UUID, waiters: Int)? {
        inFlight[section].map { ($0.id, $0.waiters.count) }
    }
    #endif
}
