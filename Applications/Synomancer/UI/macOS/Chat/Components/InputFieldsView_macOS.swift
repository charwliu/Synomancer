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
    var modelsList: [LanguageModelSD]? = nil
    var onSelectModel: @MainActor (LanguageModelSD?) -> Void = { _ in }
    @State var isRecording = false
    
    @State private var selectedImage: Image?
    @State private var fileDropActive: Bool = false
    @State private var fileSelectingActive: Bool = false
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
        VStack(alignment: .leading, spacing: 10) {
            if let image = selectedImage {
                RemovableImage(image: image, onClick: { selectedImage = nil }, height: 70)
            }
            TextField(attachesBookContext ? "Ask about this page or section" : "Message",
                      text: $message, axis: .vertical)
                .focused($isFocusedInput)
                .font(.system(size: 14))
                .lineLimit(2...7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textFieldStyle(.plain)
#if os(macOS)
                .onSubmit {
                    if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                        message += "\n"
                    } else {
                        sendMessage()
                    }
                }
                .addCustomHotkeys(hotkeys)
#endif
                .allowsHitTesting(!fileDropActive)
            composerActions
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)) }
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

    private var composerActions: some View {
        HStack(spacing: 8) {
            Button("Add Image", systemImage: "plus") { fileSelectingActive = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Add Image")
                .disabled(selectedModel?.supportsImages != true)
                .fileImporter(isPresented: $fileSelectingActive, allowedContentTypes: [.png, .jpeg, .tiff]) { result in
                    guard let url = try? result.get(), url.startAccessingSecurityScopedResource() else { return }
                    defer { url.stopAccessingSecurityScopedResource() }
                    if let data = try? Data(contentsOf: url) { selectedImage = Image(data: data) }
                }
            Spacer(minLength: 4)
            if let modelsList {
                ModelSelectorView(modelsList: modelsList, selectedModel: selectedModel,
                                  onSelectModel: onSelectModel, showChevron: false, compact: true)
                    .menuStyle(.borderlessButton)
                    .accessibilityIdentifier("ReaderChatComposerModel")
            }
            RecordingView(isRecording: $isRecording.animation()) { transcription in
                withAnimation(.easeIn(duration: 0.3)) { message = transcription }
            }
            if conversationState == .loading {
                SimpleFloatingButton(systemImage: "square.fill", onClick: onStopGenerateTap)
                    .accessibilityLabel("Stop Generating")
            } else {
                SimpleFloatingButton(systemImage: "arrow.up", onClick: sendMessage)
                    .accessibilityLabel("Send Message")
                    .disabled(selectedModel == nil || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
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
