//
//  SidebarView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//


import SwiftUI

struct SidebarView: View {
    @Environment(\.openWindow) var openWindow
    var selectedConversation: ConversationSD?
    var conversations: [ConversationSD]
    var onConversationTap: (_ conversation: ConversationSD) -> ()
    var onConversationDelete: (_ conversation: ConversationSD) -> ()
    var onDeleteDailyConversations: (_ date: Date) -> ()
    @State private var showArchives = false
    @State private var showCodeReview = false
    @State private var showResearch = false
    @State private var showMacTasks = false
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #else
    @State private var showSettings = false
    #endif
    @State var showCompletions = false
    @State var showKeyboardShortcutas = false
    
    private func onSettingsTap() {
        #if os(macOS)
        openSettings()
        #else
        showSettings = true
        #endif
        Task { await Haptics.shared.mediumTap() }
    }
    
    var body: some View {
        VStack {
            ScrollView() {
                ConversationHistoryList(
                    selectedConversation: selectedConversation,
                    conversations: conversations,
                    onTap: onConversationTap,
                    onDelete: onConversationDelete,
                    onDeleteDailyConversations: onDeleteDailyConversations
                )
            }
            .scrollIndicators(.never)
            
            Divider()
            
#if os(macOS)
            SidebarButton(title: "研究与译书", image: "doc.text.magnifyingglass", onClick: { showResearch = true })
            macTasksButton
            SidebarButton(title: "Completions", image: "textformat.abc", onClick: {showCompletions.toggle()})
            
            SidebarButton(title: "Shortcuts", image: "keyboard.fill", onClick: {showKeyboardShortcutas.toggle()})
#elseif os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad {
                SidebarButton(title: "研究", image: "doc.text.magnifyingglass", onClick: { showResearch = true })
                macTasksButton
            }
#endif
            
            #if os(macOS)
            SidebarButton(title: "代码任务", image: "chevron.left.forwardslash.chevron.right", onClick: { showCodeReview = true })
                .sheet(isPresented: $showCodeReview) { CodeReviewView() }
            #else
            SidebarButton(title: "代码归档", image: "doc.text", onClick: { showCodeReview = true })
                .sheet(isPresented: $showCodeReview) { CodeReviewView() }
            #endif
            if ReaderKnowledgeView.supported {
                SidebarButton(title: "运行归档", image: "archivebox", onClick: { showArchives = true })
                    .sheet(isPresented: $showArchives) { ResearchArchiveView() }
            }
            SidebarButton(title: "Settings", image: "gearshape.fill", onClick: onSettingsTap)
            
        }
        .padding()
        #if os(macOS) || os(iOS)
        .sheet(isPresented: $showResearch) { ResearchView() }
        .sheet(isPresented: $showMacTasks) { MacTaskTransferView() }
        #endif
        #if !os(macOS)
        .sheet(isPresented: $showSettings) {
            Settings()
        }
        #endif
#if os(macOS)
        .sheet(isPresented: $showCompletions) {
            CompletionsEditor()
        }
        .sheet(isPresented: $showKeyboardShortcutas) {
            KeyboardShortcutsDemo()
        }
#endif
        
    }
    #if os(macOS) || os(iOS)
    private var macTasksButton: some View {
        SidebarButton(title: "Mac 任务接力", image: "macbook.and.ipad", onClick: { showMacTasks = true })
    }
    #endif
}

#Preview {
    SidebarView(selectedConversation: ConversationSD.sample[0], conversations: ConversationSD.sample, onConversationTap: {_ in}, onConversationDelete: {_ in}, onDeleteDailyConversations: {_ in})
}
