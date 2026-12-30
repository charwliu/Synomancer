import Observation
import SwiftUI

extension EnvironmentValues {
    @Entry var readerBookAI: ReaderBookAIWorkspace? = nil
}

private struct ReaderAISummaryPreview: View {
    @State var prepared: ReaderAIBookSummary.Prepared
    let modelName: String
    let destination: ReaderBookAIConversation.Destination
    let refresh: @MainActor () async throws -> ReaderAIBookSummary.Prepared
    let submit: (ReaderAIBookSummary.Prepared, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var allowingPartial = false
    @State private var refreshTask: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Summarize Book").font(.headline)
                    Text(prepared.source.title).textSelection(.enabled)
                    Text(modelName).font(.subheadline)
                    if case .external(let model) = destination {
                        Text(model.endpoint.absoluteString).font(.caption).textSelection(.enabled)
                        Text("The covered text will be sent to this address in batches.")
                    }
                    Divider()
                    Text(prepared.source.kind.label).font(.subheadline.weight(.semibold))
                    coverage("Read in full", .complete)
                    coverage("Read in part", .partial)
                    coverage("Unavailable", .missing)
                    if !prepared.isComplete {
                        Toggle("Summarize the available text", isOn: $allowingPartial)
                        Button("Check Coverage Again") { checkCoverage() }
                            .disabled(refreshTask != nil)
                    }
                    if refreshTask != nil { ProgressView("Checking text") }
                    if !prepared.hasText {
                        Text(ReaderAIBookSummary.Failure.noReadableText.localizedDescription)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .frame(minHeight: 180, idealHeight: 360)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Summarize") {
                    submit(prepared, allowingPartial)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!prepared.hasText || (!prepared.isComplete && !allowingPartial) || refreshTask != nil)
            }
            .padding(16)
        }
        .frame(idealWidth: 490)
        .onDisappear { refreshTask?.cancel() }
    }

    private func coverage(_ title: LocalizedStringKey, _ status: ReaderAIBookSummary.Coverage) -> some View {
        let ranges = prepared.ranges(status)
        return HStack(alignment: .top, spacing: 8) {
            Text(title)
            Text(ranges.isEmpty ? String(appLocalized: "None") : ranges).textSelection(.enabled)
        }
    }

    private func checkCoverage() {
        error = nil
        refreshTask = Task {
            defer { refreshTask = nil }
            do {
                let refreshed = try await refresh()
                try Task.checkCancellation()
                prepared = refreshed
                allowingPartial = false
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

@MainActor
final class ReaderBookAIWorkspace {
    typealias Key = ReaderAIConversationSource

    private struct PrivateSession {
        weak var conversation: ReaderBookAIConversation?
    }

    private var conversations: [Key: ReaderBookAIConversation] = [:]
    private var privateSessions: [PrivateSession] = []
    private var closed = false
    private let accountRevision = ReaderCloudController.shared.libraryRevision

    func conversation(for key: Key, isPrivate: Bool = false) -> ReaderBookAIConversation? {
        guard !closed else { return nil }
        if isPrivate {
            let conversation = ReaderBookAIConversation()
            privateSessions.removeAll { $0.conversation == nil }
            privateSessions.append(PrivateSession(conversation: conversation))
            return conversation
        }
        if let existing = conversations[key] { return existing }
        let conversation = ReaderBookAIConversation(source: key, accountRevision: accountRevision)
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
        var id = UUID()
        let excerpt: String?
        let answer: ReaderAIAnswer
        var citations: ReaderAICitationReview? = nil
        var currentScope: ReaderAICurrentText.Scope? = nil
        var question: String { answer.question }

        var history: ReaderAIQuestion.PriorTurn { .init(question: question, excerpt: excerpt, answer: answer.markdown) }
    }

    fileprivate struct RequestContext {
        let owner: UUID
        let draftQuestion: String
        let draftSelection: ReaderAITextPassage?
        let generation: Int?
        let parentID: UUID?
    }

    struct Submission {
        fileprivate let context: RequestContext
        let question: ReaderAIQuestion
    }

    struct SummarySubmission {
        fileprivate let context: RequestContext
        let prepared: ReaderAIBookSummary.Prepared
    }

    private struct Response {
        let answer: ReaderAIAnswer
        let citations: ReaderAICitationReview
        var excerpt: String? = nil
    }

    enum Destination {
        case local(modelID: String)
        case external(ReaderAIExternalModel)
    }

    private let id = UUID()
    private let source: ReaderAIConversationSource?
    private let accountRevision: UUID?
    var isPrivate: Bool { source == nil }
    var question = ""
    var selectedPassage: ReaderAITextPassage?
    var excerpt: String? { selectedPassage?.text }
    var modelName: String?
    var feedback: String?
    private(set) var turns: [Turn] = []
    private(set) var closed = false
    private(set) var history: ReaderAIConversationHistory?
    private(set) var selectedTurnID: UUID?
    private(set) var pendingTurn: ReaderAIRecordedTurn?
    private(set) var clearing = false
    private(set) var requestScope: ReaderAICurrentText.Scope?
    private(set) var summaryProgress: (completed: Int, total: Int)?
    private var startingBranch = false
    private var refreshID = UUID()
    private var requestID: UUID?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var library: ReaderLibrary?

    var running: Bool { requestID != nil }
    var canSend: Bool { !closed && !running && !clearing && pendingTurn == nil && (isPrivate || history != nil) }

    init(source: ReaderAIConversationSource, accountRevision: UUID) {
        self.source = source
        self.accountRevision = accountRevision
    }

    init() {
        source = nil
        accountRevision = nil
    }

    func refresh() async {
        guard !closed, let source, accountRevision == ReaderCloudController.shared.libraryRevision else { return }
        let id = UUID()
        refreshID = id
        do {
            let library = try await ReaderLibrary.shared.currentLibrary()
            let snapshot = try await library.aiConversation(source)
            guard !Task.isCancelled, !closed, refreshID == id,
                  accountRevision == ReaderCloudController.shared.libraryRevision else { return }
            self.library = library
            display(snapshot)
        } catch {
            guard !Task.isCancelled, !closed, refreshID == id else { return }
            switch error {
            case ReaderFailure.missingBook, ReaderAIConversationError.sourceUnavailable:
                stop()
                history = nil
                startingBranch = false
                selectedTurnID = nil
                pendingTurn = nil
                turns.removeAll()
                question = ""
                selectedPassage = nil
            default:
                break
            }
            feedback = error.localizedDescription
        }
    }

    func startConversation() {
        guard canSend, !isPrivate else { return }
        startingBranch = true
        selectedTurnID = nil
        turns.removeAll()
        question = ""
        selectedPassage = nil
        feedback = nil
    }

    func selectTurn(_ turn: UUID) {
        guard !running, !clearing, let history, history.contains(turn) else { return }
        startingBranch = false
        selectedTurnID = turn
        displayBranch(history)
    }

    private func display(_ snapshot: ReaderAIConversationHistory, selecting selection: UUID? = nil) {
        if let history {
            guard snapshot.generation >= history.generation else { return }
            if snapshot.generation == history.generation, snapshot.turns.count < history.turns.count { return }
            if snapshot.generation > history.generation {
                stop()
                startingBranch = false
                selectedTurnID = nil
                pendingTurn = nil
                question = ""
                selectedPassage = nil
            }
        }
        history = snapshot
        if let selection, snapshot.contains(selection) {
            startingBranch = false
            selectedTurnID = selection
        }
        // A library refresh must not reattach a new draft to the last saved branch.
        guard !startingBranch else { return }
        if selectedTurnID.map(snapshot.contains) != true { selectedTurnID = snapshot.heads.last?.id }
        displayBranch(snapshot)
    }

    private func displayBranch(_ snapshot: ReaderAIConversationHistory) {
        let previous = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
        turns = snapshot.branch(endingAt: selectedTurnID).compactMap { record in
            if let turn = previous[record.id] { return turn }
            guard let answer = ReaderAIAnswer(formalMarkdown: record.answer, question: record.question) else { return nil }
            return Turn(id: record.id, excerpt: nil, answer: answer, citations: record.citations, currentScope: record.currentScope)
        }
    }

    func prepareQuestion(source: ReaderAISource, currentText: ReaderAICurrentText? = nil,
                         bookPassages: [ReaderAITextPassage]? = nil, notePassages: [ReaderAITextPassage]? = nil) -> Submission? {
        guard canSend,
              let prepared = ReaderAIQuestion(source: source, question: question, selection: excerpt,
                                              history: turns.suffix(4).map(\.history),
                                              citableSelection: selectedPassage, currentText: currentText,
                                              bookPassages: bookPassages, notePassages: notePassages) else { return nil }
        return Submission(context: requestContext(), question: prepared)
    }

    func prepareSummary(_ prepared: ReaderAIBookSummary.Prepared) -> SummarySubmission? {
        guard canSend else { return nil }
        return SummarySubmission(context: requestContext(), prepared: prepared)
    }

    private func requestContext() -> RequestContext {
        RequestContext(owner: id, draftQuestion: question, draftSelection: selectedPassage,
                       generation: history?.generation, parentID: selectedTurnID)
    }

    @discardableResult
    func send(_ submission: Submission, to destination: Destination) -> Task<Void, Never>? {
        let submitted = submission.question
        return run(submission.context, to: destination, scope: submitted.currentScope, consumesDraft: true) { generate in
            let text = try await generate(submitted.messages, LocalChatOutputLimit.load())
            guard let answer = ReaderAIAnswer(completedMessage: text, question: submitted.question) else { return nil }
            let citations = ReaderAICitationReview(document: answer.document, passages: submitted.citationPassages)
            return Response(answer: answer, citations: citations, excerpt: submitted.currentScope == nil ? submitted.excerpt : nil)
        }
    }

    @discardableResult
    func summarize(_ submission: SummarySubmission, to destination: Destination, allowingPartial: Bool) -> Task<Void, Never>? {
        let prepared = submission.prepared
        let question = String(appLocalized: "Summarize This Book")
        let scope = ReaderAICurrentText.Scope(label: String(appLocalized: "Book Summary"), isPartial: !prepared.isComplete)
        let task = run(submission.context, to: destination, scope: scope, consumesDraft: false) { generate in
            let result = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: allowingPartial, question: question,
                progress: { completed, total in self.summaryProgress = (completed, total) }, generate: generate)
            return Response(answer: result.answer, citations: result.citations)
        }
        if task != nil { summaryProgress = (0, prepared.source.units.count) }
        return task
    }

    private func run(_ context: RequestContext, to destination: Destination, scope: ReaderAICurrentText.Scope?,
                     consumesDraft: Bool,
                     operation: @escaping @MainActor (ReaderAIBookSummary.Generate) async throws -> Response?) -> Task<Void, Never>? {
        guard context.owner == id, canSend, context.generation == history?.generation,
              context.parentID == selectedTurnID else { return nil }
        if case .external = destination, isPrivate { return nil }
        let id = UUID()
        requestID = id
        requestScope = scope
        feedback = nil
        let task = Task {
            defer {
                if requestID == id {
                    requestID = nil
                    requestScope = nil
                    summaryProgress = nil
                    request = nil
                }
            }
            do {
                let response = try await operation { input, limit in
                    try await self.validateRequest(id, generation: context.generation)
                    let messages = input.map { LocalChatMessage(role: $0.role, content: $0.content) }
                    let result: LocalChatResult
                    switch destination {
                    case .local(let modelID):
                        result = try await ChatGenerationService.generate(modelID: modelID, provider: .kernstride, messages: messages,
                                                                          maxLocalTokens: limit, reuseLocalPromptCache: !self.isPrivate,
                                                                          onUpdate: { _, _ in })
                    case .external(let model):
                        result = try await model.generate(messages: messages)
                    }
                    try Task.checkCancellation()
                    if !consumesDraft && result.finishReason == "length" { throw ReaderAIBookSummary.Failure.incompleteOutput }
                    return result.text
                }
                try await validateRequest(id, generation: context.generation)
                guard let response else {
                    feedback = String(appLocalized: "The model did not produce an answer.")
                    return
                }
                if let source, let generation = context.generation {
                    let record = ReaderAIRecordedTurn(id: UUID(), source: source, generation: generation, parentID: context.parentID,
                                                      createdAt: .now, question: response.answer.question, answer: response.answer.markdown,
                                                      citations: response.citations, currentScope: scope)
                    pendingTurn = record
                    try await save(record)
                } else {
                    turns.append(Turn(excerpt: response.excerpt, answer: response.answer, citations: response.citations, currentScope: scope))
                }
                guard requestID == id, !Task.isCancelled, consumesDraft else { return }
                if question.utf8.elementsEqual(context.draftQuestion.utf8) { question = "" }
                if selectedPassage == context.draftSelection { selectedPassage = nil }
            } catch {
                if case ReaderAIConversationError.changed = error { await refresh() }
                if requestID == id, !Task.isCancelled, !(error is CancellationError) { feedback = error.localizedDescription }
            }
        }
        request = task
        return task
    }

    private func validateRequest(_ id: UUID, generation: Int?) async throws {
        try Task.checkCancellation()
        guard requestID == id else { throw CancellationError() }
        if let source, let generation {
            guard let library, accountRevision == ReaderCloudController.shared.libraryRevision,
                  try await library.aiConversationGeneration(source) == generation else {
                throw ReaderAIConversationError.changed
            }
            guard requestID == id, accountRevision == ReaderCloudController.shared.libraryRevision else { throw CancellationError() }
            try Task.checkCancellation()
        }
    }

    func retryPendingSave() {
        guard !running, !clearing, !closed, let pendingTurn else { return }
        let id = UUID()
        requestID = id
        request = Task {
            defer {
                if requestID == id {
                    requestID = nil
                    request = nil
                }
            }
            do {
                try await save(pendingTurn)
                guard requestID == id, !Task.isCancelled else { return }
                if question.trimmingCharacters(in: .whitespacesAndNewlines) == pendingTurn.question { question = "" }
                feedback = nil
            } catch {
                if requestID == id, !Task.isCancelled { feedback = error.localizedDescription }
            }
        }
    }

    func discardPendingSave() { pendingTurn = nil }

    func noteDraft(for turn: Turn) -> ReaderAINoteDraft {
        .init(answer: turn.answer, source: source, review: turn.citations)
    }

    private func save(_ turn: ReaderAIRecordedTurn) async throws {
        guard !closed, let library, accountRevision == ReaderCloudController.shared.libraryRevision else { throw CancellationError() }
        let updated = try await library.saveAIConversationTurn(turn)
        guard !closed, accountRevision == ReaderCloudController.shared.libraryRevision else { return }
        ReaderCloudController.shared.requestSync()
        guard !Task.isCancelled else { return }
        pendingTurn = nil
        display(updated, selecting: turn.id)
    }

    func clearHistory() async {
        guard !closed, !clearing, let source, let library, let generation = history?.generation,
              accountRevision == ReaderCloudController.shared.libraryRevision else { return }
        stop()
        clearing = true
        defer { clearing = false }
        do {
            let snapshot = try await library.closeAIConversation(source, generation: generation)
            guard !closed, accountRevision == ReaderCloudController.shared.libraryRevision else { return }
            display(snapshot)
            feedback = nil
            ReaderCloudController.shared.requestSync()
        } catch {
            if !closed { feedback = error.localizedDescription }
        }
    }

    func stop() {
        requestID = nil
        requestScope = nil
        summaryProgress = nil
        request?.cancel()
        request = nil
    }

    func close() {
        stop()
        closed = true
        question = ""
        selectedPassage = nil
        turns.removeAll()
        history = nil
        pendingTurn = nil
        selectedTurnID = nil
        library = nil
        modelName = nil
        feedback = nil
    }
}

struct ReaderBookAIPanel: View {
    let book: ReaderBook
    var revisionID: String? = nil
    var pdfAccess: ReaderAIPDFAccess? = nil
    var openBook: (() -> Void)? = nil
    var readSelection: (() async -> ReaderAITextPassage?)? = nil
    var readCurrentText: (() -> ReaderAICurrentText?)? = nil
    var readBookPassages: (@MainActor (String) async throws -> [ReaderAITextPassage])? = nil
    var readSummarySource: (@MainActor () async throws -> ReaderAIBookSummary.Source)? = nil
    var openCitation: ((ReaderAICitationTarget) async -> Bool)? = nil

    private var access: ReaderAIPDFAccess {
        guard book.format == .pdf else { return .unrestricted }
        return pdfAccess ?? (book.requiresPassword ? .locked : .needsDocument)
    }

    private var remoteModelsOnly: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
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
            case .localOnly where remoteModelsOnly:
                ContentUnavailableView("AI Chat Unavailable", systemImage: "lock",
                                       description: Text("This PDF allows on-device AI only."))
            case .localOnly, .unrestricted:
                ReaderSourceAIPanel(
                    key: .book(book.generation, revision: (revisionID ?? book.pdfRevisionID ?? book.epubRevisionID)?.lowercased()),
                    source: .init(title: book.title, author: book.author, format: book.format.rawValue.uppercased()),
                    isPrivate: access == .localOnly,
                    remoteModelsOnly: remoteModelsOnly,
                    readSelection: readSelection,
                    readCurrentText: readCurrentText,
                    readBookPassages: readBookPassages,
                    readSummarySource: readSummarySource,
                    openCitation: openCitation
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
    var remoteModelsOnly = false
    var readNote: (@MainActor () async throws -> ReaderNoteRevision)? = nil
    var readSelection: (() async -> ReaderAITextPassage?)? = nil
    var readCurrentText: (() -> ReaderAICurrentText?)? = nil
    var readBookPassages: (@MainActor (String) async throws -> [ReaderAITextPassage])? = nil
    var readSummarySource: (@MainActor () async throws -> ReaderAIBookSummary.Source)? = nil
    var openCitation: ((ReaderAICitationTarget) async -> Bool)? = nil
    var appendToNote: (@MainActor (ReaderAINoteDraft, UUID) async throws -> Void)? = nil

    @Environment(\.readerBookAI) private var workspace
    @State private var active: (id: ConversationID, conversation: ReaderBookAIConversation)?

    private var conversationID: ConversationID? {
        workspace.map { ConversationID(workspace: ObjectIdentifier($0), source: key, isPrivate: isPrivate) }
    }

    var body: some View {
        Group {
            if let active, active.id == conversationID {
                ReaderSourceAIChat(source: source, conversation: active.conversation,
                                   remoteModelsOnly: remoteModelsOnly, readSelection: readSelection,
                                   readCurrentText: readCurrentText, readBookPassages: readBookPassages, readNote: readNote,
                                   readSummarySource: readSummarySource,
                                   openCitation: openCitation, appendToNote: appendToNote)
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
        let draft: ReaderAINoteDraft
        let destination: ReaderAIAnswerSaveView.Destination
        var titleModel: ReaderAIAnswerSaveView.TitleModel? = nil
        let writer: ReaderAIAnswerNoteWriter?
        let save: @MainActor (ReaderAIAnswerSaveView.Confirmation, UUID, UUID) async throws -> UUID
    }

    private struct SummaryPreview: Identifiable {
        let id = UUID()
        let submission: ReaderBookAIConversation.SummarySubmission
        let destination: ReaderBookAIConversation.Destination
        let modelName: String
    }

    let source: ReaderAISource
    @Bindable var conversation: ReaderBookAIConversation
    let remoteModelsOnly: Bool
    let readSelection: (() async -> ReaderAITextPassage?)?
    let readCurrentText: (() -> ReaderAICurrentText?)?
    let readBookPassages: (@MainActor (String) async throws -> [ReaderAITextPassage])?
    let readNote: (@MainActor () async throws -> ReaderNoteRevision)?
    let readSummarySource: (@MainActor () async throws -> ReaderAIBookSummary.Source)?
    let openCitation: ((ReaderAICitationTarget) async -> Bool)?
    let appendToNote: (@MainActor (ReaderAINoteDraft, UUID) async throws -> Void)?
    @Environment(\.readerAIAnswerNoteWriter) private var answerNoteWriter
    @State private var selectionRequest: Task<Void, Never>?
    @State private var citationRequest: Task<Void, Never>?
    @State private var sourcePreparation: Task<Void, Never>?
    @State private var summaryPreparation: Task<Void, Never>?
    @State private var preparingCoverage: (completed: Int, total: Int)?
    @State private var searchesBook = false
    @State private var models = LanguageModelStore.shared
    @State private var remoteModels: [LanguageModelSD] = []
    @AppStorage("readerLastRemoteModel") private var lastRemoteModel = ""
    @State private var modelConfigurationError: String?
    @State private var saveRequest: SaveRequest?
    @State private var externalRequest: ExternalRequest?
    @State private var summaryPreview: SummaryPreview?
    @State private var confirmingClear = false

    @State private var recording = false

    private var padReader: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && readCurrentText != nil
        #else
        false
        #endif
    }

    private var availableModels: [LanguageModelSD] {
        if remoteModelsOnly { return conversation.isPrivate ? [] : remoteModels }
        return models.models.filter { $0.isAvailable && (!conversation.isPrivate || $0.provider == .kernstride) }
    }

    private var selectedModel: LanguageModelSD? {
        availableModels.first { $0.name == conversation.modelName }
    }

    private var titleModel: ReaderAIAnswerSaveView.TitleModel? {
        if let model = selectedModel, model.isAvailable {
            if model.provider == .kernstride { return .local(model.requestModelID) }
            if let external = try? externalModel(for: model) { return .external(external) }
        }
        guard !remoteModelsOnly else { return nil }
        return models.models.first { $0.provider == .kernstride && $0.isAvailable }.map { .local($0.requestModelID) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(iOS)
            if padReader {
                padToolbar
                Divider()
            }
            #endif
            if conversation.turns.isEmpty {
                #if os(iOS)
                if padReader {
                    ScrollView {
                        EmptyConversaitonView(sendPrompt: { prompt in
                            conversation.question = prompt
                            if selectedModel != nil { sendQuestion() }
                        }, compact: true, model: selectedModel, reading: true)
                        .disabled(!conversation.canSend || !conversation.question.isEmpty || sourcePreparation != nil || summaryPreparation != nil || recording)
                    }
                    .defaultScrollAnchor(.center, for: .alignment)
                } else {
                    ContentUnavailableView("Ask AI", systemImage: "sparkles", description: Text(source.title))
                }
                #else
                ContentUnavailableView("Ask AI", systemImage: "sparkles", description: Text(source.title))
                #endif
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(conversation.turns) { turn in
                                VStack(alignment: .leading, spacing: 8) {
                                    #if os(iOS)
                                    if padReader {
                                        Text(turn.question).textSelection(.enabled)
                                            .padding(12).background(.regularMaterial, in: .rect(cornerRadius: 25))
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                        HStack(alignment: .top, spacing: 8) {
                                            ChatMessageView.assistantAvatar.resizable().scaledToFit()
                                                .frame(width: 24, height: 24)
                                                .clipShape(.rect(cornerRadius: 5)).accessibilityHidden(true)
                                            answerContent(turn)
                                        }
                                    } else {
                                        Text(turn.question).font(.headline).textSelection(.enabled)
                                        answerContent(turn)
                                    }
                                    #else
                                    Text(turn.question).font(.headline).textSelection(.enabled)
                                    answerContent(turn)
                                    #endif
                                    if let review = turn.citations { sources(review) }
                                    saveMenu(turn)
                                    if !conversation.isPrivate, turn.id != conversation.selectedTurnID {
                                        Button("Continue from This Answer") { conversation.selectTurn(turn.id) }
                                            .buttonStyle(.borderless)
                                            .disabled(conversation.running || conversation.clearing)
                                    }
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

            if !padReader { Divider() }
            composer.padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $saveRequest) { request in
            ReaderAIAnswerSaveView(answer: request.draft.answer, destination: request.destination,
                                   references: request.draft.verifiedReferences, titleModel: request.titleModel,
                                   operationID: request.id, writer: request.writer) { confirmation, operation in
                try await request.save(confirmation, operation, request.revisionID)
            }
        }
        .sheet(item: $externalRequest) { request in
            ReaderAIExternalQuestionView(question: request.submission.question, model: request.model) {
                conversation.send(request.submission, to: .external(request.model))
            }
        }
        .sheet(item: $summaryPreview) { preview in
            ReaderAISummaryPreview(
                prepared: preview.submission.prepared, modelName: preview.modelName, destination: preview.destination,
                refresh: {
                    guard let readSummarySource else { throw ReaderAIBookSummary.Failure.sourceChanged }
                    let source = try await readSummarySource()
                    guard source.fingerprint == preview.submission.prepared.source.fingerprint else {
                        throw ReaderAIBookSummary.Failure.sourceChanged
                    }
                    return try await ReaderAIBookSummary.prepare(source)
                },
                submit: { prepared, partial in
                    let submission = ReaderBookAIConversation.SummarySubmission(context: preview.submission.context, prepared: prepared)
                    conversation.summarize(submission, to: preview.destination, allowingPartial: partial)
                }
            )
        }
        .confirmationDialog("Clear This Conversation?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Conversation", role: .destructive) { Task { await conversation.clearHistory() } }
        }
        .onChange(of: conversation.history?.generation) { _, _ in
            externalRequest = nil
            summaryPreview = nil
            summaryPreparation?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await conversation.refresh() }
        }
        .onDisappear {
            selectionRequest?.cancel()
            citationRequest?.cancel()
            sourcePreparation?.cancel()
            summaryPreparation?.cancel()
            summaryPreview = nil
            externalRequest = nil
        }
        .task { await conversation.refresh() }
        .task {
            if remoteModelsOnly {
                refreshRemoteModels(restoringPreference: true)
                return
            }
            do {
                if models.models.isEmpty { try await models.loadModels() }
                guard !Task.isCancelled, !conversation.closed else { return }
                if selectedModel == nil {
                    let preferredLocal = models.selectedModel.flatMap { $0.provider == .kernstride ? $0 : nil }
                    conversation.modelName = preferredLocal?.name ?? models.models.first { $0.provider == .kernstride && $0.isAvailable }?.name
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, !conversation.closed { conversation.feedback = error.localizedDescription }
            }
        }
        .onChange(of: models.models.map(\.displayName)) { _, _ in
            if remoteModelsOnly { refreshRemoteModels() }
        }
    }

    private func refreshRemoteModels(restoringPreference: Bool = false) {
        guard !Task.isCancelled, !conversation.closed else { return }
        do {
            remoteModels = try models.configuredRemoteModels()
            modelConfigurationError = nil
        } catch {
            remoteModels = []
            modelConfigurationError = error.localizedDescription
        }
        if restoringPreference || selectedModel == nil {
            conversation.modelName = remoteModels.first { $0.name == lastRemoteModel }?.name ?? selectedModel?.name
        }
    }

    private func externalModel(for model: LanguageModelSD) throws -> ReaderAIExternalModel? {
        guard let external = try ReaderAIExternalModel(model: model) else { return nil }
        if remoteModelsOnly, let host = external.endpoint.host, OpenAIConfiguration.isLoopbackHost(host) { return nil }
        return external
    }

    @ViewBuilder
    private func sources(_ review: ReaderAICitationReview) -> some View {
        ForEach(review.verifiedReferences) { reference in
            let target = reference.target
            let marker = "S\(reference.number)"
            if let openCitation {
                Button {
                    citationRequest = Task {
                        defer { citationRequest = nil }
                        let opened = await openCitation(target)
                        guard !Task.isCancelled, !conversation.closed else { return }
                        conversation.feedback = opened ? nil : String(appLocalized: "Open the cited version to find this source. The text could not be verified in this view.")
                    }
                } label: {
                    Label("\(marker) · \(target.label)", systemImage: "text.quote")
                }
                .buttonStyle(.borderless)
                .disabled(citationRequest != nil)
            } else {
                Label("\(marker) · \(target.label)", systemImage: "text.quote")
            }
        }
        if openCitation == nil, !review.verifiedReferences.isEmpty {
            Text("Open the book to view these sources.").font(.caption).foregroundStyle(.secondary)
        }
        if review.hasMismatchedQuote {
            Text("A quotation does not match the source.").font(.caption).foregroundStyle(.secondary)
        }
        if review.hasUnsupportedText {
            Text(review.verifiedReferences.isEmpty ? "No source citation was verified." : "Some answer text has no verified source citation.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func saveMenu(_ turn: ReaderBookAIConversation.Turn) -> some View {
        if !conversation.isPrivate, answerNoteWriter != nil || appendToNote != nil {
            Menu("Save Answer", systemImage: "square.and.pencil") {
                if let appendToNote {
                    Button("Append to This Note") {
                        let draft = conversation.noteDraft(for: turn)
                        guard case .note(let noteID) = draft.source else { return }
                        saveRequest = SaveRequest(draft: draft, destination: .currentNote(source.title), writer: answerNoteWriter) { _, id, _ in
                            try await appendToNote(draft, id)
                            return noteID
                        }
                    }
                }
                if let answerNoteWriter {
                    Button("Save as New Note") {
                        let draft = conversation.noteDraft(for: turn)
                        saveRequest = SaveRequest(draft: draft, destination: .newNote, titleModel: titleModel,
                                                  writer: answerNoteWriter) { confirmation, id, revision in
                            guard case .newNote(let title, let notebookID) = confirmation else { throw ReaderNoteError.unavailable }
                            return try await answerNoteWriter.save(draft, title: title, notebookID: notebookID,
                                                                   noteID: id, revisionID: revision)
                        }
                    }
                    Button("Append to Existing Note") {
                        let draft = conversation.noteDraft(for: turn)
                        saveRequest = SaveRequest(draft: draft, destination: .existingNote, writer: answerNoteWriter) { confirmation, id, _ in
                            guard case .existingNote(let noteID) = confirmation else { throw ReaderNoteError.unavailable }
                            return try await answerNoteWriter.append(draft, to: noteID, operation: id)
                        }
                    }
                }
            }
        }
    }

    private func sendQuestion() {
        guard let model = selectedModel, conversation.canSend, sourcePreparation == nil, summaryPreparation == nil else { return }
        if let readNote {
            preparePassages(with: model) { question in
                let revision = try await readNote()
                let passages = ReaderAINoteEvidence.passages(in: revision, question: question)
                guard !passages.isEmpty else { throw ReaderNoteError.noReadableText }
                return (.init(title: revision.title, noteMarkdown: revision.markdown), passages)
            }
            return
        }
        var currentText: ReaderAICurrentText?
        if conversation.selectedPassage == nil {
            if searchesBook, let readBookPassages {
                preparePassages(with: model) { question in (source, try await readBookPassages(question)) }
                return
            }
            if let readCurrentText {
                guard let text = readCurrentText() else {
                    conversation.feedback = String(appLocalized: "No readable text in the current page or section. Choose another page or select text.")
                    return
                }
                currentText = text
            }
        }
        guard let submission = conversation.prepareQuestion(source: source, currentText: currentText) else { return }
        send(submission, with: model)
    }

    private func preparePassages(with model: LanguageModelSD,
                                 read: @escaping @MainActor (String) async throws -> (ReaderAISource, [ReaderAITextPassage])) {
        let question = conversation.question
        let generation = conversation.history?.generation
        let parent = conversation.selectedTurnID
        conversation.feedback = nil
        sourcePreparation = Task {
            defer { sourcePreparation = nil }
            do {
                let (source, passages) = try await read(question)
                try Task.checkCancellation()
                let note = source.noteMarkdown != nil
                guard !conversation.closed, conversation.history?.generation == generation,
                      conversation.selectedTurnID == parent, conversation.selectedPassage == nil,
                      conversation.question.utf8.elementsEqual(question.utf8),
                      let submission = conversation.prepareQuestion(source: source, bookPassages: note ? nil : passages,
                                                                    notePassages: note ? passages : nil) else { return }
                send(submission, with: model)
            } catch is CancellationError {
                if !Task.isCancelled, !conversation.closed {
                    conversation.feedback = String(appLocalized: "The search source changed. Try the question again.")
                }
            } catch {
                if !Task.isCancelled, !conversation.closed { conversation.feedback = error.localizedDescription }
            }
        }
    }

    private func send(_ submission: ReaderBookAIConversation.Submission, with model: LanguageModelSD) {
        if model.provider == .kernstride {
            conversation.send(submission, to: .local(modelID: model.requestModelID))
            return
        }
        guard !conversation.isPrivate else { return }
        do {
            guard let external = try externalModel(for: model) else {
                conversation.feedback = String(appLocalized: "This model is unavailable. Choose another model.")
                return
            }
            externalRequest = ExternalRequest(submission: submission, model: external)
        } catch {
            conversation.feedback = error.localizedDescription
        }
    }

    private func prepareSummary() {
        guard let readSummarySource, let model = selectedModel, conversation.canSend,
              summaryPreparation == nil, sourcePreparation == nil else { return }
        let destination: ReaderBookAIConversation.Destination
        do {
            if model.provider == .kernstride { destination = .local(modelID: model.requestModelID) }
            else if !conversation.isPrivate, let external = try externalModel(for: model) { destination = .external(external) }
            else { return }
        } catch {
            conversation.feedback = error.localizedDescription
            return
        }
        let modelName = model.displayName
        let generation = conversation.history?.generation
        conversation.feedback = nil
        summaryPreparation = Task {
            defer {
                summaryPreparation = nil
                preparingCoverage = nil
            }
            do {
                let source = try await readSummarySource()
                let prepared = try await ReaderAIBookSummary.prepare(source) { completed, total in
                    preparingCoverage = (completed, total)
                }
                try Task.checkCancellation()
                guard conversation.history?.generation == generation, let submission = conversation.prepareSummary(prepared) else { return }
                summaryPreview = SummaryPreview(submission: submission, destination: destination, modelName: modelName)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, !conversation.closed { conversation.feedback = error.localizedDescription }
            }
        }
    }

    private func scopeLabel(_ scope: ReaderAICurrentText.Scope) -> some View {
        Group {
            if scope.isPartial { Text("\(scope.label) · Partial text") }
            else { Text(scope.label) }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func answerContent(_ turn: ReaderBookAIConversation.Turn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let scope = turn.currentScope { scopeLabel(scope) }
            ReaderMarkdownAnswerView(document: turn.answer.document)
        }
    }

    #if os(iOS)
    private var padToolbar: some View {
        HStack(spacing: 10) {
            if let first = conversation.turns.first {
                Text(first.question).lineLimit(1)
            } else {
                Text("New Conversation").lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("New Conversation", systemImage: "plus.bubble") { conversation.startConversation() }
                .disabled(!conversation.canSend || conversation.turns.isEmpty || !conversation.question.isEmpty)
            Menu("Conversation History", systemImage: "clock.arrow.circlepath") {
                if let history = conversation.history {
                    ForEach(history.heads.reversed()) { head in
                        Button(String(head.question.prefix(72))) { conversation.selectTurn(head.id) }
                    }
                    Divider()
                    Button("Clear Conversation", role: .destructive) { confirmingClear = true }
                }
            }
            .disabled(conversation.history?.heads.isEmpty != false || !conversation.canSend)
        }
        .disabled(sourcePreparation != nil || summaryPreparation != nil || selectionRequest != nil || recording)
        .font(.headline).labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    @ViewBuilder
    private var padModelMenu: some View {
        if availableModels.isEmpty {
            modelPicker
        } else {
            Menu {
                modelPicker.pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Group {
                        if let selectedModel { Text(verbatim: selectedModel.displayName) }
                        else { Text("Choose a Model") }
                    }
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .minimumScaleFactor(0.85)
                    Image(systemName: "chevron.up.chevron.down").font(.caption).fixedSize()
                }
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .disabled(conversation.running || sourcePreparation != nil)
            .accessibilityIdentifier("ReaderChatComposerModel")
        }
    }

    private var padInput: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Ask about this page or section", text: $conversation.question, axis: .vertical)
                .lineLimit(2...7).textFieldStyle(.plain)
                .disabled(conversation.running || conversation.clearing || sourcePreparation != nil)
            HStack(spacing: 8) {
                Menu {
                    selectionAction
                    if readSummarySource != nil { summaryAction }
                    if readBookPassages != nil, conversation.excerpt == nil { scopePicker }
                } label: {
                    Image(systemName: "plus").frame(width: 28, height: 32)
                }
                .accessibilityLabel("Question Scope")
                padModelMenu
                    .frame(maxWidth: .infinity, alignment: .trailing)
                RecordingView(isRecording: $recording) { conversation.question = $0 }
                    .disabled(conversation.running || sourcePreparation != nil || summaryPreparation != nil)
                    .frame(width: 28)
                sendAction.font(.title).fixedSize().disabled(recording)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)) }
    }
    #endif

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !padReader {
                ViewThatFits(in: .horizontal) {
                    HStack { modelPicker; Spacer(minLength: 8); selectionAction; conversationMenu }
                    VStack(alignment: .leading, spacing: 8) { modelPicker; selectionAction; conversationMenu }
                }
            }
            if conversation.isPrivate {
                Text("Protected PDF. This chat runs on this device and is cleared when closed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !padReader, readSummarySource != nil { summaryAction }
            if let excerpt = conversation.excerpt {
                HStack {
                    Label(excerpt, systemImage: "quote.opening").font(.caption).lineLimit(2)
                    Spacer()
                    Button("Remove Selected Text", systemImage: "xmark") { conversation.selectedPassage = nil }
                        .labelStyle(.iconOnly)
                }
            } else {
                if !padReader, readBookPassages != nil { scopePicker }
                if let scope = conversation.requestScope {
                    scopeLabel(scope)
                } else if sourcePreparation != nil {
                    ProgressView("Finding passages").font(.caption)
                } else if searchesBook, readBookPassages != nil {
                    Text("Uses matching passages from this version").font(.caption).foregroundStyle(.secondary)
                } else if readCurrentText != nil && !padReader {
                    Text("Uses the current page or section when sent").font(.caption).foregroundStyle(.secondary)
                } else if readNote != nil {
                    Text("Uses saved paragraphs from this note")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !padReader {
                    Text("Book details as context").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let modelConfigurationError { Text(modelConfigurationError).font(.caption).foregroundStyle(.secondary) }
            if let feedback = conversation.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
            if let progress = preparingCoverage {
                ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                    Text("Checking text (\(progress.completed) of \(progress.total))").font(.caption)
                }
            } else if let progress = conversation.summaryProgress {
                ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                    if progress.completed == progress.total { Text("Combining summaries").font(.caption) }
                    else { Text("Summarizing (\(progress.completed) of \(progress.total))").font(.caption) }
                }
            }
            if !conversation.isPrivate, conversation.history == nil {
                Button("Reload Conversation") { Task { await conversation.refresh() } }
            }
            if conversation.pendingTurn != nil, !conversation.running {
                HStack {
                    Button("Retry Saving Answer", action: conversation.retryPendingSave)
                    Button("Discard Unsaved Answer", action: conversation.discardPendingSave)
                }
            }
            #if os(iOS)
            if padReader { padInput } else { standardInput }
            #else
            standardInput
            #endif
        }
        .background(.background)
    }

    private var summaryAction: some View {
        Button("Summarize Book", systemImage: "book") { prepareSummary() }
            .disabled(!conversation.canSend || selectedModel == nil || sourcePreparation != nil || summaryPreparation != nil)
    }

    private var scopePicker: some View {
        Picker("Question Scope", selection: $searchesBook) {
            Text("Current Page or Section").tag(false)
            Text("Search This Book").tag(true)
        }
        .disabled(conversation.running || sourcePreparation != nil)
    }

    @ViewBuilder
    private var sendAction: some View {
        if let summaryPreparation {
            Button("Stop", systemImage: "stop.circle", action: summaryPreparation.cancel).labelStyle(.iconOnly)
        } else if let sourcePreparation {
            Button("Stop", systemImage: "stop.circle", action: sourcePreparation.cancel).labelStyle(.iconOnly)
        } else if conversation.running {
            Button("Stop", systemImage: "stop.circle", action: conversation.stop).labelStyle(.iconOnly)
        } else {
            Button("Send", systemImage: "arrow.up.circle.fill") {
                sendQuestion()
            }
            .labelStyle(.iconOnly)
            .disabled(!conversation.canSend || selectedModel == nil
                      || conversation.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var standardInput: some View {
        HStack(alignment: .bottom) {
            TextField("Ask a question", text: $conversation.question, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .disabled(conversation.running || conversation.clearing || sourcePreparation != nil)
            sendAction
        }
    }

    @ViewBuilder
    private var conversationMenu: some View {
        if let history = conversation.history, !history.turns.isEmpty {
            Menu("Conversation", systemImage: "ellipsis.circle") {
                if history.heads.count > 1 || history.heads.first?.id != conversation.selectedTurnID {
                    ForEach(history.heads) { head in
                        Button(String(head.question.prefix(72))) { conversation.selectTurn(head.id) }
                    }
                    Divider()
                }
                Button("Clear Conversation", role: .destructive) { confirmingClear = true }
            }
            .labelStyle(.iconOnly)
            .disabled(conversation.running || conversation.clearing || sourcePreparation != nil)
        }
    }

    @ViewBuilder
    private var modelPicker: some View {
        if availableModels.isEmpty {
            if remoteModelsOnly {
                Text("Configure a remote model in Settings").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(conversation.isPrivate ? "No Local Model Available" : "No AI Model Available")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Picker("AI Model", selection: Binding<String?>(get: { conversation.modelName }, set: { name in
                conversation.modelName = name
                if remoteModelsOnly, let name, remoteModels.contains(where: { $0.name == name }) {
                    lastRemoteModel = name
                }
            })) {
                if selectedModel == nil {
                    Text("Choose a Model").tag(nil as String?)
                }
                ForEach(availableModels, id: \.name) { model in Text(model.displayName).tag(Optional(model.name)) }
            }
            .labelsHidden()
            .disabled(conversation.running || sourcePreparation != nil)
        }
    }

    @ViewBuilder
    private var selectionAction: some View {
        if let readSelection {
            Button("Use Selection", systemImage: "text.quote") {
                selectionRequest = Task {
                    defer { selectionRequest = nil }
                    let selected = await readSelection()
                    guard !Task.isCancelled, !conversation.closed else { return }
                    guard let selected, !selected.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        conversation.feedback = String(appLocalized: "Select text in the book first.")
                        return
                    }
                    guard selected.text.count <= ReaderAICurrentText.maximumCharacters else {
                        conversation.feedback = String(appLocalized: "Select less text before asking a question.")
                        return
                    }
                    conversation.feedback = nil
                    conversation.selectedPassage = selected
                }
            }
            .disabled(selectionRequest != nil || conversation.running || sourcePreparation != nil)
        }
    }
}
