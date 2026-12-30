import PDFRenderer
@_spi(PDFRendering) import PDFCore
import SwiftUI
import UniformTypeIdentifiers

private let stampImageTypes: [UTType] = [.png, .jpeg, .tiff, .gif, .bmp, .webP]
    + ["jp2", "j2k"].compactMap { UTType(filenameExtension: $0) }

public typealias PDFViewerRecognition = @Sendable (PDFOCRInput) async throws -> [PDFOCRLine]

/// Commands are bound to one revision. The host must recheck live state
/// before dismissing a tab, including after an asynchronous save.
public struct PDFViewerCommands: Sendable, Equatable {
    public enum Command: Sendable {
        case save, saveAs, exportCopy, exportFlattened, undo, redo, find, pages, highlight, readPage, readSelection
    }
    public typealias Action = @MainActor () -> Void
    public let revision: UUID
    public let modified: Bool
    public let editable: Bool
    public let busy: Bool
    public let canClose: @MainActor (_ discarding: Bool) -> Bool
    public let saveForClose: @MainActor () async -> Bool
    public let saveBeforeQuit: @MainActor () async -> Bool
    public let canQuitWithoutSaving: @MainActor () -> Bool
    fileprivate var actions: [Command: Action] = [:]

    public subscript(_ command: Command) -> Action? { actions[command] }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.modified == rhs.modified && lhs.editable == rhs.editable
            && lhs.busy == rhs.busy && lhs.actions.keys == rhs.actions.keys
    }
}

public struct PDFViewerCommandsPreference: PreferenceKey {
    public static let defaultValue: PDFViewerCommands? = nil
    public static func reduce(value: inout PDFViewerCommands?, nextValue: () -> PDFViewerCommands?) {
        if let next = nextValue() { value = next }
    }
}

/// The host owns playback. The viewer supplies its live revision and selection.
/// Highlight rectangles use top-left page coordinates, just like selection quads.
@MainActor public struct PDFViewerSpeech {
    public struct Highlight: Equatable, Sendable {
        let page: Int
        let regions: [CGRect]

        public init(page: Int, regions: [CGRect]) {
            self.page = page
            self.regions = regions
        }
    }

    let playing: Bool
    let paused: Bool
    let failure: String?
    let highlight: Highlight?
    let start: (PDFReadingDocument, Int, [PDFTextFragment]?) -> Void
    let pauseOrResume: () -> Void
    let stop: () -> Void
    let retry: () -> Void

    public init(playing: Bool, paused: Bool, failure: String?, highlight: Highlight?,
                start: @escaping (PDFReadingDocument, Int, [PDFTextFragment]?) -> Void,
                pauseOrResume: @escaping () -> Void, stop: @escaping () -> Void, retry: @escaping () -> Void) {
        self.playing = playing
        self.paused = paused
        self.failure = failure
        self.highlight = highlight
        self.start = start
        self.pauseOrResume = pauseOrResume
        self.stop = stop
        self.retry = retry
    }
}

/// Page numbers here refer to the immutable library edition, starting at one.
/// A nil page means there is no corresponding page in that edition.
@MainActor public struct PDFViewerNavigation {
    let request: String?
    let page: Int?
    let bookmarks: () -> Void
    let initialPoint: CGPoint?
    let targetPoint: CGPoint?
    let report: (Int?, Int, Bool, String?, CGPoint?) -> Void

    public init(request: String?, page: Int?, bookmarks: @escaping () -> Void,
                report: @escaping (_ page: Int?, _ count: Int, _ userNavigation: Bool, _ request: String?) -> Void) {
        self.init(request: request, page: page, initialPoint: nil, targetPoint: nil, bookmarks: bookmarks) {
            page, count, user, request, _ in report(page, count, user, request)
        }
    }

    /// All points use unrotated PDF user space, including the crop origin.
    public init(request: String?, page: Int?, initialPoint: CGPoint?, targetPoint: CGPoint?,
                bookmarks: @escaping () -> Void,
                report: @escaping (Int?, Int, Bool, String?, CGPoint?) -> Void) {
        self.initialPoint = initialPoint
        self.targetPoint = targetPoint
        self.request = request
        self.page = page
        self.bookmarks = bookmarks
        self.report = report
    }
}

struct ViewerPageViewport {
    let geometry: PageGeometry
    let size: CGSize
    let viewport: CGSize

    func local(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.x.isFinite, point.y.isFinite, geometry.userBounds.insetBy(dx: -0.00001, dy: -0.00001).contains(point) else { return nil }
        let p = point.applying(geometry.userToPage)
        return CGPoint(x: p.x * size.width / geometry.size.width, y: p.y * size.height / geometry.size.height)
    }

    func center(in frame: CGRect) -> CGPoint? {
        let paper = frame.intersection(CGRect(origin: .zero, size: viewport))
        guard !paper.isEmpty else { return nil }
        return CGPoint(x: (paper.midX - frame.minX) * geometry.size.width / frame.width,
                       y: (paper.midY - frame.minY) * geometry.size.height / frame.height)
            .applying(geometry.userToPage.inverted())
    }

    static let margin: CGFloat = 6

    func anchor(for point: CGPoint?, margin: CGFloat = 0, rowSize: CGSize? = nil, leading: CGFloat = 0) -> UnitPoint {
        let p = local(point) ?? CGPoint(x: size.width / 2, y: 0)
        let row = rowSize ?? size
        // scrollTo aligns the same fraction of page and viewport.
        func fraction(_ value: CGFloat, _ extent: CGFloat, _ visible: CGFloat) -> CGFloat {
            guard extent > visible else { return 0.5 }
            return min(1, max(0, (value - visible / 2) / (extent - visible)))
        }
        return UnitPoint(x: fraction(p.x + leading, row.width, viewport.width),
                         y: fraction(p.y + margin, row.height + margin * 2, viewport.height))
    }
}

private struct ViewerLayout: Equatable {
    let revision: UUID
    let viewport: CGSize
    let width: CGFloat
    let mode: PDFDisplayMode
    let cover: Bool
    static let gutter: CGFloat = 8

    func pages(for page: Int, count: Int) -> ClosedRange<Int> {
        let stops = mode.pageStops(pageCount: count, displaysAsBook: cover)
        guard let row = stops.pages(containing: page - 1) else { return page...page }
        return (row.lowerBound + 1)...(row.upperBound + 1)
    }
}

#if os(macOS)
// Live page rects are observed by the overview and floating editor, not
// by the whole document workspace and its menu preferences.
@MainActor @Observable private final class ViewerViewportState {
    var frames = [Int: CGRect]()
    @ObservationIgnored private var pending: Task<Void, Never>?

