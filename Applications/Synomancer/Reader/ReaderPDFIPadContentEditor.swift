#if os(iOS)
import PhotosUI
@_spi(PDFRendering) import PDFCore
import PDFRenderer
@_spi(PDFRendering) import GraphicsCore
@_spi(PDFRendering) import PDFViewer
import SwiftUI
import UniformTypeIdentifiers

enum ReaderPDFIPadContentTool: String, CaseIterable, Identifiable {
    case text, image, link, redact

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .text: "Text"
        case .image: "Image"
        case .link: "Link"
        case .redact: "Redact"
        }
    }

    var symbol: String {
        switch self {
        case .text: "text.cursor"
        case .image: "photo"
        case .link: "link"
        case .redact: "rectangle.and.pencil.and.ellipsis"
        }
    }
}

struct ReaderPDFIPadContentEditor: View {
    let tool: ReaderPDFIPadContentTool
    let pdfView: ReaderPDFNavigationView
    let document: PDFDocument
    let pageIDs: [String]
    let canEdit: Bool
    let floatingProperties: Bool
    let linksOnly: Bool
    let offersInsertionMenu: Bool
    @Binding var showsProperties: Bool
    let edit: (ReaderPDFEditing.Change) -> Void
    let moveLink: (ReaderPDFPageContent.Link) -> Void
    let redact: ([ReaderPDFPageContent.Region], ReaderPDFPageContent.Redaction, Bool, Bool) -> Void
    let dismiss: () -> Void
    let error: (String) -> Void

    @State private var textDraft: TextDraft?
    @State private var selectedText: TextDraft?
    @State private var textPointer: CGPoint?
    @State private var paragraphOutline: CGRect?
    @State private var paragraphCache: (page: PDFPage, regions: [ReaderPDFBodyText.Paragraph])?

    @State private var linkDraft: LinkDraft?
    @State private var linkBaseline: ReaderPDFPageContent.Link.Destination?
    @FocusState private var linkDestinationFocused: Bool
    @State private var imageTarget: ImageTarget?
    @State private var selectedRedaction: ReaderPDFPageContent.Region?
    @State private var objectMenuAnchor: (region: ReaderPDFPageContent.Region, frame: CGRect)?
    @State private var imageRegion: ReaderPDFPageContent.Region?
    @State private var importingImage = false
    @State private var choosingInsertionPhoto = false
    @State private var insertionPhoto: PhotosPickerItem?
    @State private var photoInsertion: InsertionPoint?
    @State private var resizeImage = false
    @State private var redactionStyle = ReaderPDFPageContent.Redaction.blackout
    @State private var manualMarks: [ReaderPDFPageContent.Region] = []
    @State private var query = ""
    @State private var matches = [[ReaderPDFPageContent.Region]]()
    @State private var marked = Set<[ReaderPDFPageContent.Region]>()
    @State private var cursor = 0
    private var redactionRegions: [ReaderPDFPageContent.Region] {
        Array(Set(manualMarks).union(marked.flatMap { $0 }))
    }
    @State private var drag: CGRect?

    private struct InsertionPoint {
        let page: PDFPage
        let pageID: String
        let point: CGPoint
    }

    private struct TextDraft: Identifiable {
        let id = UUID()
        let pageID: String
        let original: ReaderPDFBodyText.Line?
        let page: PDFPage
        let sourceLayout: ReaderPDFBodyText.SourceLayout?
        let initialStyle: ReaderPDFTextStyle
        var unchanged: Bool { original?.string == text && style == initialStyle && alignment == .left }
        let frame: CGRect
        var text: String
        var style: ReaderPDFTextStyle
        var insertionOffset: Int?
        var alignment = ReaderPDFBodyText.Alignment.left
    }

    private struct LinkDraft: Identifiable, Equatable {
        let id = UUID()
        let region: ReaderPDFPageContent.Region
        var original: ReaderPDFPageContent.ExistingLink?
        var webpage = true
        var destination = ""

        func resolvedDestination(pages: [String]) -> ReaderPDFPageContent.Link.Destination? {
            let input = destination.trimmingCharacters(in: .whitespacesAndNewlines)
            if webpage {
                guard let url = URL(string: input), ExternalLink.isWebURL(url) else { return nil }
                return .web(url)
            }
            guard let page = Int(input), page > 0, page <= pages.count else { return nil }
            return .page(pages[page - 1])
        }
    }

