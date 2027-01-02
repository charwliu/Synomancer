//
//  ChatMessageView.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/10.
//



import SwiftUI

struct ChatMessageView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.readerChatActions) private var readerActions
    @StateObject private var speechSynthesizer = SpeechSynthesizer.shared
    var message: MessageSD
    var showLoader: Bool = false
    var userInitials: String
    @Binding var editMessage: MessageSD?
    @State private var mouseHover = false
    @State private var citationRequest: Task<Void, Never>?
    @State private var citationUnavailable = false
    
    @ViewBuilder
    private func generationMetrics(_ speed: Double?) -> some View {
        if let speed, speed.isFinite, speed > 0 {
            HStack(spacing: 6) {
                if !message.done { Text("≈") }
                Text("\(speed, format: .number.precision(.fractionLength(1))) tokens/s")
                if message.done, let count = message.completionTokens {
                    Text("· \(count) tokens")
                }
            }
            .help("生成中为估算值，完成后为引擎统计值，不含加载和预填充。")
        }
        if let status = message.mtpStatus {
            Text(status).help("接受数 / 提议数。主模型接受至少一个草稿词元后显示已生效。")
        }
    }

    var roleName: String  {
        let userInitialsNotEmpty = userInitials != "" ? userInitials : "AM"
        return message.role == "user" ? userInitialsNotEmpty.uppercased() : "AI"
    }
    
    var image: Image? {
        message.image != nil ? Image(data: message.image!) : nil
    }
    
    static let assistantAvatar: Image = {
        #if os(macOS)
        return Image(nsImage: NSApplication.shared.applicationIconImage)
        #else
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = primary?["CFBundleIconFiles"] as? [String] ?? []
        for name in files.reversed() {
            if let icon = UIImage(named: name) { return Image(uiImage: icon) }
        }
        return Image(systemName: "sparkles")
        #endif
    }()

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ChatMessageRow(isUser: message.role == "user", showsProgress: showLoader) {
                VStack(alignment: .leading) {
                    Group {
                        if message.role == "user" {
                            NativeMarkdownView(content: message.content)
                        } else {
                            AssistantResponseView(content: message.content, streaming: showLoader)
                        }
                    }
#if os(macOS)
                        .textSelection(.enabled)
#endif
                    if message.done, let data = message.readerCitationData,
                       let review = try? JSONDecoder().decode(ReaderAICitationReview.self, from: data),
                       review.isValid(for: message.displayContent) {
                        readerCitations(review)
                    }
                    if let cached = message.cachedPromptTokens, cached > 0 {
                        Text("Prefill cache · \(cached) tokens")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let compacted = message.compactedBookTurns, compacted > 0 {
                        Text("Compacted \(compacted) earlier book turns")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    
                    if let uiImage = image {
                        uiImage
                            .resizable()
                            .scaledToFit()
                            .frame(width: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        
                    }
                }
            }
            if message.role == "assistant" {
                let speed = message.done ? message.tokensPerSecond : message.liveTokensPerSecond
                if speed != nil || message.mtpStatus != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { generationMetrics(speed) }
                        VStack(alignment: .leading, spacing: 3) { generationMetrics(speed) }
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .padding(.top, 6)
                }
            }
#if os(macOS)
            HStack(spacing: 0) {
                /// Copy button
                Button(action: {Clipboard.shared.setString(message.displayContent)}) {
                    Image(systemName: "doc.on.doc")
                        .padding(8)
                }
                .buttonStyle(GrowingButton())
                .clipShape(RoundedRectangle(cornerRadius: 10))
                
                /// Play button
                Button(action: {
                    Task {
                        await speechSynthesizer.speak(text: message.displayContent)
                    }
                }) {
                    Image(systemName: "speaker.wave.2.fill")
                        .frame(width: 10)
                        .padding(8)
                }
                .buttonStyle(GrowingButton())
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .disabled(message.displayContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                
                /// Edit button
                Button(action: {editMessage = message}) {
                    Image(systemName: "pencil")
                        .padding(8)
                }
                .buttonStyle(GrowingButton())
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .showIf(message.role == "user")
            }
            .opacity(mouseHover ? 1 : 0.0001)
            
#endif
        }
#if os(macOS)
        .onHover { over in
            withAnimation(.easeInOut(duration: 0.3)) {
                mouseHover = over
            }
        }
#endif
        .onDisappear { citationRequest?.cancel() }
        .alert("Open the cited version to find this source. The text could not be verified in this view.",
               isPresented: $citationUnavailable) {
            Button("OK", role: .cancel) { }
        }
    }

    @ViewBuilder
    private func readerCitations(_ review: ReaderAICitationReview) -> some View {
        ForEach(review.verifiedReferences) { reference in
            let label = "S\(reference.number) · \(reference.target.label)"
            if let readerActions {
                Button {
                    citationRequest = Task {
                        defer { citationRequest = nil }
                        let opened = await readerActions.openCitation(reference.target)
                        if !Task.isCancelled { citationUnavailable = !opened }
                    }
                } label: {
                    Label(label, systemImage: "text.quote")
                }
                .buttonStyle(.borderless)
                .disabled(citationRequest != nil)
            } else {
                Label(label, systemImage: "text.quote")
            }
        }
        if review.hasMismatchedQuote {
            Text("A quotation does not match the source.").font(.caption).foregroundStyle(.secondary)
        }
        if review.hasUnsupportedText {
            Text(review.verifiedReferences.isEmpty ? "No source citation was verified." : "Some answer text has no verified source citation.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

#Preview(traits: .sizeThatFitsLayout) {
    VStack {
        ChatMessageView(message: MessageSD.sample[0], userInitials: "AM", editMessage: .constant(nil))
            
        ChatMessageView(message: MessageSD.sample[1], userInitials: "AM", editMessage: .constant(nil))
            
        ChatMessageView(message: MessageSD(content: "```python \nprint(5+5)\n```", role: "ai"), showLoader: true, userInitials: "AM", editMessage: .constant(nil))
            
    }
}
