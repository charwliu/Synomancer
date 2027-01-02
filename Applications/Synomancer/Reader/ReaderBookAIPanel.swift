import Observation
import SwiftUI

extension EnvironmentValues {
    @Entry var readerBookAI: ReaderBookAIWorkspace? = nil
}

struct ReaderAISummaryPreview: View {
    @State var prepared: ReaderAIBookSummary.Prepared
    let modelName: String
    let endpoint: URL?
    let refresh: @MainActor () async throws -> ReaderAIBookSummary.Prepared
    let submit: (ReaderAIBookSummary.Prepared, Bool, ReaderAIBookSummary.Mode) -> Void

    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.dismissReaderSummary) private var dismissReaderSummary
    #endif
    @State private var allowingPartial = false
    @State private var mode: ReaderAIBookSummary.Mode
    @State private var refreshTask: Task<Void, Never>?
    @State private var error: String?
    @State private var previewError: String?

    init(prepared: ReaderAIBookSummary.Prepared, modelName: String, endpoint: URL?,
         refresh: @escaping @MainActor () async throws -> ReaderAIBookSummary.Prepared,
         submit: @escaping (ReaderAIBookSummary.Prepared, Bool, ReaderAIBookSummary.Mode) -> Void) {
        self.prepared = prepared
        self.modelName = modelName
        self.endpoint = endpoint
        self.refresh = refresh
        self.submit = submit
        _mode = State(initialValue: ReaderAIBookSummary.supportsLocalModes(local: endpoint == nil) ? .whole : .full)
    }

    private func close() {
        #if os(macOS)
        if let dismissReaderSummary {
            dismissReaderSummary()
            return
        }
        #endif
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Summarize Book").font(.headline)
                    Text(prepared.source.title).textSelection(.enabled)
                    Text(modelName).font(.subheadline)
                    if let endpoint {
                        Text(endpoint.absoluteString).font(.caption).textSelection(.enabled)
                        Text("Text will be sent to this address in chapter order. Long chapters are split into smaller requests.")
                    }
                    if ReaderAIBookSummary.supportsLocalModes(local: endpoint == nil) {
                        Picker("Summary Mode", selection: $mode) {
                            Text("Whole Book (512K)").tag(ReaderAIBookSummary.Mode.whole)
                            Text("Batched Summary").tag(ReaderAIBookSummary.Mode.full)
                            if !prepared.quickSections.isEmpty { Text("Quick Summary").tag(ReaderAIBookSummary.Mode.quick) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 520, alignment: .leading)
                        .onChange(of: mode) { previewError = nil }
                    }
                    Divider()
                    Text(prepared.source.kind.label).font(.subheadline.weight(.semibold))
                    coverage("Read in full", .complete)
                    coverage("Read in part", .partial)
                    coverage("Unavailable", .missing)
                    if prepared.coverage.contains(.contents) { coverage("Contents omitted", .contents) }
                    if prepared.coverage.contains(.frontMatter) { coverage("Copyright pages omitted", .frontMatter) }
                    if prepared.coverage.contains(.backMatter) { coverage("References and index omitted", .backMatter) }
                    if !prepared.isComplete {
                        Toggle("Summarize the available text", isOn: $allowingPartial)
                    }
                    if !prepared.isComplete || previewError != nil {
                        Button("Check Coverage Again") { checkCoverage() }
                            .disabled(refreshTask != nil)
                    }
                    if refreshTask != nil { ProgressView("Checking text") }
                    if prepared.hasText {
                        Divider()
                        if mode == .quick {
                            Text("Quick Summary uses up to three selected passages per section with the local model.")
                                .font(.subheadline)
                            ReaderAIQuickSummaryPreview(prepared: prepared).id(prepared.id)
                        } else {
                            if mode == .whole {
                                Text("Whole Book uses all readable text in one local request. The 512K context includes the response budget.")
                                    .font(.subheadline)
                            }
                            Group {
                                if endpoint != nil {
                                    Text("Text to Send")
                                } else {
                                    Text("Text to Summarize")
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            ReaderAISummaryTextPreview(prepared: prepared) { previewError = $0.localizedDescription }
                                .id(prepared.id)
                        }
                    } else {
                        Text(ReaderAIBookSummary.Failure.noReadableText.localizedDescription)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
                    if let previewError { Text(previewError).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: 960, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button(mode == .quick ? LocalizedStringKey("Run Quick Summary") : LocalizedStringKey("Summarize")) {
                    submit(prepared, allowingPartial, mode)
                    close()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!prepared.hasText || (!prepared.isComplete && !allowingPartial) || refreshTask != nil || previewError != nil)
            }
            .frame(maxWidth: 960)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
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
                if mode == .quick, refreshed.quickSections.isEmpty { mode = .whole }
                allowingPartial = false
                previewError = nil
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct ReaderAIQuickSummaryPreview: View {
    let prepared: ReaderAIBookSummary.Prepared
    @State private var section = 0

    var body: some View {
        let sections = prepared.quickSections
        VStack(alignment: .leading, spacing: 8) {
            Picker("Selected source passages", selection: $section) {
                ForEach(sections.indices, id: \.self) { index in
                    Text(sections[index].label).tag(index)
                }
            }
            .pickerStyle(.menu)
            if sections.indices.contains(section) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(sections[section].excerpts.enumerated()), id: \.offset) { _, excerpt in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(prepared.source.units[excerpt.unit].label).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: excerpt.text).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

extension View {
    @MainActor func readerSummaryPreview<Item: Identifiable>(item: Binding<Item?>,
                                                              preview: @escaping (Item) -> ReaderAISummaryPreview) -> some View {
        #if os(macOS)
        modifier(ReaderSummaryPresenter(item: item, preview: preview))
        #else
        fullScreenCover(item: item, content: preview)
        #endif
    }
}

#if os(macOS)
extension EnvironmentValues {
    @Entry var readerSummaryHost: ReaderSummaryHost? = nil
    @Entry var dismissReaderSummary: (() -> Void)? = nil
}

@MainActor @Observable
final class ReaderSummaryHost {
    struct Presentation: Identifiable {
        let id: UUID
        let preview: ReaderAISummaryPreview
        let close: () -> Void
    }

    var presentation: Presentation?
}

struct ReaderSummaryHostView: ViewModifier {
    @State private var host = ReaderSummaryHost()

    func body(content: Content) -> some View {
        content
            .environment(\.readerSummaryHost, host)
            .disabled(host.presentation != nil)
            .accessibilityHidden(host.presentation != nil)
            .overlay {
                if let presentation = host.presentation {
                    presentation.preview
                        .environment(\.dismissReaderSummary, presentation.close)
                        .id(presentation.id)
                }
            }
    }
}

private struct ReaderSummaryPresenter<Item: Identifiable>: ViewModifier {
    @Binding var item: Item?
    let preview: (Item) -> ReaderAISummaryPreview
    @Environment(\.readerSummaryHost) private var host
    @State private var presenterID = UUID()

    func body(content: Content) -> some View {
        if let host {
            content
                .onChange(of: item?.id, initial: true) {
                    if let item {
                        let selection = $item
                        host.presentation = .init(id: presenterID, preview: preview(item), close: { [weak host] in
                            host?.presentation = nil
                            selection.wrappedValue = nil
                        })
                    } else if host.presentation?.id == presenterID {
                        host.presentation = nil
                    }
                }
                .onDisappear {
                    if host.presentation?.id == presenterID { host.presentation = nil }
                }
        } else {
            content.sheet(item: $item) { item in
                preview(item).frame(minWidth: 600, minHeight: 520)
            }
        }
    }
}
#endif

private struct ReaderAISummaryTextPreview: View {
    let prepared: ReaderAIBookSummary.Prepared
    let onFailure: (Error) -> Void

    @State private var position = 0
    @State private var loaded: (index: Int, passages: [String])?
    @State private var failedUnit: Int?

    var body: some View {
        let units = prepared.readableUnits
        let index = units[position]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { position -= 1 } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel(prepared.source.kind == .pages ? Text("Previous Page") : Text("Previous Chapter"))
                .disabled(position == 0)

                Picker(prepared.source.kind.label, selection: $position) {
                    ForEach(units.indices, id: \.self) { position in
                        Text(prepared.source.units[units[position]].label).tag(position)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .lineLimit(1)

                Button { position += 1 } label: {
                    Image(systemName: "chevron.right")
                }
                .accessibilityLabel(prepared.source.kind == .pages ? Text("Next Page") : Text("Next Chapter"))
                .disabled(position == units.count - 1)
            }

            if let loaded, loaded.index == index {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(loaded.passages.indices, id: \.self) { offset in
                        Text(verbatim: loaded.passages[offset])
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if failedUnit != index {
                ProgressView("Loading…")
            }
        }
        .task(id: index) {
            do {
                let passages = try await prepared.reviewedText(in: index)
                try Task.checkCancellation()
                loaded = (index, passages)
            } catch {
                guard !Task.isCancelled else { return }
                failedUnit = index
                onFailure(error)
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
        let draftAttachmentID: UUID?
        let generation: Int?
        let parentID: UUID?
    }

    struct Attachment {
        let id = UUID()
        let preview: Image
        let bytes: Data
    }

    struct Submission {
        fileprivate let context: RequestContext
        let question: ReaderAIQuestion
        let image: Data?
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

        var endpoint: URL? {
            if case .external(let model) = self { return model.endpoint }
            return nil
        }
    }

    private let id = UUID()
    private let source: ReaderAIConversationSource?
    private let accountRevision: UUID?
    var isPrivate: Bool { source == nil }
    var question = ""
    var selectedPassage: ReaderAITextPassage?
    var attachment: Attachment?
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
    private(set) var summaryProgress: (completed: Int, total: Int, mode: ReaderAIBookSummary.Mode)?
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
                attachment = nil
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
        attachment = nil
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
                attachment = nil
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
        return Submission(context: requestContext(), question: prepared, image: attachment?.bytes)
    }

    func prepareSummary(_ prepared: ReaderAIBookSummary.Prepared) -> SummarySubmission? {
        guard canSend else { return nil }
        return SummarySubmission(context: requestContext(), prepared: prepared)
    }

    private func requestContext() -> RequestContext {
        RequestContext(owner: id, draftQuestion: question, draftSelection: selectedPassage, draftAttachmentID: attachment?.id,
                       generation: history?.generation, parentID: selectedTurnID)
    }

    @discardableResult
    func send(_ submission: Submission, to destination: Destination) -> Task<Void, Never>? {
        let submitted = submission.question
        if submission.image != nil, case .external = destination { return nil }
        return run(submission.context, to: destination, scope: submitted.currentScope,
                   consumesDraft: true, image: submission.image) { generate in
            let text = try await generate(submitted.messages, LocalChatOutputLimit.load())
            guard let answer = ReaderAIAnswer(completedMessage: text, question: submitted.question) else { return nil }
            let citations = ReaderAICitationReview(document: answer.document, passages: submitted.citationPassages)
            return Response(answer: answer, citations: citations, excerpt: submitted.currentScope == nil ? submitted.excerpt : nil)
        }
    }

    @discardableResult
    func summarize(_ submission: SummarySubmission, to destination: Destination, allowingPartial: Bool,
                   mode: ReaderAIBookSummary.Mode) -> Task<Void, Never>? {
        guard !mode.usesLocalModel || ReaderAIBookSummary.supportsLocalModes(local: destination.endpoint == nil) else {
            feedback = ReaderAIBookSummary.Failure.summaryRequiresLocalModel.localizedDescription
            return nil
        }
        let prepared = submission.prepared
        let question = mode.question
        let scope = ReaderAICurrentText.Scope(label: mode == .quick ? String(appLocalized: "Quick Summary") : String(appLocalized: "Book Summary"),
                                              isPartial: !prepared.isComplete)
        let task = run(submission.context, to: destination, scope: scope, consumesDraft: false,
                       frameReasoning: mode != .quick, contextCapacity: mode.contextCapacity) { generate in
            let result = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: allowingPartial, question: question,
                mode: mode, progress: { completed, total in self.summaryProgress = (completed, total, mode) }, generate: generate)
            return Response(answer: result.answer, citations: result.citations)
        }
        if task != nil {
            let total = switch mode {
            case .whole: prepared.readableUnits.count
            case .full: prepared.source.units.count
            case .quick: prepared.quickSections.count
            }
            summaryProgress = (0, total, mode)
        }
        return task
    }

    private func run(_ context: RequestContext, to destination: Destination, scope: ReaderAICurrentText.Scope?,
                     consumesDraft: Bool, image: Data? = nil, frameReasoning: Bool = true, contextCapacity: Int? = nil,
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
                    var messages = input.map { LocalChatMessage(role: $0.role, content: $0.content) }
                    if let image, let lastQuestion = messages.lastIndex(where: { $0.role == "user" }) {
                        messages[lastQuestion].image = image
                    }
                    let result: LocalChatResult
                    switch destination {
                    case .local(let modelID):
                        result = try await ChatGenerationService.generate(modelID: modelID, provider: .kernstride, messages: messages,
                                                                          maxLocalTokens: limit, reuseLocalPromptCache: !self.isPrivate,
                                                                          frameReasoning: frameReasoning,
                                                                          localContextCapacity: contextCapacity,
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
                if attachment?.id == context.draftAttachmentID { attachment = nil }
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
        attachment = nil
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

    private var selectedModelAcceptsImages: Bool {
        selectedModel?.provider == .kernstride && selectedModel?.supportsImages == true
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
            conversationToolbar
            ChatPanel {
                if conversation.turns.isEmpty {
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
                } else {
                    ChatTranscript(items: conversation.turns, row: turnRow)
                }
            } composer: {
                composer.padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $saveRequest) { request in
            ReaderAIAnswerSaveView(answer: request.draft.answer, destination: request.destination,
                                   references: request.draft.verifiedReferences, titleModel: request.titleModel,
                                   operationID: request.id, writer: request.writer) { confirmation, operation in
                try await request.save(confirmation, operation, request.revisionID)
            }
        }
        .readerSummaryPreview(item: $summaryPreview) { preview in
            ReaderAISummaryPreview(
                prepared: preview.submission.prepared, modelName: preview.modelName, endpoint: preview.destination.endpoint,
                refresh: {
                    guard let readSummarySource else { throw ReaderAIBookSummary.Failure.sourceChanged }
                    let source = try await readSummarySource()
                    guard source.fingerprint == preview.submission.prepared.source.fingerprint else {
                        throw ReaderAIBookSummary.Failure.sourceChanged
                    }
                    let includeQuick = ReaderAIBookSummary.supportsLocalModes(local: preview.destination.endpoint == nil)
                    return try await ReaderAIBookSummary.prepare(source, includeQuick: includeQuick)
                },
                submit: { prepared, partial, mode in
                    let submission = ReaderBookAIConversation.SummarySubmission(context: preview.submission.context, prepared: prepared)
                    conversation.summarize(submission, to: preview.destination, allowingPartial: partial, mode: mode)
                }
            )
        }
        .confirmationDialog("Clear This Conversation?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Conversation", role: .destructive) { Task { await conversation.clearHistory() } }
        }
        .onChange(of: conversation.history?.generation) { _, _ in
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
        guard let model = selectedModel, conversation.canSend, sourcePreparation == nil, summaryPreparation == nil,
              conversation.attachment == nil || selectedModelAcceptsImages,
              let destination = questionDestination(for: model) else { return }
        if let readNote {
            preparePassages(to: destination) { question in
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
                preparePassages(to: destination) { question in (source, try await readBookPassages(question)) }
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
        conversation.send(submission, to: destination)
    }

    private func preparePassages(to destination: ReaderBookAIConversation.Destination,
                                 read: @escaping @MainActor (String) async throws -> (ReaderAISource, [ReaderAITextPassage])) {
        let question = conversation.question
        let generation = conversation.history?.generation
        let parent = conversation.selectedTurnID
        let attachmentID = conversation.attachment?.id
        conversation.feedback = nil
        sourcePreparation = Task {
            defer { sourcePreparation = nil }
            do {
                let (source, passages) = try await read(question)
                try Task.checkCancellation()
                let note = source.noteMarkdown != nil
                guard !conversation.closed, conversation.history?.generation == generation,
                      conversation.selectedTurnID == parent, conversation.selectedPassage == nil,
                      conversation.attachment?.id == attachmentID,
                      conversation.question.utf8.elementsEqual(question.utf8),
                      let submission = conversation.prepareQuestion(source: source, bookPassages: note ? nil : passages,
                                                                    notePassages: note ? passages : nil) else { return }
                conversation.send(submission, to: destination)
            } catch is CancellationError {
                if !Task.isCancelled, !conversation.closed {
                    conversation.feedback = String(appLocalized: "The search source changed. Try the question again.")
                }
            } catch {
                if !Task.isCancelled, !conversation.closed { conversation.feedback = error.localizedDescription }
            }
        }
    }

    private func questionDestination(for model: LanguageModelSD) -> ReaderBookAIConversation.Destination? {
        if model.provider == .kernstride { return .local(modelID: model.requestModelID) }
        guard !conversation.isPrivate else { return nil }
        do {
            guard let external = try externalModel(for: model) else {
                conversation.feedback = String(appLocalized: "This model is unavailable. Choose another model.")
                return nil
            }
            return .external(external)
        } catch {
            conversation.feedback = error.localizedDescription
            return nil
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
                let includeQuick = ReaderAIBookSummary.supportsLocalModes(local: destination.endpoint == nil)
                let prepared = try await ReaderAIBookSummary.prepare(source, includeQuick: includeQuick) { completed, total in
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

    private func turnRow(_ turn: ReaderBookAIConversation.Turn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ChatMessageRow(isUser: true) { Text(verbatim: turn.question).textSelection(.enabled) }
            ChatMessageRow(isUser: false) {
                VStack(alignment: .leading, spacing: 8) {
                    if let scope = turn.currentScope { scopeLabel(scope) }
                    ReaderMarkdownAnswerView(document: turn.answer.document)
                    if let review = turn.citations { sources(review) }
                    saveMenu(turn)
                    if !conversation.isPrivate, turn.id != conversation.selectedTurnID {
                        Button("Continue from This Answer") { conversation.selectTurn(turn.id) }
                            .buttonStyle(.borderless)
                            .disabled(conversation.running || conversation.clearing)
                    }
                }
            }
        }
    }

    private var conversationToolbar: some View {
        ChatPanelHeader {
            if let first = conversation.turns.first {
                Text(verbatim: first.question)
            } else if conversation.isPrivate {
                Text(verbatim: source.title)
            } else {
                Text("New Conversation")
            }
        } tools: {
            if !conversation.isPrivate {
                Group {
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
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if conversation.isPrivate {
                Text("Protected PDF. This chat runs on this device and is cleared when closed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !padReader, readSummarySource != nil { summaryAction }
            if let excerpt = conversation.excerpt {
                ChatQuotePreview(text: excerpt) { conversation.selectedPassage = nil }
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
            if conversation.attachment != nil && !selectedModelAcceptsImages {
                Text("请使用支持图片的本机模型，或移除图片。").font(.caption).foregroundStyle(.secondary)
            }
            if let feedback = conversation.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
            if let progress = preparingCoverage {
                ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                    Text("Checking text (\(progress.completed) of \(progress.total))").font(.caption)
                }
            } else if let progress = conversation.summaryProgress {
                if progress.mode == .whole, progress.completed == progress.total {
                    ProgressView("Generating the whole-book summary")
                } else {
                    ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                        if progress.completed == progress.total { Text("Combining summaries").font(.caption) }
                        else if progress.mode == .whole { Text("Checking text (\(progress.completed) of \(progress.total))").font(.caption) }
                        else { Text("Summarizing (\(progress.completed) of \(progress.total))").font(.caption) }
                    }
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
            ChatComposer(text: $conversation.question, prompt: padReader ? "Ask about this page or section" : "Message",
                         inputDisabled: conversation.running || conversation.clearing || sourcePreparation != nil,
                         action: primaryAction) {
                if let attachment = conversation.attachment {
                    RemovableImage(image: attachment.preview, onClick: { conversation.attachment = nil }, height: 70)
                        .accessibilityLabel("Remove Image")
                        .disabled(conversation.running || sourcePreparation != nil)
                }
            } tools: {
                sourceTools
            }
        }
    }

    @ViewBuilder
    private var sourceTools: some View {
        ChatAddImageButton(enabled: selectedModelAcceptsImages && !conversation.running && sourcePreparation == nil
                           && summaryPreparation == nil) { image in
            if let bytes = image.render()?.compressImageData() {
                conversation.attachment = .init(preview: image, bytes: bytes)
            } else {
                conversation.feedback = String(appLocalized: "无法读取图片。")
            }
        }
        if padReader {
            ChatQuoteMenu {
                selectionAction
                if readSummarySource != nil { summaryAction }
                if readBookPassages != nil, conversation.excerpt == nil { scopePicker }
            }
        } else {
            selectionAction
        }
        Spacer(minLength: 4)
        modelPicker
        RecordingView(isRecording: $recording) { conversation.question = $0 }
            .disabled(conversation.running || sourcePreparation != nil || summaryPreparation != nil)
            .frame(width: 24)
    }

    private var summaryAction: some View {
        Button("Summarize Book", systemImage: "book") { prepareSummary() }
            .disabled(!conversation.canSend || selectedModel == nil || sourcePreparation != nil || summaryPreparation != nil)
    }

    private var scopePicker: some View {
        ChatBookScopePicker(searchesBook: $searchesBook)
        .disabled(conversation.running || sourcePreparation != nil)
    }

    private var primaryAction: ChatComposerAction {
        if let summaryPreparation {
            return .init(title: "Stop Generating", systemImage: "stop.fill", enabled: !recording, perform: summaryPreparation.cancel)
        }
        if let sourcePreparation {
            return .init(title: "Stop Generating", systemImage: "stop.fill", enabled: !recording, perform: sourcePreparation.cancel)
        }
        if conversation.running {
            return .init(title: "Stop Generating", systemImage: "stop.fill", enabled: !recording, perform: conversation.stop)
        }
        return .init(title: "Send Message", systemImage: "arrow.up", enabled: !recording && conversation.canSend
                     && (conversation.attachment == nil || selectedModelAcceptsImages)
                     && selectedModel != nil && !conversation.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                     perform: sendQuestion)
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
            ModelSelectorView(modelsList: availableModels, selectedModel: selectedModel, onSelectModel: { model in
                guard let model else { return }
                conversation.modelName = model.name
                if remoteModelsOnly { lastRemoteModel = model.name }
            }, compact: true)
            .disabled(conversation.running || sourcePreparation != nil)
            .accessibilityIdentifier("ReaderChatComposerModel")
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
