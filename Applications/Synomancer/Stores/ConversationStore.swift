//
//  ConversationStore.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//


import Foundation
import SwiftData
import SwiftUI

@Observable @MainActor
final class ConversationStore {
    enum ReaderRequest {
        case question(ReaderAIQuestion)
        case summary(ReaderAIBookSummary.Prepared, allowingPartial: Bool, mode: ReaderAIBookSummary.Mode = .full)
    }

    static let shared = ConversationStore(swiftDataService: SwiftDataService.shared)
    
    private var swiftDataService: SwiftDataService
    private let preferences: UserDefaults
    private var generation: Task<Void, Never>?
    private var requestID: UUID?
    private var activeMessage: MessageSD?
    private var receivedTokens = 0
    private var firstTokenUpdate: ContinuousClock.Instant?
    private var firstTokenCount = 0
    var automaticSpeech: AutomaticResponseSpeech?

    var loadingProgress: (label: String, fraction: Double?)?

    @MainActor var conversationState: ConversationState = .completed
    @MainActor var conversations: [ConversationSD] = []
    @MainActor var selectedConversation: ConversationSD?
    @MainActor var messages: [MessageSD] = []
    
    init(swiftDataService: SwiftDataService, preferences: UserDefaults = .standard,
         automaticSpeech: AutomaticResponseSpeech? = nil) {
        self.swiftDataService = swiftDataService
        self.preferences = preferences
        self.automaticSpeech = automaticSpeech
    }
    
    func loadConversations() async throws {
        conversations = try swiftDataService.fetchConversations()
    }
    
