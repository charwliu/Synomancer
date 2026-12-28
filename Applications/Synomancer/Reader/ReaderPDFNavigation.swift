import EBookSystemRenderer
import Foundation
import PDFKit
@_spi(PDFRendering) import struct PDFCore.PDFReadingPage
import struct PDFCore.PageGeometry
@_spi(PDFRendering) import struct PDFCore.PDFPagePreview
import os
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension PDFPage {
    // Keep the live annotation list separate from the page stream. A drag
    // can replace just the body without changing either page's visibility.
    @MainActor func readerPreview(box: PDFDisplayBox = .cropBox, body: PDFPage? = nil,
                                  foreground: [PDFAnnotation] = [], surface: ReaderPDFNavigationView? = nil) -> PDFPagePreview {
        PDFPagePreview(id: ObjectIdentifier(self), label: label, page: (body ?? self).pageRef,
                       crop: bounds(for: box), rotation: rotation) { [self, weak surface] context in
            func paint(_ annotation: PDFAnnotation) {
                context.saveGState()
                annotation.draw(with: box, in: context)
                context.restoreGState()
            }
            if displaysAnnotations {
                for mark in annotations where mark.shouldDisplay { paint(mark) }
            }
            if let surface {
                #if os(macOS)
                let managed = surface.screenAnnotations(on: self)
                #else
                let managed = surface.artwork.visible(on: self)
                #endif
                for mark in managed where !mark.shouldDisplay || !displaysAnnotations { paint(mark) }
            }
            for mark in foreground where !mark.shouldDisplay || !displaysAnnotations ||
                !annotations.contains(where: { $0 === mark }) { paint(mark) }
        }
    }
}

#if os(macOS)
enum ReaderPDFDeleteShortcut {
    static func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 0x33, 0x75: return true // Backspace and forward Delete.
        default:
            guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
            return [NSBackspaceCharacter, NSDeleteCharacter, NSDeleteFunctionKey].contains(Int(scalar.value))
        }
    }
}
#endif

enum ReaderPDFPageLookup: Equatable {
    case page(Int)
    case matches([Int])
    case invalid

    static func resolve(_ input: String, labels: [String?], physicalOnly: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .invalid }
        if !physicalOnly {
            let exact = labels.indices.filter { labels[$0] == query }
            let matches = exact.isEmpty
                ? labels.indices.filter { labels[$0]?.compare(query, options: .caseInsensitive) == .orderedSame }
                : exact
            if matches.count == 1, let index = matches.first { return .page(index) }
            if !matches.isEmpty { return .matches(matches) }
        }
        return resolveNumber(query, count: labels.count)
    }

    static func resolveNumber(_ input: String, count: Int) -> Self {
        guard let number = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)),
              number > 0, number <= count else { return .invalid }
        return .page(number - 1)
    }
}

struct ReaderPDFChapterTitles {
    private struct Entry {
        let page: Int
        let offset: CGFloat
        let path: [Int]
        let title: String
    }

    private let entries: [Entry]

    init(document: PDFDocument) {
        guard let root = document.outlineRoot else { entries = []; return }
        var pending = [(item: root, path: [Int]())]
        var visited: Set<PDFOutline> = []
        var entries: [Entry] = []
        while let (item, path) = pending.popLast() {
            guard visited.insert(item).inserted else { continue }
            for index in (0..<item.numberOfChildren).reversed() {
                if let child = item.child(at: index) { pending.append((child, path + [index])) }
            }
            guard !path.isEmpty, let title = item.label?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let destination = item.destination, let page = destination.page, page.document === document else { continue }
            let index = document.index(for: page)
            guard (0..<document.pageCount).contains(index) else { continue }
            entries.append(Entry(page: index, offset: Self.offset(of: destination.point, on: page) ?? 0,
                                 path: path, title: title))
        }
        self.entries = entries.sorted { ($0.page, $0.offset, $0.path.count) < ($1.page, $1.offset, $1.path.count) }
    }

    func title(at index: Int, on page: PDFPage, point: ReaderPDFPagePoint?) -> String? {
        entry(at: index, on: page, point: point)?.title
    }

    func outlinePath(at index: Int, on page: PDFPage, point: ReaderPDFPagePoint?) -> [Int]? {
        entry(at: index, on: page, point: point)?.path
    }

    private func entry(at index: Int, on page: PDFPage, point: ReaderPDFPagePoint?) -> Entry? {
        // Find the last heading at or before the reading point. Equal destinations
        // are sorted by depth so the most specific chapter wins.
        let offset = point.flatMap { Self.offset(of: CGPoint(x: $0.x, y: $0.y), on: page) }
        var lower = 0
        var upper = entries.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            let candidate = entries[mid]
            if candidate.page < index || (candidate.page == index && candidate.offset <= (offset ?? -1)) {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        // Page-only bookmarks use the first heading on the page.
        if offset == nil, lower < entries.count, entries[lower].page == index {
            let first = entries[lower].offset
            while lower < entries.count, entries[lower].page == index, entries[lower].offset == first {
                lower += 1
            }
        }
        return lower == 0 ? nil : entries[lower - 1]
    }

    static func suggestedOutlineTitle(at index: Int, selectedText: String?, pageText: @autoclosure () -> String?) -> String {
        if let selectedText {
            // Respect the PDF writer's byte limit without splitting a character.
            var title = ""
            var bytes = 0
            var space = false
            for character in selectedText {
                if character.isWhitespace || character.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                    space = !title.isEmpty
                    continue
                }
                bytes += character.utf8.count + (space ? 1 : 0)
                guard bytes <= 1024 else { break }
                if space { title.append(" ") }
                title.append(character)
                space = false
            }
            if !title.isEmpty { return title }
        }
        return pageText().flatMap(numberedHeading) ?? "Page \(index + 1)"
    }

    static func numberedHeading(in text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            let title = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if title.range(of: #"^Chapter [0-9]{1,4}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                // Normalise mixed-case small caps extracted by PDFKit.
                let label = title.hasPrefix("Chapter ") ? title : title.uppercased()
                let connectors: Set<Substring> = ["a", "an", "and", "as", "at", "by", "for", "from",
                                                  "in", "of", "on", "or", "the", "to", "with"]
                var heading = label
                // A chapter opener may contain an illustration before a wrapped title.
                for next in lines.dropFirst(index + 1).prefix(6) {
                    let part = next.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    if part.isEmpty || part == "\u{FFFC}" || part.lowercased() == "attachment.tiff" { continue }
                    guard part.count <= 48, heading.count + part.count < 100,
                          part.contains(where: \.isUppercase),
                          part.range(of: #"^[\p{L}\p{M}\d’' -]+$"#, options: .regularExpression) != nil,
                          part.split(separator: " ").allSatisfy({ word in
                              word.first?.isUppercase == true || word.first?.isNumber == true || connectors.contains(word)
                          }) else { break }
                    heading += " " + part
                }
                if heading != label { return heading }
            }
            guard title.count <= 100, title.utf8.count <= 1024,
                  !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  title.range(of: #"^(?:\d{1,3}(?:\.|(?:\.\d{1,3})+) |第[一二三四五六七八九十百零〇\d]+[章节篇] *|Chapter \d+[:. ]+)\S"#,
                              options: [.regularExpression, .caseInsensitive]) != nil,
                  title.rangeOfCharacter(from: .letters) != nil,
                  title.range(of: #"[。！？；.!?;]$|\.{3,}|…{2,}"#, options: .regularExpression) == nil else { continue }
            return title
        }
        return nil
    }

    private static func offset(of point: CGPoint, on page: PDFPage) -> CGFloat? {
        let box = page.bounds(for: .cropBox)
        let coordinate: CGFloat
        let origin: CGFloat
        let length: CGFloat
        switch ((page.rotation % 360) + 360) % 360 {
        case 90: (coordinate, origin, length) = (point.x, box.minX, box.width)
        case 180: (coordinate, origin, length) = (point.y, box.minY, box.height)
        case 270: (coordinate, origin, length) = (-point.x, -box.maxX, box.width)
        default: (coordinate, origin, length) = (-point.y, -box.maxY, box.height)
        }
        guard coordinate.isFinite, abs(coordinate) != abs(kPDFDestinationUnspecifiedValue), length > 0 else { return nil }
        return min(1, max(0, (coordinate - origin) / length))
    }
}

struct ReaderPDFJumpHistory {
    enum Direction { case backward, forward }

    struct Viewport: Equatable {
        struct ScrollPosition: Equatable {
            let offset: CGPoint
            let size: CGSize
            let scale: CGFloat
            let layout: PDFDisplayMode
            let fingerprint: String

            func rebased(to fingerprint: String) -> Self {
                .init(offset: offset, size: size, scale: scale, layout: layout, fingerprint: fingerprint)
            }

            func hasSameGeometry(as other: Self) -> Bool {
                fingerprint == other.fingerprint && layout == other.layout
                    && abs(size.width - other.size.width) < 0.001 && abs(size.height - other.size.height) < 0.001
                    && abs(scale - other.scale) < 0.001
            }

            func isNear(_ other: Self) -> Bool {
                abs(offset.x - other.offset.x) < 1 && abs(offset.y - other.offset.y) < 1
            }
        }

        let pageID: String
        let point: CGPoint?
        var scroll: ScrollPosition? = nil
        var scale: CGFloat? = nil

        func isNear(_ other: Self) -> Bool {
            guard pageID == other.pageID else { return false }
            if let scale, let otherScale = other.scale, abs(scale - otherScale) > 0.001 { return false }
            if let scroll, let otherScroll = other.scroll, scroll.hasSameGeometry(as: otherScroll) {
                return scroll.isNear(otherScroll)
            }
            guard let point, let otherPoint = other.point else { return true }
            return abs(point.x - otherPoint.x) < 1 && abs(point.y - otherPoint.y) < 1
        }
    }

    private static let limit = 100
    private var backward: [Viewport] = []
    private var forward: [Viewport] = []

    var canGoBack: Bool { !backward.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    mutating func record(from origin: Viewport, to destination: Viewport) {
        guard !origin.isNear(destination) else { return }
        Self.append(origin, to: &backward)
        forward.removeAll()
    }

    func target(for direction: Direction) -> Viewport? {
        direction == .backward ? backward.last : forward.last
    }

    @discardableResult
    mutating func confirm(_ direction: Direction, from origin: Viewport, to target: Viewport) -> Bool {
        guard self.target(for: direction) == target else { return false }
        switch direction {
        case .backward:
            backward.removeLast()
            Self.append(origin, to: &forward)
        case .forward:
            forward.removeLast()
            Self.append(origin, to: &backward)
        }
        return true
    }

    mutating func retainPages(_ pageIDs: [String]) {
        let retained = Set(pageIDs)
        backward.removeAll { !retained.contains($0.pageID) }
        forward.removeAll { !retained.contains($0.pageID) }
    }

    private static func append(_ viewport: Viewport, to locations: inout [Viewport]) {
        if locations.count == limit { locations.removeFirst() }
        locations.append(viewport)
    }
}

@MainActor
final class ReaderPDFNavigationInput {
    private var lastAction: ContinuousClock.Instant?
    private var scrollPosition: ReaderPDFJumpHistory.Viewport.ScrollPosition?
    private var allowsPageLayoutChange = false

    func begin(at position: ReaderPDFJumpHistory.Viewport.ScrollPosition?, explicitPageChange: Bool = false) {
        let sameGeometry = position.map { scrollPosition?.hasSameGeometry(as: $0) == true } == true
        if !isRecent() || !sameGeometry { scrollPosition = position }
        allowsPageLayoutChange = explicitPageChange
        lastAction = .now
    }

    func reset() {
        lastAction = nil
        scrollPosition = nil
        allowsPageLayoutChange = false
    }

    func isRecent(allowingMomentum: Bool = false) -> Bool {
        guard let lastAction else { return false }
        return allowingMomentum || lastAction.duration(to: .now) < .milliseconds(500)
    }

    func canReportPageChange(at position: ReaderPDFJumpHistory.Viewport.ScrollPosition?,
                             allowingMomentum: Bool) -> Bool {
        guard isRecent(allowingMomentum: allowingMomentum) else { return false }
        if allowsPageLayoutChange { return true }
        guard let position else { return scrollPosition == nil }
        return scrollPosition?.hasSameGeometry(as: position) == true
    }

    func captureScroll(in view: ReaderPDFNavigationView, pageIDs: [String], fingerprint: String,
                       allowingMomentum: Bool) -> ReaderLocation? {
        guard let document = view.document, let page = view.readingFocusPage, page.document === document,
              let point = view.readingPagePoint(on: page),
              let position = view.readingScrollPosition(fingerprint: fingerprint) else { return nil }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index), consumeScroll(to: position, allowingMomentum: allowingMomentum) else { return nil }
        return ReaderLocation(pageIndex: index, pdfPageID: pageIDs[index],
                              progression: Double(index + 1) / Double(document.pageCount), pdfPagePoint: point)
    }

    func consumeScroll(to position: ReaderPDFJumpHistory.Viewport.ScrollPosition, allowingMomentum: Bool) -> Bool {
        guard isRecent(allowingMomentum: allowingMomentum), let prior = scrollPosition else { return false }
        guard prior.hasSameGeometry(as: position) else {
            scrollPosition = nil
            return false
        }
        guard !prior.isNear(position) else { return false }
        scrollPosition = position
        return true
    }
}

#if os(macOS)
private typealias ReaderPDFOCRHighlightHost = NSView
private typealias ReaderPDFNativeScrollView = NSScrollView
#else
private typealias ReaderPDFOCRHighlightHost = UIView
private typealias ReaderPDFNativeScrollView = UIScrollView
#endif

@MainActor
private final class ReaderPDFOCRHighlightView: ReaderPDFOCRHighlightHost {
    private var regions: [CGRect] = []
    private var contour: CGPath?
    private var selecting = false
    private var handles: [CGRect] = []
    var narration = false
    var cursor = false

    func setRegions(_ regions: [CGRect], selecting: Bool, handles: [CGRect], contour: CGPath? = nil) {
        guard self.regions != regions || self.selecting != selecting || self.handles != handles
            || self.contour != contour else { return }
        self.contour = contour
        self.handles = handles
        self.regions = regions
        self.selecting = selecting
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    #if os(macOS)
    override func hitTest(_ point: CGPoint) -> NSView? { nil }
    #endif

    override func draw(_ dirtyRect: CGRect) {
        #if os(macOS)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        #else
        guard let context = UIGraphicsGetCurrentContext() else { return }
        #endif
        if let contour {
            // A narrow halo follows the ink, including counters and curved edges.
            context.setLineJoin(.round)
            context.setLineWidth(2.5)
            context.setStrokeColor(selecting ? CGColor(red: 0.05, green: 0.39, blue: 0.85, alpha: 0.75)
                                             : CGColor(red: 1, green: 0.69, blue: 0, alpha: 0.8))
            context.setFillColor(selecting ? CGColor(red: 0.15, green: 0.51, blue: 0.94, alpha: 0.35)
                                           : CGColor(red: 1, green: 0.79, blue: 0.05, alpha: 0.42))
            context.addPath(contour)
            context.drawPath(using: .fillStroke)
        }
        if cursor {
            context.setFillColor(CGColor(red: 0.05, green: 0.46, blue: 0.98, alpha: 1))
            context.fill(regions)
            return
        }
        if narration {
            context.setFillColor(CGColor(red: 0.15, green: 0.51, blue: 0.94, alpha: 0.30))
            context.fill(regions)
            return
        }
        let fill = selecting ? CGColor(red: 0.15, green: 0.51, blue: 0.94, alpha: 0.24)
            : CGColor(red: 1, green: 0.77, blue: 0.12, alpha: 0.23)
        let stroke = selecting ? CGColor(red: 0.05, green: 0.39, blue: 0.85, alpha: 0.9)
            : CGColor(red: 0.8, green: 0.55, blue: 0, alpha: 0.9)
        context.setFillColor(fill)
        context.setStrokeColor(stroke)
        for rect in regions {
            context.fill(rect)
            context.stroke(rect, width: 1)
        }
        context.setFillColor(stroke)
        for handle in handles {
            context.fill(handle)
            let cap = handle.height > handle.width
                ? CGPoint(x: handle.midX, y: handle.maxY)
                : CGPoint(x: handle.maxX, y: handle.midY)
            context.fillEllipse(in: CGRect(x: cap.x - 4, y: cap.y - 4, width: 8, height: 8))
        }
    }
}

#if os(macOS)
@MainActor
private final class ReaderPDFAnnotationSurface: NSView {
    struct Page: Equatable {
        let frame: CGRect
        let scale: CGSize
        let annotations: [PDFAnnotation]
    }

    var pages: [Page] = [] { didSet { needsDisplay = true } }
    var displayBox: PDFDisplayBox = .cropBox
    var annotationMove: (annotation: PDFAnnotation, offset: CGSize)? { didSet { needsDisplay = true } }
    var drawingPreview: (original: PDFAnnotation, replacement: PDFAnnotation)? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: CGPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    // PDFKit can magnify the document without changing page frames. AppKit
    // supplies the backing scale, so invalidate without scaling the path twice.
    private var lastPixelScale: CGFloat = 0
    func refreshPixelScale() {
        let scale = convertToBacking(NSRect(x: 0, y: 0, width: 1, height: 1)).width
        guard abs(scale - lastPixelScale) > 0.0001 else { return }
        lastPixelScale = scale
        needsDisplay = true
    }

    override func draw(_ dirtyRect: CGRect) {
        let dirtyViewport = bounds.intersection(dirtyRect)
        guard !dirtyViewport.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        for page in pages where page.frame.intersects(dirtyViewport) {
            context.saveGState()
            context.clip(to: page.frame.intersection(dirtyViewport))
            for original in page.annotations {
                let annotation = drawingPreview.flatMap { $0.original === original ? $0.replacement : nil } ?? original
                context.saveGState()
                context.translateBy(x: page.frame.minX, y: page.frame.maxY)
                if let move = annotationMove, move.annotation === annotation {
                    context.translateBy(x: move.offset.width, y: move.offset.height)
                }
                context.scaleBy(x: page.scale.width, y: -page.scale.height)
                annotation.draw(with: displayBox, in: context)
                context.restoreGState()
            }
            context.restoreGState()
        }
    }

}
#endif

/// Scroll events can arrive faster than the display. Keep visual feedback at
/// frame rate, but avoid publishing every intermediate point to Handoff and storage.
struct ReaderPDFScrollFrames {
    private var dirty = false
    private var pendingPosition = false
    private var lastCapture: CFTimeInterval?

    mutating func schedule() { dirty = true }

    mutating func next(at time: CFTimeInterval) -> (redraw: Bool, capture: Bool) {
        guard dirty else {
            let capture = pendingPosition
            self = .init()
            return (false, capture)
        }
        dirty = false
        let capture = lastCapture.map { time - $0 >= 0.1 } ?? true
        if capture { lastCapture = time }
        pendingPosition = !capture
        return (true, capture)
    }
}

#if os(macOS)
typealias ReaderArtworkView = NSView
#else
typealias ReaderArtworkView = UIView
#endif

/// PDFKit positions this view with its page. Never apply the scroll offset or
/// zoom to the paths a second time. Only the backing resolution tracks zoom.
@MainActor
class ReaderPDFArtworkPage: ReaderArtworkView {
    weak var page: PDFPage?
    weak var owner: ReaderPDFArtwork?
    weak var reader: PDFView?
    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        refreshScale()
    }

    func refreshScale() {
        guard let reader, bounds.width > 0, bounds.height > 0 else { return }
        let pixels = reader.traitCollection.displayScale * reader.scaleFactor
        let scale = min(max(1, pixels), 4096 / max(bounds.width, bounds.height))
        if abs(contentScaleFactor - scale) > 0.001 {
            contentScaleFactor = scale
            setNeedsDisplay()
        }
    }
    #endif

    override func draw(_ rect: CGRect) {
        guard let page, let reader, let owner, page.displaysAnnotations else { return }
        let box = reader.displayBox
        let paper = page.bounds(for: box)
        guard !paper.isEmpty, !bounds.isEmpty else { return }
        #if os(macOS)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        #else
        guard let context = UIGraphicsGetCurrentContext() else { return }
        #endif
        context.saveGState()
        defer { context.restoreGState() }
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.concatenate(drawingTransform(for: paper, in: reader, on: page))
        for annotation in owner.visible(on: page) {
            context.saveGState()
            annotation.draw(with: box, in: context)
            context.restoreGState()
        }
    }

    // PDFKit rounds overlay bounds and rotates the view itself. Map the
    // displayed page axes back into this view so PDFAnnotation.draw can
    // apply the page transform exactly once, including nonzero crop origins.
    func drawingTransform(for paper: CGRect, in reader: PDFView, on page: PDFPage) -> CGAffineTransform {
        let frame = reader.convert(paper, from: page).standardized
        #if os(macOS)
        let bottom = reader.isFlipped ? frame.maxY : frame.minY
        let top = reader.isFlipped ? frame.minY : frame.maxY
        #else
        let bottom = frame.maxY
        let top = frame.minY
        #endif
        let origin = convert(CGPoint(x: frame.minX, y: bottom), from: reader)
        let right = convert(CGPoint(x: frame.maxX, y: bottom), from: reader)
        let up = convert(CGPoint(x: frame.minX, y: top), from: reader)
        let sideways = !page.rotation.isMultiple(of: 180)
        let width = sideways ? paper.height : paper.width
        let height = sideways ? paper.width : paper.height
        return CGAffineTransform(a: (right.x - origin.x) / width, b: (right.y - origin.y) / width,
                                 c: (up.x - origin.x) / height, d: (up.y - origin.y) / height,
                                 tx: origin.x, ty: origin.y)
    }
}

@MainActor
final class ReaderPDFArtwork: NSObject, @preconcurrency PDFPageOverlayViewProvider {
    private let managed = NSHashTable<PDFAnnotation>(options: [.weakMemory, .objectPointerPersonality])
    private let views = NSHashTable<ReaderPDFArtworkPage>.weakObjects()
    var previewing: [PDFAnnotation] = [] { didSet { refresh() } }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> ReaderArtworkView? {
        let overlay = ReaderPDFArtworkPage(frame: .zero)
        attach(overlay, to: page, in: view)
        return overlay
    }

    func attach(_ overlay: ReaderPDFArtworkPage, to page: PDFPage, in view: PDFView) {
        overlay.page = page
        overlay.reader = view
        overlay.owner = self
        #if os(macOS)
        overlay.layerContentsRedrawPolicy = .duringViewResize
        #else
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.contentMode = .redraw
        overlay.isUserInteractionEnabled = false
        #endif
        views.add(overlay)
    }

    func refresh() {
        for overlay in views.allObjects {
            #if os(macOS)
            overlay.needsDisplay = true
            #else
            overlay.refreshScale()
            overlay.setNeedsDisplay()
            #endif
        }
    }

    func register(_ annotation: PDFAnnotation) {
        guard annotation.shouldDisplay else { return }
        managed.add(annotation)
        annotation.shouldDisplay = false
    }

    func contains(_ annotation: PDFAnnotation) -> Bool { managed.contains(annotation) }
    var hasAnnotations: Bool { managed.count > 0 }

    func visible(on page: PDFPage) -> [PDFAnnotation] {
        page.annotations.filter { item in
            managed.contains(item) && !previewing.contains { $0 === item }
        }
    }

    func remove(_ annotation: PDFAnnotation) {
        guard managed.contains(annotation) else { return }
        managed.remove(annotation)
        annotation.shouldDisplay = true
        refresh()
    }

    func reset() {
        for annotation in managed.allObjects { annotation.shouldDisplay = true }
        managed.removeAllObjects()
        previewing = []
    }

    func withVisibleAnnotations<T>(_ operation: () throws -> T) rethrows -> T {
        let hidden = managed.allObjects.filter { !$0.shouldDisplay }
        for annotation in hidden { annotation.shouldDisplay = true }
        defer { for annotation in hidden { annotation.shouldDisplay = false } }
        return try operation()
    }
}

@MainActor
final class ReaderPDFNavigationView: PDFView, PDFViewportRestoring {
    // PDFKit invokes the tile callback from its background rendering pool.
    private nonisolated let tileMode = OSAllocatedUnfairLock(initialState: (false, PDFDisplayBox.cropBox))

    var usesPDFReplay = false {
        didSet {
            let mode = (usesPDFReplay, displayBox)
            tileMode.withLock { $0 = mode }
            guard oldValue != usesPDFReplay else { return }
            layoutDocumentView()
            for page in visiblePages { annotationsChanged(on: page) }
        }
    }

    nonisolated override func draw(_ page: PDFPage, to context: CGContext) {
        let (replay, box) = tileMode.withLock { $0 }
        guard !replay else { return }
        context.saveGState()
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(context.boundingBoxOfClipPath)
        context.restoreGState()
        page.draw(with: box, to: context)
    }

    let artwork = ReaderPDFArtwork()

    func capturePageTurnOrigin() -> () -> Void {
        let original = document
        let scale = scaleFactor
        #if os(macOS)
        let page = steppedContinuousPage
        let offset = scrollView?.contentView.bounds.origin
        #else
        let page = continuousPage
        let viewport = fixedReadingViewport
        let offset = scrollView?.contentOffset
        #endif
        return { [weak self] in
            guard let self, document === original, let offset, let scroll = scrollView else { return }
            if scaleFactor != scale { scaleFactor = scale }
            #if os(macOS)
            steppedContinuousPage = page
            scroll.contentView.scroll(to: offset)
            scroll.reflectScrolledClipView(scroll.contentView)
            #else
            continuousPage = page
            fixedReadingViewport = viewport
            moveToPageOffset(offset, in: scroll)
            #endif
        }
    }

