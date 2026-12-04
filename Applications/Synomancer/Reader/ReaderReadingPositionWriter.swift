import Foundation
import Observation

@MainActor
final class ReaderReadingPositionWriter {
    private struct Position: Equatable {
        let location: ReaderLocation
        let basis: ReaderPositionBasis?
        let statusObservation: ReaderStatusObservation?
    }

    private struct Pending {
        let id: UUID
        let position: Position
        let task: Task<Void, Never>
        var write: (@MainActor () async -> Void)?
    }

    private var pending: [String: Pending] = [:]
    var hasPendingWrites: Bool { !pending.isEmpty }

    func schedule(bookID: String, location: ReaderLocation, basis: ReaderPositionBasis? = nil,
                  statusObservation: ReaderStatusObservation? = nil,
                  write: @escaping @MainActor () async -> Void) {
        let position = Position(location: location, basis: basis, statusObservation: statusObservation)
        guard pending[bookID]?.position != position else { return }
        pending[bookID]?.task.cancel()
        enqueue(bookID: bookID, position: position, delay: .milliseconds(350), write: write)
    }

    func flush(bookID: String? = nil) async {
        // Start every queued write before awaiting any of them. Writes already committing
        // are awaited in place so a second lifecycle event cannot repeat the same write.
        let queued = pending
        let tasks: [Task<Void, Never>] = queued.compactMap { key, operation in
            guard bookID == nil || bookID == key else { return nil }
            guard let write = operation.write else { return operation.task }
            operation.task.cancel()
            return enqueue(bookID: key, position: operation.position, delay: nil, write: write)
        }
        for task in tasks { await task.value }
    }

    @discardableResult
    private func enqueue(bookID: String, position: Position, delay: Duration?,
                         write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            defer {
                if pending[bookID]?.id == id { pending[bookID] = nil }
            }
            if let delay {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            pending[bookID]?.write = nil
            await write()
        }
        pending[bookID] = Pending(id: id, position: position, task: task, write: delay == nil ? nil : write)
        return task
    }

    func cancelPending() {
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll()
    }
}

@MainActor
@Observable
final class ReaderPDFRevisionWrites {
    private var books: Set<String> = []

    func contains(_ bookID: String) -> Bool { books.contains(bookID) }
    func begin(_ bookID: String) -> Bool { books.insert(bookID).inserted }
    func end(_ bookID: String) { books.remove(bookID) }
}
