//
//  Chat.swift
//  Synomancer
//
//  Created by Wei LIU on 2/3/25.
//


import SwiftUI

struct ReaderChatActions {
    let readBookPassages: @MainActor (String) async throws -> [ReaderAITextPassage]
    let readSummarySource: @MainActor () async throws -> ReaderAIBookSummary.Source
    let fingerprint: @MainActor () -> String?
    let openCitation: @MainActor (ReaderAICitationTarget) async -> Bool
}

extension EnvironmentValues {
    @Entry var readerChatActions: ReaderChatActions? = nil
}

#if os(macOS)
extension EnvironmentValues {
    @Entry var translationRequest: Binding<ReaderBook?>? = nil
}
#endif

struct Chat: View, Sendable {
    #if os(macOS) || os(visionOS)
    private struct BookChatPosition: Equatable {
        let conversation: UUID?
        let lastMessage: UUID?
    }

    private struct BookSummaryReview: Identifiable {
        let id = UUID()
        let prepared: ReaderAIBookSummary.Prepared
        let model: LanguageModelSD
        let endpoint: URL?
        let position: BookChatPosition
    }

    @Environment(\.readerChatActions) private var readerActions
    #if os(macOS)
    @Environment(\.translationRequest) private var translationRequest
    @State private var requestedBook: ReaderBook?
    @State private var translationIntent: TranslationIntent?
    @State private var translationTitle: String?
    #endif
    @State private var bookQuestionError: String?
    @State private var bookSelectionError: String?
    @State private var confirmedBookSend: UUID?
    @State private var bookQuote: String?
    @State private var searchesBook = false
    @State private var bookPreparation: Task<Void, Never>?
    @State private var bookProgress: (label: String, fraction: Double?)?
    @State private var bookSummaryReview: BookSummaryReview?
    #endif
    @State private var languageModelStore: LanguageModelStore
    @State private var conversationStore: ConversationStore
    @State private var appStore: AppStore
    @AppStorage("systemPrompt") private var systemPrompt: String = ""
    @AppStorage("appUserInitials") private var userInitials: String = ""
    @AppStorage("defaultMLXModel") private var defaultMLXModel: String = ""
    @State var showMenu = false
    @State private var promptSession = UUID()
    
    private let detailOnly: Bool
    private let readBookContext: (@MainActor @Sendable (ReaderChatContext.Scope) throws -> ReaderChatContext)?
    private let bookDetails: ReaderAISource?

    init(languageModelStore: LanguageModelStore, conversationStore: ConversationStore,
         appStore: AppStore, detailOnly: Bool = false,
         readBookContext: (@MainActor @Sendable (ReaderChatContext.Scope) throws -> ReaderChatContext)? = nil,
         bookDetails: ReaderAISource? = nil) {
        _languageModelStore = State(initialValue: languageModelStore)
        _conversationStore = State(initialValue: conversationStore)
        _appStore = State(initialValue: appStore)
        self.detailOnly = detailOnly
        self.readBookContext = readBookContext
        self.bookDetails = bookDetails
    }
    
    func toggleMenu() {
        withAnimation(.spring) {
            showMenu.toggle()
        }
        Task {
            await Haptics.shared.mediumTap()
        }
    }
    
    @MainActor
    func updateSelectedModel() {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, conversationStore.selectedConversation == nil,
           let preferred = languageModelStore.models.first(where: { $0.name == defaultMLXModel }) {
            languageModelStore.setModel(model: preferred)
            return
        }
        #endif
        if languageModelStore.selectedModel == nil {
            if defaultMLXModel != "" {
                languageModelStore.setModel(modelName: defaultMLXModel)
            } else {
                languageModelStore.setModel(model: languageModelStore.models.first)
            }
        }
    }
    
    @MainActor
    func sendMessage(prompt: String, model: LanguageModelSD, image: Image?, trimmingMessageId: String?) {
        conversationStore.sendPrompt(
            userPrompt: prompt,
            model: model,
            image: image,
            systemPrompt: systemPrompt,
            trimmingMessageId: trimmingMessageId
        )
    }