    func schedule(_ update: @escaping @MainActor () -> Void) {
        pending?.cancel()
        pending = Task { @MainActor in
            guard !Task.isCancelled else { return }
            update()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
    var observedCenter: CGPoint?
    var focus: (source: Int?, point: CGPoint?)?
}
#endif

private struct ViewerRowID: Hashable {
    let index: Int
}

private struct ViewerGrouping: Hashable {
    let mode: PDFDisplayMode
    let cover: Bool
}

private struct ViewerScroll: Equatable {
    let layout: ViewerLayout
    let point: CGPoint?
    let page: Int?
    let request: String?
}

/// One channel per split tab. Only the focused viewer publishes a position.
/// Relative coordinates are measured on the displayed (rotated) crop box.
@MainActor @Observable public final class PDFViewerComparison {
    struct Position: Equatable {
        let sender: UUID
        let page: Int
        let anchor: CGPoint
        let scale: CGFloat

        init(sender: UUID, page: Int, point: CGPoint, geometry: PageGeometry, width: CGFloat) {
            self.sender = sender
            self.page = page
            let local = point.applying(geometry.userToPage)
            anchor = CGPoint(x: local.x / geometry.size.width, y: local.y / geometry.size.height)
            scale = width / geometry.size.width
        }

        func destination(in pages: [PageGeometry], fittedWidth: CGFloat) -> (Int, CGPoint, CGFloat)? {
            guard page > 0, !pages.isEmpty, fittedWidth > 0 else { return nil }
            let target = min(page, pages.count)
            let geometry = pages[target - 1]
            let point = CGPoint(x: anchor.x * geometry.size.width, y: anchor.y * geometry.size.height)
                .applying(geometry.userToPage.inverted())
            return (target, point, min(4, max(0.25, scale * geometry.size.width / fittedWidth)))
        }
    }

    fileprivate var position: Position?
    public init() {}
}

/// A standalone viewer exports through the document picker. A host may
/// additionally supply coordinated access for explicit in-place saves.
@MainActor public struct PDFViewer: View {
    private var speech: PDFViewerSpeech?

    public func narration(_ controls: PDFViewerSpeech) -> Self {
        var viewer = self
        viewer.speech = controls
        return viewer
    }

    let file: URL
    let access: PDFViewerFileAccess?
    let navigation: PDFViewerNavigation?
    @State private var handledRequest: String?
    @State private var settled: ViewerLayout?
    #if os(macOS)
    @Environment(\.displayScale) private var pageScale
    @State private var viewportState = ViewerViewportState()
    private var frames: [Int: CGRect] {
        get { viewportState.frames }
        nonmutating set { viewportState.frames = newValue }
    }
    private var observedCenter: CGPoint? {
        get { viewportState.observedCenter }
        nonmutating set { viewportState.observedCenter = newValue }
    }
    private var focus: (source: Int?, point: CGPoint?)? {
        get { viewportState.focus }
        nonmutating set { viewportState.focus = newValue }
    }
    #else
    @State private var observedCenter: CGPoint?
    @State private var focus: (source: Int?, point: CGPoint?)?
    #endif
    let initialPage: Int
    let recognize: PDFViewerRecognition?
    let onPage: (Int, Int) -> Void
    let onClose: (Int) -> Void
    /// Optional host tokenizer for a committed word selection. Only pass
    /// immutable bytes from the same unrestricted revision as the hit.
    public typealias WordLookup = @Sendable (Data, PDFReadingPage, PDFTextPosition) async throws -> [PDFTextFragment]?
    private var wordLookup: WordLookup?

    public func selectingWords(_ lookup: @escaping WordLookup) -> Self {
        var viewer = self
        viewer.wordLookup = lookup
        return viewer
    }

    public typealias Excerpt = @MainActor (PDFReadingDocument, [PDFTextFragment], [Int], Bool) async throws -> Void
    private var excerpt: Excerpt?
    @State private var excerptTask: Task<Void, Never>?

    public func savingExcerpts(_ save: Excerpt?) -> Self {
        var viewer = self
        viewer.excerpt = save
        return viewer
    }

    private func saveExcerpt(_ revision: ViewerRevision, inbox: Bool) {
        guard let excerpt, !model.operation, model.current?.id == revision.id, !model.selection.isEmpty,
              revision.reader.allowsCopying, !revision.reader.isEncrypted else { return }
        let fragments = model.selection
        let pages = fragments.compactMap { revision.sourcePage($0.page) }
        guard pages.count == fragments.count else {
            model.error = String(localized: "The selection includes a page missing from the original edition.")
            return
        }
        model.operation = true
        excerptTask = Task {
            defer { model.operation = false }
            do { try await excerpt(revision.reader, fragments, pages, inbox) }
            catch is CancellationError { return }
            catch { if model.current?.id == revision.id { model.error = error.localizedDescription } }
        }
    }

    private var comparison: PDFViewerComparison?
    private var leadsComparison = false
    private var comparisonMenu: AnyView?
    private var showsClose = true
    #if os(iOS)
    private var leadingControl: AnyView?

    public func leadingControl<Content: View>(@ViewBuilder _ content: () -> Content) -> Self {
        var viewer = self
        viewer.leadingControl = AnyView(content())
        return viewer
    }
    #endif

    /// A tab host owns its close confirmation across both panes.
    public func hostedInTab(menu: AnyView?, comparison: PDFViewerComparison?, focused: Bool) -> Self {
        var viewer = self
        viewer.showsClose = false
        viewer.comparisonMenu = menu
        viewer.comparison = comparison
        viewer.leadsComparison = focused
        return viewer
    }

    private var modeBinding: Binding<PDFDisplayMode>?
    private var coverBinding: Binding<Bool>?
    @State private var standaloneMode = PDFDisplayMode.singlePageContinuous
    @State private var standaloneCover = false
    private var mode: PDFDisplayMode { modeBinding?.wrappedValue ?? standaloneMode }
    private var cover: Bool { coverBinding?.wrappedValue ?? standaloneCover }

    public func displayMode(_ selection: Binding<PDFDisplayMode>) -> Self {
        var viewer = self
        viewer.modeBinding = selection
        return viewer
    }

    public func displaysAsBook(_ selection: Binding<Bool>) -> Self {
        var viewer = self
        viewer.coverBinding = selection
        return viewer
    }

    @State private var printAnchor = PrintAnchor()
    @State private var customColors = ViewerCustomColors()
    @State private var model = ViewerModel()
    @State private var query = ""
    @FocusState private var finding: Bool
    @State private var password = ""
    @State private var unlockTask: Task<Void, Never>?
    @State private var zoom = 1.0
    @State private var tool = ViewerTool.scroll
    #if !os(macOS)
    @State private var frames = [Int: CGRect]()
    #endif
    @State private var scope = UUID()
    @State private var exporting = false
    @State private var linkAddress = ""
    @State private var saving = false
    @State private var exportingAs: UUID?
    private var saveName: String?
    private var savedAs: (@MainActor (URL, UUID) -> Void)?
    private var choosePDF: (@MainActor () throws -> URL?)?
    private var writePDFCopy: (@MainActor (URL, Data, Int) async throws -> Void)?

    /// The document host can coordinate Save As and switch readers. The
    /// system exporter remains available for standalone viewers and Files.
    public func savingAs(name: String, choose: (@MainActor () throws -> URL?)? = nil,
                         write: (@MainActor (URL, Data, Int) async throws -> Void)? = nil,
                         opened: @escaping @MainActor (URL, UUID) -> Void) -> Self {
        var viewer = self
        viewer.saveName = name
        viewer.choosePDF = choose
        viewer.writePDFCopy = write
        viewer.savedAs = opened
        return viewer
    }
    @State private var flattenPrompt: UUID?
    @State private var flattenRequest: UUID?
    @State private var flattened: PDFCopy?
    @State private var importingFile = false
    @State private var reviewDraft: PDFReviewState?
    @State private var reviewer = ""
    @State private var replyDraft: String?
    @State private var paintDraft = PaintDraft()
    @State private var markupDraft: PDFMarkupStyle?
    @State private var noteIcon: PDFTextAnnotationIconType?
    @State private var stampTarget: (revision: UUID, page: Int, signature: Bool)?
    private enum ImportKind {
        case image(signature: Bool)
        case pdf
    }
    @State private var importTarget: (revision: UUID, page: Int, kind: ImportKind)?
    private var importTypes: [UTType] {
        if case .pdf = importTarget?.kind { return [.pdf] }
        return stampImageTypes
    }
    @State private var confirming = false
    @State private var confirmingWrite = false
    private func toolbarSave() {
        if workspace == nil { confirmingWrite = true }
        else { commands?[.save]?() }
    }
    @State private var confirmingLibrary = false
    private struct PageInspector: Identifiable {
        enum Kind { case objects, images, corrections }
        let kind: Kind
        let page: Int
        let id: UUID
    }
    @State private var inspector: PageInspector?
    @State private var showPages = false
    @State private var showRedaction = false
    @State private var resizeRequest: ViewerPaperRequest?
    public enum Panel { case contents, bookmarks, annotations, thumbnails, search }
    public enum Tools: String, CaseIterable {
        case annotate = "a.square", edit = "text.cursor", sign = "signature", export = "square.and.arrow.up"
        #if os(macOS)
        case scan = "text.viewfinder"
        #endif

        public var title: LocalizedStringKey {
            switch self {
            #if os(macOS)
            case .scan: "Scan"
            #endif
            case .annotate: "Annotate"
            case .edit: "Edit"
            case .sign: "Fill & Sign"
            case .export: "Export"
            }
        }
    }
    @State private var panel = Panel.contents
    @State private var sidebar = false
    public enum Placement: Equatable { case stamp, signature, oneTimeSignature }
    @State private var replacingPlacement = false
    @State private var placement: Placement?
    private var placementAction: ((Int, CGPoint, CGSize) -> Void)?
    @State private var tools: Tools?
    @State private var markupTool: PDFMarkupStyle?
    @State private var styles = [ViewerTool: ViewerToolStyle]()
    @State private var markupColors = [PDFMarkupStyle: PDFInkColor]()
    @State private var eraseTolerance: CGFloat = 10

    private func styleBinding(_ item: ViewerTool) -> Binding<ViewerToolStyle> {
        Binding(get: { styles[item] ?? ViewerToolStyle() }, set: { styles[item] = $0 })
    }

    @State private var detailedNote = false
    @State private var panOnly = false

    private var floatingTarget: ViewerFloatingTarget? {
        if let (page, point) = model.note {
            return .init(page: page, bounds: CGRect(origin: point, size: .zero), item: nil,
                         isNote: true, color: styles[.note]?.color ?? .yellow,
                         noteSize: styles[.note]?.fontSize ?? 12, noteStyle: styles[.note]?.noteStyle ?? 0)
        }
        guard !detailedNote, let (page, item) = model.active,
              item.kind == "Text" || (item.kind == "FreeText" && model.inlineText) else { return nil }
        return .init(page: page, bounds: item.bounds, item: item, isNote: item.kind == "Text",
                     color: item.annotationColor ?? .yellow)
    }

    @ViewBuilder private func floatingEditor(_ revision: ViewerRevision) -> some View {
        if let target = floatingTarget, revision.sizes.indices.contains(target.page - 1) {
            let anchor = frames[target.page].map { frame in
                let k = frame.width / revision.sizes[target.page - 1].width
                return target.bounds.applying(CGAffineTransform(scaleX: k, y: k))
                    .offsetBy(dx: frame.minX, dy: frame.minY)
            }
            ViewerFloatingEditor(model: model, revision: revision.id, target: target, anchor: anchor,
                                 close: closeNote, details: { detailedNote = true; model.inlineText = false })
        }
    }

    // A clean selection can still be moved or dismissed. Once the user edits
    // the inspector, keep the target stable until the edit is committed.
    private var movableSelection: Bool {
        guard let item = model.active?.1, item.supportsEditing, floatingTarget == nil,
              !detailedNote, tool == .scroll || tool == .move || tool == .select else { return false }
        return !paintDraft.changed && reviewDraft == nil && replyDraft == nil &&
            markupDraft == nil && noteIcon == nil && model.draft == (item.contents ?? "")
    }

    private var editingProperties: Bool {
        guard workspace != nil, floatingTarget == nil else { return false }
        if let item = model.active?.1 {
            return item.field == nil && item.kind != "Link" && item.supportsEditing && model.current?.canEditPages == true
        }
        return model.inlineEdit.draft != nil || model.textBox != nil || stampTarget != nil
    }

    @ViewBuilder private func pageInspector(_ request: PageInspector) -> some View {
        if let revision = model.current, revision.id == request.id, let editor = revision.editor,
           revision.sizes.indices.contains(request.page - 1) {
            switch request.kind {
            case .objects:
                ViewerObjectMove(model: model, editor: editor, page: request.page) { inspector = nil }
            case .images:
                ViewerImages(model: model, editor: editor, page: request.page, revision: revision.id,
                             size: revision.sizes[request.page - 1]) { inspector = nil }
            case .corrections:
                ViewerCorrections(model: model, editor: editor, page: request.page) { inspector = nil }
            }
        }
    }

    private var properties: AnyView? {
        if let inspector { return AnyView(pageInspector(inspector)) }
        let edit = model.inlineEdit
        if workspace != nil, edit.draft != nil || (!editingProperties && (edit.bodyMode || (tools != nil && (tool == .freeText || tool == .callout)))) {
            return AnyView(ViewerTextProperties(model: model, edit: edit,
                callout: edit.draft == nil ? tool == .callout : !edit.points.isEmpty,
                close: { choose(.scroll) }).accessibilityIdentifier("ReaderPDFAnnotationProperties"))
        }
        if editingProperties, let (_, item) = model.active, item.supportsEditing,
           model.current?.canEditPages == true, let tool = selectedTool(item), let ink = item.annotationColor {
            return AnyView(selectedControls(item, tool: tool, ink: ink)
                .disabled(model.operation).accessibilityIdentifier("ReaderPDFAnnotationProperties"))
        }
        if editingProperties {
            return AnyView(ScrollView { notePanel }.disabled(model.operation).accessibilityIdentifier("ReaderPDFAnnotationProperties"))
        }
        guard tools != nil, tool.hasProperties || markupTool != nil else { return nil }
        let style = styleBinding(tool)
        let color: Binding<PDFInkColor?>
        if let markupTool {
            color = Binding(get: { markupColors[markupTool] }, set: { markupColors[markupTool] = $0 })
        } else {
            color = style.color
        }
        return AnyView(ViewerToolProperties(tool: tool, choose: { next in
            if (tool.isClosedShape && next.isClosedShape) || (tool.isStraightLine && next.isStraightLine) {
                styles[next] = style.wrappedValue
            }
            choose(next)
        }, style: style, markup: $markupTool,
            color: color, tolerance: $eraseTolerance, close: { choose(.scroll) })
            .accessibilityIdentifier("ReaderPDFAnnotationProperties"))
    }

    public struct AnnotationButton {
        public let title: LocalizedStringKey
        public let icon: String
        public let selected: Bool
        public let markup: PDFMarkupStyle?
        public let ink: PDFInkColor
        public let action: () -> Void
    }

    public typealias ButtonRenderer = @MainActor (AnnotationButton) -> AnyView
    private var renderButton: ButtonRenderer?

    /// The host owns the reader layout while the open revision owns its commands.
    @MainActor public struct Workspace {
        public let navigation: AnyView
        public let speechTools: AnyView
        public let reading: AnyView
        public let displayMode: Binding<PDFDisplayMode>
        public let firstPageAlone: Binding<Bool>
        public let zoom: Binding<Double>
        public let browsePages: () -> Void
        public var shareData: Data? { document.revision.editor == nil ? nil : document.revision.copy.data }
        #if os(macOS)
        public var overviewSize: CGSize {
            let sizes = document.revision.sizes
            return sizes.indices.contains(readingPage - 1) ? sizes[readingPage - 1] : .zero
        }

        @ViewBuilder public var overview: some View {
            if overviewSize.width > 0 { ViewerThumbnail(revision: document.revision, page: readingPage) }
        }

        public var visibleRegion: CGRect? {
            let viewer = document.viewer
            guard let frame = viewer.frames[readingPage], !frame.isEmpty, let layout = viewer.settled else { return nil }
            let rect = frame.intersection(CGRect(origin: .zero, size: layout.viewport))
            guard !rect.isEmpty else { return nil }
            return CGRect(x: (rect.minX - frame.minX) / frame.width, y: (rect.minY - frame.minY) / frame.height,
                          width: rect.width / frame.width, height: rect.height / frame.height)
        }

        public func moveViewport(center: CGPoint, scale: CGFloat) {
            let viewer = document.viewer
            let index = readingPage - 1
            guard document.revision.geometries.indices.contains(index), viewer.model.current?.id == document.revision.id,
                  center.x.isFinite, center.y.isFinite, scale.isFinite else { return }
            let geometry = document.revision.geometries[index]
            let point = CGPoint(x: min(1, max(0, center.x)) * geometry.size.width,
                                y: min(1, max(0, center.y)) * geometry.size.height)
            zoom.wrappedValue = min(4, max(0.25, scale))
            viewer.model.navigate(to: index + 1, point: point.applying(geometry.userToPage.inverted()))
        }
        #endif

        public func fitPage() {
            let viewer = document.viewer
            guard let layout = viewer.settled, layout.width > 0 else { return }
            let sizes = document.revision.sizes
            guard sizes.indices.contains(readingPage - 1) else { return }
            let height = layout.pages(for: readingPage, count: sizes.count).map { number in
                let size = sizes[number - 1]
                return layout.width / viewer.zoom * size.height / size.width
            }.max() ?? 1
            zoom.wrappedValue = min(1, max(0.25, (layout.viewport.height - 32) / height))
        }
        public let modes: [Tools]
        public let selected: Tools?
        public let toggle: (Tools) -> Void
        public let pan: Bool
        public let selectPan: () -> Void
        public let actions: (Bool, @escaping ButtonRenderer) -> AnyView
        public let properties: AnyView?
        public let editingProperties: Bool
        public let allowsPageInteraction: Bool
        /// Browsing remains available even while a draft blocks target changes.
        public var allowsAnnotationList: Bool { document.viewer.model.current != nil }
        public var allowsAnnotationTools: Bool {
            let viewer = document.viewer
            return viewer.canLeavePDF && viewer.floatingTarget == nil && viewer.editingProperties
        }
        public let document: PDFView
        public var placement: Placement? {
            activeStamp == nil || document.viewer.replacingPlacement ? document.viewer.placement : nil
        }
        public func pageSize(_ page: Int) -> CGSize {
            document.revision.sizes.indices.contains(page - 1) ? document.revision.sizes[page - 1] : .zero
        }
        public func textToolIcon(styled: Bool) -> some View {
            ViewerTextToolIcon(style: styled ? document.viewer.model.inlineEdit.format : nil)
        }

        public var busy: Bool { document.viewer.model.operation }
        public var save: PDFViewerCommands.Action? { document.viewer.commands?[.save] }
        public var saveAs: PDFViewerCommands.Action? { document.viewer.commands?[.saveAs] }
        public var activeStamp: (page: Int, item: PDFReadingAnnotation)? {
            guard document.revision.canEditPages, let (page, item) = document.viewer.model.active,
                  item.supportsEditing, item.kind == "Stamp" || item.isHandwrittenSignature else { return nil }
            return (page, item)
        }
        public func stampPreview(page: Int, item: PDFReadingAnnotation) -> some View {
            let preview = document.viewer.model.stylePreview
            let current = preview?.revision == document.revision.id && preview?.page == page && preview?.slot == item.id
            return ViewerStampPreview(revision: document.revision, page: page, item: item,
                                      preview: current ? preview : nil)
                .id(document.revision.id)
        }

        public func rotateStamp(page: Int, slot: Int, box: CGRect, degrees: Int) {
            guard let activeStamp, activeStamp.page == page, activeStamp.item.id == slot, !busy,
                  document.viewer.model.current?.id == document.revision.id else { return }
            var edit = PDFEdit(page: page, action: .comment(index: slot, text: activeStamp.item.contents ?? ""))
            edit.stampTurn = (box, degrees)
            document.viewer.model.commitStyle(edit, page: page, slot: slot)
        }

        public func closePlacement() {
            document.viewer.placement = nil
            if activeStamp != nil { document.viewer.finishProperties() }
        }
        public func replacePlacement(_ panel: Placement) {
            guard activeStamp != nil, !busy else { return }
            document.viewer.replacingPlacement = true
            document.viewer.placement = panel
        }
        public func place(_ action: PDFPageEdit, page: Int, replacing: Int? = nil, signatureInk: Bool = false) {
            let viewer = document.viewer
            guard document.revision.canEditPages, viewer.model.current?.id == document.revision.id,
                  !busy, document.revision.sizes.indices.contains(page - 1) else { return }
            var edit = PDFEdit(page: page, action: action)
            if let replacing {
                guard let activeStamp, activeStamp.page == page, activeStamp.item.id == replacing else { return }
                edit = PDFEdit(page: page, action: .comment(index: replacing, text: activeStamp.item.contents ?? ""))
                edit.stampReplacement = action
                viewer.placement = nil
            }
            edit.signatureInk = signatureInk
            viewer.model.edit([edit])
        }
        public func placedDocument(_ action: @escaping (Int, CGPoint, CGSize) -> Void) -> PDFView {
            var viewer = document.viewer
            if placement != nil && activeStamp == nil { viewer.placementAction = action }
            return PDFView(viewer: viewer, revision: document.revision)
        }
        public func deleteStamp() {
            guard let activeStamp, !busy, document.viewer.model.current?.id == document.revision.id else { return }
            document.viewer.model.edit([PDFEdit(page: activeStamp.page, action: .remove(index: activeStamp.item.id))])
        }
        public func recolorSignature(_ ink: PDFInkColor) {
            guard let target = activeStamp, target.item.isHandwrittenSignature, !busy,
                  document.viewer.model.current?.id == document.revision.id else { return }
            let original = target.item.stampColor ?? target.item.annotationColor
            document.viewer.paintDraft.color = ink == original ? nil : ink
        }

        public func signatureColors(page: Int, item: PDFReadingAnnotation) -> some View {
            let viewer = document.viewer
            let original = item.stampColor ?? item.annotationColor
            let color = Binding<PDFInkColor?>(get: { viewer.paintDraft.color ?? original }, set: { next in
                guard let next, viewer.model.active?.0 == page, viewer.model.active?.1.id == item.id else { return }
                recolorSignature(next)
            })
            return ReaderPDFColorChoices(role: .signature, title: "Color", selection: color,
                                         defaultColor: .black, presets: [.purple, .blue, .black])
                .environment(viewer.customColors)
        }
        public var readingDocument: PDFReadingDocument { document.revision.reader }
        public var readingPage: Int { document.viewer.model.displayPage }
        public var selectedText: String? {
            guard readingDocument.allowsCopying, !readingDocument.isEncrypted,
                  document.viewer.model.current?.id == document.revision.id else { return nil }
            return document.viewer.model.selection.map(\.text).joined(separator: "\n")
        }
        public var hasSelection: Bool { !document.viewer.model.selection.isEmpty }
        public let isFinding: Bool
        public var progress: Double {
            let viewer = document.viewer
            return viewer.mode.pageStops(pageCount: readingDocument.count, displaysAsBook: viewer.cover)
                .fraction(for: readingPage - 1)
        }
        public func pageLabel(at fraction: Double?) -> String {
            let viewer = document.viewer
            let stops = viewer.mode.pageStops(pageCount: readingDocument.count, displaysAsBook: viewer.cover)
            let page = fraction.flatMap { stops.pages(at: $0)?.lowerBound } ?? (readingPage - 1)
            return document.revision.numbering.title(page + 1) + " / " + String(readingDocument.count)
        }
        public func seek(to fraction: Double) {
            let viewer = document.viewer
            let stops = viewer.mode.pageStops(pageCount: readingDocument.count, displaysAsBook: viewer.cover)
            if let page = stops.pages(at: fraction)?.lowerBound { viewer.model.jump = page + 1 }
        }
        public func step(forward: Bool) {
            let viewer = document.viewer
            let stops = viewer.mode.pageStops(pageCount: readingDocument.count, displaysAsBook: viewer.cover)
            if let page = stops.nextPage(from: readingPage - 1, forward: forward) { viewer.model.jump = page + 1 }
        }
        public let sidebar: Binding<Bool>
        public let panel: Binding<Panel>
        public let hasBookmarks: Bool
        public let panelContent: (Panel, @escaping () -> Void) -> AnyView
    }

    public typealias MarkupParagraphs = @Sendable (PDFReadingPage, PageGeometry, [Int: [NSRange]]) throws
        -> [[(text: String, slots: [Int])]]
    private var groupMarkup: MarkupParagraphs?

    public func annotationParagraphs(_ group: @escaping MarkupParagraphs) -> Self {
        var viewer = self
        viewer.groupMarkup = group
        return viewer
    }

    private var paragraphLookup: PDFViewerParagraph.Lookup?

    public func paragraphEditor(_ lookup: @escaping PDFViewerParagraph.Lookup) -> Self {
        var viewer = self
        viewer.paragraphLookup = lookup
        return viewer
    }

    private var workspace: ((Workspace) -> AnyView)?

    public func readerWorkspace<Content: View>(@ViewBuilder _ layout: @escaping (Workspace) -> Content) -> Self {
        var viewer = self
        viewer.workspace = { AnyView(layout($0)) }
        return viewer
    }

    private var bookmarks: AnyView?

    public func bookmarkSidebar<Content: View>(@ViewBuilder content: () -> Content) -> Self {
        var viewer = self
        viewer.bookmarks = AnyView(content())
        return viewer
    }

    public init(
        file: URL, initialPage: Int = 1, access: PDFViewerFileAccess? = nil,
        navigation: PDFViewerNavigation? = nil, recognize: PDFViewerRecognition? = nil, onPage: @escaping (Int, Int) -> Void = { _, _ in },
        onClose: @escaping (Int) -> Void
    ) {
        self.file = file
        self.access = access
        self.navigation = navigation
        self.recognize = recognize
        self.initialPage = initialPage
        self.onPage = onPage
        self.onClose = onClose
    }

    #if os(macOS)
    private var printKey: WritableKeyPath<FocusedValues, (@MainActor () -> Void)?>?
    private var printActive = true

    /// Share the host's File menu without taking focus from another tab.
    public func printCommand(_ key: WritableKeyPath<FocusedValues, (@MainActor () -> Void)?>, active: Bool) -> Self {
        var viewer = self
        viewer.printKey = key
        viewer.printActive = active
        return viewer
    }
    #endif

    private func printRevision(_ revision: ViewerRevision) {
        guard revision.reader.allowsPrinting, model.current?.id == revision.id, !model.operation else { return }
        model.operation = true
        Task {
            defer { model.operation = false }
            do {
                let pages = try await revision.preparePrint()
                guard model.current?.id == revision.id else { return }
                try await printAnchor.present(pages, title: file.lastPathComponent)
            } catch { model.error = String(describing: error) }
        }
    }

    private var pendingSaveEdit: PDFEdit? {
        guard let current = model.current else { return nil }
        if let (page, box) = model.linkBox {
            guard let target = ViewerLink.resolve(linkAddress, pages: current.reader.count) else { return nil }
            return PDFEdit(page: page, action: .link(in: box, to: target))
        }
        guard let (page, item) = model.active else { return nil }
        if item.kind == "Link" {
            guard let target = ViewerLink.resolve(linkAddress, pages: current.reader.count),
                  target != item.link else { return nil }
            return PDFEdit(page: page, action: .retarget(index: item.id, to: target))
        }
        if let field = item.field {
            guard field.type == "Tx", !field.password,
                  current.editor?.formInputs?.contains(field.name) ?? !field.readOnly,
                  model.draft != (field.value ?? item.contents ?? "") else { return nil }
            return PDFEdit(page: page, action: .setText(index: item.id, value: model.draft))
        }
        return inspectorValues == nil ? nil : pendingEdit(item, page: page)
    }

    private var hasSaveDraft: Bool {
        if let target = floatingTarget {
            return model.noteColor != nil || model.draft != (target.item?.contents ?? "")
        }
        return !model.inlineEdit.canLeaveForAnnotation || pendingSaveEdit != nil
    }

    private func finishSaveDraft() {
        if model.inlineEdit.draft != nil {
            model.inlineEdit.save(model)
        } else if let target = floatingTarget {
            target.finish(model, close: closeNote)
        } else if let edit = pendingSaveEdit {
            model.cancelStyle()
            model.edit([edit])
        } else {
            closeNote()
        }
    }

    private func requestSave(asCopy: Bool, revision: UUID) {
        guard model.current?.id == revision, !model.operation, !saving, !exporting else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                var destination: URL?
                if asCopy, let choosePDF {
                    // A modal panel can run the debounce tasks for text and
                    // properties. Resume them on cancellation, never write
                    // the original while the destination is being chosen.
                    model.choosingSaveDestination = true
                    defer {
                        model.choosingSaveDestination = false
                        if destination == nil, let (page, item) = model.active, inspectorValues != nil {
                            model.scheduleStyle(pendingEdit(item, page: page), page: page, slot: item.id)
                        }
                    }
                    destination = try choosePDF()
                    guard destination != nil else { return }
                }
                guard model.current?.id == revision,
                      let prepared = await model.prepareSave(finishSaveDraft) else { return }
                if !asCopy {
                    await model.save()
                } else if let destination, let writePDFCopy {
                    try await writePDFCopy(destination, prepared.copy.data, prepared.reader.count)
                    completeSaveAs(destination, revision: prepared.id)
                } else {
                    exportingAs = prepared.id
                    exporting = true
                }
            } catch { model.error = error.localizedDescription }
        }
    }

