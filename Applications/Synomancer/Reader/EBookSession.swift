import struct GraphicsCore.Rect2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Point2D
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookRenderer
import EBookStyles
import Metal
import Observation
import SwiftUI
import OSLog
#if os(macOS)
import AppKit
#endif

enum EBookTiming {
    private static let log = Logger(subsystem: "Synomancer", category: "EPUBTiming")

    static func record(_ phase: String, since start: ContinuousClock.Instant, section: Int = -1) {
        let elapsed = start.duration(to: .now).components
        let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        log.debug("\(phase, privacy: .public) section=\(section) ms=\(ms, format: .fixed(precision: 2))")
    }
}

extension CGSize {
    var bookSize: Size2D { .init(width: width, height: height) }
}

extension CGRect {
    var bookRect: Rect2D { .init(origin: .init(x: origin.x, y: origin.y), size: size.bookSize) }
}

extension Rect2D {
    var platformRect: CGRect { .init(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}

#if os(macOS)
import CryptoKit

// A prefix of linear spine entries. Replaying the original joins also restores
// the unfinished last spread when a later session resumes a partial index.
private actor EBookPageIndexCache {
    static let shared = EBookPageIndexCache()

    struct Key: Encodable, Sendable {
        let revision: String
        let generation: Int
        let width: Double
        let height: Double
        let appearance: LayoutAppearance
        let leftPage: Int?
        let sections: [Int]
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let version = 4
    }

    struct Entry: Codable, Sendable {
        struct Illustration: Codable, Sendable {
            let section: Int
            let leaf: Int
        }
        let pages: LayoutProgress.ChapterPages
        let illustration: Illustration?
        let continuation: Int?
    }

    private let directory = URL.cachesDirectory.appending(path: "EPUBPageIndex")
    private let limit = 16 * 1024 * 1024

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ key: Key) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let name = digest(Data(key.revision.utf8)) + "-" + digest(try encoder.encode(key))
        return directory.appending(path: name)
    }

    func load(_ key: Key) -> [Entry] {
        guard let url = try? file(key),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= limit, let data = try? Data(contentsOf: url), data.count > 32,
              data.prefix(32).elementsEqual(SHA256.hash(data: data.dropFirst(32))),
              let entries = try? PropertyListDecoder().decode([Entry].self, from: data.dropFirst(32)),
              entries.count <= key.sections.count, entries.allSatisfy({
                  $0.pages.pageEnds.count == $0.pages.pageLeaves.count &&
                  $0.pages.pageEnds.count == $0.pages.secondLeafStarts.count
              }) else { return [] }
        return entries
    }

    func save(_ entries: [Entry], for key: Key) {
        guard let url = try? file(key), let data = try? PropertyListEncoder().encode(entries),
              data.count + 32 <= limit else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try (Data(SHA256.hash(data: data)) + data).write(to: url, options: .atomic)
            let prefix = url.lastPathComponent.prefix(65)
            let siblings = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                .filter { $0 != url && $0.lastPathComponent.hasPrefix(prefix) }
                .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                .sorted { $0.1 > $1.1 }
            for (old, _) in siblings.dropFirst(3) { try? manager.removeItem(at: old) }
        } catch {
            // Local cache failures must never interrupt reading.
        }
    }
}
#endif

@MainActor
@Observable
final class EBookSession: ReaderReflowSession {
    fileprivate struct PanelStep: Equatable {
        let id: Int
        let route: Int
        let detailed: Bool
    }

    private struct Address: Equatable {
        var section: Int
        var offset = 0
        var point: ReaderPagePoint?
        var pointsToText = false
        var fixedViewportFallback: ReaderPagePoint?
        var region: CGRect?
        var panel: PanelStep?
        var spreadRegion: EBookSpreadRegion?
        var focusesSpreadRegion = true
    }

    private struct ConfirmedJump {
        let origin: Address?
        let destination: Address
    }

    private struct JumpOrigin {
        let address: Address
        let layout: EBookLayout
        let spread: EBookFixedSpread?
        let configuration: EBookLayout.Configuration
        let pageIndex: Int
        let zoomFocus: CGPoint?
        let continuousAtEnd: Bool
    }

    private enum TextDestination {
        case search(EBookChapter.SearchTarget)
        case citation(Range<Int>)

        var geometryTarget: EBookChapter.SearchTarget {
            switch self {
            case .search(let target): target
            case .citation(let range): .body(range)
            }
        }
    }

    private struct Entry {
        let item: ReaderReflowOutlineItem
        let target: EBookReference?
        let section: Int?
        var companionTarget: EBookReference?
        var panelLocator: EBookPanelLocator?
    }

    private struct IndexedPages {
        let firstPage: Int
        let chapter: ReaderEbookPosition.ChapterPages
        let illustrationHost: Address?
    }

    private enum PreviewPagination {
        case pending
        case available(ReaderEbookPosition.ChapterPages)
        case unavailable
    }

    private struct SelectionDrag {
        let id = UUID()
        let section: Int
        let initial: Range<Int>
        var focus: EBookSpineSelection.Point
        var pressedOffset: Int?
        var finished = false
        var previous: SavedSelection?
        var stationaryEdge: EBookSpineSelection.Point?

        var anchor: EBookSpineSelection.Point {
            if let stationaryEdge { return stationaryEdge }
            let lower = EBookSpineSelection.Point(section: section, offset: initial.lowerBound)
            return focus < lower ? .init(section: section, offset: initial.upperBound) : lower
        }
    }

    private struct SavedSelection {
        let location: ReaderLocation
        let source: EBookSpineSelection.Resolved?
        let bounds: EBookSpineSelection.Bounds
        let press: EBookSpineSelection.Point?
    }

    private struct VerifiedSpineMark {
        let location: ReaderLocation
        let ranges: [Int: Range<Int>]
    }

    let speechID = UUID()
    private(set) var readingCursor: SpeechReadingStream.Position?
    private var selectionReadingContinuation: SpeechReadingStream.Position?
    let textIndex = ReaderSearchSession()
    var toggleReadingControls: (() -> Void)?
    var acceptsPageArrows = true
    enum TurnSource { case edgeTap, keyboard }
    @ObservationIgnored var animatePageTurn: ((Bool, TurnSource) -> Bool)?
    private(set) var outline: [ReaderReflowOutlineItem] = []
    private(set) var pages: [ReaderReflowOutlineItem] = []
    private(set) var progress: ReaderReflowProgress?
    private(set) var layout: EBookLayout?
    private(set) var fixedSpread: EBookFixedSpread?
    private(set) var pageIndex = 0
    private(set) var continuousLayouts: [EBookLayout] = []
    private(set) var continuousWritingMode: EBookWritingMode?
    var continuousLastPage: EBookContinuousPageID? {
        guard let last = continuousLayouts.last, last.chapter.spineIndex == continuousSpine?.linear.last,
              let page = last.pages.indices.last else { return nil }
        return .init(section: last.chapter.spineIndex, page: page)
    }
    private var continuousAtEnd = false
    @ObservationIgnored private var continuousScrollActive = false
    @ObservationIgnored private var continuousVisibleSections: Set<Int> = []
    @ObservationIgnored private var continuousSpine: EBookContinuousSpine?
    @ObservationIgnored private var usesFixedPageNumbers = false
    @ObservationIgnored private var continuousConfiguration: EBookLayout.Configuration?
    @ObservationIgnored private var continuousCache: [Int: EBookLayout] = [:]
    @ObservationIgnored private var continuousLoads: [Int: Task<Void, Never>] = [:]
    private let paginationWork = PaginationWork()
    #if READER_LIBRARY_TESTS
    var paginationCounts: [Int: Int] { paginationWork.counts }
    #endif
    @ObservationIgnored private var openingTask: Task<Void, Never>?
    @ObservationIgnored private var openingID = UUID()
    @ObservationIgnored private var upcoming: (section: Int, source: ObjectIdentifier, via: ObjectIdentifier?, task: Task<Void, Never>)?
    @ObservationIgnored private var recentPageLayouts: [EBookLayout] = []
    private(set) var fixed = false
    private(set) var ready = false

    // A cover is a presentation before the first linear item, never a spine
    // entry. Saved offsets, page numbers and annotation anchors stay canonical.
    private(set) var virtualCover: CGImage?
    private(set) var showingVirtualCover = false
    private var coverFile: URL?
    private var opensAtPhysicalStart = false
    @ObservationIgnored private var virtualCoverTask: Task<Void, Never>?

    private var atCoverBoundary: Bool {
        virtualCover != nil && !isReadingPanels && pageIndex == 0
            && address?.section == continuousSpine?.linear.first
    }

    @concurrent
    private static func needsCover(_ first: EBookChapter, in package: any ReaderReflowPublication,
                                   file: URL) async -> Bool {
        let images = first.elements.compactMap(\.image)
        if let epub = package as? EPUBPackage {
            let covers = Set(epub.coverReferences.map(\.path))
            guard !covers.isEmpty, !covers.contains(first.reference.path),
                  !images.contains(where: { covers.contains($0.path) }) else { return false }
        } else if let image = images.first,
                  let embedded = try? package.data(for: image, limit: 16 * 1024 * 1024),
                  let cover = try? KindleFile(file: file).source.coverPreview(using: { $0 }),
                  embedded == cover {
            return false
        }
        // Some publishers include a separately resized or wrapped frontispiece.
        return first.imagePage == nil && first.standaloneIllustration == nil
            && !(first.text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !images.isEmpty)
    }

    private func prepareCover(for first: EBookChapter, present: Bool) {
        guard let file = coverFile, let package, let book,
              first.spineIndex == continuousSpine?.linear.first else { return }
        coverFile = nil
        virtualCoverTask = Task { [weak self, library, readingLease] in
            defer { withExtendedLifetime(readingLease) {} }
            guard await Self.needsCover(first, in: package, file: file), !Task.isCancelled,
                  let image = try? await library.coverImage(for: book, tier: .opening),
                  !Task.isCancelled, let self else { return }
            self.virtualCover = image
            self.showingVirtualCover = present
        }
    }
    private(set) var marks: [ReaderTextMark] = []
    private(set) var hasLoadedMarks = false
    private var highlights: [EBookLayout.Highlight] = []
    // Keep only display geometry while persistence and cross-chapter verification run.
    private struct PendingHighlight {
        let mark: ReaderTextMark
        let ranges: [Int: Range<Int>]
        var written = false
    }
    private var pendingHighlights: [String: PendingHighlight] = [:]
    private var citedRanges: [Int: Range<Int>] = [:]
    private(set) var selectedLocation: ReaderLocation? {
        didSet { menuWordID = nil }
    }
    private(set) var menuWordID: UUID?
    private(set) var selection: Range<Int>?
    private(set) var rubySearchMatch: EBookChapter.RubySearchMatch?
    private(set) var error: String?
    let appearanceStore: ReaderWebAppearanceStore
    private(set) var positionError: String?
    private(set) var speechError: String?
    private(set) var markError: String?
    private(set) var searchNavigationError: String?
    private(set) var presentation = UUID()
    private(set) var pageTurnRight: Bool?
    let matches: [ReaderReflowSearchItem] = []
    var searching: Bool { searchNavigation != nil }

