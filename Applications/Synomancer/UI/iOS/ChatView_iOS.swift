//
//  ChatView_iOS.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//
//
//  ChatView.swift
//  Enchanted
//
//  Created by Augustinas Malinauskas on 09/12/2023.
//

#if os(iOS)
import SwiftUI
import PhotosUI

struct ChatView: View {
    var conversation: ConversationSD?
    var messages: [MessageSD]
    var modelsList: [LanguageModelSD]
    var onMenuTap: () -> ()
    var onNewConversationTap: () -> ()
    var onSendMessageTap: @MainActor (_ prompt: String, _ model: LanguageModelSD, _ image: Image?, _ trimmingMessageId: String?) -> ()
    var conversationState: ConversationState
    var onStopGenerateTap: @MainActor () -> ()
    var reachable: Bool
    var onSelectModel: @MainActor (_ model: LanguageModelSD?) -> ()
    var userInitials: String
    var detailOnly: Bool
    
    private var selectedModel: LanguageModelSD?
    @State private var message = ""
    @State private var isRecording = false
    @State private var editMessage: MessageSD?
    @FocusState private var isFocusedInput: Bool
    @StateObject var speechRecognizer = SpeechRecognizer()
    
    /// Image selection
    @State private var pickerSelectorActive: PhotosPickerItem?
    @State private var selectedImage: Image?
    
    init(
        conversation: ConversationSD? = nil,
        messages: [MessageSD],
        modelsList: [LanguageModelSD],
        selectedModel: LanguageModelSD?,
        onSelectModel: @MainActor @escaping (_ model: LanguageModelSD?) -> (),
        onMenuTap: @escaping () -> Void,
        onNewConversationTap: @escaping () -> Void,
        onSendMessageTap: @MainActor @escaping (_ prompt: String, _ model: LanguageModelSD, _ image: Image?, _ trimmingMessageId: String?) -> Void,
        conversationState: ConversationState,
        onStopGenerateTap: @MainActor @escaping () -> Void,
        reachable: Bool,
        modelSupportsImages: Bool = false,
        userInitials: String,
        detailOnly: Bool = false
    ) {
        self.conversation = conversation
        self.messages = messages
        self.modelsList = modelsList
        self.onMenuTap = onMenuTap
        self.onNewConversationTap = onNewConversationTap
        self.onSendMessageTap = onSendMessageTap
        self.conversationState = conversationState
        self.onStopGenerateTap = onStopGenerateTap
        self.reachable = reachable
        self.onSelectModel = onSelectModel
        self.selectedModel = selectedModel
        self.userInitials = userInitials
        self.detailOnly = detailOnly
    }
    
    private func onMessageSubmit() {
        Task {
            await Haptics.shared.mediumTap()
            
            guard let selectedModel = selectedModel else { return }
            
            onSendMessageTap(
                message,
                selectedModel,
                selectedImage,
                editMessage?.id.uuidString
            )
            
            withAnimation {
                isFocusedInput = false
                editMessage = nil
                selectedImage = nil
                message = ""
            }
        }
    }
    
    @ViewBuilder
    private var header: some View {
        if detailOnly {
            HStack(spacing: 8) {
                Text(conversation?.name ?? String(appLocalized: "New Conversation"))
                    .font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                AutomaticReadAloudToggle()
                Button("New Conversation", systemImage: "plus.bubble") {
                    message = ""
                    editMessage = nil
                    selectedImage = nil
                    onNewConversationTap()
                }
                Button("Conversation History", systemImage: "clock.arrow.circlepath", action: onMenuTap)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.vertical, 8)
        } else {
            fullHeader
        }
    }

    private var fullHeader: some View {
        HStack(alignment: .center) {
            Button(action: onMenuTap) {
                Image(systemName: "line.3.horizontal")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22)
                    .foregroundColor(Color.labelCustom)
            }
            
            Spacer()
            
            ModelSelectorView(
                modelsList: modelsList,
                selectedModel: selectedModel,
                onSelectModel: onSelectModel
            )
            .showIf(!modelsList.isEmpty)
            
            Spacer()
            
            AutomaticReadAloudToggle()

            Button(action: onNewConversationTap) {
                Image(systemName: "square.and.pencil")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22)
                    .foregroundColor(Color.labelCustom)
            }
        }
    }
    
    private var primaryAction: ChatComposerAction {
        if conversationState == .loading {
            return .init(title: "Stop Generating", systemImage: "stop.fill", perform: onStopGenerateTap)
        }
        return .init(title: "Send Message", systemImage: "arrow.up",
                     enabled: selectedModel != nil && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                     perform: onMessageSubmit)
    }

    private var inputFields: some View {
        ChatComposer(text: $message, prompt: "Message", focus: $isFocusedInput, action: primaryAction) {
            SelectedImageView(image: $selectedImage)
        } tools: {
            PhotosPicker(selection: $pickerSelectorActive) {
                Label("Add Image", systemImage: "plus").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .onChange(of: pickerSelectorActive) {
                Task {
                    if let loaded = try? await pickerSelectorActive?.loadTransferable(type: Image.self) {
                        selectedImage = loaded
                    } else {
                        print("Failed")
                    }
                }
            }
            .disabled(selectedModel?.supportsImages != true)
            Spacer(minLength: 4)
            if detailOnly && !modelsList.isEmpty {
                ModelSelectorView(modelsList: modelsList, selectedModel: selectedModel,
                                  onSelectModel: onSelectModel, compact: true)
                    .accessibilityIdentifier("ReaderChatComposerModel")
            }
            RecordingView(speechRecognizer: speechRecognizer, isRecording: $isRecording.animation()) { transcription in
                message = transcription
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // allow focusing text area on greater tap area
            isFocusedInput = true
        }
    }
    
    var body: some View {
        VStack {
            header
                .padding(.horizontal)
            ChatPanel {
                if conversation != nil {
                    MessageListView(messages: messages, conversationState: conversationState,
                                    userInitials: userInitials, editMessage: $editMessage)
                } else {
                    EmptyConversaitonView(sendPrompt: { selectedMessage in
                        if let selectedModel { onSendMessageTap(selectedMessage, selectedModel, nil, nil) }
                    }, compact: detailOnly, model: selectedModel)
                }
            } composer: {
                VStack(spacing: 8) {
                    ConversationStatusView(state: conversationState).padding()
                    if !reachable { UnreachableAPIView() }
                    inputFields.padding(.horizontal)
                }
            }
        }
        .padding(.bottom, 5)
        .onChange(of: editMessage, initial: false) { _, newMessage in
            if let newMessage = newMessage {
                message = newMessage.content
                isFocusedInput = true
            }
        }
    }
}

#Preview {
    ChatView(
        conversation: ConversationSD.sample[0],
        messages: MessageSD.sample,
        modelsList: LanguageModelSD.sample,
        selectedModel: LanguageModelSD.sample[0],
        onSelectModel: {_ in },
        onMenuTap: {},
        onNewConversationTap: { },
        onSendMessageTap: {_,_,_,_    in},
        conversationState: .loading,
        onStopGenerateTap: {},
        reachable: false,
        modelSupportsImages: true,
        userInitials: "AM"
    )
}

#Preview {
    ChatView(
        conversation: nil,
        messages: [],
        modelsList: LanguageModelSD.sample,
        selectedModel: LanguageModelSD.sample[0],
        onSelectModel: {_ in},
        onMenuTap: {},
        onNewConversationTap: { },
        onSendMessageTap: {_,_,_,_    in},
        conversationState: .completed,
        onStopGenerateTap: {},
        reachable: true,
        modelSupportsImages: true,
        userInitials: "AM"
    )
}
#endif
