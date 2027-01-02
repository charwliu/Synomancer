//
//  InputFieldsView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//



#if os(macOS) || os(visionOS)
import SwiftUI


struct InputFieldsView: View {
    @Binding var message: String
    var conversationState: ConversationState
    var onStopGenerateTap: @MainActor () -> Void
    var selectedModel: LanguageModelSD?
    var onSendMessageTap: @MainActor (_ prompt: String, _ model: LanguageModelSD, _ image: Image?, _ trimmingMessageId: String?) -> Bool
    @Binding var editMessage: MessageSD?
    var confirmedSend: UUID? = nil
    var attachesBookContext = false
    var onUseBookSelection: (@MainActor () -> Void)?
    var bookSearchScope: Binding<Bool>? = nil
    var onSummarizeBook: (@MainActor () -> Void)?
    var preparingBookRequest = false
    var modelsList: [LanguageModelSD]? = nil
    var onSelectModel: @MainActor (LanguageModelSD?) -> Void = { _ in }
    @State var isRecording = false
    
    @State private var selectedImage: Image?
    @State private var fileDropActive: Bool = false
    @FocusState private var isFocusedInput: Bool
    
    @MainActor private func sendMessage() {
        guard let selectedModel, onSendMessageTap(message, selectedModel, selectedImage, editMessage?.id.uuidString) else { return }
        clearDraft()
    }

    private func clearDraft() {
        withAnimation {
            isRecording = false
            isFocusedInput = false
            editMessage = nil
            selectedImage = nil
            message = ""
        }
    }
    
    private func updateSelectedImage(_ image: Image) {
        selectedImage = image
    }
    
#if os(macOS)
    var hotkeys: [HotkeyCombination] {
        [
            HotkeyCombination(keyBase: [.command], key: .kVK_ANSI_V) {
                if let nsImage = Clipboard.shared.getImage() {
                    let image = Image(nsImage: nsImage)
                    updateSelectedImage(image)
                }
            }
        ]
    }
#endif
    
    var body: some View {
        ChatComposer(text: $message, prompt: prompt,
                     focus: $isFocusedInput, inputDisabled: fileDropActive || preparingBookRequest, onReturn: submitFromKeyboard,
                     action: primaryAction) {
            if let image = selectedImage {
                RemovableImage(image: image, onClick: { selectedImage = nil }, height: 70)
            }
        } tools: {
            composerTools
        }
#if os(macOS)
        .addCustomHotkeys(hotkeys)
#endif
        .overlay {
            if fileDropActive {
                DragAndDrop(cornerRadius: 10)
            }
        }
        .animation(.default, value: fileDropActive)
        .onDrop(of: [.image], isTargeted: $fileDropActive.animation(), perform: { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadDataRepresentation(for: .image) { data, error in
                if error == nil, let data {
                    Task { @MainActor in
                        selectedImage = Image(data: data)
                    }
                }
            }
            return true
        })
        .contentShape(Rectangle())
        .onChange(of: confirmedSend) { _, _ in clearDraft() }
        .onTapGesture {
            isFocusedInput = true
        }
    }

    @MainActor private func submitFromKeyboard() {
        #if os(macOS)
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            message += "\n"
            return
        }
        #endif
        if conversationState != .loading && !preparingBookRequest { sendMessage() }
    }

    private var prompt: LocalizedStringKey {
        if bookSearchScope?.wrappedValue == true { return "Search This Book" }
        return attachesBookContext ? "Ask about this page or section" : "Message"
    }

    private var primaryAction: ChatComposerAction {
        if conversationState == .loading || preparingBookRequest {
            return .init(title: "Stop Generating", systemImage: "stop.fill", perform: onStopGenerateTap)
        }
        return .init(title: "Send Message", systemImage: "arrow.up",
                     enabled: selectedModel != nil && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                     perform: sendMessage)
    }

    @ViewBuilder
    private var composerTools: some View {
        ChatAddImageButton(enabled: selectedModel?.supportsImages == true, add: updateSelectedImage)
        if let onUseBookSelection {
            ChatQuoteMenu {
                if let bookSearchScope {
                    ChatBookScopePicker(searchesBook: bookSearchScope)
                    Divider()
                }
                if let onSummarizeBook {
                    Button("Summarize Book", systemImage: "book", action: onSummarizeBook)
                        .disabled(selectedModel == nil)
                }
                Button("Use Selection", systemImage: "text.quote", action: onUseBookSelection)
            }
            .disabled(conversationState == .loading || preparingBookRequest)
        }
        Spacer(minLength: 4)
        if let modelsList {
            ModelSelectorView(modelsList: modelsList, selectedModel: selectedModel,
                              onSelectModel: onSelectModel, showChevron: false, compact: true)
                .accessibilityIdentifier("ReaderChatComposerModel")
        }
        RecordingView(isRecording: $isRecording.animation()) { transcription in
            withAnimation(.easeIn(duration: 0.3)) { message = transcription }
        }
    }
}

#Preview {
    @Previewable @State var message = ""
    return InputFieldsView(
        message: $message,
        conversationState: .completed,
        onStopGenerateTap: {},
        onSendMessageTap: { _, _, _, _ in true },
        editMessage: .constant(nil)
    )
}
#endif