    private func completeSaveAs(_ url: URL, revision: UUID) {
        guard model.current?.id == revision else { return }
        // A split pane can remain on the source. Its disk baseline and
        // unsaved changes still belong to that file.
        if let savedAs { savedAs(url, revision) }
        else { model.dirty = false }
    }

    private var presentingOperation: Bool {
        model.operation || saving || exporting || importingFile || stampTarget != nil
            || flattenPrompt != nil || flattenRequest != nil || flattened != nil
            || resizeRequest != nil || inspector != nil || showPages || showRedaction || confirming || confirmingWrite
            || confirmingLibrary || model.movingAnnotation || model.inlineEdit.loading
    }

    // Selection alone does not need saving. Keep the stricter model guard
    // for commands that replace a page while an inspector is still open.
    private var canLeavePDF: Bool {
        guard !presentingOperation, reviewDraft == nil, replyDraft == nil, model.textBox == nil,
              model.linkBox == nil, model.active?.1.kind != "Link" else { return false }
        return !hasSaveDraft
    }

    private var commands: PDFViewerCommands? {
        guard let current = model.current else { return nil }
        let id = current.id
        let presenting = presentingOperation
        let blocked = presenting || !model.canClose(revision: id, discarding: true)
        let live: @MainActor (Bool) -> Bool = { discard in
            model.current?.id == id && canLeavePDF && (discard || !model.dirty)
        }
        var result = PDFViewerCommands(revision: id, modified: model.dirty || hasSaveDraft, editable: current.editor != nil,
                                       busy: !canLeavePDF, canClose: live, saveForClose: {
            guard live(true), model.dirty, model.canSaveInPlace else { return false }
            await model.save()
            return live(false)
        }, saveBeforeQuit: {
            guard model.current?.id == id, !presentingOperation, model.canSaveInPlace,
                  reviewDraft == nil, replyDraft == nil, model.textBox == nil else { return false }
            if hasSaveDraft {
                guard let prepared = await model.prepareSave(finishSaveDraft),
                      prepared.id == model.current?.id else { return false }
            }
            if model.dirty { await model.save() }
            return !model.dirty && !model.operation
        }, canQuitWithoutSaving: {
            // A draft may be discarded at quit, an in-flight write may not.
            model.current?.id == id && !presentingOperation
        })
        // Save can finish an editable draft before writing the current revision.
        if !presenting, current.editor != nil, model.textBox == nil, reviewDraft == nil, replyDraft == nil,
           (model.linkBox == nil && model.active?.1.kind != "Link") ||
            ViewerLink.resolve(linkAddress, pages: current.reader.count) != nil {
            result.actions[.saveAs] = { requestSave(asCopy: true, revision: id) }
            if model.canSaveInPlace && (model.canWrite || hasSaveDraft) {
                result.actions[.save] = { requestSave(asCopy: false, revision: id) }
            }
        }
        guard !blocked else { return result }
        func add(_ key: PDFViewerCommands.Command, _ action: @escaping @MainActor () -> Void) {
            result.actions[key] = {
                if live(true), model.canClose(revision: id, discarding: true) { action() }
            }
        }
        add(.pages) { showPages = true }
        if current.reader.allowsCopying {
            add(.find) { if workspace != nil { revealSearch() } else { finding = true } }
            if let speech {
                add(.readPage) { speech.start(current.reader, model.displayPage, nil) }
                if !model.selection.isEmpty {
                    add(.readSelection) {
                        if !model.selection.isEmpty { speech.start(current.reader, model.displayPage, model.selection) }
                    }
                }
            }
            if current.canEditPages && !model.selection.isEmpty {
                add(.highlight) { if !model.selection.isEmpty { model.mark(.highlight, color: markupColors[.highlight]) } }
            }
        }
        if current.editor != nil {
            add(.exportCopy) { exporting = true }
            if current.canEditPages { add(.exportFlattened) { flattenPrompt = id } }
            if current.canUndo { add(.undo) { model.undo() } }
            if current.canRedo { add(.redo) { model.redo() } }
        }
        return result
    }