    private struct ImageTarget: Equatable {
        let region: ReaderPDFPageContent.Region
        let id: ReaderPDFPageContent.ImageID
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            editingOverlay
            if floatingProperties {
                Color.clear.frame(width: 32, height: 1)
                    .padding(.trailing, 24)
                    .allowsHitTesting(false)
                    .popover(isPresented: $showsProperties, arrowEdge: .top) {
                        ScrollView { properties.padding(16) }
                            .frame(width: 310)
                            .frame(idealHeight: 300)
                            .presentationCompactAdaptation(.popover)
                    }
            } else {
                properties
                    .padding(12)
                    .frame(maxWidth: 285)
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    .padding(8)
            }
        }
        .sheet(item: floatingProperties ? .constant(nil) : $textDraft) { draft in
            BodyTextSheet(draft: draft, artwork: pdfView.artwork.previewOriginal(on: draft.page).map { [$0] } ?? [],
                          save: saveText)
        }
        .sheet(item: floatingProperties ? .constant(nil) : $linkDraft) { draft in
            LinkSheet(draft: draft, pages: pageIDs) { result in
                edit(.link(result))
            }
        }
        .fileImporter(isPresented: $importingImage, allowedContentTypes: [.image], onCompletion: importImage)
        .photosPicker(isPresented: $choosingInsertionPhoto, selection: $insertionPhoto,
                      matching: .images, preferredItemEncoding: .current)
        .task(id: insertionPhoto) {
            guard let photo = insertionPhoto, let target = photoInsertion else { return }
            defer {
                if insertionPhoto == photo {
                    insertionPhoto = nil
                    photoInsertion = nil
                }
            }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else {
                    throw ReaderFailure.storage(String(appLocalized: "Could not open this image."))
                }
                try Task.checkCancellation()
                insertImage(data, at: target)
            } catch is CancellationError {
                return
            } catch { self.error(error.localizedDescription) }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: ReaderPDFNavigationView.readingViewportDidChange, object: pdfView
        )) { _ in
            refreshParagraphOutline()
            if let anchor = objectMenuAnchor, screenBounds(anchor.region) != anchor.frame {
                objectMenuAnchor = nil
                pdfView.dismissAnnotationActions()
            }
        }
        .onChange(of: tool) {
            updateTextPointer(nil)
            paragraphCache = nil
        }
        .onChange(of: textDraft != nil) { refreshParagraphOutline() }
        .onChange(of: linkDraft, initial: true) { updateLinkSelectionRendering() }
        .onChange(of: showsProperties) { wasShown, shown in
            if floatingProperties, tool == .link, wasShown, !shown { applyLinkDraft() }
        }
        .onDisappear {
            if tool == .link {
                pdfView.clearLinkRegionPreview()
                pdfView.showDraftLinkRegions([])
                pdfView.selectLinkRegion(nil)
            }
            if floatingProperties { finishInlineText(save: true) }
            if selectedText != nil || objectMenuAnchor != nil { pdfView.dismissAnnotationActions() }
        }
        .onChange(of: canEdit) { if !canEdit { updateTextPointer(nil) } }
        .onChange(of: ObjectIdentifier(document)) {
            if floatingProperties {
                textDraft = nil
                if selectedText != nil { pdfView.dismissAnnotationActions() }
                selectedText = nil
            }
            updateTextPointer(nil)
            paragraphCache = nil
            imageTarget = nil
            imageRegion = nil
            insertionPhoto = nil
            photoInsertion = nil
            choosingInsertionPhoto = false
            if let draft = linkDraft, let annotation = pdfView.selectedLinkRegion,
               let page = annotation.page, page.document === document {
                let index = document.index(for: page)
                let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == annotation.bounds }
                if pageIDs.indices.contains(index), let occurrence = matches.firstIndex(where: { $0 === annotation }) {
                    let region = ReaderPDFPageContent.Region(pageID: pageIDs[index], bounds: annotation.bounds)
                    let target = ReaderPDFPageContent.ExistingLink(pageID: region.pageID, bounds: region.bounds,
                                                                 occurrence: occurrence)
                    linkDraft = LinkDraft(region: region, original: target, webpage: draft.webpage,
                                          destination: draft.destination)
                } else {
                    linkDraft = nil
                }
            } else {
                linkDraft = nil
            }
            linkBaseline = linkDraft?.resolvedDestination(pages: pageIDs)
            selectedRedaction = nil
            objectMenuAnchor = nil
            manualMarks = []
            matches = []
            marked = []
            drag = nil
        }
    }

    private var editingOverlay: some View {
        GeometryReader { _ in
            editingCanvas
            if floatingProperties, (tool == .text || textDraft != nil), let frame = paragraphOutline {
                if let draft = textDraft {
                    inlineTextEditor(inlineTextBinding(for: draft), frame: frame)
                } else if let selectedText {
                    Color.clear
                        .contentShape(.rect)
                        .frame(width: frame.width, height: frame.height)
                        .onTapGesture { point in
                            var target = selectedText
                            let pagePoint = pdfView.convert(CGPoint(x: frame.minX + point.x, y: frame.minY + point.y), to: target.page)
                            target.insertionOffset = target.sourceLayout?.insertionOffset(atPDFPoint: pagePoint)
                            beginInlineText(target)
                        }
                        .onLongPressGesture { showTextMenu(for: selectedText, at: frame) }
                        .accessibilityLabel(selectedText.text)
                        .accessibilityAction(named: Text("Edit")) { beginInlineText(selectedText) }
                        .position(x: frame.midX, y: frame.midY)
                }
            }
            IPadPDFEditingInput(pdfView: pdfView, enabled: canEdit, taps: tool != .redact || floatingProperties,
                                drags: tool == .link || tool == .redact || (tool == .image && imageTarget != nil),
                                hovers: tool == .text,
                                createsLinkByHolding: tool == .link && !linksOnly && textDraft == nil && !showsProperties,
                                canTap: canTap, canDrag: canDrag, canHold: { insertionPoint(at: $0) != nil },
                                tapped: tapped, dragged: dragged, held: showInsertionMenu, hovered: updateTextPointer)
                .allowsHitTesting(false)
        }
    }

    private var editingCanvas: some View {
        Canvas { context, _ in
            if let paragraphOutline, textDraft == nil {
                let style = StrokeStyle(lineWidth: 1, dash: selectedText == nil ? [] : [4, 3])
                context.stroke(Path(paragraphOutline), with: .color(.accentColor), style: style)
            }
            if let drag {
                context.stroke(Path(drag), with: .color(.accentColor), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            if let rect = imageTarget.flatMap({ screenBounds($0.region) }) {
                context.stroke(Path(rect), with: .color(.accentColor), lineWidth: 1.5)
            }
            if matches.indices.contains(cursor) {
                for region in matches[cursor] {
                    if let rect = screenBounds(region) {
                        context.stroke(Path(rect), with: .color(.blue), lineWidth: 2)
                    }
                }
            }
            for region in redactionRegions {
                if let rect = screenBounds(region) {
                    context.fill(Path(rect), with: .color(.red.opacity(0.22)))
                    context.stroke(Path(rect), with: .color(region == selectedRedaction ? .accentColor : .red),
                                   lineWidth: region == selectedRedaction ? 2 : 1)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var properties: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tool.title).font(.headline)
                Spacer()
                if floatingProperties {
                    Button("Close Properties", systemImage: "xmark") { showsProperties = false }.labelStyle(.iconOnly)
                } else {
                    Button("Close Tool", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly)
                }
            }
            Group {
                switch tool {
                case .text:
                    if floatingProperties, let draft = textDraft {
                        BodyTextFormatControls(draft: inlineTextBinding(for: draft))
                    } else {
                        Text("Tap a paragraph to edit it, or tap an empty area to add a text block.")
                    }
                case .image:
                    if let target = imageTarget {
                        Button("Replace Image…") { imageRegion = target.region; importingImage = true }
                        Button("Rotate Right") {
                            let bounds = target.region.bounds
                            let rotated = CGRect(x: bounds.midX - bounds.height / 2, y: bounds.midY - bounds.width / 2,
                                                 width: bounds.height, height: bounds.width)
                            if let page = page(for: target.region), page.bounds(for: .cropBox).contains(rotated) {
                                edit(.image(.init(region: .init(pageID: target.region.pageID, bounds: rotated),
                                                  data: nil, target: target.id, quarterTurns: -1)))
                            } else { error(String(appLocalized: "The rotated image would extend beyond this page.")) }
                        }
                        Toggle("Resize When Dragging", isOn: $resizeImage)
                        Button("Delete Image", role: .destructive) {
                            edit(.image(.init(region: target.region, data: nil, target: target.id, removesTarget: true)))
                        }
                    } else {
                        Text("Tap an image to select it, or tap an empty area to insert one.")
                    }
                case .link:
                    if floatingProperties, let draft = Binding($linkDraft) {
                        LinkDestinationFields(draft: draft, focused: $linkDestinationFocused)
                            .task { linkDestinationFocused = true }
                            .onSubmit { applyLinkDraft(); showsProperties = false }
                            .onKeyPress(.escape) {
                                linkDraft = nil
                                linkBaseline = nil
                                showsProperties = false
                                return .handled
                            }
                    } else {
                        Text("Tap a link to edit it. Touch and hold, then drag to create one.")
                    }
                case .redact:
                    Picker("Appearance", selection: $redactionStyle) {
                        ForEach(ReaderPDFPageContent.Redaction.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Drag over sensitive content. The exported copy contains flattened pages.")
                    findControls
                    if !redactionRegions.isEmpty {
                        Button("Clear Marks") { manualMarks = []; marked = []; selectedRedaction = nil }
                        Button("Export Redacted Copy…") { redact(redactionRegions, redactionStyle, false, false) }
                        Button("Export Searchable Redacted Copy…") { redact(redactionRegions, redactionStyle, true, false) }
                        Text("精确模式重排字形，移除批注和外链，目录改用页码。复杂裁切与透明组所在页的图形会转成位图。图片和 Form 按每次绘制单独删改，其他位置的副本仍会保留。").font(.caption)
                        Button("精确删改副本…") { redact(redactionRegions, redactionStyle, false, true) }
                    }
                }
            }
            .font(.subheadline)
            .disabled(!canEdit)
        }
    }

    @ViewBuilder private var findControls: some View {
        HStack {
            TextField("Find Text", text: $query)
                .onChange(of: query) { matches = []; cursor = 0 }
            Button("查找") {
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                matches = document.findString(text, withOptions: .caseInsensitive).map { selection in
                    selection.selectionsByLine().flatMap { line in
                        line.pages.compactMap { page -> ReaderPDFPageContent.Region? in
                            let index = document.index(for: page)
                            let bounds = line.bounds(for: page).intersection(page.bounds(for: .cropBox))
                            guard pageIDs.indices.contains(index), !bounds.isEmpty else { return nil }
                            return .init(pageID: pageIDs[index], bounds: bounds)
                        }
                    }
                }.filter { !$0.isEmpty }
                if matches.isEmpty { error("未找到匹配文字。") } else { reveal(0) }
            }
        }
        if matches.indices.contains(cursor) {
            let match = matches[cursor]
            HStack {
                Button("上一处") { reveal(cursor - 1) }.disabled(cursor == 0)
                Text("\(cursor + 1)/\(matches.count)")
                Button("下一处") { reveal(cursor + 1) }.disabled(cursor + 1 >= matches.count)
                Button(marked.contains(match) ? "取消标记" : "标记") {
                    if marked.remove(match) == nil {
                        guard Set(redactionRegions).union(match).count <= 10_000 else {
                            error("一次最多标记 10000 个区域。")
                            return
                        }
                        marked.insert(match)
                    }
                }
            }
        }
    }

    private func reveal(_ index: Int) {
        guard matches.indices.contains(index), let region = matches[index].first,
              let page = page(for: region) else { return }
        cursor = index
        pdfView.go(to: region.bounds, on: page)
    }

    private func page(for region: ReaderPDFPageContent.Region) -> PDFPage? {
        pageIDs.firstIndex(of: region.pageID).flatMap { document.page(at: $0) }
    }

    private func screenBounds(_ region: ReaderPDFPageContent.Region) -> CGRect? {
        page(for: region).map { pdfView.convert(region.bounds, from: $0).standardized }
    }

    private func tapped(_ location: CGPoint) {
        guard canEdit, pdfView.document === document else { return }
        if floatingProperties, textDraft != nil {
            finishInlineText(save: true)
            return
        }
        guard let page = pdfView.page(for: location, nearest: false) else {
            if selectedText != nil {
                selectedText = nil
                pdfView.dismissAnnotationActions()
                refreshParagraphOutline()
            }
            return
        }
        let index = document.index(for: page)
        let point = pdfView.convert(location, to: page)
        let crop = page.bounds(for: .cropBox)
        guard pageIDs.indices.contains(index), crop.contains(point) else { return }
        let id = pageIDs[index]
        switch tool {
        case .text:
            prepareText(at: point, page: page, pageID: id)
        case .image:
            if let image = ReaderPDFPageContent.placedImages(on: page).last(where: { $0.contains(point) }) {
                let target = ImageTarget(region: .init(pageID: id, bounds: image.bounds), id: image.id)
                imageTarget = target
                resizeImage = false
                if floatingProperties { showImageMenu(for: target, image: image, page: page) }
            } else {
                imageTarget = nil
                imageRegion = .init(pageID: id, bounds: placement(at: point, in: crop, width: 144, height: 108))
                importingImage = true
            }
        case .link:
            guard let link = page.annotations.last(where: { $0.type == "Link" && $0.bounds.contains(point) }) else {
                if floatingProperties { linkDraft = nil; pdfView.dismissAnnotationActions() }
                return
            }
            let matching = page.annotations.filter { $0.type == "Link" && $0.bounds == link.bounds }
            guard let occurrence = matching.firstIndex(where: { $0 === link }) else { return }
            let target = ReaderPDFPageContent.ExistingLink(pageID: id, bounds: link.bounds, occurrence: occurrence)
            var next = LinkDraft(region: .init(pageID: id, bounds: link.bounds), original: target)
            switch ReaderPDFPageContent.LinkTarget(link, in: document) {
            case .web(let url):
                next.destination = url.absoluteString
            case .page(let number):
                next.webpage = false
                next.destination = String(number)
            case .unknown:
                break
            }
            if floatingProperties {
                if linkDraft?.original == target {
                    pdfView.dismissAnnotationActions()
                    showsProperties = true
                    return
                }
                linkBaseline = next.resolvedDestination(pages: pageIDs)
                linkDraft = next
                showLinkMenu(for: next)
            } else {
                linkDraft = next
            }
        case .redact:
            guard floatingProperties else { return }
            selectedRedaction = redactionRegions.filter { $0.pageID == id && $0.bounds.contains(point) }
                .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
            if let selectedRedaction { showRedactionMenu(for: selectedRedaction) }
            else { pdfView.dismissAnnotationActions() }
        }
    }

    private func paragraph(at point: CGPoint, on page: PDFPage) -> ReaderPDFBodyText.Paragraph? {
        if paragraphCache?.page !== page {
            paragraphCache = (page, ReaderPDFBodyText.paragraphs(on: page))
        }
        return paragraphCache?.regions.first { $0.bounds.insetBy(dx: -1, dy: -1).contains(point) }
    }

    private func updateTextPointer(_ location: CGPoint?) {
        if textPointer != location { textPointer = location }
        refreshParagraphOutline()
    }

    private func refreshParagraphOutline() {
        let selection = floatingProperties ? textDraft ?? selectedText : nil
        let outline: CGRect? = if let selection, selection.page.document === document,
                                 pdfView.visiblePages.contains(where: { $0 === selection.page }) {
            pdfView.convert(selection.frame, from: selection.page).standardized
        } else if let textPointer, canEdit, tool == .text, textDraft == nil, selectedText == nil,
                                  pdfView.document === document, pdfView.bounds.contains(textPointer),
                                  let page = pdfView.page(for: textPointer, nearest: false), page.rotation == 0,
                                  let paragraph = paragraph(at: pdfView.convert(textPointer, to: page), on: page) {
            pdfView.convert(paragraph.bounds, from: page).standardized
        } else {
            nil
        }
        if paragraphOutline != outline {
            if selectedText != nil { pdfView.dismissAnnotationActions() }
            paragraphOutline = outline
        }
    }

    private func prepareText(at point: CGPoint, page: PDFPage, pageID: String) {
        guard page.rotation == 0 else {
            error(ReaderFailure.unsupportedPDFBodyText.localizedDescription)
            return
        }
        let paragraph = paragraph(at: point, on: page)
        let selected = paragraph.flatMap { $0.selection(at: point, on: page) }
        guard selected != nil || (paragraph == nil && ReaderPDFBodyText.selection(at: point, on: page) == nil) else {
            error(ReaderFailure.unsupportedPDFBodyText.localizedDescription)
            return
        }
        let source = selected?.source
        var style = ReaderPDFTextStyle()
        if let line = selected?.lines.first, let attributed = line.attributedString, attributed.length > 0 {
            if let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont {
                style.size = min(144, max(4, font.pointSize))
                style.fontName = UIFont(name: font.fontName, size: style.size)?.fontName
            }
            if let color = attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor {
                style.foreground = Self.pdfColor(color)
            }
        }
        let crop = page.bounds(for: .cropBox)
        let frame = paragraph?.bounds ?? placement(at: point, in: crop, width: 180, height: 22)
        let layout = paragraph.flatMap { paragraph in
            selected.flatMap { ReaderPDFBodyText.SourceLayout(paragraph: paragraph, lines: $0.lines, page: page) }
        }
        let target = TextDraft(pageID: pageID, original: source, page: page, sourceLayout: layout, initialStyle: style,
                               frame: frame, text: source?.string ?? "", style: style,
                               insertionOffset: layout?.insertionOffset(atPDFPoint: point))
        guard floatingProperties else { textDraft = target; return }
        if source == nil || (selectedText?.page === page && selectedText?.original?.paragraphRanges == source?.paragraphRanges) {
            beginInlineText(target)
        } else {
            selectedText = target
            refreshParagraphOutline()
            if let paragraphOutline { showTextMenu(for: target, at: paragraphOutline) }
        }
    }

    private func showTextMenu(for target: TextDraft, at frame: CGRect) {
        guard canEdit, selectedText?.id == target.id else { return }
        var actions = [UIAction(title: String(appLocalized: "Properties"), image: UIImage(systemName: "slider.horizontal.3")) { _ in
            guard selectedText?.id == target.id else { return }
            beginInlineText(target)
            if textDraft?.id == target.id { showsProperties = true }
        }, UIAction(title: String(appLocalized: "Edit"), image: UIImage(systemName: "square.and.pencil")) { _ in
            guard selectedText?.id == target.id else { return }
            beginInlineText(target)
        }]
        if document.allowsCopying {
            actions.append(UIAction(title: String(appLocalized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                guard selectedText?.id == target.id, document.allowsCopying else { return }
                UIPasteboard.general.string = target.text
            })
        }
        pdfView.presentAnnotationActions(actions, at: frame)
    }

    private func beginInlineText(_ target: TextDraft) {
        guard canEdit, target.page.document === pdfView.document else { return }
        pdfView.dismissAnnotationActions()
        selectedText = nil
        textDraft = target
        refreshParagraphOutline()
    }

    private func finishInlineText(save: Bool) {
        guard let draft = textDraft else { return }
        textDraft = nil
        if showsProperties { showsProperties = false }
        refreshParagraphOutline()
        if save { saveText(draft) }
    }

    private func saveText(_ draft: TextDraft) {
        guard canEdit, draft.page.document === pdfView.document, !draft.unchanged,
              draft.original != nil || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        edit(.bodyText(.init(pageID: draft.pageID, original: draft.original, text: draft.text,
                             frame: draft.frame, style: draft.style, alignment: draft.alignment)))
    }

    private func inlineTextBinding(for draft: TextDraft) -> Binding<TextDraft> {
        Binding(get: { textDraft.flatMap { $0.id == draft.id ? $0 : nil } ?? draft }, set: { updated in
            if textDraft?.id == draft.id { textDraft = updated }
        })
    }

    private func inlineTextEditor(_ draft: Binding<TextDraft>, frame: CGRect) -> some View {
        let scale = frame.width / max(1, draft.wrappedValue.frame.width)
        return ParagraphEditor(draft: draft, scale: scale, wantsFocus: !showsProperties, ended: {
            if !showsProperties { finishInlineText(save: true) }
        }, cancel: { finishInlineText(save: false) })
        .id(draft.wrappedValue.id)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: frame.width)
        .background {
            if !draft.wrappedValue.unchanged {
                let target = draft.wrappedValue
                BodyTextPreview(draft: target, artwork: pdfView.artwork.previewOriginal(on: target.page).map { [$0] } ?? [],
                                viewportScale: scale)
            }
        }
        .overlay { Rectangle().strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
        .offset(x: frame.minX, y: frame.minY)
        .accessibilityLabel("Page Text")
    }

    private func placement(at point: CGPoint, in crop: CGRect, width: CGFloat, height: CGFloat) -> CGRect {
        let width = min(width, crop.width)
        let height = min(height, crop.height)
        return CGRect(x: max(crop.minX, min(crop.maxX - width, point.x)),
                      y: max(crop.minY, min(crop.maxY - height, point.y - height)), width: width, height: height)
    }

    private func insertionPoint(at location: CGPoint) -> InsertionPoint? {
        guard offersInsertionMenu, canEdit, !showsProperties, textDraft == nil, !choosingInsertionPhoto,
              insertionPhoto == nil, !importingImage, pdfView.document === document,
              !(tool == .text && paragraphOutline?.contains(location) == true),
              let page = pdfView.page(for: location, nearest: false) else { return nil }
        let index = document.index(for: page)
        let point = pdfView.convert(location, to: page)
        guard pageIDs.indices.contains(index), page.bounds(for: .cropBox).contains(point) else { return nil }
        return InsertionPoint(page: page, pageID: pageIDs[index], point: point)
    }

    private func showInsertionMenu(at location: CGPoint) {
        guard let target = insertionPoint(at: location) else { return }
        let anchor = CGRect(x: location.x - 1, y: location.y - 1, width: 2, height: 2)
        let pageAnchor = ReaderPDFPageContent.Region(pageID: target.pageID, bounds: pdfView.convert(anchor, to: target.page))
        objectMenuAnchor = (pageAnchor, screenBounds(pageAnchor) ?? anchor)
        let clipboard = UIPasteboard.general
        let canInsertText = target.page.rotation == 0
        let image = UIAction(title: String(appLocalized: "Image"), image: UIImage(systemName: "photo")) { _ in
            guard canInsert(at: target) else { return }
            photoInsertion = target
            choosingInsertionPhoto = true
        }
        let text = UIAction(title: String(appLocalized: "Text"), image: UIImage(systemName: "text.cursor"),
                            attributes: canInsertText ? [] : .disabled) { _ in
            insertText(at: target)
        }
        let paste = UIAction(title: String(appLocalized: "Paste"), image: UIImage(systemName: "document.on.clipboard"),
                             attributes: clipboard.hasImages || (canInsertText && clipboard.hasStrings) ? [] : .disabled) { _ in
            pasteContent(at: target)
        }
        pdfView.presentAnnotationActions([image, text, paste], at: anchor)
    }

    private func canInsert(at target: InsertionPoint) -> Bool {
        canEdit && pdfView.document === document && target.page.document === document
            && pageIDs.contains(target.pageID)
    }

    private func insertText(at target: InsertionPoint, pasted text: String? = nil) {
        guard canInsert(at: target), target.page.rotation == 0 else { return }
        let crop = target.page.bounds(for: .cropBox)
        let frame = placement(at: target.point, in: crop, width: 180, height: 22)
        let style = ReaderPDFTextStyle()
        if let text {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            edit(.bodyText(.init(pageID: target.pageID, original: nil, text: text,
                                 frame: frame, style: style, alignment: .left)))
        } else {
            pdfView.dismissAnnotationActions()
            textDraft = TextDraft(pageID: target.pageID, original: nil, page: target.page, sourceLayout: nil,
                                  initialStyle: style, frame: frame, text: "", style: style)
            refreshParagraphOutline()
        }
    }

    private func insertImage(_ data: Data, at target: InsertionPoint) {
        guard canInsert(at: target) else { return }
        let crop = target.page.bounds(for: .cropBox)
        do {
            let image = try ReaderPDFPageContent.pasteImage(data, on: target.pageID, in: crop,
                                                            pageRotation: target.page.rotation)
            let transform = target.page.transform(for: .cropBox)
            let size = image.region.bounds.applying(transform).size
            let bounds = placement(at: target.point.applying(transform), in: crop.applying(transform),
                                   width: size.width, height: size.height).applying(transform.inverted())
            edit(.image(.init(region: .init(pageID: target.pageID, bounds: bounds), data: image.data, name: image.name)))
        } catch { self.error(error.localizedDescription) }
    }

    private func pasteContent(at target: InsertionPoint) {
        guard canInsert(at: target) else { return }
        let clipboard = UIPasteboard.general
        if clipboard.hasImages {
            let imageType = clipboard.types.first { UTType($0)?.conforms(to: .image) == true }
            let data = imageType.flatMap { clipboard.data(forPasteboardType: $0) } ?? clipboard.image?.pngData()
            if let data { insertImage(data, at: target); return }
        }
        if target.page.rotation == 0, let text = clipboard.string { insertText(at: target, pasted: text) }
    }

    private func canTap(_ point: CGPoint) -> Bool {
        guard linksOnly, textDraft == nil else { return true }
        if linkDraft != nil { return true }
        guard let page = pdfView.page(for: point, nearest: false) else { return false }
        let location = pdfView.convert(point, to: page)
        return page.annotations.contains { $0.type == "Link" && $0.bounds.contains(location) }
    }

    private func canDrag(_ point: CGPoint) -> Bool {
        if tool == .link {
            guard !showsProperties, let draft = linkDraft, draft.original != nil else { return false }
            return pdfView.selectedLinkResizeHandle(at: point, radius: 12) != nil
                || screenBounds(draft.region)?.contains(point) == true
        }
        return tool != .image || imageTarget.flatMap { screenBounds($0.region) }?.contains(point) == true
    }

    private func dragged(from start: CGPoint, to end: CGPoint, finished: Bool) {
        guard canEdit, pdfView.document === document else {
            drag = nil
            if tool == .link { pdfView.clearLinkRegionPreview(unlessAwaitingRevision: true) }
            return
        }
        if tool == .link, let draft = linkDraft, let target = draft.original,
           let annotation = linkAnnotation(for: draft), let page = annotation.page,
           canDrag(start) {
            if start != end, let bounds = adjustedLinkBounds(target.bounds, from: start, to: end, on: page),
               bounds != target.bounds {
                pdfView.dismissAnnotationActions()
                pdfView.previewLinkRegion(annotation, at: bounds, awaitingRevision: finished)
                if finished { moveLink(.moving(target, to: bounds)) }
            } else {
                pdfView.clearLinkRegionPreview()
            }
            return
        }
        guard !linksOnly else { return }
        let bounds = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
        if tool == .image, let target = imageTarget, let page = page(for: target.region) {
            let first = pdfView.convert(start, to: page)
            let last = pdfView.convert(end, to: page)
            let crop = page.bounds(for: .cropBox)
            let source = target.region.bounds
            let adjusted: CGRect
            if resizeImage {
                let x = max(source.minX + 4, min(crop.maxX, source.maxX + last.x - first.x))
                let y = max(source.minY + 4, min(crop.maxY, source.maxY + last.y - first.y))
                adjusted = .init(x: source.minX, y: source.minY, width: x - source.minX, height: y - source.minY)
            } else {
                adjusted = ReaderPDFAnnotations.movedNoteBounds(source, from: first, to: last, in: crop)
            }
            drag = finished ? nil : pdfView.convert(adjusted, from: page)
            if finished && adjusted != source {
                let region = ReaderPDFPageContent.Region(pageID: target.region.pageID, bounds: adjusted)
                edit(.image(.init(region: region, data: nil, target: target.id)))
            }
            return
        }
        drag = finished ? nil : bounds
        guard finished, bounds.width >= 4, bounds.height >= 4,
              let target = pdfView.ocrRegion(from: start, to: end), pageIDs.indices.contains(target.pageIndex) else { return }
        let region = ReaderPDFPageContent.Region(pageID: pageIDs[target.pageIndex], bounds: target.bounds)
        if tool == .link {
            linkDraft = .init(region: region)
            linkBaseline = nil
            if floatingProperties { showsProperties = true }
        }
        if tool == .redact, redactionRegions.count < 10_000, !redactionRegions.contains(region) {
            manualMarks.append(region)
        }
    }

    private func adjustedLinkBounds(_ bounds: CGRect, from start: CGPoint, to end: CGPoint, on page: PDFPage) -> CGRect? {
        let crop = page.bounds(for: .cropBox)
        guard let handle = pdfView.selectedLinkResizeHandle(at: start, radius: 12) else {
            return ReaderPDFAnnotations.movedNoteBounds(bounds, from: pdfView.convert(start, to: page),
                                                        to: pdfView.convert(end, to: page), in: crop)
        }
        let frame = pdfView.convert(bounds.intersection(crop), from: page)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let width = min(max(4, pdfView.scaleFactor), frame.width)
        let height = min(max(4, pdfView.scaleFactor), frame.height)
        let left = handle.horizontal < 0 ? min(frame.maxX - width, frame.minX + dx) : frame.minX
        let right = handle.horizontal > 0 ? max(frame.minX + width, frame.maxX + dx) : frame.maxX
        let top = handle.vertical < 0 ? min(frame.maxY - height, frame.minY + dy) : frame.minY
        let bottom = handle.vertical > 0 ? max(frame.minY + height, frame.maxY + dy) : frame.maxY
        let resized = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let result = pdfView.convert(resized, to: page).intersection(crop)
        return result.isEmpty ? nil : result
    }

    private func showObjectMenu(at region: ReaderPDFPageContent.Region,
                                actions: [UIAction], properties: @escaping () -> Void) {
        guard let frame = screenBounds(region) else { return }
        objectMenuAnchor = (region, frame)
        let inspector = UIAction(title: String(appLocalized: "Properties"), image: UIImage(systemName: "slider.horizontal.3")) { _ in
            guard canEdit, pdfView.document === document else { return }
            properties()
        }
        pdfView.presentAnnotationActions([inspector] + actions, at: frame)
    }

    private func showImageMenu(for target: ImageTarget, image: ReaderPDFPageContent.PlacedImage, page: PDFPage) {
        var actions: [UIAction] = []
        if document.allowsCopying {
            actions.append(UIAction(title: String(appLocalized: "Cut"), image: UIImage(systemName: "scissors")) { _ in
                if copyImage(image, target: target, page: page) { removeImage(target) }
            })
            actions.append(UIAction(title: String(appLocalized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                _ = copyImage(image, target: target, page: page)
            })
        }
        actions.append(UIAction(title: String(appLocalized: "Replace Image…"), image: UIImage(systemName: "photo")) { _ in
            guard canEdit, imageTarget == target else { return }
            imageRegion = target.region
            importingImage = true
        })
        actions.append(UIAction(title: String(appLocalized: "Delete Image"), image: UIImage(systemName: "trash"),
                                attributes: .destructive) { _ in removeImage(target) })
        showObjectMenu(at: target.region, actions: actions) {
            if imageTarget == target { showsProperties = true }
        }
    }

    private func copyImage(_ image: ReaderPDFPageContent.PlacedImage, target: ImageTarget, page: PDFPage) -> Bool {
        guard canEdit, document.allowsCopying, page.document === pdfView.document, imageTarget == target else { return false }
        do {
            let pixels = try ReaderPDFPageContent.imagePixels(for: target.id, on: page, maximumSide: 8192)
            let preview = try image.preview(using: pixels, pageRotation: page.rotation)
            UIPasteboard.general.setData(try preview.pngData(), forPasteboardType: UTType.png.identifier)
            return true
        } catch let failure {
            error(failure.localizedDescription)
            return false
        }
    }

    private func removeImage(_ target: ImageTarget) {
        guard canEdit, imageTarget == target else { return }
        imageTarget = nil
        edit(.image(.init(region: target.region, data: nil, target: target.id, removesTarget: true)))
    }

    private func linkAnnotation(for draft: LinkDraft) -> PDFAnnotation? {
        guard let target = draft.original, let page = page(for: draft.region) else { return nil }
        let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == target.bounds }
        return matches.indices.contains(target.occurrence) ? matches[target.occurrence] : nil
    }

    private func updateLinkSelectionRendering() {
        guard tool == .link else { return }
        if let draft = linkDraft, draft.original == nil, floatingProperties, let page = page(for: draft.region) {
            let title: String
            switch draft.resolvedDestination(pages: pageIDs) {
            case .web(let url): title = String(appLocalized: "to \(url.absoluteString)")
            case .page:
                if let number = Int(draft.destination) { title = String(appLocalized: "to Page \(number)") }
                else { title = String(appLocalized: "No Destination") }
            case nil: title = String(appLocalized: "No Destination")
            }
            pdfView.showDraftLinkRegions([.init(page: page, bounds: draft.region.bounds, title: title)])
        } else {
            pdfView.showDraftLinkRegions([])
        }
        // The edit is temporarily disabled while the resized link is being saved.
        pdfView.selectLinkRegion(linkDraft.flatMap(linkAnnotation(for:)), resizeHandles: true)
    }

    private func showLinkMenu(for target: LinkDraft) {
        guard let original = target.original, let frame = screenBounds(target.region) else { return }
        objectMenuAnchor = (target.region, frame)
        let destination = UIAction(title: String(appLocalized: "Destination") + "…",
                                   image: UIImage(systemName: "link")) { _ in
            if canEdit, linkDraft?.id == target.id { showsProperties = true }
        }
        let clipboardText = linkAnnotation(for: target).flatMap {
            ReaderPDFPageContent.LinkTarget($0, in: document).clipboardText
        }
        let canCopy = document.allowsCopying && clipboardText != nil
        func copyLinkDestination() -> Bool {
            guard pdfView.document === document, document.allowsCopying,
                  linkDraft?.id == target.id, let clipboardText else { return false }
            UIPasteboard.general.string = clipboardText
            return true
        }
        let cut = UIAction(title: String(appLocalized: "Cut"), image: UIImage(systemName: "scissors"),
                           attributes: canEdit && canCopy ? [] : .disabled) { _ in
            guard canEdit, copyLinkDestination() else { return }
            removeLink(original)
        }
        let copy = UIAction(title: String(appLocalized: "Copy"), image: UIImage(systemName: "doc.on.doc"),
                            attributes: canCopy ? [] : .disabled) { _ in
            _ = copyLinkDestination()
        }
        let delete = UIAction(title: String(appLocalized: "Delete"), image: UIImage(systemName: "trash"),
                              attributes: .destructive) { _ in removeLink(original) }
        pdfView.presentAnnotationActions([destination, cut, copy, delete], at: frame)
    }

    private func applyLinkDraft() {
        guard canEdit, pdfView.document === document, let draft = linkDraft,
              let destination = draft.resolvedDestination(pages: pageIDs), destination != linkBaseline else { return }
        linkDraft = nil
        linkBaseline = nil
        edit(.link(.init(regions: [draft.region], destination: destination, replacing: draft.original)))
    }

    private func removeLink(_ original: ReaderPDFPageContent.ExistingLink) {
        guard canEdit, linkDraft?.original == original else { return }
        linkDraft = nil
        linkBaseline = nil
        showsProperties = false
        edit(.link(.removing(original)))
    }

    private func showRedactionMenu(for region: ReaderPDFPageContent.Region) {
        let remove = UIAction(title: String(appLocalized: "Remove Mark"), image: UIImage(systemName: "trash"),
                              attributes: .destructive) { _ in
            guard canEdit, selectedRedaction == region else { return }
            manualMarks.removeAll { $0 == region }
            marked = Set(marked.map { $0.filter { $0 != region } }.filter { !$0.isEmpty })
            selectedRedaction = nil
        }
        showObjectMenu(at: region, actions: [remove]) {
            if selectedRedaction == region { showsProperties = true }
        }
    }

    private func importImage(_ result: Result<URL, any Error>) {
        guard canEdit, pdfView.document === document, let region = imageRegion, case .success(let url) = result else { return }
        defer { imageRegion = nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...ReaderPDFPageContent.Image.maximumBytes).contains(bytes) else {
                throw ReaderFailure.storage(String(appLocalized: "Choose an image smaller than 24 MB."))
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            edit(.image(.init(region: region, data: data, target: imageTarget?.id,
                              name: ReaderPDFPageContent.ImageID.makeName(), preserveAspectRatio: true)))
        } catch let failure { error(failure.localizedDescription) }
    }

    private static func pdfColor(_ color: UIColor) -> ReaderPDFAnnotationStyle.Color? {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        return .init(red: red, green: green, blue: blue, alpha: alpha)
    }

    private struct ParagraphEditor: UIViewRepresentable {
        @Binding var draft: TextDraft
        var scale: CGFloat? = nil
        var wantsFocus = false
        var ended: (() -> Void)? = nil
        var cancel: (() -> Void)? = nil

        final class Editor: UITextView, UITextViewDelegate {
            var changed: ((String) -> Void)?
            var ended: (() -> Void)?
            var cancel: (() -> Void)?
            var source: ReaderPDFBodyText.SourceLayout?
            var viewportScale: CGFloat?
            var insertionOffset: Int?
            var ink = UIColor.black
            var wantsFocus = false {
                didSet { if oldValue != wantsFocus { requestFocus() } }
            }

            override var keyCommands: [UIKeyCommand]? {
                guard cancel != nil else { return super.keyCommands }
                let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelInlineEditing))
                escape.wantsPriorityOverSystemBehavior = true
                return (super.keyCommands ?? []) + [escape]
            }

            @objc private func cancelInlineEditing() { cancel?() }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                requestFocus()
            }

            private func requestFocus() {
                guard wantsFocus, window != nil, !isFirstResponder else { return }
                Task { @MainActor [weak self] in
                    guard let self, wantsFocus, window != nil, !isFirstResponder, becomeFirstResponder() else { return }
                    if let insertionOffset {
                        selectedRange = NSRange(location: min(insertionOffset, text.utf16.count), length: 0)
                        self.insertionOffset = nil
                    }
                }
            }

            override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
                // Show composition text before UIKit starts managing the marked range.
                if markedText?.isEmpty == false, textColor == .clear {
                    source = nil
                    textColor = ink
                }
                super.setMarkedText(markedText, selectedRange: selectedRange)
            }

            private var scale: CGFloat { viewportScale ?? min(1, bounds.width / max(1, source?.frame.width ?? 1)) }

            override func caretRect(for position: UITextPosition) -> CGRect {
                guard let source, scale > 0, markedTextRange == nil else { return super.caretRect(for: position) }
                let index = offset(from: beginningOfDocument, to: position)
                var caret = source.caret(at: index).applying(.init(scaleX: scale, y: scale))
                caret.size.width = 2
                return caret
            }

            override func closestPosition(to point: CGPoint) -> UITextPosition? {
                guard let source, scale > 0, markedTextRange == nil else { return super.closestPosition(to: point) }
                let offset = source.offset(at: CGPoint(x: point.x / scale, y: point.y / scale))
                return position(from: beginningOfDocument, offset: offset)
            }

            func textViewDidChange(_ textView: UITextView) { changed?(textView.text) }

            func textViewDidEndEditing(_ textView: UITextView) {
                changed?(textView.text)
                ended?()
            }
        }

        func makeUIView(context: Context) -> Editor {
            let editor = Editor()
            editor.backgroundColor = .clear
            editor.isScrollEnabled = false
            editor.textContainerInset = .zero
            editor.textContainer.lineFragmentPadding = 0
            editor.delegate = editor
            editor.insertionOffset = draft.insertionOffset
            return editor
        }

        static func dismantleUIView(_ view: Editor, coordinator: ()) {
            view.wantsFocus = false
            view.ended = nil
            view.changed = nil
            view.cancel = nil
        }

        func updateUIView(_ view: Editor, context: Context) {
            view.changed = { draft.text = $0 }
            view.ended = ended
            view.cancel = cancel
            view.viewportScale = scale
            view.wantsFocus = wantsFocus
            guard view.markedTextRange == nil else { return }
            view.source = draft.unchanged ? draft.sourceLayout : nil
            if view.text != draft.text { view.text = draft.text }
            let style = draft.style
            let pointSize = style.size * (scale ?? 1)
            let font = ReaderPDFAnnotations.annotationFont(style.fontName, size: pointSize) ?? .systemFont(ofSize: pointSize)
            if view.font != font { view.font = font }
            let ink = style.foreground.map { UIColor(cgColor: $0.cgColor) } ?? .black
            view.ink = ink
            let color = draft.unchanged ? UIColor.clear : ink
            if view.textColor != color { view.textColor = color }
            let alignment: NSTextAlignment = switch draft.alignment {
            case .left: .left
            case .right: .right
            case .center: .center
            case .justified: .justified
            }
            if view.textAlignment != alignment { view.textAlignment = alignment }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: Editor, context: Context) -> CGSize? {
            guard let available = proposal.width, available > 0 else { return nil }
            let width = scale == nil ? min(available, max(1, draft.frame.width)) : available
            let sourceHeight = draft.frame.height * width / max(1, draft.frame.width)
            if draft.unchanged { return CGSize(width: width, height: sourceHeight) }
            let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            return CGSize(width: width, height: max(sourceHeight, measured.height))
        }
    }

    private struct BodyTextSheet: View {
        @State var draft: TextDraft
        let artwork: [PDFAnnotation]
        let save: (TextDraft) -> Void
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            NavigationStack {
                Form {
                    ParagraphEditor(draft: $draft)
                        .frame(maxWidth: .infinity, minHeight: 170, alignment: .topLeading)
                        .background {
                            BodyTextPreview(draft: draft, artwork: artwork)
                        }
                        .clipped()
                        .accessibilityLabel("Page Text")
                    BodyTextFormatControls(draft: $draft)
                }
                .navigationTitle("Edit Page Text")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            if !draft.unchanged { save(draft) }
                            dismiss()
                        }
                        .disabled(draft.original == nil && draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }

    }

    private struct BodyTextPreview: View {
        let draft: TextDraft
        let artwork: [PDFAnnotation]
        var viewportScale: CGFloat? = nil

        var body: some View {
            Canvas { context, size in
                let frame = draft.frame
                let scale = viewportScale ?? min(1, size.width / max(1, frame.width))
                let crop = draft.page.bounds(for: .cropBox)
                let native = draft.unchanged ? [] : draft.page.annotations.filter(\.shouldDisplay)
                let marks = (native + artwork).filter { $0.bounds.intersects(frame) }
                PDFMetalDocument.installPageDrawing()
                let preview = draft.page.rasterPreview(for: .cropBox, foreground: { marks }, overlaysOnly: !draft.unchanged)
                let paper = CGRect(x: (crop.minX - frame.minX) * scale, y: (frame.maxY - crop.maxY) * scale,
                                   width: crop.width * scale, height: crop.height * scale)
                let area = CGRect(x: 0, y: 0, width: frame.width * scale, height: frame.height * scale)
                if let (pixels, rect) = ReaderPageTurnScene.pagePixels(preview, frame: paper, visible: area,
                    scale: context.environment.displayScale, opaque: draft.unchanged),
                   let image = try? PDFPlatformImage.make(pixels) {
                    context.draw(Image(decorative: image, scale: 1), in: rect)
                }
            }
            .background(.white)
        }
    }

    private struct BodyTextFormatControls: View {
        @Binding var draft: TextDraft

        var body: some View {
            Picker("Font", selection: $draft.style.fontName) {
                Text("System").tag(nil as String?)
                if let name = draft.style.fontName, !Self.fonts.contains(name) { Text(name).tag(Optional(name)) }
                ForEach(Self.fonts, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Stepper("Size \(Int(draft.style.size)) pt", value: $draft.style.size, in: 4...144)
            Picker("Alignment", selection: $draft.alignment) {
                Text("Left").tag(ReaderPDFBodyText.Alignment.left)
                Text("Center").tag(ReaderPDFBodyText.Alignment.center)
                Text("Right").tag(ReaderPDFBodyText.Alignment.right)
                Text("Justify").tag(ReaderPDFBodyText.Alignment.justified)
            }
            ReaderPDFColorChoices(role: .bodyText, title: "Text Color", selection: $draft.style.foreground,
                                  defaultColor: .black, presets: [.red, .black, .blue, .green, .orange])
        }

        private static var fonts: [String] {
            UIFont.familyNames.flatMap(UIFont.fontNames(forFamilyName:)).sorted()
        }
    }

    private struct LinkDestinationFields: View {
        @Binding var draft: LinkDraft
        var focused: FocusState<Bool>.Binding? = nil

        var body: some View {
            Picker("Destination", selection: $draft.webpage) {
                Text("Web").tag(true)
                Text("Page").tag(false)
            }
            .pickerStyle(.segmented)
            if let focused { destination.focused(focused) }
            else { destination }
        }

        private var destination: some View {
            TextField(draft.webpage ? "Web Address" : "Page Number", text: $draft.destination)
                .keyboardType(draft.webpage ? .URL : .numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private struct LinkSheet: View {
        @State var draft: LinkDraft
        let pages: [String]
        let save: (ReaderPDFPageContent.Link) -> Void
        @Environment(\.dismiss) private var dismiss

        private var destination: ReaderPDFPageContent.Link.Destination? {
            draft.resolvedDestination(pages: pages)
        }

        var body: some View {
            NavigationStack {
                Form {
                    LinkDestinationFields(draft: $draft)
                    if let original = draft.original {
                        Button("Remove Link", role: .destructive) {
                            save(.removing(original))
                            dismiss()
                        }
                    }
                }
                .navigationTitle("Edit Link")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            guard let destination else { return }
                            save(.init(regions: [draft.region], destination: destination, replacing: draft.original))
                            dismiss()
                        }
                        .disabled(destination == nil)
                    }
                }
            }
        }
    }
}

private struct IPadPDFEditingInput: UIViewRepresentable {
    let pdfView: ReaderPDFNavigationView
    let enabled: Bool
    let taps: Bool
    let drags: Bool
    let hovers: Bool
    let createsLinkByHolding: Bool
    let canTap: (CGPoint) -> Bool
    let canDrag: (CGPoint) -> Bool
    let canHold: (CGPoint) -> Bool
    let tapped: (CGPoint) -> Void
    let dragged: (CGPoint, CGPoint, Bool) -> Void
    let held: (CGPoint) -> Void
    let hovered: (CGPoint?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(pdfView) }

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.canTap = canTap
        coordinator.canDrag = canDrag
        coordinator.canHold = canHold
        coordinator.createsLinkByHolding = createsLinkByHolding
        coordinator.tapped = tapped
        coordinator.dragged = dragged
        coordinator.held = held
        coordinator.hovered = hovered
        coordinator.hover.isEnabled = enabled && hovers
        coordinator.tap.isEnabled = enabled && taps
        coordinator.pan.isEnabled = enabled && drags
        coordinator.press.isEnabled = enabled
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.pdfView?.removeGestureRecognizer(coordinator.tap)
        coordinator.pdfView?.removeGestureRecognizer(coordinator.pan)
        coordinator.pdfView?.removeGestureRecognizer(coordinator.press)
        coordinator.pdfView?.removeGestureRecognizer(coordinator.hover)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var pdfView: ReaderPDFNavigationView?
        let tap = UITapGestureRecognizer()
        let pan = UIPanGestureRecognizer()
        let press = UILongPressGestureRecognizer()
        let hover = UIHoverGestureRecognizer()
        var hovered: ((CGPoint?) -> Void)?
        var canTap: ((CGPoint) -> Bool)?
        var canDrag: ((CGPoint) -> Bool)?
        var canHold: ((CGPoint) -> Bool)?
        var createsLinkByHolding = false
        var tapped: ((CGPoint) -> Void)?
        var dragged: ((CGPoint, CGPoint, Bool) -> Void)?
        var held: ((CGPoint) -> Void)?
        private var start: CGPoint?
        private var linkStart: CGPoint?
        private var drawingLink = false

        init(_ view: ReaderPDFNavigationView) {
            pdfView = view
            super.init()
            tap.addTarget(self, action: #selector(didTap))
            pan.addTarget(self, action: #selector(didPan))
            press.addTarget(self, action: #selector(didHold))
            hover.addTarget(self, action: #selector(didHover))
            tap.delegate = self
            pan.delegate = self
            press.delegate = self
            press.minimumPressDuration = 0.3
            pan.maximumNumberOfTouches = 1
            view.addGestureRecognizer(tap)
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(press)
            view.addGestureRecognizer(hover)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let pdfView else { return false }
            let point = touch.location(in: pdfView)
            if gestureRecognizer === pan {
                if canDrag?(point) == true { return true }
                return createsLinkByHolding && (touch.type == .pencil || touch.type == .indirectPointer)
            }
            if gestureRecognizer === press {
                guard touch.type == .direct, canDrag?(point) != true else { return false }
                return createsLinkByHolding || canHold?(point) == true
            }
            if gestureRecognizer === tap { return canTap?(point) == true }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let pdfView, let view = other.view, view.isDescendant(of: pdfView) else { return false }
            if gestureRecognizer === tap { return other is UITapGestureRecognizer }
            if gestureRecognizer === press { return other is UILongPressGestureRecognizer || (other is UIPanGestureRecognizer && other !== pan) }
            return gestureRecognizer === pan && other is UIPanGestureRecognizer
        }

        @objc private func didHover() {
            guard let pdfView else { return }
            switch hover.state {
            case .began, .changed: hovered?(hover.location(in: pdfView))
            case .ended, .cancelled, .failed: hovered?(nil)
            default: break
            }
        }

        @objc private func didTap() {
            if let pdfView { tapped?(tap.location(in: pdfView)) }
        }

        @objc private func didHold() {
            guard let pdfView else { return }
            let point = press.location(in: pdfView)
            switch press.state {
            case .began:
                drawingLink = false
                linkStart = createsLinkByHolding ? point : nil
                if !createsLinkByHolding { held?(point) }
            case .changed, .ended:
                guard let start = linkStart else { return }
                let finished = press.state == .ended
                if drawingLink || hypot(point.x - start.x, point.y - start.y) >= 4 {
                    drawingLink = true
                    dragged?(start, point, finished)
                } else if finished, canHold?(start) == true {
                    held?(start)
                }
                if finished { linkStart = nil }
            case .failed, .cancelled:
                if drawingLink, let start = linkStart { dragged?(start, start, true) }
                linkStart = nil
                drawingLink = false
            default: break
            }
        }

        @objc private func didPan() {
            guard let pdfView else { return }
            let point = pan.location(in: pdfView)
            switch pan.state {
            case .began:
                let distance = pan.translation(in: pdfView)
                start = CGPoint(x: point.x - distance.x, y: point.y - distance.y)
            case .changed, .ended:
                if let start { dragged?(start, point, pan.state == .ended) }
            case .failed, .cancelled:
                if let start { dragged?(start, start, true) }
            default: break
            }
        }
    }
}
#endif
