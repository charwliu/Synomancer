import SwiftUI
import UniformTypeIdentifiers

struct ChatPanel<Transcript: View, Composer: View>: View {
    @ViewBuilder var transcript: () -> Transcript
    @ViewBuilder var composer: () -> Composer

    var body: some View {
        VStack(spacing: 0) {
            transcript().frame(maxWidth: .infinity, maxHeight: .infinity)
            composer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ChatPanelHeader<Heading: View, Tools: View>: View {
    @ViewBuilder var heading: () -> Heading
    @ViewBuilder var tools: () -> Tools

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                heading().font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                tools()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
        }
    }
}

struct ChatTranscript<Items: RandomAccessCollection, Row: View>: View where Items.Element: Identifiable {
    let items: Items
    var streamedText: String? = nil
    @ViewBuilder var row: (Items.Element) -> Row

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(items) { item in
                        row(item)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .id(item.id)
                    }
                }
                .padding(12)
            }
            .clipped()
            .onChange(of: items.last?.id, initial: true) { _, id in
                if let id { scroll.scrollTo(id, anchor: .bottom) }
            }
            .onChange(of: streamedText) {
                if let id = items.last?.id { scroll.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

struct ChatMessageRow<Content: View>: View {
    let isUser: Bool
    var showsProgress = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if isUser {
                Spacer(minLength: 24)
                content()
                    .padding(12)
                    .background(.regularMaterial, in: .rect(cornerRadius: 25))
            } else {
                Group {
                    if showsProgress {
                        ProgressView().controlSize(.small)
                    } else {
                        ChatMessageView.assistantAvatar.resizable().scaledToFit()
                            .clipShape(.rect(cornerRadius: 5))
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 24, height: 24)
                content().frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct ChatComposerAction: View {
    let title: LocalizedStringKey
    let systemImage: String
    var showsTitle = false
    var enabled = true
    let perform: @MainActor () -> Void

    var body: some View {
        Button(action: perform) {
            if showsTitle { Label(title, systemImage: systemImage) }
            else { Image(systemName: systemImage) }
        }
        .accessibilityLabel(Text(title))
        .buttonStyle(.borderedProminent)
        .disabled(!enabled)
    }
}

struct ChatAddImageButton: View {
    var enabled: Bool
    let add: (Image) -> Void
    @State private var choosing = false
    @State private var error: String?

    var body: some View {
        Button("Add Image", systemImage: "plus") { choosing = true }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Add Image")
            .disabled(!enabled)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.png, .jpeg, .tiff]) { result in
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let image = Image(data: try Data(contentsOf: url, options: .mappedIfSafe)) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if enabled { add(image) }
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .alert("Add Image", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }
}

struct ChatComposer<Attachment: View, Tools: View>: View {
    @Binding var text: String
    let prompt: LocalizedStringKey
    var focus: FocusState<Bool>.Binding? = nil
    var inputDisabled = false
    var onReturn: (@MainActor () -> Void)? = nil
    let action: ChatComposerAction
    @ViewBuilder var attachment: () -> Attachment
    @ViewBuilder var tools: () -> Tools
    @FocusState private var internalFocus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            attachment()
            let field = TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(2...7)
                .textFieldStyle(.plain)
                .focused(focus ?? $internalFocus)
                .disabled(inputDisabled)
            if let onReturn {
                field.onSubmit(onReturn)
            } else {
                field
            }
            HStack(spacing: 8) {
                tools()
                action.fixedSize()
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)) }
    }
}

struct ChatQuotePreview: View {
    let text: String
    let remove: () -> Void

    var body: some View {
        HStack {
            Label(text, systemImage: "quote.opening").font(.caption).lineLimit(2)
            Spacer()
            Button("Remove Selected Text", systemImage: "xmark", action: remove)
                .labelStyle(.iconOnly)
        }
    }
}

struct ChatQuoteMenu<Actions: View>: View {
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        Menu(content: actions) {
            Label("Question Scope", systemImage: "text.quote")
                .labelStyle(.iconOnly)
                .foregroundStyle(.tint)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
    }
}

struct ChatBookScopePicker: View {
    @Binding var searchesBook: Bool

    var body: some View {
        Picker("Question Scope", selection: $searchesBook) {
            Text("Current Page or Section").tag(false)
            Text("Search This Book").tag(true)
        }
    }
}

struct ChatModelMenu<Model: Identifiable>: View {
    let models: [Model]
    let title: (Model) -> String
    let summary: String?
    var compact = false
    var showChevron = true
    let select: @MainActor (Model) -> Void

    @ViewBuilder
    var body: some View {
        #if os(macOS)
        if compact { picker.menuStyle(.borderlessButton) }
        else { picker }
        #else
        picker
        #endif
    }

    private var drawsChevron: Bool {
        #if os(macOS)
        showChevron && !compact
        #else
        showChevron
        #endif
    }

    private var picker: some View {
        Menu {
            ForEach(models) { model in
                Button { select(model) } label: { Text(verbatim: title(model)) }
            }
        } label: {
            HStack(spacing: 5) {
                if let summary, !summary.isEmpty {
                    Text(verbatim: summary).lineLimit(1)
                } else {
                    Text("Choose a Model").lineLimit(1)
                }
                if drawsChevron { Image(systemName: "chevron.down").font(.caption).fixedSize() }
            }
            .font(compact ? .callout : .body)
        }
        .accessibilityLabel("AI Model")
        .accessibilityValue(summary ?? "")
    }
}