    // A flattened export cannot replace an editable save. Keep its sheet and
    // completion separate so it never clears dirty state or updates the library.
    private var flattenedExporter: some View {
        Color.clear
            .confirmationDialog("Export Flattened Copy?", isPresented: Binding(
                get: { flattenPrompt != nil }, set: { if !$0 { flattenPrompt = nil } }
            ), titleVisibility: .visible, presenting: flattenPrompt) { id in
                Button("Export Copy…") { flattenRequest = id }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Visible annotations and form values become page content. Links and fields lose interactivity. Earlier revisions may still contain hidden text and annotations. Use Redact to remove sensitive content.")
            }
            .task(id: flattenRequest) {
                guard let id = flattenRequest else { return }
                let copy = await model.prepareFlattenedCopy(revision: id)
                guard flattenRequest == id else { return }
                flattenRequest = nil
                if !Task.isCancelled, model.current?.id == id { flattened = copy }
            }
            .fileExporter(isPresented: Binding(get: { flattened != nil }, set: { if !$0 { flattened = nil } }),
                          document: flattened, contentType: .pdf,
                          defaultFilename: file.deletingPathExtension().lastPathComponent + "-flattened") { result in
                if case .failure(let failure) = result { model.error = failure.localizedDescription }
            }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if workspace == nil || model.current == nil {
                standaloneHeader
            }
            if let revision = model.current {
                documentWorkspace(revision)
                    .disabled(model.operation || saving || exporting)
                    .background(flattenedExporter)
                    .fileImporter(isPresented: $importingFile, allowedContentTypes: importTypes) { result in
                        guard let target = importTarget, target.revision == model.current?.id else { return }
                        importTarget = nil
                        switch result {
                        case .success(let url):
                            switch target.kind {
                            case .pdf:
                                model.insertPDF(url, after: target.page, revision: target.revision)
                            case .image(let signature):
                                model.insertImage(url, page: target.page, signature: signature)
                                choose(.move)
                            }
                        case .failure(let error): model.error = error.localizedDescription
                        }
                    }
                    .fileExporter(
                        isPresented: $exporting, document: revision.copy, contentTypes: [.pdf],
                        defaultFilename: exportingAs == nil ? file.deletingPathExtension().lastPathComponent + "-edited" : saveName
                    ) { result in
                        defer { exportingAs = nil }
                        switch result {
                        case .success(let url):
                            if let id = exportingAs { completeSaveAs(url, revision: id) }
                            else if workspace == nil, model.current?.id == revision.id { model.dirty = false }
                        case .failure(let e): model.error = e.localizedDescription
                        }
                    } onCancellation: { exportingAs = nil }
            } else if let unlock = model.unlock {
                VStack(spacing: 12) {
                    Label("Locked PDF", systemImage: "lock").font(.headline)
                    SecureField("Password", text: $password)
                        .textFieldStyle(.roundedBorder).onSubmit(unlockPDF)
                    if unlock == .incorrectPassword {
                        Text("Incorrect password").foregroundStyle(.red)
                    }
                    Button("Open read-only", action: unlockPDF)
                }.frame(maxWidth: 320).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Cannot open PDF", systemImage: "doc")
            }
        }
        .preference(key: PDFViewerCommandsPreference.self, value: commands)
        .background {
            PrintAnchorView(anchor: printAnchor).frame(width: 1, height: 1).allowsHitTesting(false)
            #if os(macOS)
            if let printKey, printActive, let revision = model.current, revision.reader.allowsPrinting, !model.operation {
                PrintFocus(key: printKey, owner: scope, revision: revision.id) {
                    printRevision(revision)
                }.equatable()
            }
            #endif
        }
        .task(id: file) {
            if model.current == nil { handledRequest = nil; settled = nil; focus = nil }
            unlockTask?.cancel()
            password = ""
            choose(.scroll)
            tools = nil
            await model.open(file, initial: initialPage, access: access)
        }
        .onChange(of: inspectorValues) { old, new in
            guard let old, let new, old.revision == new.revision, old.page == new.page, old.slot == new.slot,
                  let (page, item) = model.active else { return }
            model.scheduleStyle(pendingEdit(item, page: page), page: page, slot: item.id)
        }
        .onChange(of: model.current?.id) { previous, _ in
            if previous != nil {
                flattenPrompt = nil
                flattenRequest = nil
                flattened = nil
                speech?.stop()
                if let id = model.current?.id, model.retainedSelection == id {
                    paintDraft = PaintDraft()
                    markupDraft = nil
                    noteIcon = nil
                } else {
                    model.inlineEdit.clear()
                    closeNote()
                }
                if placement == .oneTimeSignature { placement = nil }
                replacingPlacement = false
            }
            if inspector?.id != model.current?.id { inspector = nil }
            if let tools, model.current.map({ availableModes($0).contains(tools) }) != true {
                self.tools = nil
                choose(.scroll)
            }
        }
        .onChange(of: speech?.highlight) { _, highlight in
            guard let highlight, let revision = model.current, revision.reader.allowsCopying,
                  revision.sizes.indices.contains(highlight.page - 1), let first = highlight.regions.first,
                  let layout = settled, layout.revision == revision.bodyID else { return }
            let page = highlight.page
            let geometry = revision.geometries[page - 1]
            let center = CGPoint(x: first.midX, y: first.midY)
            if let frame = frames[page] {
                let scale = frame.width / geometry.size.width
                let point = CGPoint(x: frame.minX + center.x * scale, y: frame.minY + center.y * scale)
                if CGRect(origin: .zero, size: layout.viewport).insetBy(dx: 4, dy: 4).contains(point) { return }
            }
            model.navigate(to: page, point: center.applying(geometry.userToPage.inverted()))
        }
        .onDisappear {
            speech?.stop()
            password = ""
            unlockTask?.cancel()
            excerptTask?.cancel()
            model.cancel()
        }
        .confirmationDialog("Replace the PDF file with this version?", isPresented: $confirmingWrite, titleVisibility: .visible) {
            if access != nil {
                Button("Save PDF") { Task { await model.save() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This writes the edited pages to the original file. This includes displayed annotations. Earlier content remains recoverable.")
        }
        .confirmationDialog("Update library annotations?", isPresented: $confirmingLibrary, titleVisibility: .visible) {
            if let access {
                Button("Update Library", role: .destructive) { Task { await model.updateLibrary(access) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Apply supported annotations and deletions from the saved PDF to the library. Removed pages keep their library annotations. Replies and new stamps stay in the file.")
        }
        .alert("Library annotations", isPresented: Binding(get: { model.libraryChanges != nil },
                                                          set: { if !$0 { model.libraryChanges = nil } })) {
            Button("OK") { model.libraryChanges = nil }
        } message: {
            Text("Changes applied: \(model.libraryChanges ?? 0)")
        }
        .confirmationDialog("Save changes before closing the PDF?", isPresented: $confirming) {
            if model.canWrite, let id = model.current?.id {
                Button("Save and Close") {
                    Task { if await model.saveForClose(revision: id) { onClose(model.displayPage) } }
                }
            }
            Button("Discard edits", role: .destructive) { onClose(model.displayPage) }
            Button("Save a copy") { exporting = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.canWrite {
                Text("Saving replaces the original PDF with the edited pages and displayed annotations. Earlier content may remain recoverable.")
            } else {
                Text("Save a copy to keep these changes. Discarding closes the PDF without saving.")
            }
        }
        .alert("PDF", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.error ?? "")
        }
        .sheet(
            isPresented: Binding(
                get: { floatingTarget == nil && !editingProperties && (model.linkBox != nil || model.note != nil || model.active != nil || model.textBox != nil || stampTarget != nil) },
                set: { if !$0 { closeNote() } })
        ) {
            if usesReviewPanel {
                ScrollView { notePanel }.frame(idealWidth: 420, idealHeight: 480)
            } else { notePanel }
        }
        .sheet(item: Binding(get: { workspace == nil ? inspector : nil }, set: { inspector = $0 })) { request in
            pageInspector(request)
        }
        .environment(customColors)
        .sheet(item: $resizeRequest) { request in
            ViewerPaperSheet(request: request) { pages, size in
                guard model.current?.id == request.id else { return }
                model.change { editor, id in
                    try await editor.resize(pages: pages, to: size, expected: id)
                }
            }
        }
        .sheet(isPresented: $showRedaction) {
            if let revision = model.current {
                ViewerRedaction(revision: revision, selection: model.selection, recognize: recognize)
            }
        }
        .sheet(isPresented: $showPages) {
            if let revision = model.current {
                ViewerPages(revision: revision, current: model.displayPage, jump: { model.jump = $0 }) { action, pages in
                    model.organize(action, pages: pages, revision: revision.id)
                }
            }
        }
    }

    private var standaloneHeader: some View {
        VStack(spacing: 0) {
            HStack {
                #if os(iOS)
                if !showsClose {
                    leadingControl
                    if model.current == nil { Spacer() }
                }
                #endif
                if showsClose {
                    Button {
                        if model.dirty { confirming = true } else { onClose(model.displayPage) }
                    } label: {
                        Label("Close", systemImage: "xmark")
                    }.disabled(model.operation)
                }
                if let revision = model.current {
                    controls(revision).disabled(model.operation)
                    if model.operation { ProgressView().controlSize(.small) }
                }
            }.padding(.horizontal, 10).padding(.vertical, 5)
            if let revision = model.current, let tools {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    actionBar(tools, revision).disabled(model.operation)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: 44)
            }
            Divider()
        }
    }

    @ViewBuilder private func documentWorkspace(_ revision: ViewerRevision) -> some View {
        let document = PDFView(viewer: self, revision: revision)
        if let workspace {
            workspace(Workspace(
                navigation: AnyView(Group {
                    #if os(iOS)
                    leadingControl
                    #else
                    EmptyView()
                    #endif
                }),
                speechTools: AnyView(Group { speechControls(revision) }),
                reading: AnyView(workspaceReadingTools(revision)),
                displayMode: modeBinding ?? $standaloneMode, firstPageAlone: coverBinding ?? $standaloneCover,
                zoom: $zoom, browsePages: { showPages = true },
                modes: availableModes(revision), selected: tools, toggle: toggleMode,
                pan: placement == nil && tool == .scroll && panOnly, selectPan: { let next = !panOnly; choose(.scroll); panOnly = next },
                actions: { vertical, renderer in
                    var viewer = self
                    viewer.renderButton = renderer
                    guard let tools else { return AnyView(EmptyView()) }
                    return AnyView(viewer.actionBar(tools, revision, vertical: vertical))
                }, properties: properties.map { AnyView($0.id(model.selectedAnnotationID)) },
                editingProperties: editingProperties || inspector != nil || floatingTarget != nil,
                allowsPageInteraction: model.inlineEdit.draft != nil || movableSelection || floatingTarget != nil, document: document, isFinding: finding, sidebar: $sidebar,
                panel: $panel, hasBookmarks: bookmarks != nil,
                panelContent: { AnyView(panelContent(revision, section: $0, didNavigate: $1)) }
            ))
            .overlay { if model.operation { ProgressView() } }
        } else {
            readingArea(document, revision).id(revision.bodyID)
        }
    }

    private func unlockPDF() {
        let input = password
        password = ""
        unlockTask?.cancel()
        unlockTask = Task {
            await model.open(file, initial: initialPage, access: access, password: input)
        }
    }

    @ViewBuilder private func speechControls(_ revision: ViewerRevision) -> some View {
        if let speech, revision.reader.allowsCopying {
            Menu {
                Button("Read from This Page") { speech.start(revision.reader, model.displayPage, nil) }
                Button("Read Selection") { speech.start(revision.reader, model.displayPage, model.selection) }
                    .disabled(model.selection.isEmpty)
                if let failure = speech.failure {
                    Text(verbatim: failure)
                    Button("Try Again", action: speech.retry)
                }
            } label: {
                Label("Read Aloud", systemImage: speech.failure == nil ? "speaker.wave.2" : "exclamationmark.triangle")
            }.disabled(model.operation)
            if speech.playing {
                Button(action: speech.pauseOrResume) {
                    if speech.paused { Label("Resume Reading", systemImage: "play.fill") }
                    else { Label("Pause Reading", systemImage: "pause.fill") }
                }.disabled(speech.failure != nil)
                Button(action: speech.stop) { Label("Stop Reading", systemImage: "stop.fill") }
            }
        }
    }

    private func controls(_ revision: ViewerRevision) -> some View {
        ScrollViewReader { proxy in
            toolbar(revision)
                .onChange(of: finding) { _, active in
                    if active { proxy.scrollTo("viewer-find", anchor: .center) }
                }
        }
    }

    private func toolbar(_ revision: ViewerRevision) -> some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    navigationTools(revision, compact: geometry.size.width < 820)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    modeButtons(revision, compact: geometry.size.width < 1080)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    readingTools(revision, compact: geometry.size.width < 820)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(height: 44)
    }

    private func navigationTools(_ revision: ViewerRevision, compact: Bool) -> some View {
        let stops = mode.pageStops(pageCount: revision.reader.count, displaysAsBook: cover)
        let previous = stops.nextPage(from: model.displayPage - 1, forward: false)
        let next = stops.nextPage(from: model.displayPage - 1, forward: true)
        return HStack(spacing: compact ? 5 : 10) {
            Button { sidebar.toggle() } label: {
                Label("Reader Sidebar", systemImage: "sidebar.leading")
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .foregroundStyle(sidebar ? Color.accentColor : .primary)
            .accessibilityIdentifier("ReaderPDFSidebarToggle")
            .accessibilityAddTraits(sidebar ? .isSelected : [])
            .help("Reader Sidebar")
            Menu {
                Picker("Page Layout", selection: modeBinding ?? $standaloneMode) {
                    Text("Single Page").tag(PDFDisplayMode.singlePage)
                    Text("Single Page Continuous").tag(PDFDisplayMode.singlePageContinuous)
                    Text("Two Pages").tag(PDFDisplayMode.twoUp)
                    Text("Two Pages Continuous").tag(PDFDisplayMode.twoUpContinuous)
                }
                if mode.showsSpread {
                    Toggle("Show first page alone", isOn: coverBinding ?? $standaloneCover)
                }
            } label: {
                Label("Page Layout", systemImage: mode.showsSpread ? "book" : "doc")
            }
            if let comparisonMenu { comparisonMenu }
            Button {
                if let previous { model.jump = previous + 1 }
            } label: {
                Label("Previous page", systemImage: "chevron.left")
            }
            .disabled(previous == nil)
            Button {
                showPages = true
            } label: {
                HStack {
                    Image(systemName: "square.grid.2x2")
                    Text(verbatim: revision.numbering.title(model.displayPage) + " / " + String(revision.reader.count))
                        .monospacedDigit().lineLimit(1).frame(maxWidth: 180)
                }
            }.help("Browse pages or go to a page")
            Button {
                if let next { model.jump = next + 1 }
            } label: {
                Label("Next page", systemImage: "chevron.right")
            }
            .disabled(next == nil)
            Button {
                zoom = max(0.5, zoom - 0.25)
            } label: {
                Label("Zoom out", systemImage: "minus.magnifyingglass")
            }
            Button {
                zoom = 1
            } label: {
                Text("\(Int(zoom*100))%")
            }
            Button {
                zoom = min(4, zoom + 0.25)
            } label: {
                Label("Zoom in", systemImage: "plus.magnifyingglass")
            }
        }
    }

    private func availableModes(_ revision: ViewerRevision) -> [Tools] {
        Tools.allCases.filter { mode in
            switch mode {
            case .annotate: revision.canEditPages || revision.reader.allowsCopying
            case .export: revision.editor != nil || revision.reader.allowsPrinting
            case .sign, .edit: revision.canEditPages
            #if os(macOS)
            case .scan: recognize != nil && revision.canEditPages && revision.reader.allowsCopying
            #endif
            }
        }
    }

    private func toggleMode(_ mode: Tools) {
        tools = tools == mode ? nil : mode
        if mode == .annotate && editingProperties { return }
        choose(.scroll)
    }

    private func choose(_ next: ViewerTool) {
        if tools == .annotate, editingProperties, canLeavePDF {
            model.inlineEdit.clear()
            closeNote()
        }
        model.inlineEdit.bodyMode = false
        placement = nil
        replacingPlacement = false
        model.dragTask?.cancel()
        panOnly = false
        markupTool = nil
        tool = next
    }

    private func modeButtons(_ revision: ViewerRevision, compact: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(availableModes(revision), id: \.self) { mode in
                Button {
                    toggleMode(mode)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.rawValue)
                        if !compact { Text(mode.title) }
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                    .background(tools == mode ? Color.accentColor.opacity(0.16) : .clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(mode.title))
                .accessibilityAddTraits(tools == mode ? .isSelected : [])
                .help(mode.title)
            }
        }
        #if os(iOS)
        .padding(4)
        .background(.quaternary, in: .rect(cornerRadius: 11))
        #endif
    }

    private func revealSearch() {
        panel = .search
        sidebar = true
        finding = true
    }

    @ViewBuilder private func workspaceReadingTools(_ revision: ViewerRevision) -> some View {
        if revision.reader.allowsCopying {
            #if os(macOS)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search PDF", text: $query)
                    .textFieldStyle(.plain).frame(width: 132).focused($finding)
                    .onSubmit { revealSearch(); model.search(query) }
                    .onExitCommand {
                        finding = false
                        if panel == .search { sidebar = false }
                    }
                    .task(id: query) {
                        guard finding, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled, finding, !model.operation, model.active == nil else { return }
                        revealSearch()
                        model.search(query)
                    }
                Button {
                    query = ""
                    model.cancel()
                    model.hits = []
                    model.selection = []
                    finding = true
                } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Clear Search").disabled(query.isEmpty).opacity(query.isEmpty ? 0 : 1)
            }
            .padding(.horizontal, 6).frame(height: 28)
            .background(.primary.opacity(0.08), in: .rect(cornerRadius: 5))
            .overlay {
                if finding { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor.opacity(0.7), lineWidth: 3) }
            }
            #else
            Button("Search PDF", systemImage: "magnifyingglass", action: revealSearch)
            #endif
        }
    }

    private func readingTools(_ revision: ViewerRevision, compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            if let navigation {
                Button {
                    if bookmarks == nil { navigation.bookmarks() }
                    else {
                        sidebar = !sidebar || panel != .bookmarks
                        panel = .bookmarks
                    }
                } label: { Label("Bookmarks", systemImage: "bookmark") }
            }
            speechControls(revision)
            if revision.reader.allowsPrinting {
                Button {
                    printRevision(revision)
                } label: {
                    Label("Print", systemImage: "printer")
                }
                #if os(macOS)
                .keyboardShortcut(printKey == nil ? KeyboardShortcut("p") : nil)
                #else
                .keyboardShortcut("p")
                #endif
            }
            if revision.editor != nil {
                Button { exporting = true } label: {
                    Label("Save a copy", systemImage: "square.and.arrow.up")
                }
            } else {
                Label("Read-only", systemImage: "lock")
            }
            TextField("Find", text: $query).disabled(!revision.reader.allowsCopying).textFieldStyle(.roundedBorder).frame(width: compact ? 84 : 150)
                .id("viewer-find").focused($finding).onSubmit {
                    if workspace != nil {
                        panel = .search
                        sidebar = true
                    }
                    model.search(query)
                }
            if model.searching { ProgressView().controlSize(.small) }
            if !model.hits.isEmpty {
                Text("\(model.hitIndex+1)/\(model.hits.count)")
                Button {
                    model.show(model.hitIndex - 1)
                } label: {
                    Label("Previous match", systemImage: "chevron.up")
                }
                Button {
                    model.show(model.hitIndex + 1)
                } label: {
                    Label("Next match", systemImage: "chevron.down")
                }
            }
        }
    }

