import PDFCore
import PDFViewer
import SwiftUI

/// Original reader presentation. Commands and the Metal surface share one PDFCore revision.
struct ReaderPDFWorkspace: View {
    let content: PDFViewer.Workspace
    let book: ReaderBook
    let external: Bool
    @Environment(\.readerControls) private var controls
    @Environment(\.readerPDFPane) private var pane
    private var immersive: Bool { controls?.hidden == true && !content.editingProperties }
    private var canImmerse: Bool {
        content.selected == nil && !content.editingProperties && !content.isFinding && !content.hasSelection
    }
    private var canShowAI: Bool {
        #if os(macOS)
        true
        #else
        !external
        #endif
    }
    @Environment(\.readerTabIsActive) private var isActive
    @State private var showsAI = false
    @State private var pageText: (PageKey, ReaderAICurrentText)?
    private struct PageKey: Equatable {
        let document: ObjectIdentifier
        let page: Int
    }
    private var pageKey: PageKey {
        PageKey(document: ObjectIdentifier(content.readingDocument), page: content.readingPage)
    }

    #if os(macOS)
    private func readChatContext() throws -> ReaderChatContext {
        guard isActive else { throw ReaderChatContextError.noReadableText }
        guard content.readingDocument.allowsCopying else { throw ReaderChatContextError.restrictedPDF }
        guard !content.readingDocument.isEncrypted else { throw ReaderChatContextError.encryptedPDF }
        let source = ReaderAISource(title: book.title, author: book.author, format: "PDF")
        guard let context = ReaderChatContext(source: source, currentText: pageText?.0 == pageKey ? pageText?.1 : nil,
                                              selection: content.selectedText) else { throw ReaderChatContextError.noReadableText }
        return context
    }

    #endif

    private var chat: some View {
        let key = pageKey
        let reader = content.readingDocument
        return Group {
            #if os(macOS)
            ApplicationEntry(chatDetailOnly: true, readBookContext: readChatContext)
                .environment(\.closeReaderChat, CloseReaderChatAction(isPresented: $showsAI))
            #else
            VStack(spacing: 0) {
                HStack {
                    Text("AI").font(.headline)
                    Spacer()
                    Button("Close", systemImage: "xmark") { showsAI = false }.labelStyle(.iconOnly)
                }.padding(10)
                ReaderBookAIPanel(book: book, revisionID: book.pdfRevisionID, pdfAccess: ReaderAIPDFAccess(isEncrypted: reader.isEncrypted,
                    isLocked: false, allowsCopying: reader.allowsCopying), readSelection: {
                        guard isActive, let selection = content.selectedText, !selection.isEmpty else { return nil }
                        return ReaderAITextPassage(text: String(selection.prefix(ReaderAICurrentText.maximumCharacters)))
                    }, readCurrentText: { isActive && pageText?.0 == pageKey ? pageText?.1 : nil })
            }
            #endif
        }
            .task(id: isActive ? key : nil) {
                pageText = nil
                guard isActive, reader.allowsCopying, !reader.isEncrypted,
                      let page = try? await reader.text(key.page), !Task.isCancelled else { return }
                let limit = ReaderAICurrentText.maximumCharacters
                let text = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let passage = ReaderAITextPassage(text: String(text.prefix(limit)))
                pageText = (key, ReaderAICurrentText(label: String(localized: "Page \(key.page)"),
                                                    isPartial: text.count > limit || page.unmapped > 0, passage: passage))
            }
            .onDisappear { pageText = nil }
    }

    #if os(macOS)
    @Environment(\.readerPDFUsesSharedToolbar) private var sharedToolbar
    @Environment(\.readerPDFToolbarVisible) private var toolbarVisible
    @AppStorage("reader.pdf.pinsToolbar") private var pinned = true
    @AppStorage("reader.pdf.toolbarPosition") private var toolbarPosition: ReaderPDFToolbarPosition = .top
    private var chatWidth = ReaderChatSidebarWidth()
    #endif

