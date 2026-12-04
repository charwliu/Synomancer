import Observation
import SwiftUI

extension EnvironmentValues {
    @Entry var readerBookAI: ReaderBookAIWorkspace? = nil
}

@MainActor
final class ReaderBookAIWorkspace {
    enum Key: Hashable {
        case book(ReaderBookGeneration, revision: String?)
        case note(UUID)
    }

    private struct PrivateSession {
        weak var conversation: ReaderBookAIConversation?
    }

    private var conversations: [Key: ReaderBookAIConversation] = [:]
    private var privateSessions: [PrivateSession] = []
    private var closed = false

    func conversation(for key: Key, isPrivate: Bool = false) -> ReaderBookAIConversation? {
        guard !closed else { return nil }
        if isPrivate {
            let conversation = ReaderBookAIConversation(isPrivate: true)
            privateSessions.removeAll { $0.conversation == nil }
            privateSessions.append(PrivateSession(conversation: conversation))
            return conversation
        }
        if let existing = conversations[key] { return existing }
        let conversation = ReaderBookAIConversation()
        conversations[key] = conversation
        return conversation
    }

    func stop() {
        closed = true
        for conversation in conversations.values { conversation.close() }
        for session in privateSessions { session.conversation?.close() }
        conversations.removeAll()
        privateSessions.removeAll()
    }
}

@MainActor
@Observable
final class ReaderBookAIConversation {
    struct Turn: Identifiable {
        let id = UUID()
        let excerpt: String?
        let answer: ReaderAIAnswer
        var question: String { answer.question }

        var history: ReaderAIQuestion.PriorTurn { .init(question: question, excerpt: excerpt, answer: answer.markdown) }
    }

    struct Submission {
        fileprivate let owner: UUID
        fileprivate let draftQuestion: String
        fileprivate let draftSelection: String?
        let question: ReaderAIQuestion
    }

    enum Destination {
        case local(modelID: String)
        case external(ReaderAIExternalModel)
    }

    private let id = UUID()
    let isPrivate: Bool
    var question = ""
    var excerpt: String?
    var modelName: String?
    var feedback: String?
    private(set) var turns: [Turn] = []
    private(set) var closed = false
    private var requestID: UUID?
    @ObservationIgnored private var request: Task<Void, Never>?

    var running: Bool { requestID != nil }

    init(isPrivate: Bool = false) { self.isPrivate = isPrivate }

    func prepareQuestion(source: ReaderAISource) -> Submission? {
        guard !closed, !running,
              let prepared = ReaderAIQuestion(source: source, question: question, selection: excerpt,
                                              history: turns.suffix(4).map(\.history)) else { return nil }
        return Submission(owner: id, draftQuestion: question, draftSelection: excerpt, question: prepared)
    }

    @discardableResult
    func send(_ submission: Submission, to destination: Destination) -> Task<Void, Never>? {
        guard submission.owner == id, !closed, !running else { return nil }
        if case .external = destination, isPrivate { return nil }
        let submitted = submission.question
        let messages = submitted.messages.map { LocalChatMessage(role: $0.role, content: $0.content) }
        let id = UUID()
        requestID = id
        feedback = nil
        let task = Task {
            defer {
                if requestID == id {
                    requestID = nil
                    request = nil
                }
            }
            do {
                try Task.checkCancellation()
                let answer: LocalChatResult
                switch destination {
                case .local(let modelID):
                    answer = try await ChatGenerationService.generate(modelID: modelID, provider: .mlx, messages: messages,
                                                                     reuseLocalPromptCache: !isPrivate,
                                                                     onUpdate: { _, _ in })
                case .external(let model):
                    answer = try await model.generate(messages: messages)
                }
                try Task.checkCancellation()
                guard requestID == id else { return }
                guard let completed = ReaderAIAnswer(completedMessage: answer.text, question: submitted.question) else {
                    feedback = String(localized: "The model did not produce an answer.")
                    return
                }
                turns.append(Turn(excerpt: submitted.excerpt, answer: completed))
                if question.utf8.elementsEqual(submission.draftQuestion.utf8) { question = "" }
                if excerpt == submission.draftSelection { excerpt = nil }
            } catch {
                if requestID == id, !Task.isCancelled, !(error is CancellationError) { feedback = error.localizedDescription }
            }
        }
        request = task
        return task
    }

    func stop() {
        requestID = nil
        request?.cancel()
        request = nil
    }

    func close() {
        stop()
        closed = true
        question = ""
        excerpt = nil
        turns.removeAll()
        modelName = nil
        feedback = nil
    }
}

struct ReaderBookAIPanel: View {
    let book: ReaderBook
    var revisionID: String? = nil
    var pdfAccess: ReaderAIPDFAccess? = nil
    var openBook: (() -> Void)? = nil
    var readSelection: (() async -> String?)? = nil

