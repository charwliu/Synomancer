import SwiftUI

struct ReaderReflowOutlineItem: Identifiable {
    let id: Int
    let label: String
    let href: String?
    let progressID: Int?
    let depth: Int
}

struct ReaderReflowSearchItem: Identifiable {
    var id: String { cfi }
    let cfi: String
    let text: String
}

struct ReaderReflowProgress: Decodable {
    let chapter: String?
    let chapterID: Int?
    let page: String?
    let pageID: Int?
    let sectionIndex: Int?
    let sectionCount: Int?
    let fraction: Double?
    let rightToLeft: Bool?
    var singleFixedPage: Bool? = nil
    var spread: Bool? = nil
}

@MainActor
protocol ReaderReflowSession: AnyObject {
    associatedtype ReadingSurface: View
    var speechID: UUID { get }
    var toggleReadingControls: (() -> Void)? { get set }
    var acceptsPageArrows: Bool { get set }
    var outline: [ReaderReflowOutlineItem] { get }
    var pages: [ReaderReflowOutlineItem] { get }
    var progress: ReaderReflowProgress? { get }
    var ebookPosition: ReaderEbookPosition? { get }
    var ebookFooter: ReaderEbookFooterPosition? { get }
    var showsTwoPages: Bool { get }
    var fixed: Bool { get }
    var supportsFixedSpreads: Bool { get }
    var ready: Bool { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    var canGoToPreviousPage: Bool { get }
    var canGoToNextPage: Bool { get }
    var matches: [ReaderReflowSearchItem] { get }
    var searching: Bool { get }
    var textIndex: ReaderSearchSession { get }
    var selectedLocation: ReaderLocation? { get }
    var marks: [ReaderTextMark] { get }
    var hasLoadedMarks: Bool { get }
    var error: String? { get }
    var appearanceStore: ReaderWebAppearanceStore { get }
    var positionError: String? { get }
    var speechError: String? { get }
    var markError: String? { get }
    var searchNavigationError: String? { get }

    func readingSurface(acceptsArrows: Bool, pageMode: Bool) -> ReadingSurface
    func open(file: URL, book: ReaderBook, edition: ReaderDerivedEPUB?, initialPosition: ReaderLocation?, appearance: ReaderWebAppearance,
              location: @escaping (ReaderLocation, Bool, Bool) -> Void, restored: (() -> Void)?,
              external: @escaping (URL) -> Void) async
    func deactivate()
    func stop()
    func turnFromEdge(_ right: Bool)
    func previewEbookPosition(_ fraction: Double) -> ReaderEbookPosition?
    func seekEbookPosition(_ fraction: Double)
    func prepareEbookPreview(_ fraction: Double?)
    func navigate(_ direction: String, _ value: String)
    @discardableResult func goToAnchor(_ location: ReaderLocation, recordsReading: Bool) async -> ReaderLocation?
    // Return a location only after an exact restoration, so approximate display never adopts the saved branch.
    func resumeReading(at location: ReaderLocation) async -> ReaderLocation?
    func applyAppearance(_ settings: ReaderWebAppearance)
    func resetMagnification()
    func readAloud(selection: String?)
    func stopReading()
    func search(_ query: String)
    func cancelSearch()
    func openSearchHit(_ hit: ReaderSearchHit)
    func reloadMarks() async
    func addTextMark(color: ReaderTextMark.Color)
    func saveTextMark(_ mark: ReaderTextMark)
    func updateTextMark(_ id: String, note: String?, color: ReaderTextMark.Color?)
    func removeTextMark(_ mark: ReaderTextMark)
    func removeTextMarks(_ ids: Set<String>) async throws
    func relocateTextMark(_ mark: ReaderTextMark)
    func selectionText(_ selector: String) async -> String?
    func aiSelectionPassage() async -> ReaderAITextPassage?
    func excerptPassage(for mark: ReaderTextMark) async throws -> ReaderAITextPassage?
    func aiCurrentText() -> ReaderAICurrentText?
    func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage]
    func aiSummarySource() -> ReaderAIBookSummary.Source?
    func openAICitation(_ target: ReaderAICitationTarget) async -> Bool
    func exportNotes(title: String) async throws -> ReaderMarkdownNotes
    func clearPositionError()
    func clearSpeechError()
    func clearMarkError()
    func clearSearchNavigationError()
}

extension ReaderReflowSession {
    var supportsFixedSpreads: Bool { false }
    func prepareEbookPreview(_ fraction: Double?) {}
    func navigate(_ direction: String) { navigate(direction, "") }
    func readAloud() { readAloud(selection: nil) }

    func aiSelectionPassage() async -> ReaderAITextPassage? {
        guard let location = selectedLocation, let selector = location.selector,
              let text = await selectionText(selector), !Task.isCancelled, selectedLocation == location else { return nil }
        return ReaderAITextPassage(text: text)
    }

    func openAICitation(_ target: ReaderAICitationTarget) async -> Bool { false }
    func aiCurrentText() -> ReaderAICurrentText? { nil }
    func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage] {
        throw ReaderAIBookSearch.Failure.unavailable
    }
    func aiSummarySource() -> ReaderAIBookSummary.Source? { nil }
}
