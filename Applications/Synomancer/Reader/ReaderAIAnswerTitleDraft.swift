import Foundation
import Observation

@MainActor
@Observable
final class ReaderAIAnswerTitleDraft {
    enum Phase: Equatable {
        case idle
        case generating
        case unavailable(String?)
    }

    private(set) var title: String
    private(set) var phase = Phase.idle
    private(set) var wasEdited = false
    @ObservationIgnored private var request: (id: UUID, task: Task<String?, Error>)?

    init(initialTitle: String) {
        title = initialTitle
    }

    func edit(_ title: String) {
        self.title = title
        wasEdited = true
        cancel()
    }

    func generate(_ operation: @escaping @MainActor () async throws -> String?) async {
        guard !wasEdited, request == nil, !Task.isCancelled else { return }
        let id = UUID()
        let task = Task(operation: operation)
        request = (id, task)
        phase = .generating
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard request?.id == id else { return }
        request = nil
        if Task.isCancelled {
            phase = .idle
        } else if case .success(let title?) = result {
            self.title = title
            phase = .idle
        } else if case .failure(let error) = result {
            phase = .unavailable(error.localizedDescription)
        } else {
            phase = .unavailable(nil)
        }
    }

    func cancel() {
        request?.task.cancel()
        request = nil
        phase = .idle
    }
}
