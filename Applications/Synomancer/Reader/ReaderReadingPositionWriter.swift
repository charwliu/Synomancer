import Foundation
import Observation

@MainActor
final class ReaderReadingPositionWriter {
    static let captureVisiblePositions = Notification.Name("ReaderCaptureVisiblePositions")

    private struct Position: Equatable {
        let location: ReaderLocation
        let basis: ReaderPositionBasis?
        let statusObservation: ReaderStatusObservation?
        let reachedEnd: Bool
    }

    private struct Write {
        let id: UUID
        let position: Position
        let task: Task<Void, Never>
        let debouncing: Bool
        let perform: @MainActor () async -> Void
    }

    private var queued: [String: Write] = [:]
    private var committing: [String: Write] = [:]
    private var generation = UUID()
    private struct Publication {
        let location: ReaderLocation
        let timer: Task<Void, Never>
        var publish: @MainActor () -> Void
    }

    private var publications: [String: Publication] = [:]
    private let publicationDelay: Duration
    var hasPendingWrites: Bool { !queued.isEmpty || !committing.isEmpty || !publications.isEmpty }

    init(publicationDelay: Duration = .seconds(300)) {
        self.publicationDelay = publicationDelay
    }

    // Keep the local save cadence independent of shelf updates. Scrolling within
    // one PDF page updates the payload without restarting its dwell timer.
    func deferLibraryUpdate(bookID: String, location: ReaderLocation,
                            publish: @escaping @MainActor () -> Void) {
        guard !Task.isCancelled else { return }
        if let previous = publications[bookID]?.location,
           previous == location || (location.pageIndex != nil && previous.pageIndex == location.pageIndex
                                    && previous.pdfPageID == location.pdfPageID) {
            publications[bookID]?.publish = publish
            return
        }
        publications[bookID]?.timer.cancel()
        let timer = Task { [weak self, publicationDelay] in
            do { try await Task.sleep(for: publicationDelay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flush(bookID: bookID)
        }
        publications[bookID] = Publication(location: location, timer: timer, publish: publish)
    }

    func captureVisibleReadingPositions() {
        NotificationCenter.default.post(name: Self.captureVisiblePositions, object: self)
    }

    func schedule(bookID: String, location: ReaderLocation, basis: ReaderPositionBasis? = nil,
                  statusObservation: ReaderStatusObservation? = nil, reachedEnd: Bool = false,
                  write: @escaping @MainActor () async -> Void) {
        let position = Position(location: location, basis: basis, statusObservation: statusObservation,
                                reachedEnd: reachedEnd)
        guard (queued[bookID] ?? committing[bookID])?.position != position else { return }
        queued[bookID]?.task.cancel()
        enqueue(bookID: bookID, position: position, delay: .milliseconds(350), write: write)
    }

    func flush(bookID: String? = nil) async {
        let generation = generation
        while !Task.isCancelled, generation == self.generation {
            var tasks = committing.filter { bookID == nil || bookID == $0.key }.mapValues(\.task)
            for (key, operation) in queued where bookID == nil || bookID == key {
                if operation.debouncing {
                    operation.task.cancel()
                    tasks[key] = enqueue(bookID: key, position: operation.position, delay: nil, write: operation.perform)
                } else {
                    tasks[key] = operation.task
                }
            }
            if tasks.isEmpty {
                for key in Array(publications.keys) where bookID == nil || bookID == key {
                    guard let update = publications.removeValue(forKey: key) else { continue }
                    update.timer.cancel()
                    update.publish()
                }
                return
            }
            // Navigation can replace a queued write or schedule a new one while we await a commit.
            for task in tasks.values { await task.value }
        }
    }

    @discardableResult
    private func enqueue(bookID: String, position: Position, delay: Duration?,
                         write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            defer {
                if queued[bookID]?.id == id { queued[bookID] = nil }
                if committing[bookID]?.id == id { committing[bookID] = nil }
            }
            if let delay {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            // Let a write that already started finish before capturing the next position basis.
            await committing[bookID]?.task.value
            guard !Task.isCancelled, let operation = queued[bookID], operation.id == id else { return }
            queued[bookID] = nil
            committing[bookID] = operation
            await operation.perform()
        }
        queued[bookID] = Write(id: id, position: position, task: task, debouncing: delay != nil, perform: write)
        return task
    }

    func cancelPending() {
        generation = UUID()
        queued.values.forEach { $0.task.cancel() }
        committing.values.forEach { $0.task.cancel() }
        publications.values.forEach { $0.timer.cancel() }
        publications.removeAll()
        queued.removeAll()
        committing.removeAll()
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