    #if os(macOS) || os(visionOS)
    private var bookScope: ReaderChatContext.Scope { bookQuote.map(ReaderChatContext.Scope.quote) ?? .current }

    private var bookChatPosition: BookChatPosition {
        BookChatPosition(conversation: conversationStore.selectedConversation?.id, lastMessage: conversationStore.messages.last?.id)
    }

    private func bookEndpoint(for model: LanguageModelSD) throws -> URL? {
        if model.provider == .kernstride { return nil }
        guard let external = try ReaderAIExternalModel(model: model) else {
            throw OpenAIError.message(String(appLocalized: "This model is unavailable. Choose another model."))
        }
        return external.endpoint
    }

    @MainActor
    private func useBookSelection() {
        do {
            bookQuote = try readBookContext?(.selection).selection
        } catch {
            bookSelectionError = error.localizedDescription
        }
    }

    @MainActor
    private func submitMessage(prompt: String, model: LanguageModelSD, image: Image?, trimmingMessageId: String?) -> Bool {
        guard bookPreparation == nil, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        do {
            #if os(macOS)
            if image == nil, trimmingMessageId == nil,
               let intent = TranslationIntent.parse(prompt, conversation: conversationStore.selectedConversation?.id) {
                guard conversationStore.conversationState != .loading, translationIntent == nil else { return false }
                translationTitle = intent.title
                if intent.currentBook {
                    let source = try readBookContext?(bookScope).source ?? bookDetails
                    if source?.noteMarkdown == nil { translationTitle = source?.title }
                }
                translationIntent = intent
                return false
            }
            #endif
            if image == nil, trimmingMessageId == nil,
               let context = conversationStore.localBookContext() {
                if readBookContext != nil, readerActions?.fingerprint() != context.fingerprint {
                    throw ReaderAIBookSummary.Failure.sourceChanged
                }
                guard model.provider == .kernstride, model.requestModelID == context.modelID else {
                    throw ReaderAIBookSummary.Failure.followUpModelChanged
                }
                let selectedText = bookQuote.map { "Selected text from the book:\n" + $0 }
                conversationStore.sendPrompt(userPrompt: prompt, model: model, requestPrompt: selectedText,
                                             readerRequest: .followUp(context))
                bookQuote = nil
                return true
            }
            if searchesBook, bookQuote == nil, let readerActions, let readBookContext {
                let source = try readBookContext(.details).source
                let endpoint = try bookEndpoint(for: model)
                let position = bookChatPosition
                prepareBookRequest(label: String(appLocalized: "Finding passages")) {
                    let passages = try await readerActions.readBookPassages(prompt)
                    try Task.checkCancellation()
                    guard bookChatPosition == position, conversationStore.conversationState != .loading else { return }
                    _ = try readBookContext(.details)
                    guard let question = ReaderAIQuestion(source: source, question: prompt, selection: nil,
                                                          history: [], bookPassages: passages) else {
                        throw ReaderAIBookSearch.Failure.noMatches
                    }
                    conversationStore.sendPrompt(userPrompt: question.question, model: model, image: image,
                        systemPrompt: systemPrompt, trimmingMessageId: trimmingMessageId,
                        expectedGenerationEndpoint: endpoint, readerRequest: .question(question))
                    confirmedBookSend = UUID()
                }
                return false
            }
            guard let context = try readBookContext?(bookScope) ?? bookDetails.map(ReaderChatContext.init(bookDetails:)) else {
                sendMessage(prompt: prompt, model: model, image: image, trimmingMessageId: trimmingMessageId)
                return true
            }
            if model.provider == .kernstride {
                sendBookQuestion(prompt, context: context, model: model, image: image,
                                 trimmingMessageId: trimmingMessageId)
                bookQuote = nil
                return true
            }
            guard let external = try ReaderAIExternalModel(model: model) else {
                bookQuestionError = String(appLocalized: "This model is unavailable. Choose another model.")
                return false
            }
            sendBookQuestion(prompt, context: context, model: model, image: image,
                             trimmingMessageId: trimmingMessageId, endpoint: external.endpoint)
            bookQuote = nil
            return true
        } catch {
            bookQuestionError = error.localizedDescription
        }
        return false
    }