    private var access: ReaderAIPDFAccess {
        guard book.format == .pdf else { return .unrestricted }
        return pdfAccess ?? (book.requiresPassword ? .locked : .needsDocument)
    }

    @ViewBuilder
    var body: some View {
        if book.removedAt != nil {
            ContentUnavailableView("Restore the Book to Use AI Chat", systemImage: "book.closed")
        } else {
            switch access {
            case .needsDocument:
                unavailable("Open the PDF to Use AI Chat", icon: "book.closed")
            case .locked:
                unavailable("Unlock the PDF to Use AI Chat", icon: "lock")
            case .copyingRestricted:
                ContentUnavailableView("AI Chat Unavailable", systemImage: "lock",
                                       description: Text("This PDF restricts access to its text."))
            case .localOnly, .unrestricted:
                ReaderSourceAIPanel(
                    key: .book(book.generation, revision: revisionID ?? book.pdfRevisionID ?? book.epubRevisionID),
                    source: .init(title: book.title, author: book.author, format: book.format.rawValue.uppercased()),
                    isPrivate: access == .localOnly,
                    readSelection: readSelection
                )
                .accessibilityIdentifier("BookAI")
            }
        }
    }

    private func unavailable(_ title: LocalizedStringKey, icon: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } actions: {
            if let openBook { Button("Open Book", action: openBook) }
        }
    }
}

struct ReaderSourceAIPanel: View {
    private struct ConversationID: Hashable {
        let workspace: ObjectIdentifier
        let source: ReaderBookAIWorkspace.Key
        let isPrivate: Bool
    }

    let key: ReaderBookAIWorkspace.Key
    let source: ReaderAISource
    var isPrivate = false
    var readSelection: (() async -> String?)? = nil
    var appendToNote: (@MainActor (ReaderAIAnswer, UUID) async throws -> Void)? = nil

    @Environment(\.readerBookAI) private var workspace
    @State private var active: (id: ConversationID, conversation: ReaderBookAIConversation)?

    private var conversationID: ConversationID? {
        workspace.map { ConversationID(workspace: ObjectIdentifier($0), source: key, isPrivate: isPrivate) }
    }

    var body: some View {
        Group {
            if let active, active.id == conversationID {
                ReaderSourceAIChat(source: source, conversation: active.conversation, readSelection: readSelection,
                                   appendToNote: appendToNote)
                    .id(active.id)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: conversationID) {
            closePrivateConversation()
            if !Task.isCancelled, let workspace, let id = conversationID,
               let conversation = workspace.conversation(for: key, isPrivate: isPrivate) {
                active = (id, conversation)
            }
        }
        .onDisappear { closePrivateConversation() }
    }

    private func closePrivateConversation() {
        guard active?.id.isPrivate == true else { return }
        active?.conversation.close()
        active = nil
    }
}

private struct ReaderSourceAIChat: View {
    private struct ExternalRequest: Identifiable {
        let id = UUID()
        let submission: ReaderBookAIConversation.Submission
        let model: ReaderAIExternalModel
    }

    private struct SaveRequest: Identifiable {
        let id = UUID()
        let revisionID = UUID()
        let answer: ReaderAIAnswer
        let destination: ReaderAIAnswerSaveView.Destination
        var titleModel: ReaderAIAnswerSaveView.TitleModel? = nil
        let save: @MainActor (String, UUID, UUID) async throws -> Void
    }

    let source: ReaderAISource
    @Bindable var conversation: ReaderBookAIConversation
    let readSelection: (() async -> String?)?
    let appendToNote: (@MainActor (ReaderAIAnswer, UUID) async throws -> Void)?
    @Environment(\.readerAIAnswerNoteWriter) private var answerNoteWriter
    @State private var selectionRequest: Task<Void, Never>?
    @State private var models = LanguageModelStore.shared
    @State private var saveRequest: SaveRequest?
    @State private var externalRequest: ExternalRequest?

    private var availableModels: [LanguageModelSD] {
        models.models.filter { $0.isAvailable && (!conversation.isPrivate || $0.provider == .mlx) }
    }

    private var selectedModel: LanguageModelSD? {
        availableModels.first { $0.name == conversation.modelName }
    }