    @ViewBuilder private func annotationButton(_ button: AnnotationButton) -> some View {
        if let renderButton {
            renderButton(button)
        } else {
            Button(action: button.action) {
                Label(button.title, systemImage: button.icon)
                    .frame(width: 36, height: 34)
                    .contentShape(Rectangle())
                    .background(button.selected ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 6))
            }
            .accessibilityAddTraits(button.selected ? .isSelected : [])
            .help(button.title)
        }
    }

    private func toolButton(_ item: ViewerTool) -> some View {
        let edit = model.inlineEdit
        let selected: Bool
        if edit.draft != nil && !edit.bodyMode {
            selected = item == (edit.points.isEmpty ? .freeText : .callout)
        } else {
            selected = tool == item && markupTool == nil && !edit.bodyMode
        }
        return annotationButton(.init(title: item.title, icon: item.rawValue, selected: selected,
                                      markup: nil, ink: styles[item]?.color ?? item.defaultColor) {
            choose(selected ? .scroll : item)
        })
    }

    private func markupButton(_ style: PDFMarkupStyle, _ title: LocalizedStringKey, _ icon: String) -> some View {
        let selected = markupTool == style
        return annotationButton(.init(title: title, icon: icon, selected: selected, markup: style,
                                      ink: markupColors[style] ?? style.defaultColor) {
            choose(selected ? .scroll : .select)
            if !selected {
                markupTool = style
                if !model.selection.isEmpty { model.mark(style, color: markupColors[style]) }
            }
        })
    }

    private var penSettings: some View {
        Menu("Pen Settings", systemImage: "slider.horizontal.3") {
            Picker("Width", selection: styleBinding(.ink).width) {
                ForEach([1, 2, 3, 5, 8], id: \.self) { width in
                    Text(verbatim: "\(width) pt").tag(CGFloat(width))
                }
            }
            Button("Red") { styles[.ink, default: ViewerToolStyle()].color = .red }
            Button("Blue") { styles[.ink, default: ViewerToolStyle()].color = PDFInkColor(red: 0, green: 0.35, blue: 0.9) }
            Button("Black") { styles[.ink, default: ViewerToolStyle()].color = PDFInkColor(red: 0, green: 0, blue: 0) }
        }.help("Pen Settings")
    }

    @ViewBuilder private func placementButton(_ revision: ViewerRevision, signature: Bool) -> some View {
        if workspace != nil {
            let panel: Placement = signature ? .signature : .stamp
            let selected = placement == panel
            annotationButton(.init(title: signature ? "Signature" : "Stamp", icon: signature ? "signature" : "seal",
                                   selected: selected, markup: nil, ink: .red) {
                choose(.scroll)
                model.selection = []
                placement = selected ? nil : panel
            })
        } else {
            stampMenu(revision, signature: signature)
        }
    }

    private func stampMenu(_ revision: ViewerRevision, signature: Bool) -> some View {
        let title: LocalizedStringKey = signature ? "New Signature" : "Stamp"
        return Menu {
            Button(signature ? LocalizedStringKey("Type signature…") : "Text stamp…") {
                model.draft = ""
                stampTarget = (revision.id, model.displayPage, signature)
            }
            Button(signature ? LocalizedStringKey("Signature image…") : "Image stamp…") {
                importTarget = (revision.id, model.displayPage, .image(signature: signature))
                importingFile = true
            }
        } label: { Label(title, systemImage: signature ? "signature" : "seal") }
        .help(title)
    }

    @ViewBuilder private func annotationActions(_ revision: ViewerRevision, vertical: Bool) -> some View {
        let group = vertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 4))
        if revision.canEditPages {
            if revision.reader.allowsCopying {
                group {
                    markupButton(.highlight, "Highlight", "highlighter")
                    #if os(macOS)
                    if workspace != nil {
                        if markupTool == .squiggly { markupButton(.squiggly, "Squiggly", "waveform.path") }
                        else { markupButton(.underline, "Underline", "underline") }
                    } else {
                        markupButton(.underline, "Underline", "underline")
                        markupButton(.squiggly, "Squiggly", "waveform.path")
                    }
                    #else
                    markupButton(.underline, "Underline", "underline")
                    markupButton(.squiggly, "Squiggly", "waveform.path")
                    #endif
                    markupButton(.strikeOut, "Strikeout", "strikethrough")
                }
            }
            group {
                toolButton(.ink)
                toolButton(.eraser)
                #if os(iOS)
                penSettings
                #else
                if workspace == nil { penSettings }
                #endif
                toolButton(.freeText)
                #if os(macOS)
                toolButton(.callout)
                if workspace != nil {
                    shapeGroupButton(cloud: true)
                    shapeGroupButton(cloud: false)
                        .contextMenu { shapeChoices(revision) }
                } else {
                    toolButton(.cloud)
                    shapeMenu(revision)
                }
                #else
                shapeMenu(revision)
                #endif
            }
            group {
                toolButton(.note)
                placementButton(revision, signature: false)
                placementButton(revision, signature: true)
            }
            if workspace == nil {
                toolButton(.move)
                toolButton(.link)
            }
        }
        if revision.reader.allowsCopying {
            if workspace == nil || !revision.canEditPages { toolButton(.select) }
            if workspace == nil || !model.selection.isEmpty { selectionMenu(revision) }
        }
        if workspace == nil {
            Button("Annotations", systemImage: "list.bullet") {
                panel = .annotations
                sidebar = true
            }.help("Annotations")
        }
    }

    #if os(macOS)
    private func shapeGroupButton(cloud: Bool) -> some View {
        let shapes: [ViewerTool] = cloud ? [.cloud, .freeformCloud] :
            [.square, .ellipse, .line, .arrow, .doubleArrow, .polyline, .polygon]
        let selected = shapes.contains(tool)
        let item: ViewerTool = selected ? tool : (cloud ? .cloud : .square)
        return annotationButton(.init(title: cloud ? "Cloud" : "Shapes", icon: cloud ? "cloud" : "square.on.circle",
                                      selected: selected, markup: nil, ink: styles[item]?.color ?? item.defaultColor) {
            choose(selected ? .scroll : item)
        })
    }
    #endif

    private func shapeMenu(_ revision: ViewerRevision) -> some View {
        Menu("Shapes", systemImage: "square.on.circle") { shapeChoices(revision) }.help("Shapes")
    }

    @ViewBuilder private func shapeChoices(_ revision: ViewerRevision) -> some View {
        Button("Select Existing Shapes", systemImage: "cursorarrow") { choose(.scroll) }
        ForEach([ViewerTool.square, .ellipse, .line, .arrow, .doubleArrow, .ink, .polyline, .polygon,
                 .cloud, .freeformCloud, .callout], id: \.self) { item in
            Button { choose(tool == item ? .scroll : item) } label: {
                Label(item.title, systemImage: tool == item ? "checkmark" : item.rawValue)
            }
        }
        if workspace != nil {
            Divider()
            Button("Move", systemImage: ViewerTool.move.rawValue) { choose(.move) }
            Button("Add or edit link", systemImage: ViewerTool.link.rawValue) { choose(.link) }
            if revision.reader.allowsCopying {
                Button("Select Text", systemImage: ViewerTool.select.rawValue) { choose(.select) }
            }
            Button("Annotations", systemImage: "list.bullet") {
                panel = .annotations
                sidebar = true
            }
        }
    }

    private func selectionMenu(_ revision: ViewerRevision) -> some View {
        Menu {
            if revision.canEditPages {
                Button("Redact in a Copy…") { showRedaction = true }
            }
            if excerpt != nil, revision.reader.allowsCopying, !revision.reader.isEncrypted {
                Button("Save Excerpt…") { saveExcerpt(revision, inbox: false) }
                Button("Send to Inbox") { saveExcerpt(revision, inbox: true) }
            }
            Button("Copy") {
                let value = model.selection.map(\.text).joined(separator: "\n")
                #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                #else
                    UIPasteboard.general.string = value
                #endif
            }
        } label: {
            Label("Selection", systemImage: "ellipsis.circle")
        }.disabled(model.selection.isEmpty)
    }

    private func actionBar(_ mode: Tools, _ revision: ViewerRevision, vertical: Bool = false) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            if workspace == nil { toolButton(.scroll) }
            switch mode {
            case .annotate:
                annotationActions(revision, vertical: vertical)
            case .sign:
                if revision.canEditPages {
                    toolButton(.freeText)
                    if workspace != nil {
                        annotationButton(.init(title: "New Signature", icon: "signature",
                                               selected: placement == .oneTimeSignature, markup: nil, ink: .red) {
                            let wasPlacing = placement == .oneTimeSignature
                            choose(.scroll)
                            model.selection = []
                            if !wasPlacing { placement = .oneTimeSignature }
                        })
                    } else {
                        stampMenu(revision, signature: true)
                        stampMenu(revision, signature: false)
                    }
                    if access != nil {
                        Button("Save Form Changes", systemImage: "checkmark.square") { toolbarSave() }
                            .disabled(workspace == nil ? !model.canWrite : commands?[.save] == nil)
                    }
                }
            #if os(macOS)
            case .scan:
                if let recognize {
                    Button("Recognize page text", systemImage: "text.viewfinder") {
                        model.recognizePage(using: recognize)
                    }
                }
            #endif
            case .edit:
                if revision.canEditPages {
                    Button {
                        if paragraphLookup != nil {
                            let enable = !model.inlineEdit.bodyMode
                            choose(.scroll)
                            model.selection = []
                            model.inlineEdit.bodyMode = enable
                        } else {
                            inspector = PageInspector(kind: .corrections, page: model.displayPage, id: revision.id)
                        }
                    } label: {
                        Label("Edit body text", systemImage: "character.cursor.ibeam")
                    }
                    toolButton(.link)
                    if revision.reader.allowsCopying {
                        toolButton(.select)
                        Button("Redact in a Copy…", systemImage: "eraser.line.dashed") { showRedaction = true }
                            .disabled(model.selection.isEmpty)
                    }
                    Button {
                        inspector = PageInspector(kind: .objects, page: model.displayPage, id: revision.id)
                    } label: {
                        Label("Move page objects", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    }
                    Button {
                        inspector = PageInspector(kind: .images, page: model.displayPage, id: revision.id)
                    } label: {
                        Label("Edit page images", systemImage: "photo")
                    }
                    Button {
                        model.edit([PDFEdit(page: model.displayPage, action: .rotate(quarterTurns: 1))])
                    } label: {
                        Label("Rotate", systemImage: "rotate.right")
                    }
                    Menu {
                        if let recognize, revision.reader.allowsCopying {
                            Button("Recognize page text", systemImage: "text.viewfinder") {
                                model.recognizePage(using: recognize)
                            }
                        }
                        Button("Resize Pages…", systemImage: "rectangle.expand.vertical") {
                            let page = model.displayPage
                            guard revision.sizes.indices.contains(page - 1) else { return }
                            resizeRequest = ViewerPaperRequest(id: revision.id, page: page,
                                                               count: revision.reader.count, size: revision.sizes[page - 1])
                        }
                        Button("Move earlier") { model.organize(.moveEarlier) }.disabled(model.displayPage <= 1)
                        Button("Move later") { model.organize(.moveLater) }.disabled(model.displayPage >= revision.reader.count)
                        Button("Duplicate page") { model.organize(.duplicate) }
                        Button("Insert PDF after this page…") {
                            importTarget = (revision.id, model.displayPage, .pdf)
                            importingFile = true
                        }
                        Button("Insert blank page after") { model.organize(.insertBlank) }
                        Button("Delete page", role: .destructive) { model.organize(.delete) }
                            .disabled(revision.reader.count <= 1)
                    } label: {
                        Label("Organize pages", systemImage: "rectangle.stack")
                    }
                }
            case .export:
                if revision.reader.allowsPrinting {
                    Button("Print…", systemImage: "printer") { printRevision(revision) }
                }
                if revision.editor != nil {
                    if access != nil {
                        Button {
                            toolbarSave()
                        } label: {
                            Label("Save PDF", systemImage: "square.and.arrow.down")
                        }.disabled(workspace == nil ? !model.canWrite : commands?[.save] == nil)
                        if model.supportsLibraryUpdates {
                            Button { confirmingLibrary = true } label: {
                                Label("Update Library Annotations", systemImage: "books.vertical")
                            }.disabled(!model.canUpdateLibrary).help("Save the PDF before updating library annotations.")
                        }
                    }
                    if workspace != nil {
                        Button("Save As…", systemImage: "doc.on.doc") { commands?[.saveAs]?() }
                            .disabled(commands?[.saveAs] == nil)
                    }
                    Button {
                        exporting = true
                    } label: {
                        Label("Save a copy", systemImage: "square.and.arrow.up")
                    }
                    if revision.canEditPages {
                        Button {
                            flattenPrompt = revision.id
                        } label: {
                            Label("Export Flattened Copy", systemImage: "square.stack.3d.down.right")
                        }.disabled(!model.canClose(revision: revision.id, discarding: true))
                    }
                }
            }
            if revision.editor != nil {
                Divider().frame(width: vertical ? 24 : 1, height: vertical ? 1 : 24)
                Button {
                    model.undo()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!revision.canUndo)
                Button {
                    model.redo()
                } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!revision.canRedo)
                if mode != .export, mode != .sign, access != nil {
                    Button("Save PDF", systemImage: "square.and.arrow.down") { toolbarSave() }
                        .disabled(workspace == nil ? !model.canWrite : commands?[.save] == nil)
                }
            }
        }
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .padding(vertical ? .vertical : .horizontal, 8)
        .frame(width: vertical ? 44 : nil, height: vertical ? nil : 44)
    }

    /// Page viewport only. The surrounding workspace owns navigation and tools.
    @MainActor public struct PDFView: View {
        fileprivate let viewer: PDFViewer
        fileprivate let revision: ViewerRevision

        @GestureState private var magnification: CGFloat = 1

        public var body: some View {
            viewer.pages(revision)
                .disabled(viewer.floatingTarget != nil)
                .overlay { viewer.floatingEditor(revision) }
                .id(revision.bodyID)
                .scaleEffect(magnification)
                .clipped()
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($magnification) { value, scale, _ in
                            scale = min(4, max(0.25, viewer.zoom * value.magnification)) / viewer.zoom
                        }
                        .onEnded { value in
                            viewer.zoom = min(4, max(0.25, viewer.zoom * value.magnification))
                        }
                )
        }
    }

    private func readingArea(_ document: PDFView, _ revision: ViewerRevision) -> some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 650
            HStack(spacing: 0) {
                if sidebar && !compact {
                    navigationPanel(revision, compact: false).frame(width: 288)
                    Divider()
                }
                document
            }
            .overlay(alignment: .leading) {
                if sidebar && compact {
                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.15).onTapGesture { sidebar = false }
                        navigationPanel(revision, compact: true)
                            .frame(width: min(288, proxy.size.width))
                            .background(.background)
                    }
                }
            }
        }
    }

    private func navigationPanel(_ revision: ViewerRevision, compact: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Reader Sidebar", selection: $panel) {
                    Label("Contents", systemImage: "list.bullet.indent").tag(Panel.contents)
                    if bookmarks != nil { Label("Bookmarks", systemImage: "bookmark").tag(Panel.bookmarks) }
                    Label("Annotations", systemImage: "highlighter").tag(Panel.annotations)
                    Label("Pages", systemImage: "square.grid.2x2").tag(Panel.thumbnails)
                }
                .pickerStyle(.segmented).labelsHidden().labelStyle(.iconOnly)
                #if os(macOS)
                Button("Close", systemImage: "xmark") { sidebar = false }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                #endif
            }.padding(10)
            Divider()
            panelContent(revision, section: panel) {
                if compact { sidebar = false }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // Keep browsing independent of the canvas gesture mode. Only switching
    // targets or changing the document requires a clean outgoing inspector.
    private var canSwitchAnnotation: Bool {
        guard !model.operation, inspector == nil, floatingTarget == nil,
              model.inlineEdit.canLeaveForAnnotation, model.textBox == nil, stampTarget == nil,
              !replacingPlacement, reviewDraft == nil, replyDraft == nil else { return false }
        guard let (page, item) = model.active else { return true }
        return pendingEdit(item, page: page) == nil
    }

    private func prepareAnnotationSelection() {
        guard workspace != nil else { return }
        model.inlineEdit.clear()
        closeNote()
        choose(.scroll)
    }

    @ViewBuilder private func panelContent(_ revision: ViewerRevision, section: Panel,
                                           didNavigate: @escaping () -> Void) -> some View {
        switch section {
        case .bookmarks:
            bookmarks.onChange(of: navigation?.request) { _, request in
                if request != nil { didNavigate() }
            }
        case .contents:
            ViewerOutline(reader: revision.reader, page: model.displayPage) { page, point in
                didNavigate()
                model.navigate(to: page, point: point)
            }
        case .annotations:
            ViewerAnnotations(model: model, revision: revision, groupMarkup: groupMarkup, didNavigate: didNavigate,
                              inlineEnabled: workspace != nil, canSwitch: workspace == nil || canSwitchAnnotation,
                              prepareSelection: prepareAnnotationSelection).id(revision.bodyID)
        case .search:
            VStack {
                HStack {
                    #if os(iOS)
                    TextField("Find", text: $query).textFieldStyle(.roundedBorder).focused($finding)
                        .onSubmit { model.search(query) }
                    #else
                    Text("Search PDF").font(.headline)
                    Spacer()
                    #endif
                    if !model.hits.isEmpty {
                        Text("\(model.hitIndex + 1)/\(model.hits.count)").font(.caption.monospacedDigit())
                        Button("Previous match", systemImage: "chevron.up") { model.show(model.hitIndex - 1) }
                        Button("Next match", systemImage: "chevron.down") { model.show(model.hitIndex + 1) }
                    }
                    #if os(macOS)
                    Button("Close", systemImage: "xmark") { sidebar = false; finding = false }
                    #endif
                }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(10)
                if model.searching { ProgressView() }
                List(model.hits.indices, id: \.self) { index in
                    let match = model.hits[index]
                    Button {
                        model.show(index)
                        didNavigate()
                    } label: {
                        ViewerSearchResult(revision: revision, match: match, width: model.layerWidth)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(index == model.hitIndex ? Color.accentColor.opacity(0.16) : Color.clear)
                }
            }
        case .thumbnails:
            ViewerPages(revision: revision, current: model.displayPage, embedded: true, jump: { page in
                didNavigate()
                model.jump = page
            }) { action, pages in
                model.organize(action, pages: pages, revision: revision.id)
            }.id(revision.bodyID)
        }
    }

    private func restore(_ command: ViewerScroll, revision: ViewerRevision, scroll: ScrollViewProxy) async {
        let layout = command.layout
        guard layout.viewport.width > 0, layout.viewport.height > 0 else { return }
        let request = command.request == handledRequest ? nil : command.request
        guard request != nil || command.page != nil || settled != layout else { return }
        let page: Int
        let point: CGPoint?
        if let request {
            guard let source = navigation?.page, let target = revision.physicalPage(source) else {
                handledRequest = request
                navigation?.report(nil, revision.sourceCount, false, request, nil)
                model.error = "This page is unavailable in the current PDF."
                return
            }
            page = target
            point = navigation?.targetPoint
        } else {
            page = command.page ?? model.displayPage
            guard revision.sizes.indices.contains(page - 1) else { model.jump = nil; return }
            let source = revision.sourcePage(page)
            if let target = command.point {
                point = target
            } else if settled == nil {
                point = source == initialPage ? navigation?.initialPoint : nil
            } else if settled != layout, source == focus?.source, source != nil || settled?.revision == revision.bodyID {
                point = focus?.point
            } else { point = nil }
        }
        let geometry = revision.geometries[page - 1]
        let size = CGSize(width: layout.width, height: layout.width * geometry.size.height / geometry.size.width)
        let paper = ViewerPageViewport(geometry: geometry, size: size, viewport: layout.viewport)
        let row = layout.pages(for: page, count: revision.reader.count)
        let rowIndex = layout.mode.pageStops(pageCount: revision.reader.count, displaysAsBook: layout.cover).stop(for: page - 1)
        let local = paper.local(point)
        let rowWidth = row.count == 2 ? 2 * layout.width + ViewerLayout.gutter : layout.width
        let rowHeight = row.map { i in
            let pageSize = revision.sizes[i - 1]
            return layout.width * pageSize.height / pageSize.width
        }.max() ?? size.height
        let anchor = paper.anchor(for: point, margin: ViewerPageViewport.margin,
                                  rowSize: CGSize(width: rowWidth, height: rowHeight),
                                  leading: page == row.lowerBound ? 0 : layout.width + ViewerLayout.gutter)
        let viewport = CGRect(origin: .zero, size: layout.viewport)
        let user = request != nil || (command.page != nil && settled?.revision == revision.bodyID)
        #if os(macOS)
        // Wait out intermediate inspector widths. A new layout cancels this
        // task before it can scroll a row measured at the previous width.
        if !user, settled?.revision == layout.revision, settled?.viewport != layout.viewport {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        #endif
        var previousFrame: CGRect?
        for attempt in 0..<24 {
            guard !Task.isCancelled, revision.bodyID == model.current?.bodyID else { return }
            if attempt.isMultiple(of: 6), previousFrame == nil { scroll.scrollTo(ViewerRowID(index: rowIndex), anchor: anchor) }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            guard !Task.isCancelled, revision.bodyID == model.current?.bodyID, model.jump == command.page else { return }
            guard let frame = frames[page], abs(frame.width - size.width) < 2,
                  let center = paper.center(in: frame) else { previousFrame = nil; continue }
            #if os(macOS)
            // The first scrollTo may use pre-zoom row estimates. Correct once
            // after the destination row has its new measured dimensions.
            if attempt < 2, local != nil {
                let targetY = ViewerPageViewport.margin + (layout.viewport.height - rowHeight - 2 * ViewerPageViewport.margin) * anchor.y
                let targetX = (layout.viewport.width - rowWidth) * anchor.x + (page == row.lowerBound ? 0 : layout.width + ViewerLayout.gutter)
                if (rowHeight > layout.viewport.height && abs(frame.minY - targetY) > 1) ||
                    (rowWidth > layout.viewport.width && abs(frame.minX - targetX) > 1) {
                    scroll.scrollTo(ViewerRowID(index: rowIndex), anchor: anchor)
                    continue
                }
            }
            #endif
            if let local {
                let target = CGPoint(x: frame.minX + local.x, y: frame.minY + local.y)
                guard viewport.insetBy(dx: -1, dy: -1).contains(target) else { previousFrame = nil; continue }
            }
            // LazyVStack can adjust the offset as it measures adjacent pages.
            // Separate the actual visible center from the requested bookmark,
            // which may be off-center when the viewport reaches a paper edge.
            if previousFrame != frame { previousFrame = frame; continue }
            observedCenter = center
            let source = revision.sourcePage(page)
            let visible = local == nil ? center : point
            focus = (source, visible)
            settled = layout
            if let request { handledRequest = request }
            if model.displayPage != page { onPage(page, revision.reader.count) }
            model.displayPage = page
            model.jump = nil
            navigation?.report(source, revision.sourceCount, user, request, visible)
            return
        }
        settled = layout
        model.jump = nil
        if let request {
            handledRequest = request
            navigation?.report(nil, revision.sourceCount, false, request, nil)
        }
        model.error = "Could not display the requested PDF page."
    }

    private func comparisonPosition(_ revision: ViewerRevision, layout: ViewerLayout) -> PDFViewerComparison.Position? {
        guard comparison != nil, leadsComparison, layout == settled, let observedCenter,
              revision.geometries.indices.contains(model.displayPage - 1) else { return nil }
        return .init(sender: scope, page: model.displayPage, point: observedCenter,
                     geometry: revision.geometries[model.displayPage - 1], width: layout.width)
    }

    private func updateViewport(_ positions: [Int: CGRect], layout: ViewerLayout, revision: ViewerRevision) {
        guard model.current?.id == revision.id else { return }
        if frames != positions { frames = positions }
        let viewport = CGRect(origin: .zero, size: layout.viewport)
        func area(_ r: CGRect) -> CGFloat {
            let visible = viewport.intersection(r)
            return visible.isNull ? 0 : visible.width * visible.height
        }
        guard settled == layout, model.jump == nil,
              navigation?.request == nil || navigation?.request == handledRequest,
              let best = positions.max(by: { lhs, rhs in
                  let a = area(lhs.value), b = area(rhs.value)
                  if a != b { return a < b }
                  if lhs.key == model.displayPage || rhs.key == model.displayPage { return rhs.key == model.displayPage }
                  return lhs.key > rhs.key
              }), area(best.value) > 0
        else { return }
        let paper = ViewerPageViewport(geometry: revision.geometries[best.key - 1],
                                       size: best.value.size, viewport: layout.viewport)
        guard let point = paper.center(in: best.value) else { return }
        if model.displayPage != best.key {
            model.displayPage = best.key
            onPage(best.key, revision.reader.count)
        } else if let previous = observedCenter, hypot(point.x - previous.x, point.y - previous.y) < 0.5 {
            return
        }
        let source = revision.sourcePage(best.key)
        observedCenter = point
        focus = (source, point)
        navigation?.report(source, revision.sourceCount, true, nil, point)
    }

    private func pages(_ revision: ViewerRevision) -> some View {
        GeometryReader { proxy in
            let available = proxy.size.width - 32
            let fittedWidth = max(80, mode.showsSpread ? (available - ViewerLayout.gutter) / 2 : available)
            #if os(macOS)
            let width = (fittedWidth * zoom * pageScale).rounded() / pageScale
            #else
            let width = fittedWidth * zoom
            #endif
            let layout = ViewerLayout(revision: revision.bodyID, viewport: proxy.size, width: width, mode: mode, cover: cover)
            let stops = mode.pageStops(pageCount: revision.reader.count, displaysAsBook: cover)
            let requested = navigation?.request != handledRequest ? navigation?.page.flatMap(revision.physicalPage) : nil
            let target = requested ?? model.jump ?? model.displayPage
            let row = stops.stop(for: min(max(1, target), revision.reader.count) - 1)
            let rows = mode.isContinuous ? 0..<stops.count : row..<(row + 1)
            let command = ViewerScroll(layout: layout, point: model.jumpPoint,
                                       page: model.jump, request: navigation?.request)
            ScrollViewReader { scroll in
                ScrollView([.horizontal, .vertical]) {
                    // Keep the gap inside each row. LazyVStack otherwise shifts
                    // the viewport by half a gap as neighboring pages appear.
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.self) { index in
                            if let group = stops.pages(inRow: index) {
                                HStack(alignment: .top, spacing: ViewerLayout.gutter) {
                                    ForEach(group, id: \.self) { offset in
                                        let page = offset + 1
                                        ViewerPage(
                                            model: model, revision: revision, page: page, width: width, tool: tool, scope: scope,
                                            inlineEnabled: workspace != nil, canChangeAnnotation: canSwitchAnnotation,
                                            paragraphLookup: paragraphLookup,
                                            placement: placementAction, shapeStyle: styles[tool] ?? ViewerToolStyle(),
                                            penWidth: styles[tool]?.width ?? 2, penColor: styles[tool]?.color ?? tool.defaultColor,
                                            eraseTolerance: eraseTolerance,
                                            previewInk: markupTool.map { markupColors[$0] ?? $0.defaultColor },
                                            spoken: speech?.highlight?.page == page ? speech?.highlight?.regions ?? [] : []
                                        )
                                    }
                                }
                                .padding(.vertical, ViewerPageViewport.margin)
                                .id(ViewerRowID(index: index))
                            }
                        }
                    }.padding(.horizontal, 12).padding(.vertical, ViewerPageViewport.margin)
                        .frame(minWidth: proxy.size.width, minHeight: mode.isContinuous ? nil : proxy.size.height)
                }
                .coordinateSpace(name: scope)
                .background(.gray.opacity(0.18))
                .onPreferenceChange(ViewerFrames.self) { positions in
                    #if os(macOS)
                    // Publishing scene and toolbar state during NSHostingView.layout
                    // can recursively invalidate the same window's constraints.
                    viewportState.schedule {
                        updateViewport(positions, layout: layout, revision: revision)
                    }
                    #else
                    updateViewport(positions, layout: layout, revision: revision)
                    #endif
                }
                .onChange(of: comparisonPosition(revision, layout: layout), initial: true) { _, position in
                    if let position { comparison?.position = position }
                }
                .onChange(of: leadsComparison ? nil : comparison?.position, initial: true) { _, position in
                    guard let position, position.sender != scope,
                          let (page, point, scale) = position.destination(in: revision.geometries, fittedWidth: fittedWidth)
                    else { return }
                    zoom = scale
                    model.navigate(to: page, point: point)
                }
                .onChange(of: revision.reader.usesZoomLayers ? CGFloat(width) : nil, initial: true) { _, value in
                    model.updateLayerWidth(value, query: query)
                }
                .task(id: command) { await restore(command, revision: revision, scroll: scroll) }
                .highPriorityGesture(selectionGesture(revision), including: tool == .select && model.active == nil && model.inlineEdit.draft == nil ? .all : .subviews)
                .simultaneousGesture(SpatialTapGesture(count: 2, coordinateSpace: .named(scope)).onEnded { value in
                    guard tool == .select else { return }
                    selectText(revision, from: value.location, to: value.location, commit: true)
                })
                #if os(macOS)
                .gesture(selectionGesture(revision), including: placementAction == nil && tool == .scroll && !panOnly &&
                    !model.inlineEdit.bodyMode && model.inlineEdit.draft == nil &&
                    revision.reader.allowsCopying && model.active == nil ? .all : .subviews)
                #endif
            }
            // The same row index denotes different pages after regrouping.
            // Discard the old lazy stack's measured positions before restoring the bookmark.
            .id(ViewerGrouping(mode: mode, cover: cover))
            // Keep the Mac scroll view and its presented drawable alive while
            // the new width is rendering. UIKit still needs fresh row estimates.
            #if os(macOS)
            // The old scroll view can disappear after its replacement has
            // scheduled new frames. Cancel only when the whole viewer leaves.
            .onDisappear { viewportState.cancel() }
            #else
            .id(width)
            #endif
        }
    }

    private func selectionGesture(_ revision: ViewerRevision) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(scope))
            .onChanged { value in
                selectText(revision, from: value.startLocation, to: value.location, commit: false)
            }
            .onEnded { value in
                selectText(revision, from: value.startLocation, to: value.location, commit: true)
            }
    }

    private func selectText(_ revision: ViewerRevision, from startPoint: CGPoint, to endPoint: CGPoint, commit: Bool) {
        guard model.current?.id == revision.id, revision.reader.allowsCopying, !model.operation,
              model.active == nil, model.inlineEdit.draft == nil, !model.movingAnnotation, floatingTarget == nil else { return }
        model.dragTask?.cancel()
        func point(_ p: CGPoint) -> (Int, CGPoint)? {
            guard let (n, r) = frames.first(where: { $0.value.contains(p) }),
                  revision.sizes.indices.contains(n - 1), r.width > 0 else { return nil }
            let k = revision.sizes[n - 1].width / r.width
            return (n, CGPoint(x: (p.x - r.minX) * k, y: (p.y - r.minY) * k))
        }
        guard let a = point(startPoint), let b = point(endPoint) else {
            if commit { model.selection = [] }
            return
        }
        let style = markupTool
        let width = model.layerWidth
        model.dragTask = Task {
            do {
                let first = try await revision.reader.text(a.0, displayWidth: width)
                try Task.checkCancellation()
                let last = a.0 == b.0 ? first : try await revision.reader.text(b.0, displayWidth: width)
                try Task.checkCancellation()
                guard let start = first.position(at: a.1, tolerance: 15),
                      let end = last.position(at: b.1, tolerance: 30) else {
                    model.selection = []
                    return
                }
                let items: [PDFTextFragment]
                if commit, start == end, let wordLookup, !revision.reader.isEncrypted,
                   !revision.reader.usesZoomLayers, let words = try await wordLookup(revision.copy.data, first, start) {
                    items = words
                } else if start == end, let word = try await revision.reader.word(at: start) {
                    items = [word]
                } else {
                    items = try await revision.reader.selection(from: start, to: end)
                }
                try Task.checkCancellation()
                guard model.current?.id == revision.id, !model.operation, model.active == nil,
                      !model.movingAnnotation, style == markupTool else { return }
                model.selection = items
                if commit, let style, revision.canEditPages {
                    model.mark(style, color: markupColors[style])
                }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { model.error = String(describing: error) }
            }
        }
    }

    private struct StrokeControls: View {
        let initial: PDFAnnotationStroke
        let endpoints: Bool
        @Binding var draft: PDFAnnotationStroke?

        private func binding<Value>(_ key: WritableKeyPath<PDFAnnotationStroke, Value>) -> Binding<Value> {
            Binding(get: { (draft ?? initial)[keyPath: key] }, set: { value in
                var result = draft ?? initial
                result[keyPath: key] = value
                draft = result == initial ? nil : result
            })
        }

        private func endpoint(_ label: LocalizedStringKey, _ key: WritableKeyPath<PDFAnnotationStroke, PDFLineStyle>) -> some View {
            Picker(label, selection: binding(key)) {
                Text("None").tag(PDFLineStyle.none)
                Text("Open arrow").tag(PDFLineStyle.openArrow)
                Text("Closed arrow").tag(PDFLineStyle.closedArrow)
                Text("Circle").tag(PDFLineStyle.circle)
                Text("Square").tag(PDFLineStyle.square)
                Text("Diamond").tag(PDFLineStyle.diamond)
            }.pickerStyle(.menu)
        }

        var body: some View {
            let pen = draft ?? initial
            let dashed: [CGFloat] = [6, 3]
            let dotted: [CGFloat] = [0.1, 3]
            Stepper(value: binding(\.width), in: min(0.25, initial.width)...100, step: 0.25) {
                Text("Line width: \(pen.width, format: .number.precision(.fractionLength(0...2))) pt")
            }
            Picker("Line style", selection: binding(\.dash)) {
                Text("Solid").tag([CGFloat]())
                Text("Dashed").tag(dashed)
                Text("Dotted").tag(dotted)
                if !initial.dash.isEmpty && initial.dash != dashed && initial.dash != dotted {
                    Text("Original pattern").tag(initial.dash)
                }
            }.pickerStyle(.menu).disabled(pen.cloudIntensity != nil)
            if endpoints {
                endpoint("Start", \.start)
                endpoint("End", \.end)
            }
        }
    }

    private struct NoteFont: Equatable {
        let size, style: Int
    }

    private struct PaintDraft: Equatable {
        var tapered: Bool?
        var noteFont: NoteFont?
        var stroke: PDFAnnotationStroke?
        var color: PDFInkColor?
        var opacity: Double?
        var fillEnabled: Bool?
        var fillColor: PDFInkColor?
        var fillOpacity: Double?
        var changed: Bool {
            tapered != nil || noteFont != nil || stroke != nil || color != nil || opacity != nil || fillEnabled != nil || fillColor != nil || fillOpacity != nil
        }

        func apply(to edit: inout PDFEdit, item: PDFReadingAnnotation) {
            edit.annotationStroke = stroke
            edit.changeTaper = tapered
            edit.noteFont = noteFont.map { ($0.size, $0.style) }
            edit.annotationColor = color
            edit.annotationOpacity = opacity
            if fillEnabled == false {
                edit.interior = .clear
            } else if fillEnabled == true || fillColor != nil || fillOpacity != nil {
                let replacement = item.interiorColor == nil ? fillColor ?? .yellow : fillColor
                edit.interior = .fill(color: replacement, opacity: fillOpacity ?? item.interiorOpacity ?? 0.25)
            }
        }
    }

    private struct OpacitySlider: View {
        let title: LocalizedStringKey
        let initial: Double
        @Binding var draft: Double?

        var body: some View {
            let value = Binding(get: { draft ?? initial }, set: {
                draft = abs($0 - initial) < 0.000001 ? nil : $0
            })
            HStack {
                Text(title)
                Slider(value: value, in: 0...1, step: 0.01) { Text(title) }
                    .labelsHidden()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            }
        }
    }

    struct AnnotationColorPicker: View {
        let title: LocalizedStringKey
        let role: ViewerCustomColors.Role
        let initial: PDFInkColor
        @Binding var draft: PDFInkColor?

        var body: some View {
            ReaderPDFColorChoices(role: role, title: title, selection: Binding(get: { draft ?? initial }, set: { ink in
                guard let ink else { return }
                let unchanged = abs(ink.r - initial.r) < 0.000001 && abs(ink.g - initial.g) < 0.000001
                    && abs(ink.b - initial.b) < 0.000001
                draft = unchanged ? nil : ink
            }), defaultColor: .black, presets: [initial.panelColor])
        }
    }

    private func iconPicker(_ initial: PDFTextAnnotationIconType) -> some View {
        Picker("Note icon", selection: Binding(get: { noteIcon ?? initial }, set: { noteIcon = $0 == initial ? nil : $0 })) {
            Text("Comment").tag(PDFTextAnnotationIconType.comment)
            Text("Key").tag(PDFTextAnnotationIconType.key)
            Text("Note").tag(PDFTextAnnotationIconType.note)
            Text("Help").tag(PDFTextAnnotationIconType.help)
            Text("New paragraph").tag(PDFTextAnnotationIconType.newParagraph)
            Text("Paragraph").tag(PDFTextAnnotationIconType.paragraph)
            Text("Insert").tag(PDFTextAnnotationIconType.insert)
        }.pickerStyle(.menu)
    }

    private struct InspectorValues: Equatable {
        let revision: UUID
        let page, slot: Int
        let paint: PaintDraft
        let markup: PDFMarkupStyle?
        let icon: PDFTextAnnotationIconType?
        let text: String
    }

    private var inspectorValues: InspectorValues? {
        guard let current = model.current, current.canEditPages, let (page, item) = model.active,
              item.supportsEditing, item.field == nil, item.kind != "Link",
              floatingTarget == nil, replyDraft == nil else { return nil }
        return InspectorValues(revision: current.id, page: page, slot: item.id, paint: paintDraft,
                               markup: markupDraft, icon: noteIcon, text: model.draft)
    }

    private func pendingEdit(_ item: PDFReadingAnnotation, page: Int) -> PDFEdit? {
        guard paintDraft.changed || markupDraft != nil || noteIcon != nil || model.draft != (item.contents ?? "") else {
            return nil
        }
        var edit = PDFEdit(page: page, action: .comment(index: item.id, text: model.draft))
        if item.isHandwrittenSignature && item.kind == "Stamp" {
            edit.signatureTint = paintDraft.color
        } else if item.annotationColor != nil { paintDraft.apply(to: &edit, item: item) }
        if item.noteIcon != nil { edit.noteIcon = noteIcon }
        if PDFMarkupStyle(rawValue: item.kind) != nil { edit.markupStyle = markupDraft }
        return edit
    }

    private func finishProperties() {
        if let (page, item) = model.active, inspectorValues != nil, let edit = pendingEdit(item, page: page) {
            model.commitStyle(edit, page: page, slot: item.id, retain: false)
        } else {
            closeNote()
        }
    }

    private func closeNote() {
        model.cancelStyle()
        detailedNote = false
        paintDraft = PaintDraft()
        markupDraft = nil
        noteIcon = nil
        reviewDraft = nil
        reviewer = ""
        replyDraft = nil
        model.active = nil
        model.note = nil
        model.noteColor = nil
        linkAddress = ""
        model.linkBox = nil
        model.textBox = nil
        stampTarget = nil
    }
    private var usesReviewPanel: Bool {
        guard let item = model.active?.1 else { return false }
        return item.supportsEditing || !item.reviewHistory.isEmpty
    }

    private func selectedTool(_ item: PDFReadingAnnotation) -> ViewerTool? {
        if PDFMarkupStyle(rawValue: item.kind) != nil { return .select }
        if item.kind == "Text" { return .note }
        guard let pen = paintDraft.stroke ?? item.annotationStroke else { return nil }
        switch item.kind {
        case "Line":
            if pen.start != .none && pen.end != .none { return .doubleArrow }
            return pen.start == .none && pen.end == .none ? .line : .arrow
        case "Square", "Circle": return pen.boxShape == .ellipse ? .ellipse : .square
        case "PolyLine": return .polyline
        case "Polygon": return .polygon
        case "Ink": return .ink
        default: return nil
        }
    }

    // Bind the creation controls to a per-selection delta. Editing an old
    // annotation must not change the presets for the next one.
    private func selectedControls(_ item: PDFReadingAnnotation, tool: ViewerTool, ink: PDFInkColor) -> some View {
        let markup = markupDraft ?? PDFMarkupStyle(rawValue: item.kind)
        let fallback = markup?.defaultColor ?? tool.defaultColor
        let color = Binding<PDFInkColor?>(get: { paintDraft.color ?? ink }, set: {
            let next = $0 ?? fallback
            paintDraft.color = next == ink ? nil : next
        })
        let style = Binding<ViewerToolStyle>(get: {
            let pen = paintDraft.stroke ?? item.annotationStroke
            var value = ViewerToolStyle()
            value.width = pen?.width == 0 ? 2 : pen?.width ?? 2
            value.noStroke = pen?.hidden ?? false
            value.cloud = pen?.cloudIntensity != nil
            value.dash = pen?.dash ?? []
            value.hatch = pen?.hatch ?? PDFAnnotationHatch()
            value.intensity = pen?.cloudIntensity ?? 2
            value.opacity = paintDraft.opacity ?? item.annotationOpacity ?? 1
            value.filled = paintDraft.fillEnabled ?? (item.interiorColor != nil)
            value.fill = paintDraft.fillColor ?? item.interiorColor ?? .yellow
            value.fillOpacity = paintDraft.fillOpacity ?? item.interiorOpacity ?? 0.25
            value.tapered = paintDraft.tapered ?? item.taperedInk
            value.noteStyle = paintDraft.noteFont?.style ?? item.noteStyle ?? 0
            value.fontSize = paintDraft.noteFont?.size ?? item.noteSize ?? 12
            return value
        }, set: { value in
            if let original = item.annotationStroke {
                var pen = paintDraft.stroke ?? original
                pen.width = value.width
                pen.dash = value.dash
                pen.hatch = value.hatch
                pen.hidden = value.noStroke
                pen.cloudIntensity = value.cloud ? value.intensity : nil
                paintDraft.stroke = pen == original ? nil : pen
            }
            if tool == .ink { paintDraft.tapered = value.tapered == item.taperedInk ? nil : value.tapered }
            if tool == .note {
                let same = value.fontSize == (item.noteSize ?? 12) && value.noteStyle == (item.noteStyle ?? 0)
                paintDraft.noteFont = same ? nil : NoteFont(size: value.fontSize, style: value.noteStyle)
            }
            paintDraft.opacity = value.opacity == (item.annotationOpacity ?? 1) ? nil : value.opacity
            paintDraft.fillEnabled = value.filled == (item.interiorColor != nil) ? nil : value.filled
            paintDraft.fillColor = value.filled && value.fill != (item.interiorColor ?? .yellow) ? value.fill : nil
            paintDraft.fillOpacity = value.filled && value.fillOpacity != (item.interiorOpacity ?? 0.25) ? value.fillOpacity : nil
        })
        let selectedMarkup = Binding<PDFMarkupStyle?>(get: { markup }, set: { next in
            markupDraft = next == PDFMarkupStyle(rawValue: item.kind) ? nil : next
        })
        // Keep the original PDF object, discussion and geometry. Only switch
        // between shapes that share the same geometry representation.
        return ViewerToolProperties(tool: tool, choose: { next in
            guard next != tool, let original = item.annotationStroke else { return }
            var pen = paintDraft.stroke ?? original
            if original.boxShape != nil && (next == .square || next == .ellipse) {
                pen.boxShape = next == .ellipse ? .ellipse : .rectangle
            } else if item.kind == "Line" && next.isStraightLine {
                pen.start = next == .doubleArrow ? .closedArrow : .none
                pen.end = next == .line ? .none : .closedArrow
                if item.interiorColor == nil {
                    paintDraft.fillEnabled = next == .line ? nil : true
                    paintDraft.fillColor = next == .line ? nil : (paintDraft.color ?? ink)
                    paintDraft.fillOpacity = next == .line ? nil : (paintDraft.opacity ?? item.annotationOpacity ?? 1)
                }
            } else { return }
            paintDraft.stroke = pen == original ? nil : pen
        }, style: style, markup: selectedMarkup,
            color: color, tolerance: $eraseTolerance, close: finishProperties, editing: true,
            embedded: workspace == nil, openNote: {
                detailedNote = false
            }, canOpenNote: !paintDraft.changed && noteIcon == nil)
    }

    @ViewBuilder private func additionalProperties(_ item: PDFReadingAnnotation, selected: ViewerTool?) -> some View {
        if let opacity = item.annotationOpacity, selected == nil || selected == .select || selected == .note {
            let original = PDFMarkupStyle(rawValue: item.kind)
            let value = original.flatMap { markupDraft?.opacity(from: $0, alpha: opacity) } ?? opacity
            OpacitySlider(title: "Opacity", initial: value, draft: $paintDraft.opacity)
        }
        let endpoints = item.kind == "Line" || item.kind == "PolyLine"
        if let pen = item.annotationStroke {
            DisclosureGroup("Advanced Line Settings") {
                StrokeControls(initial: pen, endpoints: endpoints,
                               draft: $paintDraft.stroke)
            }
        }
        let pen = paintDraft.stroke ?? item.annotationStroke
        let fillableEnd = [pen?.start, pen?.end].contains {
            guard let end = $0 else { return false }
            return end != .none && end != .openArrow
        }
        if !["Square", "Circle", "Polygon"].contains(item.kind), item.interiorColor != nil || fillableEnd {
            let filled = item.interiorColor != nil
            Toggle("Fill", isOn: Binding(get: { paintDraft.fillEnabled ?? filled }, set: {
                paintDraft.fillEnabled = $0 == filled ? nil : $0
                if !$0 {
                    paintDraft.fillColor = nil
                    paintDraft.fillOpacity = nil
                }
            }))
            if paintDraft.fillEnabled ?? filled {
                AnnotationColorPicker(title: "Fill color", role: .interior, initial: item.interiorColor ?? .yellow,
                                      draft: $paintDraft.fillColor)
                OpacitySlider(title: "Fill opacity", initial: item.interiorOpacity ?? 0.25,
                              draft: $paintDraft.fillOpacity)
            }
        }
        if let icon = item.noteIcon { iconPicker(icon) }
        if let style = PDFMarkupStyle(rawValue: item.kind) {
            Picker("Markup style", selection: Binding(get: { markupDraft ?? style }, set: {
                markupDraft = $0 == style ? nil : $0
            })) {
                Text("Highlight").tag(PDFMarkupStyle.highlight)
                Text("Underline").tag(PDFMarkupStyle.underline)
                Text("Strikethrough").tag(PDFMarkupStyle.strikeOut)
                Text("Squiggly underline").tag(PDFMarkupStyle.squiggly)
                if style == .redact { Text("Pending redaction").tag(PDFMarkupStyle.redact) }
            }.pickerStyle(.menu)
        }
    }

    private var notePanel: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            if let (page, item) = model.active {
                if let selected = selectedTool(item) {
                    HStack {
                        Text((markupDraft ?? PDFMarkupStyle(rawValue: item.kind))?.toolTitle ?? selected.title).font(.headline)
                        Spacer()
                        Button("Close Properties", systemImage: "xmark", action: finishProperties)
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                } else {
                    Text(item.kind).font(.headline)
                }
                if !editingProperties, let review = item.review {
                    DisclosureGroup {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(item.reviewHistory.indices.reversed(), id: \.self) { index in
                                let record = item.reviewHistory[index]
                                VStack(alignment: .leading) {
                                    Text(record.state.label)
                                    if let author = record.author { Text(author) }
                                    if let date = record.date { Text(date, format: .dateTime.year().month().day().hour().minute()) }
                                }.font(.caption)
                            }
                        }
                    } label: { Label(review.state.label, systemImage: "clock.arrow.circlepath") }
                }
                if item.kind == "Link" {
                    ViewerLink(model: model, page: page, box: item.bounds, existing: item, close: closeNote, address: $linkAddress)
                } else if model.current?.editor == nil {
                    Text(item.field?.password == true ? "••••" : item.field?.value ?? item.contents ?? "")
                        .textSelection(.disabled)
                } else if let field = item.field {
                    Text(field.name)
                    let writable = model.current?.editor?.formInputs?.contains(field.name) ?? !field.readOnly
                    if let choice = field.choice, writable {
                        ViewerChoice(choice: choice, index: item.id) { action in
                            model.edit([.init(page: page, action: action)])
                            closeNote()
                        }
                    } else if let choice = field.choice {
                        Text(choice.labels.joined(separator: ", ")).textSelection(.enabled)
                    } else if field.type == "Tx", !field.password, writable {
                        TextEditor(text: $model.draft).frame(minHeight: 100)
                        Button("Update field") {
                            model.edit([.init(page: page, action: .setText(index: item.id, value: model.draft))])
                            closeNote()
                        }
                    } else if field.isRadioButton, !field.readOnly {
                        Button(field.isSelected ? "Deselect" : "Select") {
                            model.edit([.init(page: page, action: .setChecked(index: item.id, value: !field.isSelected))])
                            closeNote()
                        }.disabled(field.isSelected && !field.allowsDeselect)
                    } else if field.isCheckbox, !field.readOnly {
                        let checked = field.isSelected
                        Button(checked ? "Uncheck" : "Check") {
                            model.edit([.init(page: page, action: .setChecked(index: item.id, value: !checked))])
                            closeNote()
                        }
                    } else {
                        Text(field.password ? "••••" : field.value ?? "").textSelection(.enabled)
                    }
                } else if workspace == nil, replyDraft != nil {
                    Text(item.contents ?? "").lineLimit(3)
                    TextEditor(text: Binding(get: { replyDraft ?? "" }, set: { replyDraft = $0 }))
                        .frame(minHeight: 100)
                    HStack {
                        Button("Cancel") { replyDraft = nil }
                        Spacer()
                        Button("Add reply") {
                            model.edit([.init(page: page, action: .reply(index: item.id, text: replyDraft ?? "", author: ""))])
                            closeNote()
                        }.disabled((replyDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                   || (replyDraft ?? "").utf8.count > 32768)
                    }
                } else if item.supportsEditing, model.current?.canEditPages == true {
                    if let ink = item.annotationColor {
                        let selected = selectedTool(item)
                        if let selected {
                            selectedControls(item, tool: selected, ink: ink)
                        } else {
                            AnnotationColorPicker(title: "Annotation color", role: .annotation, initial: ink, draft: $paintDraft.color)
                            if workspace != nil { additionalProperties(item, selected: nil) }
                        }
                    }
                    if workspace == nil {
                        additionalProperties(item, selected: selectedTool(item))
                        DisclosureGroup("Review") {
                            Picker("Review status", selection: $reviewDraft) {
                                Text("No change").tag(nil as PDFReviewState?)
                                ForEach(PDFReviewState.allCases, id: \.self) { state in
                                    Text(state.label).tag(Optional(state))
                                }
                            }.pickerStyle(.menu)
                            if reviewDraft != nil {
                                TextField("Reviewer (optional)", text: $reviewer)
                                if reviewer.utf8.count > 512 { Text("Reviewer name is too long").foregroundStyle(.red) }
                            }
                        }
                        DisclosureGroup("Comment") {
                            TextEditor(text: $model.draft).frame(minHeight: 100)
                        }
                        let changed = paintDraft.changed || markupDraft != nil || noteIcon != nil || model.draft != (item.contents ?? "")
                        HStack {
                            Button("Delete", role: .destructive) {
                                model.edit([.init(page: page, action: .remove(index: item.id))])
                                closeNote()
                            }
                            Spacer()
                            Button("Reply") { replyDraft = "" }
                                .disabled(changed || reviewDraft != nil)
                            if let reviewDraft {
                                Button("Add Review") {
                                    let author = reviewer.trimmingCharacters(in: .whitespacesAndNewlines)
                                    model.edit([PDFEdit(page: page, action: .review(index: item.id,
                                        state: reviewDraft, author: author.isEmpty ? nil : author))])
                                }.disabled(changed || reviewer.utf8.count > 512)
                            }
                        }
                    }
                } else if !editingProperties {
                    Text(item.contents ?? "")
                }
            } else if let (page, box) = model.linkBox {
                ViewerLink(model: model, page: page, box: box, existing: nil, close: closeNote, address: $linkAddress)
            } else if let target = stampTarget, let revision = model.current, revision.id == target.revision,
                      revision.sizes.indices.contains(target.page - 1) {
                Text(target.signature ? "Type signature" : "Text stamp").font(.headline)
                TextField("Text", text: $model.draft)
                Button("Add") {
                    do {
                        let size = revision.sizes[target.page - 1]
                        let w = min(180, size.width * 0.45), h = min(48, size.height * 0.2)
                        let box = CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
                        let stamp = try PDFVectorStamp(name: target.signature ? "Signature" : "Custom", label: model.draft,
                            color: target.signature ? PDFInkColor(red: 0.07, green: 0.07, blue: 0.07) : .red)
                        model.edit([.init(page: target.page, action: .vectorStamp(in: box, stamp: stamp))])
                        choose(.move)
                        closeNote()
                    } catch {
                        closeNote()
                        model.error = String(describing: error)
                    }
                }.disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           model.draft.utf8.count > 1024)
            } else if let (page, box) = model.textBox, let revision = model.current,
                      revision.sizes.indices.contains(page - 1) {
                ViewerTextBox(model: model, page: page, box: box, size: revision.sizes[page - 1], close: closeNote,
                              style: styleBinding(tool == .callout ? .callout : .freeText), startsWithLeader: tool == .callout)
            }
            if model.active.map({ selectedTool($0.1) == nil }) ?? true {
                Button("Close") { finishProperties() }
            }
        }.padding().frame(minWidth: 280, idealWidth: 420, idealHeight: usesReviewPanel || editingProperties ? nil : (model.textBox == nil ? 260 : 460))
    }
}

