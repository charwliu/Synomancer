//
//  ChatView_macOS.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//


#if os(macOS) || os(visionOS)
import SwiftUI

struct CloseReaderChatAction {
    let isPresented: Binding<Bool>

    @MainActor
    func callAsFunction() {
        isPresented.wrappedValue = false
    }
}

extension EnvironmentValues {
    @Entry var closeReaderChat: CloseReaderChatAction? = nil
}

struct ChatView: View {
    @Environment(\.closeReaderChat) private var closeReaderChat
    @State private var columnVisibility = NavigationSplitViewVisibility.doubleColumn
    var selectedConversation: ConversationSD?
    var conversations: [ConversationSD]
    var messages: [MessageSD]
    var modelsList: [LanguageModelSD]
    var onMenuTap: () -> ()
    var onNewConversationTap: () -> ()
    var onSendMessageTap: @MainActor (_ prompt: String, _ model: LanguageModelSD, _ image: Image?, _ trimmingMessageId: String?) -> Bool
    var onConversationTap: (_ conversation: ConversationSD) -> ()
    var conversationState: ConversationState
    var onStopGenerateTap: @MainActor () -> ()
    var reachable: Bool
    var modelSupportsImages: Bool
    var selectedModel: LanguageModelSD?
    var onSelectModel: @MainActor (_ model: LanguageModelSD?) -> ()
    var onConversationDelete: (_ conversation: ConversationSD) -> ()
    var onDeleteDailyConversations: (_ date: Date) -> ()
    var userInitials: String
    var copyChat: (_ json: Bool) -> ()
    var detailOnly = false
    var onRenameConversation: @MainActor (ConversationSD, String) throws -> Void = { _, _ in }
    var confirmedSend: UUID?
    var attachesBookContext = false
    @Binding var bookQuote: String?
    var onUseBookSelection: (@MainActor () -> Void)?
    var bookSearchScope: Binding<Bool>? = nil
    var onSummarizeBook: (@MainActor () -> Void)?
    var preparingBookRequest = false
    
    @State private var message = ""
    @State private var editMessage: MessageSD?
    @State private var showingHistory = false
    @State private var historyQuery = ""
    @State private var conversationToRename: ConversationSD?
    @State private var proposedTitle = ""
    @State private var showingRename = false
    @State private var renameError = ""
    @State private var showingRenameError = false
    @State var isRecording = false
    @FocusState private var isFocusedInput: Bool
    