    // PDFKit centers every page in a fixed-width column. Keep its row positions,
    // but move each live page and its coordinate system together toward the spine.
    private var measuringSpread = false
    private var arrangingSpreads = false
    private var shiftedPages: Set<CALayer> = []
    private weak var spreadHost: CALayer?
    private var spreadObservation: NSKeyValueObservation?
    #if os(macOS)
    private var spreadLines: [CALayer] = []
    #endif

    private func spreadFrame(_ page: PDFPage) -> (native: CGRect, paper: CGRect, partner: PDFPage, seam: CGRect)? {
        guard !measuringSpread, displayMode == .twoUpContinuous,
              let document, page.document === document else { return nil }
        measuringSpread = true
        defer { measuringSpread = false }
        let index = document.index(for: page)
        let start = displaysAsBook ? 1 : 0
        guard index >= start, index < document.pageCount else { return nil }
        let other = (index - start).isMultiple(of: 2) ? index + 1 : index - 1
        guard other < document.pageCount, let partner = document.page(at: other) else { return nil }
        let native = super.convert(page.bounds(for: displayBox), from: page).standardized
        let facing = super.convert(partner.bounds(for: displayBox), from: partner).standardized
        guard !native.isEmpty, !facing.isEmpty, abs(native.midX - facing.midX) > 1 else { return nil }
        let center = (native.midX + facing.midX) / 2
        let midY = native.union(facing).midY
        #if os(macOS)
        let scale = window?.backingScaleFactor ?? 1
        #else
        let scale = max(1, traitCollection.displayScale)
        #endif
        let leftWidth = native.midX < facing.midX ? native.width : facing.width
        let spine = center - (native.width + facing.width) / 2 + leftWidth
        let aligned = (spine * scale).rounded(.toNearestOrEven) / scale
        let left = aligned - leftWidth
        let x = native.midX < facing.midX ? left : aligned
        let paper = CGRect(x: x, y: midY - native.height / 2, width: native.width, height: native.height)
        let height = min(native.height, facing.height)
        let seam = CGRect(x: aligned,
                          y: midY - height / 2, width: 0, height: height)
        return (native, paper, partner, seam)
    }

    private func spreadOffset(_ page: PDFPage) -> CGPoint {
        guard let frame = spreadFrame(page) else { return .zero }
        return CGPoint(x: frame.paper.minX - frame.native.minX, y: frame.paper.minY - frame.native.minY)
    }

    override func convert(_ point: CGPoint, from page: PDFPage) -> CGPoint {
        let offset = spreadOffset(page)
        let result = super.convert(point, from: page)
        return CGPoint(x: result.x + offset.x, y: result.y + offset.y)
    }

    override func convert(_ point: CGPoint, to page: PDFPage) -> CGPoint {
        let offset = spreadOffset(page)
        return super.convert(CGPoint(x: point.x - offset.x, y: point.y - offset.y), to: page)
    }

    override func convert(_ rect: CGRect, from page: PDFPage) -> CGRect {
        let offset = spreadOffset(page)
        // PDFKit can implement the rect conversion through the point overload.
        let previous = measuringSpread
        measuringSpread = true
        defer { measuringSpread = previous }
        return super.convert(rect, from: page).offsetBy(dx: offset.x, dy: offset.y)
    }

    override func convert(_ rect: CGRect, to page: PDFPage) -> CGRect {
        let offset = spreadOffset(page)
        // PDFKit can implement the rect conversion through the point overload.
        let previous = measuringSpread
        measuringSpread = true
        defer { measuringSpread = previous }
        return super.convert(rect.offsetBy(dx: -offset.x, dy: -offset.y), to: page)
    }

    override func page(for point: CGPoint, nearest: Bool) -> PDFPage? {
        guard !measuringSpread, displayMode == .twoUpContinuous,
              let candidate = super.page(for: point, nearest: true),
              let frame = spreadFrame(candidate) else {
            return super.page(for: point, nearest: nearest)
        }
        if frame.paper.contains(point) { return candidate }
        if let facing = spreadFrame(frame.partner), facing.paper.contains(point) { return frame.partner }
        return nearest ? candidate : nil
    }