private struct ViewerTextBox: View {
    let model: ViewerModel
    let page: Int
    let box: CGRect
    let size: CGSize
    let close: () -> Void
    @Binding var style: ViewerToolStyle
    let startsWithLeader: Bool
    @State private var callout = false
    @State private var dashed = false
    @State private var closed = false

    private var leader: [CGPoint] {
        let left = box.minX >= size.width - box.maxX
        let space = left ? box.minX : size.width - box.maxX
        guard space >= 24, box.minX >= 2, box.minY >= 2, box.maxX <= size.width - 2, box.maxY <= size.height - 2 else {
            return []
        }
        let x = left ? box.minX : box.maxX
        let dx = min(60, space - 6) * (left ? -1 : 1)
        let dy = min(30, abs(dx) / 2) * (box.midY < size.height / 2 ? 1 : -1)
        return [CGPoint(x: x + dx, y: min(max(6, box.midY + dy), size.height - 6)),
                CGPoint(x: x + dx / 2, y: box.midY), CGPoint(x: x, y: box.midY)]
    }

    var body: some View {
        @Bindable var model = model
        Text("Text box").font(.headline)
        TextEditor(text: $model.draft).frame(minHeight: 72)
        Stepper("Size \(style.fontSize) pt", value: $style.fontSize, in: 4...144)
        Picker("Rotation", selection: $style.rotation) {
            ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
        }.pickerStyle(.segmented)
        PDFViewer.AnnotationColorPicker(title: "Color", role: .text(.freeText), initial: ViewerTool.freeText.defaultColor, draft: $style.color)
        Toggle("Yellow background", isOn: $style.highlight)
        Toggle("Callout", isOn: $callout).disabled(leader.isEmpty)
            .onAppear { if startsWithLeader && !leader.isEmpty { callout = true } }
        if callout {
            HStack {
                Toggle("Dashed line", isOn: $dashed)
                Toggle("Filled arrow", isOn: $closed)
            }
        }
        Button("Add") {
            do {
                let ink = style.color ?? ViewerTool.freeText.defaultColor
                let textStyle = try PDFTextBoxStyle(size: CGFloat(style.fontSize), rotation: style.rotation, ink: .init(ink),
                    paper: style.highlight ? .init(.yellow, alpha: 0.35) : nil,
                    points: callout ? leader : [], ending: closed ? .closed : .open,
                    dash: callout && dashed ? [4, 3] : [])
                model.edit([.init(page: page, action: .styledText(in: box, text: model.draft, style: textStyle))])
                close()
            } catch {
                close()
                model.error = String(describing: error)
            }
        }.disabled(model.draft.isEmpty || model.draft.utf8.count > 8192)
    }
}

