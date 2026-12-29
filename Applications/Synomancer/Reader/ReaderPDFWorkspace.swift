import CoreTransferable
import UniformTypeIdentifiers
@_spi(PDFRendering) import PDFCore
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
    @State private var selectedStamp = ReaderPDFStamp.standardStamps[0]
    @State private var selectedSignature: ReaderPDFSignaturePreset?
    @State private var placementError: String?
    @State private var newSignature = false

    private var toolProperties: AnyView? {
        if content.placement == .oneTimeSignature { return nil }
        if content.placement != nil || content.activeStamp != nil {
            return AnyView(ReaderPDFPlacementPanel(content: content, selectedStamp: $selectedStamp,
                signature: $selectedSignature, operationError: $placementError))
        }
        return content.properties
    }

    private func place(page: Int, point: CGPoint, size: CGSize) {
        guard let panel = content.placement else { return }
        let desired = panel == .stamp ? selectedStamp.nominalSize : CGSize(width: 145, height: 58)
        let width = min(size.width, desired.width), height = min(size.height, desired.height)
        let rect = CGRect(x: min(max(0, point.x - width / 2), size.width - width),
                          y: min(max(0, point.y - height / 2), size.height - height), width: width, height: height)
        do {
            if panel == .stamp {
                try content.applyStamp(selectedStamp.applied(), page: page, rect: rect)
            } else if let selectedSignature {
                try content.applySignature(selectedSignature, page: page, rect: rect)
            }
        } catch { placementError = error.localizedDescription }
    }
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
                if let properties = toolProperties {
                    Divider()
                    properties
                }
            })
        }
        return toolProperties
        #else
        return nil
        #endif
    }

    var body: some View {
        ReaderSidebarLayout(section: section, sections: sections,
                            usesFullReader: ReaderPresentation.usesFullReader && pane == nil,
                            usesGroupedDocumentToolbar: true,
                            documentToolOptions: content.selected == nil || immersive ? nil :
                                AnyView(documentModeToolbar.disabled(content.editingProperties && !(content.selected == .annotate && content.allowsAnnotationTools))),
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
            }.disabled(current == .annotations ? !content.allowsAnnotationList : content.editingProperties)
        } tools: {
            documentToolbar
        }
        #if os(macOS)
        .reportingPDFSidebarInsets(to: { insets = $0 }, toolbarPosition: toolbarPosition)
        .background {
            if showsPanZoom && isActive {
                WorkspacePanZoomWindow(content: content, presented: $showsPanZoom)
            }
        }
        .preference(key: ReaderPDFLayoutSidebar.self, value: isActive && splitOptions?.showsSidebar.wrappedValue == true
            ? AnyView(pdfLayoutOptions) : nil)
        .onChange(of: section.wrappedValue, initial: true) { _, current in
            guard isActive else { return }
            if let current, current.isPDFNavigation { lastNavigationSection = current }
            splitOptions?.navigationSection.wrappedValue = current
        }
        .onChange(of: splitOptions?.showsSidebar.wrappedValue) { _, shown in
            if shown == true { section.wrappedValue = nil }
        }
        .onChange(of: isActive) { _, active in
            if active && pane != nil { section.wrappedValue = splitOptions?.navigationSection.wrappedValue }
        }
        #endif
        .alert("PDF", isPresented: Binding(get: { placementError != nil }, set: { if !$0 { placementError = nil } })) {
            Button("OK") { placementError = nil }
        } message: { Text(placementError ?? "") }
        .sheet(isPresented: $newSignature, onDismiss: {
            if selectedSignature == nil && content.placement == .oneTimeSignature { content.closePlacement() }
        }) {
            ReaderPDFSignatureView { selectedSignature = $0 }
        }
        .onChange(of: content.placement) { _, panel in
            if panel != nil { controls?.show() }
            if panel != .signature { selectedSignature = nil }
            if panel == .oneTimeSignature { newSignature = true }
        }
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
                if let properties = toolProperties {
                    Divider()
                    let placing = content.placement != nil || content.activeStamp != nil
                    properties.frame(width: bottom ? nil : min(placing ? 255 : 350, proxy.size.width * 0.45),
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
        content.placedDocument(place)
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

    private var documentNavigation: some View {
        #if os(macOS)
        pdfLeadingTools
        #else
        HStack(spacing: 8) {
            if let tabBar {
                ReaderPublicationExitButton(tabBar: tabBar, followsTheme: true)
            } else {
                content.navigation
            }
            Menu {
                Picker("Page Layout", selection: content.displayMode) {
                    Text("Single Page").tag(PDFDisplayMode.singlePage)
                    Text("Single Page Continuous").tag(PDFDisplayMode.singlePageContinuous)
                    Text("Two Pages").tag(PDFDisplayMode.twoUp)
                    Text("Two Pages Continuous").tag(PDFDisplayMode.twoUpContinuous)
                }
                if content.displayMode.wrappedValue.showsSpread {
                    Toggle("Show first page alone", isOn: content.firstPageAlone)
                }
                Button("Page Thumbnails", action: content.browsePages)
                if let comparisonMenu { comparisonMenu }
            } label: {
                Label("Pages", systemImage: "square.grid.2x2")
            } primaryAction: {
                section.wrappedValue = section.wrappedValue == .pages ? nil : .pages
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .accessibilityIdentifier("ReaderPDFPages")
            .disabled(content.editingProperties)
        }
        .controlSize(.large)
        #endif
    }

    #if os(macOS)
    @Environment(\.readerPDFSplitOptions) private var splitOptions
    @State private var lastNavigationSection: ReaderSidebarSection = .contents
    @State private var showsPanZoom = false
    @State private var showingZoomOptions = false
    @State private var customZoom = ""
    private var zoomPercentage: Int? { Int((content.zoom.wrappedValue * 100).rounded()) }
    private var sidebarSection: ReaderSidebarSection? {
        get { section.wrappedValue }
        nonmutating set { section.wrappedValue = newValue }
    }

    private var pdfSidebarButton: some View {
        let isShowing = sidebarSection?.isPDFNavigation == true
        return Button("Reader Sidebar", systemImage: "sidebar.leading") {
            splitOptions?.showsSidebar.wrappedValue = false
            sidebarSection = isShowing ? nil : (content.editingProperties ? .annotations : lastNavigationSection)
        }
        .foregroundStyle(isShowing ? Color.accentColor : .primary)
        .accessibilityIdentifier("ReaderPDFSidebarToggle")
        .accessibilityValue(isShowing ? sidebarSection?.title ?? "" : String(appLocalized: "Hidden"))
        .accessibilityAddTraits(isShowing ? .isSelected : [])
        .help(isShowing ? "Hide Reader Sidebar" : "Show Reader Sidebar")
    }

    private var pdfLeadingTools: some View {
        HStack(spacing: 8) {
            pdfSidebarButton
            pdfPageControls.disabled(content.editingProperties)
        }
        .buttonStyle(ReaderPDFToolbarButtonStyle())
    }

    private var pdfPageControls: some View {
        let layoutVisible = splitOptions?.showsSidebar.wrappedValue == true
        return HStack(spacing: 8) {
            Button(action: content.browsePages) {
                Label("Page Thumbnails", systemImage: "square.grid.2x2").padding(5)
            }
            .accessibilityIdentifier("ReaderPDFPages")
            .help("Page Thumbnails")
            Button {
                if !layoutVisible { sidebarSection = nil }
                splitOptions?.showsSidebar.wrappedValue = !layoutVisible
            } label: {
                Label("Page Layout", systemImage: "book")
                    .padding(5)
                    .foregroundStyle(layoutVisible ? Color.accentColor : .primary)
            }
            .accessibilityIdentifier("ReaderPDFPageLayout")
            .accessibilityAddTraits(layoutVisible ? .isSelected : [])
            .help(layoutVisible ? "Hide Layout Sidebar" : "Show Layout Sidebar")
            .disabled(splitOptions == nil)
            Button {
                customZoom = zoomPercentage.map { String($0) } ?? ""
                showingZoomOptions.toggle()
            } label: {
                HStack(spacing: 5) {
                    if let zoomPercentage { Text("\(zoomPercentage)%").monospacedDigit() }
                    else { Text("Zoom") }
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .frame(minWidth: 58)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
            }
            .popover(isPresented: $showingZoomOptions, arrowEdge: .bottom) { pdfZoomOptions }
            .accessibilityLabel("Zoom")
            .accessibilityValue(zoomPercentage.map { "\($0)%" } ?? "")
            .accessibilityIdentifier("ReaderPDFZoom")
            .help("Zoom")
            HStack(spacing: 0) {
                Button("Zoom Out", systemImage: "minus") { content.zoom.wrappedValue = max(0.25, content.zoom.wrappedValue - 0.25) }
                    .accessibilityIdentifier("ReaderPDFZoomOut")
                    .help("Zoom Out")
                    .disabled(content.zoom.wrappedValue <= 0.25)
                Button("Zoom In", systemImage: "plus") { content.zoom.wrappedValue = min(4, content.zoom.wrappedValue + 0.25) }
                    .accessibilityIdentifier("ReaderPDFZoomIn")
                    .help("Zoom In")
                    .disabled(content.zoom.wrappedValue >= 4)
            }
            .font(.system(size: 13, weight: .medium))
            .overlay {
                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 1, height: 16)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var pdfLayoutOptions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Layout Options").font(.headline)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Page Layout").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Picker("Page Layout", selection: Binding(
                        get: { content.displayMode.wrappedValue.showsSpread }, set: { spread in
                            content.displayMode.wrappedValue = content.displayMode.wrappedValue.isContinuous
                                ? (spread ? .twoUpContinuous : .singlePageContinuous) : (spread ? .twoUp : .singlePage)
                         }
                    )) {
                        Label("Single Page", systemImage: "doc").tag(false)
                        Label("Two Pages", systemImage: "book").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Toggle("Continuous Scrolling", isOn: Binding(
                        get: { content.displayMode.wrappedValue.isContinuous },
                        set: { continuous in
                            content.displayMode.wrappedValue = content.displayMode.wrappedValue.showsSpread
                                ? (continuous ? .twoUpContinuous : .twoUp) : (continuous ? .singlePageContinuous : .singlePage)
                        }
                    ))
                    if content.displayMode.wrappedValue.showsSpread {
                        Toggle("Show first page alone", isOn: content.firstPageAlone)
                    }
                }
                if let splitOptions {
                    Divider()
                    pdfSplitOptions(splitOptions)
                }
            }
            .padding(16)
        }
        .labelStyle(.titleAndIcon)
        .frame(maxHeight: .infinity)
        .background(.bar)
        .accessibilityIdentifier("ReaderPDFLayoutOptions")
    }

    private func pdfSplitOptions(_ options: ReaderPDFSplitOptions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Split View").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(ReaderPDFSplitLayout.allCases) { layout in
                    let isSelected = layout == options.layout
                    Button {
                        options.select(layout)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: layout.icon).font(.title3)
                            Text(layout.title).font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(isSelected ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2))
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            if options.layout != .none {
                options.documents
            }
        }
    }

    private var pdfZoomOptions: some View {
        VStack(alignment: .leading, spacing: 5) {
            zoomOption("Fit Page") {
                content.fitPage()
            }
            zoomOption("Fit Width") {
                content.zoom.wrappedValue = 1
            }
            Divider()
            zoomOption("Pan & Zoom") { showsPanZoom = true }
                .accessibilityIdentifier("ReaderPDFPanZoom")
            Divider()
            ForEach([25, 50, 75, 100, 150, 200], id: \.self) { percentage in
                zoomOption("\(percentage)%") { setZoomPercentage(Double(percentage)) }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("Custom Zoom", text: $customZoom)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("ReaderPDFCustomZoom")
                    .onSubmit(applyCustomZoom)
                Button("Apply", action: applyCustomZoom).disabled(customZoomValue == nil)
            }
        }
        .padding(12)
        .frame(width: 230)
        .accessibilityIdentifier("ReaderPDFZoomOptions")
    }

    private func zoomOption(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            showingZoomOptions = false
            action()
        } label: {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).padding(5).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var customZoomValue: Double? {
        let input = customZoom.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "%")))
        guard let value = try? Double(input, format: .number), value.isFinite, value > 0 else { return nil }
        return value
    }

    private func applyCustomZoom() {
        guard let value = customZoomValue else { return }
        setZoomPercentage(value)
        showingZoomOptions = false
    }

    private func setZoomPercentage(_ percentage: Double) {
        content.zoom.wrappedValue = min(4, max(0.25, percentage / 100))
    }

    #else
    @Environment(\.readerPDFComparisonMenu) private var comparisonMenu
    #endif

    private var documentToolbar: some View {
        #if os(macOS)
        let navigation = documentNavigation
        #else
        let navigation = documentNavigation.disabled(content.editingProperties)
        #endif
        let editing = AnyView(documentEditingTools(compact: false).disabled(content.editingProperties && !content.allowsAnnotationTools))
        let compactEditing = AnyView(documentEditingTools(compact: true).disabled(content.editingProperties && !content.allowsAnnotationTools))
        let reading = HStack(spacing: 12) {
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
            #if os(iOS)
            if content.shareData != nil {
                Menu {
                    Button("Save", systemImage: "square.and.arrow.down") { content.save?() }
                        .disabled(content.save == nil).keyboardShortcut("s")
                    Button("Save As…", systemImage: "doc.on.doc") { content.saveAs?() }
                        .disabled(content.saveAs == nil).keyboardShortcut("s", modifiers: [.command, .shift])
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
            }
            #endif
            content.speechTools.disabled(content.editingProperties)
            if let bytes = content.shareData {
                let name = String(book.title.prefix(100)).replacingOccurrences(of: "/", with: "–")
                let item = WorkspacePDFShare(filename: name + ".pdf") { bytes }
                ShareLink(item: item, preview: SharePreview(book.title)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .help("Share")
                .disabled(content.editingProperties)
            }
            content.reading.disabled(content.editingProperties)
            #if os(iOS)
            ReaderSidebarToggle(section: section, defaultSection: content.editingProperties ? .annotations : .contents)
            #endif
        }
        #if os(macOS)
        .buttonStyle(ReaderPDFToolbarButtonStyle())
        #else
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        #endif
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                #if os(macOS)
                navigation.fixedSize(horizontal: true, vertical: false)
                #else
                navigation.frame(width: 176, alignment: .leading)
                #endif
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
        .contextMenu {
            #if os(macOS)
            Toggle("Always Show Toolbar", isOn: $pinned)
            #endif
            Button("Immersive Reading") { controls?.hide() }.disabled(!canImmerse || controls == nil)
        }
    }

    private func annotationButton(_ button: PDFViewer.AnnotationButton) -> AnyView {
        let ink = Color(red: button.ink.r, green: button.ink.g, blue: button.ink.b)
        return AnyView(ReaderPDFAnnotationToolButton(title: button.title, selected: button.selected,
                                                      action: button.action) { styled in
            if button.icon == "seal" {
                ReaderPDFStampToolIcon(color: styled ? Color(cgColor: selectedStamp.color.cgColor) : nil)
            } else if button.icon == "signature", styled, let selectedSignature {
                ReaderPDFSignaturePreview(preset: selectedSignature).frame(width: 26, height: 20)
            } else if button.icon == "textformat" {
                content.textToolIcon(styled: styled)
            } else if button.icon == "note.text" {
                WorkspaceNoteIcon(color: ink).frame(width: 20, height: 20)
            } else {
                #if os(macOS)
                if let markup = button.markup {
                    WorkspaceMarkupIcon(kind: markup, color: styled ? ink : nil)
                } else if button.icon == "pencil.tip.crop.circle" {
                    ReaderPDFPenToolIcon(color: styled ? ink : nil)
                } else if button.icon == "eraser" {
                    ReaderPDFEraserToolIcon(color: styled ? ink : nil)
                } else {
                    Image(systemName: button.icon).font(.body)
                        .foregroundStyle(styled && button.icon == "square.on.circle" ? ink : Color.primary)
                }
                #else
                Image(systemName: button.icon).font(.body)
                #endif
            }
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
                            .disabled(content.editingProperties && mode != .annotate)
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
                .disabled(content.editingProperties && mode != .annotate)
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

private struct WorkspacePDFShare: Transferable {
    let filename: String
    let data: @MainActor @Sendable () async throws -> Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { item in
            try await item.data()
        }
        .suggestedFileName { $0.filename }
    }
}

#if os(macOS)
private struct WorkspacePanZoomWindow: NSViewRepresentable {
    let content: PDFViewer.Workspace
    @Binding var presented: Bool

    func makeCoordinator() -> Coordinator { Coordinator(presented: $presented) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.preview = WorkspacePanZoomPreview(content: content)
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard let parent = view?.window else { return }
            coordinator?.show(in: parent)
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.close()
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        let presented: Binding<Bool>
        var preview: WorkspacePanZoomPreview? {
            didSet {
                if let preview, let host = panel?.contentViewController as? NSHostingController<WorkspacePanZoomPreview> {
                    host.rootView = preview
                }
            }
        }
        private var panel: NSPanel?

        init(presented: Binding<Bool>) { self.presented = presented }

        func show(in parent: NSWindow) {
            guard panel == nil, presented.wrappedValue, let preview else { return }
            let panel = NSPanel(contentRect: CGRect(origin: .zero, size: CGSize(width: 300, height: 440)),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: false)
            panel.title = String(appLocalized: "Pan & Zoom")
            panel.contentViewController = NSHostingController(rootView: preview)
            panel.contentMinSize = CGSize(width: 240, height: 240)
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            let parentFrame = parent.frame
            let screen = parent.screen?.visibleFrame ?? parentFrame
            let frame = panel.frame
            panel.setFrameOrigin(CGPoint(x: max(screen.minX, min(parentFrame.maxX - frame.width - 20, screen.maxX - frame.width)),
                                         y: max(screen.minY, min(parentFrame.maxY - frame.height - 56, screen.maxY - frame.height))))
            self.panel = panel
            parent.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
        }

        func close() {
            guard let panel else { return }
            panel.delegate = nil
            panel.parent?.removeChildWindow(panel)
            panel.close()
            self.panel = nil
        }

        func windowWillClose(_ notification: Notification) {
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            self.panel = nil
            presented.wrappedValue = false
        }
    }
}

private struct WorkspacePanZoomPreview: View {
    let content: PDFViewer.Workspace
    private var viewport: CGRect? { content.visibleRegion }
    private var pageIndex: Int { content.readingPage - 1 }
    private var pageCount: Int { content.readingDocument.count }
    private var scaleFactor: CGFloat { content.zoom.wrappedValue }
    @State private var percent = ""
    @FocusState private var editingZoom: Bool
    @State private var drag: ViewportDrag?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let page = content.overviewSize
                if page.width > 0, page.height > 0 {
                    let scale = min(geometry.size.width / page.width, geometry.size.height / page.height)
                    pagePreview(size: CGSize(width: page.width * scale, height: page.height * scale))
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
            .background(.quaternary)
            Divider()
            controls
        }
        .onChange(of: pageIndex) { _, _ in drag = nil }
        .onChange(of: scaleFactor, initial: true) { _, _ in if !editingZoom { updatePercent() } }
        .onChange(of: editingZoom) { _, focused in if !focused { updatePercent() } }
    }

    private func zoom(_ value: Double) {
        content.zoom.wrappedValue = min(4, max(0.25, value / 100))
    }

    private var controls: some View {
        HStack(spacing: 9) {
            control("Zoom Out", icon: "minus") { zoom(Double(scaleFactor) * 100 / 1.2) }
                .disabled(scaleFactor <= 0.25)
            TextField("Zoom Percentage", text: $percent)
                .labelsHidden()
                .multilineTextAlignment(.center)
                .monospacedDigit()
                .frame(width: 58)
                .focused($editingZoom)
                .onSubmit { submitZoom() }
            control("Zoom In", icon: "plus") { zoom(Double(scaleFactor) * 120) }
                .disabled(scaleFactor >= 4.0)
            Spacer(minLength: 4)
            control("First Page", icon: "arrow.up.to.line") { content.seek(to: 0) }.disabled(pageIndex == 0)
            control("Previous Page", icon: "chevron.up") { content.step(forward: false) }.disabled(pageIndex == 0)
            control("Next Page", icon: "chevron.down") { content.step(forward: true) }.disabled(pageIndex >= pageCount - 1)
            control("Last Page", icon: "arrow.down.to.line") { content.seek(to: 1) }.disabled(pageIndex >= pageCount - 1)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(.bar)
    }

    private func control(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .help(title)
    }

    private func pagePreview(size: CGSize) -> some View {
        content.overview
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .topLeading) {
                if let viewport {
                    let region = viewport.applying(CGAffineTransform(scaleX: size.width, y: size.height))
                    Canvas { context, _ in
                        context.stroke(Path(region), with: .color(.red), lineWidth: 1.5)
                        for point in Self.corners(of: region) {
                            let handle = Path(CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7))
                            context.fill(handle, with: .color(.white))
                            context.stroke(handle, with: .color(.red), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in updateDrag(value, size: size) }
                .onEnded { value in
                    updateDrag(value, size: size)
                    drag = nil
                })
            .accessibilityLabel("Page Overview")
    }

    private func submitZoom() {
        let input = percent.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "%")))
        if let value = try? Double(input, format: .number), value.isFinite, value > 0 { zoom(value) }
        updatePercent()
    }

    private func updatePercent() {
        percent = (Double(scaleFactor) * 100).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private static let pageRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func corners(of region: CGRect) -> [CGPoint] {
        [CGPoint(x: region.minX, y: region.minY), CGPoint(x: region.maxX, y: region.minY),
         CGPoint(x: region.minX, y: region.maxY), CGPoint(x: region.maxX, y: region.maxY)]
    }

    private struct ViewportDrag {
        let region: CGRect
        let scale: CGFloat
        let anchor: CGPoint
        let corner: CGPoint?
    }

    private func updateDrag(_ value: DragGesture.Value, size: CGSize) {
        guard let viewport, size.width > 0, size.height > 0 else { return }
        let location = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
        let interaction: ViewportDrag
        if let drag {
            interaction = drag
        } else {
            let start = CGPoint(x: value.startLocation.x / size.width, y: value.startLocation.y / size.height)
            let corner = Self.corners(of: viewport).first {
                hypot(($0.x - start.x) * size.width, ($0.y - start.y) * size.height) <= 9
            }
            let anchor = viewport.contains(start) || corner != nil ? start : CGPoint(x: viewport.midX, y: viewport.midY)
            interaction = ViewportDrag(region: viewport, scale: scaleFactor, anchor: anchor, corner: corner)
            drag = interaction
        }
        let region = interaction.region
        if let corner = interaction.corner {
            let opposite = CGPoint(x: corner.x == region.minX ? region.maxX : region.minX,
                                   y: corner.y == region.minY ? region.maxY : region.minY)
            let width = (location.x - interaction.anchor.x + corner.x - opposite.x) / (corner.x - opposite.x)
            let height = (location.y - interaction.anchor.y + corner.y - opposite.y) / (corner.y - opposite.y)
            let factor = max(0.01, abs(width - 1) >= abs(height - 1) ? width : height)
            let scale = min(4.0, max(0.25, interaction.scale / factor))
            let actual = interaction.scale / scale
            content.moveViewport(center: CGPoint(x: opposite.x + (corner.x - opposite.x) * actual / 2,
                                 y: opposite.y + (corner.y - opposite.y) * actual / 2), scale: scale)
        } else {
            let center = CGPoint(x: min(1, max(0, region.midX + location.x - interaction.anchor.x)),
                                 y: min(1, max(0, region.midY + location.y - interaction.anchor.y)))
            content.moveViewport(center: center, scale: interaction.scale)
        }
    }
}
#endif

private struct WorkspaceNoteIcon: View {
    let color: Color

    private var outline: Path {
        var bubble = Path()
        bubble.move(to: CGPoint(x: 0.31, y: 0.34))
        bubble.addCurve(to: CGPoint(x: 0.15, y: 0.55), control1: CGPoint(x: 0.20, y: 0.39),
                        control2: CGPoint(x: 0.15, y: 0.46))
        bubble.addCurve(to: CGPoint(x: 0.50, y: 0.80), control1: CGPoint(x: 0.15, y: 0.69),
                        control2: CGPoint(x: 0.31, y: 0.80))
        bubble.addCurve(to: CGPoint(x: 0.85, y: 0.55), control1: CGPoint(x: 0.69, y: 0.80),
                        control2: CGPoint(x: 0.85, y: 0.69))
        bubble.addCurve(to: CGPoint(x: 0.48, y: 0.30), control1: CGPoint(x: 0.85, y: 0.41),
                        control2: CGPoint(x: 0.69, y: 0.30))
        bubble.addQuadCurve(to: CGPoint(x: 0.25, y: 0.19), control: CGPoint(x: 0.38, y: 0.21))
        bubble.addQuadCurve(to: CGPoint(x: 0.31, y: 0.34), control: CGPoint(x: 0.31, y: 0.26))
        bubble.closeSubpath()
        return bubble
    }

    var body: some View {
        Canvas { context, size in
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: size.width, y: -size.height)
            let tile = Path(roundedRect: CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.92), cornerRadius: 0.05)
            let style = StrokeStyle(lineWidth: 0.033, lineJoin: .round)
            context.fill(tile, with: .color(color))
            context.stroke(tile, with: .color(.black), style: style)
            context.fill(outline, with: .color(.white))
            context.stroke(outline, with: .color(.black), style: style)
        }
    }
}