    private let library: ReaderLibrary
    private let readingLease: ReaderReadingLease?
    let readOnly: Bool
    var opensExternalFile: Bool { library.opensExternalFile }
    private var package: (any ReaderReflowPublication)?
    @ObservationIgnored private var chapterLoader: EBookChapterLoader?
    private var book: ReaderBook?
    private var revision = ""
    private var chapter: EBookChapter?
    private var address: Address?
    private var viewport = CGSize.zero
    private var showsAISidebar = false
    #if os(macOS)
    @ObservationIgnored private weak var readingWindow: NSWindow?
    @ObservationIgnored private var fitsHalfBuiltInScreen = false
    #endif
    private var openingSection: Int?
    private var appearance = ReaderWebAppearance()
    let requiresMetal = true
    private var usesEPUBSettings = false
    private var fixedMagnification: CGFloat = 1
    private var zoomFocus: CGPoint?
    private var companionChapter: EBookChapter?
    private var exactOpeningPosition = false
    private var destinations: [String: EBookReference] = [:]
    private var spineByPath: [String: [Int]] = [:]
    private var spineByID: [String: [Int]] = [:]
    private var spineByPackageSteps: [[Int]: Int] = [:]
    private var sectionByChapterPath: [[String]: Int] = [:]
    private var chapterPathBySection: [Int: String] = [:]
    private var contentsEntries: [Entry] = []
    private var regionsEntries: [Entry] = []
    private var panelRouteRanges: [Range<Int>] = []
    private var overviewPanelIDs: Set<Int> = []
    private var detailedPanelIDs: Set<Int> = []
    private var fixedIndexAnchorPaths: [Int: Set<[Int]>] = [:]
    private var chapterSections: [Int] = []
    private var sectionTitleEntries: [Int: [(reference: EBookReference, title: String, id: Int)]] = [:]
    private var precedingSectionTitles: [Int: String] = [:]
    private var indexedPages: [Int: IndexedPages] = [:]
    private var previewPagination: (section: Int, result: PreviewPagination)?
    private var countingPages = false
    private var chapterPageStarts: [Int] = []
    private var pageEntries: [Entry] = []
    private var history = ReaderEbookHistory<Address>()
    private var navigationID = UUID()
    private var sessionID = UUID()
    private var markReloadID = UUID()
    @ObservationIgnored private var styleWrites: Task<Void, Never>?
    @ObservationIgnored private var styleRevision = UUID()
    private var selectionDrag: SelectionDrag? {
        didSet {
            // Page views observe the gesture boundary, not every change of focus.
            if (oldValue == nil) != (selectionDrag == nil) {
                draggingSpineSelection = selectionDrag != nil
                #if os(macOS)
                deferBackgroundPagination()
                #endif
            }
        }
    }
    private var selectionTurning = false
    private var selectedSpine: EBookSpineSelection.Resolved?
    private var selectionPress: EBookSpineSelection.Point?
    private var verifiedSpineMarks: [String: VerifiedSpineMark] = [:]
    private var updateLocation: ((ReaderLocation, Bool, Bool) -> Void)?
    private var didRestorePosition: (() -> Void)?
    private var openExternal: ((URL) -> Void)?
    // Non-nil only while a relative turn is crossing a chapter. Absolute
    // navigation still supersedes the entire sequence.
    @ObservationIgnored private var pendingTurns: ArraySlice<(forward: Bool, right: Bool?)>?
    @ObservationIgnored private var navigationTask: Task<Void, Never>?
    private var searchNavigation: UUID?
    @ObservationIgnored private var pendingJumpOrigin: JumpOrigin?
    @ObservationIgnored private var restorationID = UUID()
    @ObservationIgnored private var pendingRestoration:
        (address: Address, opening: Bool, text: TextDestination?, finish: (Bool) -> Void)?
    @ObservationIgnored private var pageExposure: (presentation: UUID, visible: CGRect, tableOffset: CGFloat?)?
    @ObservationIgnored private var fixedPanViewport: (presentation: UUID, visible: CGRect)?
    struct NarrationPage {
        let layout: EBookLayout
        let index: Int
    }
    @ObservationIgnored private var narrationViewport: (presentation: UUID, pages: [NarrationPage])?
    @ObservationIgnored private var companionTask: Task<Void, Never>?
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var progressPagination: (id: UUID, configuration: EBookLayout.Configuration,
                                                          task: Task<Void, Never>)?
    @ObservationIgnored private var preparingPreviewPages: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var spreadPlansCache: (viewport: CGSize, columns: ReaderWebAppearance.Columns,
                                                        plans: [Int: EBookSpread])?
    @ObservationIgnored private var imageProbe: (section: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var illustrationPrefetch: Task<Void, Never>?
    @ObservationIgnored private var coverProbe: Task<Void, Never>?

    @ObservationIgnored private var openingRenderer: Task<EBookMetalPageRenderer?, Never>?

    func prepareFirstFrame(in window: EBookMetalSurface) async throws {
        guard let work = openingRenderer else { return }
        let id = sessionID
        let prepared = await work.value
        try Task.checkCancellation()
        guard sessionID == id else { throw CancellationError() }
        guard openingRenderer == work else { return }
        openingRenderer = nil
        if let prepared { window.adoptIfIdle(prepared) }
    }

    private let metalAvailable: () -> Bool

    init(library: ReaderLibrary, readingLease: ReaderReadingLease?, readOnly: Bool = false,
         metalAvailable: @escaping () -> Bool = { MTLCreateSystemDefaultDevice() != nil }) {
        self.metalAvailable = metalAvailable
        self.library = library
        self.appearanceStore = ReaderWebAppearanceStore(library: library)
        self.readingLease = readingLease
        self.readOnly = readOnly
    }

    static func canOpenNative(file: URL, format: ReaderFormat) async -> Bool {
        guard format != .pdf else { return false }
        return (try? await validateNative(file: file, format: format)) != nil
    }

    @concurrent
    static func validateNative(file: URL, format: ReaderFormat) async throws {
        do {
            switch format {
            case .epub:
                let book = try EPUBPackage(file: file)
                for (index, item) in book.spine.enumerated() where book.isFixedLayout(item) {
                    if let mime = book.contentResource(for: item)?.mediaType, mime.hasPrefix("image/"), mime != "image/svg+xml" {
                        continue
                    }
                    try validateFixedChapter(at: index, in: book)
                }
            case .mobi, .azw3:
                let original = try KindleFile(file: file)
                if original.isFixedLayout {
                    let book = try EPUBPackage.openKindle(original)
                    for index in book.spine.indices { try validateFixedChapter(at: index, in: book) }
                }
            case .pdf:
                break
            }
            try Task.checkCancellation()
        } catch let error as EPUBError {
            switch error {
            case .protectedBook: throw ReaderFailure.protectedBook
            case .resourceLimit: throw ReaderFailure.publicationResourceLimit
            case .invalidArchive, .invalidPackage: throw ReaderFailure.invalidFormat
            }
        }
    }

    nonisolated private static func validateFixedChapter(at index: Int, in book: any ReaderReflowPublication) throws {
        try Task.checkCancellation()
        let chapter = try book.chapter(at: index)
        let legacy = book as? MOBI6Publication
        if legacy != nil, !book.spine[index].isLinear, chapter.fixedPageSize == nil, chapter.viewport == nil,
           chapter.text.length == 0, !chapter.elements.contains(where: { $0.image != nil || $0.name == "svg" }) {
            // Keep delimiter-only sections for filepos without requiring artwork dimensions.
            return
        }
        guard EBookLayout.supportsFixedMarkup(chapter, in: book) else {
            let page = index - (legacy?.fixedPageSections.lowerBound ?? 0) + 1
            throw ReaderFailure.unsupportedFixedLayout(page: max(1, page))
        }
    }

    var canGoBack: Bool { history.canMove(.back) }
    var canGoForward: Bool { history.canMove(.forward) }
    var previousEbookPage: Int? { history.back.last.flatMap(ebookPage) }
    var nextEbookPage: Int? { history.forward.last.flatMap(ebookPage) }
    var readingOffset: Int? { address?.offset }
    var isReadingPanels: Bool { address?.panel != nil }
    var canGoToPreviousPage: Bool {
        if showingVirtualCover { return false }
        if atCoverBoundary { return true }
        if isReadingPanels { return canTurnPanel(forward: false) }
        return pageIndex > 0 || neighbor(forward: false) != nil
    }
    var canGoToNextPage: Bool {
        if showingVirtualCover { return true }
        if isReadingPanels { return canTurnPanel(forward: true) }
        return pageIndex + 1 < (layout?.pages.count ?? 0) || neighbor(forward: true) != nil
    }
    var fixedPagePoint: ReaderPagePoint? {
        guard let address, fixed else { return nil }
        return address.point ?? layout?.fixedTextPoint(for: address.offset, onPage: pageIndex)
            ?? (address.pointsToText ? nil : ReaderPagePoint(x: 0.5, y: 0.5))
    }
    var curlsReaderWindow: Bool { usesEPUBSettings }
    var curlsPages: Bool { appearance.pageTurnEffect != .instant }
    var supportsFixedSpreads: Bool { package?.supportsFixedSpreads == true }
    var supportsSpineSelection: Bool { package != nil && !fixed }
    private(set) var draggingSpineSelection = false
    private var hasTextSelection: Bool { selection != nil || selectedLocation != nil }
    var hasCompletedSelection: Bool { selectedLocation != nil && selectionDrag == nil && !selectionTurning }
    var selectionBounds: EBookSpineSelection.Bounds? {
        if let drag = selectionDrag { return .init(drag.anchor, drag.focus) }
        if let selectedSpine { return selectedSpine.bounds }
        guard selectedLocation != nil, let chapter, let selection else { return nil }
        return .init(.init(section: chapter.spineIndex, offset: selection.lowerBound),
                     .init(section: chapter.spineIndex, offset: selection.upperBound))
    }

    var movingSelectionEdge: EBookSpineSelection.Edge? {
        guard let drag = selectionDrag, drag.stationaryEdge != nil else { return nil }
        return drag.focus < drag.anchor ? .start : .end
    }

    var selectedDictionaryWord: String? {
        guard hasCompletedSelection, let bounds = selectionBounds, bounds.start.section == bounds.end.section else { return nil }
        let section = bounds.start.section
        let selectedLayout = [layout, visibleContinuation?.layout, fixedSpread?.layouts[section]].compactMap { $0 }
            .first { $0.chapter.spineIndex == section } ?? continuousLayouts.first { $0.chapter.spineIndex == section }
        guard let chapter = selectedLayout?.chapter, let word = chapter.word(at: bounds.start.offset),
              word == bounds.start.offset..<bounds.end.offset, word.count <= 128 else { return nil }
        return (chapter.text.string as NSString).substring(with: NSRange(word))
    }
    private func updateHighlights() {
        highlights = chapter.map { highlights(in: $0) } ?? []
    }

    func displayedHighlights(in page: EBookLayout) -> [EBookLayout.Highlight] {
        var saved = page === layout ? highlights : highlights(in: page.chapter)
        if !pendingHighlights.isEmpty {
            for pending in pendingHighlights.values {
                guard let range = pending.ranges[page.chapter.spineIndex] else { continue }
                let mark = pending.mark
                saved.append(.init(markID: mark.id, range: range, color: mark.color, style: mark.style))
            }
            // Use the same overlap order before and after the database snapshot arrives.
            saved.sort { ($0.markID ?? "") < ($1.markID ?? "") }
        }
        guard let range = citedRanges[page.chapter.spineIndex] else { return saved }
        return saved + [.init(markID: nil, range: range, color: .yellow)]
    }

    private func highlights(in chapter: EBookChapter) -> [EBookLayout.Highlight] {
        marks.compactMap { mark in
            if mark.location.epubRangeEnd != nil {
                guard let range = verifiedSpineMarks[mark.id]?.ranges[chapter.spineIndex] else { return nil }
                return .init(markID: mark.id, range: range, color: mark.color, style: mark.style)
            }
            guard section(for: mark.location) == chapter.spineIndex,
                  let range = EBookAnchor.resolve(mark.location, in: chapter, revision: revision),
                  !range.isEmpty else { return nil }
            return .init(markID: mark.id, range: range, color: mark.color, style: mark.style)
        }
    }

    func readingSurface(acceptsArrows: Bool) -> some View {
        EBookReadingSurface(session: self, acceptsArrows: acceptsArrows, pageMode: appearance.flow == .paginated)
    }

    func open(file: URL, book: ReaderBook, edition: ReaderDerivedEPUB?, initialPosition: ReaderLocation?, appearance: ReaderWebAppearance,
              location: @escaping (ReaderLocation, Bool, Bool) -> Void, restored: (() -> Void)?,
              external: @escaping (URL) -> Void) async {
        await open(file: file, book: book, edition: edition, initialPosition: initialPosition, appearance: appearance,
                   includesCover: false, location: location, restored: restored, external: external)
    }

    func open(file: URL, book: ReaderBook, edition: ReaderDerivedEPUB?, initialPosition: ReaderLocation?, appearance: ReaderWebAppearance,
              includesCover: Bool, location: @escaping (ReaderLocation, Bool, Bool) -> Void, restored: (() -> Void)?,
              external: @escaping (URL) -> Void) async {
        guard self.book == nil else { return }
        self.book = book
        let id = sessionID
        revision = edition?.file.fingerprint ?? book.id
        usesEPUBSettings = edition != nil || book.format == .epub
        self.appearance = (usesEPUBSettings ? appearance.resolvedForEPUB() : appearance).layoutSettings
        if !metalAvailable() {
            error = String(localized: "Opening this book requires a Metal device.")
            return
        }
        // Font discovery is process-wide, the Metal queue is per reader.
        Task.detached(priority: .userInitiated) {
            let start = ContinuousClock.now
            EBookLayout.prepareSystemFonts()
            EBookTiming.record("open.fonts", since: start)
        }
        openingRenderer = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil }
            let start = ContinuousClock.now
            defer { EBookTiming.record("open.metal", since: start) }
            return try? EBookMetalPageRenderer.preparedForOpening()
        }
        defer {
            if sessionID == id, error != nil || Task.isCancelled {
                openingRenderer?.cancel()
                openingRenderer = nil
            }
        }
        updateLocation = location
        didRestorePosition = restored
        openExternal = external
        do {
            let format = edition == nil ? book.format : .epub
            let started = ContinuousClock.now
            let (package, navigation) = try await Self.readPackage(file, format: format)
            EBookTiming.record("open.package", since: started)
            let lookup = ContinuousClock.now
            try Task.checkCancellation()
            guard id == sessionID else { return }
            self.package = package
            let loader = EBookChapterLoader { [readingLease] index in
                try await Self.readChapter(index, package, lease: readingLease)
            }
            chapterLoader = loader
            let linear = package.spine.indices.filter { package.spine[$0].isLinear }
            continuousSpine = .init(linear: linear)
            if let epub = package as? EPUBPackage {
                usesFixedPageNumbers = !linear.isEmpty && linear.allSatisfy { epub.isFixedPage(epub.spine[$0]) }
            } else {
                usesFixedPageNumbers = !linear.isEmpty && package.layout == "pre-paginated"
            }
            for index in package.spine.indices {
                let item = package.spine[index]
                spineByID[item.resource.id, default: []].append(index)
                spineByPackageSteps[item.cfiSteps.map(\.index)] = index
                let paths = Set([item.resource.reference?.path, package.contentResource(for: item)?.reference?.path].compactMap { $0 })
                for path in paths { spineByPath[path, default: []].append(index) }
            }
            installNavigation(navigation)
            if format == .epub {
                // A chapter can span several spine items, or share one with other chapters.
                let listed = linear.filter { sectionTitleEntries[$0] != nil }
                chapterSections = listed.isEmpty ? linear : listed
                if let first = linear.first, first != chapterSections.first { chapterSections.insert(first, at: 0) }
            }
            let position = initialPosition ?? book.location
            let mappedChapter: EBookChapter?
            if let index = position.flatMap({ section(for: $0) }) {
                mappedChapter = try await loader.chapter(at: index)
            } else {
                mappedChapter = nil
            }
            try Task.checkCancellation()
            guard id == sessionID else { return }
            let exact = position.flatMap { saved in mappedChapter.flatMap { resolved(saved, in: $0) } }
            let restoredPanel: (address: Address, companion: EBookChapter?)? = if exact != nil, let position, let mappedChapter {
                try await resolveSavedPanel(position, in: mappedChapter)
            } else { nil }
            try Task.checkCancellation()
            guard id == sessionID else { return }
            let chapter: EBookChapter
            let opening: Address
            if let exact, let mappedChapter {
                chapter = mappedChapter
                opening = restoredPanel?.address ?? exact
            } else {
                let source = approximateReadingSource(position, in: mappedChapter, sectionCount: package.spine.count)
                    ?? .init(section: mappedChapter?.spineIndex ?? continuousSpine?.linear.first ?? 0, fractionInSection: 0)
                if let mappedChapter, source.section == mappedChapter.spineIndex { chapter = mappedChapter }
                else { chapter = try await loader.chapter(at: source.section) }
                let offset = chapter.isFixedPage ? 0 : source.textOffset(in: chapter.text.string)
                opening = Address(section: source.section, offset: offset)
            }
            try Task.checkCancellation()
            guard id == sessionID else { return }
            if let restoredPanel {
                companionChapter = restoredPanel.companion
            } else if let plan = spreadPlan(for: chapter, region: opening.region, panelID: opening.panel?.id),
                      let partner = plan.sections.first(where: { $0 != opening.section }) {
                let loaded = try? await loader.chapter(at: partner)
                try Task.checkCancellation()
                guard id == sessionID else { return }
                companionChapter = loaded
            }
            try Task.checkCancellation()
            guard id == sessionID else { return }
            if includesCover, !readOnly, edition == nil {
                opensAtPhysicalStart = position == nil
                coverFile = file
                prepareCover(for: chapter, present: position == nil)
                if position == nil {
                    await virtualCoverTask?.value
                    try Task.checkCancellation()
                    guard id == sessionID else { return }
                }
            }
            // An explicit opening starts its own spread. An EPUB resuming its stored
            // position can keep the spread it shared with the previous chapter.
            if package is any ChapterFlowPublication, !chapter.isFixedPage, opening.section > 0,
               initialPosition != nil || !usesEPUBSettings {
                openingSection = opening.section
            }
            address = opening
            exactOpeningPosition = exact != nil
            self.chapter = chapter
            EBookTiming.record("open.restore", since: lookup, section: chapter.spineIndex)
            rebuild(openingBook: true)
            while id == sessionID, let pending = openingTask { await pending.value }
            guard id == sessionID, !Task.isCancelled else { return }
            if ready { EBookTiming.record("open.ready", since: started, section: chapter.spineIndex) }
            if !readOnly {
                if edition == nil, book.coverPreview == nil, let epub = package as? EPUBPackage, !epub.coverReferences.isEmpty {
                    recoverCover(in: epub, for: book.generation)
                }
                openIndex(package, book: book, format: format)
                await reloadMarks()
            }
        } catch {
            if !Task.isCancelled, id == sessionID { self.error = error.localizedDescription }
        }
    }

    private func recoverCover(in publication: EPUBPackage, for scope: ReaderBookGeneration) {
        coverProbe = Task(priority: .utility) { [library, readingLease] in
            defer { withExtendedLifetime(readingLease) {} }
            guard let preview = await EPUBImport.coverPreview(in: publication), !Task.isCancelled,
                  (try? await library.saveMissingEPUBCover(preview, for: scope)) == true else { return }
            guard !library.opensExternalFile else { return }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: ReaderShelfChange(scope: scope, field: .cover))
            ReaderCloudController.shared.requestSync()
        }
    }

    #if os(macOS)
    func attachReadingWindow(_ window: NSWindow) {
        readingWindow = window
        refreshReadingWindowPageMode()
    }

    func refreshReadingWindowPageMode(for resizedWindow: NSWindow? = nil) {
        if let resizedWindow, readingWindow !== resizedWindow { return }
        let fits = readingWindowFitsHalfBuiltInScreen
        guard fits != fitsHalfBuiltInScreen else { return }
        let wasSingle = macEPUBAutomaticUsesSinglePage
        fitsHalfBuiltInScreen = fits
        guard package is EPUBPackage, appearance.columns == .automatic,
              macEPUBAutomaticUsesSinglePage != wasSingle else { return }
        retainVisibleFixedPanFocus()
        zoomFocus = nil
        rebuild()
    }

    private var macEPUBAutomaticUsesSinglePage: Bool {
        ReaderMacWindowSlot.epubAutomaticUsesSinglePage(viewportWidth: viewport.width,
                                                        fitsHalfBuiltInScreen: fitsHalfBuiltInScreen)
    }

    private var readingWindowFitsHalfBuiltInScreen: Bool {
        guard let readingWindow else { return false }
        return ReaderMacWindowSlot.epubWindowFitsHalfBuiltInScreen(windowWidth: readingWindow.frame.width,
            availableWidth: ReaderMacWindowSlot.builtInScreen?.visibleFrame.width)
    }
    #endif

    func setViewport(_ size: CGSize, showsAI: Bool = false) {
        let rounded = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))
        guard rounded.width >= 1, rounded.height >= 1, viewport != rounded || showsAISidebar != showsAI else { return }
        #if os(macOS)
        fitsHalfBuiltInScreen = readingWindowFitsHalfBuiltInScreen
        #endif
        retainVisibleFixedPanFocus()
        viewport = rounded
        showsAISidebar = showsAI
        zoomFocus = nil
        rebuild()
    }

    private func rebuild(openingBook: Bool = false) {
        guard let package, let chapter = readingChapter, let address, viewport.width > 0, viewport.height > 0 else { return }
        companionTask?.cancel()
        if let openingTask {
            openingTask.cancel()
            if !ready { paginationWork.cancel() }
            self.openingTask = nil
        }
        #if os(macOS)
        var reflow = false
        if ready, usesEPUBSettings, appearance.flow == .paginated, !chapter.isFixedPage,
           layout?.configuration != layoutConfiguration {
            deferBackgroundPagination()
            reflow = address.region == nil && address.panel == nil && address.spreadRegion == nil
            if progressPagination?.configuration != progressConfiguration {
                resetProgressPagination()
                upcoming?.task.cancel()
                upcoming = nil
                paginationWork.cancel()
            }
        }
        #else
        let reflow = false
        #endif
        if !ready || reflow, appearance.flow == .paginated, !chapter.isFixedPage,
           address.region == nil, address.panel == nil, address.spreadRegion == nil {
            let settings = layoutConfiguration
            let token = UUID()
            openingID = token
            openingTask = Task { [weak self, paginationWork, readingLease] in
                defer { if self?.openingID == token { self?.openingTask = nil } }
                do {
                    #if os(macOS)
                    // Coalesce live resize callbacks. Keep the current spread visible until its replacement is ready.
                    if reflow && self?.readingWindow?.inLiveResize == true {
                        try await Task.sleep(for: .milliseconds(70))
                    }
                    #endif
                    let start = ContinuousClock.now
                    let prepared = try await paginationWork.load(chapter.spineIndex, chapter: chapter,
                        in: package, settings: settings, lease: readingLease)
                    guard !Task.isCancelled, let self, openingID == token, ready == reflow,
                          layoutConfiguration == settings else { return }
                    // A turn during a resize may have advanced the logical address.
                    guard let current = self.address, current.section == address.section else { return }
                    EBookTiming.record("open.pagination", since: start, section: chapter.spineIndex)
                    finishRebuild(prepared, spread: nil, at: reflow ? current : address, openingBook: openingBook)
                } catch {
                    guard !Task.isCancelled, let self, openingID == token else { return }
                    cancelPositionRestoration()
                    self.error = error.localizedDescription
                }
            }
            return
        }
        do {
            let plan = spreadPlan(for: chapter, region: address.region, panelID: address.panel?.id)
            let (next, spread) = try layout(for: chapter, package: package, plan: plan,
                                            region: address.region, panelID: address.panel?.id,
                                            spreadRegion: address.spreadRegion, focusSpread: address.focusesSpreadRegion)
            finishRebuild(next, spread: spread, at: address, openingBook: openingBook, plan: plan)
        } catch {
            cancelPositionRestoration()
            self.error = error.localizedDescription
        }
    }

    private func finishRebuild(_ next: EBookLayout, spread: EBookFixedSpread?, at address: Address,
                               openingBook: Bool, plan: EBookSpread? = nil) {
        let opens = !ready
        let address = presentationAddress(address, in: next)
        install(next, spread: spread, at: address)
        if opens {
            ready = true
            if exactOpeningPosition, let restored = didRestorePosition {
                pendingRestoration = (address, true, nil, { visible in if visible { restored() } })
            }
            exactOpeningPosition = false
            didRestorePosition = nil
            // open() awaits marks itself unless the viewport arrives later.
            if !openingBook, !readOnly { Task { await reloadMarks() } }
        }
        publish(reading: false, notifyingLocation: pendingJumpOrigin == nil)
        if spread == nil { loadCompanionIfNeeded(plan, for: address.section) }
    }

    func deactivate() {
        pageExposure = nil
        fixedPanViewport = nil
        narrationViewport = nil
        cancelNavigation(preservingRestoration: pendingRestoration?.opening == true)
        restorePendingJumpOrigin()
        citedRanges.removeAll()
        clearSelection()
    }

    func stop() {
        virtualCoverTask?.cancel()
        virtualCoverTask = nil
        virtualCover = nil
        coverFile = nil
        showingVirtualCover = false
        openingRenderer?.cancel()
        openingRenderer = nil
        openingTask?.cancel()
        openingTask = nil
        paginationWork.cancel()
        stopReading()
        cancelNavigation()
        upcoming?.task.cancel()
        upcoming = nil
        chapterLoader?.close()
        chapterLoader = nil
        textIndex.stop()
        sessionID = UUID()
        readingCursor = nil
        selectionReadingContinuation = nil
        companionTask?.cancel()
        companionTask = nil
        imageProbe?.task.cancel()
        imageProbe = nil
        illustrationPrefetch?.cancel()
        illustrationPrefetch = nil
        coverProbe?.cancel()
        coverProbe = nil
        companionChapter = nil
        clearContinuousLayouts()
        recentPageLayouts.removeAll()
        continuousSpine = nil
        usesFixedPageNumbers = false
        fixedSpread = nil
        fixedMagnification = 1
        zoomFocus = nil
        package = nil
        chapter = nil
        book = nil
        layout = nil
        address = nil
        openingSection = nil
        pendingJumpOrigin = nil
        ready = false
        exactOpeningPosition = false
        pageExposure = nil
        fixedPanViewport = nil
        narrationViewport = nil
        updateLocation = nil
        didRestorePosition = nil
        openExternal = nil
        toggleReadingControls = nil
        history = .init()
        spineByPath.removeAll()
        spineByID.removeAll()
        spineByPackageSteps.removeAll()
        sectionByChapterPath.removeAll()
        chapterPathBySection.removeAll()
        chapterSections.removeAll()
        sectionTitleEntries.removeAll()
        precedingSectionTitles.removeAll()
        resetProgressPagination()
        spreadPlansCache = nil
        highlights.removeAll()
        citedRanges.removeAll()
        marks.removeAll()
        hasLoadedMarks = false
        verifiedSpineMarks.removeAll()
        pendingHighlights.removeAll()
        styleWrites = nil
        styleRevision = UUID()
        clearSelection()
    }

    private func spreadPlan(for chapter: EBookChapter, region: CGRect? = nil, panelID: Int? = nil) -> EBookSpread? {
        chapter.isFixedPage && region == nil && panelID == nil ? spreadPlan(at: chapter.spineIndex) : nil
    }

    private var usesContinuousLayout: Bool {
        appearance.flow == .scrolled
            && (continuousWritingMode != nil || (!usesFixedPageNumbers && continuousSpine?.linear.isEmpty == false))
    }

    private func spreadPlan(at section: Int) -> EBookSpread? {
        guard viewport.width > 0, viewport.height > 0, !usesContinuousLayout,
              let package, package.supportsFixedSpreads else { return nil }
        let columns = layoutConfiguration.columns
        if spreadPlansCache?.viewport != viewport || spreadPlansCache?.columns != columns {
            spreadPlansCache = (viewport, columns, package.fixedSpreads(viewport: viewport, columns: columns))
        }
        return spreadPlansCache?.plans[section]
    }

    private var layoutConfiguration: EBookLayout.Configuration {
        #if os(iOS)
        let singleColumnInPortrait = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let singleColumnInPortrait = false
        #endif
        var effectiveAppearance = appearance
        #if os(iOS)
        // Keep the saved column preference for when the AI sidebar closes.
        if showsAISidebar { effectiveAppearance.columns = .single }
        #elseif os(macOS)
        if package is EPUBPackage, appearance.columns == .automatic, macEPUBAutomaticUsesSinglePage {
            effectiveAppearance.columns = .single
        }
        #endif
        var settings = EBookLayout.Configuration(viewport: viewport.bookSize, appearance: effectiveAppearance, fixedMagnification: fixedMagnification,
                     singleColumnInPortrait: singleColumnInPortrait,
                     leftPageSection: openingSection, fixedAnchorPaths: fixedIndexAnchorPaths)
        settings.independentChapters = usesEPUBSettings && settings.columnCount == 2 && effectiveAppearance.flow == .paginated
        settings.pairsChapterLeaves = settings.independentChapters
        return settings
    }

    private func layout(for chapter: EBookChapter, package: any ReaderReflowPublication,
                        plan: EBookSpread?, companion: EBookChapter? = nil, fixedFragment: EBookChapter.Element? = nil,
                        region: CGRect? = nil, panelID: Int? = nil, spreadRegion: EBookSpreadRegion? = nil,
                        focusSpread: Bool = true)
        throws -> (EBookLayout, EBookFixedSpread?) {
        var settings = layoutConfiguration
        if !usesContinuousLayout || panelID != nil { settings.focusedRegion = region?.bookRect }
        if let fixedFragment, fixedFragment.id == nil {
            settings.fixedAnchorPaths[chapter.spineIndex, default: []].insert(fixedFragment.path)
        }
        if let plan = spreadRegion?.plan ?? plan {
            let chapters = plan.sections.compactMap { section in
                if section == chapter.spineIndex { return chapter }
                if let companion, companion.spineIndex == section { return companion }
                return retainedChapter(for: section)
            }
            if chapters.count == plan.sections.count,
               let spread = try EBookFixedSpread(plan: plan, chapters: chapters, package: package, configuration: settings,
                                                     regions: focusSpread ? spreadRegion?.regions : nil),
               let layout = spread.layouts[chapter.spineIndex] { return (layout, spread) }
        }
        guard spreadRegion == nil else { throw EPUBError.invalidPackage }
        if let layout, layout.chapter.spineIndex == chapter.spineIndex, layout.configuration == settings { return (layout, nil) }
        if let retained = continuousCache[chapter.spineIndex], retained.configuration == settings { return (retained, nil) }
        if settings.appearance.flow == .paginated, !chapter.isFixedPage {
            if let retained = recentPageLayouts.first(where: {
                $0.chapter.spineIndex == chapter.spineIndex && $0.configuration == settings
            }) {
                return (retained, nil)
            }
            let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: package)
            return (try EBookLayout.paginatedSection(package: package, chapter: chapter, configuration: settings,
                                                        imageDimensions: dimensions), nil)
        }
        let imageDimensions: [EBookReference: EBookLayout.ImageDimensions]
        if let layout, layout.chapter.spineIndex == chapter.spineIndex {
            imageDimensions = layout.imageDimensions
        } else {
            imageDimensions = Dictionary(uniqueKeysWithValues: EBookLayout.reflowImages(in: chapter).map { ($0, .pending) })
        }
        return (try EBookLayout(package: package, chapter: chapter, configuration: settings, imageDimensions: imageDimensions), nil)
    }

    private func loadCompanionIfNeeded(_ plan: EBookSpread?, for section: Int) {
        guard let loader = chapterLoader, let partner = plan?.sections.first(where: { $0 != section }),
              retainedChapter(for: partner) == nil else { return }
        companionTask?.cancel()
        let id = sessionID
        companionTask = Task { [weak self] in
            guard let chapter = try? await loader.chapter(at: partner), !Task.isCancelled,
                  let self, id == self.sessionID, self.address?.section == section else { return }
            self.companionChapter = chapter
            self.rebuild()
        }
    }

    // A direct link can focus the second leaf of a spread owned by a different
    // spine item. Keep the logical address for history and restoration, but use
    // the same physical layout and turn boundaries as sequential navigation.
    private var readingChapter: EBookChapter? {
        if let next = visibleContinuation, next.layout.chapter.spineIndex == address?.section {
            return next.layout.chapter
        }
        return chapter
    }

    private func openingHost(for target: EBookLayout, at address: Address) -> EBookLayout? {
        if target.configuration.pairsChapterLeaves, target.chapter.standaloneIllustration != nil,
           let package, let flow = package as? any ChapterFlowPublication,
           let section = flow.chapterOpenings.illustrationHost(for: address.section, configuration: target.configuration),
           let source = try? retainedChapter(for: section) ?? package.chapter(at: section),
           let (host, _) = try? layout(for: source, package: package, plan: nil),
           host.followingIllustrationSection == address.section { return host }
        guard let frame = target.openingLeaf, target.pageIndex(forLogicalOffset: address.offset) == 0,
              let package, let flow = package as? any ChapterFlowPublication,
              let opening = flow.chapterOpenings.opening(for: target.chapter, in: flow, configuration: target.configuration),
              let source = try? retainedChapter(for: opening.host) ?? package.chapter(at: opening.host),
              let (host, _) = try? layout(for: source, package: package, plan: nil),
              host.configuration == target.configuration, let next = host.followingContinuation,
              next.frame == frame, next.layout.chapter.spineIndex == address.section,
              next.layout.pageIndex(forLogicalOffset: address.offset) == 0 else { return nil }
        return host
    }

    private func install(_ target: EBookLayout, spread: EBookFixedSpread?, at address: Address, turnRight: Bool? = nil) {
        #if os(macOS)
        deferBackgroundPagination()
        #endif
        let layout = openingHost(for: target, at: address) ?? target
        let changedChapter = chapter?.spineIndex != layout.chapter.spineIndex
        if changedChapter {
            showingVirtualCover = false
            prepareCover(for: layout.chapter, present: false)
        }
        let advancing = chapter.map { $0.spineIndex <= layout.chapter.spineIndex } ?? true
        pageTurnRight = turnRight
        fixedSpread = spread
        self.layout = layout
        self.address = address
        chapter = layout.chapter
        if layout.configuration.appearance.flow == .paginated, !layout.chapter.isFixedPage {
            recentPageLayouts.removeAll {
                $0.configuration != layout.configuration || $0.chapter.spineIndex == layout.chapter.spineIndex
            }
            recentPageLayouts.insert(layout, at: 0)
            if recentPageLayouts.count > 4 { recentPageLayouts.removeLast() }
        } else {
            recentPageLayouts.removeAll()
        }
        if changedChapter { updateHighlights() }
        fixed = layout.chapter.isFixedPage
        // A leading image can occupy a whole page with no text range.
        // Resolving offset zero with downstream affinity skips that page.
        let retainFirstLeaf = ready && !changedChapter && pageIndex == 0 && address.offset == 0
            && address.section == continuousSpine?.linear.first && !address.pointsToText
        if layout !== target {
            pageIndex = layout.pages.count - 1
        } else if ((!ready && opensAtPhysicalStart) || retainFirstLeaf), layout.openingLeaf == nil {
            pageIndex = 0
        } else {
            pageIndex = layout.pageIndex(forLogicalOffset: address.offset) ?? 0
        }
        presentation = UUID()
        continuousAtEnd = false
        continuousVisibleSections = []
        error = nil
        updateContinuousLayouts(layout)
        updateProgressPagination()
        probeImages(in: layout)
        prefetchIllustrations(around: pageIndex, in: layout)
        prepareNeighbor(of: layout, forward: advancing)
    }

    private func clearContinuousLayouts() {
        for task in continuousLoads.values { task.cancel() }
        continuousLoads.removeAll()
        continuousCache.removeAll()
        continuousLayouts = []
        continuousConfiguration = nil
        continuousWritingMode = nil
        continuousAtEnd = false
        continuousScrollActive = false
        continuousVisibleSections = []
    }

    func setContinuousVisibleSections(_ sections: Set<Int>) {
        guard !sections.isEmpty, sections != continuousVisibleSections, let layout else { return }
        continuousVisibleSections = sections
        updateContinuousLayouts(layout)
    }

    func setContinuousScrollActive(_ active: Bool) {
        guard continuousScrollActive != active else { return }
        continuousScrollActive = active
        if !active, let layout { updateContinuousLayouts(layout) }
    }

    private func updateContinuousLayouts(_ current: EBookLayout) {
        guard appearance.flow == .scrolled, usesContinuousLayout || !current.chapter.isFixedPage,
              let package, let loader = chapterLoader, let continuousSpine else {
            clearContinuousLayouts()
            return
        }
        let configuration = EBookLayout.Configuration(viewport: viewport.bookSize, appearance: appearance,
                                                          leftPageSection: openingSection, fixedAnchorPaths: fixedIndexAnchorPaths)
        if continuousConfiguration != configuration {
            let writingMode = continuousWritingMode ?? current.writingMode
            clearContinuousLayouts()
            continuousConfiguration = configuration
            continuousWritingMode = writingMode
        }
        let section = current.chapter.spineIndex
        let wanted = continuousSpine.window(around: section, visible: continuousVisibleSections)
        let mounted = continuousLayouts.map { $0.chapter.spineIndex }
        continuousCache = continuousCache.filter { wanted.contains($0.key) || mounted.contains($0.key) }
        continuousCache[section] = current
        for index in continuousLoads.keys.filter({ !wanted.contains($0) }) {
            continuousLoads.removeValue(forKey: index)?.cancel()
        }
        publishContinuousLayouts(around: section, wanted: wanted, spine: continuousSpine)
        let id = sessionID
        for index in wanted where continuousCache[index] == nil && continuousLoads[index] == nil {
            continuousLoads[index] = Task { [weak self, readingLease] in
                let chapter = try? await loader.chapter(at: index)
                let images = chapter.map(EBookLayout.reflowImages(in:)) ?? []
                let dimensions = (try? await Self.readImageDimensions(images, in: package, lease: readingLease)) ?? [:]
                guard !Task.isCancelled, let self, id == sessionID, continuousConfiguration == configuration,
                      let current = address?.section else { return }
                continuousLoads.removeValue(forKey: index)
                let wanted = continuousSpine.window(around: current, visible: continuousVisibleSections)
                guard wanted.contains(index), let chapter, continuousCache[index] == nil,
                      let prepared = try? EBookLayout(package: package, chapter: chapter,
                                                           configuration: configuration, imageDimensions: dimensions)
                else { return }
                continuousCache[index] = prepared
                publishContinuousLayouts(around: current, wanted: wanted, spine: continuousSpine)
            }
        }
    }

    private func publishContinuousLayouts(around section: Int, wanted: [Int], spine: EBookContinuousSpine) {
        // Keep mounted page IDs stable as the lazy stack adds loaded chapters at either edge.
        let retained = continuousScrollActive ? continuousLayouts.map { $0.chapter.spineIndex } : []
        let visible = spine.contiguous(in: wanted, around: section, available: Set(continuousCache.keys), retaining: retained)
        let layouts = visible.compactMap { continuousCache[$0] }
        if !layouts.elementsEqual(continuousLayouts, by: { $0 === $1 }) { continuousLayouts = layouts }
        if !continuousScrollActive {
            continuousCache = continuousCache.filter { wanted.contains($0.key) }
        }
    }

    private func probeImages(in layout: EBookLayout) {
        let section = layout.chapter.spineIndex
        guard imageProbe?.section != section else { return }
        imageProbe?.task.cancel()
        imageProbe = nil
        let images = EBookLayout.reflowImages(in: layout.chapter).filter { layout.imageDimensions[$0] == .pending }
        guard let package, !images.isEmpty else { return }
        let id = sessionID
        imageProbe = (section, Task { [weak self, readingLease] in
            guard let dimensions = try? await Self.readImageDimensions(images, in: package, lease: readingLease),
                  !Task.isCancelled, let self, id == self.sessionID, let current = self.layout,
                  let address = self.address, address.section == section else { return }
            self.imageProbe = nil
            // Keep the loaded prose if a pathological image size prevents pagination.
            let next = (try? current.updatingImageDimensions(dimensions))
                ?? (try? current.updatingImageDimensions(dimensions.mapValues { _ in .unavailable }))
            guard let next else { return }
            self.install(next, spread: nil, at: address)
            self.publish(reading: false, notifyingLocation: false)
        })
    }

    func turnFromEdge(_ right: Bool) {
        turnPage(right, source: .edgeTap)
    }

    func turnFromKeyboard(_ right: Bool) {
        turnPage(right, source: .keyboard)
    }

    private func turnPage(_ right: Bool, source: TurnSource) {
        let start = ContinuousClock.now
        defer { EBookTiming.record("turn.dispatch", since: start) }
        if !showingVirtualCover, !(atCoverBoundary && right == (progress?.rightToLeft == true)),
           animatePageTurn?(right, source) == true { return }
        turn(forward: right != (progress?.rightToLeft == true), right: right)
    }

    func turnWithArrow(_ right: Bool) {
        if !hasTextSelection, selectionDrag == nil { turnFromKeyboard(right) }
    }

    private func turn(forward advance: Bool, right: Bool? = nil) {
        #if os(macOS)
        deferBackgroundPagination()
        #endif
        guard ready, let layout else { return }
        if showingVirtualCover {
            if advance {
                showingVirtualCover = false
                publish(reading: true)
            }
            return
        }
        if !advance, atCoverBoundary, pendingTurns == nil {
            cancelNavigation()
            clearSelection()
            showingVirtualCover = true
            return
        }
        if isReadingPanels {
            guard canTurnPanel(forward: advance) else { return }
            let source = presentation
            enqueue { session, token, restoration in
                guard let preview = try await session.preparePanelTurn(forward: advance, source: source),
                      session.navigationID == token, session.restorationID == restoration,
                      let target = session.installPanelTurn(preview) else { return }
                await session.confirmPanelTurn(target, token: token, restoration: restoration)
            }
            return
        }
        if pendingTurns != nil {
            pendingTurns?.append((advance, right))
        } else if let next = nextPage(in: layout, forward: advance) {
            cancelNavigation()
            pageTurnRight = right
            setPage(next, reading: true)
        } else if neighbor(forward: advance) != nil {
            enqueue { session, token, _ in
                try await session.drainPageTurns(token: token)
            }
            pendingTurns = [(advance, right)]
        }
    }

    // Resolve each direction against the result of the previous command.
    // A burst can cross a boundary and immediately reverse across it.
    private func drainPageTurns(token: UUID) async throws {
        defer { if navigationID == token { pendingTurns = nil } }
        while navigationID == token, !Task.isCancelled, ready, let layout,
              let turn = pendingTurns?.popFirst() {
            let start = ContinuousClock.now
            defer { EBookTiming.record("turn.navigate", since: start, section: layout.chapter.spineIndex) }
            if let next = nextPage(in: layout, forward: turn.forward) {
                pageTurnRight = turn.right
                setPage(next, reading: true)
            } else if let section = neighbor(forward: turn.forward) {
                let chapter = try await chapterForPageTurn(to: section, forward: turn.forward)
                guard navigationID == token, !Task.isCancelled else { return }
                let offset = pageTurnOffset(to: chapter.spineIndex, forward: turn.forward)
                guard try await move(to: Address(section: chapter.spineIndex, offset: offset),
                                     chapter: chapter, token: token, reading: true, right: turn.right) != nil else { return }
            }
        }
    }

    struct PageTurnPreview {
        fileprivate let source: UUID
        let layout: EBookLayout
        let spread: EBookFixedSpread?
        let index: Int
        fileprivate let offset: Int
        fileprivate var panel: PanelStep?
        fileprivate var spreadRegion: EBookSpreadRegion?

        var viewportOffset: CGPoint? {
            if let offset = spread?.geometry.focusedPanOffset { return offset }
            guard panel != nil, let region = layout.configuration.focusedRegion else { return nil }
            return layout.imagePanOffset(for: EBookPageRegion.center(of: region), onPage: index,
                                         viewport: layout.configuration.viewport)?.platformPoint
        }
    }

    func previewPageTurn(right: Bool) async throws -> PageTurnPreview? {
        #if os(macOS)
        deferBackgroundPagination()
        #endif
        guard ready, !showingVirtualCover, acceptsPageArrows, !hasTextSelection, selectionDrag == nil,
              let layout, let package else { return nil }
        let source = presentation
        let advancing = right != (progress?.rightToLeft == true)
        if isReadingPanels { return try await preparePanelTurn(forward: advancing, source: source) }
        if let index = nextPage(in: layout, forward: advancing) {
            return PageTurnPreview(source: source, layout: layout, spread: fixedSpread, index: index,
                                   offset: layout.logicalRange(onPage: index)?.lowerBound ?? 0)
        }
        guard let section = neighbor(forward: advancing) else { return nil }
        let chapter = try await chapterForPageTurn(to: section, forward: advancing)
        try Task.checkCancellation()
        guard presentation == source else { return nil }
        let plan = spreadPlan(for: chapter)
        var companion: EBookChapter?
        if let partner = plan?.sections.first(where: { $0 != chapter.spineIndex }) {
            companion = try? await self.chapter(for: partner)
        }
        try Task.checkCancellation()
        guard presentation == source else { return nil }
        let (destination, spread) = try self.layout(for: chapter, package: package, plan: plan, companion: companion)
        let offset = min(pageTurnOffset(to: chapter.spineIndex, forward: advancing), chapter.text.length)
        let index = destination.pageIndex(forLogicalOffset: offset) ?? 0
        return PageTurnPreview(source: source, layout: destination, spread: spread, index: index, offset: offset)
    }

    func commitPageTurn(_ preview: PageTurnPreview) -> Bool {
        #if os(macOS)
        deferBackgroundPagination()
        #endif
        guard ready, !showingVirtualCover, acceptsPageArrows, !hasTextSelection, selectionDrag == nil,
              presentation == preview.source else { return false }
        if preview.panel != nil {
            guard pendingJumpOrigin == nil else { return false }
            cancelNavigation()
            guard let target = installPanelTurn(preview) else { return false }
            let token = navigationID
            let restoration = restorationID
            navigationTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if navigationID == token, restorationID == restoration { restorePendingJumpOrigin() }
                }
                await confirmPanelTurn(target, token: token, restoration: restoration)
            }
            return true
        }
        cancelNavigation()
        companionTask?.cancel()
        pageTurnRight = nil
        if preview.layout === layout {
            setPage(preview.index, reading: true)
        } else {
            let section = preview.layout.chapter.spineIndex
            companionChapter = preview.spread?.layouts.first(where: { $0.key != section })?.value.chapter
            zoomFocus = nil
            install(preview.layout, spread: preview.spread, at: Address(section: section, offset: preview.offset))
            if preview.spread == nil {
                loadCompanionIfNeeded(spreadPlan(for: preview.layout.chapter), for: section)
            }
            publish(reading: true)
        }
        return true
    }

    private func panelIndex(for panel: PanelStep) -> Int? {
        guard panelRouteRanges.indices.contains(panel.route) else { return nil }
        return panelRouteRanges[panel.route].first { regionsEntries[$0].item.id == panel.id }
    }

    private func panelStep(at index: Int, detailed: Bool? = nil) -> PanelStep? {
        guard let route = panelRouteRanges.firstIndex(where: { $0.contains(index) }) else { return nil }
        let item = regionsEntries[index].item
        let topLevel = regionsEntries[panelRouteRanges[route].lowerBound].item.depth
        return PanelStep(id: item.id, route: route, detailed: detailed ?? (item.depth > topLevel))
    }

    private func nextPanel(after index: Int, on panel: PanelStep, forward: Bool) -> Int? {
        let range = panelRouteRanges[panel.route]
        let offset = forward ? 1 : -1
        let candidates = stride(from: index + offset, to: forward ? range.upperBound : range.lowerBound - 1, by: offset)
        let sequence = panel.detailed ? detailedPanelIDs : overviewPanelIDs
        return candidates.first { sequence.contains(regionsEntries[$0].item.id) }
    }

    private func canTurnPanel(forward: Bool) -> Bool {
        guard pendingJumpOrigin == nil, let panel = address?.panel,
              let index = panelIndex(for: panel) else { return false }
        return nextPanel(after: index, on: panel, forward: forward) != nil
    }

    private func preparePanelTurn(forward: Bool, source: UUID) async throws -> PageTurnPreview? {
        guard pendingJumpOrigin == nil, let package, let panel = address?.panel,
              var index = panelIndex(for: panel) else { return nil }
        while let next = nextPanel(after: index, on: panel, forward: forward) {
            index = next
            let entry = regionsEntries[index]
            guard let section = entry.section, let target = entry.target else { continue }
            do {
                let chapter = try await chapter(for: section)
                try Task.checkCancellation()
                guard presentation == source else { return nil }
                let resolved = try await resolvePanelRegion(target, in: chapter, companion: entry.companionTarget)
                guard presentation == source else { return nil }
                guard let destination = resolved else { continue }
                let (layout, spread) = try layout(for: chapter, package: package, plan: nil, companion: destination.companion,
                                                  region: destination.spread == nil ? destination.region : nil, panelID: entry.item.id,
                                                  spreadRegion: destination.spread)
                try Task.checkCancellation()
                guard layout.fixedPageBounds(onPage: 0) != nil else { continue }
                let step = PanelStep(id: entry.item.id, route: panel.route, detailed: panel.detailed)
                return PageTurnPreview(source: source, layout: layout, spread: spread, index: 0, offset: 0, panel: step,
                                       spreadRegion: destination.spread)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard presentation == source else { return nil }
            }
        }
        return nil
    }

    private func installPanelTurn(_ preview: PageTurnPreview) -> Address? {
        let section = preview.layout.chapter.spineIndex
        let single = preview.layout.configuration.focusedRegion?.platformRect
        guard pendingJumpOrigin == nil, presentation == preview.source, let panel = preview.panel,
              let focus = preview.spreadRegion?.regions[section] ?? single else { return nil }
        let destination = Address(section: section, point: EBookPageRegion.center(of: focus.bookRect),
                                  region: single, panel: panel, spreadRegion: preview.spreadRegion)
        rememberJumpOrigin()
        companionTask?.cancel()
        companionChapter = nil
        zoomFocus = nil
        clearSelection()
        install(preview.layout, spread: preview.spread, at: destination)
        publish(reading: false, notifyingLocation: false)
        return destination
    }

    private func confirmPanelTurn(_ target: Address, token: UUID, restoration: UUID) async {
        guard await awaitPositionRestoration(at: target, id: restoration),
              !Task.isCancelled, navigationID == token, restorationID == restoration, address == target else { return }
        publish(reading: true)
    }

    func interactWithContinuousPage(_ page: EBookLayout, index: Int) {
        guard layout !== page, !selectionTurning, continuousLayouts.contains(where: { $0 === page }) else { return }
        pageScrolled(to: .init(section: page.chapter.spineIndex, page: index), visibleOffset: nil,
                     reachedScrollEnd: false, savesReadingPosition: false)
    }

    func pageScrolled(to page: EBookContinuousPageID, visibleOffset: Int?, visibleFixedPoint: ReaderPagePoint? = nil,
                      reachedScrollEnd: Bool,
                      savesReadingPosition: Bool = true) {
        guard ready, !showingVirtualCover,
              let next = continuousLayouts.first(where: { $0.chapter.spineIndex == page.section }),
              next.pages.indices.contains(page.page) else { return }
        let start = next.logicalRange(onPage: page.page)?.lowerBound ?? 0
        let crossing = page.section != address?.section || page.page != pageIndex
        // During a lazy layout pass, the visible page can briefly have no measured line.
        let offset = visibleOffset ?? (crossing ? start : address?.offset ?? start)
        let point = next.chapter.isFixedPage ? visibleFixedPoint ?? (crossing ? nil : address?.point) : nil
        guard crossing || offset != address?.offset || point != address?.point || reachedScrollEnd != continuousAtEnd else { return }
        let advance = page.section == address?.section ? page.page > pageIndex : page.section > (address?.section ?? -1)
        let selecting = selectionDrag != nil
        cancelNavigation()
        if !selecting { clearSelection() }
        pageTurnRight = nil
        fixedSpread = nil
        layout = next
        pageIndex = page.page
        chapter = next.chapter
        prepareCover(for: next.chapter, present: false)
        address = Address(section: page.section, offset: offset, point: point)
        pendingJumpOrigin = nil
        fixed = next.chapter.isFixedPage
        continuousAtEnd = reachedScrollEnd
        if crossing {
            updateHighlights()
            updateContinuousLayouts(next)
            probeImages(in: next)
            if selecting { includePageBoundary(advance: advance) }
        }
        publish(reading: savesReadingPosition && !selecting)
    }

    func tablePanned(on page: EBookLayout, index: Int, in visible: CGRect, tableOffset: CGFloat,
                     for presentation: UUID) {
        guard ready, acceptsPageArrows, self.presentation == presentation, !selectionTurning, selectionDrag == nil,
              page.pages.indices.contains(index), let table = page.pages[index].table,
              table.needsScroll, tableOffset.isFinite else { return }
        let clamped = min(max(0, tableOffset), table.maximumScrollOffset)
        guard let offset = page.firstVisibleTextOffset(onPage: index, in: visible.bookRect, tableOffset: clamped) else { return }
        if continuousWritingMode != nil {
            guard continuousLayouts.contains(where: { $0 === page }) else { return }
            let pageID = EBookContinuousPageID(section: page.chapter.spineIndex, page: index)
            pageScrolled(to: pageID, visibleOffset: offset, reachedScrollEnd: continuousAtEnd && pageID == continuousLastPage)
        } else {
            guard page === layout, index == pageIndex, offset != address?.offset else { return }
            cancelNavigation()
            address?.offset = offset
            publish(reading: true)
        }
    }

    private func setPage(_ index: Int, reading: Bool, programmatic: Bool = true, preservingSelection: Bool = false) {
        guard let layout, layout.pages.indices.contains(index) else { return }
        #if os(macOS)
        deferBackgroundPagination()
        #endif
        if !preservingSelection { clearSelection() }
        let advancing = index >= pageIndex
        pageIndex = index
        let offset = layout.logicalRange(onPage: index)?.lowerBound ?? 0
        address = Address(section: layout.chapter.spineIndex, offset: offset)
        if programmatic {
            continuousAtEnd = false
            continuousVisibleSections = []
            presentation = UUID()
            updateContinuousLayouts(layout)
        }
        prefetchIllustrations(around: index, in: layout)
        prepareNeighbor(of: layout, forward: advancing)
        publish(reading: reading)
    }

    // A worker transfers a layout exactly once to the main actor. Progress,
    // navigation and prefetch may then consume it without sharing mutable
    // layout state with the worker or keeping an entire book in memory.
    @MainActor private final class PaginationWork {
        @MainActor private final class Result {
            let layout: EBookLayout
            init(_ layout: EBookLayout) { self.layout = layout }
        }
        private struct Job {
            let section: Int
            let configuration: EBookLayout.Configuration
            let task: Task<Result, Error>
        }
        private var jobs: [Job] = []
        #if READER_LIBRARY_TESTS
        private(set) var counts: [Int: Int] = [:]
        #endif

        func cancel() {
            for job in jobs { job.task.cancel() }
            jobs.removeAll()
        }

        func load(_ section: Int, chapter: EBookChapter? = nil, in book: any ReaderReflowPublication,
                  settings: EBookLayout.Configuration, lease: ReaderReadingLease?) async throws -> EBookLayout {
            try Task.checkCancellation()
            if let job = jobs.first(where: { $0.section == section && $0.configuration == settings }) {
                let start = ContinuousClock.now
                defer { EBookTiming.record("layout.join", since: start, section: section) }
                let result = try await job.task.value
                try Task.checkCancellation()
                return result.layout
            }
            #if READER_LIBRARY_TESTS
            counts[section, default: 0] += 1
            #endif
            let task = Task {
                let page = try await EBookSession.paginate(section, chapter: chapter, in: book,
                                                            settings: settings, lease: lease)
                return Result(page)
            }
            jobs.append(Job(section: section, configuration: settings, task: task))
            defer { jobs.removeAll { $0.task == task } }
            let result = try await task.value
            try Task.checkCancellation()
            return result.layout
        }
    }

    @concurrent private static func paginate(_ section: Int, chapter loaded: EBookChapter?,
                                             in book: any ReaderReflowPublication,
                                             settings: EBookLayout.Configuration,
                                             lease: ReaderReadingLease?) async throws -> sending EBookLayout {
        defer { withExtendedLifetime(lease) {} }
        try Task.checkCancellation()
        let chapter = try loaded ?? book.chapter(at: section)
        let start = ContinuousClock.now
        let sizes = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        EBookTiming.record("layout.images", since: start, section: section)
        try Task.checkCancellation()
        let measured = ContinuousClock.now
        let result = try EBookLayout.paginatedSection(package: book, chapter: chapter, configuration: settings,
                                                      imageDimensions: sizes)
        EBookTiming.record("layout.paginate", since: measured, section: section)
        return result
    }

    private func prepareNeighbor(of current: EBookLayout, forward: Bool) {
        let source = ObjectIdentifier(current)
        if let pending = upcoming, pending.source != source && pending.via != source {
            pending.task.cancel()
            upcoming = nil
        }
        let settings = current.configuration
        let remaining = forward ? current.pages.count - 1 - pageIndex : pageIndex
        guard settings.appearance.flow == .paginated, !current.chapter.isFixedPage,
              !current.pages.isEmpty, let package, let loader = chapterLoader,
              remaining < 8, let adjacent = neighbor(forward: forward) else { return }

        // A short chapter may be crossed faster than the next one paginates.
        // Continue the same serial worker one more step, and let that job
        // survive a turn onto the intermediate layout.
        func cached(_ section: Int) -> EBookLayout? {
            recentPageLayouts.first { $0.chapter.spineIndex == section && $0.configuration == settings }
        }
        let via = cached(adjacent)
        let section: Int
        if let via {
            // At chapter entry keep two chapters of history until another
            // turn confirms the direction, especially on immediate reversal.
            if recentPageLayouts.count == 4 && remaining == current.pages.count - 1 { return }
            guard settings.columnCount == 1 || settings.independentChapters,
                  ((settings.independentChapters ? 1 : 2)...3).contains(via.pages.count),
                  via.openingLeaf == nil, via.followingContinuation == nil,
                  via.followingIllustrationSection == nil, remaining + via.pages.count < 8 else { return }
            let indices = package.spine.indices
            let beyond = forward ? indices.dropFirst(adjacent + 1).first { package.spine[$0].isLinear }
                                 : indices.prefix(adjacent).last { package.spine[$0].isLinear }
            guard let beyond, cached(beyond) == nil else { return }
            section = beyond
        } else {
            section = adjacent
        }
        guard upcoming?.section != section else { return }
        upcoming?.task.cancel()
        let task = Task(priority: .userInitiated) { [weak self, weak current, weak via, readingLease, paginationWork] in
            defer {
                if !Task.isCancelled, self?.upcoming?.section == section { self?.upcoming = nil }
            }
            guard let chapter = try? await loader.chapter(at: section), !chapter.isFixedPage,
                  !Task.isCancelled, current != nil || via != nil,
                  let prepared = try? await paginationWork.load(section, chapter: chapter, in: package, settings: settings, lease: readingLease),
                  !Task.isCancelled, let self, let visible = self.layout,
                  visible === current || visible === via, self.layoutConfiguration == settings else { return }
            // Lookahead cannot evict the previous chapter. An immediate
            // reversal needs its original layout identity for a texture hit.
            let limit = 4
            while recentPageLayouts.count >= limit {
                guard let victim = recentPageLayouts.indices.last(where: {
                    $0 >= 2 && recentPageLayouts[$0] !== via
                }) else { return }
                recentPageLayouts.remove(at: victim)
            }
            recentPageLayouts.append(prepared)
            if let flow = package as? any ChapterFlowPublication, !prepared.pages.isEmpty {
                let edge = forward ? 0 : prepared.pages.count - 1
                let requests = prepared.illustrationsToDecode(onPage: edge)
                if !requests.isEmpty {
                    await Self.decodeIllustrations(requests, in: flow, lease: readingLease)
                    guard !Task.isCancelled, self.layout === visible else { return }
                }
            }
            if section == adjacent {
                self.upcoming = nil
                self.prepareNeighbor(of: visible, forward: forward)
            }
        }
        upcoming = (section, source, via.map(ObjectIdentifier.init), task)
    }

    // Consult only the existing bounded layout cache. Speculation must
    // never start navigation, load another chapter or change the cursor.
    func preparedTurnLeaf(from source: EBookLayout, forward: Bool) async -> (EBookLayout, Int)? {
        guard layout === source,
              !source.chapter.isFixedPage, source.configuration.appearance.flow == .paginated,
              let section = neighbor(forward: forward) else { return nil }
        let token = presentation
        if let upcoming, upcoming.section == section { await upcoming.task.value }
        guard !Task.isCancelled, presentation == token, layout === source,
              let other = recentPageLayouts.first(where: {
                  $0.chapter.spineIndex == section && $0.configuration == source.configuration
              }), !other.pages.isEmpty else { return nil }
        let index = forward ? (other.pageIndex(forLogicalOffset: pageTurnOffset(to: section, forward: true)) ?? 0)
                            : other.pages.count - 1
        if !forward, other.configuration.pairsChapterLeaves,
           let host = openingHost(for: other, at: Address(section: section, offset: other.chapter.text.length)),
           let last = host.pages.indices.last { return (host, last) }
        guard index != 0 || other.openingLeaf == nil else { return nil }
        return (other, index)
    }

    private func prefetchIllustrations(around index: Int, in layout: EBookLayout) {
        illustrationPrefetch?.cancel()
        illustrationPrefetch = nil
        guard let flowBook = package as? any ChapterFlowPublication, layout.configuration.appearance.flow == .paginated,
              !layout.chapter.isFixedPage else { return }
        let requests = [index + 1, index - 1].flatMap(layout.illustrationsToDecode(onPage:))
        guard !requests.isEmpty else { return }
        illustrationPrefetch = Task(priority: .utility) { [readingLease] in
            await Self.decodeIllustrations(requests, in: flowBook, lease: readingLease)
        }
    }

    var visibleContinuation: EBookLayout.Continuation? {
        guard let layout, layout.pages.indices.contains(pageIndex) else { return nil }
        return layout.pages[pageIndex].continuation
    }

    private func nextPage(in layout: EBookLayout, forward: Bool) -> Int? {
        let next = pageIndex + (forward ? 1 : -1)
        guard layout.pages.indices.contains(next), next != 0 || layout.openingLeaf == nil else { return nil }
        return next
    }

    private func pageTurnOffset(to section: Int, forward: Bool) -> Int {
        guard forward else { return Int.max }
        guard let continuation = visibleContinuation, continuation.layout.chapter.spineIndex == section else { return 0 }
        return continuation.layout.logicalRange(onPage: 1)?.lowerBound ?? 0
    }

    private func neighbor(forward advance: Bool) -> Int? {
        guard let package, let section = layout?.chapter.spineIndex else { return nil }
        let sections = fixedSpread?.plan.sections ?? [section]
        let index = (advance ? sections.last : sections.first) ?? section
        if advance {
            let finalOpening = (layout?.followingContinuation?.layout)
                .flatMap { $0.pages.count == 1 ? $0.chapter.spineIndex : nil }
            let last = finalOpening ?? layout?.followingIllustrationSection ?? index
            return package.spine.indices.dropFirst(last + 1).first { package.spine[$0].isLinear }
        }
        return package.spine.indices.prefix(index).last { package.spine[$0].isLinear }
    }

    private func chapterForPageTurn(to section: Int, forward: Bool) async throws -> EBookChapter {
        if let pending = upcoming, pending.section == section {
            await pending.task.value
            try Task.checkCancellation()
        }
        let target = try await chapter(for: section)
        guard !forward, appearance.flow == .paginated, let package else { return target }
        if let flowBook = package as? any ChapterFlowPublication, layoutConfiguration.columnCount == 2 {
            if pageIndex == 1, let layout, layout.openingLeaf != nil,
               let opening = flowBook.chapterOpenings.opening(for: layout.chapter, in: flowBook, configuration: layout.configuration) {
                return try await chapter(for: opening.host)
            }
            if let opening = flowBook.chapterOpenings.opening(for: target, in: flowBook, configuration: layoutConfiguration),
               let (layout, _) = try? self.layout(for: target, package: package, plan: nil), layout.pages.count == 1 {
                return try await chapter(for: opening.host)
            }
            if target.standaloneIllustration != nil,
               let host = flowBook.chapterOpenings.illustrationHost(for: section, configuration: layoutConfiguration) {
                return try await chapter(for: host)
            }
        } else {
            // Return to the spread that displayed the opening next to the illustration.
            if pageIndex == 1, let layout, layout.openingLeaf != nil,
               let host = EBookLayout.illustrationHost(for: layout.chapter, in: package,
                                                            configuration: layout.configuration) {
                return host.chapter
            }
            if let host = EBookLayout.illustrationHost(for: target, in: package, configuration: layoutConfiguration),
               host.followingContinuation?.layout.pages.count == 1 { return host.chapter }
        }
        guard target.standaloneIllustration != nil,
              let previous = package.spine.indices.prefix(section).last(where: { package.spine[$0].isLinear }),
              let preceding = try? await chapter(for: previous),
              let (layout, _) = try? layout(for: preceding, package: package, plan: nil),
              layout.followingIllustrationSection == section else { return target }
        return preceding
    }

    private func enqueue(_ operation: @escaping @MainActor (EBookSession, UUID, UUID) async throws -> Void) {
        showingVirtualCover = false
        cancelNavigation()
        let id = navigationID
        let restoration = restorationID
        navigationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if id == navigationID, restoration == restorationID { restorePendingJumpOrigin() }
            }
            do { try await operation(self, id, restoration) }
            catch is CancellationError {}
            catch {
                if id == navigationID, restoration == restorationID, !Task.isCancelled {
                    positionError = error.localizedDescription
                }
            }
        }
    }

    private func cancelNavigation(preservingRestoration: Bool = false) {
        if !preservingRestoration { cancelPositionRestoration() }
        pendingTurns = nil
        navigationTask?.cancel()
        navigationTask = nil
        navigationID = UUID()
        searchNavigation = nil
        history.cancelRequests()
    }

    @discardableResult
    private func move(to destination: Address, chapter loaded: EBookChapter? = nil, token: UUID, reading: Bool,
                      right: Bool? = nil, preservingSelection: Bool = false,
                      restoration: UUID? = nil,
                      text: TextDestination? = nil, fixedFragment: EBookChapter.Element? = nil,
                      companion: EBookChapter? = nil) async throws -> Address? {
        guard let package else { throw CancellationError() }
        let chapter: EBookChapter
        if let loaded { chapter = loaded }
        else { chapter = try await self.chapter(for: destination.section) }
        if preservingSelection, chapter.isFixedPage { throw CancellationError() }
        let desired = destination.spreadRegion?.plan ?? spreadPlan(for: chapter, region: destination.region, panelID: destination.panel?.id)
        if companion == nil, let partner = desired?.sections.first(where: { $0 != chapter.spineIndex }),
           retainedChapter(for: partner) == nil {
            let loaded = try? await self.chapter(for: partner)
            try Task.checkCancellation()
            guard navigationID == token, restoration == nil || restoration == restorationID else { throw CancellationError() }
            companionChapter = loaded
        }
        try Task.checkCancellation()
        guard navigationID == token, restoration == nil || restoration == restorationID else { throw CancellationError() }
        var resolved = destination
        resolved.offset = min(destination.offset, chapter.text.length)
        let currentPlan = spreadPlan(for: chapter, region: destination.region, panelID: destination.panel?.id)
        let (next, spread) = try layout(for: chapter, package: package, plan: currentPlan, companion: companion, fixedFragment: fixedFragment,
                                        region: destination.region, panelID: destination.panel?.id, spreadRegion: destination.spreadRegion,
                                        focusSpread: destination.focusesSpreadRegion)
        resolved = presentationAddress(resolved, in: next)
        if let fixedFragment {
            if let point = next.fixedGraphicPoint(for: fixedFragment) {
                resolved = Address(section: destination.section, point: point)
            } else if EBookFixedPage.isGraphicFragment(fixedFragment) {
                showMissingPosition()
                return nil
            }
        }
        if restoration != nil, !next.imageDimensions.values.contains(.pending) {
            let page = next.pageIndex(forLogicalOffset: resolved.offset) ?? 0
            if let text {
                guard next.hasSearchTarget(text.geometryTarget, onPage: page) else {
                    showMissingDestination(text)
                    return nil
                }
            } else {
                let canLocate = if chapter.isFixedPage {
                    !resolved.pointsToText || resolved.point != nil || next.fixedTextPoint(for: resolved.offset, onPage: page) != nil
                } else {
                    chapter.text.length == 0 || next.hasReadingAnchor(at: resolved.offset, onPage: page)
                }
                guard canLocate else { showMissingPosition(); return nil }
            }
        }
        if restoration == nil {
            pendingJumpOrigin = nil
        } else {
            rememberJumpOrigin()
        }
        if !preservingSelection { clearSelection() }
        companionTask?.cancel()
        zoomFocus = nil
        install(next, spread: spread, at: resolved, turnRight: right)
        if case .search(.ruby(let match))? = text { rubySearchMatch = match }
        if spread == nil { loadCompanionIfNeeded(currentPlan, for: resolved.section) }
        publish(reading: reading, notifyingLocation: restoration == nil)
        return resolved
    }

    private func moveAndConfirm(to target: Address, chapter: EBookChapter? = nil, token: UUID, restoration: UUID,
                                text: TextDestination? = nil, fixedFragment: EBookChapter.Element? = nil,
                                companion: EBookChapter? = nil) async throws -> ConfirmedJump? {
        guard navigationID == token, restorationID == restoration else { return nil }
        guard let destination = try await move(to: target, chapter: chapter, token: token, reading: false,
                                               restoration: restoration, text: text, fixedFragment: fixedFragment,
                                               companion: companion) else { return nil }
        guard await awaitPositionRestoration(at: destination, id: restoration, text: text),
              !Task.isCancelled, navigationID == token, restorationID == restoration, address == destination else { return nil }
        let origin = pendingJumpOrigin?.address
        pendingJumpOrigin = nil
        return ConfirmedJump(origin: origin, destination: destination)
    }

    private func rememberJumpOrigin() {
        guard pendingJumpOrigin == nil, let address, let layout else { return }
        let focused = layout.chapter.spineIndex == address.section ? layout : visibleContinuation?.layout ?? layout
        pendingJumpOrigin = JumpOrigin(address: address, layout: focused, spread: fixedSpread,
                                       configuration: layoutConfiguration, pageIndex: focused === layout ? pageIndex : 0,
                                       zoomFocus: zoomFocus, continuousAtEnd: continuousAtEnd)
    }

    @discardableResult
    private func restorePendingJumpOrigin() -> Bool {
        guard let origin = pendingJumpOrigin, let package else { return false }
        pendingJumpOrigin = nil
        companionTask?.cancel()
        let chapter = origin.layout.chapter
        let companion = origin.spread?.layouts.first { $0.key != origin.address.section }?.value.chapter
        let plan = spreadPlan(for: chapter, region: origin.address.region, panelID: origin.address.panel?.id)
        let sameLayout = origin.configuration == layoutConfiguration
        let restored = sameLayout ? nil : try? layout(for: chapter, package: package, plan: plan, companion: companion,
                                                     region: origin.address.region, panelID: origin.address.panel?.id,
                                                     spreadRegion: origin.address.spreadRegion, focusSpread: origin.address.focusesSpreadRegion)
        let (layout, spread) = restored ?? (origin.layout, origin.spread)
        companionChapter = companion
        zoomFocus = sameLayout ? origin.zoomFocus : nil
        install(layout, spread: spread, at: origin.address)
        if restored == nil {
            if self.layout === origin.layout { pageIndex = origin.pageIndex }
            continuousAtEnd = origin.continuousAtEnd
        }
        publish(reading: false, notifyingLocation: false)
        if spread == nil { loadCompanionIfNeeded(plan, for: origin.address.section) }
        return true
    }

    private func recordJump(_ confirmed: ConfirmedJump) {
        if let origin = confirmed.origin, origin != confirmed.destination { history.recordJump(from: origin) }
    }

    #if os(macOS)
    @ObservationIgnored private var paginationIdleAfter = ContinuousClock.now

    func deferBackgroundPagination() {
        paginationIdleAfter = .now.advanced(by: .milliseconds(600))
    }

    private var paginationBusy: Bool {
        .now < paginationIdleAfter || pendingTurns != nil || draggingSpineSelection ||
            selectionTurning || NSEvent.pressedMouseButtons & 1 != 0
    }
    #endif

    private func resetProgressPagination() {
        progressPagination?.task.cancel()
        progressPagination = nil
        cancelEbookPreview()
        indexedPages.removeAll()
        chapterPageStarts.removeAll()
        countingPages = false
    }

    private func updateProgressPagination() {
        guard !readOnly, appearance.flow == .paginated, let package, let sections = continuousSpine?.linear,
              !usesFixedPageNumbers else {
            if progressPagination != nil { resetProgressPagination() }
            return
        }
        let configuration = progressConfiguration
        guard progressPagination?.configuration != configuration else { return }
        resetProgressPagination()
        startProgressPagination(configuration, package: package, sections: Array(sections))
    }

    private var progressConfiguration: EBookLayout.Configuration {
        var progressConfiguration = layoutConfiguration
        progressConfiguration.appearance.pageTurnEffect = nil
        progressConfiguration.fixedMagnification = 1
        #if os(macOS)
        progressConfiguration.appearance.theme = .light
        progressConfiguration.appearance.epubDrawingBackend = nil
        #endif
        return progressConfiguration
    }

    private func startProgressPagination(_ configuration: EBookLayout.Configuration,
                                         package: any ReaderReflowPublication, sections: [Int]) {
        countingPages = true
        let id = UUID()
        let titles = sectionTitleEntries
        #if os(macOS)
        let cacheKey = usesEPUBSettings && !revision.isEmpty ? EBookPageIndexCache.Key(
            revision: revision, generation: book?.generation.number ?? 0,
            width: configuration.viewport.width, height: configuration.viewport.height,
            appearance: configuration.appearance,
            leftPage: configuration.columnCount == 2 ? configuration.leftPageSection : nil,
            sections: sections) : nil
        #endif
        let task = Task(priority: .utility) { [weak self, readingLease] in
            var firstPage = 1
            var sharedLeafNumbers: [Int: Int] = [:]
            var illustrationHosts: [Int: Address] = [:]
            defer {
                if let self, progressPagination?.id == id { countingPages = false }
            }
            #if os(macOS)
            var entries: [EBookPageIndexCache.Entry] = []
            if let cacheKey { entries = await EBookPageIndexCache.shared.load(cacheKey) }
            let restoredCount = entries.count
            var batch: [Int: IndexedPages] = [:]
            var starts: [Int] = []
            var lastPublish = ContinuousClock.now
            #endif
            for (position, section) in sections.enumerated() {
                guard !Task.isCancelled else { return }
                let illustrationHost = illustrationHosts.removeValue(forKey: section)
                #if os(macOS)
                let pagination: EBookPageIndexCache.Entry
                if position < restoredCount {
                    // A warm index can contain thousands of sections. Let pointer
                    // events run and avoid publishing it in the middle of a drag.
                    if position.isMultiple(of: 32) { await Task.yield() }
                    while self?.draggingSpineSelection == true {
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    pagination = entries[position]
                } else {
                    // Do not cancel an in-flight chapter shared with foreground navigation.
                    while self?.paginationBusy == true {
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                    guard let result = try? await self?.readProgressPages(section, in: package, configuration: configuration,
                        titles: titles[section] ?? [], lease: readingLease, joinedIllustration: illustrationHost != nil),
                        !Task.isCancelled else { return }
                    pagination = .init(pages: result.pages,
                        illustration: result.illustration.map { .init(section: $0.section, leaf: $0.leaf) },
                        continuation: result.continuation)
                    entries.append(pagination)
                    while self?.paginationBusy == true {
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                }
                guard let self, progressPagination?.id == id else { return }
                #else
                guard let pagination = try? await self?.readProgressPages(section, in: package, configuration: configuration,
                                                                       titles: titles[section] ?? [], lease: readingLease,
                                                                       joinedIllustration: illustrationHost != nil),
                      !Task.isCancelled, let self, progressPagination?.id == id else { return }
                #endif
                let chapter = pagination.pages
                let sharedLeaf = sharedLeafNumbers.removeValue(forKey: section)
                let chapterStart = sharedLeaf ?? firstPage
                let indexed = IndexedPages(firstPage: chapterStart, chapter: chapter, illustrationHost: illustrationHost)
                let titleStarts = chapter.titles.compactMap { entry in
                    chapter.leafIndex(at: entry.offset).map { chapterStart + $0 }
                }.sorted()
                #if os(macOS)
                batch[section] = indexed
                starts += titleStarts
                let completed = position + 1
                if completed == sections.count || completed == restoredCount ||
                    (completed > restoredCount && (batch.count >= 8 || lastPublish.duration(to: .now) >= .milliseconds(500))) {
                    indexedPages.merge(batch) { _, new in new }
                    if !starts.isEmpty { chapterPageStarts += starts }
                    batch.removeAll(keepingCapacity: true)
                    starts.removeAll(keepingCapacity: true)
                    lastPublish = .now
                    if let cacheKey, completed > restoredCount {
                        await EBookPageIndexCache.shared.save(entries, for: cacheKey)
                    }
                }
                #else
                indexedPages[section] = indexed
                chapterPageStarts += titleStarts
                #endif
                if let image = pagination.illustration, let finalLeaves = chapter.pageLeaves.last,
                   let offset = chapter.sourceOffset(forLeaf: finalLeaves.lowerBound) {
                    sharedLeafNumbers[image.section] = chapterStart + finalLeaves.lowerBound + image.leaf
                    illustrationHosts[image.section] = Address(section: section, offset: offset)
                }
                firstPage += chapter.leafCount - (sharedLeaf == nil ? 0 : 1)
                if let continuation = pagination.continuation {
                    if illustrationHost == nil {
                        sharedLeafNumbers[continuation] = firstPage - 1
                    }
                }
            }
        }
        progressPagination = (id, configuration, task)
    }

    var showsTwoPages: Bool {
        guard ready, let layout else { return false }
        if fixed { return fixedSpread?.plan.sections.count == 2 }
        return layout.configuration.columnCount == 2
    }

    var ebookFooter: ReaderEbookFooterPosition? {
        guard ready, let position = ebookPosition, let address, let layout else { return nil }
        let previousPage = previousEbookPage
        let nextPage = nextEbookPage
        if case .pages(let range, let count) = position.label {
            let chapterStarts = sectionTitleEntries.keys.compactMap { fixedPageNumber(for: $0) }.sorted()
            return .init(pages: fixedFooterPages(for: address.section), count: count,
                         previousPage: previousPage, nextPage: nextPage,
                         pagesRemaining: ReaderEbookPosition.remainingPages(after: range.upperBound + 1, count: count,
                                                              starts: chapterStarts))
        }
        var footer = ReaderEbookFooterPosition(placeholder: usesFixedPageNumbers ? position.previewTitle : position.description,
                                              previousPage: previousPage, nextPage: nextPage)
        guard let count = ebookPageCount else { return footer }
        let slots: [ReaderEbookFooterPosition.Page]
        if fixed {
            slots = fixedFooterPages(for: address.section)
        } else {
            guard let chapter = indexedPages[layout.chapter.spineIndex],
                  chapter.chapter.pageLeaves.indices.contains(pageIndex) else { return footer }
            let centers = layout.positionPageCenters(onPage: pageIndex)
            let numbers = chapter.chapter.pageLeaves[pageIndex].map { chapter.firstPage + $0 }
            if numbers.count == centers.count {
                slots = zip(numbers, centers).map { .init(number: $0.0, center: $0.1) }
            } else {
                // A joined illustration shares its page with an earlier section. Its continuation
                // may have been indexed only under the section that owns the text.
                let primary = layout.positionPageCenters(onPage: pageIndex, includesContinuation: false)
                guard numbers.count == primary.count else { return footer }
                slots = centers.compactMap { center in
                    if let index = primary.firstIndex(of: center) {
                        return .init(number: numbers[index], center: center)
                    }
                    guard let continuation = visibleContinuation,
                          let following = indexedPages[continuation.layout.chapter.spineIndex] else { return nil }
                    return .init(number: following.firstPage, center: center)
                }
            }
        }
        guard let end = slots.map(\.number).max() else { return footer }
        footer.count = count
        footer.pages = slots
        footer.pagesRemaining = ReaderEbookPosition.remainingPages(after: end, count: count, starts: chapterPageStarts)
        return footer
    }

    var ebookPageCount: Int? {
        guard ready, let sections = continuousSpine?.linear, let last = sections.last else { return nil }
        if usesFixedPageNumbers { return sections.count }
        guard let indexed = indexedPages[last] else { return nil }
        return indexed.firstPage + indexed.chapter.leafCount - 1
    }

    private func fixedFooterPages(for section: Int) -> [ReaderEbookFooterPosition.Page] {
        if let geometry = fixedSpread?.geometry {
            return geometry.slots.compactMap { slot in
                ebookPage(section: slot.section, offset: 0).map { .init(number: $0, center: slot.rect.midX / geometry.canvas.width) }
            }
        }
        guard let number = ebookPage(section: section, offset: 0) else { return [] }
        return [.init(number: number, center: 0.5)]
    }

    private func ebookPage(_ address: Address) -> Int? {
        ebookPage(section: address.section, offset: address.offset)
    }

    private func ebookPage(section: Int, offset: Int?) -> Int? {
        if usesFixedPageNumbers { return fixedPageNumber(for: section) }
        guard let chapter = indexedPages[section] else { return nil }
        if chapter.chapter.leafCount == 1 { return chapter.firstPage }
        return offset.flatMap(chapter.chapter.leafIndex(at:)).map { chapter.firstPage + $0 }
    }

    private func fixedPageNumber(for section: Int) -> Int? {
        guard let spine = continuousSpine else { return nil }
        let index = spine.insertionIndex(for: section)
        guard spine.linear.indices.contains(index), spine.linear[index] == section else { return nil }
        return index + 1
    }

    func pageNumber(for entry: ReaderReflowOutlineItem) -> Int? {
        guard let href = entry.href, let destination = destinations[href], let section = section(for: destination) else {
            return nil
        }
        let offset = indexedPages[section]?.chapter.titles.first(where: { $0.navigationID == entry.id })?.offset
        return ebookPage(section: section, offset: offset)
    }

    func pageNumber(for location: ReaderLocation) -> Int? {
        guard let section = section(for: location) else { return nil }
        return ebookPage(section: section, offset: indexedAddress(of: location, section: section)?.offset)
    }

    func showsBookmark(_ location: ReaderLocation) -> Bool {
        guard ready, let layout, location.publicationRevision == nil || location.publicationRevision == revision,
              let section = section(for: location) else { return false }
        if fixed {
            return fixedSpread?.plan.sections.contains(section) ?? (layout.chapter.spineIndex == section)
        }
        if layout.followingIllustrationSection == section, pageIndex == layout.pages.count - 1 { return true }

        let onPrimaryPage = layout.chapter.spineIndex == section
        guard let candidate = onPrimaryPage ? layout : visibleContinuation?.layout,
              candidate.chapter.spineIndex == section else { return false }
        return bookmarkOffset(location, in: candidate, page: onPrimaryPage ? pageIndex : 0) != nil
    }

    private func bookmarkOffset(_ location: ReaderLocation, in layout: EBookLayout, page: Int) -> Int? {
        let offset: Int
        if let exact = resolved(location, in: layout.chapter) {
            offset = exact.offset
        } else if let fraction = location.sectionProgression, (0...1).contains(fraction) {
            offset = Int((fraction * Double(layout.chapter.text.length)).rounded())
        } else {
            return nil
        }
        return layout.pageIndex(forLogicalOffset: offset) == page ? offset : nil
    }

    func bookmarkLocation(for leaf: EBookLayout.BookmarkLeaf, in layout: EBookLayout) -> ReaderLocation? {
        guard let package, package.spine.indices.contains(leaf.section) else { return nil }
        let spine = package.spine[leaf.section]
        if layout.chapter.isFixedPage {
            return fixedPointLocation(on: layout.chapter, point: .init(x: 0.5, y: 0.5), in: package, atEnd: false)
        }
        var location: ReaderLocation?
        if leaf.section == layout.chapter.spineIndex {
            location = EBookAnchor.location(in: layout.chapter, range: leaf.start..<leaf.start, revision: revision,
                                                 spineID: spine.resource.id, sectionCount: package.spine.count)
        }
        if location == nil, leaf.start == 0, leaf.end == 0 {
            location = .init(resource: spine.resource.reference?.path, spineID: spine.resource.id, publicationRevision: revision,
                             progression: Double(leaf.section) / Double(package.spine.count), sectionProgression: 0)
        }
        location?.chapterPath = chapterPathBySection[leaf.section]
        return location
    }

    /// Resolve each anchor once, even when two leaves share the same chapter.
    func bookmarkIDs(on leaves: [EBookLayout.BookmarkLeaf], in layout: EBookLayout,
                     page: Int, bookmarks: [ReaderBookmark]) -> [EBookLayout.BookmarkLeaf: Set<String>] {
        guard !leaves.isEmpty, !bookmarks.isEmpty else { return [:] }
        let chapter = layout.chapter
        var result: [EBookLayout.BookmarkLeaf: Set<String>] = [:]
        for bookmark in bookmarks {
            let location = bookmark.location
            guard location.publicationRevision == nil || location.publicationRevision == revision,
                  let section = section(for: location), leaves.contains(where: { $0.section == section }) else { continue }
            if chapter.isFixedPage || section != chapter.spineIndex {
                for leaf in leaves where leaf.section == section { result[leaf, default: []].insert(bookmark.id) }
                continue
            }
            guard let offset = bookmarkOffset(location, in: layout, page: page) else { continue }
            for leaf in leaves where leaf.section == section && offset >= leaf.start {
                if offset < leaf.end || offset == leaf.end && leaf.end == chapter.text.length {
                    result[leaf, default: []].insert(bookmark.id)
                }
            }
        }
        return result
    }

    func chapterTitle(for location: ReaderLocation) -> String? {
        guard let section = section(for: location) else { return nil }
        return chapterTitle(section: section, offset: indexedAddress(of: location, section: section)?.offset)
    }

    var currentChapterTitle: String? {
        address.flatMap { chapterTitle(section: $0.section, offset: $0.offset) } ?? progress?.chapter
    }

    private func chapterTitle(section: Int, offset: Int?) -> String? {
        if let offset, let titles = indexedPages[section]?.chapter.titles,
           let heading = titles.last(where: { $0.offset <= offset }) { return heading.title }
        return sectionTitleEntries[section]?.first?.title ?? precedingSectionTitles[section]
    }

    func searchResultDetails(for hit: ReaderSearchHit, offset: Int?) -> (chapter: String, page: Int?) {
        let title = chapterTitle(section: hit.unit, offset: offset)
            ?? String(appLocalized: "Section \(hit.unit + 1)")
        let page = ebookPage(section: hit.unit, offset: offset)
        return (title, page)
    }

    func searchResultOffset(for hit: ReaderSearchHit) async -> Int? {
        guard let chapter = try? await chapter(for: hit.unit), let target = chapter.searchTarget(for: hit) else {
            return nil
        }
        switch target {
        case .body(let range): return range.lowerBound
        case .ruby(let match): return match.base.lowerBound
        }
    }

    private func indexedAddress(of location: ReaderLocation, section: Int) -> Address? {
        guard location.publicationRevision == nil || location.publicationRevision == revision else { return nil }
        if let chapter, chapter.spineIndex == section, let exact = resolved(location, in: chapter) { return exact }
        guard let fraction = location.sectionProgression, (0...1).contains(fraction),
              let indexed = indexedPages[section] else { return nil }
        let offset = Int((fraction * Double(indexed.chapter.length)).rounded())
        return Address(section: section, offset: offset)
    }

    var ebookPosition: ReaderEbookPosition? {
        guard !showingVirtualCover else { return nil }
        guard ready, let progress, let index = progress.sectionIndex, let count = progress.sectionCount, count > 0 else {
            return nil
        }
        if usesFixedPageNumbers, let spine = continuousSpine {
            if let page = fixedEbookPosition(at: index, spread: fixedSpread?.plan) { return page }
            let preceding = max(0, spine.insertionIndex(for: index) - 1)
            let fraction = ReaderEbookPosition.fixedPosition(preceding...preceding, count: spine.linear.count).fraction
            let title = sectionTitleEntries[index]?.first?.title ?? String(appLocalized: "Supplementary page")
            return .init(fraction: fraction, label: .section(title: title, index: index, count: count), authoredPage: progress.page)
        }
        guard let fraction = progress.fraction, fraction.isFinite else { return nil }
        return .init(fraction: fraction, label: .section(title: progress.chapter ?? sectionTitleEntries[index]?.first?.title,
                                                        index: index, count: count),
                     renderedPage: address.flatMap(ebookPage), authoredPage: progress.page,
                     countsPages: countingPages)
    }

    func prepareEbookPreview(_ fraction: Double?) {
        guard !usesFixedPageNumbers, let fraction, let package, let pagination = progressPagination,
              let target = progressSource(at: fraction, count: package.spine.count),
              indexedPages[target.section] == nil else {
            cancelEbookPreview()
            return
        }
        let section = target.section
        guard previewPagination?.section != section else { return }
        cancelEbookPreview()
        previewPagination = (section, .pending)
        let id = UUID()
        let titles = sectionTitleEntries[section] ?? []
        let task = Task { [weak self, readingLease] in
            let pages = try? await self?.readProgressPages(section, in: package, configuration: pagination.configuration,
                                                          titles: titles, lease: readingLease)
            guard !Task.isCancelled, let self, preparingPreviewPages?.id == id else { return }
            preparingPreviewPages = nil
            previewPagination = (section, pages.map { .available($0.pages) } ?? .unavailable)
        }
        preparingPreviewPages = (id, task)
    }

    private func cancelEbookPreview() {
        preparingPreviewPages?.task.cancel()
        preparingPreviewPages = nil
        previewPagination = nil
    }

    func previewEbookPosition(_ fraction: Double) -> ReaderEbookPosition? {
        guard ready, let count = package?.spine.count, count > 0 else { return nil }
        if usesFixedPageNumbers {
            guard let sections = continuousSpine?.linear,
                  let page = ReaderEbookPosition.fixedPage(at: fraction, count: sections.count) else { return nil }
            let index = sections[page]
            return fixedEbookPosition(at: index, spread: spreadPlan(at: index))
        }
        guard let target = progressSource(at: fraction, count: count) else { return nil }
        let indexed = indexedPages[target.section]
        let preview = previewPagination?.section == target.section ? previewPagination?.result : nil
        let previewChapter: ReaderEbookPosition.ChapterPages?
        if case .available(let pages) = preview { previewChapter = pages } else { previewChapter = nil }
        let chapter = indexed?.chapter ?? previewChapter
        let isCounting = switch preview {
        case .pending: indexed == nil
        case .unavailable, .available: false
        case nil: countingPages
        }
        let offset = target.textOffset(length: chapter?.length ?? 0)
        let title = chapter?.titles.last { $0.offset <= offset }?.title
            ?? (chapter == nil ? sectionTitleEntries[target.section]?.first?.title : nil)
            ?? precedingSectionTitles[target.section] ?? sectionTitleEntries[target.section]?.first?.title
        let page = chapter?.leafIndex(at: offset)
        return .init(fraction: min(1, max(0, fraction)),
                     label: .section(title: title, index: target.section, count: count),
                     renderedPage: indexed.flatMap { entry in page.map { entry.firstPage + $0 } },
                     chapterPage: page.map { $0 + 1 },
                     countsPages: isCounting)
    }

    private func fixedEbookPosition(at index: Int, spread: EBookSpread?) -> ReaderEbookPosition? {
        guard let sections = continuousSpine?.linear, let number = fixedPageNumber(for: index) else { return nil }
        let count = sections.count
        let numbers = spread?.sections.compactMap { fixedPageNumber(for: $0) } ?? [number]
        let first = (numbers.first ?? number) - 1
        let last = (numbers.last ?? number) - 1
        var position = ReaderEbookPosition.fixedPosition(first...last, count: count)
        position.chapterTitle = sectionTitleEntries[index]?.first?.title ?? precedingSectionTitles[index]
            ?? String(appLocalized: "Section \(number) of \(count)")
        return position
    }

    private func progressSource(at fraction: Double, count: Int) -> ReaderEbookPosition.SourcePosition? {
        guard let linear = continuousSpine?.linear else { return nil }
        return ReaderEbookPosition.sourcePosition(at: fraction, sectionCount: count, linear: linear)
    }

    func jumpToEbookPage(_ index: Int) {
        guard let count = ebookPageCount, (0..<count).contains(index), let sections = continuousSpine?.linear else { return }
        let destination: Address
        if usesFixedPageNumbers {
            destination = Address(section: sections[index])
        } else {
            let number = index + 1
            guard let section = sections.first(where: { section in
                guard let entry = indexedPages[section] else { return false }
                return number >= entry.firstPage && number - entry.firstPage < entry.chapter.leafCount
            }), let entry = indexedPages[section], let offset = entry.chapter.sourceOffset(forLeaf: number - entry.firstPage) else { return }
            if number == entry.firstPage, let host = entry.illustrationHost {
                destination = host
            } else {
                destination = Address(section: section, offset: offset)
            }
        }
        jumpToReadingPosition { _ in destination }
    }

    enum ChapterJump { case previous, next, beginning, end }

    private func chapterOffsets(in chapter: EBookChapter) -> [Int] {
        guard !chapter.isFixedPage, let entries = sectionTitleEntries[chapter.spineIndex] else { return [0] }
        let offsets = Set(entries.compactMap { chapter.offset(for: $0.reference) })
        return offsets.isEmpty ? [0] : offsets.sorted()
    }

    private var chapterSectionIndex: Int? {
        guard let address else { return nil }
        return chapterSections.lastIndex { $0 <= address.section }
    }

    var chapterNavigation: (hasPrevious: Bool, hasNext: Bool)? {
        guard let index = chapterSectionIndex, let address, let chapter = readingChapter else { return nil }
        let section = chapterSections[index]
        if section != address.section {
            return (index > 0 || (sectionTitleEntries[section]?.count ?? 0) > 1, index + 1 < chapterSections.count)
        }
        let offsets = chapterOffsets(in: chapter)
        let current = offsets.lastIndex { $0 <= address.offset } ?? 0
        return (index > 0 || current > 0, index + 1 < chapterSections.count || current + 1 < offsets.count)
    }

    func jumpChapter(_ direction: ChapterJump) {
        jumpToReadingPosition { session in
            guard let index = session.chapterSectionIndex, let address = session.address,
                  let linear = session.continuousSpine?.linear else { return nil }
            let sections = session.chapterSections
            let section = sections[index]
            let source = try await session.chapter(for: section)
            let offsets = session.chapterOffsets(in: source)
            let current = offsets.lastIndex { section < address.section || $0 <= address.offset } ?? 0
            let following = sections.indices.contains(index + 1) ? sections[index + 1] : nil
            switch direction {
            case .beginning:
                return Address(section: section, offset: offsets[current])
            case .previous:
                if current > 0 { return Address(section: section, offset: offsets[current - 1]) }
                guard index > 0 else { return nil }
                let previous = try await session.chapter(for: sections[index - 1])
                return Address(section: previous.spineIndex, offset: session.chapterOffsets(in: previous).last ?? 0)
            case .next:
                if current + 1 < offsets.count { return Address(section: section, offset: offsets[current + 1]) }
                guard let following else { return nil }
                let next = try await session.chapter(for: following)
                return Address(section: following, offset: session.chapterOffsets(in: next).first ?? 0)
            case .end:
                let localEnd = offsets.indices.contains(current + 1) ? offsets[current + 1] : nil
                let last = localEnd == nil ? linear.last { $0 < (following ?? Int.max) } ?? section : section
                let target = try await session.chapter(for: last)
                guard !target.isFixedPage else { return Address(section: last) }
                let text = target.text.string as NSString
                let lower = last == section ? offsets[current] : 0
                let upper = localEnd ?? text.length
                let match = text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                                  options: .backwards, range: NSRange(lower..<upper))
                let offset = match.location == NSNotFound ? lower : text.rangeOfComposedCharacterSequence(at: match.location).location
                return Address(section: last, offset: offset)
            }
        }
    }

    private func jumpToReadingPosition(_ resolve: @escaping @MainActor (EBookSession) async throws -> Address?) {
        if selectionTurning { cancelSpineSelection() }
        enqueue { session, token, restoration in
            guard let destination = try await resolve(session) else { return }
            guard session.address != destination,
                  let confirmed = try await session.moveAndConfirm(to: destination, token: token,
                                                                   restoration: restoration) else { return }
            session.recordJump(confirmed)
            session.publish(reading: true)
        }
    }

    func seekEbookPosition(_ fraction: Double) {
        guard ready, let count = package?.spine.count else { return }
        let target: ReaderEbookPosition.SourcePosition
        if usesFixedPageNumbers {
            guard let sections = continuousSpine?.linear,
                  let page = ReaderEbookPosition.fixedPage(at: fraction, count: sections.count) else { return }
            let index = sections[page]
            let group = spreadPlan(at: index)?.sections ?? [index]
            guard let first = group.first, let section = address?.section, !group.contains(section) else { return }
            target = .init(section: first, fractionInSection: 0)
        } else {
            guard let destination = progressSource(at: fraction, count: count) else { return }
            target = destination
        }
        if selectionTurning { cancelSpineSelection() }
        enqueue { session, token, restoration in
            let chapter = try await session.chapter(for: target.section)
            let offset = chapter.isFixedPage ? 0 : target.textOffset(in: chapter.text.string)
            let destination = Address(section: target.section, offset: offset)
            guard session.address != destination else { return }
            guard let confirmed = try await session.moveAndConfirm(to: destination, chapter: chapter, token: token,
                                                                   restoration: restoration) else { return }
            session.recordJump(confirmed)
            session.publish(reading: true)
        }
    }

    func navigate(_ direction: String, _ value: String) {
        switch direction {
        case "previous": turn(forward: false)
        case "next": turn(forward: true)
        case "back": moveInHistory(.back)
        case "forward": moveInHistory(.forward)
        case "location":
            if let target = destinations[value] {
                let index = regionsEntries.firstIndex { $0.item.href == value }
                open(target, panel: index.flatMap { panelStep(at: $0) }, companion: index.flatMap { regionsEntries[$0].companionTarget })
            }
        default: break
        }
    }

    private func moveInHistory(_ direction: ReaderEbookHistory<Address>.Direction) {
        guard history.canMove(direction), address != nil else { return }
        let startsQueue = history.nextRequest == nil
        if startsQueue {
            if selectionTurning { cancelSpineSelection() }
            cancelNavigation()
        }
        history.enqueue(direction)
        guard startsQueue else { return }
        let id = navigationID
        let restoration = restorationID
        navigationTask = Task { [weak self] in await self?.finishHistoryMoves(token: id, restoration: restoration) }
    }

    private func finishHistoryMoves(token: UUID, restoration: UUID) async {
        while navigationID == token, !Task.isCancelled, history.nextRequest != nil {
            guard restorationID == restoration else { history.cancelRequests(); break }
            var previous: Address?
            if let target = history.destination {
                do {
                    previous = try await moveAndConfirm(to: target, token: token, restoration: restoration)?.origin
                } catch is CancellationError {
                    // Only a visible destination transfers an item between the two stacks.
                } catch {
                    if navigationID == token, restorationID == restoration, !Task.isCancelled {
                        positionError = error.localizedDescription
                    }
                }
            }
            guard navigationID == token, !Task.isCancelled else { return }
            guard restorationID == restoration else { history.cancelRequests(); break }
            history.finishRequest(from: previous)
            if previous != nil { publish(reading: true) }
        }
        if navigationID == token {
            if restorationID == restoration { restorePendingJumpOrigin() }
            navigationTask = nil
        }
    }

    private func pageRegion(for target: EBookReference, in chapter: EBookChapter) throws -> CGRect? {
        guard chapter.isFixedPage, let package else { return nil }
        guard let fragment = target.fragment else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        if EBookPageRegion.svgElementID(fragment) != nil {
            if viewport.width < 1 || viewport.height < 1 {
                guard let authorSize = try EBookLayout.fixedDimensions(chapter, in: package, viewport: viewport.bookSize) else { return nil }
                var settings = layoutConfiguration
                settings.viewport = authorSize
                let intrinsic = try EBookLayout(package: package, chapter: chapter, configuration: settings)
                return intrinsic.fixedRegion(for: fragment)?.platformRect
            }
            let (sizingLayout, _) = try layout(for: chapter, package: package, plan: nil)
            return sizingLayout.fixedRegion(for: fragment)?.platformRect
        }
        guard let parsed = EBookPageRegion(fragment),
              let size = try EBookLayout.fixedDimensions(chapter, in: package, viewport: viewport.bookSize) else { return nil }
        return parsed.normalized(in: size)?.platformRect
    }

    private func resolvePanelRegion(_ target: EBookReference, in chapter: EBookChapter, companion: EBookReference?)
        async throws -> (region: CGRect, spread: EBookSpreadRegion?, companion: EBookChapter?)? {
        guard let region = try pageRegion(for: target, in: chapter) else { return nil }
        guard let companion else { return (region, nil, nil) }
        let section = chapter.spineIndex
        guard let package, let other = self.section(for: companion), section != other else { return nil }
        let lower = min(section, other)
        let upper = max(section, other)
        guard package.spine[section].isLinear, package.spine[other].isLinear,
              package.spine[(lower + 1)..<upper].allSatisfy({ !$0.isLinear }) else { return nil }
        let firstSide = EBookSpread.side(for: package.spine[section].properties)
        let secondSide = EBookSpread.side(for: package.spine[other].properties)
        guard firstSide != .center, secondSide != .center, firstSide == nil || firstSide != secondSide else { return nil }
        let firstOnLeft = if let firstSide { firstSide == .left }
            else if let secondSide { secondSide == .right }
            else { (section < other) != (package.readingDirection == "rtl") }
        let plan = EBookSpread(left: firstOnLeft ? section : other, right: firstOnLeft ? other : section, joinsArtwork: true)
        let second = try await self.chapter(for: other)
        try Task.checkCancellation()
        guard let secondRegion = try pageRegion(for: companion, in: second) else { return nil }
        return (region, EBookSpreadRegion(plan: plan, regions: [section: region, other: secondRegion]), second)
    }

    private func resolveSavedPanel(_ location: ReaderLocation, in active: EBookChapter)
        async throws -> (address: Address, companion: EBookChapter?)? {
        guard active.isFixedPage, location.publicationRevision == revision, let saved = location.epubPanel,
              let index = regionsEntries.firstIndex(where: { $0.panelLocator == saved.locator }),
              let panel = panelStep(at: index, detailed: saved.detailed) else { return nil }
        let entry = regionsEntries[index]
        guard let section = entry.section, let target = entry.target else { return nil }
        do {
            let first = if section == active.spineIndex { active } else { try await chapter(for: section) }
            guard let area = try await resolvePanelRegion(target, in: first, companion: entry.companionTarget) else { return nil }
            try Task.checkCancellation()
            let point: ReaderPagePoint
            let companion: EBookChapter?
            if let spread = area.spread {
                guard let region = spread.regions[active.spineIndex] else { return nil }
                point = EBookPageRegion.center(of: region.bookRect)
                companion = section == active.spineIndex ? area.companion : first
            } else {
                guard section == active.spineIndex else { return nil }
                point = EBookPageRegion.center(of: area.region.bookRect)
                companion = nil
            }
            return (Address(section: active.spineIndex, point: point, region: area.spread == nil ? area.region : nil,
                            panel: panel, spreadRegion: area.spread), companion)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func open(_ target: EBookReference, originatingSection: Int? = nil, panel: PanelStep? = nil,
                      companion: EBookReference? = nil) {
        if selectionTurning { cancelSpineSelection() }
        enqueue { session, token, restoration in
            guard restoration == session.restorationID else { return }
            guard let index = session.section(for: target, originatingSection: originatingSection) else {
                session.showMissingPosition()
                return
            }
            let chapter = try await session.chapter(for: index)
            try Task.checkCancellation()
            guard token == session.navigationID, restoration == session.restorationID else { return }
            let destination: Address
            let fragment: EBookChapter.Element?
            let loadedCompanion: EBookChapter?
            if panel != nil || (chapter.isFixedPage && target.fragment.map(EBookPageRegion.isSelector) == true) {
                guard let area = try await session.resolvePanelRegion(target, in: chapter, companion: companion) else {
                    if token == session.navigationID, restoration == session.restorationID { session.showMissingPosition() }
                    return
                }
                guard token == session.navigationID, restoration == session.restorationID else { return }
                destination = Address(section: index, point: EBookPageRegion.center(of: area.region.bookRect),
                                      region: area.spread == nil ? area.region : nil, panel: panel, spreadRegion: area.spread)
                fragment = nil
                loadedCompanion = area.companion
            } else {
                guard let offset = chapter.offset(for: target) else { session.showMissingPosition(); return }
                fragment = chapter.isFixedPage ? chapter.navigationElement(for: target) : nil
                let pointsToText = chapter.isFixedPage && fragment == nil && target.fragment?.hasPrefix("epubcfi(") == true
                destination = Address(section: index, offset: offset, pointsToText: pointsToText)
                loadedCompanion = nil
            }
            guard let confirmed = try await session.moveAndConfirm(to: destination, chapter: chapter, token: token,
                                                                   restoration: restoration, fixedFragment: fragment,
                                                                   companion: loadedCompanion) else { return }
            session.recordJump(confirmed)
            session.publish(reading: true)
        }
    }

    @discardableResult
    func goToAnchor(_ location: ReaderLocation, recordsReading: Bool) async -> ReaderLocation? {
        await openSavedLocation(location, recordsReading: recordsReading, allowsApproximation: false)
    }

    func resumeReading(at location: ReaderLocation) async -> ReaderLocation? {
        await openSavedLocation(location, recordsReading: false, allowsApproximation: true)
    }

    private func openSavedLocation(_ location: ReaderLocation, recordsReading: Bool,
                                   allowsApproximation: Bool) async -> ReaderLocation? {
        guard ready, let package else { showMissingPosition(); return nil }
        showingVirtualCover = false
        let index = section(for: location)
        guard index != nil || (allowsApproximation && location.epubRangeEnd == nil) else {
            showMissingPosition()
            return nil
        }
        if selectionTurning { cancelSpineSelection() }
        cancelNavigation()
        let token = navigationID
        let restoreID = restorationID
        defer {
            if navigationID == token, restorationID == restoreID { restorePendingJumpOrigin() }
        }
        do {
            let anchor: Address
            let selectedRange: Range<Int>?
            let loaded: EBookChapter?
            var companion: EBookChapter?
            let approximate: Bool
            if location.epubRangeEnd != nil {
                let span = try await resolveSpineSelection(location)
                try Task.checkCancellation()
                guard token == navigationID, restoreID == restorationID else { return nil }
                guard let span else { showMissingPosition(); return nil }
                anchor = Address(section: span.start.section, offset: span.start.offset)
                selectedRange = nil
                loaded = nil
                approximate = false
            } else {
                let mapped: EBookChapter? = if let index { try await chapter(for: index) } else { nil }
                try Task.checkCancellation()
                guard token == navigationID, restoreID == restorationID else { return nil }
                if let mapped, let resolved = resolved(location, in: mapped) {
                    let restoredPanel = try await resolveSavedPanel(location, in: mapped)
                    try Task.checkCancellation()
                    guard token == navigationID, restoreID == restorationID else { return nil }
                    anchor = restoredPanel?.address ?? resolved
                    selectedRange = restoredPanel == nil ? EBookAnchor.resolve(location, in: mapped, revision: revision) : nil
                    companion = restoredPanel?.companion
                    loaded = mapped
                    approximate = false
                } else if allowsApproximation,
                          let source = approximateReadingSource(location, in: mapped, sectionCount: package.spine.count) {
                    let chapter = if let mapped, mapped.spineIndex == source.section { mapped }
                        else { try await chapter(for: source.section) }
                    let offset = chapter.isFixedPage ? 0 : source.textOffset(in: chapter.text.string)
                    anchor = Address(section: source.section, offset: offset)
                    selectedRange = nil
                    loaded = chapter
                    approximate = true
                } else {
                    showMissingPosition()
                    return nil
                }
            }
            guard let confirmed = try await moveAndConfirm(to: anchor, chapter: loaded, token: token,
                                                           restoration: restoreID, companion: companion) else { return nil }
            if let selectedRange, !selectedRange.isEmpty { selection = selectedRange }
            recordJump(confirmed)
            if approximate {
                publish(reading: false)
                positionError = String(appLocalized: "Opened near the saved reading position. Its original anchor was kept.")
                return nil
            }
            return publish(reading: recordsReading, notifyingLocation: recordsReading)
        } catch is CancellationError { return nil }
        catch {
            if token == navigationID, restoreID == restorationID, !Task.isCancelled {
                positionError = error.localizedDescription
            }
            return nil
        }
    }

    private func chapter(for index: Int) async throws -> EBookChapter {
        if let chapter = retainedChapter(for: index) { return chapter }
        guard let chapterLoader else { throw CancellationError() }
        return try await chapterLoader.chapter(at: index)
    }

    private func retainedChapter(for index: Int) -> EBookChapter? {
        if let chapter, chapter.spineIndex == index { return chapter }
        if let companionChapter, companionChapter.spineIndex == index { return companionChapter }
        if let retained = recentPageLayouts.first(where: { $0.chapter.spineIndex == index }) { return retained.chapter }
        return fixedSpread?.layouts[index]?.chapter ?? continuousCache[index]?.chapter
    }

    private func section(for position: ReaderLocation, allowsChapterPath: Bool = true) -> Int? {
        guard let package else { return nil }
        if position.spineID?.hasPrefix("epub-spine:") == true {
            return package.fixedSection(for: position, revision: revision)
        }
        let resource = position.resource.map { $0.precomposedStringWithCanonicalMapping }
        var resourceIndices = resource.flatMap { path in
            spineByPath[path] ?? path.removingPercentEncoding.flatMap { spineByPath[$0.precomposedStringWithCanonicalMapping] }
        }
        if let savedRevision = position.publicationRevision, savedRevision != revision {
            // OPF identifiers and CFI package steps belong to the edition that wrote the anchor.
            // Only a uniquely identified resource can scope quotation matching in another edition.
            guard package is EPUBPackage, let resourceIndices, resourceIndices.count == 1 else { return nil }
            return resourceIndices[0]
        }
        if resourceIndices == nil, position.publicationRevision == revision,
           let resource, !EBookAnchor.normalize(position.quote ?? "").isEmpty {
            let sections = navigationSections(for: resource)
            let decoded = sections.isEmpty ? resource.removingPercentEncoding : nil
            resourceIndices = Array(decoded.map(navigationSections(for:)) ?? sections)
        }
        // A catalogue path can recover a chapter, but only the original text can verify its anchor.
        let chapterPath: [String]?
        if allowsChapterPath, position.publicationRevision == revision, position.epubRangeEnd == nil,
           let quote = position.quote, !EBookAnchor.normalize(quote).isEmpty,
           let stored = position.chapterPath, stored.utf16.count <= 1024 {
            chapterPath = try? JSONDecoder().decode([String].self, from: Data(stored.utf8))
        } else {
            chapterPath = nil
        }
        let mapped = chapterPath.flatMap { sectionByChapterPath[$0] }
        let spineIndices = position.spineID.flatMap { spineByID[$0] }
        if package is KF8ReflowPublication || package is MOBI6Publication,
           let spineID = position.spineID, spineID.hasPrefix("kf8:") || spineID.hasPrefix("mobi6:") {
            if let spineIndices, spineIndices.count == 1 { return spineIndices[0] }
            if spineIndices == nil, chapterPath == nil { return nil }
        }
        if let selector = position.selector, let cfi = EPUBCFI(selector), let index = section(for: cfi) {
            // Old package steps can still parse after moving to a different chapter.
            if chapterPath == nil || mapped == index || spineIndices?.contains(index) == true
                || resourceIndices?.contains(index) == true { return index }
        }
        if let spineIndices, spineIndices.count == 1 { return spineIndices[0] }
        if let resourceIndices, resourceIndices.count == 1 { return resourceIndices[0] }
        return mapped
    }

    private func section(for cfi: EPUBCFI) -> Int? {
        guard let package, let index = spineByPackageSteps[cfi.package.map(\.index)],
              cfi.matchesPackage(package.spine[index].cfiSteps) else { return nil }
        return index
    }

    private func section(for target: EBookReference, originatingSection: Int? = nil) -> Int? {
        if let epub = package as? EPUBPackage, target.path == epub.path {
            return target.fragment.flatMap(EPUBCFI.init).flatMap { section(for: $0) }
        }
        let indices = navigationSections(for: target.path)
        // A link within a reused document stays in the occurrence it was tapped in.
        if let originatingSection, indices.contains(originatingSection) { return originatingSection }
        return indices.count == 1 ? indices.first : nil
    }

    private func navigationSections(for path: String) -> Set<Int> {
        let key = path.precomposedStringWithCanonicalMapping
        if let direct = spineByPath[key] { return Set(direct) }
        guard let epub = package as? EPUBPackage else { return [] }
        var sections: Set<Int> = []
        for id in epub.fallbackSourceIDs(for: key) { sections.formUnion(spineByID[id] ?? []) }
        return sections
    }

    private func resolved(_ location: ReaderLocation, in chapter: EBookChapter) -> Address? {
        if chapter.standaloneIllustration != nil, location.publicationRevision == revision,
           location.selector == nil, location.quote == nil, location.sectionProgression == 0,
           section(for: location) == chapter.spineIndex {
            return Address(section: chapter.spineIndex)
        }
        let point = location.pagePoint.flatMap { point in
            chapter.isFixedPage && (location.publicationRevision == nil || location.publicationRevision == revision)
                && (0...1).contains(point.x) && (0...1).contains(point.y) ? point : nil
        }
        let legacyKindlePage = package is KF8ReflowPublication && location.publicationRevision == revision
            && location.spineID == nil && location.resource == chapter.reference.path
            && location.selector == "epubcfi(/6/\((chapter.spineIndex + 1) * 2))"
        if let point, location.quote == nil, location.selector == nil || legacyKindlePage {
            guard section(for: location) == chapter.spineIndex else { return nil }
            return Address(section: chapter.spineIndex, point: point)
        }
        guard let range = EBookAnchor.resolve(location, in: chapter, revision: revision) else { return nil }
        // Older fixed-page positions can combine a verified caret in SVG metadata and a saved page point.
        let fallback: ReaderPagePoint? = if let point, range.isEmpty, location.publicationRevision == revision,
            location.resource == chapter.reference.path, location.progression != nil, location.sectionProgression != nil,
            EBookAnchor.resolve(location, in: chapter, revision: revision, requiringExactAnchor: true) == range {
            point
        } else { nil }
        return Address(section: chapter.spineIndex, offset: range.lowerBound, pointsToText: true, fixedViewportFallback: fallback)
    }

    private func presentationAddress(_ address: Address, in layout: EBookLayout) -> Address {
        guard let fallback = address.fixedViewportFallback else { return address }
        if layout.fixedTextPoint(for: address.offset, onPage: 0) == nil {
            return Address(section: address.section, point: fallback)
        }
        var textAddress = address
        textAddress.fixedViewportFallback = nil
        return textAddress
    }

    private func approximateReadingSource(_ position: ReaderLocation?, in chapter: EBookChapter?, sectionCount: Int)
        -> ReaderEbookPosition.SourcePosition? {
        if let chapter, !chapter.isFixedPage, let fraction = position?.sectionProgression, (0...1).contains(fraction) {
            return .init(section: chapter.spineIndex, fractionInSection: fraction)
        }
        guard let fraction = position?.progression, (0...1).contains(fraction) else { return nil }
        return progressSource(at: fraction, count: sectionCount)
    }

    private func showMissingPosition() {
        positionError = String(appLocalized: "This saved position could not be located. Its original anchor was kept.")
    }

    @discardableResult
    private func publish(reading: Bool, notifyingLocation: Bool = true, fixedViewport: CGRect? = nil) -> ReaderLocation? {
        if reading { pendingJumpOrigin = nil }
        guard let address, let package, let chapter = readingChapter, let layout else { return nil }
        let point = fixedPagePoint
        func currentEntry(_ entries: [Entry]) -> ReaderReflowOutlineItem? {
            point.flatMap { fixedNavigationEntry(entries, layout: layout, focus: $0) }
                ?? navigationEntry(entries, in: chapter, offset: address.offset)
        }
        let entry = currentEntry(contentsEntries)
        let page = currentEntry(pageEntries)
        let currentPanelID = address.panel?.id ?? address.region.flatMap { region in
            panelRouteRanges.first.flatMap { range in
                regionsEntries[range].first { candidate in
                    candidate.section == address.section && candidate.target?.fragment.flatMap(layout.fixedRegion(for:)) == region.bookRect
                }?.item.id
            }
        }
        let hasFollowingPanel = address.panel.flatMap { step in
            panelIndex(for: step).flatMap { nextPanel(after: $0, on: step, forward: true) }
        } != nil
        let atEnd = !hasFollowingPanel && pageIndex == layout.pages.count - 1
            && !layout.imageDimensions.values.contains(.pending)
            && (continuousWritingMode == nil || continuousAtEnd)
            && showsLinearEnd(package.spine.lastIndex(where: \.isLinear), focusedSection: address.section, in: fixedViewport)
        var location: ReaderLocation?
        if chapter.isFixedPage, chapter.text.length == 0 || (!address.pointsToText
            && (address.point != nil || layout.fixedTextPoint(for: address.offset, onPage: pageIndex) == nil)) {
            location = fixedPointLocation(on: chapter, point: point ?? ReaderPagePoint(x: 0.5, y: 0.5),
                                          in: package, atEnd: atEnd)
        } else {
            location = EBookAnchor.location(in: chapter, range: address.offset..<address.offset,
                                                 revision: revision, spineID: package.spine[address.section].resource.id,
                                                 sectionCount: package.spine.count, reachedEnd: atEnd)
            location?.pagePoint = point
            if location == nil, chapter.standaloneIllustration != nil {
                location = ReaderLocation(resource: chapter.reference.path, spineID: package.spine[address.section].resource.id,
                                          publicationRevision: revision,
                                          progression: atEnd ? 1 : Double(address.section) / Double(package.spine.count),
                                          sectionProgression: 0, reachedPublicationEnd: atEnd)
            }
        }
        location?.chapterPath = chapterPathBySection[address.section]
        if let panel = address.panel, let index = panelIndex(for: panel), let locator = regionsEntries[index].panelLocator {
            location?.epubPanel = EBookPanelAnchor(locator: locator, detailed: panel.detailed)
        }
        if fixed, package is MOBI6Publication, let number = fixedPageNumber(for: address.section),
           let sections = continuousSpine?.linear {
            location?.progression = atEnd ? 1 : Double(number - 1) / Double(sections.count)
        }
        progress = ReaderReflowProgress(chapter: entry?.label, chapterID: currentPanelID ?? entry?.id, page: page?.label,
                                       pageID: page?.id, sectionIndex: address.section, sectionCount: package.spine.count,
                                       fraction: location?.progression, rightToLeft: package.readingDirection == "rtl")
        if !showingVirtualCover, notifyingLocation, let location { updateLocation?(location, atEnd && reading, reading) }
        return location
    }

    private func fixedPointLocation(on chapter: EBookChapter, point: ReaderPagePoint,
                                    in package: any ReaderReflowPublication, atEnd: Bool) -> ReaderLocation {
        let section = chapter.spineIndex
        return ReaderLocation(resource: chapter.reference.path, spineID: package.spine[section].fixedLocationID,
                              selectorVersion: 1, publicationRevision: revision,
                              progression: atEnd ? 1 : Double(section) / Double(package.spine.count),
                              reachedPublicationEnd: atEnd, pagePoint: point)
    }

    private func showsLinearEnd(_ lastSection: Int?, focusedSection: Int, in fixedViewport: CGRect?) -> Bool {
        guard let lastSection else { return false }
        guard let spread = fixedSpread else {
            return focusedSection == lastSection || layout?.followingIllustrationSection == lastSection
                || (visibleContinuation?.layout.chapter.spineIndex == lastSection && visibleContinuation?.layout.pages.count == 1)
        }
        let geometry = spread.geometry
        // A new presentation scrolls to its saved focus. A manual pan supplies the measured viewport.
        guard let page = geometry.rect(for: lastSection),
              let visible = fixedViewport ?? fixedPanOffset().map({ CGRect(origin: $0, size: geometry.viewport) }),
              !page.intersection(visible).isEmpty else { return false }
        // A companion page counts once its center is visible, even if it is vertically cropped.
        return focusedSection == lastSection || visible.contains(CGPoint(x: page.midX, y: page.midY))
    }

    private func installNavigation(_ navigation: EPUBPackage.Navigation) {
        var nextID = 0
        destinations = [:]
        fixedIndexAnchorPaths = [:]
        var sectionsByPath: [[String]: Set<Int>] = [:]
        var chapterPaths: [(labels: [String], serialized: String)] = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func flatten(_ entries: [EPUBPackage.NavigationItem], depth: Int = 0, parent: [String]?, into result: inout [Entry]) {
            for entry in entries {
                let id = nextID
                nextID += 1
                let href = entry.target.map { target -> String in
                    let value = "entry-\(id)"
                    destinations[value] = target
                    return value
                }
                let section = entry.target.flatMap { self.section(for: $0) }
                if let section, let epub = package as? EPUBPackage, epub.isFixedLayout(epub.spine[section]),
                   let fragment = entry.target?.fragment, let cfi = EPUBCFI(fragment),
                   cfi.matchesPackage(epub.spine[section].cfiSteps),
                   cfi.end == nil, cfi.start.offset == nil, cfi.start.steps.last?.index.isMultiple(of: 2) == true,
                   cfi.start.steps.last?.id == nil {
                    fixedIndexAnchorPaths[section, default: []].insert(cfi.start.steps.map(\.index))
                }
                result.append(Entry(item: .init(id: id, label: entry.title, href: href, progressID: id, depth: depth),
                                    target: entry.target, section: section, companionTarget: entry.companionTarget,
                                    panelLocator: entry.panelLocator))
                let label = EBookAnchor.normalize(entry.title)
                let labels = parent.map { label.isEmpty ? $0 : $0 + [label] }
                let sections = section.map { Set([$0]) } ?? entry.target.map { navigationSections(for: $0.path) } ?? []
                if let labels, !label.isEmpty, !sections.isEmpty,
                   let bytes = try? encoder.encode(labels), let serialized = String(data: bytes, encoding: .utf8),
                   serialized.utf16.count <= 1024 {
                    if sectionsByPath[labels] == nil { chapterPaths.append((labels, serialized)) }
                    sectionsByPath[labels, default: []].formUnion(sections)
                }
                flatten(entry.children, depth: depth + 1, parent: labels, into: &result)
            }
        }
        var contents: [Entry] = []
        var printPages: [Entry] = []
        var regions: [Entry] = []
        flatten(navigation.contents, parent: [], into: &contents)
        flatten(navigation.pages, parent: nil, into: &printPages)
        panelRouteRanges = []
        if !navigation.regionRoutes.isEmpty {
            let panels = EPUBPackage.NavigationItem(title: String(appLocalized: "Panels"), target: nil, children: [])
            flatten([panels], parent: nil, into: &regions)
            for (index, route) in navigation.regionRoutes.enumerated() {
                let titled = route.title != nil || navigation.regionRoutes.count > 1
                if titled {
                    let title = route.title ?? (index == 0 ? String(appLocalized: "Default Route") : String(appLocalized: "Route \(index + 1)"))
                    let heading = EPUBPackage.NavigationItem(title: title, target: nil, children: [])
                    flatten([heading], depth: 1, parent: nil, into: &regions)
                }
                let start = regions.count
                flatten(route.items, depth: titled ? 2 : 1, parent: nil, into: &regions)
                panelRouteRanges.append(start..<regions.count)
            }
        }
        for path in chapterPaths {
            guard let sections = sectionsByPath[path.labels], sections.count == 1, let section = sections.first else { continue }
            sectionByChapterPath[path.labels] = section
            if chapterPathBySection[section] == nil { chapterPathBySection[section] = path.serialized }
        }
        contentsEntries = contents
        for entry in contents {
            guard let reference = entry.target, let section = entry.section else { continue }
            sectionTitleEntries[section, default: []].append((reference, entry.item.label, entry.item.id))
        }
        if let package {
            var prior: String?
            for section in package.spine.indices {
                precedingSectionTitles[section] = prior
                if package.spine[section].isLinear, let title = sectionTitleEntries[section]?.last?.title { prior = title }
            }
        }
        pageEntries = printPages
        regionsEntries = regions
        overviewPanelIDs = []
        detailedPanelIDs = []
        for range in panelRouteRanges {
            var parentDepth: Int?
            for index in range {
                let entry = regions[index]
                let depth = entry.item.depth
                if let current = parentDepth, depth <= current { parentDepth = nil }
                guard entry.section != nil, entry.target != nil else { continue }
                // A label without a target leaves its first navigable descendants in the overview.
                if parentDepth == nil {
                    overviewPanelIDs.insert(entry.item.id)
                    parentDepth = depth
                }
                if index + 1 == range.upperBound || regions[index + 1].item.depth <= depth {
                    detailedPanelIDs.insert(entry.item.id)
                }
            }
        }
        outline = (contents + regions).map(\.item)
        pages = printPages.map(\.item)
    }

    private func fixedNavigationEntry(_ entries: [Entry], layout: EBookLayout,
                                      focus: ReaderPagePoint) -> ReaderReflowOutlineItem? {
        guard let bounds = layout.fixedPageBounds(onPage: pageIndex), !bounds.isEmpty else { return nil }
        let chapter = layout.chapter
        var hasGraphic = false
        var nearest: (distance: Double, item: ReaderReflowOutlineItem)?
        for entry in entries {
            guard let target = entry.target, entry.section == chapter.spineIndex else { continue }
            let element = chapter.navigationElement(for: target)
            let point: ReaderPagePoint
            if let selector = target.fragment, EBookPageRegion.isSelector(selector) {
                guard let region = layout.fixedRegion(for: selector) else { continue }
                point = EBookPageRegion.center(of: region)
                hasGraphic = true
            } else if let element, let graphic = layout.fixedGraphicPoint(for: element) {
                point = graphic
                hasGraphic = true
            } else if element.map(EBookFixedPage.isGraphicFragment) == true {
                continue
            } else if target.fragment == nil, target.sourceByte == nil {
                point = .init(x: 0.5, y: 0)
            } else if let offset = chapter.offset(for: target),
                      let text = layout.fixedTextPoint(for: offset, onPage: pageIndex) {
                point = text
            } else {
                continue
            }
            let dx = (point.x - focus.x) * Double(bounds.width)
            let dy = (point.y - focus.y) * Double(bounds.height)
            let distance = dx * dx + dy * dy
            if nearest.map({ distance < $0.distance }) ?? true { nearest = (distance, entry.item) }
        }
        // Text-only navigation keeps using the publication's logical text offsets.
        return hasGraphic ? nearest?.item : nil
    }

    private func navigationEntry(_ entries: [Entry], in chapter: EBookChapter, offset: Int) -> ReaderReflowOutlineItem? {
        var last: (section: Int, offset: Int, item: ReaderReflowOutlineItem)?
        for entry in entries {
            guard let target = entry.target, let index = entry.section, index <= chapter.spineIndex else { continue }
            let point: Int
            if index == chapter.spineIndex {
                guard let position = chapter.offset(for: target), position <= offset else { continue }
                point = position
            } else { point = 0 }
            if let last, (index, point) < (last.section, last.offset) { continue }
            last = (index, point, entry.item)
        }
        return last?.item
    }

    private func activate(_ page: EBookLayout) -> Bool {
        if address?.spreadRegion != nil, pendingJumpOrigin != nil { return false }
        if layout === page { return true }
        let section = page.chapter.spineIndex
        guard fixedSpread?.layouts[section] === page else { return false }
        cancelNavigation()
        clearSelection()
        companionChapter = chapter
        layout = page
        chapter = page.chapter
        pageIndex = 0
        if let current = address, let spread = current.spreadRegion, let region = spread.regions[section] {
            address = Address(section: section, point: EBookPageRegion.center(of: region.bookRect), panel: current.panel,
                              spreadRegion: spread, focusesSpreadRegion: current.focusesSpreadRegion)
        } else {
            address = Address(section: section)
        }
        pendingJumpOrigin = nil
        updateHighlights()
        return true
    }

    private func recordTextPoint(_ point: ReaderPagePoint, offset: Int) {
        fixedPanViewport = nil
        cancelPositionRestoration()
        pendingJumpOrigin = nil
        address?.offset = offset
        address?.point = point
        address?.pointsToText = true
        publish(reading: false)
    }

    func tap(_ hit: EBookLayout.Hit, on page: EBookLayout, point: ReaderPagePoint?) {
        guard visibleContinuation?.layout === page || activate(page) else { return }
        if hasTextSelection || rubySearchMatch != nil { clearSelection(); return }
        if let point { recordTextPoint(point, offset: hit.logicalOffset) }
        if let link = page.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) {
            follow(link, originatingSection: page.chapter.spineIndex)
            return
        }
        tapBlank()
    }

    func tapLink(_ link: EBookChapter.Link, on page: EBookLayout, point: ReaderPagePoint?) {
        guard visibleContinuation?.layout === page || activate(page) else { return }
        if hasTextSelection || rubySearchMatch != nil { clearSelection(); return }
        if let point {
            cancelPositionRestoration()
            updateFixedPagePoint(point)
            publish(reading: false)
        }
        follow(link, originatingSection: page.chapter.spineIndex)
    }

    private func follow(_ link: EBookChapter.Link, originatingSection: Int) {
        switch link {
        case .book(let target): open(target, originatingSection: originatingSection)
        case .web(let url): if ExternalLink.isWebURL(url) { openExternal?(url) }
        }
    }

    func tapBlank() {
        if hasTextSelection || rubySearchMatch != nil { clearSelection() }
        else { toggleReadingControls?() }
    }

    func tapImage(at point: ReaderPagePoint, on page: EBookLayout) {
        guard activate(page) else { return }
        if hasTextSelection { clearSelection(); return }
        cancelPositionRestoration()
        updateFixedPagePoint(point)
        publish(reading: false)
        tapBlank()
    }

    func imagePanned(in visible: CGRect) {
        guard fixed, let (page, point) = visiblePage(in: visible), activate(page) else { return }
        cancelPositionRestoration()
        zoomFocus = nil
        updateFixedPagePoint(point)
        showFixedPanViewport(visible, for: presentation)
        publish(reading: true, fixedViewport: visible)
    }

    func showFixedPanViewport(_ visible: CGRect, for presentation: UUID) {
        guard self.presentation == presentation else { return }
        fixedPanViewport = (presentation, visible)
    }

    func visiblePanBookmarkLocation() -> ReaderLocation? {
        guard let package, let (page, point) = visibleFixedPanFocus() else { return nil }
        return fixedPointLocation(on: page.chapter, point: point, in: package, atEnd: false)
    }

    private func visibleFixedPanFocus() -> (EBookLayout, ReaderPagePoint)? {
        guard ready, fixed, let viewport = fixedPanViewport, viewport.presentation == presentation else { return nil }
        return visiblePage(in: viewport.visible)
    }

    private func retainVisibleFixedPanFocus() {
        // A resize can invalidate the pan before its scroll phase ends. Carry the measured focus
        // into the new layout, using the old page geometry while it is still valid.
        guard pendingRestoration == nil, pendingJumpOrigin == nil, address?.region == nil,
              let (page, point) = visibleFixedPanFocus(), activate(page) else { return }
        updateFixedPagePoint(point)
    }

    func showReadingViewport(_ visible: CGRect, tableOffset: CGFloat? = nil, for presentation: UUID) {
        guard self.presentation == presentation else { return }
        pageExposure = (presentation, visible, tableOffset)
        confirmPositionRestoration()
    }

    func showNarrationViewport(_ pages: [NarrationPage], for presentation: UUID) {
        guard self.presentation == presentation else { return }
        narrationViewport = (presentation, pages.sorted {
            ($0.layout.chapter.spineIndex, $0.index) < ($1.layout.chapter.spineIndex, $1.index)
        })
    }

    func cancelPositionRestoration() {
        restorationID = UUID()
        let restore = pendingRestoration
        pendingRestoration = nil
        if searchNavigation != nil { rubySearchMatch = nil }
        restore?.finish(false)
    }

    private func confirmPositionRestoration() {
        guard let restore = pendingRestoration, address == restore.address, let exposure = pageExposure,
              exposure.presentation == presentation, let primary = layout else { return }
        let layout = primary.chapter.spineIndex == restore.address.section ? primary : visibleContinuation?.layout ?? primary
        let pageIndex = layout === primary ? self.pageIndex : 0
        let visible: Bool?
        if let text = restore.text {
            visible = layout.searchTargetVisibility(text.geometryTarget, onPage: pageIndex, in: exposure.visible.bookRect,
                                                    tableOffset: exposure.tableOffset.map { Double($0) })
        } else if let geometry = fixedSpread?.geometry, let target = geometry.focusedBounds,
                  let active = geometry.rect(for: restore.address.section) {
            let spreadViewport = exposure.visible.offsetBy(dx: active.minX, dy: active.minY)
            visible = spreadViewport.insetBy(dx: -1, dy: -1).contains(target)
        } else if let region = layout.configuration.focusedRegion,
                  restore.address.point == EBookPageRegion.center(of: region) {
            visible = layout.showsFixedRegion(region, onPage: pageIndex, in: exposure.visible.bookRect)
        } else if fixed {
            visible = fixedPagePoint.map { layout.showsFixedPoint($0, onPage: pageIndex, in: exposure.visible.bookRect) }
        } else if layout.chapter.text.length == 0 {
            visible = layout.pages.indices.contains(pageIndex)
                && CGRect(origin: .zero, size: layout.pages[pageIndex].size.platformSize).intersects(exposure.visible)
        } else {
            visible = layout.readingAnchorVisibility(at: restore.address.offset, onPage: pageIndex,
                                                     in: exposure.visible.bookRect, tableOffset: exposure.tableOffset.map { Double($0) })
        }
        guard let visible else {
            if !layout.imageDimensions.values.contains(.pending) {
                pendingRestoration = nil
                if !restore.opening { showMissingDestination(restore.text) }
                restore.finish(false)
            }
            return
        }
        guard visible else { return }
        pendingRestoration = nil
        restore.finish(true)
    }

    private func awaitPositionRestoration(at address: Address, id: UUID,
                                          text: TextDestination? = nil) async -> Bool {
        guard self.address == address, text != nil || !fixed || fixedPagePoint != nil else {
            showMissingDestination(text)
            return false
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, restorationID == id else {
                    continuation.resume(returning: false)
                    return
                }
                pendingRestoration = (address, false, text, { continuation.resume(returning: $0) })
                confirmPositionRestoration()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, restorationID == id else { return }
                cancelPositionRestoration()
                restorePendingJumpOrigin()
            }
        }
    }

    func fixedPanOffset() -> CGPoint? {
        guard let address, let layout else { return nil }
        if let offset = fixedSpread?.geometry.focusedPanOffset { return offset }
        let point = fixedPagePoint ?? ReaderPagePoint(x: 0.5, y: 0.5)
        let target = zoomFocus ?? CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        if let fixedSpread { return fixedSpread.geometry.panOffset(for: address.section, point: point, at: target) }
        return layout.imagePanOffset(for: point, onPage: pageIndex, viewport: viewport.bookSize, at: target.bookPoint)?.platformPoint
    }

    private func visiblePage(in visible: CGRect) -> (EBookLayout, ReaderPagePoint)? {
        guard let layout else { return nil }
        if let fixedSpread, let address {
            guard let focus = fixedSpread.geometry.focus(in: visible, preferredSection: address.section),
                  let page = fixedSpread.layouts[focus.section] else { return nil }
            return (page, focus.point)
        }
        guard let point = layout.visibleFixedPoint(onPage: pageIndex, in: visible.bookRect) else { return nil }
        return (layout, point)
    }

    func magnifyFixedPage(by factor: CGFloat, at target: CGPoint, in visible: CGRect) {
        guard fixed, let layout, factor.isFinite, factor > 0 else { return }
        let currentMagnification = fixedSpread?.geometry.focusedMagnification ?? layout.focusedRegionMagnification ?? fixedMagnification
        let magnification = min(8, max(0.5, currentMagnification * factor))
        guard magnification != currentMagnification else { return }
        if pendingRestoration != nil {
            guard address?.region == nil, address?.spreadRegion == nil else { return }
            fixedMagnification = magnification
            zoomFocus = nil
            rebuild()
            return
        }
        let absolute = CGPoint(x: visible.minX + target.x, y: visible.minY + target.y)
        let direct: (EBookLayout, ReaderPagePoint)?
        if let fixedSpread, let focus = fixedSpread.geometry.page(at: absolute), let page = fixedSpread.layouts[focus.section] {
            direct = (page, focus.point)
        } else if fixedSpread == nil, let point = layout.imagePoint(at: absolute.bookPoint, onPage: pageIndex) {
            direct = (layout, point)
        } else { direct = nil }
        if let (page, point) = direct ?? visiblePage(in: visible), activate(page) { updateFixedPagePoint(point) }
        address?.region = nil
        address?.focusesSpreadRegion = false
        fixedMagnification = magnification
        zoomFocus = direct == nil ? nil : target
        rebuild()
    }

    private func updateFixedPagePoint(_ point: ReaderPagePoint) {
        pendingJumpOrigin = nil
        fixedPanViewport = nil
        address?.offset = 0
        address?.point = point
        address?.pointsToText = false
    }

    func select(_ range: Range<Int>?, on page: EBookLayout, pressedOffset: Int? = nil) {
        guard let range, !range.isEmpty else { if page === layout { clearSelection() }; return }
        if visibleContinuation?.layout === page {
            setSelection(range, on: page, index: 0, pressedOffset: pressedOffset, movesReadingPoint: false)
            return
        }
        guard activate(page) else { return }
        setSelection(range, on: page, index: pageIndex, pressedOffset: pressedOffset, movesReadingPoint: true)
    }

    func selectLookupWord(_ range: Range<Int>, on page: EBookLayout, index: Int, temporary: Bool = false) {
        guard !range.isEmpty, selectionDrag == nil, !selectionTurning,
              page === layout || fixedSpread?.layouts[page.chapter.spineIndex] === page
                  || visibleContinuation?.layout === page || continuousLayouts.contains(where: { $0 === page }) else { return }
        setSelection(range, on: page, index: index, pressedOffset: nil, movesReadingPoint: false)
        if temporary, hasCompletedSelection { menuWordID = UUID() }
    }

    func dismissMenuWord(_ id: UUID?) {
        guard let id, menuWordID == id, hasCompletedSelection else { return }
        dismissSelection()
    }

    private func setSelection(_ requestedRange: Range<Int>, on page: EBookLayout, index: Int,
                              pressedOffset: Int?, movesReadingPoint: Bool) {
        guard let package else { return }
        let chapter = page.chapter
        let range = chapter.expandingFormulas(in: requestedRange)
        rubySearchMatch = nil
        selectionPress = pressedOffset.flatMap { range.contains($0) ? .init(section: chapter.spineIndex, offset: $0) : nil }
        if page === layout {
            selection = range
            selectedSpine = nil
        } else {
            selection = nil
            selectedSpine = singleChapterSelection(range, in: chapter)
        }
        selectedLocation = EBookAnchor.location(in: chapter, range: range, revision: revision,
                                                      spineID: package.spine[chapter.spineIndex].resource.id,
                                                      sectionCount: package.spine.count)
        selectedLocation?.chapterPath = chapterPathBySection[chapter.spineIndex]
        selectedLocation?.pagePoint = page.fixedTextPoint(for: range.lowerBound, onPage: index)
        if movesReadingPoint, let point = selectedLocation?.pagePoint, address?.pointsToText != true {
            cancelPositionRestoration()
            address?.offset = range.lowerBound
            address?.point = point
            address?.pointsToText = true
            publish(reading: false)
        }
    }

    private func singleChapterSelection(_ range: Range<Int>, in chapter: EBookChapter) -> EBookSpineSelection.Resolved {
        let value = (chapter.text.string as NSString).substring(with: NSRange(range))
        let paragraphs = chapter.text.paragraphs(in: range).map {
            ($0.lowerBound - range.lowerBound)..<($0.upperBound - range.lowerBound)
        }
        let section = chapter.spineIndex
        return .init(start: .init(section: section, offset: range.lowerBound),
                     fragments: [.init(section: section, range: range, text: value, language: nil, paragraphs: paragraphs)])
    }

    func retainSelectionForContext(at offset: Int, on page: EBookLayout) -> Bool {
        guard layout === page, hasCompletedSelection, selection?.contains(offset) == true else { return false }
        selectionPress = nil
        return true
    }

    func beginSpineSelection(_ range: Range<Int>, on page: EBookLayout, pressedOffset: Int? = nil) {
        guard supportsSpineSelection, layout === page || visibleContinuation?.layout === page else { return }
        cancelNavigation()
        clearSelection()
        let section = page.chapter.spineIndex
        selectionDrag = SelectionDrag(section: section, initial: range, focus: .init(section: section, offset: range.upperBound),
                                      pressedOffset: pressedOffset)
        updateSelectionPreview()
    }

    @discardableResult
    func beginSelectionAdjustment(_ edge: EBookSpineSelection.Edge, on page: EBookLayout) -> Bool {
        guard supportsSpineSelection, layout === page || visibleContinuation?.layout === page, selectionDrag == nil, let location = selectedLocation,
              let bounds = selectionBounds, bounds[edge].section == page.chapter.spineIndex else { return false }
        let previous = SavedSelection(location: location, source: selectedSpine, bounds: bounds, press: selectionPress)
        let moving = bounds[edge]
        cancelNavigation()
        clearSelection()
        selectionDrag = SelectionDrag(section: moving.section, initial: moving.offset..<moving.offset, focus: moving,
                                      previous: previous, stationaryEdge: bounds[edge.opposite])
        updateSelectionPreview()
        return true
    }

    func adjustSelectionByCharacter(_ edge: EBookSpineSelection.Edge, forward: Bool, on page: EBookLayout) {
        guard let point = selectionBounds?[edge], point.section == page.chapter.spineIndex else { return }
        let source = page.chapter.text.string as NSString
        var offset: Int
        if forward {
            guard point.offset < source.length else { return }
            offset = NSMaxRange(source.rangeOfComposedCharacterSequence(at: point.offset))
        } else {
            guard point.offset > 0 else { return }
            offset = source.rangeOfComposedCharacterSequence(at: point.offset - 1).location
        }
        if let formula = page.chapter.formulas.first(where: { $0.range.lowerBound < offset && offset < $0.range.upperBound }) {
            offset = forward ? formula.range.upperBound : formula.range.lowerBound
        }
        guard beginSelectionAdjustment(edge, on: page) else { return }
        extendSpineSelection(to: offset, on: page)
        finishSpineSelection()
    }

    func extendSpineSelection(to offset: Int, on page: EBookLayout) {
        guard layout === page || visibleContinuation?.layout === page, let drag = selectionDrag, !drag.finished, !selectionTurning else { return }
        let section = page.chapter.spineIndex
        let insideInitialWord = section == drag.section && drag.stationaryEdge == nil && drag.initial.contains(offset)
        let focus = EBookSpineSelection.Point(section: section, offset: insideInitialWord ? drag.initial.upperBound : offset)
        guard drag.focus != focus else { return }
        selectionDrag?.focus = focus
        updateSelectionPreview()
    }

    func turnDuringSelection(advance: Bool) {
        guard let drag = selectionDrag, !drag.finished, !selectionTurning, let layout else { return }
        if let next = nextPage(in: layout, forward: advance) {
            setPage(next, reading: false, preservingSelection: true)
            includePageBoundary(advance: advance)
        } else if let section = neighbor(forward: advance) {
            selectionTurning = true
            enqueue { session, token, _ in
                do {
                    let chapter = try await session.chapterForPageTurn(to: section, forward: advance)
                    let offset = session.pageTurnOffset(to: chapter.spineIndex, forward: advance)
                    try await session.move(to: Address(section: chapter.spineIndex, offset: offset), chapter: chapter,
                                           token: token, reading: false, preservingSelection: true)
                } catch {
                    guard session.selectionDrag?.id == drag.id else { throw error }
                    session.selectionTurning = false
                    session.cancelSpineSelection()
                    throw error
                }
                guard session.selectionDrag?.id == drag.id else { return }
                session.selectionTurning = false
                guard session.navigationID == token else { session.cancelSpineSelection(); return }
                session.includePageBoundary(advance: advance)
                if session.selectionDrag?.finished == true { session.finishSpineSelection() }
            }
        }
    }

    private func includePageBoundary(advance: Bool) {
        guard let layout, let range = layout.logicalRange(onPage: pageIndex) else { return }
        selectionDrag?.focus = .init(section: layout.chapter.spineIndex, offset: advance ? range.lowerBound : range.upperBound)
        updateSelectionPreview()
    }

    private func updateSelectionPreview() {
        guard let drag = selectionDrag, let chapter else { return }
        selection = EBookSpineSelection.visibleRange(from: drag.anchor, to: drag.focus, in: chapter)
    }

    func finishSpineSelection() {
        guard let drag = selectionDrag else { return }
        if selectionTurning { selectionDrag?.finished = true; return }
        if drag.anchor.section == drag.focus.section {
            guard let selection, !selection.isEmpty else { cancelSpineSelection(); return }
            selectionDrag = nil
            if let layout { select(selection, on: layout, pressedOffset: selection == drag.initial ? drag.pressedOffset : nil) }
            return
        }
        guard selectionTask == nil, let package else { return }
        selectionDrag?.finished = true
        selectionTask = Task { [weak self, revision, readingLease] in
            do {
                let resolved = try await Self.buildSpineSelection(from: drag.anchor, to: drag.focus, in: package,
                                                                  revision: revision, lease: readingLease)
                guard let self, self.selectionDrag?.id == drag.id, !Task.isCancelled else { return }
                self.selectionTask = nil
                if let resolved {
                    self.selectionDrag = nil
                    self.selectedLocation = resolved.location
                    self.selectedSpine = resolved.content
                    self.selection = self.chapter.flatMap { resolved.content.range(in: $0.spineIndex) }
                } else { self.cancelSpineSelection() }
            } catch {
                guard let self, self.selectionDrag?.id == drag.id, !Task.isCancelled else { return }
                self.cancelSpineSelection()
                self.positionError = error.localizedDescription
            }
        }
    }

    func cancelSpineSelection() {
        guard let drag = selectionDrag else { return }
        clearSelection()
        if let previous = drag.previous {
            selectedLocation = previous.location
            selectedSpine = previous.source
            selectionPress = previous.press
            if let chapter {
                selection = EBookSpineSelection.visibleRange(from: previous.bounds.start, to: previous.bounds.end, in: chapter)
            }
        }
    }

    func selectionRange(in page: EBookLayout) -> Range<Int>? {
        if page === layout { return selection }
        let section = page.chapter.spineIndex
        if let drag = selectionDrag {
            return EBookSpineSelection.visibleRange(from: drag.anchor, to: drag.focus, in: page.chapter)
        }
        return selectedSpine?.range(in: section)
    }

    func dismissSelection() { clearSelection() }

    private func clearSelection() {
        if selectionTurning { cancelNavigation() }
        selectionTurning = false
        selectionDrag = nil
        selectionTask?.cancel()
        selectionTask = nil
        selectedSpine = nil
        selectionPress = nil
        selection = nil
        rubySearchMatch = nil
        selectedLocation = nil
    }

    func applyAppearance(_ settings: ReaderWebAppearance) {
        guard let book else { return }
        let settings = usesEPUBSettings ? settings.resolvedForEPUB() : settings.layoutSettings
        let layoutSettings = settings.layoutSettings
        guard appearance != layoutSettings else { return }
        if !readOnly { appearanceStore.save(settings, for: book.generation) }
        let wasReadingPanels = isReadingPanels
        if fixed, settings.columns != appearance.columns || settings.fixedZoom != appearance.fixedZoom {
            retainVisibleFixedPanFocus()
        }
        if settings.fixedZoom != appearance.fixedZoom {
            fixedMagnification = 1
            address?.region = nil
            address?.panel = nil
            address?.spreadRegion = nil
        }
        zoomFocus = nil
        appearance = layoutSettings
        cancelNavigation(preservingRestoration: pendingRestoration?.opening == true)
        if !restorePendingJumpOrigin() { rebuild() }
        if wasReadingPanels, !isReadingPanels { recordGuideExit() }
    }

    func resetMagnification() {
        guard fixed else { return }
        if isReadingPanels, pendingJumpOrigin != nil {
            cancelNavigation()
            restorePendingJumpOrigin()
        }
        let wasReadingPanels = isReadingPanels
        retainVisibleFixedPanFocus()
        fixedMagnification = 1
        address?.region = nil
        address?.panel = nil
        address?.spreadRegion = nil
        zoomFocus = nil
        rebuild()
        if wasReadingPanels { recordGuideExit() }
    }

    private func recordGuideExit() {
        guard ready, let address else { return }
        enqueue { session, token, restoration in
            guard await session.awaitPositionRestoration(at: address, id: restoration),
                  session.navigationID == token, session.restorationID == restoration else { return }
            session.publish(reading: true)
        }
    }

    func placeReadingCursor(at offset: Int, on page: EBookLayout, point: ReaderPagePoint? = nil) {
        guard ready, acceptsPageArrows, selectionDrag == nil,
              offset >= 0, offset < page.chapter.text.length, page.chapter.text.isScalarBoundary(offset) else { return }
        stopReading()
        if hasTextSelection || rubySearchMatch != nil { clearSelection() }
        if let point, activate(page) {
            recordTextPoint(point, offset: offset)
        }
        selectionReadingContinuation = nil
        readingCursor = .init(section: page.chapter.spineIndex, offset: offset)
    }

    func readAloud(selection: String? = nil) {
        guard let chapter, ready, selectionDrag == nil else { return }
        if let bounds = selectionBounds {
            guard selection == nil || selectedLocation?.selector == selection else { return }
            let start = SpeechReadingStream.Position(section: bounds.start.section, offset: bounds.start.offset)
            let end = selection.map { _ in SpeechReadingStream.Position(section: bounds.end.section, offset: bounds.end.offset) }
            startNarration(from: start, to: end, in: chapter)
            return
        }
        guard selection == nil else { return }
        if let continuation = selectionReadingContinuation {
            startNarration(from: continuation, to: nil, in: chapter)
            return
        }
        guard let layout, let pageRange = layout.logicalRange(onPage: pageIndex) else { return }
        if let readingCursor, let cursorChapter = narrationCursorChapter(readingCursor, in: layout) {
            startNarration(from: readingCursor, to: nil, in: cursorChapter)
            return
        }
        startNarration(from: .init(section: layout.chapter.spineIndex, offset: pageRange.lowerBound),
                       to: nil, in: layout.chapter)
    }

    private func narrationCursorChapter(_ cursor: SpeechReadingStream.Position, in layout: EBookLayout) -> EBookChapter? {
        if cursor.section == layout.chapter.spineIndex,
           layout.logicalRange(onPage: pageIndex)?.contains(cursor.offset) == true {
            return layout.chapter
        }
        guard continuousWritingMode == nil, let viewport = narrationViewport, viewport.presentation == presentation else { return nil }
        return viewport.pages.first {
            $0.layout.chapter.spineIndex == cursor.section
                && $0.layout.logicalRange(onPage: $0.index)?.contains(cursor.offset) == true
        }?.layout.chapter
    }

    func readAloudFromContext(at offset: Int, on page: EBookLayout) {
        let section = page.chapter.spineIndex
        guard acceptsPageArrows, selectionDrag == nil,
              page === layout || visibleContinuation?.layout === page || fixedSpread?.layouts[section] === page,
              page.chapter.text.isScalarBoundary(offset) else { return }
        let selectedStart = layout === page && selection?.contains(offset) == true ? selectionBounds?.start : nil
        startNarration(from: .init(section: selectedStart?.section ?? section, offset: selectedStart?.offset ?? offset),
                       to: nil, in: page.chapter)
    }

    func readAloudFromSelectionContext() {
        guard acceptsPageArrows, hasCompletedSelection, let chapter, let start = selectionPress ?? selectionBounds?.start else { return }
        startNarration(from: .init(section: start.section, offset: start.offset), to: nil, in: chapter)
    }

    private func startNarration(from start: SpeechReadingStream.Position, to end: SpeechReadingStream.Position?,
                                in chapter: EBookChapter) {
        guard let package, let chapterLoader else { return }
        speechError = nil
        selectionReadingContinuation = nil
        let originalSelection = selectionBounds
        let revision = sessionID
        var prepared: (layout: EBookLayout, spread: EBookFixedSpread?)?
        var began = false
        let speech = SpeechSynthesizer.shared
        let wholeParagraphs = speech.readsWholeParagraphs
        let source = EBookSpeech(start: start, end: end, publication: package, currentChapter: chapter,
                                      bySentence: !wholeParagraphs, byLanguageRun: !wholeParagraphs,
                                      pageEnd: { [weak self] chapter, offset in
            guard let self, self.sessionID == revision,
                  let target = narrationLayout(for: chapter, prepared: prepared) else { return nil }
            prepared = target
            guard !wholeParagraphs, let index = target.layout.pageIndex(forLogicalOffset: offset) else { return nil }
            return target.layout.logicalRange(onPage: index)?.upperBound
        }) { index in
            try await chapterLoader.chapter(at: index)
        }
        do {
            try speech.read(source.stream(), for: speechID, onSegmentStarted: { [weak self] position in
                defer { began = true }
                guard let self, self.sessionID == revision else { return }
                if end == nil {
                    if !began, self.hasTextSelection { self.clearSelection() }
                    self.readingCursor = position
                }
                self.followNarration(at: position, prepared: prepared, starting: !began)
            }, onEmpty: { [weak self] in
                self?.speechError = String(appLocalized: "There is no readable text at this position.")
            }, onInterrupted: { [weak self] message in
                self?.speechError = message ?? String(appLocalized: "Reading was interrupted. Choose a position and start reading again.")
            }, onCompleted: { [weak self] in
                guard let self, self.sessionID == revision, let end else { return }
                if self.selectionBounds == originalSelection { self.clearSelection() }
                self.readingCursor = end
                self.selectionReadingContinuation = end
            })
        }
        catch { speechError = error.localizedDescription }
    }

    private func narrationLayout(for chapter: EBookChapter,
                                 prepared: (layout: EBookLayout, spread: EBookFixedSpread?)?)
        -> (layout: EBookLayout, spread: EBookFixedSpread?)? {
        let section = chapter.spineIndex
        if let layout, layout.chapter.spineIndex == section { return (layout, fixedSpread) }
        if let layout = fixedSpread?.layouts[section] { return (layout, fixedSpread) }
        if let continuation = visibleContinuation, continuation.layout.chapter.spineIndex == section {
            return (continuation.layout, nil)
        }
        if let layout = continuousCache[section] { return (layout, nil) }
        if let prepared, prepared.layout.chapter.spineIndex == section, prepared.layout.configuration == layoutConfiguration {
            return prepared
        }
        guard let package else { return nil }
        return try? layout(for: chapter, package: package, plan: spreadPlan(for: chapter))
    }

    private func followNarration(at position: SpeechReadingStream.Position,
                                 prepared: (layout: EBookLayout, spread: EBookFixedSpread?)?, starting: Bool) {
        guard ready, acceptsPageArrows, selectionDrag == nil, pendingRestoration == nil,
              let chapter = retainedChapter(for: position.section)
                ?? prepared.flatMap({ $0.layout.chapter.spineIndex == position.section ? $0.layout.chapter : nil }),
              let (target, spread) = narrationLayout(for: chapter, prepared: prepared),
              let index = target.pageIndex(forLogicalOffset: position.offset) else { return }
        if target === layout, index == pageIndex { return }
        if fixedSpread?.layouts[position.section] === target { return }
        if visibleContinuation?.layout === target, index == 0 { return }
        if starting, let viewport = narrationViewport, viewport.presentation == presentation,
           viewport.pages.contains(where: { $0.layout === target && $0.index == index }) { return }
        cancelNavigation()
        pageTurnRight = nil
        if target === layout {
            setPage(index, reading: true, preservingSelection: true)
        } else {
            companionTask?.cancel()
            zoomFocus = nil
            if selectedSpine == nil { clearSelection() }
            install(target, spread: spread, at: Address(section: position.section, offset: position.offset))
            selection = selectedSpine?.range(in: position.section)
            if spread == nil { loadCompanionIfNeeded(spreadPlan(for: chapter), for: position.section) }
            publish(reading: true)
        }
    }

    func stopReading() { SpeechSynthesizer.shared.stopReading(for: speechID) }
    func search(_ query: String) {
        cancelSearchNavigation()
        clearSelection()
        textIndex.search(query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func cancelSearch() {
        textIndex.cancel()
        cancelSearchNavigation()
    }

    private func cancelSearchNavigation() {
        guard searchNavigation != nil else { return }
        cancelNavigation()
        restorePendingJumpOrigin()
    }

    private func openIndex(_ package: any ReaderReflowPublication, book: ReaderBook, format: ReaderFormat) {
        let document = ReaderSearchDocument(bookID: book.id, fingerprint: revision, format: format,
                                            generation: book.generation.number, textVersion: EBookChapter.searchTextVersion,
                                            languagePreferences: EBookChapterBuilder.preferredSVGLanguages)
        textIndex.open(.init(document: document, unitCount: package.spine.count, library: library) { [readingLease] index in
            let chapter = try await Self.readChapter(index, package, lease: readingLease)
            return chapter.searchPassages()
        })
    }

    func openSearchHit(_ hit: ReaderSearchHit) {
        if selectionTurning { cancelSpineSelection() }
        let searchID = UUID()
        enqueue { session, token, restoreID in
            defer {
                if session.searchNavigation == searchID { session.searchNavigation = nil }
            }
            guard session.searchNavigation == searchID, restoreID == session.restorationID else { return }
            let chapter = try await session.chapter(for: hit.unit)
            try Task.checkCancellation()
            guard session.navigationID == token, session.restorationID == restoreID else { return }
            guard let target = chapter.searchTarget(for: hit) else {
                session.showMissingSearchHit()
                return
            }
            let destination: Address
            switch target {
            case .body(let selection):
                destination = Address(section: hit.unit, offset: selection.lowerBound)
            case .ruby(let match):
                destination = Address(section: hit.unit, offset: match.base.lowerBound)
            }
            guard let confirmed = try await session.moveAndConfirm(to: destination, chapter: chapter, token: token,
                                                                   restoration: restoreID, text: .search(target)) else { return }
            session.recordJump(confirmed)
            if case .body(let range) = target { session.selection = range }
            session.publish(reading: true)
        }
        searchNavigation = searchID
    }

    private func showMissingSearchHit() {
        searchNavigationError = String(appLocalized: "Could not locate the search result. Rebuild the search index and try again.")
    }

    private func showMissingDestination(_ text: TextDestination?) {
        switch text {
        case .search?: showMissingSearchHit()
        case .citation?: break // The caller presents the citation error.
        case nil: showMissingPosition()
        }
    }

    func reloadMarks() async {
        guard !readOnly, ready, let book else { return }
        let id = sessionID
        let ticket = UUID()
        markReloadID = ticket
        // A concurrent library notification must not overwrite a more recent palette tap.
        let revisionAtStart = styleRevision
        await styleWrites?.value
        guard id == sessionID, ticket == markReloadID, !Task.isCancelled else { return }
        let written = pendingHighlights.compactMap { $0.value.written ? $0.key : nil }
        do {
            let updated = try await library.textMarks(for: book.generation).sorted { $0.id < $1.id }
            guard id == sessionID, ticket == markReloadID, !Task.isCancelled else { return }
            guard revisionAtStart == styleRevision else { return await reloadMarks() }
            // A newer reload can supersede this one while awaiting verification.
            // Retire previews only when installing the winning snapshot.
            guard marks != updated else {
                for key in written { pendingHighlights.removeValue(forKey: key) }
                hasLoadedMarks = true
                return
            }
            var verified: [String: VerifiedSpineMark] = [:]
            for mark in updated where mark.location.epubRangeEnd != nil {
                if let cached = verifiedSpineMarks[mark.id], cached.location == mark.location { verified[mark.id] = cached }
                else if let result = try? await resolveSpineSelection(mark.location) {
                    let ranges = Dictionary(uniqueKeysWithValues: result.fragments.map { ($0.section, $0.range) })
                    verified[mark.id] = VerifiedSpineMark(location: mark.location, ranges: ranges)
                }
                guard id == sessionID, ticket == markReloadID, !Task.isCancelled else { return }
            }
            guard revisionAtStart == styleRevision else { return await reloadMarks() }
            for key in written { pendingHighlights.removeValue(forKey: key) }
            for mark in updated where !pendingHighlights.isEmpty {
                pendingHighlights.removeValue(forKey: mark.id)
            }
            marks = updated
            verifiedSpineMarks = verified
            hasLoadedMarks = true
            updateHighlights()
        } catch {
            if id == sessionID { markError = error.localizedDescription }
        }
    }

    #if os(iOS)
    var lastHighlightColor: ReaderTextMark.Color {
        get {
            let saved = UserDefaults.standard.string(forKey: "readerEPUBLastHighlightColor").flatMap(ReaderTextMark.Color.init(rawValue:))
            return saved ?? marks.max(by: { $0.createdAt < $1.createdAt })?.color ?? .yellow
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "readerEPUBLastHighlightColor") }
    }
    #endif

    func addTextMark(color: ReaderTextMark.Color) {
        addTextMark(color: color, style: nil)
    }

    func addTextMark(color: ReaderTextMark.Color, style: ReaderTextMark.Style?) {
        guard var mark = draftTextMark(color: color) else { return }
        #if os(iOS)
        if style != .underline { lastHighlightColor = color }
        #endif
        mark.style = style
        saveTextMark(mark)
    }

    func draftTextMark(color: ReaderTextMark.Color) -> ReaderTextMark? {
        guard let book, let selectedLocation else { return nil }
        return ReaderTextMark(bookID: book.id, location: selectedLocation, color: color)
    }

    func saveTextMark(_ mark: ReaderTextMark) {
        guard !readOnly, let book, book.id == mark.bookID else { return }
        var scoped = mark
        scoped.libraryGeneration = book.libraryGeneration
        if selectedLocation == mark.location, !marks.contains(where: { $0.id == mark.id }) {
            var ranges: [Int: Range<Int>] = [:]
            if let selectedSpine {
                for fragment in selectedSpine.fragments { ranges[fragment.section] = fragment.range }
            } else if let selection, let chapter {
                ranges[chapter.spineIndex] = selection
            }
            if !ranges.isEmpty { pendingHighlights[mark.id] = .init(mark: scoped, ranges: ranges) }
        }
        let session = sessionID
        updateMarks {
            do {
                try await self.library.saveTextMark(scoped)
                if session == self.sessionID { self.pendingHighlights[mark.id]?.written = true }
            } catch {
                if session == self.sessionID { self.pendingHighlights.removeValue(forKey: mark.id) }
                throw error
            }
        }
    }

    func updateTextMark(_ id: String, note: String?, color: ReaderTextMark.Color?) {
        let changesUnderline = color != nil && marks.contains { $0.id == id && $0.style == .underline }
        updateTextMark(id, note: note, color: color, style: changesUnderline ? .highlight : nil)
    }

    func updateTextMark(_ id: String, note: String?, color: ReaderTextMark.Color?, style: ReaderTextMark.Style?) {
        guard let scope = book?.generation else { return }
        #if os(iOS)
        if let color { lastHighlightColor = color }
        #endif
        guard !readOnly else { return }
        guard note == nil, color != nil || style != nil,
              let index = marks.firstIndex(where: { $0.id == id }) else {
            updateMarks { try await self.library.updateTextMark(id, in: scope, note: note, color: color, style: style) }
            return
        }

        // Reuse the resolved UTF-16 ranges. Persist in input order even when the
        // render for an earlier tap is cancelled by SwiftUI.
        var mark = marks[index]
        if let color { mark.color = color }
        if let style { mark.style = style }
        guard mark != marks[index] else { return }
        marks[index] = mark
        for i in highlights.indices where highlights[i].markID == id {
            highlights[i] = .init(markID: id, range: highlights[i].range, color: mark.color, style: mark.style)
        }
        let previous = styleWrites
        let session = sessionID
        let revision = UUID()
        styleRevision = revision
        styleWrites = Task {
            await previous?.value
            defer {
                if revision == styleRevision { styleWrites = nil }
            }
            do {
                try await library.updateTextMark(id, in: scope, color: color, style: style)
                if !library.opensExternalFile { ReaderCloudController.shared.requestSync() }
            } catch {
                guard session == sessionID else { return }
                markError = error.localizedDescription
                // Reload after this writer exits, including any later successful edits.
                Task { await reloadMarks() }
            }
        }
    }

    private func highlightSelection(_ mark: ReaderTextMark) async throws -> (EBookChapter, EBookSpineSelection.Resolved)? {
        let session = sessionID
        guard let book, mark.bookID == book.id, let section = section(for: mark.location) else { return nil }
        let chapter = try await chapter(for: section)
        let result: EBookSpineSelection.Resolved
        if mark.location.epubRangeEnd != nil {
            guard let span = try await resolveSpineSelection(mark.location) else { return nil }
            result = span
        } else {
            guard let range = EBookAnchor.resolve(mark.location, in: chapter, revision: revision),
                  !range.isEmpty else { return nil }
            result = singleChapterSelection(range, in: chapter)
        }
        guard session == sessionID, !Task.isCancelled else { return nil }
        return (chapter, result)
    }

    func highlightText(_ mark: ReaderTextMark, translating: Bool) async -> String? {
        guard let (_, content) = try? await highlightSelection(mark) else { return nil }
        return translating ? content.translationText : content.text
    }

    func readAloud(highlight mark: ReaderTextMark) async {
        guard let (chapter, content) = try? await highlightSelection(mark), acceptsPageArrows,
              let bounds = content.bounds else { return }
        startNarration(from: .init(section: bounds.start.section, offset: bounds.start.offset),
                       to: .init(section: bounds.end.section, offset: bounds.end.offset), in: chapter)
    }

    func removeTextMark(_ mark: ReaderTextMark) {
        updateMarks { try await self.library.deleteTextMark(mark.id) }
    }

    func removeTextMarks(_ ids: Set<String>) async throws {
        guard !readOnly, ready else { throw ReaderFailure.missingBook }
        let id = sessionID
        try await library.deleteTextMarks(ids.intersection(marks.map(\.id)))
        if id == sessionID { await reloadMarks() }
        if !library.opensExternalFile { ReaderCloudController.shared.requestSync() }
    }

    func relocateTextMark(_ mark: ReaderTextMark) {
        guard let book, let selectedLocation, book.id == mark.bookID else { return }
        updateMarks { try await self.library.relocateTextMark(mark.id, in: book.generation, to: selectedLocation) }
    }

    private func updateMarks(_ perform: @escaping @MainActor () async throws -> Void) {
        guard !readOnly else { return }
        let id = sessionID
        Task {
            do {
                try await perform()
                if id == sessionID { await reloadMarks() }
                if !library.opensExternalFile { ReaderCloudController.shared.requestSync() }
            } catch {
                if id == sessionID { markError = error.localizedDescription }
            }
        }
    }

    func selectionText(_ selector: String) async -> String? {
        text(forSelection: selector)
    }

    func aiSelectedText() -> String? {
        guard hasCompletedSelection, let selectedLocation, selectedLocation.publicationRevision == revision,
              let selector = selectedLocation.selector else { return nil }
        if let selectedSpine { return selectedSpine.extractedText() }
        guard let chapter, let range = chapter.logicalRange(for: selector) else { return nil }
        return chapter.extractedText(in: range)
    }

    private func text(forSelection selector: String) -> String? {
        if selector == selectedLocation?.selector, let selectedSpine { return selectedSpine.text }
        guard let chapter, let range = chapter.logicalRange(for: selector), !range.isEmpty else { return nil }
        return (chapter.text.string as NSString).substring(with: NSRange(range))
    }

    func aiSelectionPassage() async -> ReaderAITextPassage? {
        let id = sessionID
        guard hasCompletedSelection, let location = selectedLocation, location.publicationRevision == revision,
              let section = section(for: location), let text = aiSelectedText() else { return nil }
        let offset = selectedSpine?.start.offset ?? selection?.lowerBound ?? 0
        let sourceChapter = try? await chapter(for: section)
        guard !Task.isCancelled, sessionID == id, selectedLocation == location, hasCompletedSelection else { return nil }
        let label = sourceChapter.flatMap { navigationEntry(contentsEntries, in: $0, offset: offset)?.label }
            ?? String(appLocalized: "Section \(section + 1)")
        let target = ReaderAICitationTarget(label: label, anchor: .reflow(location), text: text)
        return ReaderAITextPassage(text: text, citation: target.isValid ? target : nil)
    }

    func excerptPassage(for mark: ReaderTextMark) async throws -> ReaderAITextPassage? {
        let openedSession = sessionID
        let location = mark.location
        guard let book, mark.bookID == book.id, (mark.libraryGeneration ?? 0) == book.generation.number,
              location.publicationRevision == revision, let index = section(for: location, allowsChapterPath: false),
              location.spineID == package?.spine[index].resource.id else { return nil }
        let chapter = try await chapter(for: index)
        let text: String
        let offset: Int
        if location.epubRangeEnd != nil {
            guard let span = try await resolveSpineSelection(location) else { return nil }
            text = span.text
            offset = span.start.offset
        } else {
            guard let range = EBookAnchor.resolve(location, in: chapter, revision: revision, requiringExactAnchor: true),
                  !range.isEmpty else { return nil }
            text = (chapter.text.string as NSString).substring(with: NSRange(range))
            offset = range.lowerBound
        }
        guard openedSession == sessionID, !Task.isCancelled else { return nil }
        let label = navigationEntry(contentsEntries, in: chapter, offset: offset)?.label ?? String(appLocalized: "Section \(index + 1)")
        let citation = ReaderAICitationTarget(label: label, anchor: .reflow(location), text: text)
        return .init(text: text, citation: citation)
    }

    func aiCurrentText() -> ReaderAICurrentText? {
        guard ready, let chapter = readingChapter, let address, let package, chapter.spineIndex == address.section,
              chapter.text.length > 0, package.spine.indices.contains(address.section) else { return nil }
        let offset = min(address.offset, chapter.text.length - 1)
        var lower = 0
        var upper = chapter.text.length
        for entry in contentsEntries {
            guard let target = entry.target, entry.section == chapter.spineIndex,
                  let start = chapter.offset(for: target), (0..<chapter.text.length).contains(start) else { continue }
            if start <= offset { lower = max(lower, start) }
            else { upper = min(upper, start) }
        }
        let label = navigationEntry(contentsEntries, in: chapter, offset: offset)?.label
            ?? String(appLocalized: "Section \(address.section + 1)")
        return ReaderAICurrentText.reflow(in: chapter, within: lower..<upper, at: offset,
                                          revision: revision, spineID: package.spine[address.section].resource.id,
                                          sectionCount: package.spine.count, label: label)
    }

    func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage] {
        guard ready, let package else { throw ReaderAIBookSearch.Failure.unavailable }
        let id = sessionID
        let revision = revision
        let hits = try await textIndex.aiBookHits(for: question)
        var passages: [ReaderAITextPassage] = []
        for hit in hits {
            try Task.checkCancellation()
            guard sessionID == id else { throw CancellationError() }
            guard package.spine.indices.contains(hit.unit) else { continue }
            let chapter = try await chapter(for: hit.unit)
            try Task.checkCancellation()
            guard sessionID == id else { throw CancellationError() }
            let paragraphs = chapter.text.paragraphs
            guard paragraphs.indices.contains(hit.passage),
                  case .body(let match) = chapter.searchTarget(for: hit) else { continue }
            let scope = paragraphs[max(0, hit.passage - 1)].lowerBound..<paragraphs[min(paragraphs.count - 1, hit.passage + 1)].upperBound
            let label = navigationEntry(contentsEntries, in: chapter, offset: match.lowerBound)?.label
                ?? String(appLocalized: "Section \(hit.unit + 1)")
            if let passage = ReaderAICurrentText.reflow(in: chapter, within: scope, at: match.lowerBound,
                                                       revision: revision, spineID: package.spine[hit.unit].resource.id,
                                                       sectionCount: package.spine.count, label: label,
                                                       limit: ReaderAIBookSearch.passageCharacters)?.passage,
               let target = passage.citation, !passages.contains(where: { $0.citation == target }),
               ReaderSearchText.normalize(passage.text).contains(ReaderSearchText.normalize(hit.match)) {
                passages.append(passage)
                if passages.count == ReaderAIBookSearch.maximumPassages { break }
            }
        }
        guard !passages.isEmpty else { throw ReaderAIBookSearch.Failure.noMatches }
        return passages
    }

    func aiSummarySource() -> ReaderAIBookSummary.Source? {
        guard ready, let book, let package, ReaderCloudMerge.isFingerprint(revision) else { return nil }
        let revision = revision
        let lease = readingLease
        let headings = package.spine.map { item in
            contentsEntries.first { $0.target?.path == item.resource.reference?.path }?.item.label
        }
        let units = headings.enumerated().map { index, heading in
            ReaderAIBookSummary.Unit(label: heading ?? String(appLocalized: "Section \(index + 1)"), group: index,
                                     heading: heading.map { "# " + $0 })
        }
        return .init(title: book.title, fingerprint: revision, kind: .sections, units: units) { index in
            if package.spine[index].resource.properties.contains("nav") { return .contents }
            let chapter: EBookChapter
            do { chapter = try await Self.readChapter(index, package, lease: lease) }
            catch is CancellationError { throw CancellationError() }
            catch { return .missing }
            let text = chapter.text.string as NSString
            let ranges = ReaderAIBookSummary.partitions(in: text, paragraphEnds: chapter.text.paragraphs.map(\.upperBound))
            let elements = chapter.elements.filter { !$0.range.isEmpty }
            func semantics(_ element: EBookChapter.Element) -> Set<String> {
                let attributes = element.attributes
                let values = [attributes["{http://www.idpf.org/2007/ops}type"], attributes["epub:type"], attributes["role"]]
                return Set(values.compactMap { $0 }.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) })
            }
            let backMatter: Set<String> = ["bibliography", "doc-bibliography", "index", "doc-index"]
            let omittedTypes: Set<String> = ["toc", "doc-toc", "page-list", "doc-pagelist", "pagebreak", "doc-pagebreak",
                                             "copyright-page", "banner", "contentinfo"]
            let omitted = elements.filter { !semantics($0).isDisjoint(with: omittedTypes.union(backMatter)) }
            let excluded = omitted.map(\.range).sorted { $0.lowerBound < $1.lowerBound }
            let body = ranges.flatMap { range -> [Range<Int>] in
                var cursor = range.lowerBound
                var pieces: [Range<Int>] = []
                for omission in excluded where omission.overlaps(range) {
                    if cursor < omission.lowerBound { pieces.append(cursor..<omission.lowerBound) }
                    cursor = max(cursor, omission.upperBound)
                }
                if cursor < range.upperBound { pieces.append(cursor..<range.upperBound) }
                return pieces
            }.filter { !text.substring(with: NSRange($0)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if body.isEmpty, !excluded.isEmpty {
                if omitted.contains(where: { semantics($0).contains("copyright-page") }) {
                    return .init(coverage: .frontMatter, passages: [])
                }
                if omitted.contains(where: { !semantics($0).isDisjoint(with: backMatter) }) {
                    return .init(coverage: .backMatter, passages: [])
                }
                return .contents
            }
            let structural = elements.compactMap { element -> (range: Range<Int>, prefix: String)? in
                let tags = semantics(element)
                if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(element.name) {
                    return (element.range, element.name == "h1" ? "# " : "## ")
                }
                if !tags.isDisjoint(with: ["footnote", "doc-footnote", "endnote", "doc-endnote"]) {
                    return (element.range, "> ")
                }
                return nil
            }
            var formatted: [String] = []
            let passages = body.compactMap { range -> ReaderAITextPassage? in
                guard let passage = ReaderAICurrentText.reflow(in: chapter, within: range, at: range.lowerBound,
                                            revision: revision, spineID: package.spine[index].resource.id,
                                            sectionCount: package.spine.count, label: units[index].label)?.passage else { return nil }
                var lines = passage.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
                for element in structural where range.lowerBound <= element.range.lowerBound && element.range.lowerBound < range.upperBound {
                    guard let first = chapter.extractedText(in: element.range)?.split(whereSeparator: \.isNewline).first else { continue }
                    let expected = first.trimmingCharacters(in: .whitespaces)
                    if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == expected }) {
                        lines[index] = element.prefix + lines[index]
                    }
                }
                formatted.append(lines.joined(separator: "\n"))
                return passage
            }
            guard !passages.isEmpty else { return .missing }
            return .init(coverage: passages.count == body.count ? .complete : .partial, passages: passages, formattedPassages: formatted)
        }
    }

    func openAICitation(_ target: ReaderAICitationTarget) async -> Bool {
        guard ready, target.isValid, let location = target.reflowLocation, let package,
              location.publicationRevision == revision, let index = section(for: location, allowsChapterPath: false) else { return false }
        let spineID = package.spine[index].resource.id
        let legacy = if case .web = target.anchor { true } else { false }
        guard legacy || !readOnly || location.spineID == spineID else { return false }
        if selectionTurning { cancelSpineSelection() }
        cancelNavigation()
        let token = navigationID
        let restoration = restorationID
        defer {
            if navigationID == token, restorationID == restoration { restorePendingJumpOrigin() }
        }
        do {
            let destination: Address
            let range: Range<Int>
            let ranges: [Int: Range<Int>]
            let loaded: EBookChapter?
            if location.epubRangeEnd != nil {
                guard let span = try await resolveSpineSelection(location, requiringExactAnchor: true), target.matches(span.text),
                      let first = span.range(in: span.start.section) else { return false }
                destination = Address(section: span.start.section, offset: span.start.offset)
                range = first
                ranges = Dictionary(uniqueKeysWithValues: span.fragments.map { ($0.section, $0.range) })
                loaded = nil
            } else {
                let chapter = try await chapter(for: index)
                guard token == navigationID, !Task.isCancelled,
                      let resolved = await Self.readCitationRange(target, in: chapter, package: package, revision: revision,
                                                                  spineID: spineID, exact: readOnly, lease: readingLease)
                else { return false }
                destination = Address(section: index, offset: resolved.lowerBound, pointsToText: chapter.isFixedPage)
                range = resolved
                ranges = [index: resolved]
                loaded = chapter
            }
            guard !Task.isCancelled,
                  let confirmed = try await moveAndConfirm(to: destination, chapter: loaded, token: token,
                                                           restoration: restoration, text: .citation(range)) else { return false }
            citedRanges = ranges
            recordJump(confirmed)
            publish(reading: false)
            return true
        } catch {
            return false
        }
    }

    func translationSelectionText() -> String {
        guard hasCompletedSelection else { return "" }
        if let selectedSpine { return selectedSpine.translationText }
        guard let chapter, let selection else { return "" }
        return chapter.translationText(in: selection)
    }

    func exportNotes(title: String) async throws -> ReaderMarkdownNotes {
        let id = sessionID
        var cached: EBookChapter?
        var entries: [ReaderMarkdownNotes.Entry] = []
        for mark in marks.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            try Task.checkCancellation()
            var quote: String?
            if mark.location.epubRangeEnd != nil {
                quote = try? await resolveSpineSelection(mark.location)?.text
            } else if let index = section(for: mark.location) {
                let source: EBookChapter?
                if let cached, cached.spineIndex == index { source = cached }
                else { source = try? await chapter(for: index); cached = source }
                if let source, let range = EBookAnchor.resolve(mark.location, in: source, revision: revision), !range.isEmpty {
                    quote = (source.text.string as NSString).substring(with: NSRange(range))
                }
            }
            guard id == sessionID else { throw CancellationError() }
            var reference = mark.createdAt.formatted(date: .abbreviated, time: .shortened)
            if quote == nil && mark.location.mayHaveTruncatedQuote { reference += " · " + String(appLocalized: "Saved excerpt only") }
            entries.append(.init(reference: reference, quote: quote ?? mark.location.quote, note: mark.note))
        }
        try Task.checkCancellation()
        return ReaderMarkdownNotes(title: title, entries: entries)
    }

    func clearPositionError() { positionError = nil }
    func clearSpeechError() { speechError = nil }
    func clearMarkError() { markError = nil }
    func clearSearchNavigationError() { searchNavigationError = nil }

    private func resolveSpineSelection(_ location: ReaderLocation, requiringExactAnchor: Bool = false) async throws
        -> EBookSpineSelection.Resolved? {
        guard let package else { return nil }
        return try await Self.readSpineSelection(location, in: package, revision: revision, lease: readingLease,
                                                requiringExactAnchor: requiringExactAnchor)
    }

    @concurrent
    private static func buildSpineSelection(from start: EBookSpineSelection.Point, to end: EBookSpineSelection.Point,
                                            in package: any ReaderReflowPublication, revision: String, lease: ReaderReadingLease?) async throws
        -> (location: ReaderLocation, content: EBookSpineSelection.Resolved)? {
        try withExtendedLifetime(lease) { try EBookSpineSelection.location(from: start, to: end, in: package, revision: revision) }
    }

    @concurrent
    private static func readSpineSelection(_ location: ReaderLocation, in package: any ReaderReflowPublication, revision: String,
                                           lease: ReaderReadingLease?, requiringExactAnchor: Bool) async throws
        -> EBookSpineSelection.Resolved? {
        try withExtendedLifetime(lease) {
            try EBookSpineSelection.resolve(location, in: package, revision: revision, requiringExactAnchor: requiringExactAnchor)
        }
    }

    @concurrent
    private static func readCitationRange(_ target: ReaderAICitationTarget, in chapter: EBookChapter,
                                          package: any ReaderReflowPublication, revision: String, spineID: String,
                                          exact: Bool, lease: ReaderReadingLease?) async -> Range<Int>? {
        withExtendedLifetime(lease) {
            if case .web = target.anchor, chapter.fixedMarkup,
               !EBookLayout.supportsFixedMarkup(chapter, in: package) { return nil }
            return target.reflowRange(in: chapter, revision: revision, requiringExactAnchor: exact, spineID: spineID)
        }
    }

    @concurrent
    private static func readPackage(_ file: URL, format: ReaderFormat) async throws
        -> (any ReaderReflowPublication, EPUBPackage.Navigation) {
        let package = try EPUBPackage.openReflow(file: file, format: format)
        let navigation = (try? package.navigation()) ?? .init(contents: [], pages: [])
        try Task.checkCancellation()
        return (package, navigation)
    }

    @concurrent
    private static func readChapter(_ index: Int, _ package: any ReaderReflowPublication,
                                    lease: ReaderReadingLease?) async throws -> EBookChapter {
        try withExtendedLifetime(lease) { try package.chapter(at: index) }
    }

    private func readProgressPages(_ section: Int, in package: any ReaderReflowPublication,
                                          configuration: EBookLayout.Configuration,
                                          titles: [(reference: EBookReference, title: String, id: Int)],
                                          lease: ReaderReadingLease?, joinedIllustration: Bool = false) async throws -> (pages: ReaderEbookPosition.ChapterPages,
                                                                                     illustration: (section: Int, leaf: Int)?,
                                                                                     continuation: Int?) {
        var settings = configuration
        // Page turn animation does not affect pagination. Use the live value
        // so a job shared with navigation yields an exact configuration hit.
        settings.appearance.pageTurnEffect = appearance.pageTurnEffect
        #if os(macOS)
        settings.appearance.theme = appearance.theme
        settings.appearance.epubDrawingBackend = appearance.epubDrawingBackend
        #endif
        let layout: EBookLayout
        if let existing = recentPageLayouts.first(where: {
            $0.chapter.spineIndex == section && $0.configuration == settings
        }) {
            layout = existing
        } else {
            layout = try await paginationWork.load(section, in: package, settings: settings, lease: lease)
        }
        try Task.checkCancellation()
        let chapter = layout.chapter
        let resolved = titles.compactMap { entry in
            chapter.offset(for: entry.reference).map {
                ReaderEbookPosition.ChapterTitle(offset: $0, title: entry.title, navigationID: entry.id)
            }
        }.sorted { $0.offset < $1.offset }
        let illustration = layout.followingIllustrationSection.flatMap { section in
            layout.followingIllustrationLeafNumber.map { (section: section, leaf: $0) }
        }
        let finalPage = layout.pages.count - 1
        let hasSeparateContinuation = layout.positionPageCenters(onPage: finalPage).count
            > layout.positionPageCenters(onPage: finalPage, includesContinuation: false).count
        let continuation = joinedIllustration && !hasSeparateContinuation
            ? nil : layout.followingContinuation?.layout.chapter.spineIndex
        return (layout.progressPages(titles: resolved, includesContinuation: !joinedIllustration), illustration, continuation)
    }

    @concurrent
    private static func decodeIllustrations(_ requests: [EBookDecodedImages.Request], in package: any ChapterFlowPublication,
                                            lease: ReaderReadingLease?) async {
        withExtendedLifetime(lease) {
            for request in requests {
                guard !Task.isCancelled else { return }
                package.decodedImages.preparePoster(request, in: package)
            }
        }
    }

    @concurrent
    private static func readImageDimensions(_ images: [EBookReference], in package: any ReaderReflowPublication,
                                            lease: ReaderReadingLease?) async throws -> [EBookReference: EBookLayout.ImageDimensions] {
        try withExtendedLifetime(lease) { try EBookLayout.measureImages(images, in: package) }
    }
}
extension CGPoint {
    var bookPoint: Point2D { .init(x: x, y: y) }
}
extension Point2D {
    var platformPoint: CGPoint { .init(x: x, y: y) }
}
extension Size2D {
    var platformSize: CGSize { .init(width: width, height: height) }
}