    private var topBar: some View {
        VStack(spacing: 0) {
            documentToolbar.frame(height: 54)
            Divider()
        }.background(.bar)
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if !sharedToolbar && !immersive && toolbarVisible { topBar }
            readingArea
                .padding(toolbarPosition.edge, content.selected == nil || immersive ? 0 : ReaderPDFToolbarPosition.thickness)
                .overlay { if !immersive && content.selected != nil { documentModeToolbar.disabled(content.editingProperties) } }
            #else
            if !immersive {
                topBar
                if content.selected != nil { documentModeToolbar.frame(height: 44).disabled(content.editingProperties) }
            }
            readingArea
            #endif
        }
        .onChange(of: canImmerse) { _, allowed in
            if isActive && !allowed { controls?.show() }
        }
        #if os(macOS)
        .preference(key: ReaderPDFSplitToolbar.self, value: sharedToolbar && isActive && !immersive
                    ? [(pane?.side ?? .primary): AnyView(topBar)] : [:])
        .preference(key: ReaderPDFToolbarHeld.self, value: isActive && (content.isFinding || content.selected != nil))
        #else
        .modifier(ReaderIdleImmersion(enabled: UIDevice.current.userInterfaceIdiom == .pad && isActive &&
            canImmerse && !showsAI && !content.sidebar.wrappedValue))
        .accessibilityAction(named: Text("Show or Hide Reading Controls")) {
            if isActive && canImmerse { controls?.toggle() }
        }
        #endif
    }

    private var readingArea: some View {
        GeometryReader { proxy in
            let withChat = showsAI && !immersive && canShowAI
            #if os(macOS)
            let width = chatWidth.width(in: proxy.size.width)
            #else
            let width = min(350, proxy.size.width * 0.6)
            #endif
            let bottom = !withChat && proxy.size.width < 650
            let height = content.editingProperties
                ? min(proxy.size.height, max(360, proxy.size.height * 0.65))
                : min(260, proxy.size.height * 0.45)
            let reserved = bottom || (!withChat && content.properties == nil) ? 0 : width + 1
            let compact = proxy.size.width - reserved < 650
            let layout = bottom ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                pages(compact: compact, width: proxy.size.width - reserved)
                    .disabled(content.editingProperties)
                if withChat || content.properties != nil {
                    let column = GeometryReader { panel in
                        let split = withChat && content.properties != nil
                        let half = max(0, panel.size.height - 1) / 2
                        let available = split ? half : panel.size.height
                        VStack(spacing: 0) {
                            if withChat {
                                chat.frame(width: panel.size.width, height: available).clipped()
                            }
                            if let properties = content.properties {
                                if split { Divider().frame(height: 1) }
                                Group {
                                    if content.editingProperties && available < 360 {
                                        ScrollView { properties.frame(height: 480) }
                                    } else {
                                        properties
                                    }
                                }
                                .frame(width: panel.size.width, height: available, alignment: .top)
                                .clipped()
                            }
                        }
                    }
                    #if os(macOS)
                    if !bottom {
                        chatWidth.column(in: proxy.size.width) { column }
                    } else {
                        Divider()
                        column.frame(height: height)
                    }
                    #else
                    Divider()
                    column
                        .frame(width: bottom ? nil : width, height: bottom ? height : nil)
                        .frame(maxWidth: bottom ? .infinity : nil, maxHeight: bottom ? nil : .infinity, alignment: .top)
                        .background(.background)
                    #endif
                }
            }
        }
    }

    private func pages(compact: Bool, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if !immersive && content.sidebar.wrappedValue && !compact {
                content.navigationPanel(false).frame(width: 288)
                Divider()
            }
            content.document
                #if os(iOS)
                .simultaneousGesture(TapGesture().onEnded {
                    guard isActive else { return }
                    if immersive {
                        controls?.show()
                    } else if canImmerse && !showsAI && !content.sidebar.wrappedValue {
                        controls?.hide()
                    }
                })
                #endif
                .overlay(alignment: .trailing) {
                    if !immersive && content.selected == nil && content.readingDocument.count > 1 {
                        ReaderPDFPositionRail(fraction: content.progress, visibleFraction: nil,
                            pageLabel: { Text(verbatim: content.pageLabel(at: $0)) },
                            seek: { content.seek(to: $0) }, step: { content.step(forward: $0) }, visible: true)
                            .frame(width: ReaderPDFPositionRail.width)
                            .padding(.vertical, 12)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !immersive && content.selected == nil {
                        Text(verbatim: content.pageLabel(at: nil)).font(.caption.monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 4).background(.regularMaterial, in: Capsule())
                            .padding(.bottom, 8).allowsHitTesting(false)
                    }
                }
        }
        .overlay(alignment: .leading) {
            if !immersive && content.sidebar.wrappedValue && compact {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.15).onTapGesture { content.sidebar.wrappedValue = false }
                    content.navigationPanel(true)
                        .frame(width: min(288, width))
                        .background(.background)
                }
            }
        }
    }

    private var documentToolbar: some View {
        let navigation = content.navigation.disabled(content.editingProperties)
        let editing = AnyView(documentEditingTools(compact: false).disabled(content.editingProperties))
        let compactEditing = AnyView(documentEditingTools(compact: true).disabled(content.editingProperties))
        let reading = HStack(spacing: 8) {
            content.reading.disabled(content.editingProperties)
            if canShowAI {
                Button { showsAI.toggle() } label: {
                    Label("AI", systemImage: "sparkles")
                        .foregroundStyle(showsAI ? Color.accentColor : .primary)
                }
                .help("AI")
                .accessibilityIdentifier("ReaderPDFAI")
            }
            #if os(macOS)
            Button { pinned.toggle() } label: {
                Label("Always Show Toolbar", systemImage: pinned ? "pin.fill" : "pin")
            }.help("Always Show Toolbar")
            #endif
            Button { controls?.hide() } label: {
                Label("Immersive Reading", systemImage: "rectangle.inset.filled")
            }
            .disabled(!canImmerse || controls == nil)
            .help("Immersive Reading")
            .accessibilityIdentifier("ReaderPDFImmersive")
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                navigation.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                editing
                Spacer(minLength: 0)
                reading.fixedSize(horizontal: true, vertical: false)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    navigation
                    compactEditing
                    reading
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
    }

    private var documentModeToolbar: some View {
        #if os(macOS)
        ReaderPDFModeToolbar(position: $toolbarPosition) {
            ReaderPDFAnnotationToolButton(title: "Pan", selected: content.pan, action: content.selectPan) { _ in
                Image(systemName: "hand.raised").font(.body)
            }
            .accessibilityIdentifier("ReaderPDFPan")
        } actions: { vertical in
            content.actions(vertical)
        }
        #else
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                content.actions(false).fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal) { content.actions(false) }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: .infinity)
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("ReaderPDFModeTools")
        #endif
    }

    @ViewBuilder
    private func documentEditingTools(compact: Bool) -> some View {
        if !content.modes.isEmpty {
            HStack(spacing: 8) {
                if compact {
                    #if os(macOS)
                    toolModeButtons
                    #else
                    Menu("Editing Tools", systemImage: "slider.horizontal.3") {
                        ForEach(content.modes, id: \.self) { mode in
                            Button {
                                content.toggle(mode)
                            } label: {
                                if content.selected == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    }
                    #endif
                } else {
                    toolModeButtons
                }
            }
            .padding(.horizontal, compact ? 4 : 10)
            .frame(height: ReaderPresentation.editingToolsHeight)
            #if os(iOS)
            .background(.quaternary, in: .rect(cornerRadius: 11))
            #endif
        }
    }

    private var toolModeButtons: some View {
        HStack(spacing: 2) {
            ForEach(content.modes, id: \.self) { mode in
                Button {
                    content.toggle(mode)
                } label: {
                    Label(mode.title, systemImage: mode.rawValue)
                        .labelStyle(.titleAndIcon)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        #if os(macOS)
                        .foregroundStyle(content.selected == mode ? Color.accentColor : .primary)
                        #else
                        .background {
                            if content.selected == mode { Capsule().fill(.background) }
                        }
                        .contentShape(.rect)
                        #endif
                }
                #if os(macOS)
                .buttonStyle(ReaderPDFToolbarButtonStyle())
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityAddTraits(content.selected == mode ? .isSelected : [])
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}