    @MainActor
    private func sendBookQuestion(_ prompt: String, context: ReaderChatContext, model: LanguageModelSD,
                                  image: Image?, trimmingMessageId: String?, endpoint: URL? = nil) {
        conversationStore.sendPrompt(userPrompt: prompt, model: model, image: image, systemPrompt: systemPrompt,
            trimmingMessageId: trimmingMessageId, requestPrompt: context.prompt(for: prompt),
            requestInstructions: ReaderChatContext.instructions, expectedGenerationEndpoint: endpoint)
    }

    private func prepareBookRequest(label: String, operation: @escaping @MainActor () async throws -> Void) {
        bookProgress = (label, nil)
        bookPreparation = Task {
            defer {
                bookPreparation = nil
                bookProgress = nil
            }
            do { try await operation() }
            catch is CancellationError { }
            catch { if !Task.isCancelled { bookQuestionError = error.localizedDescription } }
        }
    }

    private func prepareBookSummary() {
        guard let readerActions, let readBookContext, let model = languageModelStore.selectedModel,
              bookPreparation == nil, conversationStore.conversationState != .loading else { return }
        do {
            _ = try readBookContext(.details)
            let endpoint = try bookEndpoint(for: model)
            let position = bookChatPosition
            prepareBookRequest(label: String(appLocalized: "Checking text")) {
                let source = try await readerActions.readSummarySource()
                let includeQuick = ReaderAIBookSummary.supportsLocalModes(local: model.provider == .kernstride)
                let prepared = try await ReaderAIBookSummary.prepare(source, includeQuick: includeQuick) { completed, total in
                    bookProgress = (String(appLocalized: "Checking text (\(completed) of \(total))"), Double(completed) / Double(max(total, 1)))
                }
                try Task.checkCancellation()
                guard bookChatPosition == position, conversationStore.conversationState != .loading else { return }
                bookSummaryReview = BookSummaryReview(prepared: prepared, model: model, endpoint: endpoint, position: position)
            }
        } catch {
            bookQuestionError = error.localizedDescription
        }
    }

    private func bookSummarySheet(_ review: BookSummaryReview) -> ReaderAISummaryPreview {
        ReaderAISummaryPreview(prepared: review.prepared, modelName: review.model.displayName, endpoint: review.endpoint,
            refresh: {
                guard let readerActions else { throw ReaderAIBookSummary.Failure.sourceChanged }
                _ = try readBookContext?(.details)
                let source = try await readerActions.readSummarySource()
                guard source.fingerprint == review.prepared.source.fingerprint else { throw ReaderAIBookSummary.Failure.sourceChanged }
                let includeQuick = ReaderAIBookSummary.supportsLocalModes(local: review.model.provider == .kernstride)
                return try await ReaderAIBookSummary.prepare(source, includeQuick: includeQuick)
            }, submit: { prepared, allowingPartial, mode in
                guard bookChatPosition == review.position, conversationStore.conversationState != .loading else { return }
                do {
                    _ = try readBookContext?(.details)
                    conversationStore.sendPrompt(userPrompt: mode.question, model: review.model, expectedGenerationEndpoint: review.endpoint,
                        readerRequest: .summary(prepared, allowingPartial: allowingPartial, mode: mode))
                } catch { bookQuestionError = error.localizedDescription }
            })
    }

    #endif
    
    func onConversationTap(_ conversation: ConversationSD) {
        #if os(macOS) || os(visionOS)
        bookPreparation?.cancel()
        bookQuote = nil
        #endif
        Task {
            do {
                try await conversationStore.selectConversation(conversation)
                languageModelStore.setModel(model: conversation.model)
                await Haptics.shared.mediumTap()
            } catch {
                AppStore.shared.uiLog(message: error.localizedDescription, status: .error)
            }
        }
        withAnimation {
            showMenu.toggle()
        }
    }
    
