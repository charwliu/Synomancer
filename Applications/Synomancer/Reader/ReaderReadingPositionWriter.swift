import Foundation
import Observation

@MainActor
final class ReaderReadingPositionWriter {
    private struct Pending {
        let id: UUID
        let location: ReaderLocation
        let basis: ReaderPositionBasis?
        let statusObservation: ReaderStatusObservation?
        let task: Task<Void, Never>
    }

    private var pending: [String: Pending] = [:]

    func schedule(bookID: String, location: ReaderLocation, basis: ReaderPositionBasis? = nil,
                  statusObservation: ReaderStatusObservation? = nil,
                  write: @escaping @MainActor () async -> Void) {
        if let queued = pending[bookID], queued.location == location, queued.basis == basis,
           queued.statusObservation == statusObservation { return }
        pending[bookID]?.task.cancel()
        let id = UUID()
        let task = Task {
            defer {
                if pending[bookID]?.id == id { pending[bookID] = nil }
            }
            do {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
            } catch { return }
            await write()
        }
        pending[bookID] = Pending(id: id, location: location, basis: basis, statusObservation: statusObservation, task: task)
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