    var body: some View {
        Group {
            if detailOnly {
                Group {
                    if showingHistory {
                        historyPage
                    } else {
                        VStack(spacing: 0) {
                            embeddedToolbar
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                            Divider()
                            conversationDetail
                                .frame(minHeight: 0)
                                .clipped()
                        }
                    }
                }
                .accessibilityIdentifier("ReaderChatDetail")
            } else {
                chatAndHistory
            }
        }
        .onChange(of: editMessage) { _, newMessage in
            if let newMessage {
                message = newMessage.content
                isFocusedInput = true
            }
        }
        .alert("Rename Conversation", isPresented: $showingRename) {
            TextField("Title", text: $proposedTitle)
            Button("Cancel", role: .cancel) { conversationToRename = nil }
            Button("Save") { saveConversationTitle() }
                .disabled(proposedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
        }
        .alert("Could Not Rename Conversation", isPresented: $showingRenameError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(renameError)
        }
    }

    private var chatAndHistory: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                selectedConversation: selectedConversation,
                conversations: conversations,
                onConversationTap: onConversationTap,
                onConversationDelete: onConversationDelete,
                onDeleteDailyConversations: onDeleteDailyConversations
            )
            .toolbar {
#if os(visionOS)
                ToolbarItemGroup(placement:.navigationBarTrailing) {
                    Button(action: {
                        withAnimation(.easeIn(duration: 0.3)) {
                            columnVisibility = .detailOnly
                        }
                    }) {
                        Image(systemName: "sidebar.left")
                    }
                    .buttonStyle(PlainButtonStyle())
                    .showIf(columnVisibility != .detailOnly)
                }
                
#endif
            }
        } detail: {
            conversationDetail
            .toolbar {
                #if os(visionOS)
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button(action: {
                        withAnimation {
                            columnVisibility = .automatic
                        }
                    }) {
                        Image(systemName: "sidebar.left")
                    }
                    .buttonStyle(PlainButtonStyle())
                    .showIf(columnVisibility == .detailOnly)
                    
                    Text("Synomancer")
                }
                #else
//                ToolbarItem(placement: .navigation) {
//                    Text("Synomancer")
//                }
                #endif

                
                ToolbarItemGroup(placement: .automatic) {
                    conversationTools
                }
            }
        }
        .navigationTitle("")
    }

    private var conversationTools: some View {
        ToolbarView(modelsList: modelsList, selectedModel: selectedModel, onSelectModel: onSelectModel,
                    onNewConversationTap: onNewConversationTap, copyChat: copyChat,
                    showsNewConversation: !detailOnly, showsModelSelector: !detailOnly, compact: detailOnly)
    }

    private var embeddedToolbar: some View {
        HStack(spacing: 4) {
            if let conversation = selectedConversation {
                Button {
                    beginRenaming(conversation)
                } label: {
                    HStack(spacing: 6) {
                        Text(conversation.name)
                            .font(.headline)
                            .lineLimit(1)
                        Image(systemName: "square.and.pencil")
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                }
                .help(conversation.name)
                .accessibilityIdentifier("ReaderChatRenameConversation")
            } else {
                Text("New Conversation").font(.headline).lineLimit(1)
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { conversationTools }
                    .fixedSize()
                ScrollView(.horizontal) {
                    HStack(spacing: 5) { conversationTools }
                }
                .scrollIndicators(.hidden)
            }
            .labelStyle(.iconOnly)
            .layoutPriority(1)
            HStack(spacing: 5) {
                Button("New Conversation", systemImage: "plus.bubble") {
                    message = ""
                    editMessage = nil
                    onNewConversationTap()
                }
                .help("New Conversation")
                .accessibilityIdentifier("ReaderChatNewConversation")
                Button("Conversation History", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                    .help("Conversation History")
                    .accessibilityIdentifier("ReaderChatHistory")
                closePanelButton
            }
            .labelStyle(.iconOnly)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var closePanelButton: some View {
        if let closeReaderChat {
            Button("Close AI Chat", systemImage: "xmark") {
                closeReaderChat()
            }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Close AI Chat")
                .accessibilityIdentifier("ReaderChatClosePanel")
        }
    }

    private func beginRenaming(_ conversation: ConversationSD) {
        conversationToRename = conversation
        proposedTitle = conversation.name
        showingRename = true
    }

    private func saveConversationTitle() {
        guard let conversation = conversationToRename else { return }
        conversationToRename = nil
        do {
            try onRenameConversation(conversation, proposedTitle)
        } catch {
            renameError = error.localizedDescription
            showingRenameError = true
        }
    }

    private var filteredHistory: [ConversationSD] {
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return conversations.filter { conversation in
            query.isEmpty || conversation.name.localizedStandardContains(query)
                || conversation.messages.contains {
                    $0.role != "system" && $0.content.localizedStandardContains(query)
                }
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    private var historyPage: some View {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: filteredHistory) {
            calendar.dateInterval(of: .month, for: $0.updatedAt)?.start ?? $0.updatedAt
        }
        return VStack(spacing: 14) {
            Text("Conversation History")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) {
                    Button("Close Conversation History", systemImage: "xmark") { showingHistory = false }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .overlay(alignment: .trailing) { closePanelButton }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search titles or conversation content", text: $historyQuery)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("ReaderChatHistorySearch")
            }
            .padding(9)
            .background(.quaternary, in: Capsule())
            if groups.isEmpty {
                Text(historyQuery.isEmpty ? "No conversations" : "No matching conversations")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(groups.keys.sorted(by: >), id: \.self) { month in
                            if calendar.isDate(month, equalTo: .now, toGranularity: .month) {
                                Text("This Month").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text(month, format: .dateTime.month(.wide).year()).font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(groups[month] ?? []) { conversation in
                                historyRow(conversation)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .top)
        .onExitCommand { showingHistory = false }
        .accessibilityIdentifier("ReaderChatHistoryPage")
    }

    private func historyRow(_ conversation: ConversationSD) -> some View {
        HStack(spacing: 8) {
            Button {
                message = ""
                editMessage = nil
                onConversationTap(conversation)
                showingHistory = false
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(conversation.name).font(.headline).lineLimit(1)
                    if let snippet = conversation.messages
                        .filter({ $0.role != "system" && !$0.content.isEmpty })
                        .max(by: { $0.createdAt < $1.createdAt })?.content {
                        Text(snippet).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu("Conversation Actions", systemImage: "ellipsis") {
                Button("Rename Conversation") { beginRenaming(conversation) }
                Button("Delete Conversation", role: .destructive) { onConversationDelete(conversation) }
            }
            .menuIndicator(.hidden)
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(8)
        .background {
            if selectedConversation?.id == conversation.id {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
        }
    }

    private var conversationDetail: some View {
        ChatPanel {
            if selectedConversation != nil {
                MessageListView(
                    messages: messages,
                    conversationState: conversationState,
                    userInitials: userInitials,
                    editMessage: $editMessage
                )
            } else {
                EmptyConversaitonView(sendPrompt: { selectedMessage in
                    if let selectedModel = selectedModel {
                        _ = onSendMessageTap(selectedMessage, selectedModel, nil, nil)
                    }
                }, compact: detailOnly, model: selectedModel, reading: attachesBookContext)
            }
        } composer: {
            VStack(spacing: 8) {
                #if os(macOS)
                if let selectedConversation {
                    ChatTranslationLinks(conversation: selectedConversation.id)
                        .id(selectedConversation.id)
                }
                #endif
                if !reachable { UnreachableAPIView() }
                if let bookQuote {
                    ChatQuotePreview(text: bookQuote) { self.bookQuote = nil }
                        .padding(.horizontal)
                        .disabled(preparingBookRequest)
                }
                InputFieldsView(
                    message: $message,
                    conversationState: conversationState,
                    onStopGenerateTap: onStopGenerateTap,
                    selectedModel: selectedModel,
                    onSendMessageTap: onSendMessageTap,
                    editMessage: $editMessage,
                    confirmedSend: confirmedSend,
                    attachesBookContext: attachesBookContext,
                    onUseBookSelection: onUseBookSelection,
                    bookSearchScope: bookQuote == nil ? bookSearchScope : nil,
                    onSummarizeBook: onSummarizeBook,
                    preparingBookRequest: preparingBookRequest,
                    modelsList: detailOnly ? modelsList : nil,
                    onSelectModel: onSelectModel
                )
                .padding()
                .frame(maxWidth: 800)
            }
        }
    }
}

#Preview {
    ChatView(
        selectedConversation: ConversationSD.sample[0],
        conversations: ConversationSD.sample,
        messages: MessageSD.sample,
        modelsList: LanguageModelSD.sample,
        onMenuTap: {},
        onNewConversationTap: { },
        onSendMessageTap: { _, _, _, _ in true },
        onConversationTap: {_ in},
        conversationState: .completed,
        onStopGenerateTap: {},
        reachable: true,
        modelSupportsImages: true,
        selectedModel: LanguageModelSD.sample[0], onSelectModel: {_ in},
        onConversationDelete: {_ in},
        onDeleteDailyConversations: {_ in},
        userInitials: "AM",
        copyChat: {_ in},
        bookQuote: .constant(nil)
    )
}
#endif
