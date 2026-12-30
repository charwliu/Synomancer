//
//  Chat.swift
//  Synomancer
//
//  Created by Wei LIU on 2/3/25.
//


import SwiftUI

#if os(macOS)
extension EnvironmentValues {
    @Entry var translationRequest: Binding<ReaderBook?>? = nil
}
#endif

struct Chat: View, Sendable {
    #if os(macOS) || os(visionOS)
    private struct BookQuestion: Identifiable {
        let id = UUID()
        let prompt: String
        let context: ReaderChatContext
        let model: LanguageModelSD
        let image: Image?
        let trimmingMessageId: String?
        let conversationID: UUID?
        let externalModel: ReaderAIExternalModel
    }

    #if os(macOS)
    @Environment(\.translationRequest) private var translationRequest
    @State private var requestedBook: ReaderBook?
    @State private var translationIntent: TranslationIntent?
    @State private var translationTitle: String?
    #endif
    @State private var pendingBookQuestion: BookQuestion?
    @State private var bookQuestionError: String?
    @State private var confirmedBookSend: UUID?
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
    private let readBookContext: (@MainActor @Sendable () throws -> ReaderChatContext)?
    private let bookDetails: ReaderAISource?

    init(languageModelStore: LanguageModelStore, conversationStore: ConversationStore,
         appStore: AppStore, detailOnly: Bool = false,
         readBookContext: (@MainActor @Sendable () throws -> ReaderChatContext)? = nil,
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
    @MainActor
    private func submitMessage(prompt: String, model: LanguageModelSD, image: Image?, trimmingMessageId: String?) -> Bool {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, pendingBookQuestion == nil else { return false }
        do {
            #if os(macOS)
            if image == nil, trimmingMessageId == nil,
               let intent = TranslationIntent.parse(prompt, conversation: conversationStore.selectedConversation?.id) {
                guard conversationStore.conversationState != .loading, translationIntent == nil else { return false }
                translationTitle = intent.title
                if intent.currentBook {
                    let source = try readBookContext?().source ?? bookDetails
                    if source?.noteMarkdown == nil { translationTitle = source?.title }
                }
                translationIntent = intent
                return false
            }
            #endif
            guard let context = try readBookContext?() ?? bookDetails.map(ReaderChatContext.init(bookDetails:)) else {
                sendMessage(prompt: prompt, model: model, image: image, trimmingMessageId: trimmingMessageId)
                return true
            }
            if model.provider == .kernstride {
                sendBookQuestion(prompt, context: context, model: model, image: image,
                                 trimmingMessageId: trimmingMessageId)
                return true
            }
            guard let external = try ReaderAIExternalModel(model: model) else {
                bookQuestionError = String(appLocalized: "This model is unavailable. Choose another model.")
                return false
            }
            pendingBookQuestion = BookQuestion(prompt: prompt, context: context, model: model, image: image,
                trimmingMessageId: trimmingMessageId, conversationID: conversationStore.selectedConversation?.id,
                externalModel: external)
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

    @MainActor
    private func confirmBookQuestion(_ question: BookQuestion) {
        guard pendingBookQuestion?.id == question.id,
              conversationStore.selectedConversation?.id == question.conversationID else { return }
        do {
            guard let current = try ReaderAIExternalModel(model: question.model),
                  current.endpoint == question.externalModel.endpoint, current.displayName == question.externalModel.displayName else {
                bookQuestionError = String(appLocalized: "The model endpoint changed. Reopen the preview to use the new address.")
                return
            }
            sendBookQuestion(question.prompt, context: question.context, model: question.model, image: question.image,
                             trimmingMessageId: question.trimmingMessageId, endpoint: question.externalModel.endpoint)
            confirmedBookSend = question.id
        } catch {
            bookQuestionError = error.localizedDescription
        }
    }
    #endif
    
    func onConversationTap(_ conversation: ConversationSD) {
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
                onStopGenerateTap: onStopGenerateTap,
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
                attachesBookContext: readBookContext != nil
            )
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
                            if requestedBook == nil { confirmedBookSend = UUID() }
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
            .sheet(item: $pendingBookQuestion) { question in
                ReaderChatExternalQuestionView(prompt: question.prompt, context: question.context, model: question.externalModel,
                                               includesHistory: question.conversationID != nil) {
                    confirmBookQuestion(question)
                }
            }
            .alert("Could Not Send Question", isPresented: Binding(
                get: { bookQuestionError != nil }, set: { if !$0 { bookQuestionError = nil } }
            )) {
                Button("OK", role: .cancel) { bookQuestionError = nil }
            } message: {
                if let bookQuestionError { Text(bookQuestionError) }
            }
            .onChange(of: conversationStore.selectedConversation?.id) { _, current in
                if let pendingBookQuestion, pendingBookQuestion.conversationID != current { self.pendingBookQuestion = nil }
            }
#else
            SideBarStack(sidebarWidth: 300,showSidebar: $showMenu, sidebar: {
                SidebarView(
                    selectedConversation: conversationStore.selectedConversation,
                    conversations: conversationStore.conversations,
                    onConversationTap: onConversationTap,
                    onConversationDelete: onConversationDelete,
                    onDeleteDailyConversations: conversationStore.deleteDailyConversations
                )
            }) {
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
                    userInitials: userInitials
                )
            }
#endif
        }
        .environment(\.promptSession, promptSession)
        .safeAreaInset(edge: .bottom) {
            if let progress = conversationStore.loadingProgress {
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