    func deleteAllConversations() {
        stopGenerate()
        Task { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                self?.messages = []
                self?.selectedConversation = nil
            }
            try? swiftDataService.deleteConversations()
            try? swiftDataService.deleteMessages()
            try? await loadConversations()
        }
    }
    
    func deleteDailyConversations(_ date: Date) {
        // Match the sidebar's updatedAt grouping, including days with a DST change.
        guard let day = Calendar.current.dateInterval(of: .day, for: date) else { return }
        let isSelected = selectedConversation.map { day.start <= $0.updatedAt && $0.updatedAt < day.end } ?? false
        if isSelected { stopGenerate() }
        do {
            try swiftDataService.deleteConversations(updatedIn: day)
            if isSelected {
                selectedConversation = nil
                messages = []
            }
            conversations = try swiftDataService.fetchConversations()
        } catch {
            if conversationState != .loading {
                conversationState = .error(message: error.localizedDescription)
            }
        }
    }

    #if os(macOS)
    private struct ConversationChanged: LocalizedError {
        var errorDescription: String? { "对话已变化，请重新发起译书。" }
    }

    func translationConversation(expected: UUID?, newID: UUID, model: LanguageModelSD?) throws -> UUID {
        let target = expected ?? newID
        guard conversationState != .loading else { throw ConversationChanged() }
        if let selectedConversation {
            guard selectedConversation.id == target, try swiftDataService.getConversation(target) != nil else {
                throw ConversationChanged()
            }
            return target
        }
        guard expected == nil else {
            throw ConversationChanged()
        }
        let conversation = ConversationSD(name: "整书翻译")
        conversation.id = newID
        conversation.model = model
        try swiftDataService.createConversation(conversation)
        conversations = try swiftDataService.fetchConversations()
        selectedConversation = conversation
        messages = []
        return conversation.id
    }
    #endif

    func create(_ conversation: ConversationSD) async throws {
        try swiftDataService.createConversation(conversation)
    }

    func rename(_ conversation: ConversationSD, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousName = conversation.name
        guard !name.isEmpty, name != previousName else { return }
        conversation.name = name
        do {
            try swiftDataService.renameConversation(conversation)
        } catch {
            conversation.name = previousName
            throw error
        }
    }
    
    func reloadConversation(_ conversation: ConversationSD) async throws {
        let (messages, selectedConversation) = try (
            swiftDataService.fetchMessages(conversation.id),
            swiftDataService.getConversation(conversation.id)
        )
        
        self.messages = messages
        self.selectedConversation = selectedConversation
    }
    
    func selectConversation(_ conversation: ConversationSD) async throws {
        stopGenerate()
        try await reloadConversation(conversation)
    }
    
    func delete(_ conversation: ConversationSD) async throws {
        let isSelected = selectedConversation?.id == conversation.id
        if isSelected { stopGenerate() }
        try swiftDataService.deleteConversation(conversation)
        if isSelected {
            selectedConversation = nil
            messages = []
        }
        conversations = try swiftDataService.fetchConversations()
    }
    
    @MainActor func stopGenerate() {
        loadingProgress = nil
        automaticSpeech?.cancel()
        guard requestID != nil else { return }
        generation?.cancel()
        requestID = nil
        generation = nil
        if let message = activeMessage {
            message.done = true
            message.liveTokensPerSecond = nil
            message.mtpStatus = nil
            try? swiftDataService.updateMessage(message)
        }
        activeMessage = nil
        conversationState = .completed
    }

    @MainActor
    func sendPrompt(userPrompt: String, model: LanguageModelSD, image: Image? = nil, systemPrompt: String = "",
                    trimmingMessageId: String? = nil, requestPrompt: String? = nil,
                    requestInstructions: String? = nil, expectedGenerationEndpoint: URL? = nil,
                    readerRequest: ReaderRequest? = nil) {
        guard !userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stopGenerate()
        let conversation = selectedConversation ?? ConversationSD(name: userPrompt)
        let isNew = selectedConversation == nil
        conversation.updatedAt = .now
        conversation.model = model
        if let trimmingMessageId {
            conversation.messages = conversation.messages.sorted { $0.createdAt < $1.createdAt }
                .prefix(while: { $0.id.uuidString != trimmingMessageId })
        }
        if !systemPrompt.isEmpty && conversation.messages.isEmpty {
            let system = MessageSD(content: systemPrompt, role: "system")
            system.conversation = conversation
            if !conversation.messages.contains(where: { $0.id == system.id }) { conversation.messages.append(system) }
        }
        let user = MessageSD(content: userPrompt, role: "user", image: image?.render()?.compressImageData())
        user.conversation = conversation
        if !conversation.messages.contains(where: { $0.id == user.id }) { conversation.messages.append(user) }
        let readerQuestion: ReaderAIQuestion? = if case .question(let question) = readerRequest { question } else { nil }
        let userRequest = readerQuestion?.messages.last?.content ?? requestPrompt
        var history = conversation.messages.sorted { $0.createdAt < $1.createdAt }.map { message in
            LocalChatMessage(role: message.role, content: message.id == user.id ? userRequest ?? message.content : message.content,
                             image: message.image)
        }
        if let requestInstructions = readerQuestion?.messages.first?.content ?? requestInstructions {
            if history.first?.role == "system" {
                history[0] = LocalChatMessage(role: "system", content: history[0].content + "\n\n" + requestInstructions)
            } else {
                history.insert(LocalChatMessage(role: "system", content: requestInstructions), at: 0)
            }
        }
        let requestHistory = history
        let assistant = MessageSD(content: "", role: "assistant")
        assistant.conversation = conversation
        let request = UUID()
        let modelID = model.requestModelID
        let provider = model.provider
        let openAIServiceID = model.openAIServiceID
        requestID = request
        activeMessage = assistant
        receivedTokens = 0
        firstTokenUpdate = nil
        firstTokenCount = 0
        conversationState = .loading
        generation = Task {
            do {
                if isNew { try swiftDataService.createConversation(conversation) }
                try swiftDataService.updateConversation(conversation)
                try swiftDataService.createMessage(user)
                try swiftDataService.createMessage(assistant)
                // Update immediately on the owning actor; deferred UI assignments could
                // otherwise overwrite a user's newer conversation selection.
                messages = try swiftDataService.fetchMessages(conversation.id)
                selectedConversation = conversation
                conversations = try swiftDataService.fetchConversations()
                let result: LocalChatResult
                if case .summary(let prepared, let allowingPartial, let mode) = readerRequest {
                    guard !mode.usesLocalModel || ReaderAIBookSummary.supportsLocalModes(local: provider == .kernstride) else {
                        throw ReaderAIBookSummary.Failure.summaryRequiresLocalModel
                    }
                    let summary = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: allowingPartial, question: userPrompt,
                        mode: mode, progress: { completed, total in
                            guard self.requestID == request else { return }
                            let label: String
                            if mode == .whole {
                                label = completed == total ? String(appLocalized: "Generating the whole-book summary")
                                    : String(appLocalized: "Checking text (\(completed) of \(total))")
                            } else if completed == total { label = String(appLocalized: "Combining summaries") }
                            else if mode == .quick { label = String(appLocalized: "Summarizing sections (\(completed) of \(total))") }
                            else { label = String(appLocalized: "Summarizing (\(completed) of \(total))") }
                            self.loadingProgress = (label, completed == total ? nil : Double(completed) / Double(max(total, 1)))
                        }, generate: { input, limit in
                            try Task.checkCancellation()
                            let batch = input.map { LocalChatMessage(role: $0.role, content: $0.content) }
                            let output = try await ChatGenerationService.generate(modelID: modelID, provider: provider, messages: batch,
                                preferences: self.preferences, openAIServiceID: openAIServiceID, expectedGenerationEndpoint: expectedGenerationEndpoint,
                                maxLocalTokens: limit, frameReasoning: mode != .quick,
                                localContextCapacity: mode.contextCapacity, onUpdate: { _, _ in })
                            if output.finishReason == "length" { throw ReaderAIBookSummary.Failure.incompleteOutput }
                            return output.text
                        })
                    assistant.readerCitationData = try JSONEncoder().encode(summary.citations)
                    result = LocalChatResult(text: summary.answer.markdown, tokensPerSecond: 0)
                } else {
                    result = try await ChatGenerationService.generate(modelID: modelID, provider: provider, messages: requestHistory,
                        preferences: preferences, openAIServiceID: openAIServiceID,
                        expectedGenerationEndpoint: expectedGenerationEndpoint, maxLocalTokens: LocalChatOutputLimit.load(in: preferences),
                        onProgress: { [self] label, fraction in
                            Task { @MainActor in
                                guard self.requestID == request, self.receivedTokens == 0 else { return }
                                self.loadingProgress = (label, fraction)
                            }
                        }, onMTP: { [self] status in
                            Task { @MainActor in
                                guard self.requestID == request else { return }
                                self.activeMessage?.mtpStatus = status
                            }
                        }) { [self] text, count in
                        Task { @MainActor in
                            guard self.requestID == request, count > self.receivedTokens else { return }
                            self.loadingProgress = nil
                            self.receivedTokens = count
                            self.activeMessage?.content = text
                            if provider == .kernstride {
                                let now = ContinuousClock.now
                                if let first = self.firstTokenUpdate {
                                    let elapsed = first.duration(to: now).components
                                    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                                    if seconds >= 0.25 {
                                        self.activeMessage?.liveTokensPerSecond = Double(count - self.firstTokenCount) / seconds
                                    }
                                } else {
                                    self.firstTokenUpdate = now
                                    self.firstTokenCount = count
                                }
                            }
                        }
                    }
                    if let readerQuestion, let answer = ReaderAIAnswer(completedMessage: result.text, question: userPrompt) {
                        let review = ReaderAICitationReview(document: answer.document, passages: readerQuestion.citationPassages)
                        assistant.readerCitationData = try JSONEncoder().encode(review)
                    }
                }
                try Task.checkCancellation()
                guard requestID == request else { return }
                loadingProgress = nil
                assistant.content = result.text
                assistant.liveTokensPerSecond = nil
                let isBookSummary = if case .summary = readerRequest { true } else { false }
                if provider == .kernstride && !isBookSummary {
                    assistant.mtpStatus = result.mtpStatus
                    if result.tokensPerSecond.isFinite, result.tokensPerSecond > 0 {
                        assistant.tokensPerSecond = result.tokensPerSecond
                    }
                    assistant.completionTokens = result.completionTokens
                }
                assistant.done = true
                assistant.error = false
                try swiftDataService.updateMessage(assistant)
                requestID = nil
                activeMessage = nil
                generation = nil
                conversationState = .completed
                automaticSpeech?.responseCompleted(assistant.content)
            } catch {
                guard requestID == request else { return }
                assistant.liveTokensPerSecond = nil
                loadingProgress = nil
                assistant.mtpStatus = nil
                assistant.error = !(error is CancellationError)
                assistant.done = true
                try? swiftDataService.updateMessage(assistant)
                requestID = nil
                activeMessage = nil
                generation = nil
                if error is CancellationError { conversationState = .completed }
                else { conversationState = .error(message: (error as? LocalizedError)?.errorDescription ?? String(describing: error)) }
            }
        }
    }
}
