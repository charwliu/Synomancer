//
//  SwiftDataService.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/12.
//

import Foundation
import SwiftData
import Synogging

public struct SharedDatabase: Sendable {

    public static let shared: SharedDatabase = .init()

    public let schemas: [any PersistentModel.Type]
    public var modelContainer: ModelContainer
    public let database: any Database

    private init(
        schemas: [any PersistentModel.Type] = .all,
        modelContainer: ModelContainer? = nil,
        database: (any Database)? = nil
    ) {
        self.schemas = schemas
        let modelContainer = modelContainer ?? .forTypes(schemas)
        self.modelContainer = modelContainer
        self.database = BackgroundDatabase(modelContainer: modelContainer)
    }
}

extension ModelContainer: @retroactive Synogging.Loggable {
    public typealias LoggingSystemType = SynoLogging
    public static var loggingCategory: SynoLogging.Category { .data }
}

extension ModelContainer {
    public static func forTypes(_ forTypes: [any PersistentModel.Type])
        -> ModelContainer
    {
        
        do {
            let schema = Schema(forTypes)
            let modelConfiguration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .none
            )
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Opening/migration failures must never erase the user's history.
            logger.error("Unable to open database; existing data was preserved: \(error)")
            fatalError("Unable to open the chat database. Existing data was preserved: \(error)")
        }
    }
}

extension Array where Element == any PersistentModel.Type {
    static let all = [LanguageModelSD.self, ConversationSD.self, MessageSD.self, CompletionInstructionSD.self] as [any PersistentModel.Type]
}

/// UI-facing models and their context share the main actor; models never cross actors.
@MainActor
final class SwiftDataService {
    let modelContainer: ModelContainer
    private let modelContext: ModelContext

    static let shared = SwiftDataService()

    init(modelContainer: ModelContainer? = nil) {
        let sharedModelContainer: ModelContainer = modelContainer ?? {
            let schema = Schema(.all)
            let modelConfiguration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .none
            )

            do {
                return try ModelContainer(
                    for: schema, configurations: [modelConfiguration])
            } catch {
                fatalError("Could not create ModelContainer: \(error)")
            }
        }()

        self.modelContext = ModelContext(sharedModelContainer)
        self.modelContext.autosaveEnabled = false
        self.modelContainer = sharedModelContainer
    }
}

// MARK: - Language Models
extension SwiftDataService {
    func fetchModels() throws -> [LanguageModelSD] {
        let fetchDescriptor = FetchDescriptor<LanguageModelSD>(sortBy: [
            SortDescriptor(\.name)
        ])
        let models = try modelContext.fetch(fetchDescriptor)

        return models
    }

    func saveModels(models: [LanguageModelSD]) throws {
        for model in models {
            modelContext.insert(model)
        }

        try modelContext.saveChanges()
    }

    func deleteModels() throws {
        try modelContext.delete(model: LanguageModelSD.self)
        try modelContext.saveChanges()
    }
}

// MARK: - Conversations
extension SwiftDataService {
    func createConversation(_ conversation: ConversationSD) throws {
        self.modelContext.insert(conversation)
        try modelContext.saveChanges()
    }

    func renameConversation(_ conversation: ConversationSD) throws {
        try modelContext.saveChanges()
    }

    func deleteConversation(_ conversation: ConversationSD) throws {
        self.modelContext.delete(conversation)
        try modelContext.saveChanges()
    }

    func updateConversation(_ conversation: ConversationSD) throws {
        conversation.updatedAt = .now
        try modelContext.saveChanges()
    }

    func fetchConversations() throws -> [ConversationSD] {
        let sortDescriptor = SortDescriptor(
            \ConversationSD.updatedAt, order: .reverse)
        let fetchDescriptor = FetchDescriptor<ConversationSD>(sortBy: [
            sortDescriptor
        ])
        return try modelContext.fetch(fetchDescriptor)
    }

    func getConversation(_ conversationId: UUID) throws -> ConversationSD? {
        let predicate = #Predicate<ConversationSD> { $0.id == conversationId }
        let fetchDescriptor = FetchDescriptor<ConversationSD>(
            predicate: predicate)
        let conversations = try modelContext.fetch(fetchDescriptor)
        return conversations.first
    }

    func deleteConversations() throws {
        try modelContext.delete(model: ConversationSD.self)
        try modelContext.saveChanges()
    }

    func deleteMessages() throws {
        try modelContext.delete(model: MessageSD.self)
        try modelContext.saveChanges()
    }

    func deleteConversations(updatedIn day: DateInterval) throws {
        let start = day.start
        let end = day.end
        let predicate = #Predicate<ConversationSD> {
            $0.updatedAt >= start && $0.updatedAt < end
        }
        for conversation in try modelContext.fetch(FetchDescriptor(predicate: predicate)) {
            modelContext.delete(conversation)
        }
        try modelContext.saveChanges()
    }
}

// MARK: - Messages
extension SwiftDataService {
    func fetchMessages(_ conversationId: UUID) throws -> [MessageSD] {
        let predicate = #Predicate<MessageSD> {
            $0.conversation?.id == conversationId
        }
        let sortDescriptor = SortDescriptor(\MessageSD.createdAt)
        let fetchDescriptor = FetchDescriptor<MessageSD>(
            predicate: predicate, sortBy: [sortDescriptor])
        return try modelContext.fetch(fetchDescriptor)
    }

    func updateMessage(_ message: MessageSD) throws {
        try modelContext.saveChanges()
    }

    func createMessage(_ mesasge: MessageSD) throws {
        self.modelContext.insert(mesasge)
        try modelContext.saveChanges()
    }
}

// MARK: - CompletionInstruction
extension SwiftDataService {
    func fetchCompletionInstructions() throws -> [CompletionInstructionSD] {
        let sortDescriptor = SortDescriptor(
            \CompletionInstructionSD.order, order: .forward)
        let fetchDescriptor = FetchDescriptor<CompletionInstructionSD>(sortBy: [
            sortDescriptor
        ])
        return try modelContext.fetch(fetchDescriptor)
    }

    func updateCompletionInstructions(_ instructions: [CompletionInstructionSD])
        throws
    {
        for index in instructions.indices {
            instructions[index].order = index
            modelContext.insert(instructions[index])
        }
        try modelContext.saveChanges()
    }

    func deleteCompletionInstruction(_ instruction: CompletionInstructionSD)
        throws
    {
        self.modelContext.delete(instruction)
        try modelContext.saveChanges()
    }
}

// MARK: - General
extension SwiftDataService {
    func deleteEverything() throws {
        try modelContext.delete(model: ConversationSD.self)
        try modelContext.delete(model: LanguageModelSD.self)
        try modelContext.delete(model: MessageSD.self)
        try modelContext.delete(model: CompletionInstructionSD.self)
        try modelContext.saveChanges()
    }
}