private struct ViewerChoice: View {
    let choice: PDFChoiceField
    let index: Int
    let apply: (PDFPageEdit) -> Void
    @State private var selected: Set<Int>
    @State private var custom: String
    @State private var useCustom: Bool

    init(choice: PDFChoiceField, index: Int, apply: @escaping (PDFPageEdit) -> Void) {
        self.choice = choice
        self.index = index
        self.apply = apply
        _selected = State(initialValue: Set(choice.indices))
        _custom = State(initialValue: choice.customText ?? "")
        _useCustom = State(initialValue: choice.customText != nil)
    }

    var body: some View {
        VStack(alignment: .leading) {
            if choice.isEditable {
                Toggle("Custom value", isOn: $useCustom)
                if useCustom { TextField("Value", text: $custom) }
            }
            if !useCustom {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(choice.options.indices, id: \.self) { i in
                            Button {
                                if selected.contains(i) { selected.remove(i) }
                                else if choice.allowsMultiple { selected.insert(i) }
                                else { selected = [i] }
                            } label: {
                                Label(choice.options[i].label, systemImage: selected.contains(i) ? "checkmark.circle.fill" : "circle")
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(minHeight: 90, maxHeight: 220)
            }
            Button("Update field") {
                apply(useCustom ? .setText(index: index, value: custom) : .setChoice(index: index, indices: selected.sorted()))
            }
        }
    }
}

extension PDFReviewState {
    var label: LocalizedStringKey {
        switch self {
        case .accepted: "Accepted"
        case .rejected: "Rejected"
        case .cancelled: "Cancelled"
        case .completed: "Completed"
        case .reset: "No status"
        }
    }
}

private struct ViewerSearchResult: View {
    let revision: ViewerRevision
    let match: PDFTextMatch
    let width: CGFloat?
    @State private var snippet = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: revision.numbering.title(match.start.page)).font(.caption.bold())
            Text(verbatim: snippet).lineLimit(3)
        }
        .task(id: match) {
            snippet = ""
            guard revision.reader.allowsCopying,
                  let page = try? await revision.reader.text(match.start.page, displayWidth: width),
                  !Task.isCancelled else { return }
            let bytes = page.text.utf8
            let start = max(0, match.start.offset - 64)
            let end = min(bytes.count, match.start.offset + 144)
            guard start < end else { return }
            let range = bytes.index(bytes.startIndex, offsetBy: start)..<bytes.index(bytes.startIndex, offsetBy: end)
            snippet = String(decoding: bytes[range], as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}").union(.whitespacesAndNewlines))
        }
    }
}