    // PDFKit can replace page layers after the scroll notification, including
    // during event tracking. Align replacements in the same display transaction.
    private func observeSpreadLayers(_ host: CALayer?) {
        guard host !== spreadHost else { return }
        spreadHost = host
        spreadObservation = host?.observe(\.sublayers) { [weak self] _, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.alignSpreads() }
            } else {
                Task { @MainActor [weak self] in self?.alignSpreads() }
            }
        }
    }

    private func alignSpreads() {
        guard !arrangingSpreads else { return }
        arrangingSpreads = true
        defer { arrangingSpreads = false }
        #if os(macOS)
        var used = 0
        defer {
            while spreadLines.count > used { spreadLines.removeLast().removeFromSuperlayer() }
        }
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var active: Set<CALayer> = []
        defer {
            for layer in shiftedPages.subtracting(active) {
                var transform = layer.affineTransform()
                transform.tx = 0
                transform.ty = 0
                layer.setAffineTransform(transform)
            }
            shiftedPages = active
        }
        guard displayMode == .twoUpContinuous, let host = documentView else {
            observeSpreadLayers(nil)
            return
        }
        observeSpreadLayers(host.layer)
        for child in host.subviews {
            #if os(macOS)
            guard let layer = child.layer else { continue }
            #else
            let layer = child.layer
            #endif
            // PDFKit resets page frames while scrolling. Translate the backing layer
            // from its untransformed position so repeated layouts cannot accumulate drift.
            var transform = layer.affineTransform()
            guard CATransform3DIsAffine(layer.transform),
                  shiftedPages.contains(layer) || (transform.tx == 0 && transform.ty == 0) else { continue }
            let native = layer.frame.offsetBy(dx: -transform.tx, dy: -transform.ty)
            let bounds = convert(native, from: host)
            guard let page = super.page(for: CGPoint(x: bounds.midX, y: bounds.midY), nearest: true),
                  let frame = spreadFrame(page),
                  abs(frame.native.width - bounds.width) < 1,
                  abs(frame.native.height - bounds.height) < 1,
                  abs(frame.native.midX - bounds.midX) < 1,
                  abs(frame.native.midY - bounds.midY) < 1 else { continue }
            let target = host.convert(frame.paper, from: self)
            transform.tx = target.minX - native.minX
            transform.ty = target.minY - native.minY
            if layer.affineTransform() != transform { layer.setAffineTransform(transform) }
            active.insert(layer)
            #if os(macOS)
            // iPad already draws a divider for the current spread.
            guard frame.paper.midX < frame.seam.minX, let root = host.layer else { continue }
            if spreadLines.count == used {
                let line = CALayer()
                line.backgroundColor = NSColor(white: 0.65, alpha: 1).cgColor
                line.zPosition = 2
                spreadLines.append(line)
            }
            let line = spreadLines[used]
            used += 1
            if line.superlayer !== root { root.addSublayer(line) }
            let scale = window?.backingScaleFactor ?? 1
            var seam = frame.seam
            seam.size.width = 1 / scale
            line.frame = host.convert(seam, from: self)
            #endif
        }
    }

    static let readingViewportDidChange = Notification.Name("ReaderPDFReadingViewportDidChange")
    private var formCalculation: ReaderPDFEditing.FormCalculation?
    private var calculationFields: [String: PDFAnnotation] = [:]
    private var validCalculationInputs: [String: String] = [:]
    private var lastCalculationValues: [String: String]?
    private var calculationUpdateScheduled = false
    #if os(macOS)
    static let formChanged = Notification.Name("ReaderPDFFormChanged")
    private var originalFields: [(PDFAnnotation, String?, Bool)] = []

    func trackFormFields(_ document: PDFDocument?) {
        originalFields.removeAll()
        guard let document else { return }
        for index in 0..<document.pageCount {
            for field in document.page(at: index)?.annotations ?? [] where field.type == "Widget" && !field.isReadOnly {
                let checked = field.widgetFieldType == .button && field.buttonWidgetState == .onState
                originalFields.append((field, field.widgetStringValue, checked))
            }
        }
    }

    var hasChangedFormFields: Bool {
        originalFields.contains { field, text, checked in
            field.widgetStringValue != text || (field.widgetFieldType == .button && field.buttonWidgetState == .onState) != checked
        }
    }
    #endif

    func configureFormCalculation(_ calculation: ReaderPDFEditing.FormCalculation?) {
        let fields = calculation.flatMap { rule in document.map { rule.widgets(in: $0) } } ?? [:]
        formCalculation = fields.isEmpty ? nil : calculation
        calculationFields = fields
        validCalculationInputs = [:]
        lastCalculationValues = nil
        updateFormCalculation()
    }

    func updateFormCalculation() {
        guard let formCalculation else { return }
        let current = calculationFields.mapValues { $0.widgetStringValue ?? "" }
        guard current != lastCalculationValues else { return }
        let pages = formCalculation.update(calculationFields, previous: &validCalculationInputs)
        lastCalculationValues = calculationFields.mapValues { $0.widgetStringValue ?? "" }
        for page in pages {
            annotationsChanged(on: page)
            guard let host = documentView else { continue }
            let frame = host.convert(convert(page.bounds(for: displayBox), from: page), from: self)
            host.setNeedsDisplay(frame)
        }
    }

    @objc private func formFieldDidEndEditing(_ event: Notification) {
        #if os(macOS)
        guard let control = event.object as? NSView, control.window === window,
              control.isDescendant(of: self) || (control as? NSTextView)?.isFieldEditor == true else { return }
        #else
        guard let input = event.object as? UIView, input.isDescendant(of: self) else { return }
        #endif
        scheduleFormCalculation()
    }

    func scheduleFormCalculation() {
        #if os(macOS)
        guard !originalFields.isEmpty || formCalculation != nil else { return }
        #else
        guard formCalculation != nil else { return }
        #endif
        guard !calculationUpdateScheduled else { return }
        calculationUpdateScheduled = true
        // The text editor posts its notification before PDFKit commits the field.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            calculationUpdateScheduled = false
            updateFormCalculation()
            #if os(macOS)
            if hasChangedFormFields { NotificationCenter.default.post(name: Self.formChanged, object: self) }
            #endif
        }
    }

    #if os(macOS)
    @objc private func formTextChanged(_ event: Notification) {
        guard !originalFields.isEmpty, let editor = event.object as? NSView,
              editor.window === window else { return }
        let owner = (editor as? NSTextView)?.delegate as? NSView
        guard editor.isDescendant(of: self) || owner?.isDescendant(of: self) == true else { return }
        NotificationCenter.default.post(name: Self.formChanged, object: self)
    }
    #endif

    private func observeFormEditing() {
        #if os(macOS)
        NotificationCenter.default.addObserver(self, selector: #selector(formTextChanged),
                                               name: NSText.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(formTextChanged),
                                               name: NSControl.textDidChangeNotification, object: nil)
        let notifications = [NSText.didEndEditingNotification, NSControl.textDidEndEditingNotification]
        #else
        let notifications = [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification]
        #endif
        for name in notifications {
            NotificationCenter.default.addObserver(self, selector: #selector(formFieldDidEndEditing), name: name, object: nil)
        }
    }
    #if os(macOS)
    var updateViewportCursor: ((CGPoint) -> Bool)?
    var refreshViewportHover: (() -> Void)?
    private let annotationSurface = ReaderPDFAnnotationSurface(frame: .zero)
    private var markupPreview: [PDFPage: [PDFAnnotation]] = [:]
    private var pendingMarkup: [String: (page: PDFPage, annotation: PDFAnnotation)] = [:]
    var previewOCRMarkup: ((ReaderPDFOCRSelection?) -> Void)?
    // Native annotations temporarily replaced by a drag or shape preview.
    private var surfaceAnnotations: [PDFPage: [PDFAnnotation]] = [:]

    private func syncPreviewVisibility() {
        // Return the original to PDFKit in the same transaction as removal of
        // the preview. Otherwise AppKit fades the two positions over each other.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let originals = [annotationSurface.annotationMove?.annotation, annotationSurface.drawingPreview?.original]
            .compactMap { $0 }
        artwork.previewing = originals.filter(artwork.contains)
        for (page, annotations) in surfaceAnnotations {
            for annotation in annotations where !originals.contains(where: { $0 === annotation }) {
                annotation.shouldDisplay = true
                annotationsChanged(on: page)
            }
        }
        surfaceAnnotations = surfaceAnnotations.compactMapValues { annotations in
            let retained = annotations.filter { item in originals.contains { $0 === item } }
            return retained.isEmpty ? nil : retained
        }
        for annotation in originals where annotation.shouldDisplay {
            guard let page = annotation.page else { continue }
            surfaceAnnotations[page, default: []].append(annotation)
            annotation.shouldDisplay = false
            annotationsChanged(on: page)
        }
        updateAnnotationSurface()
    }

    func updateAnnotationSurface(redraw: Bool = true) {
        guard let document, let host = documentView, window != nil else {
            annotationSurface.removeFromSuperview()
            return
        }
        guard !surfaceAnnotations.isEmpty || !pendingMarkup.isEmpty || !markupPreview.isEmpty else {
            if annotationSurface.superview != nil {
                annotationSurface.pages = []
                annotationSurface.removeFromSuperview()
            }
            return
        }
        let viewport = host.visibleRect
        guard !viewport.isEmpty else { return }
        let visible = visiblePages.filter { $0.document === document }
        let pendingByPage = Dictionary(grouping: pendingMarkup.values, by: \.page)
        var pages: [ReaderPDFAnnotationSurface.Page] = []
        for page in visible {
            let annotations = (surfaceAnnotations[page] ?? []) + artwork.previewing.filter { $0.page === page }
            let displayedAnnotations = annotations + (pendingByPage[page] ?? []).map(\.annotation) + (markupPreview[page] ?? [])
            guard !displayedAnnotations.isEmpty else { continue }
            let box = page.bounds(for: displayBox)
            let size = page.rotation.isMultiple(of: 180) ? box.size : CGSize(width: box.height, height: box.width)
            let frame = host.convert(convert(box, from: page), from: self).standardized
            guard size.width > 0, size.height > 0, !frame.isEmpty else { continue }
            pages.append(.init(frame: frame, scale: CGSize(width: frame.width / size.width, height: frame.height / size.height),
                               annotations: displayedAnnotations))
        }
        if pages.isEmpty {
            annotationSurface.pages = []
            annotationSurface.removeFromSuperview()
            return
        }
        let changesHost = annotationSurface.superview !== host
        if changesHost {
            annotationSurface.removeFromSuperview()
            annotationSurface.wantsLayer = true
            annotationSurface.layer?.zPosition = 2
            host.addSubview(annotationSurface, positioned: .above, relativeTo: nil)
        }
        // Scroll the same backing layer as the page. Keep a buffer around the visible area
        // so a drag does not move or redraw the layer on every scroll event.
        let frame = annotationSurface.frame
        if changesHost || !frame.contains(viewport) || !host.bounds.contains(frame)
            || frame.width > viewport.width * 1.5 + 2 || frame.height > viewport.height * 1.5 + 2 {
            let buffered = viewport.insetBy(dx: -viewport.width / 4, dy: -viewport.height / 4)
            annotationSurface.frame = host.backingAlignedRect(buffered, options: .alignAllEdgesOutward)
                .intersection(host.bounds)
        }
        annotationSurface.refreshPixelScale()
        let changesDisplayBox = annotationSurface.displayBox != displayBox
        annotationSurface.displayBox = displayBox
        let positionedPages = pages.map {
            ReaderPDFAnnotationSurface.Page(frame: annotationSurface.convert($0.frame, from: host).standardized,
                                             scale: $0.scale, annotations: $0.annotations)
        }
        if changesHost || changesDisplayBox || redraw || annotationSurface.pages != positionedPages {
            annotationSurface.pages = positionedPages
        }
    }

    // SwiftUI reports a top-down viewport delta. The flipped document surface
    // scrolls and scales with PDFKit, so convert a vector, not a position.
    func annotationSurfaceOffset(for offset: CGSize) -> CGSize {
        let origin = annotationSurface.convert(CGPoint.zero, from: self)
        let end = annotationSurface.convert(CGPoint(x: offset.width, y: isFlipped ? offset.height : -offset.height),
                                            from: self)
        return CGSize(width: end.x - origin.x, height: end.y - origin.y)
    }

    func previewAnnotationMove(_ annotation: PDFAnnotation?, offset: CGSize = .zero) {
        if annotationSurface.annotationMove?.annotation !== annotation {
            annotationSurface.annotationMove = annotation.map { ($0, .zero) }
            syncPreviewVisibility()
        }
        if let annotation { annotationSurface.annotationMove = (annotation, annotationSurfaceOffset(for: offset)) }
    }

    func previewDrawing(_ original: PDFAnnotation, as replacement: PDFAnnotation?) {
        replacement?.page = original.page
        let previous = annotationSurface.drawingPreview?.original
        annotationSurface.drawingPreview = replacement.map { (original, $0) }
        if previous !== annotationSurface.drawingPreview?.original { syncPreviewVisibility() }
    }

    func previewTextMarkup(_ marks: [ReaderPDFMark]) {
        guard !marks.isEmpty || !markupPreview.isEmpty else { return }
        markupPreview = Dictionary(grouping: marks.compactMap(makeMarkupPreview), by: \.page)
            .mapValues { $0.map(\.annotation) }
        updateAnnotationSurface(redraw: false)
    }

    func holdTextMarkupWhileSaving(_ marks: [ReaderPDFMark]) {
        for mark in marks { pendingMarkup[mark.id] = makeMarkupPreview(mark) }
        markupPreview.removeAll()
        updateAnnotationSurface(redraw: false)
    }

    func removePendingTextMarkup(_ ids: some Sequence<String>) {
        var changed = false
        for id in ids where pendingMarkup.removeValue(forKey: id) != nil { changed = true }
        if changed { updateAnnotationSurface(redraw: false) }
    }

    private func makeMarkupPreview(_ mark: ReaderPDFMark) -> (page: PDFPage, annotation: PDFAnnotation)? {
        guard let document, (0..<document.pageCount).contains(mark.pageIndex), let page = document.page(at: mark.pageIndex),
              let annotation = ReaderPDFAnnotations.annotation(for: mark, on: page, forReading: true) else { return nil }
        annotation.page = page
        return (page, annotation)
    }

    func resetAnnotationSurface() {
        #if os(macOS)
        finishNativeTurn()
        #endif
        artwork.previewing = []
        annotationSurface.annotationMove = nil
        annotationSurface.drawingPreview = nil
        markupPreview.removeAll()
        pendingMarkup.removeAll()
        for annotations in surfaceAnnotations.values {
            for annotation in annotations { annotation.shouldDisplay = true }
        }
        surfaceAnnotations.removeAll()
        annotationSurface.pages = []
        annotationSurface.removeFromSuperview()
    }

    var hasSurfaceAnnotations: Bool { !surfaceAnnotations.isEmpty || artwork.hasAnnotations }

    func withVisiblePDFAnnotations<T>(_ operation: () throws -> T) rethrows -> T {
        let annotations = surfaceAnnotations.values.flatMap { $0 }.filter { $0.page != nil }
        for annotation in annotations { annotation.shouldDisplay = true }
        defer { for annotation in annotations { annotation.shouldDisplay = false } }
        return try artwork.withVisibleAnnotations(operation)
    }

    func screenAnnotations(on page: PDFPage) -> [PDFAnnotation] {
        page.annotations.filter { artwork.contains($0) || surfaceAnnotations[page]?.contains($0) == true }
    }

    func editableAnnotation(at location: CGPoint, marks: [ReaderPDFMark],
                            rendered: [String: PDFAnnotation]) -> ReaderPDFMark? {
        guard let page = page(for: location, nearest: false) else { return nil }
        let point = convert(location, to: page)
        let tolerance = 4 / max(scaleFactor, 0.01)
        let displayedOnSurface = surfaceAnnotations[page] ?? []
        return marks.last { mark in
            guard let annotation = rendered[mark.id], annotation.page === page,
                  annotation.shouldDisplay || artwork.contains(annotation) || displayedOnSurface.contains(where: { $0 === annotation }) else { return false }
            return ReaderPDFAnnotations.contains(point, in: mark, bounds: annotation.bounds, tolerance: tolerance)
        }
    }

    func forgetScreenAnnotation(_ annotation: PDFAnnotation) {
        artwork.remove(annotation)
        guard let page = annotation.page, let annotations = surfaceAnnotations[page] else { return }
        if annotations.contains(where: { $0 === annotation }) { annotation.shouldDisplay = true }
        let remaining = annotations.filter { $0 !== annotation && $0.page === page }
        surfaceAnnotations[page] = remaining.isEmpty ? nil : remaining
    }

    #endif
    typealias RecognizedWordCompletion = @MainActor (ReaderPDFOCRWordSelection?) -> Void
    typealias RecognizedWordFinder = @MainActor (PDFPage, CGPoint, @escaping RecognizedWordCompletion) -> Bool
    private final class LinkDelegate: NSObject, PDFViewDelegate {
        nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            guard let view = sender as? ReaderPDFNavigationView, Thread.isMainThread else { return }
            MainActor.assumeIsolated { view.openWebLink(url) }
        }
    }

    var followInternalLink: ((PDFDestination) -> Void)?
    var openExternalLink: ((URL) -> Void)?
    var translateSelection: (() -> Void)?
    var readAloud: ((ReaderPDFSpeech.Origin) -> Void)?
    var addSelectionToNote: (() -> Void)?
    var canFindRecognizedWord: ((PDFPage, CGPoint) -> Bool)?
    var findRecognizedWord: RecognizedWordFinder?
    var ocrSelectionPage: ((Int) -> ReaderPDFOCRSelection.Page?)?
    var loadOCRSelectionPages: (([Int]) async throws -> Void)?
    var annotateSelection: ((ReaderPDFMark.Kind) -> Void)?
    var selectsReaderWords = false {
        didSet {
            if !selectsReaderWords { clearOCRSelection() }
            if selectsReaderWords != oldValue { updateReadingCursor() }
        }
    }
    private var readerWord: ReaderPDFWordSelection?
    private var holdsReaderWord = false
    #if os(iOS)
    private var nativeMenuReadingOrigin = ReaderPDFSpeech.Origin.fromSelection
    private static let nativeReadingMenu = "NativePDFReading"
    private static let ocrWordPressMenu = "OCRWordPress"
    private static let markupColorMenu = "PDFMarkupColor"
    private var chooseMarkupColor: ((ReaderPDFAnnotations.MarkupColor) -> Void)?
    #endif
    private(set) var fitMode: PDFFitMode?
    private weak var spreadDocument: PDFDocument?
    private var spreadHeight: (count: Int, box: PDFDisplayBox, height: CGFloat)?
    private var fitNeedsUpdate = false
    private(set) var isFitting = false
    // PDFView implements the scale-factor delegate selector itself and forwards it to its delegate.
    private let linkDelegate = LinkDelegate()
    private var isAppNavigation = false
    enum ReadingRestoreResult {
        case visible, unavailable, cancelled
    }

    struct FittedDestination {
        enum Axis: Equatable {
            case both
            case width(top: CGFloat)
            case height(left: CGFloat)
        }

        let region: CGRect
        var axis: Axis = .both

        var focus: CGPoint {
            switch axis {
            case .both: CGPoint(x: region.midX, y: region.midY)
            case .width(let top): CGPoint(x: region.midX, y: top)
            case .height(let left): CGPoint(x: left, y: region.midY)
            }
        }

        var inside: CGPoint {
            let point = focus
            switch axis {
            case .both: return point
            case .width: return CGPoint(x: point.x, y: point.y - 1)
            case .height: return CGPoint(x: point.x + 1, y: point.y)
            }
        }
    }

    enum ReadingTarget {
        case page(PDFPage, region: CGRect? = nil)
        case destination(PDFDestination, page: PDFPage)
        case fitted(FittedDestination, page: PDFPage)
        case history(ReaderPDFJumpHistory.Viewport, page: PDFPage, fingerprint: String)

        var page: PDFPage {
            switch self {
            case .page(let page, _), .destination(_, let page), .fitted(_, let page), .history(_, let page, _): page
            }
        }
    }

    func readingTarget(for destination: PDFDestination, from outline: PDFOutline? = nil) -> ReadingTarget? {
        guard let document, let page = destination.page, page.document === document else { return nil }
        let authored = ReaderPDFAuthoredDestinations(document)
        let fit = if let outline {
            authored.fit(for: outline, to: page)
        } else {
            visiblePages.lazy.compactMap { authored.fit(for: destination, on: $0) }.first
        }
        if let fit, let fitted = fittedDestination(fit, on: page) { return .fitted(fitted, page: page) }
        return .destination(destination, page: page)
    }

    private func fittedDestination(_ fit: ReaderPDFAuthoredDestinations.Fit, on page: PDFPage) -> FittedDestination? {
        let visible = page.bounds(for: displayBox)
        let crop = page.bounds(for: .cropBox).intersection(visible)
        func region(_ content: Bool) -> CGRect {
            content ? ReaderPDFAuthoredDestinations.markedBounds(on: page, in: crop) ?? crop : crop
        }
        func coordinate(_ authored: CGFloat?, current: CGFloat?, limits: ClosedRange<CGFloat>, fallback: CGFloat) -> CGFloat {
            let old = current.flatMap { $0.isFinite && $0 != kPDFDestinationUnspecifiedValue ? $0 : nil }
            return min(limits.upperBound, max(limits.lowerBound, authored ?? old ?? fallback))
        }
        let target: FittedDestination
        switch fit {
        case .rectangle(let rectangle):
            target = .init(region: rectangle.intersection(visible))
        case .page(let content):
            target = .init(region: region(content))
        case .width(let top, let content):
            guard !crop.isEmpty else { return nil }
            let box = region(content)
            let y = coordinate(top, current: currentDestination?.point.y, limits: crop.minY...crop.maxY, fallback: box.maxY)
            target = .init(region: box, axis: .width(top: y))
        case .height(let left, let content):
            guard !crop.isEmpty else { return nil }
            let box = region(content)
            let x = coordinate(left, current: currentDestination?.point.x, limits: crop.minX...crop.maxX, fallback: box.minX)
            target = .init(region: box, axis: .height(left: x))
        }
        return target.region.isEmpty ? nil : target
    }

    private struct ReadingRestore {
        let id = UUID()
        let target: ReadingTarget
        let document: PDFDocument
        let canProceed: (() -> Bool)?
        let followsFit: Bool
        let turnViewport: PDFPageTurnViewport?
        let rollback: (() -> Void)?
        let firstFrameReady: (() -> Void)?
        let trace: PDFNavigationTrace?
        let finish: (ReadingRestoreResult) -> Void
    }

    private var pendingRestore: ReadingRestore?
    private var restoreTask: Task<Void, Never>?
    private var confirmedReadingPoint: (page: PDFPage, point: ReaderPDFPagePoint)?
    #if os(macOS)
    private weak var steppedContinuousPage: PDFPage?
    var preservesSidebarViewport = false
    private var lastLayout: (viewport: CGRect, windowWidth: CGFloat)?
    private var sidebarResize: (anchor: ViewportAnchor?, windowPoint: CGPoint, scale: CGFloat)?
    private var fitWidthBeforeSidebarResize: CGFloat?
    // Fit Page stays stable while scrolling. Fit Width follows the visible row.
    private weak var fitReferencePage: PDFPage?
    private var currentFitReference: PDFPage? {
        fitReferencePage.flatMap { $0.document === document ? $0 : nil }
    }
    var readingSidebarInsets = PDFSidebarInsets()
    var readingSidebarOffset: CGFloat = 0
    private var usesSidebarWidthForFit = false
    #endif
    private(set) var readingViewportIsActive = true
    var isRestoringReadingPage: Bool { pendingRestore != nil }
    var defersReadingPosition: Bool {
        #if os(macOS)
        if pageBuffer.defersPosition { return true }
        #endif
        return pendingRestore?.rollback != nil
    }
    private var observesPositionScroll = false
    private var scrollFrames = ReaderPDFScrollFrames()
    private var scrollTask: Task<Void, Never>?
    static let readingScrollCapture = Notification.Name("ReaderPDFReadingScrollCapture")

    private func stopScrollFrames() {
        scrollTask?.cancel()
        scrollTask = nil
        scrollFrames = .init()
    }

    private weak var positionScrollView: ReaderPDFNativeScrollView?
    private var nativeVerticalIndicator = false
    #if os(macOS)
    private var positionScrollerObservations: [NSKeyValueObservation] = []
    private var nativeHorizontalIndicator = false
    #endif
    #if os(iOS)
    private var positionScrollObservations: [NSKeyValueObservation] = []
    #endif
    private var ocrCitation: [ReaderAIPDFCitation.ResolvedOCRPage] = []
    private struct OCRDrag {
        let id = UUID()
        let document: PDFDocument
        var anchor: ReaderPDFOCRSelection.Endpoint
        let anchorPoint: CGPoint?
        let preview: ReaderPDFOCRSelection?
        var point: CGPoint
        var page: Int
        var location: CGPoint
        var endpoint: ReaderPDFOCRSelection.Endpoint?
        var isTracking = true
        var onFinished: ((ReaderPDFOCRSelection?) -> Void)?
    }

    private var ocrSelection: (document: PDFDocument, value: ReaderPDFOCRSelection)?
    private var ocrDrag: OCRDrag?
    private var ocrDragLoad: Task<Void, Never>?
    private var ocrEdgeScroll: Task<Void, Never>?
    private var recognizedWordRequest: UUID?
    private lazy var ocrHighlightView: ReaderPDFOCRHighlightView = {
        let overlay = ReaderPDFOCRHighlightView(frame: .zero)
        #if os(iOS)
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        #endif
        return overlay
    }()
    private struct SelectionOverlay {
        let selecting: Bool
        let ranges: [NSRange]
        let ink: CGPath?
        let boxes: [CGRect]
        let view: ReaderPDFOCRHighlightView
    }
    private var selectionOverlays: [PDFPage: SelectionOverlay] = [:]
    private weak var transparentSelection: PDFSelection?
    private var presentingSearch = false
    private weak var contourPage: PDFPage?
    private var pageContours: EBookPDFTextContours?
    private lazy var narrationHighlightView: ReaderPDFOCRHighlightView = {
        let overlay = ReaderPDFOCRHighlightView(frame: .zero)
        overlay.narration = true
        #if os(iOS)
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        #endif
        return overlay
    }()
    private lazy var cursorView: ReaderPDFOCRHighlightView = {
        let overlay = ReaderPDFOCRHighlightView(frame: .zero)
        overlay.cursor = true
        #if os(iOS)
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        #endif
        return overlay
    }()
    private weak var cursorPage: PDFPage?
    private var cursorBounds = CGRect.zero
    private var cursorOrigin: ReaderPDFSpeech.Origin?
    private var cursorStream: SpeechReadingStream?
    var onReadingCursor: (() -> Void)?

    private weak var narrationPage: PDFPage?
    private var narrationRegions: [CGRect] = []
    #if os(iOS)
    private weak var observedPinch: UIPinchGestureRecognizer?
    private var pinchStart: (pageScale: CGFloat, gestureScale: CGFloat)?
    private var pinchAnchor: (page: PDFPage, point: CGPoint)?
    private var fixedReadingViewport: (page: PDFPage, viewport: PDFPageTurnViewport)?
    private weak var continuousPage: PDFPage?
    private var continuousReadingMode: PDFDisplayMode?
    private var isConstrainingPageOffset = false
    private var previousPageBreakMargins: UIEdgeInsets?
    private static let horizontalPageGap: CGFloat = 32
    private let leadingPageMargin = UIView()
    private let trailingPageMargin = UIView()
    private let spreadDivider = CALayer()
    private var spreadScrollY: CGFloat?
    private var spreadScrollSettings: (scroll: UIScrollView, horizontalIndicator: Bool, directionalLock: Bool)?
    @MainActor private struct SpreadSlide {
        let container: UIView
        let outgoing: UIView
        let direction: CGFloat
        let travel: CGFloat
        let clipsToBounds: Bool
        let sublayerTransform: CATransform3D

        func move(_ fraction: CGFloat, in reader: ReaderPDFNavigationView) {
            let scale = max(1, reader.traitCollection.displayScale)
            let shift = (direction * travel * fraction * scale).rounded() / scale
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            reader.layer.sublayerTransform = CATransform3DTranslate(sublayerTransform, shift - direction * travel, 0, 0)
            outgoing.transform = CGAffineTransform(translationX: shift, y: 0)
            CATransaction.commit()
        }

        func restoreReader(_ reader: ReaderPDFNavigationView) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            reader.layer.sublayerTransform = sublayerTransform
            reader.clipsToBounds = clipsToBounds
            CATransaction.commit()
        }
    }
    @MainActor private struct PageTurnDrag {
        let trace = PDFNavigationTrace(.drag)
        let origin: PDFPage
        let destination: PDFPage
        let viewport: PDFPageTurnViewport
        let scroll: UIScrollView
        let viewportSize: CGSize
        let start: CGPoint
        let end: CGPoint
        let nativePanWasEnabled: Bool
        let spread: SpreadSlide?
    }
    private var pageTurnDrag: PageTurnDrag?
    private var pageTurnSettle: Task<Void, Never>?
    private var spreadSlideProgress: CGFloat = 0
    private var spreadSlideRequestedProgress: CGFloat = 0
    private var landingDrag = false
    private var dragDirty = false
    private var dragFrameTask: Task<Void, Never>?
    var isDraggingPageTurn: Bool { pageTurnDrag != nil }
    var usesSpreadPageTurns: Bool { continuousReadingMode == .twoUp }
    private let fallbackPinch = UIPinchGestureRecognizer()
    private lazy var recognizedWordMenu = UIEditMenuInteraction(delegate: self)
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = linkDelegate
        observeTextOverlays()
        observeFormEditing()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = linkDelegate
        observeTextOverlays()
        observeFormEditing()
    }

    private func observeTextOverlays() {
        NotificationCenter.default.addObserver(self, selector: #selector(updateOCRCitation),
                                               name: .PDFViewVisiblePagesChanged, object: self)
        // PDFKit can retain the previous selection when replacing a document.
        for name in [Notification.Name.PDFViewSelectionChanged, .PDFViewDocumentChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(readerSelectionDidChange),
                                                   name: name, object: self)
        }
    }

    var selectedReaderWord: String? {
        if let selectedOCRText { return selectedOCRText.text }
        guard let document, !document.isLocked, document.allowsCopying,
              let readerWord, readerWord.matches(currentSelection) else { return nil }
        return readerWord.text
    }

    var selectedOCRText: ReaderPDFOCRSelection? {
        guard let document, !document.isLocked, document.allowsCopying,
              ocrSelection?.document === document else { return nil }
        return ocrSelection?.value
    }

    var isSelectingOCR: Bool { ocrDrag != nil }

    private var wordNeedingMenuOverride: String? {
        guard selectedOCRText == nil, let word = selectedReaderWord, currentSelection?.string != word else { return nil }
        return word
    }

    private func isLookupTitle(_ title: String) -> Bool {
        ["Look Up", "查询", "查詢", "查找", "調べる"].contains { title.hasPrefix($0) }
    }

    func selectReaderWord(at point: CGPoint, holding: Bool = false) -> Bool {
        #if os(iOS)
        if holding, let selected = selectedOCRText, let document, let page = page(for: point, nearest: false),
           selected.contains(convert(point, to: page), on: document.index(for: page)) {
            presentOCREditMenu(at: point)
            return true
        }
        #endif
        clearOCRSelection()
        guard selectsReaderWords, !isInMarkupMode, let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return false
        }
        if canFindRecognizedWord?(page, location) == true, requestRecognizedWord(on: page, at: location, holding: holding) {
            return true
        }
        if let word = ReaderPDFWordSelection.chineseWord(at: location, on: page) {
            readerWord = word
            holdsReaderWord = holding
            setCurrentSelection(word.selection, animate: false)
            return true
        }
        return false
    }

    func canSelectRecognizedWord(at point: CGPoint) -> Bool {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying,
              let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return false
        }
        return canFindRecognizedWord?(page, location) == true
    }

    private func requestRecognizedWord(on page: PDFPage, at location: CGPoint, holding: Bool) -> Bool {
        guard let document, !document.isLocked, document.allowsCopying, let findRecognizedWord else { return false }
        let request = UUID()
        recognizedWordRequest = request
        holdsReaderWord = holding
        let accepted = findRecognizedWord(page, location) { [weak self, weak page] word in
            guard let self, recognizedWordRequest == request else { return }
            recognizedWordRequest = nil
            guard let page, page.document === self.document, selectsReaderWords,
                  currentPage === page || visiblePages.contains(where: { $0 === page }), let word else { return }
            readerWord = nil
            clearSelection()
            ocrCitation.removeAll()
            guard let document = self.document else { return }
            ocrSelection = (document, .init(word: word, page: document.index(for: page)))
            ocrSelectionChanged()
            presentOCREditMenu(at: convert(location, from: page), wordPress: holding)
        }
        if !accepted {
            recognizedWordRequest = nil
            holdsReaderWord = false
        }
        return accepted
    }

    func clearOCRSelection() {
        recognizedWordRequest = nil
        ocrDragLoad?.cancel()
        ocrDragLoad = nil
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        let changed = ocrSelection != nil || ocrDrag != nil
        ocrSelection = nil
        ocrDrag = nil
        #if os(macOS)
        if changed { previewOCRMarkup?(nil) }
        #endif
        #if os(iOS)
        if changed { recognizedWordMenu.dismissMenu() }
        #endif
        if changed { ocrSelectionChanged() }
    }

    func ocrDragOrigin(at point: CGPoint) -> ReaderPDFOCRSelection.Endpoint? {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying,
              let page = page(for: point, nearest: false) else { return nil }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return nil
        }
        let index = document.index(for: page)
        return ocrSelectionPage?(index)?.endpoint(on: index, at: location, requiresGlyph: true)
    }

    func beginOCRDrag(anchor: ReaderPDFOCRSelection.Endpoint, at point: CGPoint, preservingSelection: Bool = false) {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying else { return }
        let preview = preservingSelection ? selectedOCRText : nil
        clearOCRSelection()
        readerWord = nil
        ocrCitation.removeAll()
        clearSelection()
        let layout = ocrSelectionPage?(anchor.page)
        let caret = layout?.caret(for: anchor, after: preview?.end == anchor)
            ?? layout?.caret(for: anchor, after: true)
        let anchorPoint = caret.map { CGPoint(x: $0.midX, y: $0.midY) }
        ocrDrag = OCRDrag(document: document, anchor: anchor, anchorPoint: anchorPoint, preview: preview, point: point,
                          page: anchor.page, location: .zero)
        ocrSelectionChanged()
        moveOCRDrag(to: point)
        scheduleOCREdgeScroll()
    }

    func moveOCRDrag(to point: CGPoint) {
        guard var drag = ocrDrag, drag.isTracking, drag.document === document else { return }
        let clamped = CGPoint(x: max(bounds.minX + 1, min(point.x, bounds.maxX - 1)),
                              y: max(bounds.minY + 1, min(point.y, bounds.maxY - 1)))
        guard let page = page(for: clamped, nearest: true), page.document === drag.document else { return }
        drag.point = point
        drag.page = drag.document.index(for: page)
        drag.location = convert(clamped, to: page)
        ocrDrag = drag
        updateOCRDrag()
    }

    func endOCRDrag(onFinished: ((ReaderPDFOCRSelection?) -> Void)? = nil) {
        guard var drag = ocrDrag else { return }
        drag.isTracking = false
        drag.onFinished = onFinished
        ocrDrag = drag
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        // If the release occurred while OCR was running, finish against that exact
        // page and point after the reads complete.
        if ocrDragLoad == nil { finishOCRDrag() }
    }

    private func updateOCRDrag() {
        guard var drag = ocrDrag, drag.document === document, let ocrSelectionPage else { return }
        let indices = min(drag.anchor.page, drag.page)...max(drag.anchor.page, drag.page)
        let pages = Dictionary(uniqueKeysWithValues: indices.compactMap { index in
            ocrSelectionPage(index).map { (index, $0) }
        })
        let missing = indices.filter { pages[$0]?.complete != true }
        if !missing.isEmpty {
            drag.endpoint = nil
            ocrDrag = drag
            if ocrSelection != nil {
                ocrSelection = nil
                ocrSelectionChanged()
            }
            guard ocrDragLoad == nil else { return }
            guard let loadOCRSelectionPages else {
                finishOCRDrag()
                return
            }
            let id = drag.id
            ocrDragLoad = Task { [weak self] in
                do { try await loadOCRSelectionPages(missing) }
                catch {
                    guard let self, ocrDrag?.id == id, !Task.isCancelled else { return }
                    ocrDragLoad = nil
                    finishOCRDrag()
                    return
                }
                guard let self, ocrDrag?.id == id, !Task.isCancelled else { return }
                ocrDragLoad = nil
                updateOCRDrag()
            }
            return
        }
        ocrDragLoad?.cancel()
        ocrDragLoad = nil
        let priorAnchor = drag.anchor
        if let page = pages[priorAnchor.page], !page.lines.contains(where: { $0.id == priorAnchor.line }),
           let point = drag.anchorPoint,
           let updated = page.endpoint(on: priorAnchor.page, at: point, requiresGlyph: false) {
            drag.anchor = updated
        }
        let endpoint = pages[drag.page]?.endpoint(on: drag.page, at: drag.location, requiresGlyph: false)
        if drag.endpoint != endpoint || drag.anchor != priorAnchor {
            drag.endpoint = endpoint
            ocrDrag = drag
            if let endpoint, let selection = ReaderPDFOCRSelection(from: drag.anchor, to: endpoint, pages: pages) {
                ocrSelection = (drag.document, selection)
            } else {
                ocrSelection = nil
            }
            ocrSelectionChanged()
        } else {
            updateOCRCitation()
        }
        if !drag.isTracking { finishOCRDrag() }
    }

    private func finishOCRDrag() {
        guard let drag = ocrDrag else { return }
        ocrDrag = nil
        ocrEdgeScroll?.cancel()
        ocrEdgeScroll = nil
        if let onFinished = drag.onFinished {
            onFinished(selectedOCRText)
            return
        }
        ocrSelectionChanged()
        if selectedOCRText != nil { presentOCREditMenu(at: drag.point) }
    }

    private func ocrSelectionChanged() {
        #if os(macOS)
        if ocrDrag != nil { previewOCRMarkup?(selectedOCRText) }
        #endif
        updateOCRCitation()
        NotificationCenter.default.post(name: .PDFViewSelectionChanged, object: self)
    }

    private func presentOCREditMenu(at point: CGPoint, wordPress: Bool = false) {
        #if os(iOS)
        if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
        let identifier = wordPress ? Self.ocrWordPressMenu as NSString : nil
        recognizedWordMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: identifier, sourcePoint: point))
        #endif
    }

    #if os(iOS)
    private func ocrHandleRects(_ selection: ReaderPDFOCRSelection)
        -> [(end: Bool, rect: CGRect)] {
        guard let document else { return [] }
        return [false, true].compactMap { after in
            let endpoint = after ? selection.end : selection.start
            guard let page = document.page(at: endpoint.page),
                  let caret = ocrSelectionPage?(endpoint.page)?.caret(for: endpoint, after: after) else { return nil }
            let rect = convert(caret, from: page).standardized
            return (after, rect.insetBy(dx: rect.width < 2 ? -1 : 0, dy: rect.height < 2 ? -1 : 0))
        }
    }

    func ocrHandle(at point: CGPoint) -> Bool? {
        guard let selection = selectedOCRText else { return nil }
        return ocrHandleRects(selection).filter { $0.rect.insetBy(dx: -17, dy: -17).contains(point) }.min {
            hypot($0.rect.midX - point.x, $0.rect.midY - point.y) < hypot($1.rect.midX - point.x, $1.rect.midY - point.y)
        }?.end
    }

    func dragOCRHandle(end: Bool, to point: CGPoint) {
        guard let selection = selectedOCRText else { return }
        beginOCRDrag(anchor: end ? selection.start : selection.end, at: point, preservingSelection: true)
    }
    #endif

    private func scheduleOCREdgeScroll() {
        guard ocrDrag?.isTracking == true else { return }
        ocrEdgeScroll = Task { [weak self] in
            var lastTurn = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, let drag = ocrDrag, drag.isTracking, drag.document === document else { return }
                if scrollTextSelectionAtEdge(drag.point, lastTurn: &lastTurn) {
                    moveOCRDrag(to: drag.point)
                }
            }
        }
    }

    func scrollTextSelectionAtEdge(_ point: CGPoint, lastTurn: inout ContinuousClock.Instant) -> Bool {
        let horizontal = displayDirection == .horizontal
        #if os(macOS)
        let inverted = !isFlipped
        #else
        let inverted = false
        #endif
        let value = horizontal ? point.x - bounds.minX
            : (inverted ? bounds.maxY - point.y : point.y - bounds.minY)
        let limit = horizontal ? bounds.width : bounds.height
        let edge = min(28, limit * 0.12)
        let direction: CGFloat = value < edge ? -1 : (value > limit - edge ? 1 : 0)
        guard direction != 0 else { return false }
        if displayMode == .singlePageContinuous || displayMode == .twoUpContinuous {
            scrollTextSelection(by: direction * 18, horizontally: horizontal)
        } else if lastTurn.duration(to: .now) >= .milliseconds(510) {
            lastTurn = .now
            if direction < 0 { goToPreviousPage(nil) }
            else { goToNextPage(nil) }
        } else {
            return false
        }
        return true
    }

    private func scrollTextSelection(by amount: CGFloat, horizontally: Bool) {
        guard let scrollView else { return }
        #if os(macOS)
        let clip = scrollView.contentView
        let dy = clip.isFlipped ? amount : -amount
        let desired = clip.bounds.offsetBy(dx: horizontally ? amount : 0, dy: horizontally ? 0 : dy)
        clip.scroll(to: clip.constrainBoundsRect(desired).origin)
        scrollView.reflectScrolledClipView(clip)
        #else
        let inset = scrollView.adjustedContentInset
        let origin = scrollView.contentOffset
        let x = max(-inset.left, min(origin.x + amount, scrollView.contentSize.width - scrollView.bounds.width + inset.right))
        let y = max(-inset.top, min(origin.y + amount, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom))
        scrollView.setContentOffset(CGPoint(x: horizontally ? x : origin.x, y: horizontally ? origin.y : y), animated: false)
        #endif
    }

    func releaseReaderWord() { holdsReaderWord = false }

    func updateReaderWord() {
        if currentSelection?.string?.isEmpty == false {
            if isSelectingOCR || (holdsReaderWord && selectedOCRText != nil) {
                clearSelection()
                return
            }
            if recognizedWordRequest == nil || !holdsReaderWord { clearOCRSelection() }
        }
        guard let readerWord, !readerWord.matches(currentSelection) else { return }
        if holdsReaderWord, selectsReaderWords, readerWord.selection.pages.first?.document === document {
            setCurrentSelection(readerWord.selection, animate: false)
        } else {
            self.readerWord = nil
        }
    }

    var canCopySelectedReaderText: Bool {
        guard let document, !document.isLocked, document.allowsCopying else { return false }
        return selectedOCRText?.text.isEmpty == false || selectedReaderWord?.isEmpty == false
            || currentSelection?.string?.isEmpty == false
    }

    var selectedReaderTextForCopy: String? {
        guard canCopySelectedReaderText,
              let text = selectedOCRText?.text ?? selectedReaderWord
                ?? currentSelection.map(ReaderPDFTranslation.text(for:)),
              !text.isEmpty else { return nil }
        return text
    }

    @discardableResult
    func copySelectedReaderText() -> Bool {
        guard let text = selectedReaderTextForCopy else { return false }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        return true
    }

    override func copy(_ sender: Any?) {
        guard let document, !document.isLocked, document.allowsCopying else { return }
        if !copySelectedReaderText() { super.copy(sender) }
    }

    func showSearchSelection(_ selection: PDFSelection) {
        presentingSearch = true
        defer { presentingSearch = false }
        setCurrentSelection(selection, animate: false)
    }

    // PDFKit owns the live selection and its drag anchors. Changing only its
    // color keeps native handles, extension, copying and accessibility intact.
    @objc private func readerSelectionDidChange() {
        let selection = currentSelection
        if let previous = transparentSelection, previous.color == .clear {
            previous.color = nil
        }
        transparentSelection = nil
        let previous = selectionOverlays
        selectionOverlays = [:]
        defer {
            for (page, old) in previous where selectionOverlays[page] == nil {
                old.view.removeFromSuperview()
            }
        }
        guard let selection, selection.color == nil, let document, !document.isLocked,
              let first = selection.pages.first, first.document === document,
              let catalog = first.pageRef?.document?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", nil) else { return }

        let selecting = !presentingSearch
        var overlays: [PDFPage: SelectionOverlay] = [:]
        var lines: [PDFPage: [PDFSelection]]?
        for page in selection.pages {
            guard page.document === document, let ref = page.pageRef else { return }
            let ranges = (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
            let old = previous[page]
            if let old, old.ranges == ranges, old.selecting == selecting {
                overlays[page] = old
                continue
            }
            if contourPage !== page {
                contourPage = page
                pageContours = EBookPDFTextContours(page: ref)
            }
            if lines == nil {
                lines = Dictionary(grouping: selection.selectionsByLine().filter { !$0.pages.isEmpty }) { $0.pages[0] }
            }
            guard let regions = lines?[page]?.map({ $0.bounds(for: page) }),
                  regions.allSatisfy({ !$0.isEmpty && !$0.isInfinite }) else { return }
            let highlight = EBookPDFTextContours.highlight(lines: regions, contours: pageContours)
            let view = old?.view ?? ReaderPDFOCRHighlightView(frame: .zero)
            #if os(iOS)
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            #endif
            overlays[page] = SelectionOverlay(selecting: selecting, ranges: ranges, ink: highlight.ink,
                                              boxes: highlight.boxes, view: view)
        }
        // One color applies to all pages. Keep native highlighting unless we
        // can cover the entire selection, including ordinary lines.
        guard overlays.values.contains(where: { $0.ink != nil }) else { return }
        selectionOverlays = overlays
        transparentSelection = selection
        selection.color = .clear
        updateSelectionOverlays()
    }

    private func updateSelectionOverlays() {
        guard !selectionOverlays.isEmpty else { return }
        let visible = visiblePages
        for (page, hit) in selectionOverlays {
            guard page.document === document, let host = documentView,
                  currentPage === page || visible.contains(page) else {
                hit.view.removeFromSuperview()
                continue
            }
            let boxes = hit.boxes.map { convert($0, from: page) }
            placeTextOverlay(hit.view, in: host, rects: boxes, selecting: hit.selecting,
                             contour: hit.ink.map { (page, $0) })
        }
    }

    func showOCRHighlights(_ pages: [ReaderAIPDFCitation.ResolvedOCRPage]) {
        ocrCitation = pages
        updateOCRCitation()
    }

    func showCitationText(_ selection: PDFSelection) {
        setCurrentSelection(nil, animate: false)
        selection.color = .systemYellow.withAlphaComponent(0.45)
        highlightedSelections = [selection]
    }

    func clearPassageHighlights() {
        if highlightedSelections != nil { highlightedSelections = nil }
        guard !ocrCitation.isEmpty else { return }
        ocrCitation.removeAll()
        updateOCRCitation()
    }

    // A PDF speech position indexes passages in a particular (possibly
    // clipped) source, not characters in PDFPage.string. Keep its loader.
    var readingCursor: (origin: ReaderPDFSpeech.Origin, stream: SpeechReadingStream?)? {
        guard let document, let page = cursorPage, page.document === document,
              cursorView.superview != nil, let viewport = visibleReadingRect(on: page),
              viewport.intersects(convert(cursorBounds, from: page)),
              let cursorOrigin else { return nil }
        return (cursorOrigin, cursorStream)
    }

    func clearReadingCursor() {
        cursorPage = nil
        cursorOrigin = nil
        cursorStream = nil
        cursorView.removeFromSuperview()
    }

    @discardableResult
    func placeReadingCursor(at point: CGPoint) -> Bool {
        guard selectsReaderWords, !isInMarkupMode, let document, !document.isLocked, document.allowsCopying,
              let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        if let annotation = page.annotation(at: location), annotation.type == "Link" || annotation.type == "Widget" {
            return false
        }
        let index = document.index(for: page)
        if let text = page.string as NSString?,
           let range = ReaderPDFWordSelection.character(at: location, on: page, source: text),
           let glyph = page.selection(for: NSRange(range)) {
            cursorOrigin = .character(page: index, offset: range.lowerBound)
            cursorBounds = glyph.bounds(for: page)
        } else if let line = ocrSelectionPage?(index)?.lines.first(where: {
            $0.glyphs?.contains(where: { $0.bounds.contains(location) }) == true
        }), let glyph = line.glyphs?.first(where: { $0.bounds.contains(location) }) {
            cursorOrigin = .recognized(page: index, line: line.id, offset: glyph.range.lowerBound)
            cursorBounds = glyph.bounds
        } else {
            return false
        }
        cursorPage = page
        cursorStream = nil
        clearSelection()
        clearOCRSelection()
        onReadingCursor?()
        updateReadingCursor()
        return true
    }

    func isNearReadingCursor(at point: CGPoint) -> Bool {
        guard let page = cursorPage, cursorView.superview != nil else { return false }
        let box = convert(cursorBounds, from: page)
        return abs(point.x - box.minX) <= 12 && point.y >= box.minY - 6 && point.y <= box.maxY + 6
    }

    func moveReadingCursor(forward: Bool) -> Bool {
        guard let page = cursorPage, cursorView.superview != nil, selectsReaderWords else { return false }
        let point = CGPoint(x: cursorBounds.minX + min(1, cursorBounds.width / 2), y: cursorBounds.midY)
        let target: CGRect
        if let text = page.string as NSString?,
           let range = ReaderPDFWordSelection.character(at: point, on: page, source: text) {
            let index = forward ? range.upperBound : range.lowerBound - 1
            guard (0..<text.length).contains(index),
                  let selection = page.selection(for: text.rangeOfComposedCharacterSequence(at: index)) else { return false }
            target = selection.bounds(for: page)
        } else if let index = document?.index(for: page), let lines = ocrSelectionPage?(index)?.lines {
            let glyphs = lines.flatMap { $0.glyphs ?? [] }
            guard let current = glyphs.firstIndex(where: { $0.bounds.contains(point) }) else { return false }
            let next = current + (forward ? 1 : -1)
            guard glyphs.indices.contains(next) else { return false }
            target = glyphs[next].bounds
        } else { return false }
        guard !target.isEmpty else { return false }
        return placeReadingCursor(at: convert(CGPoint(x: target.midX, y: target.midY), from: page))
    }

    func followReadingCursor(_ segment: SpeechReadingStream.Segment, in stream: SpeechReadingStream) {
        let index = segment.start.section
        guard let page = document?.page(at: index) else { return }
        cursorPage = page
        cursorStream = SpeechReadingStream(start: segment.start, load: stream.load)
        cursorBounds = segment.pageRegions.first ?? .zero
        cursorOrigin = .point(page: index, point: CGPoint(x: cursorBounds.midX, y: cursorBounds.midY))
        updateReadingCursor()
    }

    private func updateReadingCursor() {
        guard let page = cursorPage, page.document === document else {
            if cursorOrigin != nil { clearReadingCursor() }
            return
        }
        guard selectsReaderWords, !cursorBounds.isEmpty, let host = documentView,
              currentPage === page || visiblePages.contains(page) else {
            cursorView.removeFromSuperview()
            return
        }
        let box = convert(cursorBounds, from: page)
        let bar = CGRect(x: box.minX - 1, y: box.minY, width: 2, height: box.height)
        placeTextOverlay(cursorView, in: host, rects: [bar])
    }

    func showNarrationHighlight(_ segment: SpeechReadingStream.Segment?) {
        narrationPage = segment.flatMap { document?.page(at: $0.start.section) }
        narrationRegions = segment?.pageRegions ?? []
        updateNarrationHighlight()
    }

    private func updateNarrationHighlight() {
        updateReadingCursor()
        guard let page = narrationPage, let document, page.document === document,
              currentPage === page || visiblePages.contains(page), let host = documentView else {
            narrationHighlightView.removeFromSuperview()
            return
        }
        placeTextOverlay(narrationHighlightView, in: host, rects: narrationRegions.map { convert($0, from: page) })
    }

    @objc func updateOCRCitation() {
        updateSelectionOverlays()
        updateNarrationHighlight()
        #if os(macOS)
        updateAnnotationSurface()
        if ocrDrag != nil, previewOCRMarkup != nil {
            ocrHighlightView.removeFromSuperview()
            return
        }
        #endif
        let active = selectedOCRText ?? ocrDrag?.preview
        guard let host = documentView else {
            ocrHighlightView.removeFromSuperview()
            return
        }
        let rects: [CGRect]
        if let active {
            rects = ocrRects(for: active, visibleOnly: true)
        } else {
            var visible = Set(visiblePages)
            if let currentPage { visible.insert(currentPage) }
            rects = ocrCitation.filter { $0.page.document === document && visible.contains($0.page) }.flatMap { citation in
                citation.regions.map { convert($0, from: citation.page) }
            }
        }
        #if os(iOS)
        let handles = selectedOCRText.map { selection in
            ocrHandleRects(selection).map { $0.rect }.filter { $0.intersects(bounds) }
        } ?? []
        #else
        let handles: [CGRect] = []
        #endif
        placeTextOverlay(ocrHighlightView, in: host, rects: rects, selecting: active != nil, handles: handles)
    }

    private func placeTextOverlay(_ overlay: ReaderPDFOCRHighlightView, in host: ReaderPDFOCRHighlightHost,
                                  rects: [CGRect], selecting: Bool = false, handles: [CGRect] = [],
                                  contour: (PDFPage, CGPath)? = nil) {
        let hostRects = rects.map { host.convert($0, from: self) }
        let hostHandles = handles.map { host.convert($0, from: self) }
        let ink = contour.map { host.convert(convert($0.1.boundingBoxOfPath, from: $0.0), from: self) }
        let frame = (hostRects + hostHandles).reduce(ink ?? CGRect.null) { $0.union($1) }.insetBy(dx: -6, dy: -6)
        guard !frame.isNull, !frame.isEmpty, !frame.isInfinite else {
            overlay.removeFromSuperview()
            return
        }
        if overlay.frame != frame { overlay.frame = frame }
        if overlay.superview !== host {
            overlay.removeFromSuperview()
            #if os(macOS)
            host.addSubview(overlay, positioned: .above, relativeTo: nil)
            #else
            host.addSubview(overlay)
            #endif
        }
        #if os(macOS)
        overlay.layer?.zPosition = 3
        #else
        overlay.layer.zPosition = 3
        #endif
        if let (page, path) = contour {
            // PDFView accounts for crop, rotation, spread placement and zoom.
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                overlay.convert(convert(CGPoint(x: x, y: y), from: page), from: self)
            }
            let origin = point(0, 0), x = point(1, 0), y = point(0, 1)
            var map = CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y, c: y.x - origin.x,
                                        d: y.y - origin.y, tx: origin.x, ty: origin.y)
            overlay.setRegions(hostRects.map { overlay.convert($0, from: host) }, selecting: selecting,
                               handles: [], contour: path.copy(using: &map))
        } else {
            overlay.setRegions(hostRects.map { overlay.convert($0, from: host) }, selecting: selecting,
                               handles: hostHandles.map { overlay.convert($0, from: host) })
        }
    }

    private func ocrRects(for selection: ReaderPDFOCRSelection, visibleOnly: Bool) -> [CGRect] {
        guard let document else { return [] }
        let visible = Set(visiblePages.map { document.index(for: $0) })
        return selection.fragments.flatMap { fragment -> [CGRect] in
            guard !visibleOnly || visible.contains(fragment.page) || currentPage.map({ document.index(for: $0) }) == fragment.page,
                  let page = document.page(at: fragment.page) else { return [] }
            return fragment.regions.map { convert($0, from: page) }
        }
    }

    var visibleOCRSelectionBounds: CGRect? {
        guard let selection = selectedOCRText else { return nil }
        let visible = ocrRects(for: selection, visibleOnly: true).map { $0.intersection(bounds) }.filter { !$0.isEmpty }
        return visible.first
    }

    private var offersSelectionTranslation: Bool {
        guard translateSelection != nil, let document, !document.isLocked, document.allowsCopying else { return false }
        if selectedOCRText != nil { return true }
        guard let text = currentSelection?.string else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if os(macOS)
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let page = page(for: point, nearest: false)
        let pagePoint = page.map { convert(point, to: $0) }
        if let active = selectedOCRText, let page, let pagePoint, let document,
           active.contains(pagePoint, on: document.index(for: page)) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add(String(appLocalized: "Copy"), action: #selector(copy(_:)))
            add(String(appLocalized: "Look Up"), action: #selector(lookUpReaderWord))
            if offersSelectionTranslation { add(String(appLocalized: "Translate Selection"), action: #selector(translateSelectedPDFText)) }
            addAnnotationItems(to: menu)
            if addSelectionToNote != nil {
                add(String(appLocalized: "Add to Note"), action: #selector(saveSelectionToNote))
            }
            if readAloud != nil {
                addReadingAction(String(appLocalized: "Read Selection"), origin: .selection, to: menu)
                addReadingAction(String(appLocalized: "Read from Here"), origin: .fromSelection, to: menu)
            }
            return menu
        }
        let inSelection = if let page, let pagePoint {
            currentSelection?.selectionsByLine().contains { $0.bounds(for: page).contains(pagePoint) } == true
        } else { false }
        let menu = super.menu(for: event) ?? NSMenu()
        removePageDisplayItems(from: menu)
        if inSelection, let word = wordNeedingMenuOverride {
            if let item = menu.items.first(where: { isLookupTitle($0.title) }) {
                item.title = String(appLocalized: "Look Up “\(word)”")
                item.target = self
                item.action = #selector(lookUpReaderWord)
            }
        }
        if inSelection, let item = menu.items.first(where: { $0.action == #selector(copy(_:)) }) {
            item.target = self
        }
        if inSelection, addSelectionToNote != nil {
            let item = menu.addItem(withTitle: String(appLocalized: "Add to Note"), action: #selector(saveSelectionToNote), keyEquivalent: "")
            item.target = self
        }
        if inSelection { addAnnotationItems(to: menu) }
        if offersSelectionTranslation, let command = menu.items.first(where: { ReaderPDFTranslation.isSystemTranslationTitle($0.title) }) {
            command.action = #selector(translateSelectedPDFText)
            command.target = self
        }
        if readAloud != nil, let document, !document.isLocked, document.allowsCopying, let page, let pagePoint {
            if inSelection {
                addReadingAction(String(appLocalized: "Read Selection"), origin: .selection, to: menu)
            }
            let origin: ReaderPDFSpeech.Origin = inSelection ? .fromSelection
                : .point(page: document.index(for: page), point: pagePoint)
            addReadingAction(String(appLocalized: "Read from Here"), origin: origin, to: menu)
        }
        guard !menu.items.isEmpty else { return nil }
        return menu
    }

    private func removePageDisplayItems(from menu: NSMenu) {
        let actions: Set<Selector> = [
            NSSelectorFromString("_setAutoSize:"), NSSelectorFromString("_setActualSize:"),
            NSSelectorFromString("_setSinglePage:"), NSSelectorFromString("_setSinglePageScrolling:"),
            NSSelectorFromString("_setDoublePage:"), NSSelectorFromString("_setDoublePageScrolling:"),
            #selector(zoomIn(_:)), #selector(zoomOut(_:)),
            #selector(goToFirstPage(_:)), #selector(goToPreviousPage(_:)),
            #selector(goToNextPage(_:)), #selector(goToLastPage(_:))
        ]
        for item in menu.items {
            if let action = item.action, actions.contains(action) { menu.removeItem(item) }
        }
        for (index, item) in menu.items.enumerated().reversed()
            where item.isSeparatorItem && (index == 0 || menu.item(at: index - 1)?.isSeparatorItem == true) {
            menu.removeItem(item)
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    private func addReadingAction(_ title: String, origin: ReaderPDFSpeech.Origin, to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: #selector(performReadingAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = origin
    }

    private func addAnnotationItems(to menu: NSMenu) {
        guard annotateSelection != nil else { return }
        let actions: [(String, ReaderPDFMark.Kind)] = [
            (String(appLocalized: "New PDF Note"), .note),
            (String(appLocalized: "Highlight"), .highlight),
            (String(appLocalized: "Squiggly"), .squiggly),
            (String(appLocalized: "Strikeout"), .strikeOut)
        ]
        for (title, kind) in actions {
            let item = menu.addItem(withTitle: title, action: #selector(annotatePDFSelection(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind
        }
    }

    @objc private func annotatePDFSelection(_ item: NSMenuItem) {
        guard let kind = item.representedObject as? ReaderPDFMark.Kind else { return }
        annotateSelection?(kind)
    }

    @objc private func performReadingAction(_ item: NSMenuItem) {
        if let origin = item.representedObject as? ReaderPDFSpeech.Origin { readAloud?(origin) }
    }

    @objc private func lookUpReaderWord() {
        guard let word = selectedReaderWord else { return }
        let rect: CGRect
        if let visibleOCRSelectionBounds {
            rect = visibleOCRSelectionBounds
        } else if let selection = currentSelection, let page = selection.pages.first {
            rect = convert(selection.bounds(for: page), from: page)
        } else {
            return
        }
        let bounds = rect.intersection(self.bounds)
        guard !bounds.isNull, !bounds.isEmpty else { return }
        showDefinition(for: NSAttributedString(string: word), at: CGPoint(x: bounds.minX, y: bounds.midY))
    }
    #elseif os(iOS)
    func containsNativeSelection(at point: CGPoint) -> Bool {
        guard let page = page(for: point, nearest: false) else { return false }
        let location = convert(point, to: page)
        return currentSelection?.selectionsByLine().contains { $0.bounds(for: page).contains(location) } == true
    }

    func presentNativeReadingMenu(at point: CGPoint, existingSelection: Bool) {
        guard selectsReaderWords, readAloud != nil, selectedOCRText == nil, let document,
              let page = page(for: point, nearest: false), containsNativeSelection(at: point) else { return }
        nativeMenuReadingOrigin = existingSelection ? .fromSelection
            : .point(page: document.index(for: page), point: convert(point, to: page))
        if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
        recognizedWordMenu.presentEditMenu(with: .init(identifier: Self.nativeReadingMenu as NSString, sourcePoint: point))
    }

    func presentMarkupColorMenu(at point: CGPoint, choose: @escaping (ReaderPDFAnnotations.MarkupColor) -> Void) {
        chooseMarkupColor = choose
        if recognizedWordMenu.view == nil { addInteraction(recognizedWordMenu) }
        recognizedWordMenu.presentEditMenu(with: .init(identifier: Self.markupColorMenu as NSString, sourcePoint: point))
    }

    func updateSelectionMenu(_ builder: any UIMenuBuilder) {
        guard builder.system == .context, let document, !document.isLocked, document.allowsCopying,
              currentSelection?.string?.isEmpty == false else { return }
        builder.replaceChildren(ofMenu: .standardEdit) { children in
            children.map { element in
                guard let command = element as? UICommand, command.action == #selector(UIResponderStandardEditActions.copy(_:))
                else { return element }
                return UIAction(title: command.title, image: command.image) { [weak self] _ in self?.copy(nil) }
            }
        }
        builder.replaceChildren(ofMenu: .lookup) { children in
            var updated = children.map { element -> UIMenuElement in
                if let word = self.wordNeedingMenuOverride, self.isLookupTitle(element.title) {
                    return UIAction(title: String(appLocalized: "Look Up “\(word)”"), image: element.image) { [weak self] _ in
                        self?.lookUpReaderWord()
                    }
                }
                guard self.offersSelectionTranslation, let command = element as? UICommand,
                      ReaderPDFTranslation.isSystemTranslationTitle(command.title) else { return element }
                let action = UIAction(title: command.title, image: command.image) { [weak self] _ in
                    self?.translateSelectedPDFText()
                }
                action.attributes = command.attributes
                return action
            }
            if self.readAloud != nil {
                updated.append(UIAction(title: String(appLocalized: "Read Selection"), image: UIImage(systemName: "text.cursor")) {
                    [weak self] _ in self?.readAloud?(.selection)
                })
                updated.append(UIAction(title: String(appLocalized: "Read from Here"), image: UIImage(systemName: "play")) {
                    [weak self] _ in self?.readAloud?(.fromSelection)
                })
            }
            if self.addSelectionToNote != nil {
                updated.append(UIAction(title: String(appLocalized: "Add to Note"), image: UIImage(systemName: "note.text")) {
                    [weak self] _ in self?.saveSelectionToNote()
                })
            }
            if self.annotateSelection != nil { updated.append(self.newPDFNoteAction()) }
            return updated
        }
    }

    private func newPDFNoteAction() -> UIAction {
        UIAction(title: String(appLocalized: "New PDF Note"), image: UIImage(systemName: "square.and.pencil")) {
            [weak self] _ in self?.annotateSelection?(.note)
        }
    }

    private func lookUpReaderWord() {
        guard let word = selectedReaderWord else { return }
        var responder = next
        while let current = responder {
            if let controller = current as? UIViewController {
                controller.present(UIReferenceLibraryViewController(term: word), animated: true)
                return
            }
            responder = current.next
        }
    }
    #endif

    @objc private func translateSelectedPDFText() {
        if offersSelectionTranslation { translateSelection?() }
    }

    @objc private func saveSelectionToNote() { addSelectionToNote?() }

    func prepareNavigation(_ update: () -> Void) {
        let previous = isAppNavigation
        isAppNavigation = true
        defer { isAppNavigation = previous }
        update()
    }

    func changeReadingLayout(to mode: PDFDisplayMode, displaysAsBook: Bool? = nil, finished: @escaping () -> Void) {
        #if os(macOS)
        // A jump near the bottom of a page can leave the viewport center on the next page.
        // Keep the confirmed page only while its reading point is still on screen.
        let page = confirmedReadingPoint.flatMap { location -> PDFPage? in
            guard location.page.document === document,
                  let region = readingRegion(for: location.point, on: location.page),
                  isReadingPageVisible(location.page, region: region) else { return nil }
            return location.page
        } ?? readingFocusPage
        #else
        let page = readingFocusPage
        #endif
        let anchor = page.flatMap { readingPagePoint(on: $0) }
        #if os(macOS)
        let previousPosition = anchor.flatMap { point in
            page.map { convert(CGPoint(x: point.x, y: point.y), from: $0) }
        }
        #endif
        prepareNavigation {
            if let displaysAsBook, self.displaysAsBook != displaysAsBook { self.displaysAsBook = displaysAsBook }
            configureReadingLayout(mode)
        }
        refreshFit(preservingReadingPoint: false)
        #if os(macOS)
        if pendingRestore == nil, let page, let anchor, let previousPosition {
            prepareNavigation {
                layoutReadingViewport()
                position(.init(page: page, point: CGPoint(x: anchor.x, y: anchor.y)), at: previousPosition)
            }
        }
        #endif
        restoreReadingPoint(anchor, on: page, finished: finished)
    }

    func configureReadingLayout(_ mode: PDFDisplayMode) {
        spreadHeight = nil
        defer { alignSpreads() }
        finishNativeTurn()
        #if os(macOS)
        pageBuffer.reset()
        steppedContinuousPage = nil
        fitReferencePage = readingFocusPage
        applyReaderPageLayout(mode.readerShowsSpread ? .twoUpContinuous : .singlePageContinuous)
        #else
        let page = readingCurrentPage
        cancelPageTurnDrag()
        fixedReadingViewport = nil
        let usesStableTurns = UIDevice.current.userInterfaceIdiom == .pad && (mode == .singlePage || mode == .twoUp)
        continuousReadingMode = usesStableTurns ? mode : nil
        continuousPage = usesStableTurns ? page : nil
        leadingPageMargin.isHidden = true
        trailingPageMargin.isHidden = true
        spreadDivider.isHidden = true
        spreadScrollY = nil
        restoreSpreadScrollSettings()
        if usesStableTurns {
            if isUsingPageViewController { usePageViewController(false) }
            // PDFKit lays out double-page rows vertically even with horizontal display direction.
            displayMode = mode == .twoUp ? .twoUpContinuous : .singlePageContinuous
            displayDirection = mode == .twoUp ? .vertical : .horizontal
            if previousPageBreakMargins == nil { previousPageBreakMargins = pageBreakMargins }
            if mode == .singlePage {
                // PDFKit scales the gap along with the pages.
                let margin = Self.horizontalPageGap / 2
                pageBreakMargins = UIEdgeInsets(top: 0, left: margin, bottom: 0, right: margin)
            } else {
                pageBreakMargins = .zero
            }
            displaysPageBreaks = true
            if let page, !bounds.isEmpty { go(toReaderPage: page) }
            return
        }
        restorePageBreakMargins()
        if let scrollView, scrollView.contentInset != .zero { scrollView.contentInset = .zero }
        applyReaderPageLayout(mode)
        if let page, currentPage !== page { go(to: page) }
        #endif
    }

    var readingCurrentPage: PDFPage? {
        #if os(macOS)
        if let page = visibleSteppedContinuousPage { return page }
        #else
        if usesStablePageTurns, let continuousPage, continuousPage.document === document { return continuousPage }
        #endif
        return currentPage
    }

    #if os(macOS)
    private var visibleSteppedContinuousPage: PDFPage? {
        guard displayMode.readerIsContinuous, let page = steppedContinuousPage,
              isReadingPageVisible(page) else { return nil }
        return page
    }

    func clearContinuousReadingStep() {
        // The navigation coordinator clears the previous logical step just
        // before committing another. Keep its displayed frame for that handoff.
        if !committingNativeStep { finishNativeTurn() }
        steppedContinuousPage = nil
    }
    #endif

    private var readingDisplayMode: PDFDisplayMode {
        #if os(iOS)
        if let continuousReadingMode { return continuousReadingMode }
        #endif
        return displayMode
    }

    private func restoreReadingPoint(_ anchor: ReaderPDFPagePoint?, on page: PDFPage?, followsFit: Bool = false,
                                     finished: @escaping () -> Void = {}) {
        // An in-flight navigation or adjustment keeps its original target.
        guard pendingRestore == nil, let page, let anchor,
              let region = readingRegion(for: anchor, on: page),
              !isReadingPageVisible(page, region: region) else {
            finished()
            return
        }
        restoreReadingTarget(.page(page, region: region), followsFit: followsFit) { [weak self] result in
            if result == .visible { self?.confirmedReadingPoint = (page, anchor) }
            finished()
        }
    }

    func setReadingViewportActive(_ active: Bool) {
        readingViewportIsActive = active
        #if os(macOS)
        if !active { pageBuffer.reset() }
        #endif
        if !active { finishNativeTurn() }
        #if os(iOS)
        if !active { cancelPageTurnDrag() }

        #endif
        if active { scheduleRestoreIfLaidOut() }
    }

    func restoreReadingPage(_ page: PDFPage, region: CGRect? = nil, canProceed: (() -> Bool)? = nil,
                            finished: @escaping (ReadingRestoreResult) -> Void) {
        restoreReadingTarget(.page(page, region: region), canProceed: canProceed, finished: finished)
    }

    func restoreReadingTarget(_ target: ReadingTarget, canProceed: (() -> Bool)? = nil, notifyOnReplacement: Bool = true,
                              followsFit: Bool = false, confirmsNavigation: Bool = false,
                              turnViewport: PDFPageTurnViewport? = nil, firstFrameReady: (() -> Void)? = nil,
                              finished: @escaping (ReadingRestoreResult) -> Void) {
        cancelReadingRestore(notify: notifyOnReplacement)
        #if os(macOS)
        if confirmsNavigation { pageBuffer.cancelRequest() }
        #endif
        finishNativeTurn()
        let rollback = confirmsNavigation ? capturePageTurnOrigin() : nil
        #if os(macOS)
        if !followsFit { clearContinuousReadingStep() }
        #endif
        guard let document, target.page.document === document else {
            finished(.unavailable)
            return
        }
        pendingRestore = ReadingRestore(target: target, document: document, canProceed: canProceed,
                                        followsFit: followsFit, turnViewport: turnViewport, rollback: rollback,
                                        firstFrameReady: firstFrameReady,
                                        trace: firstFrameReady != nil ? .init(.opening) : (confirmsNavigation ? .init(.jump) : nil),
                                        finish: finished)
        scheduleRestoreIfLaidOut()
    }

    func cancelReadingRestore(notify: Bool = true) {
        confirmedReadingPoint = nil
        let restore = pendingRestore
        restoreTask?.cancel()
        if let restore { rollbackNavigation(restore) }
        pendingRestore = nil
        restoreTask = nil
        restore?.trace?.finish(.cancelled)
        restore?.firstFrameReady?()
        if notify { restore?.finish(.cancelled) }
    }

    private func rollbackNavigation(_ restore: ReadingRestore) {
        guard let rollback = restore.rollback, document === restore.document,
              window != nil, !restore.document.isLocked else { return }
        prepareNavigation(rollback)
    }

    func isReadingPageVisible(_ page: PDFPage, region: CGRect? = nil) -> Bool {
        guard let visible = visibleReadingRect(on: page) else { return false }
        let paper = page.bounds(for: displayBox)
        let target = region.map { $0.intersection(paper) } ?? paper
        return !target.isEmpty && !convert(target, from: page).intersection(visible).isEmpty
    }

    var hasReachedReadingEnd: Bool {
        guard let document, document.pageCount > 0, let last = document.page(at: document.pageCount - 1),
              let viewport = visibleReadingRect(on: last) else { return false }
        let paper = convert(last.bounds(for: displayBox), from: last).standardized
        guard !paper.intersection(viewport).isEmpty else { return false }
        if readingDisplayMode.readerIsContinuous {
            if let scrollView {
                let axis = positionScrollAxis(in: scrollView)
                if axis.hasTravel { return axis.isAtEnd(positionScrollOffset(in: scrollView)) }
            }
            return viewport.contains(paper)
        }
        return paper.contains(CGPoint(x: viewport.midX, y: viewport.midY))
            || viewport.contains(CGPoint(x: paper.midX, y: paper.midY))
    }

    func readingPagePoint(on page: PDFPage) -> ReaderPDFPagePoint? {
        guard let visible = visibleReadingRect(on: page) else { return nil }
        let paper = visible.intersection(convert(page.bounds(for: displayBox), from: page))
        guard !paper.isEmpty else { return nil }
        let point = convert(CGPoint(x: paper.midX, y: paper.midY), to: page)
        return .init(x: point.x, y: point.y, displayBox: displayBox.rawValue)
    }

    func ocrRegion(from start: CGPoint, to end: CGPoint) -> (pageIndex: Int, bounds: CGRect)? {
        guard let document else { return nil }
        let selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                               width: abs(end.x - start.x), height: abs(end.y - start.y))
        guard !selection.isEmpty else { return nil }
        func overlap(on page: PDFPage) -> CGFloat {
            let paper = convert(page.bounds(for: .cropBox), from: page)
            let visible = selection.intersection(paper)
            return visible.isEmpty ? 0 : visible.width * visible.height
        }
        let hit = page(for: start, nearest: false) ?? page(for: end, nearest: false)
        guard let page = hit ?? visiblePages.max(by: { overlap(on: $0) < overlap(on: $1) }),
              page.document === document else { return nil }
        let bounds = convert(selection, to: page).intersection(page.bounds(for: .cropBox))
        guard !bounds.isEmpty else { return nil }
        return (document.index(for: page), bounds)
    }

    var readingFocusPage: PDFPage? {
        #if os(macOS)
        if let page = visibleSteppedContinuousPage { return page }
        #endif
        if usesStablePageTurns { return readingCurrentPage }
        let viewport = readingViewport
        if !viewport.isEmpty, let page = page(for: CGPoint(x: viewport.midX, y: viewport.midY), nearest: false) { return page }
        return currentPage
    }

    func readingRegion(for anchor: ReaderPDFPagePoint, on page: PDFPage) -> CGRect? {
        let point = CGPoint(x: anchor.x, y: anchor.y)
        guard anchor.x.isFinite, anchor.y.isFinite, let sourceBox = PDFDisplayBox(rawValue: anchor.displayBox),
              page.bounds(for: sourceBox).contains(point), page.bounds(for: displayBox).contains(point) else { return nil }
        return readingRegion(around: point, on: page)
    }

    #if os(macOS)
    func pasteBounds(on page: PDFPage) -> CGRect? {
        guard let viewport = visibleReadingRect(on: page) else { return nil }
        let bounds = convert(viewport, to: page).intersection(page.bounds(for: .cropBox))
        return bounds.isEmpty ? nil : bounds
    }
    #endif

    private func visibleReadingRect(on page: PDFPage) -> CGRect? {
        guard window != nil, let document, page.document === document else { return nil }
        #if os(iOS)
        if usesStablePageTurns, let current = readingCurrentPage, let pages = spreadPages(containing: current) {
            return pages.contains(document.index(for: page)) ? readingViewport : nil
        }
        #endif
        return visiblePages.contains(where: { $0 === page }) ? readingViewport : nil
    }

    var readingViewport: CGRect {
        #if os(macOS)
        let content = scrollView?.contentView
        return visibleRect.intersection(content.map { convert($0.bounds, from: $0) } ?? bounds)
        #else
        return bounds.intersection(scrollView.map { convert($0.bounds, from: $0) } ?? bounds)
        #endif
    }

    private func scheduleRestoreIfLaidOut() {
        guard window != nil, !bounds.isEmpty else { return }
        guard let restore = pendingRestore, restoreTask == nil else { return }
        restoreTask = Task { [weak self] in
            await Task.yield()
            for (attempt, delay) in [32, 96, 192, 384].enumerated() {
                guard let self, self.pendingRestore?.id == restore.id, !Task.isCancelled else { return }
                guard self.document === restore.document else {
                    self.finishReadingRestore(restore, result: .cancelled)
                    return
                }
                guard self.window != nil, !self.bounds.isEmpty, self.canProceed(with: restore) else {
                    self.restoreTask = nil
                    return
                }
                self.layoutReadingViewport()
                if attempt == 0 || !self.isReadingTargetVisible(restore.target) {
                    self.revealReadingTarget(restore.target, viewport: restore.turnViewport)
                    #if os(macOS)
                    if attempt > 0, case .page(let page, let region?) = restore.target,
                       !self.isReadingPageVisible(page, region: region) {
                        self.centerReadingRegion(region, on: page)
                    }
                    #endif
                }
                // PDFKit can leave visiblePages empty for several layout passes after a document swap.
                if restore.rollback != nil {
                    self.layoutReadingViewport()
                }
                if restore.rollback == nil || !self.isReadingTargetVisible(restore.target) {
                    do { try await Task.sleep(for: .milliseconds(delay)) }
                    catch { return }
                }
                guard self.pendingRestore?.id == restore.id, !Task.isCancelled else { return }
                guard self.canProceed(with: restore) else {
                    self.restoreTask = nil
                    return
                }
                self.layoutReadingViewport()
                #if os(iOS)
                if restore.firstFrameReady != nil, self.document === restore.document,
                   case .page(let page, let region) = restore.target,
                   !self.isReadingTargetVisible(restore.target) {
                    self.realignOpeningPage(page, region: region)
                }
                #endif
                if self.document === restore.document, self.isReadingTargetVisible(restore.target) {
                    self.alignSpreads()
                    #if os(macOS)
                    self.documentView?.displayIfNeeded()
                    #endif
                    self.finishReadingRestore(restore, result: .visible)
                    return
                }
            }
            #if os(iOS)
            // A saved point is a preference. Only opening may settle for the verified page.
            if let self, restore.firstFrameReady != nil, self.document === restore.document,
               case .page(let page, .some) = restore.target, self.isReadingPageVisible(page) {
                self.finishReadingRestore(restore, result: .visible)
                return
            }
            #endif
            self?.finishReadingRestore(restore, result: .unavailable)
        }
    }

    #if os(iOS)
    private func realignOpeningPage(_ page: PDFPage, region: CGRect?) {
        guard page.document === document, window != nil, !bounds.isEmpty else { return }
        // PDFKit can ignore go(to:on:) while installing a new document. Resolve
        // the point in the laid-out scroll view instead of repeating that jump.
        prepareNavigation {
            if !isReadingPageVisible(page) {
                go(toReaderPage: page)
                layoutReadingViewport()
            }
            guard let region, !isReadingPageVisible(page, region: region) else { return }
            let clipped = region.intersection(page.bounds(for: displayBox))
            guard !clipped.isEmpty else { return }
            scrollToFittedDestination(.init(region: clipped), on: page)
            constrainPageOffset()
            layoutReadingViewport()
        }
    }
    #endif

    private func revealReadingTarget(_ target: ReadingTarget, viewport: PDFPageTurnViewport?) {
        let page = target.page
        switch target {
        case .page(_, let region):
            #if os(macOS)
            fitWidthIfNeeded(on: page)
            #endif
            if let region {
                if !isReadingPageVisible(page) { go(toReaderPage: page) }
                if usesStablePageTurns { refreshFit(preservingReadingPoint: false) }
                prepareNavigation { go(to: region, on: page) }
            } else {
                go(toReaderPage: page, viewport: viewport)
            }
        case .destination(let destination, _):
            prepareNavigation {
                if let zoom = destinationZoom(destination) { applyNavigationScale(zoom) }
                go(to: destination)
            }
        case .fitted(let fit, _):
            guard let zoom = fittedScale(fit, on: page) else { return }
            prepareNavigation {
                applyNavigationScale(zoom)
                let focus = fit.focus
                go(to: fit.axis == .both ? fit.region : CGRect(x: focus.x - 1, y: focus.y - 1, width: 2, height: 2),
                   on: page)
                layoutReadingViewport()
                scrollToFittedDestination(fit, on: page)
            }
        case .history(let viewport, _, let fingerprint):
            if let scale = viewport.scale.flatMap(navigationScale), abs(scaleFactor - scale) > 0.001 {
                prepareNavigation { applyNavigationScale(scale) }
                layoutReadingViewport()
            }
            if let scroll = viewport.scroll {
                if !readingDisplayMode.readerIsContinuous, !isReadingPageVisible(page) {
                    go(toReaderPage: page)
                    layoutReadingViewport()
                }
                if restoreScroll(scroll, fingerprint: fingerprint) { return }
            }
            if let point = viewport.point.flatMap({ readingPoint($0, on: page) }) {
                prepareNavigation { go(to: PDFDestination(page: page, at: point)) }
            } else {
                go(toReaderPage: page)
            }
        }
    }

    #if os(macOS)
    // A long jump can leave PDFKit's go(to:on:) using the previous page's layout.
    // On retry, resolve the target in the laid-out clip view and verify it as usual.
    private func centerReadingRegion(_ region: CGRect, on page: PDFPage) {
        guard let scrollView else { return }
        let clipped = region.intersection(page.bounds(for: displayBox))
        guard !clipped.isEmpty else { return }
        prepareNavigation {
            layoutReadingViewport()
            let clip = scrollView.contentView
            let point = convert(CGPoint(x: clipped.midX, y: clipped.midY), from: page)
            let center = clip.convert(point, from: self)
            guard center.x.isFinite, center.y.isFinite else { return }
            var bounds = clip.bounds
            bounds.origin = CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2)
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }
    #endif

    private func isReadingTargetVisible(_ target: ReadingTarget) -> Bool {
        let page = target.page
        switch target {
        case .page(_, let region):
            return isReadingPageVisible(page, region: region)
        case .destination(let destination, _):
            if let zoom = destinationZoom(destination), abs(scaleFactor - zoom) > 0.001 { return false }
            return isReadingPageVisible(page, region: readingRegion(around: destination.point, on: page))
        case .fitted(let fit, _):
            guard let zoom = fittedScale(fit, on: page), abs(scaleFactor - zoom) < 0.001,
                  let viewport = visibleReadingRect(on: page) else { return false }
            let region = convert(fit.region, from: page).standardized
            if fit.axis != .both {
                return viewport.insetBy(dx: -1, dy: -1).contains(convert(fit.focus, from: page))
            }
            if region.width > viewport.width + 1 || region.height > viewport.height + 1 {
                return viewport.contains(CGPoint(x: region.midX, y: region.midY))
            }
            return viewport.insetBy(dx: -1, dy: -1).contains(region)
        case .history(let viewport, _, let fingerprint):
            if let saved = viewport.scroll, let current = readingScrollPosition(fingerprint: fingerprint),
               current.hasSameGeometry(as: saved) {
                return current.isNear(saved) && isReadingPageVisible(page)
            }
            return isReadingPageVisible(page, region: viewport.point.flatMap { readingRegion(around: $0, on: page) })
        }
    }

    private func destinationZoom(_ destination: PDFDestination) -> CGFloat? {
        navigationScale(destination.zoom)
    }

    private func navigationScale(_ zoom: CGFloat) -> CGFloat? {
        guard zoom.isFinite, zoom > 0, zoom != kPDFDestinationUnspecifiedValue else { return nil }
        return min(maxScaleFactor, max(minScaleFactor, zoom))
    }

    private func applyNavigationScale(_ zoom: CGFloat) {
        beginManualZoom()
        if autoScales { autoScales = false }
        if abs(scaleFactor - zoom) > 0.001 { scaleFactor = zoom }
    }

    private func fittedScale(_ fit: FittedDestination, on page: PDFPage) -> CGFloat? {
        let viewport = fitViewportSize
        let rectangle = fit.region
        let size = page.rotation.isMultiple(of: 180) ? rectangle.size : CGSize(width: rectangle.height, height: rectangle.width)
        guard viewport.width > 0, viewport.height > 0, size.width > 0, size.height > 0 else { return nil }
        let width = viewport.width / size.width
        let height = viewport.height / size.height
        let scale = switch fit.axis {
        case .both: min(width, height)
        case .width: width
        case .height: height
        }
        return navigationScale(scale)
    }

    private func scrollToFittedDestination(_ fit: FittedDestination, on page: PDFPage) {
        guard let scrollView else { return }
        #if os(macOS)
        let viewport = scrollView.contentView
        #else
        let viewport = scrollView
        #endif
        let point = viewport.convert(convert(fit.focus, from: page), from: self)
        let inside = viewport.convert(convert(fit.inside, from: page), from: self)
        func offset(_ edge: CGFloat, _ inside: CGFloat, extent: CGFloat) -> CGFloat {
            let delta = inside - edge
            if abs(delta) < 0.001 { return edge - extent / 2 }
            return delta > 0 ? edge : edge - extent
        }
        let size = viewport.bounds.size
        let origin = CGPoint(x: offset(point.x, inside.x, extent: size.width), y: offset(point.y, inside.y, extent: size.height))
        #if os(macOS)
        viewport.scroll(to: viewport.constrainBoundsRect(CGRect(origin: origin, size: size)).origin)
        scrollView.reflectScrolledClipView(viewport)
        #else
        let inset = scrollView.adjustedContentInset
        let maximumX = max(-inset.left, scrollView.contentSize.width - size.width + inset.right)
        let maximumY = max(-inset.top, scrollView.contentSize.height - size.height + inset.bottom)
        scrollView.setContentOffset(CGPoint(x: min(maximumX, max(-inset.left, origin.x)),
                                            y: min(maximumY, max(-inset.top, origin.y))), animated: false)
        #endif
    }

    private func readingPoint(_ point: CGPoint, on page: PDFPage) -> CGPoint? {
        let bounds = page.bounds(for: displayBox)
        let unspecified = kPDFDestinationUnspecifiedValue
        let x = point.x.isFinite && point.x != unspecified ? min(max(point.x, bounds.minX), bounds.maxX) : unspecified
        let y = point.y.isFinite && point.y != unspecified ? min(max(point.y, bounds.minY), bounds.maxY) : unspecified
        return x == unspecified && y == unspecified ? nil : CGPoint(x: x, y: y)
    }

    private func readingRegion(around point: CGPoint, on page: PDFPage) -> CGRect? {
        guard let point = readingPoint(point, on: page) else { return nil }
        let bounds = page.bounds(for: displayBox)
        let slack = 2 / max(scaleFactor, 0.01)
        let x = point.x == kPDFDestinationUnspecifiedValue ? bounds.minX...bounds.maxX : (point.x - slack)...(point.x + slack)
        let y = point.y == kPDFDestinationUnspecifiedValue ? bounds.minY...bounds.maxY : (point.y - slack)...(point.y + slack)
        return CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound)
    }

    private func canProceed(with restore: ReadingRestore) -> Bool {
        guard let canProceed = restore.canProceed else { return true }
        return readingViewportIsActive && canProceed()
    }

    private func layoutReadingViewport() {
        #if os(macOS)
        layoutSubtreeIfNeeded()
        #else
        layoutIfNeeded()
        #endif
    }

    private func finishReadingRestore(_ restore: ReadingRestore, result: ReadingRestoreResult) {
        guard pendingRestore?.id == restore.id else { return }
        if result != .visible { rollbackNavigation(restore) }
        pendingRestore = nil
        restoreTask = nil
        if result == .visible, let point = readingPagePoint(on: restore.target.page) {
            confirmedReadingPoint = (restore.target.page, point)
        }
        restore.trace?.finish(result == .visible ? .confirmed : (result == .cancelled ? .cancelled : .failed))
        restore.finish(result)
        if result != .unavailable { restore.firstFrameReady?() }
    }

    func fit(_ mode: PDFFitMode) {
        fitMode = mode
        finishNativeTurn()
        #if os(macOS)
        fitReferencePage = mode == .width ? readingFocusPage : readingCurrentPage
        fitWidthBeforeSidebarResize = nil
        usesSidebarWidthForFit = true
        #else
        fixedReadingViewport = nil
        cancelPageTurnDrag()
        #endif
        #if os(macOS)
        if displayMode.readerIsContinuous {
            if mode == .page, let page = currentFitReference, let scale = fittedScale(for: page) {
                isFitting = true
                defer { isFitting = false }
                prepareNavigation {
                    applyFittedScale(scale)
                    go(to: page)
                }
            } else {
                refreshFit()
            }
            return
        }
        #endif
        if mode == .page, let page = readingCurrentPage { go(toReaderPage: page) }
        else { refreshFit() }
    }

    func beginManualZoom() {
        fitMode = nil
        #if os(macOS)
        fitWidthBeforeSidebarResize = nil
        fitReferencePage = nil
        usesSidebarWidthForFit = false
        #else
        fixedReadingViewport = nil
        cancelPageTurnDrag()
        #endif
        confirmedReadingPoint = nil
        if pendingRestore?.followsFit == true { cancelReadingRestore(notify: false) }
    }

    func requestFitUpdate() {
        guard !fitNeedsUpdate, !isFitting, readingScaleNeedsUpdate else { return }
        fitNeedsUpdate = true
        Task { [weak self] in
            guard let self else { return }
            fitNeedsUpdate = false
            #if os(iOS)
            guard !isDraggingPageTurn else { return }
            if let viewport = currentFixedReadingViewport {
                restoreFixedReadingScale(viewport)
                return
            }
            #endif
            refreshFit()
        }
    }

    private var readingScaleNeedsUpdate: Bool {
        #if os(iOS)
        if isDraggingPageTurn { return false }
        if let viewport = currentFixedReadingViewport {
            return !isZoomingReadingViewport && needsFittedScale(boundedScale(viewport.scale))
        }
        #endif
        guard fitMode != nil else { return false }
        #if os(macOS)
        guard let page = currentFitReference ?? readingCurrentPage,
              let scale = fittedScale(for: page) else { return false }
        return needsFittedScale(scale)
        #else
        guard usesStablePageTurns else { return true }
        guard let page = readingCurrentPage, let scale = fittedScale(for: page) else { return false }
        return needsFittedScale(scale)
        #endif
    }

    var usesStablePageTurns: Bool {
        #if os(iOS)
        continuousReadingMode != nil
        #else
        false
        #endif
    }

    func refreshFit(preservingReadingPoint: Bool = true) {
        #if os(macOS)
        let reference = currentFitReference
        #else
        let reference: PDFPage? = nil
        #endif
        guard !isFitting, let page = readingCurrentPage, let scale = fittedScale(for: reference ?? page) else { return }
        guard needsFittedScale(scale) else { return }
        let readingPoint: (page: PDFPage, point: ReaderPDFPagePoint)?
        if preservingReadingPoint && pendingRestore == nil {
            // A short page reached by a jump can stay visible above PDFKit's current page.
            if let confirmedReadingPoint, confirmedReadingPoint.page.document === document {
                readingPoint = confirmedReadingPoint
            } else if let destination = currentDestination, let destinationPage = destination.page,
                      destinationPage !== page, isReadingPageVisible(destinationPage),
                      let point = readingPagePoint(on: destinationPage) {
                readingPoint = (destinationPage, point)
            } else {
                readingPoint = readingPagePoint(on: page).map { (page, $0) }
            }
        } else {
            readingPoint = nil
        }
        isFitting = true
        defer { isFitting = false }
        let destination = currentDestination
        prepareNavigation {
            autoScales = false
            scaleFactor = scale
            #if os(iOS)
            if usesStablePageTurns {
                layoutIfNeeded()
                if let scroll = scrollView {
                    moveToPageOffset(pageOffset(for: page, in: scroll, viewport: nil), in: scroll)
                }
                return
            }
            #endif
            if currentPage !== page {
                if let destination, destination.page === page {
                    go(to: PDFDestination(page: page, at: destination.point))
                }
                if currentPage !== page { go(to: page) }
            }
        }
        if let readingPoint {
            layoutReadingViewport()
            restoreReadingPoint(readingPoint.point, on: readingPoint.page, followsFit: true)
        }
    }

    #if os(macOS)
    let pageBuffer = PDFPageBuffer()
    #endif

    func refreshBufferedScale() {
        finishNativeTurn()
        schedulePositionUpdate()
    }

    func requestPageStep(to page: PDFPage, viewport: PDFPageTurnViewport?, commit: @escaping () -> Void) {
        #if os(macOS)
        let previous = committingNativeStep
        committingNativeStep = true
        defer { committingNativeStep = previous }
        #endif
        commit()
    }

    #if os(macOS)
    private var committingNativeStep = false
    #endif

    // PDFKit temporarily shows a scaled preview as it fills the page's native
    // tiles. Keep the previous viewport intact until that work is published.
    // Share existing layer contents only: no PDF drawing or bitmap cache here.
    @MainActor private final class NativeTurn {
        var observations: [NSKeyValueObservation] = []
        #if os(macOS)
        let cover: CALayer
        weak var viewport: CALayer?
        let bounds: CGRect

        init(cover: CALayer, clip: NSClipView) {
            self.cover = cover
            viewport = clip.layer
            bounds = clip.bounds
        }
        #else
        let cover: UIView
        let bounds: CGRect
        init(cover: UIView, bounds: CGRect) {
            self.cover = cover
            self.bounds = bounds
        }
        #endif
    }

    private var nativeTurn: NativeTurn?

    private func finishNativeTurn() {
        guard let turn = nativeTurn else { return }
        nativeTurn = nil
        turn.observations.removeAll()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if os(macOS)
        turn.viewport?.opacity = 1
        turn.cover.removeFromSuperlayer()
        #else
        turn.cover.removeFromSuperview()
        #endif
        CATransaction.commit()
    }

    private func freezeViewport(_ source: CALayer) -> CALayer {
        let copy = CALayer()
        copy.bounds = source.bounds
        copy.anchorPoint = source.anchorPoint
        copy.position = source.position
        copy.transform = source.transform
        copy.sublayerTransform = source.sublayerTransform
        #if os(macOS)
        // A native page can reverse the document's coordinate system even
        // when its own isGeometryFlipped flag is false.
        copy.isGeometryFlipped = source.contentsAreFlipped() != (source.superlayer?.contentsAreFlipped() ?? false)
        #else
        copy.isGeometryFlipped = source.isGeometryFlipped
        #endif
        copy.masksToBounds = source.masksToBounds
        copy.zPosition = source.zPosition
        copy.opacity = source.opacity
        copy.backgroundColor = source.backgroundColor
        copy.minificationFilter = source.minificationFilter
        copy.magnificationFilter = source.magnificationFilter
        copy.contentsScale = source.contentsScale
        copy.contentsGravity = source.contentsGravity
        copy.contentsRect = source.contentsRect
        copy.contents = source.contents
        #if os(macOS)
        copy.compositingFilter = source.compositingFilter
        #endif
        for child in source.sublayers ?? [] where !child.isHidden && child.opacity > 0 {
            copy.addSublayer(freezeViewport(child))
        }
        return copy
    }

    // Only track visible, device-scale tile surfaces. Leave arbitrary annotation
    // layers alone, and fall back to native display on unfamiliar layer layouts.
    private func visibleNativeTiles() -> [CALayer] {
        #if os(macOS)
        guard let host = documentView, let root = host.layer else { return [] }
        let visible = host.visibleRect
        let scale = host.convertToBacking(CGSize(width: 1, height: 1)).width
        #else
        guard let host = documentView else { return [] }
        let root = host.layer
        let visible = host.convert(bounds, from: self).intersection(host.bounds)
        let scale = scaleFactor * traitCollection.displayScale
        #endif
        var tiles: [CALayer] = []
        func inspect(_ layer: CALayer) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            if let children = layer.sublayers, !children.isEmpty {
                for child in children { inspect(child) }
                return
            }
            let side = layer.bounds.width * layer.contentsScale
            guard layer.minificationFilter == .nearest,
                  abs(layer.bounds.width - layer.bounds.height) < 0.001, side >= 256,
                  abs(side - exp2(log2(side).rounded())) < 0.01,
                  abs(layer.contentsScale - scale) < 0.001,
                  layer.convert(layer.bounds, to: root).intersects(visible) else { return }
            tiles.append(layer)
        }
        #if os(macOS)
        for child in host.subviews where child.frame.intersects(visible) {
            if let layer = child.layer { inspect(layer) }
        }
        #else
        // A sliver of the preceding page may already have sharp tiles while
        // the destination still has only a preview. Check each paper separately.
        if usesStablePageTurns, let document, let current = readingCurrentPage,
           let pages = spreadPages(containing: current) {
            for index in pages {
                guard let page = document.page(at: index) else { continue }
                let paper = host.convert(super.convert(page.bounds(for: displayBox), from: page), from: self)
                guard paper.intersects(visible) else { continue }
                let count = tiles.count
                for child in host.subviews where paper.contains(CGPoint(x: child.frame.midX, y: child.frame.midY)) {
                    inspect(child.layer)
                }
                if tiles.count == count { return [] }
            }
        } else {
            for child in host.subviews where child.frame.intersects(visible) { inspect(child.layer) }
        }
        #endif
        return tiles
    }

    private func checkNativeTurn(_ turn: NativeTurn) {
        guard nativeTurn === turn else { return }
        let tiles = visibleNativeTiles()
        let pending = tiles.filter { $0.contents == nil }
        #if os(macOS)
        guard let root = documentView?.layer, let clip = scrollView?.contentView,
              clip.layer === turn.viewport, clip.bounds == turn.bounds else {
            finishNativeTurn()
            return
        }
        #else
        guard let root = documentView?.layer, bounds == turn.bounds, window != nil else {
            finishNativeTurn()
            return
        }
        #endif
        turn.observations.removeAll()
        let changed: @Sendable () -> Void = { [weak self, weak turn] in
            Task { @MainActor in
                if let turn { self?.checkNativeTurn(turn) }
            }
        }
        // On a long jump PDFKit can attach empty page views and then insert
        // tile containers in a separate transaction. A transaction completing
        // does not mean the destination is drawable. Observe insertion itself.
        if tiles.isEmpty {
            func observeInsertion(_ layer: CALayer) {
                turn.observations.append(layer.observe(\.sublayers) { _, _ in changed() })
                for child in layer.sublayers ?? [] where !child.isHidden {
                    observeInsertion(child)
                }
            }
            observeInsertion(root)
            return
        }
        guard !pending.isEmpty else { finishNativeTurn(); return }
        turn.observations.append(root.observe(\.sublayers) { _, _ in changed() })
        for tile in pending {
            turn.observations.append(tile.observe(\.contents) { _, _ in changed() })
        }
        for parent in Set(pending.compactMap(\.superlayer)) {
            turn.observations.append(parent.observe(\.sublayers) { _, _ in changed() })
        }
    }

    #if os(macOS)
    private func publishNativeTurn(_ cover: CALayer, clip: NSClipView) {
        guard let layer = clip.layer, let parent = layer.superlayer, layer.opacity == 1 else { return }
        let turn = NativeTurn(cover: cover, clip: clip)
        nativeTurn = turn
        cover.masksToBounds = true
        cover.zPosition = layer.zPosition + 1
        parent.addSublayer(cover)
        layer.opacity = 0
        checkNativeTurn(turn)
    }

    private func stepNativePage(_ page: PDFPage) {
        let clip = scrollView?.contentView
        // Only enter the handoff for a viewport already using native tiles.
        // Untiled renderers and offscreen windows keep normal PDFKit behavior.
        let cover = nativeTurn?.cover ?? (window?.isVisible == true && !visibleNativeTiles().isEmpty
            ? clip?.layer.map(freezeViewport) : nil)
        finishNativeTurn()
        go(to: page)
        if fitMode == .width, fitWidthBeforeSidebarResize == nil {
            alignRestoredPage(page, at: nil)
        }
        layoutSubtreeIfNeeded()
        alignSpreads()
        documentView?.displayIfNeeded()
        if let cover, let clip { publishNativeTurn(cover, clip: clip) }
    }
    #else
    private func frozenNativeViewport() -> UIView? {
        if let cover = nativeTurn?.cover { return cover }
        guard window != nil, !bounds.isEmpty, !visibleNativeTiles().isEmpty else { return nil }
        // A UIKit snapshot can expose the incoming PDFKit preview on a rapid
        // reversal. Retain the outgoing tile contents before changing pages.
        let cover = UIView(frame: bounds)
        cover.clipsToBounds = true
        let frozen = freezeViewport(layer)
        frozen.frame = cover.bounds
        cover.layer.addSublayer(frozen)
        return cover
    }

    private func stepNativePage(_ page: PDFPage, viewport: PDFPageTurnViewport?) {
        let cover = frozenNativeViewport()
        finishNativeTurn()
        UIView.performWithoutAnimation {
            go(toReaderPage: page, viewport: viewport)
            layoutIfNeeded()
            alignSpreads()
        }
        guard let cover, let host = superview, page.document === document else { return }
        cover.frame = convert(bounds, to: host)
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        host.insertSubview(cover, aboveSubview: self)
        let turn = NativeTurn(cover: cover, bounds: bounds)
        nativeTurn = turn
        // One input burst can visit cached intermediate pages synchronously.
        // Keep the original cover until navigation has settled on the last one.
        Task { @MainActor [weak self, weak turn] in
            if let turn { self?.checkNativeTurn(turn) }
        }
    }

    #endif

    func go(toAdjacentReaderPage page: PDFPage, viewport: PDFPageTurnViewport?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        #if os(macOS)
        if displayMode.readerIsContinuous {
            steppedContinuousPage = page
            prepareNavigation { stepNativePage(page) }
            return
        }
        #else
        if traitCollection.userInterfaceIdiom == .pad, !landingDrag {
            stepNativePage(page, viewport: viewport)
            return
        }
        #endif
        go(toReaderPage: page, viewport: viewport)
        #if os(iOS)
        alignSpreads()
        #endif
    }

    func go(toReaderPage page: PDFPage, viewport: PDFPageTurnViewport? = nil) {
        finishNativeTurn()
        #if os(macOS)
        if displayMode.readerIsContinuous {
            fitWidthIfNeeded(on: page)
            prepareNavigation { go(to: page) }
            return
        }
        #endif
        #if os(iOS)
        if usesStablePageTurns, !isFitting, page.document === document {
            cancelPageTurnDrag()
            if let viewport {
                fitMode = nil
                fixedReadingViewport = (page, viewport)
            } else {
                fixedReadingViewport = nil
            }
            isFitting = true
            defer { isFitting = false }
            prepareNavigation {
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    defer { CATransaction.commit() }
                    if viewport == nil, let scale = fittedScale(for: page) {
                        applyFittedScale(boundedScale(scale))
                    }
                    if scrollView == nil || viewport == nil { layoutIfNeeded() }
                    guard let scroll = scrollView else { return }
                    continuousPage = page
                    moveToPageOffset(pageOffset(for: page, in: scroll, viewport: viewport), in: scroll)
                }
            }
            return
        }
        if viewport == nil {
            fixedReadingViewport = nil
            cancelPageTurnDrag()
        }
        #endif
        guard !isFitting, let scale = fittedScale(for: page) else {
            prepareNavigation { go(to: page) }
            return
        }
        isFitting = true
        defer { isFitting = false }
        prepareNavigation {
            applyFittedScale(scale)
            go(to: page)
        }
    }

    private func applyFittedScale(_ scale: CGFloat) {
        guard needsFittedScale(scale) else { return }
        autoScales = false
        scaleFactor = scale
    }

    private func needsFittedScale(_ scale: CGFloat) -> Bool {
        autoScales || abs(scale - scaleFactor) > 0.0001
    }

    private func boundedScale(_ scale: CGFloat) -> CGFloat {
        min(maxScaleFactor, max(minScaleFactor, scale))
    }

    func fittedScale(for page: PDFPage) -> CGFloat? {
        guard let fitMode else { return nil }
        var viewport = fitViewportSize
        #if os(macOS)
        if let fitWidthBeforeSidebarResize {
            viewport.width = fitWidthBeforeSidebarResize
        } else if usesSidebarWidthForFit {
            viewport.width = readingSidebarInsets.visibleWidth(in: viewport.width)
        }
        if displayMode.readerIsContinuous && !displayMode.readerShowsSpread {
            let box = page.bounds(for: displayBox)
            let size = page.rotation.isMultiple(of: 180) ? box.size : CGSize(width: box.height, height: box.width)
            return fitMode.factor(current: 1, row: size, viewport: viewport).map(boundedScale)
        }
        #endif
        #if os(iOS)
        if continuousReadingMode == .singlePage {
            // In horizontal continuous mode PDFKit's row spans the entire document.
            let box = page.bounds(for: displayBox)
            let size = page.rotation.isMultiple(of: 180)
                ? box.size : CGSize(width: box.height, height: box.width)
            return fitMode.factor(current: 1, row: size, viewport: viewport).map(boundedScale)
        }
        #endif
        // PDFKit reserves two fixed columns even on a portrait pair or a lone cover.
        // Fitting just the visible paper would clip wider pages on the next turn.
        var row = rowSize(for: page)
        if displayMode == .twoUpContinuous, fitMode == .page, let document, scaleFactor > 0 {
            row.height = max(row.height, tallestSpread(in: document) * scaleFactor)
        }
        guard let factor = fitMode.factor(current: scaleFactor, row: row, viewport: viewport)
        else { return nil }
        return boundedScale(factor)
    }

    // Keep one scale for buffered turns, including a landscape pair followed by portrait pages.
    private func tallestSpread(in document: PDFDocument) -> CGFloat {
        let count = document.pageCount
        if spreadDocument === document, let cached = spreadHeight, cached.count == count,
           cached.box == displayBox { return cached.height }
        var height: CGFloat = 0
        for index in 0..<count {
            guard let page = document.page(at: index) else { continue }
            let box = page.bounds(for: displayBox)
            height = max(height, page.rotation.isMultiple(of: 180) ? box.height : box.width)
        }
        if displaysPageBreaks { height += pageBreakMargins.top + pageBreakMargins.bottom }
        spreadDocument = document
        spreadHeight = (count, displayBox, height)
        return height
    }

    private var fitViewportSize: CGSize {
        #if os(macOS)
        if let clip = scrollView?.contentView { return convert(clip.bounds, from: clip).size }
        #else
        if let scrollView { return convert(scrollView.bounds, from: scrollView).size }
        #endif
        return bounds.size
    }

    override func zoomIn(_ sender: Any?) {
        #if os(macOS)
        if scaleFactor < maxScaleFactor { setReadingZoom(scaleFactor * Self.zoomStep) }
        #else
        beginManualZoom()
        super.zoomIn(sender)
        #endif
    }

    override func zoomOut(_ sender: Any?) {
        #if os(macOS)
        if scaleFactor > minScaleFactor { setReadingZoom(scaleFactor / Self.zoomStep) }
        #else
        beginManualZoom()
        super.zoomOut(sender)
        #endif
    }

    override func perform(_ action: PDFAction) {
        switch action {
        case let link as PDFActionGoTo:
            go(to: link.destination)
        case let link as PDFActionURL:
            openWebLink(link.url)
        case let named as PDFActionNamed:
            switch named.name {
            case .zoomIn:
                zoomIn(nil)
            case .zoomOut:
                zoomOut(nil)
            case .nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward:
                // Recreate the permitted navigation action without carrying a document's chained actions.
                super.perform(PDFActionNamed(name: named.name))
            default:
                break
            }
        default:
            break
        }
    }

    override func go(to destination: PDFDestination) {
        guard let document, let target = destination.page, target.document === document,
              (0..<document.pageCount).contains(document.index(for: target)) else { return }
        if follow(destination) { return }
        #if os(iOS)
        if usesStablePageTurns { continuousPage = target }
        #endif
        super.go(to: destination)
        #if os(iOS)
        constrainPageOffset()
        #endif
    }

    override func go(to rect: CGRect, on page: PDFPage) {
        #if os(iOS)
        if usesStablePageTurns, page.document === document { continuousPage = page }
        #endif
        super.go(to: rect, on: page)
        #if os(iOS)
        constrainPageOffset()
        #endif
    }

    private func openWebLink(_ url: URL?) {
        guard !isAppNavigation, let url, ExternalLink.isWebURL(url) else { return }
        openExternalLink?(url)
    }

    func observePositionScroll(_ enabled: Bool) {
        if !enabled { finishNativeTurn() }
        if !enabled { stopScrollFrames() }
        observesPositionScroll = enabled
        bindPositionScroll()
        #if os(macOS)
        if !enabled { pageBuffer.reset() }
        #endif
    }

    private func bindPositionScroll() {
        let next = observesPositionScroll ? scrollView : nil
        if positionScrollView !== next {
            #if os(macOS)
            positionScrollerObservations.removeAll()
            if let previous = positionScrollView {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: previous.contentView)
                previous.hasVerticalScroller = nativeVerticalIndicator
                previous.hasHorizontalScroller = nativeHorizontalIndicator
            }
            #else
            positionScrollObservations.removeAll()
            positionScrollView?.showsVerticalScrollIndicator = nativeVerticalIndicator
            #endif
            positionScrollView = next
            if let next {
                #if os(macOS)
                nativeVerticalIndicator = next.hasVerticalScroller
                nativeHorizontalIndicator = next.hasHorizontalScroller
                positionScrollerObservations = [
                    next.observe(\.hasHorizontalScroller, options: [.new]) { [weak self] _, change in
                        if change.newValue == true { self?.hideNativePositionScrollers() }
                    },
                    next.observe(\.hasVerticalScroller, options: [.new]) { [weak self] _, change in
                        if change.newValue == true { self?.hideNativePositionScrollers() }
                    }
                ]
                next.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(positionBoundsChanged),
                                                       name: NSView.boundsDidChangeNotification, object: next.contentView)
                #else
                nativeVerticalIndicator = next.showsVerticalScrollIndicator
                next.showsVerticalScrollIndicator = false
                positionScrollObservations = [
                    next.observe(\.contentOffset) { [weak self] _, _ in self?.positionScrollChangedFromUIKit() },
                    next.observe(\.contentSize) { [weak self] _, _ in self?.positionScrollChangedFromUIKit() }
                ]
                #endif
            }
        }
        #if os(macOS)
        hideNativePositionScrollers()
        #endif
        schedulePositionUpdate()
    }

    #if os(macOS)
    // PDFKit can re-enable its scrollers when a continuous row or fit is laid out.
    private nonisolated func hideNativePositionScrollers() {
        Task { @MainActor [weak self] in
            guard let scroll = self?.positionScrollView else { return }
            if scroll.hasVerticalScroller { scroll.hasVerticalScroller = false }
            if scroll.hasHorizontalScroller { scroll.hasHorizontalScroller = false }
        }
    }

    @objc private func positionBoundsChanged() {
        if let turn = nativeTurn, positionScrollView?.contentView.bounds != turn.bounds { finishNativeTurn() }
        if displayMode == .twoUpContinuous { alignSpreads() }
        schedulePositionUpdate()
    }
    #else
    private nonisolated func positionScrollChangedFromUIKit() {
        if Thread.isMainThread { MainActor.assumeIsolated { schedulePositionUpdate() } }
        else { Task { @MainActor [weak self] in self?.schedulePositionUpdate() } }
    }
    #endif

    private func schedulePositionUpdate() {
        #if os(iOS)
        if scrollView?.isDragging == true || isZoomingReadingViewport { finishNativeTurn() }
        if displayMode == .twoUpContinuous { alignSpreads() }
        guard !isDraggingPageTurn else { return }
        constrainPageOffset()
        if let scrollView, scrollView.isDragging || scrollView.isDecelerating {
            updatePageDrag()
        }
        #endif
        guard observesPositionScroll, window != nil else { return }
        scrollFrames.schedule()
        guard scrollTask == nil else { return }
        scrollTask = Task { @MainActor [weak self] in
            await PDFDisplayClock().run(in: self?.window, interactive: true) { [weak self] target in
                self?.updateScrollFrame(at: target) == true
            }
        }
    }

    private func updateScrollFrame(at target: CFTimeInterval) -> Bool {
        let frame = scrollFrames.next(at: target)
        if !frame.redraw { scrollTask = nil }
        publishScrollFrame(redraw: frame.redraw, capture: frame.capture)
        return frame.redraw
    }

    private func publishScrollFrame(redraw: Bool, capture: Bool) {
        #if os(iOS)
        guard !isDraggingPageTurn else { return }
        #else
        if redraw { updateAnnotationSurface(redraw: false) }
        #endif
        // Sample the live viewport, including on the first idle frame. Never
        // replay an old location after a page jump or a document change.
        if capture {
            NotificationCenter.default.post(name: Self.readingScrollCapture, object: self)
        }
        guard redraw else { return }
        NotificationCenter.default.post(name: Self.readingViewportDidChange, object: self)
        #if os(macOS)
        if fitMode == .width, pendingRestore == nil, !isFitting,
           steppedContinuousPage == nil, let page = readingFocusPage {
            if page !== currentFitReference { fitWidthIfNeeded(on: page) }
            if fitWidthBeforeSidebarResize == nil { alignRestoredPage(page, at: nil) }
        }
        refreshViewportHover?()
        #endif
    }

    var positionScrollMetrics: PDFScrollMetrics? {
        guard readingDisplayMode.readerIsContinuous, let scrollView else { return nil }
        let axis = positionScrollAxis(in: scrollView)
        guard axis.hasTravel else { return nil }
        return .init(fraction: axis.position(from: positionScrollOffset(in: scrollView)), visibleFraction: axis.visibleFraction)
    }

    private func positionScrollOffset(in scrollView: ReaderPDFNativeScrollView) -> CGFloat {
        #if os(macOS)
        scrollView.contentView.bounds.minY
        #else
        scrollView.contentOffset.y
        #endif
    }

    func scrollToPositionFraction(_ fraction: Double) {
        guard readingDisplayMode.readerIsContinuous, let scrollView,
              let y = positionScrollAxis(in: scrollView).offset(at: fraction) else { return }
        #if os(macOS)
        let clip = scrollView.contentView
        guard abs(clip.bounds.minY - y) > 0.25 else { return }
        let target = CGPoint(x: clip.bounds.minX, y: y)
        clip.scroll(to: target)
        scrollView.reflectScrolledClipView(clip)
        #else
        guard abs(scrollView.contentOffset.y - y) > 0.25 else { return }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
        #endif
        schedulePositionUpdate()
    }

    private func positionScrollAxis(in scrollView: ReaderPDFNativeScrollView) -> PDFScrollAxis {
        #if os(macOS)
        let clip = scrollView.contentView
        let bounds = clip.bounds
        let document = clip.documentRect
        var low = bounds
        var high = bounds
        low.origin.y = document.minY
        high.origin.y = max(document.minY, document.maxY - bounds.height)
        let lower = clip.constrainBoundsRect(low).minY
        let upper = clip.constrainBoundsRect(high).minY
        return .init(start: clip.isFlipped ? lower : upper, end: clip.isFlipped ? upper : lower, viewport: bounds.height)
        #else
        if usesStablePageTurns, let page = readingCurrentPage {
            return pageAxes(for: page, in: scrollView).vertical
        }
        let inset = scrollView.adjustedContentInset
        let viewport = scrollView.bounds.height
        return .init(start: -inset.top, end: max(-inset.top, scrollView.contentSize.height - viewport + inset.bottom),
                     viewport: viewport)
        #endif
    }

    func scrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard readingDisplayMode.readerIsContinuous else { return nil }
        return readingScrollPosition(fingerprint: fingerprint)
    }

    func readingScrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard let scrollView else { return nil }
        #if os(macOS)
        let viewport = scrollView.contentView.bounds
        let offset = viewport.origin
        #else
        let viewport = scrollView.bounds
        let offset = scrollView.contentOffset
        #endif
        return .init(offset: offset, size: viewport.size, scale: scaleFactor, layout: readingDisplayMode, fingerprint: fingerprint)
    }

    func restoreScroll(_ position: ReaderPDFJumpHistory.Viewport.ScrollPosition, fingerprint: String) -> Bool {
        guard let current = readingScrollPosition(fingerprint: fingerprint), let scrollView,
              current.hasSameGeometry(as: position) else { return false }
        #if os(macOS)
        scrollView.contentView.scroll(to: position.offset)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        #else
        scrollView.setContentOffset(position.offset, animated: false)
        #endif
        return true
    }

    func visibleBookmarkCorners(size: CGSize) -> [Int: CGRect] {
        guard let document else { return [:] }
        let viewport = readingViewport
        #if os(macOS)
        let flipped = isFlipped
        #else
        let flipped = true
        #endif
        let visibleTop = flipped ? viewport.minY : bounds.maxY - viewport.maxY
        let visible = CGRect(x: viewport.minX, y: visibleTop, width: viewport.width, height: viewport.height)
        return visiblePages.reduce(into: [:]) { corners, page in
            let paper = convert(page.bounds(for: displayBox), from: page).standardized
            let top = flipped ? paper.minY : bounds.maxY - paper.maxY
            let marker = CGRect(x: paper.maxX - size.width - 8, y: top, width: size.width, height: size.height)
            guard marker.minX >= paper.minX, marker.height <= paper.height, visible.contains(marker) else { return }
            corners[document.index(for: page)] = marker
        }
    }

    struct ComparisonViewport {
        let pageIndex: Int
        let scale: CGFloat
        let pageAnchor: UnitPoint
        let viewportAnchor: UnitPoint
    }

    var comparisonViewport: ComparisonViewport? {
        guard window != nil, !isFitting, pendingRestore == nil, let document, !document.isLocked,
              let page = readingFocusPage, page.document === document, scaleFactor.isFinite, scaleFactor > 0 else { return nil }
        let viewport = readingViewport
        let paper = convert(page.bounds(for: displayBox), from: page).standardized
        let visible = viewport.intersection(paper)
        guard !visible.isEmpty else { return nil }
        let anchor = CGPoint(x: visible.midX, y: visible.midY)
        return .init(pageIndex: document.index(for: page), scale: scaleFactor,
                     pageAnchor: .init(x: (anchor.x - paper.minX) / paper.width, y: (anchor.y - paper.minY) / paper.height),
                     viewportAnchor: .init(x: (anchor.x - viewport.minX) / viewport.width,
                                           y: (anchor.y - viewport.minY) / viewport.height))
    }

    func applyComparisonViewport(_ viewport: ComparisonViewport) {
        guard window != nil, pendingRestore == nil, let document, !document.isLocked, document.pageCount > 0,
              let page = document.page(at: min(viewport.pageIndex, document.pageCount - 1)) else { return }
        beginManualZoom()
        let scale = boundedScale(viewport.scale)
        prepareNavigation {
            if needsFittedScale(scale) {
                applyFittedScale(scale)
                layoutReadingViewport()
            }
            #if os(iOS)
            if usesStablePageTurns, readingCurrentPage !== page {
                go(toReaderPage: page)
                layoutReadingViewport()
            } else if !usesStablePageTurns, !displayMode.readerIsContinuous,
                      !visiblePages.contains(where: { $0 === page }) {
                go(to: page)
                layoutReadingViewport()
            }
            #else
            if (usesStablePageTurns && readingCurrentPage !== page)
                || (!displayMode.readerIsContinuous && !visiblePages.contains(where: { $0 === page })) {
                go(toReaderPage: page)
                layoutReadingViewport()
            }
            #endif
            guard let scrollView else { return }
            #if os(macOS)
            let clip = scrollView.contentView
            let paper = clip.convert(convert(page.bounds(for: displayBox), from: page), from: self).standardized
            let bounds = clip.bounds
            guard !paper.isEmpty, !bounds.isEmpty else { return }
            let y = clip.isFlipped == isFlipped ? viewport.pageAnchor.y : 1 - viewport.pageAnchor.y
            let viewportY = clip.isFlipped == isFlipped ? viewport.viewportAnchor.y : 1 - viewport.viewportAnchor.y
            let target = CGRect(x: paper.minX + paper.width * viewport.pageAnchor.x - bounds.width * viewport.viewportAnchor.x,
                                y: paper.minY + paper.height * y - bounds.height * viewportY,
                                width: bounds.width, height: bounds.height)
            let offset = clip.constrainBoundsRect(target).origin
            guard abs(offset.x - bounds.minX) > 0.25 || abs(offset.y - bounds.minY) > 0.25 else { return }
            clip.scroll(to: offset)
            scrollView.reflectScrolledClipView(clip)
            #else
            let paper = scrollView.convert(convert(page.bounds(for: displayBox), from: page), from: self).standardized
            let bounds = scrollView.bounds
            guard !paper.isEmpty, !bounds.isEmpty else { return }
            let inset = scrollView.adjustedContentInset
            let limitX = max(-inset.left, scrollView.contentSize.width - bounds.width + inset.right)
            let limitY = max(-inset.top, scrollView.contentSize.height - bounds.height + inset.bottom)
            let x = paper.minX + paper.width * viewport.pageAnchor.x - bounds.width * viewport.viewportAnchor.x
            let y = paper.minY + paper.height * viewport.pageAnchor.y - bounds.height * viewport.viewportAnchor.y
            let offset = CGPoint(x: min(limitX, max(-inset.left, x)), y: min(limitY, max(-inset.top, y)))
            guard abs(offset.x - bounds.minX) > 0.25 || abs(offset.y - bounds.minY) > 0.25 else { return }
            if usesStablePageTurns {
                moveToPageOffset(offset, in: scrollView)
                constrainPageOffset()
            } else {
                scrollView.setContentOffset(offset, animated: false)
            }
            #endif
        }
    }

    #if os(macOS)
    static let readingBackgroundColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.08, green: 0.08, blue: 0.08, alpha: 1)
            : NSColor(srgbRed: 0.94, green: 0.94, blue: 0.94, alpha: 1)
    }

    private var scrollView: NSScrollView? { documentView?.enclosingScrollView }
    // Match the PDFKit macOS Zoom In / Zoom Out interval.
    private static let zoomStep = pow(CGFloat(2), 0.25)

    private struct ViewportAnchor {
        let page: PDFPage
        let point: CGPoint
    }

    var sidebarPageBounds: CGRect? {
        let viewport = readingViewport
        let center = readingZoomCenter(in: viewport, offset: readingSidebarOffset)
        guard let page = page(for: center, nearest: false) ?? readingFocusPage else { return nil }
        return sidebarPageBounds(containing: page)
    }

    private func fitWidthIfNeeded(on page: PDFPage) {
        guard fitMode == .width, displayMode.readerIsContinuous, !isFitting,
              page.document === document, let scale = fittedScale(for: page) else { return }
        fitReferencePage = page
        guard needsFittedScale(scale) else { return }
        // Preserve the point under the viewport center across a row-size change.
        let center = CGPoint(x: readingViewport.midX, y: readingViewport.midY)
        let anchor = viewportAnchor(at: center)
        isFitting = true
        defer { isFitting = false }
        prepareNavigation {
            applyFittedScale(scale)
            layoutReadingViewport()
            if let anchor, anchor.page === page { position(anchor, at: center) }
            alignRestoredPage(page, at: nil)
        }
    }

    // Continuous PDFKit documents use the widest row for horizontal scrolling.
    // Limit only the initial restoration to the target row, leaving manual pans alone.
    func alignRestoredPage(_ page: PDFPage, at point: ReaderPDFPagePoint?) {
        guard displayMode.readerIsContinuous, let scrollView,
              let row = sidebarPageBounds(containing: page) else { return }
        let clip = scrollView.contentView
        let paper = clip.convert(row, from: self).standardized
        var target = clip.bounds
        guard !target.isEmpty, !paper.isEmpty else { return }
        if let point, readingRegion(for: point, on: page) != nil {
            let center = clip.convert(convert(CGPoint(x: point.x, y: point.y), from: page), from: self)
            target.origin = CGPoint(x: center.x - target.width / 2, y: center.y - target.height / 2)
        }
        if paper.width <= target.width {
            target.origin.x = paper.midX - target.width / 2
        } else {
            target.origin.x = min(max(target.minX, paper.minX), paper.maxX - target.width)
        }
        let origin = clip.constrainBoundsRect(target).origin
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    func revealLeadingEdge(of row: CGRect) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let bounds = clip.bounds
        let x = clip.convert(row, from: self).minX
        let offset = clip.constrainBoundsRect(bounds.offsetBy(dx: x - bounds.minX, dy: 0)).origin
        guard abs(offset.x - bounds.minX) > 0.25 else { return }
        clip.scroll(to: CGPoint(x: offset.x, y: bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func sidebarPageBounds(containing page: PDFPage) -> CGRect? {
        guard let document, page.document === document else { return nil }
        let index = document.index(for: page)
        let stops = PDFPageStops(pageCount: document.pageCount, spread: displayMode.readerShowsSpread,
                                       cover: displaysAsBook)
        guard let range = stops.pages(containing: index) else { return nil }
        let row = range.compactMap { document.page(at: $0) }.reduce(CGRect.null) { bounds, page in
            bounds.union(convert(page.bounds(for: displayBox), from: page).standardized)
        }
        return row.isEmpty || row.isInfinite ? nil : row
    }

    private func viewportAnchor(at point: CGPoint) -> ViewportAnchor? {
        guard let page = page(for: point, nearest: false) ?? readingFocusPage,
              page.document === document else { return nil }
        let paper = convert(page.bounds(for: displayBox), from: page).standardized
        let anchor = CGPoint(x: min(paper.maxX, max(paper.minX, point.x)),
                             y: min(paper.maxY, max(paper.minY, point.y)))
        return .init(page: page, point: convert(anchor, to: page))
    }

    private func position(_ anchor: ViewportAnchor, at point: CGPoint) {
        guard anchor.page.document === document, let scrollView else { return }
        let clip = scrollView.contentView
        let actual = clip.convert(convert(anchor.point, from: anchor.page), from: self)
        let target = clip.convert(point, from: self)
        let bounds = clip.bounds
        let offset = clip.constrainBoundsRect(bounds.offsetBy(dx: actual.x - target.x, dy: actual.y - target.y)).origin
        guard abs(offset.x - bounds.minX) > 0.25 || abs(offset.y - bounds.minY) > 0.25 else { return }
        clip.scroll(to: offset)
        scrollView.reflectScrolledClipView(clip)
    }

    // Keep zoom local to this device and stable across edited PDF revisions.
    func saveReadingZoom(for book: ReaderBookGeneration, defaults: UserDefaults = .standard) {
        let key = "reader.pdf.zoom." + book.key
        switch fitMode {
        case .width: defaults.removeObject(forKey: key)
        case .page: defaults.set("page", forKey: key)
        case nil:
            guard !autoScales, scaleFactor.isFinite, scaleFactor > 0 else { return }
            defaults.set(Double(scaleFactor), forKey: key)
        }
    }

    func restoreReadingZoom(for book: ReaderBookGeneration, defaults: UserDefaults = .standard) {
        let value = defaults.object(forKey: "reader.pdf.zoom." + book.key)
        if let scale = value as? Double, scale.isFinite, scale > 0 {
            setReadingZoom(CGFloat(scale))
        } else {
            fit(value as? String == "page" ? .page : .width)
        }
    }

    func setReadingZoom(_ scale: CGFloat) {
        guard scale.isFinite, scale > 0 else { return }
        let viewport = readingViewport
        let center = readingZoomCenter(in: viewport, offset: readingSidebarOffset)
        let anchor = viewport.isEmpty ? nil : viewportAnchor(at: center)
        let target = boundedScale(scale)
        let changesScale = autoScales || target != scaleFactor
        beginManualZoom()
        autoScales = false
        if changesScale { scaleFactor = target }
        guard changesScale, let anchor else { return }
        layoutReadingViewport()
        if !displayMode.readerIsContinuous && !visiblePages.contains(where: { $0 === anchor.page }) {
            prepareNavigation { go(to: anchor.page) }
            layoutReadingViewport()
        }
        let resized = readingViewport
        let pageWidth = sidebarPageBounds(containing: anchor.page)?.width ?? resized.width
        let centerAfterZoom = pageWidth >= resized.width
            ? readingZoomCenter(in: resized, offset: 0)
            : CGPoint(x: resized.midX, y: resized.midY)
        position(anchor, at: centerAfterZoom)
    }

    private func readingZoomCenter(in viewport: CGRect, offset: CGFloat) -> CGPoint {
        let left = min(bounds.maxX, bounds.minX + readingSidebarInsets.leading)
        let right = max(left, bounds.maxX - readingSidebarInsets.trailing)
        let x = (left + right) / 2 - offset
        return CGPoint(x: min(viewport.maxX, max(viewport.minX, x)), y: viewport.midY)
    }

    func updateReadingSidebar(_ insets: PDFSidebarInsets, offset: CGFloat) {
        if insets != readingSidebarInsets, fitMode != nil, fitWidthBeforeSidebarResize == nil {
            let width = fitViewportSize.width
            if width > 0 {
                fitWidthBeforeSidebarResize = usesSidebarWidthForFit ? readingSidebarInsets.visibleWidth(in: width) : width
            }
        }
        readingSidebarInsets = insets
        readingSidebarOffset = offset
    }

    override func setFrameSize(_ newSize: CGSize) {
        if preservesSidebarViewport, let lastLayout, let window, document != nil,
           abs(lastLayout.windowWidth - window.contentLayoutRect.width) < 1,
           abs(newSize.width - frame.width) > 0.5 {
            if sidebarResize == nil, pendingRestore == nil, !isFitting {
                // SwiftUI can move the containing view before resizing the PDF view.
                let viewport = readingViewport
                let oldViewport = lastLayout.viewport
                let newOrigin = convert(bounds, to: nil).minX
                let left = max(oldViewport.minX, newOrigin)
                let right = min(oldViewport.maxX, newOrigin + newSize.width)
                let sharedX = left < right ? (left + right) / 2 : oldViewport.midX
                let localX = viewport.minX + sharedX - oldViewport.minX
                sidebarResize = (viewportAnchor(at: CGPoint(x: localX, y: viewport.midY)),
                                 CGPoint(x: sharedX, y: oldViewport.midY), scaleFactor)
                if fitMode != nil, fitWidthBeforeSidebarResize == nil {
                    fitWidthBeforeSidebarResize = fitViewportSize.width
                }
                if autoScales { autoScales = false }
            }
        } else if let window, let lastLayout, abs(lastLayout.windowWidth - window.contentLayoutRect.width) >= 1 {
            fitWidthBeforeSidebarResize = nil
            sidebarResize = nil
        }
        super.setFrameSize(newSize)
    }

    func panZoomViewport(on page: PDFPage) -> CGRect? {
        guard let viewport = visibleReadingRect(on: page) else { return nil }
        let paper = convert(page.bounds(for: displayBox), from: page).standardized
        guard !paper.isEmpty, !viewport.intersection(paper).isEmpty else { return nil }
        let top = isFlipped ? viewport.minY - paper.minY : paper.maxY - viewport.maxY
        return CGRect(x: (viewport.minX - paper.minX) / paper.width, y: top / paper.height,
                      width: viewport.width / paper.width, height: viewport.height / paper.height)
    }

    func setPanZoomViewport(center: CGPoint, scale: CGFloat, on page: PDFPage) {
        guard let document, page.document === document, scale.isFinite, scale > 0 else { return }
        applyComparisonViewport(.init(pageIndex: document.index(for: page), scale: scale,
                                      pageAnchor: .init(x: center.x, y: isFlipped ? center.y : 1 - center.y),
                                      viewportAnchor: .center))
    }


    func scrollReadingLine(down: Bool, willNavigate: @escaping () -> Void) {
        // A menu key equivalent can arrive before SwiftUI updates the focused commands.
        if let editor = window?.firstResponder as? NSTextView, editor.isEditable {
            if down { editor.moveDown(nil) } else { editor.moveUp(nil) }
            return
        }
        guard let scrollView else { return }
        let distance = max(1, scrollView.verticalLineScroll)
        panReadingViewport(by: CGSize(width: 0, height: down ? -distance : distance), willNavigate: willNavigate)
    }

    // The hand tool receives window points. PDFKit scales the clip view's
    // bounds at high zoom, while keyboard steps already use clip coordinates.
    func panReadingViewport(from start: CGPoint, to end: CGPoint, willNavigate: (() -> Void)? = nil) {
        guard let clip = scrollView?.contentView else { return }
        // Quantize endpoints, not deltas. Fractional events then accumulate
        // without moving a nearest-filtered sheet across a half-pixel tie.
        let scale = window?.backingScaleFactor ?? 1
        func pixelAligned(_ point: CGPoint) -> CGPoint {
            let snapped = CGPoint(x: (point.x * scale).rounded() / scale,
                                  y: (point.y * scale).rounded() / scale)
            return clip.convert(snapped, from: nil)
        }
        let a = pixelAligned(start)
        let b = pixelAligned(end)
        guard a != b else { return }
        let delta = CGSize(width: b.x - a.x, height: clip.isFlipped ? b.y - a.y : a.y - b.y)
        panReadingViewport(by: delta, willNavigate: willNavigate)
    }

    func panReadingViewport(by delta: CGSize, willNavigate: (() -> Void)? = nil) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let target = clip.bounds.offsetBy(dx: -delta.width, dy: clip.isFlipped ? -delta.height : delta.height)
        let origin = clip.constrainBoundsRect(target).origin
        guard origin != clip.bounds.origin else { return }
        // Capture the baseline before PDFKit sends synchronous page-change notifications.
        willNavigate?()
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        finishNativeTurn()
        stopScrollFrames()
        if window != nil { schedulePositionUpdate() }
        pageBuffer.reset()
        window?.acceptsMouseMovedEvents = true
        lastLayout = nil
        sidebarResize = nil
        updateAnnotationSurface()
        scheduleRestoreIfLaidOut()
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if updateViewportCursor?(point) != true { super.cursorUpdate(with: event) }
    }

    override func mouseEntered(with event: NSEvent) {
        if isInMarkupMode, updateViewportCursor?(convert(event.locationInWindow, from: nil)) == true { return }
        super.mouseEntered(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if isInMarkupMode, updateViewportCursor?(convert(event.locationInWindow, from: nil)) == true { return }
        super.mouseMoved(with: event)
    }

    override func layout() {
        super.layout()
        alignSpreads()
        if let scrollView, scrollView.automaticallyAdjustsContentInsets {
            // Use the same full PDF viewport with the native toolbar shown or hidden.
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = NSEdgeInsetsZero
        }
        if let sidebarResize {
            self.sidebarResize = nil
            if pendingRestore == nil {
                applyFittedScale(sidebarResize.scale)
                if let anchor = sidebarResize.anchor {
                    position(anchor, at: convert(sidebarResize.windowPoint, from: nil))
                }
            }
        }
        if preservesSidebarViewport, let window, !readingViewport.isEmpty {
            lastLayout = (convert(readingViewport, to: nil), window.contentLayoutRect.width)
        }
        bindPositionScroll()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
    }
    #else
    var extendsUnderSystemBars = false

    var isRestoringPageScale: Bool {
        guard let viewport = currentFixedReadingViewport else { return false }
        return needsFittedScale(boundedScale(viewport.scale))
    }

    func distanceToPageGroupEdge(_ direction: PDFPanDirection) -> CGFloat? {
        guard usesStablePageTurns, direction.isHorizontal || !usesSpreadPageTurns,
              let scrollView, !isZoomingReadingViewport else { return nil }
        let axis = pageScrollAxis(in: scrollView, direction: direction)
        guard axis.hasTravel else { return 0 }
        let offset = direction.isHorizontal ? scrollView.contentOffset.x : scrollView.contentOffset.y
        return max(0, direction.advances ? axis.end - offset : offset - axis.start)
    }

    func panWithinPageGroup(_ direction: PDFPanDirection) -> Bool {
        guard let remaining = distanceToPageGroupEdge(direction), remaining > 1,
              let scroll = scrollView else { return false }
        let axis = pageScrollAxis(in: scroll, direction: direction)
        let distance = min(remaining, axis.viewport / 4)
        let delta = direction.advances ? distance : -distance
        var offset = scroll.contentOffset
        if direction.isHorizontal {
            offset.x = min(axis.end, max(axis.start, offset.x + delta))
        } else {
            offset.y = min(axis.end, max(axis.start, offset.y + delta))
        }
        scroll.setContentOffset(offset, animated: false)
        updatePageDrag()
        return true
    }

    func beginPageDrag() {
        finishNativeTurn()
        if usesSpreadPageTurns { spreadScrollY = scrollView?.contentOffset.y }
        guard usesStablePageTurns, !isZoomingReadingViewport, fitMode == nil,
              let page = readingCurrentPage, let viewport = pageTurnViewport else { return }
        fixedReadingViewport = (page, viewport)
    }

    func updatePageDrag() {
        guard !isDraggingPageTurn, !isFitting, !isZoomingReadingViewport,
              let viewport = currentFixedReadingViewport else { return }
        if needsFittedScale(boundedScale(viewport.scale)) {
            requestFitUpdate()
        } else if let current = pageTurnViewport {
            fixedReadingViewport?.viewport = current
        }
    }

    func viewportAfterHorizontalTurn(forward: Bool) -> PDFPageTurnViewport? {
        guard let viewport = pageTurnViewport else { return nil }
        return .init(scale: viewport.scale, horizontalFraction: forward ? 0 : 1,
                     verticalFraction: viewport.verticalFraction)
    }

    func beginPageTurnDrag(to destination: PDFPage, forward: Bool) -> Bool {
        guard usesStablePageTurns, !isDraggingPageTurn, !isZoomingReadingViewport,
              !isRestoringPageScale, let scroll = scrollView, !scroll.bounds.isEmpty,
              let document, !document.isLocked, destination.document === document,
              let origin = readingCurrentPage, let viewport = viewportAfterHorizontalTurn(forward: forward)
        else { return false }
        let start = scroll.contentOffset
        let end = pageOffset(for: destination, in: scroll, viewport: viewport)
        let travel = usesSpreadPageTurns ? end.y - start.y : end.x - start.x
        guard forward ? travel > 0 : travel < 0 else { return false }

        finishNativeTurn()
        let spread = usesSpreadPageTurns ? makeSpreadSlide(scale: viewport.scale, forward: forward) : nil
        if usesSpreadPageTurns, spread == nil { return false }
        pageTurnDrag = .init(origin: origin, destination: destination, viewport: viewport, scroll: scroll,
                             viewportSize: scroll.bounds.size, start: start, end: end,
                             nativePanWasEnabled: scroll.panGestureRecognizer.isEnabled, spread: spread)
        // Own the offset once the gesture crosses the page edge, including during release.
        scroll.panGestureRecognizer.isEnabled = false
        if scroll.isDecelerating || scroll.isScrollAnimating { scroll.stopScrollingAndZooming() }
        spreadSlideRequestedProgress = 0
        if spread != nil {
            clipsToBounds = true
            spreadSlideProgress = 0
            moveToPageOffset(end, in: scroll)
        } else {
            moveToPageOffset(start, in: scroll)
        }
        return true
    }

    private func makeSpreadSlide(scale: CGFloat, forward: Bool) -> SpreadSlide? {
        guard let host = superview, window != nil,
              let outgoing = snapshotView(afterScreenUpdates: false) else { return nil }
        let container = UIView(frame: convert(bounds, to: host))
        container.clipsToBounds = true
        container.isUserInteractionEnabled = false
        container.accessibilityElementsHidden = true
        outgoing.frame = container.bounds
        container.addSubview(outgoing)
        host.insertSubview(container, aboveSubview: self)
        let direction: CGFloat = forward ? -1 : 1
        return .init(container: container, outgoing: outgoing, direction: direction,
                     travel: bounds.width + Self.horizontalPageGap * scale,
                     clipsToBounds: clipsToBounds, sublayerTransform: layer.sublayerTransform)
    }

    func movePageTurnDrag(distance: CGFloat) {
        guard let drag = pageTurnDrag, pageTurnSettle == nil else { return }
        let progress = min(1, max(0, distance / (drag.spread?.travel ?? drag.viewportSize.width)))
        spreadSlideRequestedProgress = progress
        dragDirty = true
        guard dragFrameTask == nil else { return }
        dragFrameTask = Task { [weak self] in
            await PDFDisplayClock().run(in: self?.window) { [weak self] _ in
                guard let self else { return false }
                guard dragDirty else { dragFrameTask = nil; return false }
                dragDirty = false
                applyDragProgress()
                return true
            }
        }
    }

    private func applyDragProgress() {
        guard let drag = pageTurnDrag, pageTurnSettle == nil else { return }
        let progress = spreadSlideRequestedProgress
        if let spread = drag.spread {
            spreadSlideProgress = progress
            spread.move(progress, in: self)
        } else {
            moveToPageOffset(interpolatePageOffset(from: drag.start, to: drag.end, progress: progress), in: drag.scroll)
        }
    }

    func settlePageTurnDrag(completing: Bool, turned: @escaping (PDFPageTurnViewport) -> Void) {
        guard let drag = pageTurnDrag, pageTurnSettle == nil else { return }
        dragFrameTask?.cancel()
        dragFrameTask = nil
        let start = drag.scroll.contentOffset
        let end = completing ? drag.end : drag.start
        let initialFraction = spreadSlideProgress
        let finalFraction: CGFloat = completing ? 1 : 0
        let duration = completing ? 0.19 : 0.24
        let alreadyAtEnd = drag.spread == nil ? start == end : initialFraction == finalFraction
        if UIAccessibility.isReduceMotionEnabled || alreadyAtEnd {
            finishPageTurnDrag(at: end, turned: completing ? turned : nil)
            return
        }

        let releaseTime = CACurrentMediaTime()
        pageTurnSettle = Task { [weak self] in
            await PDFDisplayClock().run(in: self?.window) { [weak self] time in
                guard let self, let drag = pageTurnDrag else { return false }
                let elapsed = max(0, time - releaseTime) / duration
                if elapsed >= 1 {
                    finishPageTurnDrag(at: end, turned: completing ? turned : nil)
                    return false
                }
                let progress = CGFloat(1 - pow(1 - elapsed, 3))
                if let spread = drag.spread {
                    spread.move(initialFraction + (finalFraction - initialFraction) * progress, in: self)
                } else {
                    moveToPageOffset(interpolatePageOffset(from: start, to: end, progress: progress), in: drag.scroll)
                }
                return true
            }
        }
    }

    func cancelPageTurnDrag() {
        guard let drag = pageTurnDrag else { return }
        finishPageTurnDrag(at: drag.start, turned: nil)
    }

    private func finishPageTurnDrag(at offset: CGPoint, turned: ((PDFPageTurnViewport) -> Void)?) {
        guard let drag = pageTurnDrag else { return }
        dragFrameTask?.cancel()
        dragFrameTask = nil
        pageTurnSettle?.cancel()
        pageTurnSettle = nil
        let canLand = document === drag.origin.document && scrollView === drag.scroll
        let completing = canLand && turned != nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let spread = drag.spread {
            spread.restoreReader(self)
            spread.container.removeFromSuperview()
        }
        if drag.spread == nil, canLand { moveToPageOffset(offset, in: drag.scroll) }
        pageTurnDrag = nil
        drag.trace.finish(completing ? .released : .cancelled)
        if completing {
            // The gesture already moved the live PDF to this destination.
            // Capturing a pre-commit snapshot here would replay the outgoing page.
            landingDrag = true
            defer { landingDrag = false }
            turned?(drag.viewport)
        } else if drag.spread != nil, canLand {
            moveToPageOffset(offset, in: drag.scroll)
        }
        drag.scroll.panGestureRecognizer.isEnabled = drag.nativePanWasEnabled
        if let scrollView { updatePageMargins(in: scrollView) }
        schedulePositionUpdate()
    }

    private func interpolatePageOffset(from start: CGPoint, to end: CGPoint, progress: CGFloat) -> CGPoint {
        let scale = max(1, traitCollection.displayScale)
        return CGPoint(x: ((start.x + (end.x - start.x) * progress) * scale).rounded() / scale,
                       y: ((start.y + (end.y - start.y) * progress) * scale).rounded() / scale)
    }

    private func pageScrollAxis(in scroll: UIScrollView, direction: PDFPanDirection) -> PDFScrollAxis {
        direction.isHorizontal ? horizontalScrollAxis(in: scroll) : positionScrollAxis(in: scroll)
    }

    private func horizontalScrollAxis(in scroll: UIScrollView) -> PDFScrollAxis {
        if usesStablePageTurns, let page = readingCurrentPage {
            return pageAxes(for: page, in: scroll).horizontal
        }
        let inset = scroll.adjustedContentInset
        let width = scroll.bounds.width
        return .init(start: -inset.left, end: max(-inset.left, scroll.contentSize.width - width + inset.right),
                     viewport: width)
    }

    private func pageAxes(for page: PDFPage, in scroll: UIScrollView)
        -> (horizontal: PDFScrollAxis, vertical: PDFScrollAxis) {
        let rect = scroll.convert(pageGroupRect(for: page), from: self).standardized
        func axis(start: CGFloat, length: CGFloat, visible: CGFloat) -> PDFScrollAxis {
            let travel = max(0, length - visible)
            let origin = start + min(0, (length - visible) / 2)
            return .init(start: origin, end: origin + travel, viewport: visible)
        }
        return (axis(start: rect.minX, length: rect.width, visible: scroll.bounds.width),
                axis(start: rect.minY, length: rect.height, visible: scroll.bounds.height))
    }

    private func pageOffset(for page: PDFPage, in scroll: UIScrollView, viewport: PDFPageTurnViewport?) -> CGPoint {
        let axes = pageAxes(for: page, in: scroll)
        let pixelScale = max(1, traitCollection.displayScale)
        func offset(for axis: PDFScrollAxis, fraction: Double) -> CGFloat {
            axis.constrainedPixel(axis.offset(at: fraction) ?? axis.start, scale: pixelScale)
        }
        return CGPoint(x: offset(for: axes.horizontal, fraction: viewport?.horizontalFraction ?? 0),
                       y: offset(for: axes.vertical, fraction: viewport?.verticalFraction ?? 0))
    }

    private func moveToPageOffset(_ offset: CGPoint, in scroll: UIScrollView) {
        if usesSpreadPageTurns, !isDraggingPageTurn { spreadScrollY = offset.y }
        if abs(scroll.contentOffset.x - offset.x) > 0.1 || abs(scroll.contentOffset.y - offset.y) > 0.1 {
            scroll.setContentOffset(offset, animated: false)
        }
        updatePageMargins(in: scroll)
    }

    private func constrainPageOffset() {
        guard usesStablePageTurns, !isDraggingPageTurn, !isFitting, !isConstrainingPageOffset,
              let scroll = scrollView, let page = readingCurrentPage else { return }
        if isZoomingReadingViewport {
            spreadScrollY = nil
            updatePageMargins(in: scroll)
            return
        }
        isConstrainingPageOffset = true
        defer { isConstrainingPageOffset = false }
        let axes = pageAxes(for: page, in: scroll)
        let offset = scroll.contentOffset
        let y = usesSpreadPageTurns && !isAppNavigation && (scroll.isDragging || scroll.isDecelerating)
            ? spreadScrollY ?? offset.y : offset.y
        let scale = max(1, traitCollection.displayScale)
        func constrain(_ offset: CGFloat, _ axis: PDFScrollAxis) -> CGFloat {
            if !axis.hasTravel || offset < axis.start || offset > axis.end {
                return axis.constrainedPixel(offset, scale: scale)
            }
            return offset
        }
        moveToPageOffset(CGPoint(x: constrain(offset.x, axes.horizontal),
                                 y: constrain(y, axes.vertical)), in: scroll)
    }

    private func updatePageMargins(in scroll: UIScrollView) {
        guard usesStablePageTurns, let page = readingCurrentPage else { return }
        let displayedPage = pageTurnDrag.flatMap { $0.spread == nil ? nil : $0.destination } ?? page
        let paper = pageGroupRect(for: displayedPage)
        let visiblePaper = pageTurnDrag.flatMap { drag in
            drag.spread == nil ? paper.union(pageGroupRect(for: drag.destination)) : nil
        } ?? paper
        let viewport = convert(scroll.bounds, from: scroll).intersection(bounds)
        guard !viewport.isNull, !viewport.isEmpty else { return }

        let vertical = usesSpreadPageTurns
        let minEdge = vertical ? viewport.minY : viewport.minX
        let maxEdge = vertical ? viewport.maxY : viewport.maxX
        let paperStart = vertical ? visiblePaper.minY : visiblePaper.minX
        let paperEnd = vertical ? visiblePaper.maxY : visiblePaper.maxX
        let leadingEnd = min(maxEdge, max(minEdge, paperStart))
        let trailingStart = max(minEdge, min(maxEdge, paperEnd))
        for (margin, start, end) in [(leadingPageMargin, minEdge, leadingEnd),
                                     (trailingPageMargin, trailingStart, maxEdge)] {
            if margin.superview == nil {
                margin.isUserInteractionEnabled = false
                margin.accessibilityElementsHidden = true
                addSubview(margin)
            }
            margin.backgroundColor = backgroundColor
            margin.frame = vertical
                ? CGRect(x: viewport.minX, y: start, width: viewport.width, height: end - start)
                : CGRect(x: start, y: viewport.minY, width: end - start, height: viewport.height)
            margin.isHidden = margin.frame.isEmpty
        }
        if vertical {
            updateSpreadDivider(spreadDivider, for: displayedPage, in: viewport)
        }
    }

    private func spreadPages(containing page: PDFPage) -> ClosedRange<Int>? {
        guard let document, page.document === document else { return nil }
        let stops = PDFPageStops(pageCount: document.pageCount, spread: usesSpreadPageTurns,
                                       cover: displaysAsBook)
        return stops.pages(containing: document.index(for: page))
    }

    private func pageGroupRect(for page: PDFPage) -> CGRect {
        let paper = convert(page.bounds(for: displayBox), from: page).standardized
        return facingPageRect(for: page).map { paper.union($0) } ?? paper
    }

    private func facingPageRect(for page: PDFPage) -> CGRect? {
        guard usesSpreadPageTurns, let document, let group = spreadPages(containing: page),
              group.lowerBound != group.upperBound else { return nil }
        let partnerIndex = document.index(for: page) == group.lowerBound ? group.upperBound : group.lowerBound
        guard let partner = document.page(at: partnerIndex) else { return nil }
        let partnerRect = convert(partner.bounds(for: displayBox), from: partner).standardized
        return partnerRect.isEmpty ? nil : partnerRect
    }

    private func updateSpreadDivider(_ divider: CALayer, for page: PDFPage?, in viewport: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let page, let facing = facingPageRect(for: page) else {
            divider.isHidden = true
            return
        }
        let paper = convert(page.bounds(for: displayBox), from: page).standardized
        let left = paper.midX <= facing.midX ? paper : facing
        let right = paper.midX <= facing.midX ? facing : paper
        let scale = max(1, traitCollection.displayScale)
        let x = (((left.maxX + right.minX) / 2) * scale).rounded() / scale
        let top = max(left.minY, right.minY)
        let height = max(0, min(left.maxY, right.maxY) - top)
        let line = CGRect(x: x, y: top, width: 1 / scale, height: height).intersection(viewport)
        divider.isHidden = line.isEmpty
        guard !line.isEmpty else { return }
        if divider.superlayer == nil { layer.addSublayer(divider) }
        divider.frame = line
        divider.backgroundColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    }

    private func restorePageBreakMargins() {
        guard let previousPageBreakMargins else { return }
        pageBreakMargins = previousPageBreakMargins
        self.previousPageBreakMargins = nil
    }

    private func configureSpreadScroll(in scroll: UIScrollView) {
        guard spreadScrollSettings?.scroll !== scroll else { return }
        restoreSpreadScrollSettings()
        spreadScrollSettings = (scroll, scroll.showsHorizontalScrollIndicator, scroll.isDirectionalLockEnabled)
        scroll.showsHorizontalScrollIndicator = false
        scroll.isDirectionalLockEnabled = true
    }

    private func restoreSpreadScrollSettings() {
        guard let settings = spreadScrollSettings else { return }
        settings.scroll.showsHorizontalScrollIndicator = settings.horizontalIndicator
        settings.scroll.isDirectionalLockEnabled = settings.directionalLock
        spreadScrollSettings = nil
    }
    #endif

    var pageTurnViewport: PDFPageTurnViewport? {
        #if os(iOS)
        guard usesStablePageTurns else { return nil }
        let previous = currentFixedReadingViewport
        if let previous, needsFittedScale(boundedScale(previous.scale)) { return previous }
        let scale = previous?.scale ?? scaleFactor
        guard scale.isFinite, scale > 0 else { return nil }
        guard let scroll = scrollView else { return previous ?? .init(scale: scale, horizontalFraction: 0, verticalFraction: 0) }
        func fraction(on axis: PDFScrollAxis, offset: CGFloat, previous: Double?) -> Double {
            guard axis.hasTravel else { return previous ?? 0 }
            // Keep the requested reading position when the only change is pixel alignment.
            if let previous, let aligned = axis.offset(at: previous), abs(aligned - offset) <= 1 {
                return previous
            }
            return axis.position(from: offset)
        }
        let x = fraction(on: horizontalScrollAxis(in: scroll), offset: scroll.contentOffset.x,
                         previous: previous?.horizontalFraction)
        let y = fraction(on: positionScrollAxis(in: scroll), offset: scroll.contentOffset.y,
                         previous: previous?.verticalFraction)
        return .init(scale: scale, horizontalFraction: x, verticalFraction: y)
        #else
        return nil
        #endif
    }

    #if os(iOS)
    private var currentFixedReadingViewport: PDFPageTurnViewport? {
        guard usesStablePageTurns, let fixedReadingViewport, fixedReadingViewport.page === readingCurrentPage else { return nil }
        return fixedReadingViewport.viewport
    }

    private func restoreFixedReadingScale(_ viewport: PDFPageTurnViewport) {
        let scale = boundedScale(viewport.scale)
        guard !isFitting, !isZoomingReadingViewport, needsFittedScale(scale) else { return }
        isFitting = true
        defer { isFitting = false }
        prepareNavigation {
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }
                applyFittedScale(scale)
                layoutIfNeeded()
                restorePageTurnViewport(viewport)
            }
        }
    }

    private func restorePageTurnViewport(_ viewport: PDFPageTurnViewport) {
        guard let scroll = scrollView, let page = readingCurrentPage else { return }
        scroll.setContentOffset(pageOffset(for: page, in: scroll, viewport: viewport), animated: false)
    }

    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        // PDFKit uses these insets when calculating automatic zoom.
        guard extendsUnderSystemBars else { return insets }
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    var hasScrollMomentum: Bool { enclosingScrollView(where: { $0.isDecelerating }) != nil }
    var isZoomingReadingViewport: Bool { pinchStart != nil || scrollView?.isZooming == true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stopScrollFrames()
        if window != nil { schedulePositionUpdate() }
        if window == nil { finishNativeTurn(); cancelPageTurnDrag() }
        scheduleRestoreIfLaidOut()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let turn = nativeTurn, turn.bounds != bounds { finishNativeTurn() }
        alignSpreads()
        if let drag = pageTurnDrag,
           drag.scroll !== scrollView || drag.viewportSize != drag.scroll.bounds.size || drag.origin.document !== document {
            cancelPageTurnDrag()
        }
        if let scrollView {
            if extendsUnderSystemBars, scrollView.contentInsetAdjustmentBehavior != .never {
                scrollView.contentInsetAdjustmentBehavior = .never
            }
            if usesStablePageTurns {
                scrollView.alwaysBounceVertical = false
                if usesSpreadPageTurns { configureSpreadScroll(in: scrollView) }
                // The viewport can center the first and last pages or spreads.
                scrollView.allowPageCentering()
                constrainPageOffset()
                updatePageMargins(in: scrollView)
            }
        }
        bindPositionScroll()
        updateOCRCitation()
        scheduleRestoreIfLaidOut()
        requestFitUpdate()
        observeReadingPinch()
    }

    private func observeReadingPinch() {
        if fallbackPinch.state == .began || fallbackPinch.state == .changed { return }
        let native = nativeReadingPinch()
        if fallbackPinch.view == nil { addGestureRecognizer(fallbackPinch) }
        fallbackPinch.isEnabled = document != nil && native == nil
        let pinch = native ?? (fallbackPinch.isEnabled ? fallbackPinch : nil)
        guard observedPinch !== pinch else { return }
        observedPinch?.removeTarget(self, action: #selector(keepPinchZoom(_:)))
        pinchStart = nil
        pinchAnchor = nil
        observedPinch = pinch
        pinch?.addTarget(self, action: #selector(keepPinchZoom(_:)))
    }

    private func nativeReadingPinch() -> UIPinchGestureRecognizer? {
        if let pinch = scrollView?.pinchGestureRecognizer, pinch.isEnabled { return pinch }
        var candidate = documentView ?? self
        while true {
            if let pinch = candidate.gestureRecognizers?.compactMap({ $0 as? UIPinchGestureRecognizer })
                .first(where: { $0 !== fallbackPinch && $0.isEnabled }) { return pinch }
            guard candidate !== self, let parent = candidate.superview else { return nil }
            candidate = parent
        }
    }

    @objc private func keepPinchZoom(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            pinchStart = (scaleFactor, pinch.scale)
            if pinch === fallbackPinch {
                let focus = pinch.location(in: self)
                pinchAnchor = page(for: focus, nearest: true).map { (page: $0, point: convert(focus, to: $0)) }
            }
            beginManualZoom()
            autoScales = false
        case .changed where pinch === fallbackPinch:
            if let scale = readingPinchScale(pinch) { applyFallbackPinch(scale, at: pinch.location(in: self)) }
        case .ended:
            let scale = readingPinchScale(pinch)
            if let scale, pinch === fallbackPinch { applyFallbackPinch(scale, at: pinch.location(in: self)) }
            pinchStart = nil
            pinchAnchor = nil
            if usesStablePageTurns, let scale, let page = readingCurrentPage, let viewport = pageTurnViewport {
                // Retain the gesture's scale before UIKit settles its zoom or starts a one-finger pan.
                fixedReadingViewport = (page, .init(scale: scale, horizontalFraction: viewport.horizontalFraction,
                                                    verticalFraction: viewport.verticalFraction))
                requestFitUpdate()
                constrainPageOffset()
            }
            guard let scale, pinch !== fallbackPinch else { return }
            let document = document
            let page = readingCurrentPage
            // Commit the final scale after the native recognizer finishes updating PDFView.
            Task { [weak self, weak pinch] in
                guard let self, let pinch, observedPinch === pinch,
                      self.document === document, self.readingCurrentPage === page,
                      pinch.state == .possible || pinch.state == .ended else { return }
                if usesStablePageTurns { requestFitUpdate() }
                else if abs(scaleFactor - scale) > 0.0001 { scaleFactor = scale }
            }
        case .cancelled, .failed:
            pinchStart = nil
            pinchAnchor = nil
        default:
            break
        }
    }

    private func readingPinchScale(_ pinch: UIPinchGestureRecognizer) -> CGFloat? {
        guard let start = pinchStart, start.gestureScale > 0 else { return nil }
        let scale = start.pageScale * pinch.scale / start.gestureScale
        guard scale.isFinite else { return nil }
        return min(maxScaleFactor, max(minScaleFactor, scale))
    }

    private func applyFallbackPinch(_ scale: CGFloat, at focus: CGPoint) {
        guard abs(scaleFactor - scale) > 0.0001 else { return }
        scaleFactor = scale
        guard let anchor = pinchAnchor, let scrollView else { return }
        let displayed = convert(anchor.point, from: anchor.page)
        let origin = scrollView.contentOffset
        let inset = scrollView.adjustedContentInset
        let maxX = max(-inset.left, scrollView.contentSize.width - scrollView.bounds.width + inset.right)
        let maxY = max(-inset.top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        let x = min(maxX, max(-inset.left, origin.x + displayed.x - focus.x))
        let y = min(maxY, max(-inset.top, origin.y + displayed.y - focus.y))
        scrollView.setContentOffset(CGPoint(x: x, y: y), animated: false)
    }

    private var scrollView: UIScrollView? { enclosingScrollView(where: { _ in true }) }

    private func enclosingScrollView(where matches: (UIScrollView) -> Bool) -> UIScrollView? {
        readerScrollView(where: matches)
    }
    #endif

    private func follow(_ destination: PDFDestination) -> Bool {
        guard !isAppNavigation, let followInternalLink, let document,
              destination.page?.document === document else { return false }
        followInternalLink(destination)
        return true
    }
}

#if os(iOS)
private extension PDFView {
    func readerScrollView(where matches: (UIScrollView) -> Bool = { _ in true }) -> UIScrollView? {
        var view = documentView
        while let current = view, current !== self {
            if let scroll = current as? UIScrollView, matches(scroll) { return scroll }
            view = current.superview
        }
        return nil
    }
}

private extension UIScrollView {
    func allowPageCentering() {
        let inset = UIEdgeInsets(top: bounds.height / 2, left: bounds.width / 2,
                                 bottom: bounds.height / 2, right: bounds.width / 2)
        if contentInset != inset { contentInset = inset }
    }
}

extension ReaderPDFNavigationView: @preconcurrency UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {
        if (configuration.identifier as? String) == Self.markupColorMenu { chooseMarkupColor = nil }
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        if (configuration.identifier as? String) == Self.markupColorMenu {
            guard let chooseMarkupColor else { return nil }
            return UIMenu(children: ReaderPDFAnnotations.MarkupColor.allCases.map { color in
                UIAction(title: color.title) { _ in chooseMarkupColor(color) }
            })
        }
        if (configuration.identifier as? String) == Self.nativeReadingMenu {
            guard currentSelection?.string?.isEmpty == false else { return nil }
            let origin = nativeMenuReadingOrigin
            let fromHere = String(appLocalized: "Read from Here")
            let selected = String(appLocalized: "Read Selection")
            let note = String(appLocalized: "New PDF Note")
            func withoutReadingActions(_ action: UIMenuElement) -> UIMenuElement? {
                guard action.title != fromHere, action.title != selected, action.title != note else { return nil }
                guard let menu = action as? UIMenu else { return action }
                let children = menu.children.compactMap(withoutReadingActions)
                return children.isEmpty ? nil : menu.replacingChildren(children)
            }
            var actions = suggestedActions.compactMap(withoutReadingActions)
            actions.append(UIAction(title: fromHere, image: UIImage(systemName: "play")) {
                [weak self] _ in self?.readAloud?(origin)
            })
            actions.append(UIAction(title: selected, image: UIImage(systemName: "text.cursor")) {
                [weak self] _ in self?.readAloud?(.selection)
            })
            if annotateSelection != nil { actions.append(newPDFNoteAction()) }
            return UIMenu(children: actions)
        }
        guard let selection = selectedOCRText else { return nil }
        var actions: [UIMenuElement] = [
            UIAction(title: String(appLocalized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copy(nil) },
            UIAction(title: String(appLocalized: "Look Up"), image: UIImage(systemName: "character.book.closed")) {
                [weak self] _ in self?.lookUpReaderWord()
            },
        ]
        if offersSelectionTranslation {
            actions.append(UIAction(title: String(appLocalized: "Translate Selection"), image: UIImage(systemName: "translate")) {
                [weak self] _ in self?.translateSelectedPDFText()
            })
        }
        if annotateSelection != nil {
            actions.append(newPDFNoteAction())
            actions.append(UIAction(title: String(appLocalized: "Highlight"), image: UIImage(systemName: "highlighter")) {
                [weak self] _ in self?.annotateSelection?(.highlight)
            })
        }
        if addSelectionToNote != nil {
            actions.append(UIAction(title: String(appLocalized: "Add to Note"), image: UIImage(systemName: "note.text")) {
                [weak self] _ in self?.saveSelectionToNote()
            })
        }
        if readAloud != nil {
            let fromWordHit = (configuration.identifier as? String) == Self.ocrWordPressMenu
            let start = (fromWordHit ? selection.wordHit : nil) ?? selection.start
            actions.append(UIAction(title: String(appLocalized: "Read Selection"), image: UIImage(systemName: "text.cursor")) {
                [weak self] _ in self?.readAloud?(.selection)
            })
            actions.append(UIAction(title: String(appLocalized: "Read from Here"), image: UIImage(systemName: "play")) {
                [weak self] _ in self?.readAloud?(.recognized(page: start.page, line: start.line, offset: start.offset))
            })
        }
        return UIMenu(children: actions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        if (configuration.identifier as? String) == Self.nativeReadingMenu, let selection = currentSelection,
           let page = page(for: configuration.sourcePoint, nearest: false) {
            return convert(selection.bounds(for: page), from: page).intersection(bounds)
        }
        return visibleOCRSelectionBounds ?? .null
    }
}
#endif

struct ReaderPageJumpView: View {
    let count: Int
    var labels: [String?]? = nil
    var compact = false
    let onGo: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditing: Bool
    @State private var input = ""
    @State private var physicalOnly = false
    @State private var showInvalid = false

    private var result: ReaderPDFPageLookup {
        if let labels { return ReaderPDFPageLookup.resolve(input, labels: labels, physicalOnly: physicalOnly) }
        return ReaderPDFPageLookup.resolveNumber(input, count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !compact { Text("Go to Page").font(.headline) }
            if labels != nil {
                Picker("Search by", selection: $physicalOnly) {
                    Text("Page Label").tag(false)
                    Text("Physical Page").tag(true)
                }
                .pickerStyle(.segmented)
            }
            if compact {
                HStack {
                    pageInput
                    goButton
                }
            } else {
                pageInput
            }
            if case .matches(let indices) = result {
                Text("Choose a physical page for this label.").font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(indices, id: \.self) { index in
                            Button("Physical Page \(index + 1) of \(count)") { jump(to: index) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: CGFloat(min(indices.count, 5) * 33))
            } else if showInvalid {
                Group {
                    if labels != nil && !physicalOnly {
                        Text("Enter a valid page label or a number from 1 to \(count).")
                    } else {
                        Text("Enter a page number from 1 to \(count).")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            if !compact {
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    goButton
                }
            }
        }
        .padding()
        .frame(width: compact ? 280 : nil)
        #if os(macOS)
        .frame(width: 330)
        #else
        .frame(maxWidth: 370)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { isEditing = true }
        .onChange(of: input) { _, _ in showInvalid = false }
        .onChange(of: physicalOnly) { _, _ in showInvalid = false }
    }

    private var pageInput: some View {
        let prompt: LocalizedStringKey = if labels != nil && !physicalOnly { "Label or page number" }
            else if !compact && physicalOnly { "Physical page number" }
            else { "Page number" }
        return TextField(prompt, text: $input)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .focused($isEditing)
            .onSubmit(submit)
            .accessibilityIdentifier("ReaderPageJumpInput")
    }

    private var goButton: some View {
        Button("Go", action: submit)
            .keyboardShortcut(.defaultAction)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func submit() {
        switch result {
        case .page(let index): jump(to: index)
        case .matches: isEditing = false
        case .invalid: showInvalid = true
        }
    }

    private func jump(to index: Int) {
        onGo(index)
        dismiss()
    }
}

// Adapt validated page ranges only at the legacy view boundary.
extension ReaderPDFMatchNavigation {
    // PDFKit sometimes gives an offscreen page a valid text range but empty bounds.
    // Resolve the same range on a fresh page, never using that copy as the jump target.
    static func recoveredRegion(for selection: PDFSelection, on page: PDFPage, displayBox: PDFDisplayBox) -> CGRect? {
        guard selection.numberOfTextRanges(on: page) > 0, let document = page.document else { return nil }
        let range = selection.range(at: 0, on: page)
        guard range.location != NSNotFound, range.length > 0, let original = page.string,
              let sourceRange = Range(range, in: original) else { return nil }
        let copy: PDFDocument
        let index: Int
        if let url = document.documentURL, url.isFileURL, let reopened = PDFDocument(url: url), !reopened.isLocked {
            copy = reopened
            index = document.index(for: page)
        } else if let data = page.dataRepresentation, let single = PDFDocument(data: data) {
            copy = single
            index = 0
        } else {
            return nil
        }
        guard let fresh = copy.page(at: index), fresh.bounds(for: displayBox) == page.bounds(for: displayBox),
              let match = fresh.selection(for: range), match.string == String(original[sourceRange]) else { return nil }
        return region(for: match, on: fresh, displayBox: displayBox)
    }

    static func region(for selection: PDFSelection, on page: PDFPage, displayBox: PDFDisplayBox) -> CGRect? {
        let paper = page.bounds(for: displayBox)
        for line in selection.selectionsByLine() {
            let region = line.bounds(for: page).intersection(paper)
            if !region.isEmpty { return region }
        }
        let bounds = selection.bounds(for: page).intersection(paper)
        return bounds.isEmpty ? nil : bounds
    }
}

extension ReaderPDFNativeSearch {
    static func selection(for hit: ReaderSearchHit, on page: PDFPage) -> PDFSelection? {
        guard let source = page.pageRef, let display = page.string,
              let native = try? PDFReadingPage.nativeText(on: source) else { return nil }
        let indexed = native.text
        // Align by ordinal, never by the nearest occurrence of a repeated word.
        let same = indexed.utf8.elementsEqual(display.utf8)
        func offsets(_ text: String) -> [Int] {
            var result = [Int]()
            var index = 0
            for scalar in text.unicodeScalars {
                let length = scalar.utf16.count
                if !scalar.properties.isWhitespace { result.append(contentsOf: index..<(index + length)) }
                index += length
            }
            return result
        }
        let ordered = same || indexed.filter({ !$0.isWhitespace }).utf8.elementsEqual(display.filter({ !$0.isWhitespace }).utf8)
        let from = !same && ordered ? offsets(indexed) : []
        let to = !same ? offsets(display) : []
        // Column traversal differs on some pages. Match by the first glyph's
        // physical center and check all characters, including repeated words.
        func positioned(_ range: NSRange, expected: String) -> NSRange? {
            guard let geometry = try? PageGeometry(source),
                  let quad = try? native.passage(utf16: [range.location..<NSMaxRange(range)]).first?.quads.first
            else { return nil }
            let center = CGPoint(x: (quad.topLeft.x + quad.bottomRight.x) / 2,
                                 y: (quad.topLeft.y + quad.bottomRight.y) / 2)
                .applying(geometry.userToPage.inverted())
            let compact = String(display.filter { !$0.isWhitespace }) as NSString
            let term = String(expected.filter { !$0.isWhitespace })
            guard !term.isEmpty, compact.length == to.count else { return nil }
            var cursor = 0
            var match: NSRange?
            while cursor < compact.length {
                let found = compact.range(of: term, options: .literal, range: NSRange(cursor..<compact.length))
                if found.location == NSNotFound { break }
                cursor = found.location + 1
                let start = to[found.location]
                let first = (display as NSString).rangeOfComposedCharacterSequence(at: start)
                guard NSMaxRange(first) <= page.numberOfCharacters,
                      let glyph = page.selection(for: first),
                      glyph.bounds(for: page).insetBy(dx: -1, dy: -1).contains(center) else { continue }
                let candidate = NSRange(start..<(to[NSMaxRange(found) - 1] + 1))
                if let match {
                    // PDFCore collapses simulated bold. The legacy view may
                    // still expose multiple text ranges at the same position.
                    guard native.isOverprinted(atUTF16: range.location),
                          NSMaxRange(match) <= start, NSMaxRange(candidate) <= page.numberOfCharacters,
                          let original = page.selection(for: match), let duplicate = page.selection(for: candidate),
                          ReaderPDFSelectionCopies.overlaps(original.bounds(for: page), duplicate.bounds(for: page))
                    else { return nil }
                } else {
                    match = candidate
                }
            }
            return match
        }
        func exact(_ range: NSRange, text expected: String) -> PDFSelection? {
            guard range.location >= 0, range.length > 0, range.location < indexed.utf16.count,
                  range.length <= indexed.utf16.count - range.location,
                  (indexed as NSString).substring(with: range).utf8.elementsEqual(expected.utf8) else { return nil }
            var mapped = range
            if !ordered {
                guard let candidate = positioned(range, expected: expected) else { return nil }
                mapped = candidate
            } else if !same {
                guard from.count == to.count, let first = from.firstIndex(where: { $0 >= range.location }),
                      let last = from.lastIndex(where: { $0 < NSMaxRange(range) }), first <= last else { return nil }
                mapped = NSRange(to[first]..<(to[last] + 1))
            }
            guard NSMaxRange(mapped) <= page.numberOfCharacters, let selection = page.selection(for: mapped),
                  let text = selection.string, text.filter({ !$0.isWhitespace }) == expected.filter({ !$0.isWhitespace })
            else { return nil }
            return selection
        }
        if hit.pdfFragments.isEmpty { return exact(hit.range, text: hit.match) }
        guard let document = page.document else { return nil }
        var pieces: [PDFSelection] = []
        for fragment in hit.pdfFragments {
            guard let selection = exact(NSRange(fragment.range), text: fragment.text) else { return nil }
            pieces.append(selection)
        }
        let result = PDFSelection(document: document)
        result.add(pieces)
        return result
    }
}

extension ReaderPDFBoundaryMatch {
    func selection(in document: PDFDocument) -> PDFSelection? {
        let result = PDFSelection(document: document)
        for (offset, fragment) in fragments.enumerated() {
            guard let page = document.page(at: firstPage + offset),
                  fragment.range.upperBound <= page.numberOfCharacters,
                  let piece = page.selection(for: NSRange(fragment.range)),
                  piece.string == fragment.text else { return nil }
            result.add(piece)
        }
        return result
    }
}
