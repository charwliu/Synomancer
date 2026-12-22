import Foundation
import CoreGraphics

public struct EBookViewport: Codable, Hashable, Sendable {
    public enum Fit: String, Codable, Sendable { case page, width, actualSize }
    public var crop: CGRect
    public var fit: Fit = .page
    public var zoom: Double = 1
    public var pixelsPerPoint: Double = 1
    public var focusedRegion: CGRect?
    public init(crop: CGRect) { self.crop = crop }
}

public struct EBookAppearance: Codable, Hashable, Sendable {
    public enum Theme: String, Codable, Sendable { case light, paper, dark }
    public var theme: Theme = .light
    public var foregroundRGBA: UInt32?
    public var backgroundRGBA: UInt32?
    public var usesPublisherColors = true
    public init() {}
}

public typealias EBookPageID = UUID
public enum EBookSelectionUnit: Sendable { case character, word, sentence, paragraph }
public enum EBookHitResult: Sendable {
    case text(EBookLocation)
    case link(EBookTarget), footnote(EBookTarget), endnote(EBookTarget)
    case image(PublicationResourceID), formula(UUID), table(UUID), ruby(EBookSpan)
    case annotation(UUID)
}

public struct EBookCaret: Sendable {
    public let location: EBookLocation
    public let rect: CGRect
    public init(location: EBookLocation, rect: CGRect) {
        self.location = location
        self.rect = rect
    }
}

public enum EBookAccessibilityRole: Sendable {
    case heading, text, link, image, table, formula, note
}

public protocol EBookAccessibilityElement: Sendable {
    var role: EBookAccessibilityRole { get }
    var label: String { get }
    var frames: [CGRect] { get }
    var target: EBookTarget? { get }
}

public protocol EBookTextCluster: Sendable {
    var span: EBookSpan { get }
    var rects: [CGRect] { get }
    var carets: [EBookCaret] { get }
}

public protocol EBookBookmarkLeaf: Sendable {
    var bounds: CGRect { get }
    var anchor: EBookLocator { get }
}

public protocol EBookInteractionMap: Sendable {
    var clusters: [any EBookTextCluster] { get }
    var accessibility: [any EBookAccessibilityElement] { get }
    var leaves: [any EBookBookmarkLeaf] { get }
    func hits(at point: CGPoint) -> [EBookHitResult]
    func caret(at point: CGPoint) -> EBookCaret?
    func selectionRects(for span: EBookSpan) -> [CGRect]
}

public protocol EBookPage: Sendable {
    var id: EBookPageID { get }
    var sessionID: UUID { get }
    var contentRevision: String { get }
    var layoutID: UUID { get }
    var bounds: CGRect { get }
    var spans: [EBookSpan] { get }
    var interaction: any EBookInteractionMap { get }
}

public protocol EBookLeaf: EBookBookmarkLeaf {
    var spans: [EBookSpan] { get }
}

public protocol EBookDisplayUnit: EBookPage {
    var readingLeaves: [any EBookLeaf] { get }
}

public enum EBookPriority: Int, Sendable { case background, adjacent, visible }

public struct EBookRevision: Hashable, Sendable {
    public let content: String
    public let layout: UUID
    public let appearance: UInt64
    public let overlay: UInt64
    public init(content: String, layout: UUID, appearance: UInt64, overlay: UInt64) {
        self.content = content
        self.layout = layout
        self.appearance = appearance
        self.overlay = overlay
    }
}

public enum EBookOverlayKind: Sendable {
    case highlight, underline, wavyUnderline, selection, search, speech, note
}
public enum EBookOverlayGeometry: Sendable {
    case text(EBookSpan), region(CGRect)
}
public struct EBookOverlay: Sendable {
    public let id: UUID
    public let kind: EBookOverlayKind
    public let geometry: EBookOverlayGeometry
    public let rgba: UInt32
    public init(id: UUID, kind: EBookOverlayKind, geometry: EBookOverlayGeometry, rgba: UInt32) {
        self.id = id
        self.kind = kind
        self.geometry = geometry
        self.rgba = rgba
    }
}

