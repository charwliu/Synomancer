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
                ReaderBookAIPanel(book: book, revisionID: book.pdfRevisionID, pdfAccess: ReaderAIPDFAccess(isEncrypted: reader.isEncrypted,
                    isLocked: false, allowsCopying: reader.allowsCopying), readSelection: {
                        guard isActive, let selection = content.selectedText, !selection.isEmpty else { return nil }
                        return ReaderAITextPassage(text: String(selection.prefix(ReaderAICurrentText.maximumCharacters)))
                    }, readCurrentText: { isActive && pageText?.0 == pageKey ? pageText?.1 : nil })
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
    @AppStorage("reader.pdf.pinsToolbar") private var pinned = true
    @AppStorage("reader.pdf.toolbarPosition") private var toolbarPosition: ReaderPDFToolbarPosition = .top
    @State private var insets = PDFSidebarInsets()
    #endif

    private var sections: [ReaderSidebarSection] {
        #if os(macOS)
        var result: [ReaderSidebarSection] = [.contents, .annotations, .pages]
        if content.hasBookmarks { result.insert(.bookmarks, at: 0) }
        return result
        #else
        var result: [ReaderSidebarSection] = [.contents, .annotations, .pages]
        if content.hasBookmarks { result.insert(.bookmarks, at: 1) }
        if canShowAI { result.append(.ai) }
        return result
        #endif
    }

    private var section: Binding<ReaderSidebarSection?> {
        Binding(get: {
            guard !immersive, content.sidebar.wrappedValue else { return nil }
            #if os(iOS)
            if showsAI && canShowAI { return .ai }
            #endif
            switch content.panel.wrappedValue {
            case .contents: return .contents
            case .bookmarks: return .bookmarks
            case .annotations: return .annotations
            case .thumbnails: return .pages
            case .search: return .search
            }
        }, set: { value in
            #if os(iOS)
            showsAI = value == .ai
            #endif
            content.sidebar.wrappedValue = value != nil
            switch value {
            case .contents: content.panel.wrappedValue = .contents
            case .bookmarks: content.panel.wrappedValue = .bookmarks
            case .annotations: content.panel.wrappedValue = .annotations
            case .pages: content.panel.wrappedValue = .thumbnails
            case .search: content.panel.wrappedValue = .search
            default: break
            }
        })
    }

    private var rightSidebar: AnyView? {
        #if os(macOS)
        guard !immersive, pane?.isReading != false else { return nil }
        if showsAI {
            return AnyView(VStack(spacing: 0) {
                chat
                if let properties = content.properties {
                    Divider()
                    properties
                }
            })
        }
        return content.properties
        #else
        return nil
        #endif
    }

    var body: some View {
        ReaderSidebarLayout(section: section, sections: sections,
                            usesFullReader: ReaderPresentation.usesFullReader && pane == nil,
                            usesGroupedDocumentToolbar: true,
                            documentToolOptions: content.selected == nil || immersive ? nil :
                                AnyView(documentModeToolbar.disabled(content.editingProperties)),
                            documentProperties: rightSidebar) {
            readingArea
        } panel: { current, didNavigate in
            Group {
                switch current {
                case .contents: content.panelContent(.contents, didNavigate)
                case .annotations: content.panelContent(.annotations, didNavigate)
                case .pages: content.panelContent(.thumbnails, didNavigate)
                case .bookmarks: content.panelContent(.bookmarks, didNavigate)
                case .ai: chat
                case .search: content.panelContent(.search, didNavigate)
                }
            }.disabled(content.editingProperties)
        } tools: {
            documentToolbar
        }
        #if os(macOS)
        .reportingPDFSidebarInsets(to: { insets = $0 }, toolbarPosition: toolbarPosition)
        #endif
        .onChange(of: canImmerse) { _, allowed in
            if isActive && !allowed { controls?.show() }
        }
        #if os(macOS)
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
        #if os(macOS)
        pages.padding(.leading, insets.leading).padding(.trailing, insets.trailing)
        #else
        GeometryReader { proxy in
            let bottom = proxy.size.width < 650
            let layout = bottom ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                pages
                if let properties = content.properties {
                    Divider()
                    properties.frame(width: bottom ? nil : min(350, proxy.size.width * 0.45),
                                     height: bottom ? proxy.size.height * 0.45 : nil)
                }
            }
        }
        .padding(.top, !immersive && ReaderPresentation.usesFullReader ?
            ReaderPresentation.toolbarHeight + (content.selected == nil ? 0 : 44) + (tabBar == nil ? 0 : ReaderTabBar.height) : 0)
        .onChange(of: content.sidebar.wrappedValue) { _, visible in if !visible { showsAI = false } }
        .onChange(of: content.panel.wrappedValue) { _, _ in showsAI = false }
        #endif
    }

    #if os(iOS)
    @Environment(\.readerTabBar) private var tabBar
    #endif

    private var pages: some View {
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
            .disabled(content.editingProperties && !content.allowsPageInteraction)
    }

    private var documentToolbar: some View {
        let navigation = content.navigation.disabled(content.editingProperties)
        let editing = AnyView(documentEditingTools(compact: false).disabled(content.editingProperties))
        let compactEditing = AnyView(documentEditingTools(compact: true).disabled(content.editingProperties))
        let reading = HStack(spacing: 8) {
            content.reading.disabled(content.editingProperties)
            if canShowAI {
                Button {
                    #if os(macOS)
                    showsAI.toggle()
                    #else
                    section.wrappedValue = showsAI ? nil : .ai
                    #endif
                } label: {
                    Label("AI", systemImage: "sparkles")
                        .foregroundStyle(showsAI ? Color.accentColor : .primary)
                }
                .disabled(content.editingProperties)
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

    private func annotationButton(_ button: PDFViewer.AnnotationButton) -> AnyView {
        #if os(macOS)
        let ink = Color(red: button.ink.r, green: button.ink.g, blue: button.ink.b)
        #endif
        return AnyView(ReaderPDFAnnotationToolButton(title: button.title, selected: button.selected,
                                                      action: button.action) { styled in
            #if os(macOS)
            if let markup = button.markup {
                WorkspaceMarkupIcon(kind: markup, color: styled ? ink : nil)
            } else if button.icon == "pencil.tip.crop.circle" {
                ReaderPDFPenToolIcon(color: styled ? ink : nil)
            } else if button.icon == "eraser" {
                ReaderPDFEraserToolIcon(color: styled ? ink : nil)
            } else {
                Image(systemName: button.icon).font(.body)
                    .foregroundStyle(button.icon == "note.text" ? ink : Color.primary)
            }
            #else
            Image(systemName: button.icon).font(.body)
            #endif
        })
    }

    private var documentModeToolbar: some View {
        #if os(macOS)
        ReaderPDFModeToolbar(position: $toolbarPosition) {
            ReaderPDFAnnotationToolButton(title: "Pan", selected: content.pan, action: content.selectPan) { _ in
                Image(systemName: "hand.raised").font(.body)
            }
            .accessibilityIdentifier("ReaderPDFPan")
        } actions: { vertical in
            content.actions(vertical, annotationButton)
        }
        #else
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                content.actions(false, annotationButton).fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal) { content.actions(false, annotationButton) }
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

#if os(macOS)
private struct WorkspaceMarkupLine: Shape {
    let wavy: Bool

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            if wavy {
                let waves = max(1, Int((rect.width / 10).rounded()))
                let steps = waves * 8
                for step in 1...steps {
                    let progress = CGFloat(step) / CGFloat(steps)
                    path.addLine(to: CGPoint(x: rect.minX + rect.width * progress,
                                             y: rect.midY + rect.height * 0.3 * sin(progress * CGFloat(waves) * 2 * .pi)))
                }
            } else {
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

private struct WorkspaceMarkupIcon: View {
    let kind: PDFCore.PDFMarkupStyle
    var color: Color?

    var body: some View {
        ZStack {
            if kind == .highlight {
                RoundedRectangle(cornerRadius: 3).fill(color ?? .primary.opacity(0.8)).frame(width: 20, height: 20)
            }
            Text(verbatim: "A")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(kind == .highlight ? Color(nsColor: .windowBackgroundColor) : .primary)
            if kind != .highlight {
                WorkspaceMarkupLine(wavy: kind == .squiggly)
                    .stroke(color ?? .primary, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .frame(width: 19, height: 5)
                    .offset(y: kind == .strikeOut ? -0.8 : 9.5)
            }
        }
        .frame(width: 23, height: 23)
        .accessibilityHidden(true)
    }
}
#endif