    @MainActor func onStopGenerateTap() {
        conversationStore.stopGenerate()
        Task {
           await Haptics.shared.mediumTap()
        }
    }
    
    func onConversationDelete(_ conversation: ConversationSD) {
        Task {
            await Haptics.shared.mediumTap()
            try? await conversationStore.delete(conversation)
        }
    }
    
    func newConversation() {
        #if os(macOS) || os(visionOS)
        bookPreparation?.cancel()
        bookQuote = nil
        #endif
        promptSession = UUID()
        conversationStore.stopGenerate()
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.3)) {
                self.conversationStore.selectedConversation = nil
            }
        }
        
        Task {
            await Haptics.shared.mediumTap()
            try? await languageModelStore.loadModels()
        }
        
#if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
#endif
    }
    
    func copyChat(_ json: Bool) {
        Task {
            let messages = ConversationStore.shared.messages
            
            if messages.count == 0 {
                return
            }
            
            if json {
                let jsonArray = messages.map { message in
                    return [
                        "role": message.role,
                        "content": message.content
                    ]
                }
                let jsonEncoder = JSONEncoder()
                jsonEncoder.outputFormatting = [.withoutEscapingSlashes]

                if let jsonData = try? jsonEncoder.encode(jsonArray),
                   let jsonString = String(data: jsonData, encoding: .utf8) {
                    Clipboard.shared.setString(jsonString)
                }
            } else {
                let body = messages.map{"\($0.role.capitalized): \($0.content)"}.joined(separator: "\n\n")
                Clipboard.shared.setString(body)
            }
        }
    }
    
    #if os(iOS)
    private var mobileChat: some View {
        ChatView(
            conversation: conversationStore.selectedConversation,
            messages: conversationStore.messages,
            modelsList: languageModelStore.models,
            selectedModel: languageModelStore.selectedModel,
            onSelectModel: { model in
                languageModelStore.setModel(model: model)
                if UIDevice.current.userInterfaceIdiom == .pad, let model,
                   languageModelStore.selectedModel?.name == model.name {
                    defaultMLXModel = model.name
                }
            },
            onMenuTap: toggleMenu,
            onNewConversationTap: newConversation,
            onSendMessageTap: sendMessage,
            conversationState: conversationStore.conversationState,
            onStopGenerateTap: onStopGenerateTap,
            reachable: appStore.isReachable,
            modelSupportsImages: languageModelStore.supportsImages,
            userInitials: userInitials,
            detailOnly: detailOnly
        )
    }

    private var mobileHistory: some View {
        NavigationStack {
            Group {
                if conversationStore.conversations.isEmpty {
                    ContentUnavailableView("No conversations", systemImage: "bubble.left.and.bubble.right")
                } else {
                    ScrollView {
                        ConversationHistoryList(selectedConversation: conversationStore.selectedConversation,
                                                conversations: conversationStore.conversations, onTap: onConversationTap,
                                                onDelete: onConversationDelete, onDeleteDailyConversations: conversationStore.deleteDailyConversations)
                            .padding()
                    }
                }
            }
            .navigationTitle("Conversation History")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { showMenu = false } }
            }
        }
    }
    #endif

    private var loadingProgress: (label: String, fraction: Double?)? {
        #if os(macOS) || os(visionOS)
        if let bookProgress { return bookProgress }
        #endif
        return conversationStore.loadingProgress
    }

    var body: some View {
        Group {
#if os(macOS) || os(visionOS)
            ChatView(
                selectedConversation: conversationStore.selectedConversation,
                conversations: conversationStore.conversations,
                messages: conversationStore.messages,
                modelsList: languageModelStore.models,
                onMenuTap: toggleMenu,
                onNewConversationTap: newConversation,
                onSendMessageTap: submitMessage,
                onConversationTap:onConversationTap,
                conversationState: conversationStore.conversationState,
                onStopGenerateTap: {
                    if let bookPreparation { bookPreparation.cancel() }
                    else { onStopGenerateTap() }
                },
                reachable: appStore.isReachable,
                modelSupportsImages: languageModelStore.supportsImages,
                selectedModel: languageModelStore.selectedModel,
                onSelectModel: languageModelStore.setModel,
                onConversationDelete: onConversationDelete,
                onDeleteDailyConversations: conversationStore.deleteDailyConversations,
                userInitials: userInitials,
                copyChat: copyChat,
                detailOnly: detailOnly,
                onRenameConversation: conversationStore.rename,
                confirmedSend: confirmedBookSend,
                attachesBookContext: readBookContext != nil,
                bookQuote: $bookQuote,
                onUseBookSelection: readBookContext == nil ? nil : useBookSelection,
                bookSearchScope: readerActions == nil ? nil : $searchesBook,
                onSummarizeBook: readerActions == nil ? nil : prepareBookSummary,
                preparingBookRequest: bookPreparation != nil
            )
            .readerSummaryPreview(item: $bookSummaryReview, preview: bookSummarySheet)
            .onDisappear { bookPreparation?.cancel() }
            #if os(macOS)
            .onChange(of: translationRequest?.wrappedValue, initial: true) { _, book in
                guard let book else { return }
                requestedBook = book
                translationTitle = book.title
                translationIntent = TranslationIntent(title: book.title, currentBook: true,
                                                      conversation: conversationStore.selectedConversation?.id)
                translationRequest?.wrappedValue = nil
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let intent = translationIntent {
                    ScrollView {
                        BookTranslationView(initial: requestedBook, chat: .init(title: translationTitle, bind: {
                            try conversationStore.translationConversation(expected: intent.conversation, newID: intent.id,
                                                                          model: languageModelStore.selectedModel)
                        }, submitted: {
                            if requestedBook == nil {
                                bookQuote = nil
                                confirmedBookSend = UUID()
                            }
                        }), onClose: {
                            translationIntent = nil
                            requestedBook = nil
                        })
                        .id(intent.id)
                    }
                    .frame(maxHeight: 320)
                    .background(.regularMaterial)
                }
            }
            #endif
            .alert("Could Not Send Question", isPresented: Binding(
                get: { bookQuestionError != nil }, set: { if !$0 { bookQuestionError = nil } }
            )) {
                Button("OK", role: .cancel) { bookQuestionError = nil }
            } message: {
                if let bookQuestionError { Text(bookQuestionError) }
            }
            .alert("Use Selection", isPresented: Binding(
                get: { bookSelectionError != nil }, set: { if !$0 { bookSelectionError = nil } }
            )) {
                Button("OK", role: .cancel) { bookSelectionError = nil }
            } message: {
                if let bookSelectionError { Text(bookSelectionError) }
            }
#else
            if detailOnly {
                mobileChat.sheet(isPresented: $showMenu) { mobileHistory }
            } else {
                SideBarStack(sidebarWidth: 300, showSidebar: $showMenu, sidebar: {
                    SidebarView(
                        selectedConversation: conversationStore.selectedConversation,
                        conversations: conversationStore.conversations,
                        onConversationTap: onConversationTap,
                        onConversationDelete: onConversationDelete,
                        onDeleteDailyConversations: conversationStore.deleteDailyConversations
                    )
                }) { mobileChat }
            }
#endif
        }
        .environment(\.promptSession, promptSession)
        .safeAreaInset(edge: .bottom) {
            if let progress = loadingProgress {
                HStack(spacing: 10) {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction).frame(width: 120)
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(progress.label)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal).padding(.vertical, 8)
                .background(.regularMaterial)
            }
        }
        .appleIntelligenceEffect(active: conversationStore.conversationState == .loading)
        .onChange(of: languageModelStore.models, { _, modelsList in
            if languageModelStore.selectedModel == nil {
                updateSelectedModel()
            }
        })
        .onChange(of: conversationStore.selectedConversation, initial: true, { _, newConversation in
            if let conversation = newConversation {
                languageModelStore.setModel(model: conversation.model)
            } else {
                updateSelectedModel()
            }
        })
    }
}