    private var titleModel: ReaderAIAnswerSaveView.TitleModel? {
        if let model = selectedModel, model.isAvailable {
            if model.provider == .mlx { return .local(model.requestModelID) }
            if let external = try? ReaderAIExternalModel(model: model) { return .external(external) }
        }
        return models.models.first { $0.provider == .mlx && $0.isAvailable }.map { .local($0.requestModelID) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if conversation.turns.isEmpty {
                ContentUnavailableView("Ask AI", systemImage: "sparkles", description: Text(source.title))
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(conversation.turns) { turn in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(turn.question).font(.headline).textSelection(.enabled)
                                    ReaderMarkdownAnswerView(document: turn.answer.document)
                                    saveMenu(turn.answer)
                                }
                                .id(turn.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: conversation.turns.last?.id) { _, id in
                        if let id { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
            }

            Divider()
            composer.padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $saveRequest) { request in
            ReaderAIAnswerSaveView(answer: request.answer, destination: request.destination, titleModel: request.titleModel) { title in
                try await request.save(title, request.id, request.revisionID)
            }
        }
        .sheet(item: $externalRequest) { request in
            ReaderAIExternalQuestionView(question: request.submission.question, model: request.model) {
                conversation.send(request.submission, to: .external(request.model))
            }
        }
        .onDisappear {
            selectionRequest?.cancel()
            externalRequest = nil
        }
        .task {
            do {
                if models.models.isEmpty { try await models.loadModels() }
                guard !Task.isCancelled, !conversation.closed else { return }
                if selectedModel == nil {
                    let preferredLocal = models.selectedModel.flatMap { $0.provider == .mlx ? $0 : nil }
                    conversation.modelName = preferredLocal?.name ?? models.models.first { $0.provider == .mlx && $0.isAvailable }?.name
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, !conversation.closed { conversation.feedback = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func saveMenu(_ answer: ReaderAIAnswer) -> some View {
        if !conversation.isPrivate, answerNoteWriter != nil || appendToNote != nil {
            Menu("Save Answer", systemImage: "square.and.pencil") {
                if let answerNoteWriter {
                    Button("Save as New Note") {
                        saveRequest = SaveRequest(answer: answer, destination: .newNote, titleModel: titleModel) { title, id, revision in
                            try await answerNoteWriter.save(answer, title, id, revision)
                        }
                    }
                }
                if let appendToNote {
                    Button("Append to This Note") {
                        saveRequest = SaveRequest(answer: answer, destination: .currentNote(source.title)) { _, id, _ in
                            try await appendToNote(answer, id)
                        }
                    }
                }
            }
        }
    }

    private func sendQuestion() {
        guard let model = selectedModel, let submission = conversation.prepareQuestion(source: source) else { return }
        if model.provider == .mlx {
            conversation.send(submission, to: .local(modelID: model.requestModelID))
            return
        }
        guard !conversation.isPrivate else { return }
        do {
            guard let external = try ReaderAIExternalModel(model: model) else {
                conversation.feedback = String(localized: "This model is unavailable. Choose another model.")
                return
            }
            externalRequest = ExternalRequest(submission: submission, model: external)
        } catch {
            conversation.feedback = error.localizedDescription
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { modelPicker; Spacer(minLength: 8); selectionAction }
                VStack(alignment: .leading, spacing: 8) { modelPicker; selectionAction }
            }
            if conversation.isPrivate {
                Text("Protected PDF. This chat runs on this device and is cleared when closed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let excerpt = conversation.excerpt {
                HStack {
                    Label(excerpt, systemImage: "quote.opening").font(.caption).lineLimit(2)
                    Spacer()
                    Button("Remove Selected Text", systemImage: "xmark") { conversation.excerpt = nil }
                        .labelStyle(.iconOnly)
                }
            } else {
                if let sourceText = source.noteMarkdown {
                    Text(sourceText.count > 12_000 ? "First 12,000 Characters of This Note" : "This Note as Context")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Book details as context").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let feedback = conversation.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
            HStack(alignment: .bottom) {
                TextField("Ask a question", text: $conversation.question, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(conversation.running)
                if conversation.running {
                    Button("Stop", systemImage: "stop.circle", action: conversation.stop).labelStyle(.iconOnly)
                } else {
                    Button("Send", systemImage: "arrow.up.circle.fill") {
                        sendQuestion()
                    }
                    .labelStyle(.iconOnly)
                    .disabled(selectedModel == nil || conversation.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .background(.background)
    }

    @ViewBuilder
    private var modelPicker: some View {
        if availableModels.isEmpty {
            Text(conversation.isPrivate ? "No Local Model Available" : "No AI Model Available")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Picker("AI Model", selection: $conversation.modelName) {
                if selectedModel == nil {
                    Text("Choose a Model").tag(nil as String?)
                }
                ForEach(availableModels, id: \.name) { model in Text(model.displayName).tag(Optional(model.name)) }
            }
            .labelsHidden()
            .disabled(conversation.running)
        }
    }

    @ViewBuilder
    private var selectionAction: some View {
        if let readSelection {
            Button("Use Selection", systemImage: "text.quote") {
                selectionRequest = Task {
                    defer { selectionRequest = nil }
                    let selectedText = await readSelection()?.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !Task.isCancelled, !conversation.closed else { return }
                    guard let text = selectedText, !text.isEmpty else {
                        conversation.feedback = String(localized: "Select text in the book first.")
                        return
                    }
                    conversation.feedback = nil
                    conversation.excerpt = String(text.prefix(6_000))
                }
            }
            .disabled(selectionRequest != nil || conversation.running)
        }
    }
}