private struct ViewerOutline: View {
    let reader: PDFReadingDocument
    let page: Int
    let jump: (Int, CGPoint?) -> Void
    @State private var entries: [PDFOutlineEntry]?
    @State private var error: String?

    @ViewBuilder private func row(_ item: PDFOutlineEntry) -> some View {
        switch item.link {
        case .page(let number):
            Button {
                jump(number, item.destinationPoint)
            } label: {
                HStack {
                    Text(item.title)
                    Spacer()
                    Text(verbatim: String(number)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .web(let url):
            Link(item.title, destination: url)
        case nil:
            Text(item.title)
        }
    }

    var body: some View {
        VStack {
            Text("Contents").font(.headline)
            if let error {
                Text(error)
            } else if let entries {
                if entries.isEmpty {
                    Text("No table of contents")
                } else {
                    let selected = entries.last { entry in
                        if case .page(let number) = entry.link { return number <= page }
                        return false
                    }?.id
                    ScrollViewReader { scroll in
                        List(entries) { item in
                            row(item)
                                .padding(.leading, CGFloat(min(10, item.level)) * 10)
                                .listRowBackground(item.id == selected ? Color.accentColor.opacity(0.14) : nil)
                        }
                        .listStyle(.plain)
                        .onChange(of: selected, initial: true) { _, id in
                            if let id { scroll.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }.padding(.top, 8)
            .task {
                do { entries = try await reader.outline() }
                catch is CancellationError {} catch { self.error = String(describing: error) }
            }
    }
}

private struct ViewerObjectMove: View {
    let model: ViewerModel
    let editor: PDFEditingDocument
    let page: Int
    let dismiss: () -> Void
    @State private var items: [PDFPageObject]?
    @State private var selected = Set<Int>()
    @State private var filter = ""
    @State private var x = 0.0
    @State private var y = 0.0
    @State private var error: String?

    private func label(_ item: PDFPageObject) -> String {
        switch item.kind {
        case .image: return String(localized: "Image")
        case .form: return String(localized: "Group")
        case .text(let text): return text
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("Move objects on page \(page)").font(.headline)
            Text("Select text, images or whole groups. Offsets are in points from the current position.")
                .font(.callout).foregroundStyle(.secondary)
            if let items, !items.isEmpty {
                TextField("Filter objects", text: $filter)
                List(items.filter { filter.isEmpty || label($0).localizedCaseInsensitiveContains(filter) }) { item in
                    Button {
                        if !selected.insert(item.id).inserted { selected.remove(item.id) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(item.id) ? "checkmark.square.fill" : "square")
                            Text(verbatim: label(item)).lineLimit(2)
                            Spacer()
                            Text(verbatim: String(format: "(%.1f, %.1f)", item.bounds.minX, item.bounds.minY))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                HStack {
                    Text("Right")
                    TextField("Horizontal offset", value: $x, format: .number)
                    Text("Down")
                    TextField("Vertical offset", value: $y, format: .number)
                }.textFieldStyle(.roundedBorder)
                HStack {
                    Button("Clear selection") { selected.removeAll() }.disabled(selected.isEmpty)
                    Spacer()
                    Button("Move (\(selected.count))") {
                        let targets = items.filter { selected.contains($0.id) }
                        let delta = CGSize(width: x, height: y)
                        dismiss()
                        model.change(target: page) { editor, _ in try await editor.moveObjects(targets, by: delta) }
                    }.disabled(selected.isEmpty || (x == 0 && y == 0) || selected.count > 4096)
                }
            } else if let error {
                Text(error)
            } else if items != nil {
                Text("No movable objects on this page.")
            } else { ProgressView() }
            Button("Close") { dismiss() }
        }
        .padding().frame(minWidth: 300, idealWidth: 480, minHeight: 350, idealHeight: 540)
        .task {
            do { items = try await editor.pageObjects(page: page) }
            catch is CancellationError {} catch { self.error = String(describing: error) }
        }
    }
}

private struct ViewerImages: View {
    let model: ViewerModel
    let editor: PDFEditingDocument
    let page: Int
    let revision: UUID
    let size: CGSize
    let dismiss: () -> Void
    @State private var items: [PDFPageImage]?
    @State private var selected: PDFPageImage?
    @State private var x = 0.0
    @State private var y = 0.0
    @State private var scale = 1.0
    @State private var turns = 0
    @State private var importing = false
    @State private var replacing = false
    @State private var deleting = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("Page \(page) · Direct images") {
                if let error {
                    Text(error)
                } else if let items {
                    Button("Insert image…") { replacing = false; importing = true }
                    if items.isEmpty { Text("No editable images on this page.") }
                    ForEach(items) { item in
                        Button {
                            selected = item
                            x = 0; y = 0; scale = 1; turns = 0
                        } label: {
                            let b = item.bounds
                            HStack {
                                Text(verbatim: String(format: "#%d   %.1f × %.1f   (%.1f, %.1f)",
                                                      item.id + 1, b.width, b.height, b.minX, b.minY))
                                if selected?.id == item.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } else { ProgressView() }
            }
            if let selected {
                Section("Image \(selected.id + 1) · Offset in points") {
                    Stepper("Right \(x, specifier: "%.0f")", value: $x, in: -Double(size.width)...Double(size.width))
                    Stepper("Down \(y, specifier: "%.0f")", value: $y, in: -Double(size.height)...Double(size.height))
                    Stepper("Scale \(scale * 100, specifier: "%.0f")%", value: $scale, in: 0.05...5, step: 0.05)
                    Button("Rotate clockwise · \(turns * 90)°") { turns = (turns + 1) % 4 }
                    Button("Apply changes") { apply(selected, nil) }
                        .disabled(x == 0 && y == 0 && scale == 1 && turns == 0)
                    Button("Replace in frame…") { replacing = true; importing = true }
                    Button("Delete image", role: .destructive) { deleting = true }
                        .confirmationDialog("Remove this drawing? Previous content remains in the file.",
                                            isPresented: $deleting, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) {
                                dismiss()
                                model.change { editor, _ in try await editor.deletePageImage(selected) }
                            }
                        }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) { Button("Close") { dismiss() }.padding() }
        .frame(minWidth: 300, idealWidth: 480, minHeight: 360, idealHeight: 580)
        .task {
            do { items = try await editor.pageImages(page: page) }
            catch is CancellationError {} catch { self.error = String(describing: error) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: stampImageTypes) { result in
            do { apply(replacing ? selected : nil, try result.get()) }
            catch { self.error = String(describing: error) }
        }
    }

    private func apply(_ item: PDFPageImage?, _ url: URL?) {
        let offset = CGSize(width: x, height: y), scale = scale, turns = turns
        let page = page, size = size, revision = revision
        dismiss()
        model.change(target: page) { editor, id in
            guard revision == id else { throw PDFUnsupported("stale image") }
            let imported = try url.map { try ViewerModel.importImage($0, pageSize: size) }
            if let item {
                try await editor.updatePageImage(item, replacement: imported?.1, offset: offset,
                                                 scale: scale, clockwiseTurns: turns)
            } else if let (frame, image) = imported {
                try await editor.insertPageImage(image, page: page, in: frame, expected: id)
            }
        }
    }
}

private struct ViewerCorrections: View {
    let model: ViewerModel
    let editor: PDFEditingDocument
    let page: Int
    let dismiss: () -> Void
    @State private var items: [PDFBodyRun]?
    @State private var selected: PDFBodyRun?
    @State private var edits = [Int: String]()
    @State private var confirmDeletion = false
    @State private var filter = ""
    @State private var error: String?

    private func apply(_ runs: [PDFBodyRun]) {
        let changes = runs.compactMap { run -> (run: PDFBodyRun, text: String)? in
            guard let value = edits[run.id], value != run.text else { return nil }
            return (run, value)
        }
        dismiss()
        model.change(target: page) { editor, _ in try await editor.replaceBodyText(changes) }
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("Edit text on page \(page)").font(.headline)
            Text("Each run uses its original font. Longer text can shrink to half width. Clearing a run deletes it. Saved copies retain earlier content. Do not use for redaction.")
                .font(.callout).foregroundStyle(.secondary)
            if let error {
                Text(error)
            } else if let items {
                if items.isEmpty {
                    Text("No editable text runs on this page.")
                } else {
                    TextField("Find a text run", text: $filter)
                    List(items.filter { filter.isEmpty || $0.text.localizedCaseInsensitiveContains(filter) }) { item in
                        Button { selected = item } label: {
                            HStack {
                                if selected?.id == item.id { Image(systemName: "checkmark") }
                                if let change = edits[item.id] {
                                    Image(systemName: change.isEmpty ? "trash" : "pencil")
                                    Text(verbatim: change.isEmpty ? item.text : change).strikethrough(change.isEmpty)
                                } else { Text(verbatim: item.text) }
                                Spacer()
                                Text(verbatim: String(format: "(%.1f, %.1f)", item.bounds.minX, item.bounds.minY))
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    if let selected {
                        Text(verbatim: selected.text).lineLimit(3)
                        TextField("Replacement", text: Binding(
                            get: { edits[selected.id] ?? selected.text },
                            set: { edits[selected.id] = $0 == selected.text ? nil : $0 }
                        )).id(selected.id)
                        HStack {
                            Button("Delete run", role: .destructive) { edits[selected.id] = "" }
                            Button("Reset run") { edits[selected.id] = nil }.disabled(edits[selected.id] == nil)
                        }
                    }
                    Button("Apply edits (\(edits.count))") {
                        if edits.values.contains("") { confirmDeletion = true } else { apply(items) }
                    }.disabled(edits.isEmpty)
                        .confirmationDialog("Delete cleared text and apply all edits?", isPresented: $confirmDeletion,
                                            titleVisibility: .visible) {
                            Button("Apply edits", role: .destructive) { apply(items) }
                        }
                }
            } else {
                ProgressView()
            }
            Button("Close") { dismiss() }
        }.padding().frame(minWidth: 300, idealWidth: 480, minHeight: 350, idealHeight: 540)
            .task {
                do { items = try await editor.bodyRuns(page: page) }
                catch is CancellationError {} catch { self.error = String(describing: error) }
            }
    }
}