public struct EBookRenderOptions: Sendable {
    public var viewport: EBookViewport
    public var appearance: EBookAppearance
    public var targetSize: CGSize? = nil
    public var fillsPaper = true
    public var priority: EBookPriority = .visible
    public var dirtyRects: [CGRect]?
    public init(viewport: EBookViewport, appearance: EBookAppearance = .init()) {
        self.viewport = viewport
        self.appearance = appearance
    }
}

public struct EBookRenderRequest: Sendable {
    public let page: any EBookPage
    public let revision: EBookRevision
    public let options: EBookRenderOptions
    public let overlays: [EBookOverlay]
    public init(page: any EBookPage, revision: EBookRevision,
                options: EBookRenderOptions, overlays: [EBookOverlay] = []) throws {
        guard page.layoutID == revision.layout, page.contentRevision == revision.content
        else { throw EBookError.staleRevision }
        let v = options.viewport
        guard v.zoom.isFinite, v.zoom > 0, v.pixelsPerPoint.isFinite, v.pixelsPerPoint > 0,
              v.crop.minX.isFinite, v.crop.minY.isFinite, v.crop.maxX.isFinite, v.crop.maxY.isFinite,
              v.crop.size.width > 0, v.crop.size.height > 0, !v.crop.isInfinite, v.crop.intersects(page.bounds)
        else { throw EBookError.invalidConfiguration }
        self.page = page
        self.revision = revision
        self.options = options
        self.overlays = overlays
    }
}

public protocol EBookPageSnapshot: Sendable {
    var request: EBookRenderRequest { get }
    var interaction: any EBookInteractionMap { get }
    var pageToViewport: CGAffineTransform { get }
}

public protocol EBookSnapshotPreparing: Sendable {
    func prepare(_ request: EBookRenderRequest) async throws -> any EBookPageSnapshot
}

public extension EBookRenderRequest {
    var viewportSize: CGSize { options.targetSize ?? page.bounds.size }

    func viewportTransform() throws -> CGAffineTransform {
        let v = options.viewport
        let size = viewportSize
        func valid(_ rect: CGRect) -> Bool {
            rect.size.width > 0 && rect.size.height > 0 && !rect.isInfinite &&
            [rect.minX, rect.maxX, rect.minY, rect.maxY].allSatisfy { $0.isFinite }
        }
        func validPixels(_ length: CGFloat) -> Bool {
            let pixels = (length * v.pixelsPerPoint).rounded(.up)
            return pixels > 0 && Int(exactly: pixels) != nil
        }
        guard valid(page.bounds), valid(v.crop), valid(CGRect(origin: .zero, size: size)),
              validPixels(size.width), validPixels(size.height),
              v.focusedRegion.map(valid) ?? true else { throw EBookError.invalidConfiguration }
        let clip = page.bounds.intersection(v.crop)
        let source = clip.intersection(v.focusedRegion ?? clip)
        guard valid(source) else { throw EBookError.invalidConfiguration }
        let fit: CGFloat
        switch v.fit {
        case .page: fit = min(size.width / source.width, size.height / source.height)
        case .width: fit = size.width / source.width
        case .actualSize: fit = 1
        }
        let scale = fit * CGFloat(v.zoom)
        let x = size.width / 2 - source.midX * scale
        let y = v.fit == .width ? -source.minY * scale : size.height / 2 - source.midY * scale
        let pixels = scale * CGFloat(v.pixelsPerPoint)
        guard scale > 0, pixels > 0,
              [scale, scale * scale, 1 / (scale * scale), pixels, x, y, x / scale, y / scale,
               x * v.pixelsPerPoint, y * v.pixelsPerPoint].allSatisfy({ $0.isFinite })
        else { throw EBookError.invalidConfiguration }
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y)
    }
}
