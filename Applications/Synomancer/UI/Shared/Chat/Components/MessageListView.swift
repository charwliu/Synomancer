//
//  MessageListView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//

import SwiftUI

#if os(macOS)
import AppKit
#endif

struct MessageListView: View {
    var messages: [MessageSD]
    var conversationState: ConversationState
    var userInitials: String
    @Binding var editMessage: MessageSD?
    @State private var messageSelected: MessageSD?
    @StateObject private var speechSynthesizer = SpeechSynthesizer.shared
    
    func onEditMessageTap() -> (MessageSD) -> Void {
        return { message in
            editMessage = message
        }
    }
    
    func onReadAloud(_ message: String) {
        Task {
            await speechSynthesizer.speak(text: message)
        }
    }
    
    func stopReadingAloud() {
        Task {
            await speechSynthesizer.stopSpeaking()
        }
    }
    
    private func messageRow(_ message: MessageSD) -> some View {
        ChatMessageView(
            message: message,
            showLoader: conversationState == .loading && messages.last?.id == message.id,
            userInitials: userInitials,
            editMessage: $editMessage
        )
        .clipped()
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                Clipboard.shared.setString(message.displayContent)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

#if os(iOS) || os(visionOS)
            Button { messageSelected = message } label: {
                Label("Select Text", systemImage: "selection.pin.in.out")
            }

            Button { onReadAloud(message.displayContent) } label: {
                Label("Read Aloud", systemImage: "speaker.wave.3.fill")
            }
            .disabled(message.displayContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
#endif

            if message.role == "user" {
                Button { withAnimation { editMessage = message } } label: {
                    Label("Edit", systemImage: "pencil")
                }
            }

            if editMessage?.id == message.id {
                Button { withAnimation { editMessage = nil } } label: {
                    Label("Unselect", systemImage: "pencil")
                }
            }
        }
        .runningBorder(animated: message.id == editMessage?.id)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ChatTranscript(items: messages, streamedText: messages.last?.content, row: messageRow)
#if os(iOS) || os(visionOS)
                .sheet(item: $messageSelected) { message in
                    SelectTextSheet(message: message)
                }
#endif
            
#if os(iOS)
            ReadingAloudView(isGenerating: speechSynthesizer.isGenerating, generationStatus: speechSynthesizer.generationStatus, onStopTap: stopReadingAloud)
                .frame(maxWidth: 400)
                .showIf(speechSynthesizer.isChatSpeaking)
                .transition(.asymmetric(
                    insertion: AnyTransition.opacity.combined(with: .scale(scale: 0.7, anchor: .top)),
                    removal: AnyTransition.opacity.combined(with: .scale(scale: 0.7, anchor: .top)))
                )
#endif
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if case .error = conversationState {
                ConversationStatusView(state: conversationState)
                    .textSelection(.enabled)
                    .padding()
                    .background(.regularMaterial)
            }
        }
        .alert("Read Aloud", isPresented: Binding(
            get: { speechSynthesizer.errorMessage != nil },
            set: { if !$0 { speechSynthesizer.errorMessage = nil } }
        )) {
            Button("OK") { speechSynthesizer.errorMessage = nil }
        } message: { Text(speechSynthesizer.errorMessage ?? "") }
    }
}

#Preview {
    MessageListView(
        messages: MessageSD.sample,
        conversationState: .loading,
        userInitials: "AM",
        editMessage: .constant(MessageSD.sample[0])
    )
}
