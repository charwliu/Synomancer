import PublicationCore
import EBookStyles
import CoreText
import ImageIO
import UniformTypeIdentifiers
import Foundation
import os
#if os(macOS)
import AppKit
#endif

/// Shares decoded illustrations across layouts belonging to the same open book.
public final class EBookDecodedImages: Sendable {
    public init() {}

    public struct Request: Sendable {
        let reference: EBookReference
        let maxSize: Int
        let removesWhite: Bool
    }

    // NSCache supports lookup, insertion and eviction from different threads.
    private final class Storage: @unchecked Sendable {
        let images = NSCache<NSString, CGImage>()

        init() {
            images.totalCostLimit = 48 * 1024 * 1024
        }
    }

    private let storage = Storage()

    public func image(_ request: Request, in package: any LayoutPublication) -> CGImage? {
        let key = "\(request.reference.path):\(request.maxSize):\(request.removesWhite)" as NSString
        if let cached = storage.images.object(forKey: key) { return cached }
        guard let decoded = EBookLayout.decodedImage(request.reference, in: package,
                                                        maxSize: request.maxSize) else { return nil }
        let image = request.removesWhite ? EBookLayout.withTransparentWhiteBackground(decoded) : decoded
        if !Task.isCancelled {
            storage.images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        }
        return image
    }
}

/// Retains the incoming column of each section so jumps and sequential turns agree.
public final class EBookChapterOpenings: Sendable {
    public init() {}

    public struct Opening: Sendable {
        public let host: Int
        public let frame: CGRect
    }

    private struct Entries: Sendable {
        let configuration: EBookLayout.Configuration
        // Background page counting can fill the prefix independently of resumed reading.
        var lastSection = -1
        var lastResumedSection: Int?
        var openings: [Int: Opening] = [:]
        var illustrationHosts: [Int: Int] = [:]
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Entries]())

    public func opening(for chapter: EBookChapter, in package: any ChapterFlowPublication,
                 configuration: EBookLayout.Configuration) -> Opening? {
        guard configuration.columnCount == 2, chapter.spineIndex > 0 else { return nil }
        let boundary = configuration.leftPageSection ?? 0
        guard chapter.spineIndex != boundary else { return nil }
        let resumed = boundary > 0 && chapter.spineIndex > boundary
        var normalized = configuration
        normalized.appearance.pageTurnEffect = nil
        return entries.withLock { [normalized] configurations in
            let index: Int
            if let cached = configurations.firstIndex(where: { $0.configuration == normalized }) {
                index = cached
            } else {
                if configurations.count == 2 { configurations.removeFirst() }
                index = configurations.count
                configurations.append(Entries(configuration: normalized))
            }
            let last = resumed ? (configurations[index].lastResumedSection ?? (boundary - 1)) : configurations[index].lastSection
            if last < chapter.spineIndex - 1 {
                let start = last + 1
                for section in start..<chapter.spineIndex {
                    if Task.isCancelled { break }
                    if configurations[index].illustrationHosts[section] == nil,
                       package.spine[section].isLinear, let previous = try? package.chapter(at: section),
                              !previous.isFixedPage {
                        let opening = configurations[index].openings[section]
                        if let images = try? EBookLayout.measureImages(EBookLayout.reflowImages(in: previous), in: package),
                           let layout = try? EBookLayout(package: package, chapter: previous, configuration: normalized,
                                                              imageDimensions: images, previous: nil,
                                                              openingLeaf: opening?.frame, continuesChapters: true) {
                            if let illustration = layout.followingIllustrationSection {
                                configurations[index].illustrationHosts[illustration] = section
                            }
                            if let continuation = layout.followingContinuation {
                                configurations[index].openings[continuation.layout.chapter.spineIndex] =
                                    Opening(host: section, frame: continuation.frame)
                            }
                        }
                    }
                    if Task.isCancelled { break }
                    if resumed { configurations[index].lastResumedSection = section }
                    else { configurations[index].lastSection = section }
                }
            }
            return configurations[index].openings[chapter.spineIndex]
        }
    }

    public func illustrationHost(for section: Int, configuration: EBookLayout.Configuration) -> Int? {
        var normalized = configuration
        normalized.appearance.pageTurnEffect = nil
        return entries.withLock { [normalized] configurations in
            configurations.first(where: { $0.configuration == normalized })?.illustrationHosts[section]
        }
    }
}

/// All public geometry is in points from the top left of the page.
public final class EBookLayout {
    public struct Configuration: Equatable, Sendable {
        public struct PageStart: Equatable, Sendable {
            public init(section: Int, offset: Int) {
                self.section = section
                self.offset = offset
            }

            public var section: Int
            public var offset: Int
        }

        public init(viewport: CGSize, appearance: LayoutAppearance, fixedMagnification: CGFloat = 1,
                    fixedScale: CGFloat? = nil, fixedDocumentViewport: CGSize? = nil,
                    singleColumnInPortrait: Bool = false, pageStart: PageStart? = nil,
                    leftPageSection: Int? = nil, fixedAnchorPaths: [Int: Set<[Int]>] = [:], focusedRegion: CGRect? = nil) {
            self.viewport = viewport
            self.appearance = appearance
            self.fixedMagnification = fixedMagnification
            self.fixedScale = fixedScale
            self.fixedDocumentViewport = fixedDocumentViewport
            self.singleColumnInPortrait = singleColumnInPortrait
            self.pageStart = pageStart
            self.leftPageSection = leftPageSection
            self.fixedAnchorPaths = fixedAnchorPaths
            self.focusedRegion = focusedRegion
        }

        public var viewport: CGSize
        public var appearance: LayoutAppearance
        public var fixedMagnification: CGFloat
        public var fixedScale: CGFloat?
        public var fixedDocumentViewport: CGSize?
        public var singleColumnInPortrait: Bool
        public var pageStart: PageStart?
        public var leftPageSection: Int?
        public var fixedAnchorPaths: [Int: Set<[Int]>]
        public var focusedRegion: CGRect?

        public func canJoinPreviousPage(_ section: Int) -> Bool {
            columnCount != 2 || section != leftPageSection
        }

        fileprivate var margin: CGFloat {
            let preferred: CGFloat = switch appearance.margins {
            case .narrow: 18
            case .publication, .regular: 32
            case .wide: 56
            }
            return min(preferred, min(viewport.width, viewport.height) * 0.13)
        }

        public var columns: LayoutAppearance.Columns {
            singleColumnInPortrait && viewport.width < viewport.height ? .single : appearance.columns
        }

        public var columnCount: Int {
            guard appearance.flow == .paginated else { return 1 }
            switch columns {
            case .single: return 1
            case .double: return viewport.width >= 380 ? 2 : 1
            case .automatic: return viewport.width >= 780 ? 2 : 1
            }
        }
    }

    /// Maps Core Text indices in a substring or inline formatting context to the chapter's layout indices.
    struct InlineProjection {
        struct Span {
            let local: Range<Int>
            let original: Range<Int>
        }

        let spans: [Span]

        func originalIndex(at index: Int, affinity: TextAffinity) -> Int? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].local.upperBound >= index }
            for span in spans.dropFirst(start).prefix(2) {
                if affinity == .before, span.local.upperBound == index { return span.original.upperBound }
                if span.local.contains(index) { return span.original.lowerBound + index - span.local.lowerBound }
            }
            return nil
        }

        func localIndex(at index: Int, affinity: TextAffinity) -> Int? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].original.upperBound >= index }
            for span in spans.dropFirst(start).prefix(2) {
                if affinity == .before, span.original.upperBound == index { return span.local.upperBound }
                if span.original.contains(index) { return span.local.lowerBound + index - span.original.lowerBound }
            }
            return nil
        }

        func originalRange(for range: Range<Int>) -> Range<Int>? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].local.upperBound > range.lowerBound }
            var first: Int?
            var last: Int?
            for span in spans.dropFirst(start) {
                guard span.local.lowerBound < range.upperBound else { break }
                let overlap = range.clamped(to: span.local)
                guard !overlap.isEmpty else { continue }
                first = first ?? span.original.lowerBound + overlap.lowerBound - span.local.lowerBound
                last = span.original.lowerBound + overlap.upperBound - span.local.lowerBound
            }
            guard let first, let last else { return nil }
            return first..<last
        }
    }

    public struct Line {
        public let bounds: CGRect
        public let baseline: CGPoint
        public let layoutRange: Range<Int>
        public let mode: EBookWritingMode
        fileprivate let line: CTLine
        fileprivate var isFloatingCaption = false
        var projection: InlineProjection? = nil

        fileprivate func stringIndex(_ index: Int, affinity: TextAffinity = .after) -> Int? {
            guard let projection else { return index }
            return projection.localIndex(at: index, affinity: affinity)
        }

        fileprivate func inlineOffset(at index: Int, affinity: TextAffinity = .after) -> CGFloat? {
            guard let raw = stringIndex(index, affinity: affinity) else { return nil }
            return CTLineGetOffsetForStringIndex(line, raw, nil)
        }

        fileprivate func originalRange(of run: CTRun) -> Range<Int>? {
            let raw = CTRunGetStringRange(run)
            let range = raw.location..<(raw.location + raw.length)
            guard let projection else { return range }
            return projection.originalRange(for: range)
        }

        func translated(x: CGFloat, y: CGFloat) -> Line {
            Line(bounds: bounds.offsetBy(dx: x, dy: y), baseline: CGPoint(x: baseline.x + x, y: baseline.y + y),
                 layoutRange: layoutRange, mode: mode, line: line, isFloatingCaption: isFloatingCaption, projection: projection)
        }
    }

    public struct Column {
        public let bounds: CGRect
        public let lines: [Line]
        fileprivate let frame: CTFrame?
        fileprivate var transform: CGAffineTransform = .identity
        fileprivate var clipInPage: CGRect?
        fileprivate var clipPathInPage: CGPath?
        fileprivate var warp: EBookFixedPage.TextWarp?
        fileprivate var warpedCell: CGPath?
        fileprivate var fixedLayerAddress: [Int]?
        fileprivate var isSVGText = false
        fileprivate var svgContainerAddress: [Int]?

        fileprivate func admits(_ pagePoint: CGPoint) -> Bool {
            clipInPage?.contains(pagePoint) != false && clipPathInPage?.contains(pagePoint) != false
                && warpedCell?.contains(pagePoint) != false
        }
    }

    public struct Page {
        public let size: CGSize
        public var columns: [Column]
        public var layoutRange: Range<Int>
        public var floatingImages: [FloatingImage] = []
        public var spanningImages: [SpanningImage] = []
        fileprivate var image: ImagePlacement?
        fileprivate var fixedDrawing: FixedDrawing?
        public var table: TablePage?
        public var inlineTables: [TablePage] = []
        fileprivate var followingIllustration: FollowingIllustration?
        public var continuation: Continuation?
        fileprivate var continuedCaption: Int?
    }

    public struct Continuation {
        public let layout: EBookLayout
        public let frame: CGRect
        public var isChapterOpening = false
    }

    public enum ImageDimensions: Equatable, Sendable {
        case pending, unavailable, measured(CGSize)
    }

    public struct TablePage {
        public let fragment: EBookTableLayout.Fragment
        public let whole: EBookTableLayout.Fragment
        public let frame: CGRect
        public var needsHorizontalScroll: Bool { fragment.width > frame.width + 0.5 }
        public var needsVerticalScroll: Bool { fragment.height > frame.height + 0.5 }
        public var needsScroll: Bool { needsHorizontalScroll || needsVerticalScroll }
        public var maximumScrollOffset: CGFloat {
            max(0, needsVerticalScroll ? fragment.height - frame.height : fragment.width - frame.width)
        }

        public func contentOffset(_ visible: CGRect) -> CGFloat {
            needsVerticalScroll ? visible.minY : visible.minX
        }

        public func displacement(_ offset: CGFloat) -> CGPoint {
            needsVerticalScroll ? CGPoint(x: 0, y: offset) : CGPoint(x: offset, y: 0)
        }
    }

    fileprivate struct FixedDrawing {
        let page: EBookFixedPage
        let rect: CGRect
        let scale: CGFloat
        let textLayers: [[Int]: Column]

        var transform: CGAffineTransform {
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: scale, y: scale)
        }
    }

    public struct Hit {
        public let logicalOffset: Int
        public let source: EBookPoint
        public let affinity: TextAffinity
        public var isRuby = false
    }

    public struct Highlight: Equatable {
        public init(markID: String?, range: Range<Int>, color: LayoutDecoration.Color,
                    style: LayoutDecoration.Style? = nil) {
            self.markID = markID
            self.range = range
            self.color = color
            self.style = style
        }

        public let markID: String?
        public let range: Range<Int>
        public let color: LayoutDecoration.Color
        public var style: LayoutDecoration.Style?
    }

    public struct SelectionCaret {
        public let bar: CGRect
        public let knob: CGPoint

        public func translated(by origin: CGPoint) -> Self {
            Self(bar: bar.offsetBy(dx: origin.x, dy: origin.y), knob: CGPoint(x: knob.x + origin.x, y: knob.y + origin.y))
        }
    }

    public struct EmbeddedFormula: Identifiable {
        enum Drawing {
            case math(EBookMathLayout)
            case image(EBookReference)
        }

        public let formula: EBookFormula
        public var layoutOffset: Int
        let drawing: Drawing
        public let width: CGFloat
        public let ascent: CGFloat
        public let descent: CGFloat
        public let pageScale: CGFloat

        public var id: Int { formula.range.lowerBound }
        public var size: CGSize { CGSize(width: width, height: ascent + descent) }
        public var canExpand: Bool { pageScale < 0.999 }
    }

    private struct FormulaPlacement {
        let item: EmbeddedFormula
        let rect: CGRect
    }

    fileprivate struct ImagePlacement {
        let reference: EBookReference
        let rect: CGRect
    }

    fileprivate struct FollowingIllustration {
        let section: Int
        let placement: ImagePlacement
        let description: String
        let speech: ImageSpeech?
    }

    fileprivate struct ImageSpeech {
        let path: [Int]
        let label: String

        static func authored(for element: EBookChapter.Element, in chapter: EBookChapter, css: EBookCSS? = nil) -> Self? {
            let role = element.attributes["role"]?.split(whereSeparator: \.isWhitespace).first
            guard role != "presentation", role != "none" else { return nil }
            var path = element.path
            while let ancestor = chapter.element(at: path) {
                let style = css?.declarations(for: ancestor)
                guard ancestor.attributes["aria-hidden"]?.lowercased() != "true", style?["display"] != "none",
                      path != element.path || style?["visibility"] != "hidden" else { return nil }
                if path.isEmpty { break }
                path.removeLast()
            }
            let words = (element.attributes["aria-label"] ?? element.attributes["alt"] ?? "")
                .split(whereSeparator: \.isWhitespace)
            return words.isEmpty ? nil : .init(path: element.path, label: words.joined(separator: " "))
        }
    }

    public struct ImagePreview: Sendable {
        public let reference: EBookReference
        public let description: String
        fileprivate let package: any LayoutPublication

        @concurrent public func load() async -> CGImage? {
            if package.isSVGImage(reference) {
                return EBookSVGImages(publication: package).preview(reference)
            }
            return EBookLayout.decodedImage(reference, in: package, maxSize: 4096)
        }
    }

    public nonisolated static func withTransparentWhiteBackground(_ image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: colorSpace, bitmapInfo: format),
              let data = bitmap.data else { return image }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)

        var removedWhite = false
        for row in 0..<height {
            if Task.isCancelled { return image }
            let rowBytes = bytes.advanced(by: row * bitmap.bytesPerRow)
            for column in 0..<width {
                let pixel = rowBytes.advanced(by: column * 4)
                let alpha = pixel[3]
                // Round the 250/255 white threshold up for premultiplied RGB.
                let white = UInt8((Int(alpha) * 250 + 254) / 255)
                if alpha > 0, pixel[0] >= white, pixel[1] >= white, pixel[2] >= white {
                    pixel.update(repeating: 0, count: 4)
                    removedWhite = true
                }
            }
        }
        return removedWhite ? bitmap.makeImage() ?? image : image
    }

    public struct FloatingImage {
        public let layoutOffset: Int
        public let reference: EBookReference
        public let rect: CGRect
        public let exclusion: CGRect
        public let link: EBookChapter.Link?
        fileprivate let speech: ImageSpeech?
    }

    public struct SpanningImage {
        public let layoutOffset: Int
        public let reference: EBookReference
        public let rect: CGRect
        public let link: EBookChapter.Link?
        fileprivate let speech: ImageSpeech?
    }

    private struct RubyPlacement {
        let group: EBookTypography.Ruby
        let baseline: CGPoint
        let bounds: CGRect
        let scale: CGFloat
    }

    private struct CombinedPlacement {
        let item: EBookLayoutText.CombinedMark
        let rect: CGRect

        var baseline: CGPoint { CGPoint(x: rect.midX + item.group.origin.x, y: rect.midY + item.group.origin.y) }
        func x(at offset: CGFloat) -> CGFloat { baseline.x + offset * item.group.scale.width }
    }

    public let chapter: EBookChapter
    public let configuration: Configuration
    public let writingMode: EBookWritingMode
    public let pages: [Page]
    private let tablePageIndices: [Int]
    public let imageDimensions: [EBookReference: ImageDimensions]
    public let openingLeaf: CGRect?
    private let continuesChapters: Bool
    private let text: EBookLayoutText
    private let package: any LayoutPublication
    private let imageCache: EBookDecodedImages
    private let svgImages: EBookSVGImages
    private let fixedAuthorSize: CGSize?

    public convenience init(package: any LayoutPublication, chapter: EBookChapter, configuration: Configuration,
                     imageDimensions: [EBookReference: ImageDimensions] = [:], continuesChapters: Bool = false) throws {
        var opening: CGRect?
        if continuesChapters, let flowBook = package as? any ChapterFlowPublication {
            opening = flowBook.chapterOpenings.opening(for: chapter, in: flowBook, configuration: configuration)?.frame
        }
        try self.init(package: package, chapter: chapter, configuration: configuration, imageDimensions: imageDimensions,
                      previous: nil, openingLeaf: opening, continuesChapters: continuesChapters)
    }

    public static func paginatedSection(package: any LayoutPublication, chapter: EBookChapter,
                                 configuration: Configuration, imageDimensions: [EBookReference: ImageDimensions]) throws -> EBookLayout {
        let continuesChapters = package is any ChapterFlowPublication && configuration.columnCount == 2 && !chapter.isFixedPage
        if !continuesChapters,
           let opening = illustrationHost(for: chapter, in: package, configuration: configuration)?.followingContinuation {
            return opening.layout
        }
        return try EBookLayout(package: package, chapter: chapter, configuration: configuration,
                                    imageDimensions: imageDimensions, continuesChapters: continuesChapters)
    }

    fileprivate init(package: any LayoutPublication, chapter: EBookChapter, configuration: Configuration,
                     imageDimensions: [EBookReference: ImageDimensions], previous: EBookLayout?,
                     openingLeaf: CGRect? = nil, continuesChapters: Bool = false) throws {
        let size = configuration.viewport
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw PublicationReadError.resourceLimit
        }
        self.chapter = chapter
        self.package = package
        self.configuration = configuration
        let svgImages = previous?.svgImages ?? EBookSVGImages(publication: package)
        self.svgImages = svgImages
        var imageDimensions = imageDimensions
        if let reference = chapter.standaloneIllustration?.image, imageDimensions[reference] == .pending {
            imageDimensions[reference] = (try? Self.imageSize(reference, in: package)).map(ImageDimensions.measured) ?? .unavailable
        }
        self.imageDimensions = imageDimensions
        self.openingLeaf = openingLeaf
        self.continuesChapters = continuesChapters
        imageCache = (package as? any ChapterFlowPublication)?.decodedImages ?? previous?.imageCache ?? EBookDecodedImages()
        let documentViewport = configuration.fixedDocumentViewport ?? size
        let fixedSize = chapter.fixedMarkup ? EBookFixedPage.dimensions(chapter, viewport: documentViewport) : nil
        let css = EBookCSS(chapter: chapter, publication: package, viewport: fixedSize ?? size)
        var appearance = configuration.appearance
        if chapter.fixedMarkup {
            appearance.restorePublicationTypography()
            appearance.theme = .light
        }
        let typography = try EBookTypography(chapter: chapter, stylesheet: css, appearance: appearance, publication: package)
        writingMode = typography.writingMode
        let bounds = Self.columnBounds(configuration, rightToLeft: package.readingDirection == "rtl")
        let spanningSize = !chapter.fixedMarkup && writingMode == .horizontal && bounds.count == 2 ? bounds[0].union(bounds[1]).size : nil
        if let reference = chapter.imagePage {
            fixedAuthorSize = try Self.imageSize(reference, in: package)
        } else {
            fixedAuthorSize = fixedSize
        }
        text = try EBookLayoutText(chapter: chapter, typography: typography, css: css, mode: writingMode,
                                       maxAttachmentSize: fixedSize ?? bounds.first?.size ?? size, spanningSize: spanningSize,
                                       viewport: size, package: package, imageDimensions: imageDimensions)
        if chapter.fixedMarkup {
            var imageSizes: [String: CGSize] = [:]
            let layoutText = text
            let authorPage = try EBookFixedPage(chapter: chapter, css: css, text: text.attributed,
                                                     definitionText: typography.svgDefinitionText,
                                                     svgTextInstance: typography.svgTextInstance,
                                                     viewport: documentViewport,
                                                     svgResources: svgImages.resources,
                                                     additionalAnchorPaths: configuration.fixedAnchorPaths[chapter.spineIndex] ?? [],
                                                     legacyPageImage: package.legacyPageImage(in: chapter, css: css),
                                                     layoutRange: layoutText.inclusiveLayoutRange,
                                                     alternativeText: { typography.imageAlternative($0, at: $1) },
                                                     svgImageHasAspectRatio: svgImages.hasAspectRatio,
                                                     svgIntrinsicSize: svgImages.intrinsicSize,
                                                     imageReference: svgImages.resources.imageReference(_:from:)) { reference in
                if package.isSVGImage(reference) { return svgImages.size(of: reference) }
                if let cached = imageSizes[reference.path] { return cached == .zero ? nil : cached }
                let result = try? Self.imageSize(reference, in: package)
                imageSizes[reference.path] = result ?? .zero
                return result
            }
            tablePageIndices = []
            pages = [Self.fixedPage(authorPage, text: text.attributed, configuration: configuration)]
        } else if let reference = chapter.imagePage, let dimensions = fixedAuthorSize {
            let image = Self.imagePage(reference, imageSize: dimensions, configuration: configuration)
            tablePageIndices = []
            pages = [image]
        } else {
            var prefix = previous?.pagesBeforeImageChanges(in: imageDimensions, updatedText: text) ?? []
            let tables = EBookTable.read(chapter)
            let layoutText = text
            let end = layoutText.attributed.length
            let paged = configuration.appearance.flow == .paginated
            let pageStart = configuration.pageStart.flatMap { anchor -> Int? in
                guard paged, anchor.section == chapter.spineIndex, anchor.offset > 0, anchor.offset < chapter.text.length else { return nil }
                let table = tables.first { $0.element.range.contains(anchor.offset) }
                return layoutText.pageBreak(forSource: table?.element.range.lowerBound ?? anchor.offset)
            }
            let firstTable = tables.first.map { layoutText.inclusiveLayoutRange($0.element.range).lowerBound }
            if let openingLeaf, prefix.isEmpty, writingMode == .horizontal, text.horizontalBlocks.isEmpty,
               let page = try Self.openingPage(layoutText, in: openingLeaf, viewport: size,
                                               before: min(firstTable ?? end, pageStart ?? end)) {
                prefix.append(page)
            }
            let start = prefix.last?.layoutRange.upperBound ?? 0
            let continuation = prefix.last?.continuedCaption
            if tables.isEmpty, !text.horizontalBlocks.isEmpty {
                pages = prefix + (try Self.paginateMixedWritingModes(text, bounds: bounds, mode: writingMode,
                                                                     viewport: size, range: start..<end))
            } else {
                func paginateRange(_ range: Range<Int>, continuedCaption: Int?) throws -> [Page] {
                    if tables.isEmpty {
                        return try Self.paginate(layoutText, bounds: bounds, mode: typography.writingMode, viewport: size,
                                                 range: range, continuedCaption: continuedCaption)
                    }
                    return try Self.paginate(tables, in: chapter, text: layoutText, css: css, bounds: bounds,
                                             mode: typography.writingMode, axes: typography.tableAxes, viewport: size, range: range,
                                             inlineTables: paged || typography.writingMode != .horizontal,
                                             continuedCaption: continuedCaption)
                }
                var breakAt = end
                if let pageStart, pageStart > max(start, continuation ?? start), pageStart < end {
                    breakAt = pageStart
                }
                let before = try paginateRange(start..<breakAt, continuedCaption: continuation)
                let after = breakAt < end ? try paginateRange(breakAt..<end, continuedCaption: nil) : []
                var rendered = prefix + before + after
                if paged, typography.writingMode == .horizontal, let index = rendered.indices.last {
                    if openingLeaf == nil || index > 0 {
                        Self.appendFollowingIllustration(to: &rendered[index], after: chapter, in: package,
                                                         configuration: configuration, bounds: bounds)
                        rendered[index].continuation = Self.continuation(after: rendered[index], chapter: chapter, in: package,
                                                                         configuration: configuration, bounds: bounds)
                        if continuesChapters, rendered[index].continuation == nil {
                            rendered[index].continuation = Self.chapterContinuation(after: rendered[index], chapter: chapter,
                                                                                   in: package, configuration: configuration,
                                                                                   bounds: bounds)
                        }
                    }
                }
                pages = rendered.isEmpty ? [Page(size: size, columns: [], layoutRange: 0..<0)] : rendered
            }
            // Only dedicated table fragments can override the normal page boundary search.
            // Index the final pages so a reused prefix and a repaginated suffix stay in sync.
            let laidOutPages = pages
            tablePageIndices = tables.isEmpty ? [] : laidOutPages.indices.filter { laidOutPages[$0].table != nil }
        }
    }

    public static func reflowImages(in chapter: EBookChapter) -> [EBookReference] {
        guard !chapter.isFixedPage else { return [] }
        var references: Set<EBookReference> = []
        return chapter.elements.compactMap { element in
            guard !element.isFormula, let reference = element.image, references.insert(reference).inserted else { return nil }
            return reference
        }
    }

    public static func measureImages(_ references: [EBookReference], in package: any LayoutPublication) throws -> [EBookReference: ImageDimensions] {
        var result: [EBookReference: ImageDimensions] = [:]
        for reference in references {
            try Task.checkCancellation()
            let size = try? imageSize(reference, in: package)
            result[reference] = size.map(ImageDimensions.measured) ?? .unavailable
        }
        try Task.checkCancellation()
        return result
    }

    public func updatingImageDimensions(_ dimensions: [EBookReference: ImageDimensions]) throws -> EBookLayout {
        let updated = imageDimensions.merging(dimensions, uniquingKeysWith: { _, measured in measured })
        guard updated != imageDimensions else { return self }
        return try EBookLayout(package: package, chapter: chapter, configuration: configuration,
                                    imageDimensions: updated, previous: self, openingLeaf: openingLeaf,
                                    continuesChapters: continuesChapters)
    }

    private func pagesBeforeImageChanges(in dimensions: [EBookReference: ImageDimensions], updatedText: EBookLayoutText) -> [Page] {
        var firstImage = chapter.text.length
        for element in chapter.elements {
            guard let reference = element.image, dimensions[reference] != imageDimensions[reference] else { continue }
            var offset = element.range.lowerBound
            var ancestor = element.path
            while !ancestor.isEmpty {
                ancestor.removeLast()
                if let container = chapter.element(at: ancestor), container.name == "figure" { offset = container.range.lowerBound }
            }
            firstImage = min(firstImage, offset)
        }
        let orthogonal = text.horizontalBlocks.first { $0.style.element.range.contains(firstImage) || $0.style.element.range.upperBound == firstImage }
        let affected = orthogonal?.style.element.range.lowerBound ?? firstImage
        let paragraph = chapter.text.paragraphs.last { $0.lowerBound <= affected }
        let restart = paragraph?.lowerBound ?? 0
        let limit = text.layoutOffset(forSource: restart, affinity: .before)
        guard limit == updatedText.layoutOffset(forSource: restart, affinity: .before) else { return [] }
        var prefix = pages.prefix { $0.layoutRange.upperBound < limit }
        while let captionEnd = prefix.last?.continuedCaption, captionEnd >= limit { prefix = prefix.dropLast() }
        return Array(prefix)
    }

    public func pageIndex(forSelector selector: String) -> Int? {
        guard let range = chapter.logicalRange(for: selector) else { return nil }
        return pageIndex(forLogicalOffset: range.lowerBound)
    }

    public func pageIndex(forLogicalOffset offset: Int) -> Int? {
        guard (0...chapter.text.length).contains(offset), !pages.isEmpty else { return nil }
        let target = text.layoutOffset(forSource: offset, affinity: .after)
        var tablePage: Int?
        for index in tablePageIndices {
            guard let table = pages[index].table, table.fragment.source.contains(offset) else { continue }
            if table.fragment.readingRanges.contains(where: { $0.contains(target) }) { return index }
            if tablePage == nil { tablePage = index }
        }
        if let tablePage { return tablePage }
        let index = Self.lowerBound(pages.count) { pages[$0].layoutRange.upperBound > target }
        return min(index, pages.count - 1)
    }

    public func positionPageCenters(onPage index: Int, includesContinuation: Bool = true) -> [CGFloat] {
        positionLeaves(onPage: index, includesContinuation: includesContinuation).map(\.center)
    }

    public var followingIllustrationSection: Int? { pages.last?.followingIllustration?.section }

    public var followingContinuation: Continuation? { pages.last?.continuation }

    public struct BookmarkLeaf: Hashable {
        public let section: Int
        public let start: Int
        public let end: Int
        public let right: CGFloat
    }

    public func bookmarkEdge(for leaf: BookmarkLeaf, in crop: CGRect) -> CGFloat? {
        guard leaf.right > crop.minX, leaf.right <= crop.maxX + configuration.margin + 1 else { return nil }
        return min(leaf.right, crop.maxX) - crop.minX
    }

    public func bookmarkLeaves(onPage index: Int) -> [BookmarkLeaf] {
        let page = pages[index]
        let range = logicalRange(onPage: index) ?? 0..<0
        let section = chapter.spineIndex
        let leaves = positionLeaves(onPage: index)
        if leaves.count == 1, leaves.first?.center == 0.5, page.followingIllustration == nil {
            return [.init(section: section, start: range.lowerBound, end: range.upperBound, right: page.size.width)]
        }
        let secondStart = leaves.dropFirst().first?.firstLine.map { text.sourceOffset(forLayout: $0) }
        return leaves.enumerated().compactMap { order, leaf in
            let x = leaf.center * page.size.width
            let right = x < page.size.width / 2 ? page.size.width / 2 : page.size.width
            if let image = page.followingIllustration, (image.placement.rect.minX...image.placement.rect.maxX).contains(x) {
                return .init(section: image.section, start: 0, end: 0, right: right)
            }
            if range.isEmpty, page.followingIllustration != nil { return nil }
            if page.continuation.map({ ($0.frame.minX...$0.frame.maxX).contains(x) }) == true { return nil }
            let start = order == 1 ? secondStart ?? range.lowerBound : range.lowerBound
            let end = order == 0 ? secondStart ?? range.upperBound : range.upperBound
            return .init(section: section, start: start, end: end, right: right)
        }
    }

    public var followingIllustrationLeafNumber: Int? {
        guard let page = pages.last, let image = page.followingIllustration else { return nil }
        return positionPageCenters(onPage: pages.count - 1).lastIndex { center in
            (image.placement.rect.minX...image.placement.rect.maxX).contains(center * page.size.width)
        }
    }

    private func positionLeaves(onPage index: Int, includesContinuation: Bool = true) -> [(center: CGFloat, firstLine: Int?)] {
        let page = pages[index]
        let bounds = Self.columnBounds(configuration, rightToLeft: package.readingDirection == "rtl")
        guard bounds.count == 2, page.fixedDrawing == nil, page.image == nil,
              page.spanningImages.isEmpty, page.continuedCaption == nil else { return [(0.5, nil)] }
        if page.table != nil { return [(bounds[0].midX / page.size.width, nil)] }
        let leaves: [(center: CGFloat, firstLine: Int?)] = bounds.compactMap { slot in
            let first = page.columns.lazy.flatMap(\.lines).filter {
                slot.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
            }.map(\.layoutRange.lowerBound).min()
            let image = page.floatingImages.contains { slot.intersects($0.rect) }
                || page.followingIllustration.map { slot.intersects($0.placement.rect) } == true
            let continuation = includesContinuation && page.continuation?.frame.intersects(slot) == true
            guard first != nil || image || continuation else { return nil }
            return (slot.midX / page.size.width, first)
        }
        return leaves.isEmpty ? [(0.5, nil)] : leaves
    }

    public func progressPages(titles: [LayoutProgress.ChapterTitle] = [], includesContinuation: Bool = true) -> LayoutProgress.ChapterPages {
        func sourceBoundary(_ part: Int) -> Int {
            Self.lowerBound(chapter.text.length + 1) {
                text.layoutOffset(forSource: $0, affinity: .after) >= part
            }
        }
        let tables: [LayoutProgress.ChapterPages.Table] = tablePageIndices.compactMap { index in
            guard let fragment = pages[index].table?.fragment else { return nil }
            let ranges = fragment.readingRanges.map { sourceBoundary($0.lowerBound)..<sourceBoundary($0.upperBound) }
            return .init(page: index, source: fragment.source, visibleText: ranges)
        }
        var next = 0
        var leaves: [Range<Int>] = []
        var secondStarts: [Int?] = []
        for index in pages.indices {
            let slots = positionLeaves(onPage: index, includesContinuation: includesContinuation)
            leaves.append(next..<(next + slots.count))
            secondStarts.append(slots.dropFirst().first?.firstLine.map(sourceBoundary))
            next += slots.count
        }
        return .init(length: chapter.text.length, pageEnds: pages.map { sourceBoundary($0.layoutRange.upperBound) },
                     pageLeaves: leaves, secondLeafStarts: secondStarts, tables: tables, titles: titles)
    }

    public func startSelector(onPage index: Int) -> String? {
        guard pages.indices.contains(index) else { return nil }
        let start = logicalRange(onPage: index)?.lowerBound ?? 0
        return chapter.selector(for: start..<start)
    }

    public func visibleText(onPage index: Int) -> String {
        guard let range = logicalRange(onPage: index) else { return "" }
        if let table = pages[index].table {
            let string = chapter.text.string as NSString
            let ranges = table.fragment.readingRanges
            var pieces: [String] = []
            var previous: Int?
            for range in ranges {
                let lower = text.sourceOffset(forLayout: range.lowerBound)
                let upper = text.sourceOffset(forLayout: range.upperBound)
                guard lower < upper else { continue }
                if let previous, previous != lower { pieces.append("\n") }
                pieces.append(string.substring(with: NSRange(lower..<upper)))
                previous = upper
            }
            return pieces.joined()
        }
        return (chapter.text.string as NSString).substring(with: NSRange(range))
    }

    public func accessibilityText(onPage index: Int) -> String {
        guard pages.indices.contains(index) else { return "" }
        let source = chapter.text.string as NSString
        if let fixed = pages[index].fixedDrawing {
            return fixed.page.accessibilityContent(sourceLength: source.length).map { content in
                switch content {
                case .text(let range):
                    return text.accessibleSourceText(in: range, source: source).trimmingCharacters(in: .whitespacesAndNewlines)
                case .image(let graphic): return graphic.label
                }
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let page = pages[index]
        if !page.inlineTables.isEmpty, let range = logicalRange(onPage: index) {
            var offset = range.lowerBound
            var pieces: [String] = []
            for table in page.inlineTables {
                let tableRange = table.fragment.source
                if offset < tableRange.lowerBound {
                    pieces.append(text.accessibleSourceText(in: offset..<tableRange.lowerBound, source: source))
                }
                pieces += table.fragment.cells.map(tableCellText).filter { !$0.isEmpty }
                offset = tableRange.upperBound
            }
            if offset < range.upperBound {
                pieces.append(text.accessibleSourceText(in: offset..<range.upperBound, source: source))
            }
            return pieces.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if !text.hasAccessibilityAdditions { return visibleText(onPage: index) }
        if let table = pages[index].table {
            return table.fragment.readingRanges.map { text.accessibleText(in: $0, source: source) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return text.accessibleText(in: pages[index].layoutRange, source: source)
    }

    public struct AccessibilityLink {
        public enum Activation {
            case text(Hit)
            case graphic
        }

        public let destination: EBookChapter.Link
        public let activation: Activation
        public let point: LayoutPagePoint?
    }

    public struct AccessibilityBlock: Identifiable {
        public enum ID: Hashable {
            case text(Int)
            case image([Int])
            case followingIllustration(Int)
            case cell(table: Range<Int>, path: [Int], start: Int? = nil)
        }

        public let id: ID
        public let source: Range<Int>
        public let label: String
        public let frame: CGRect
        public let headingLevel: Int?
        public var link: AccessibilityLink?
        public var formula: EmbeddedFormula?

        public var isImage: Bool {
            switch id {
            case .image, .followingIllustration: true
            case .cell, .text: false
            }
        }
    }

    public func accessibilityBlocks(onPage index: Int, in viewport: CGRect) -> [AccessibilityBlock] {
        guard let visible = logicalRange(onPage: index) else { return [] }
        let page = pages[index]
        let fixed = page.fixedDrawing
        // Dedicated table pages expose their cells in the scroll content's coordinate space.
        guard page.table == nil else { return [] }
        var headings: [Int: Int] = [:]
        for element in chapter.elements where visible.contains(element.range.lowerBound) && !element.range.isEmpty {
            if element.name.utf8.count == 2, element.name.hasPrefix("h"),
               let level = element.name.last?.wholeNumberValue, (1...6).contains(level) {
                headings[element.range.lowerBound] = level
            }
        }
        let source = chapter.text.string as NSString
        let links = chapter.links(overlapping: visible)
        var blocks: [AccessibilityBlock] = []
        func appendParagraphs(in content: Range<Int>) -> Bool {
            for paragraph in chapter.text.paragraphs(endingAfter: content.lowerBound) {
                if paragraph.lowerBound >= content.upperBound { break }
                let paragraphRange = paragraph.clamped(to: content)
                let runs = accessibilityTextRuns(in: paragraphRange, links: links)
                for (range, destination, formula) in runs {
                    let label = (formula?.formula.description ?? text.accessibleSourceText(in: range, source: source))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if label.isEmpty { continue }
                    let rectangles = selectionRects(for: range, onPage: index)
                    let exposed = destination == nil ? [] : rectangles.map { $0.intersection(viewport) }.filter { !$0.isEmpty }
                    var frame = if destination != nil {
                        exposed.reduce(CGRect.null) { $0.union($1) }
                    } else {
                        rectangles.reduce(CGRect.null) { $0.union($1) }.intersection(viewport)
                    }
                    if rectangles.isEmpty {
                        if formula != nil {
                            continue
                        } else if let fixed {
                            // SVG page descriptions and elided text may have no selectable glyphs.
                            frame = fixed.rect.intersection(viewport)
                        } else if runs.count == 1 && destination == nil {
                            return false
                        }
                    }
                    if frame.isEmpty { continue }
                    let link = destination.flatMap { destination in
                        accessibilityLink(to: destination, in: range, frames: exposed, onPage: index)
                    }
                    blocks.append(.init(id: .text(range.lowerBound), source: range, label: label, frame: frame,
                                        headingLevel: headings[range.lowerBound], link: link, formula: formula))
                }
            }
            return true
        }
        if let fixed {
            for content in fixed.page.accessibilityContent(sourceLength: source.length) {
                switch content {
                case .text(let range):
                    guard appendParagraphs(in: range) else { return [] }
                case .image(let graphic):
                    let exposed = graphic.bounds.applying(fixed.transform).intersection(viewport)
                    if !exposed.isEmpty {
                        let origin = CGPoint(x: exposed.midX, y: exposed.midY)
                        let link = graphic.link.map {
                            AccessibilityLink(destination: $0, activation: .graphic, point: imagePoint(at: origin, onPage: index))
                        }
                        blocks.append(.init(id: .image(graphic.path), source: graphic.source, label: graphic.label,
                                            frame: exposed, headingLevel: nil, link: link))
                    }
                }
            }
        } else {
            var items = accessibilityReflowImages(on: page, in: viewport).map { (source: $0.source, blocks: [$0]) }
            for table in page.inlineTables {
                let cells = accessibilityTableBlocks(table.fragment, origin: table.frame.origin, viewport: viewport.intersection(table.frame))
                items.append((table.fragment.source.clamped(to: visible), cells))
            }
            var offset = visible.lowerBound
            let ordered = items.enumerated().sorted {
                ($0.element.source.lowerBound, $0.offset) < ($1.element.source.lowerBound, $1.offset)
            }
            for (_, item) in ordered {
                let range = item.source.clamped(to: visible)
                if offset < range.lowerBound, !appendParagraphs(in: offset..<range.lowerBound) { return [] }
                blocks += item.blocks
                offset = max(offset, range.upperBound)
            }
            if offset < visible.upperBound, !appendParagraphs(in: offset..<visible.upperBound) { return [] }
        }
        return blocks
    }

    private func accessibilityTextRuns(in source: Range<Int>, links: [EBookChapter.Element])
        -> [(range: Range<Int>, destination: EBookChapter.Link?, formula: EmbeddedFormula?)] {
        let enclosing = links.filter { $0.range.overlaps(source) }
        let start = text.layoutOffset(forSource: source.lowerBound, affinity: .before)
        let end = text.layoutOffset(forSource: source.upperBound, affinity: .before)
        let formulas = text.formulas(in: start..<max(start, end)).filter {
            source.lowerBound <= $0.formula.range.lowerBound && $0.formula.range.upperBound <= source.upperBound
        }
        guard !enclosing.isEmpty || !formulas.isEmpty else { return [(source, nil, nil)] }
        var boundaries = Set([source.lowerBound, source.upperBound])
        for link in enclosing {
            let range = link.range.clamped(to: source)
            boundaries.insert(range.lowerBound)
            boundaries.insert(range.upperBound)
        }
        for formula in formulas {
            let range = formula.formula.range
            boundaries.subtract(boundaries.filter { range.lowerBound < $0 && $0 < range.upperBound })
            boundaries.insert(range.lowerBound)
            boundaries.insert(range.upperBound)
        }
        let formulasByStart = Dictionary(uniqueKeysWithValues: formulas.map { ($0.id, $0) })
        let ordered = boundaries.sorted()
        return zip(ordered, ordered.dropFirst()).map { lower, upper in
            (lower..<upper, enclosing.last { $0.range.contains(lower) }?.link, formulasByStart[lower])
        }
    }

    private func accessibilityLink(to destination: EBookChapter.Link, in range: Range<Int>, frames: [CGRect],
                                   onPage index: Int) -> AccessibilityLink? {
        for frame in frames {
            let point = CGPoint(x: frame.midX, y: frame.midY)
            if let hit = hit(at: point, onPage: index),
               range.contains(hit.logicalOffset - (hit.affinity == .before ? 1 : 0)),
               chapter.link(at: hit.logicalOffset, affinity: hit.affinity) == destination {
                return .init(destination: destination, activation: .text(hit), point: imagePoint(at: point, onPage: index))
            }
        }
        // A focusable link can contain glyphs whose pointer events are disabled.
        guard let frame = frames.first, let source = chapter.text.sourcePoint(at: range.lowerBound, affinity: .after) else { return nil }
        let hit = Hit(logicalOffset: range.lowerBound, source: source, affinity: .after)
        let point = imagePoint(at: CGPoint(x: frame.midX, y: frame.midY), onPage: index)
        return .init(destination: destination, activation: .text(hit), point: point)
    }

    private func accessibilityReflowImages(on page: Page, in viewport: CGRect) -> [AccessibilityBlock] {
        var images: [(offset: Int, block: AccessibilityBlock)] = []
        func add(_ speech: ImageSpeech?, at offset: Int, frame: CGRect, label: String? = nil,
                 id: AccessibilityBlock.ID? = nil, destination: EBookChapter.Link? = nil) {
            guard let speech else { return }
            let exposed = frame.intersection(viewport)
            let value = (label ?? speech.label).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !exposed.isEmpty, !value.isEmpty else { return }
            let source = text.sourceOffset(forLayout: offset)
            let link = destination.map { AccessibilityLink(destination: $0, activation: .graphic, point: nil) }
            images.append((offset, .init(id: id ?? .image(speech.path), source: source..<source, label: value,
                                         frame: exposed, headingLevel: nil, link: link)))
        }
        for image in page.floatingImages {
            add(image.speech, at: image.layoutOffset, frame: image.rect, destination: image.link)
        }
        for image in page.spanningImages {
            add(image.speech, at: image.layoutOffset, frame: image.rect, destination: image.link)
        }

        let tableRanges = page.inlineTables.map { text.inclusiveLayoutRange($0.fragment.source) }
        var alternatives: [Int: CGRect] = [:]
        for column in page.columns {
            let crop = column.clipInPage ?? CGRect(origin: .zero, size: page.size)
            for line in column.lines {
                for attachment in text.attachments(in: line.layoutRange)
                    where !tableRanges.contains(where: { $0.contains(attachment.layoutOffset) }) {
                    let frame = inlineImageRect(attachment, on: line).intersection(column.bounds)
                        .applying(column.transform).intersection(crop)
                    add(attachment.speech, at: attachment.layoutOffset, frame: frame, destination: attachment.link)
                }
                for alternate in text.alternatives(in: line.layoutRange) where alternate.speech != nil {
                    let range = alternate.layoutRange.clamped(to: line.layoutRange)
                    guard !tableRanges.contains(where: { $0.contains(range.lowerBound) }),
                          let start = line.inlineOffset(at: range.lowerBound),
                          let end = line.inlineOffset(at: range.upperBound, affinity: .before) else { continue }
                    let rect = inlineRect(on: line, start: min(start, end), length: abs(end - start), band: nil)
                        .intersection(column.bounds).applying(column.transform).intersection(crop)
                    let key = alternate.layoutRange.lowerBound
                    alternatives[key, default: .null] = alternatives[key, default: .null].union(rect)
                }
            }
        }
        for alternate in text.alternatives(in: page.layoutRange) {
            guard let frame = alternatives[alternate.layoutRange.lowerBound], let label = alternate.spoken(in: page.layoutRange) else { continue }
            add(alternate.speech, at: max(page.layoutRange.lowerBound, alternate.layoutRange.lowerBound),
                frame: frame, label: label, destination: alternate.link)
        }
        if let image = page.image, let element = chapter.elements.first(where: { $0.image == image.reference }) {
            add(ImageSpeech.authored(for: element, in: chapter), at: page.layoutRange.lowerBound, frame: image.rect)
        }
        if let following = page.followingIllustration {
            add(following.speech, at: page.layoutRange.upperBound, frame: following.placement.rect,
                id: .followingIllustration(following.section))
        }
        return images.enumerated().sorted { ($0.element.offset, $0.offset) < ($1.element.offset, $1.offset) }.map(\.element.block)
    }

    public func accessibilityTableBlocks(_ fragment: EBookTableLayout.Fragment, origin: CGPoint = .zero,
                                  viewport: CGRect? = nil) -> [AccessibilityBlock] {
        let links = chapter.links(overlapping: fragment.source)
        let string = chapter.text.string as NSString
        return fragment.cells.flatMap { cell -> [AccessibilityBlock] in
            guard !cell.repeatHeading, let first = cell.lines.first, let last = cell.lines.last else { return [] }
            let frame = cell.rect.offsetBy(dx: origin.x, dy: origin.y)
            let exposed = viewport.map { frame.intersection($0) } ?? frame
            guard !exposed.isEmpty else { return [] }
            let content = first.layoutRange.lowerBound..<last.layoutRange.upperBound
            let source = text.sourceOffset(forLayout: content.lowerBound)..<text.sourceOffset(forLayout: content.upperBound)
            let runs = accessibilityTextRuns(in: source, links: links)
            if !runs.contains(where: { $0.destination != nil || $0.formula != nil }) {
                let label = tableCellText(cell)
                guard !label.isEmpty else { return [] }
                return [.init(id: .cell(table: fragment.source, path: cell.source.path), source: source, label: label,
                              frame: exposed, headingLevel: nil)]
            }
            let column = Column(bounds: cell.rect, lines: cell.lines, frame: nil)
            var blocks: [AccessibilityBlock] = []
            for (range, destination, formula) in runs {
                let lower = range.lowerBound == source.lowerBound ? content.lowerBound
                    : text.layoutOffset(forSource: range.lowerBound, affinity: .before)
                let upper = range.upperBound == source.upperBound ? content.upperBound
                    : text.layoutOffset(forSource: range.upperBound, affinity: .before)
                guard lower < upper else { continue }
                let layoutRange = lower..<upper
                let visibleLines = cell.lines.filter { $0.layoutRange.overlaps(layoutRange) }
                let speech = formula?.formula.description ?? visibleLines.map { line in
                    text.accessibleText(in: line.layoutRange.clamped(to: layoutRange), source: string)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }.joined(separator: " ")
                guard !speech.isEmpty else { continue }
                let glyphs = selectionRects(for: range, in: [column])
                let frames = glyphs.isEmpty && destination == nil && formula == nil ? visibleLines.map(\.bounds) : glyphs
                let rectangles = frames
                    .map { $0.offsetBy(dx: origin.x, dy: origin.y).intersection(exposed) }
                    .filter { !$0.isEmpty }
                let link: AccessibilityLink?
                if let destination, !rectangles.isEmpty, let start = chapter.text.sourcePoint(at: range.lowerBound, affinity: .after) {
                    let hit = Hit(logicalOffset: range.lowerBound, source: start, affinity: .after)
                    link = .init(destination: destination, activation: .text(hit), point: nil)
                } else {
                    link = nil
                }
                let bounds = rectangles.reduce(CGRect.null) { $0.union($1) }
                guard !bounds.isEmpty else { continue }
                let label = blocks.isEmpty ? (cell.headings + [speech]).filter { !$0.isEmpty }.joined(separator: ", ") : speech
                blocks.append(.init(id: .cell(table: fragment.source, path: cell.source.path, start: range.lowerBound),
                                    source: range, label: label, frame: bounds, headingLevel: nil, link: link, formula: formula))
            }
            return blocks
        }
    }

    public func logicalRange(onPage index: Int) -> Range<Int>? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.table, let first = table.fragment.readingRanges.first, let last = table.fragment.readingRanges.last {
            return text.sourceOffset(forLayout: first.lowerBound)..<text.sourceOffset(forLayout: last.upperBound)
        }
        let layoutRange = page.layoutRange
        let start = text.sourceOffset(forLayout: layoutRange.lowerBound)
        let end = text.sourceOffset(forLayout: layoutRange.upperBound)
        return start..<end
    }

    public func continuousFrame(onPage index: Int, mode: EBookWritingMode) -> CGRect {
        let page = pages[index]
        let sheet = CGRect(origin: .zero, size: page.size)
        if chapter.isFixedPage, let paper = fixedPageBounds(onPage: index) {
            // The scroll stack needs the authored paper's extent, without the paged viewport's centering inset.
            // Keep the cross-axis canvas so the paper stays centered and page-local coordinates stay usable.
            if mode == .horizontal {
                return CGRect(x: sheet.minX, y: paper.minY, width: sheet.width, height: paper.height)
            }
            return CGRect(x: paper.minX, y: sheet.minY, width: paper.width, height: sheet.height)
        }
        guard index == pages.count - 1, page.fixedDrawing == nil, page.image == nil else { return sheet }
        var content = page.table?.frame ?? .null
        for column in page.columns {
            for line in column.lines {
                let frame = line.bounds.applying(column.transform)
                content = content.union(frame.intersection(column.clipInPage ?? sheet))
            }
        }
        for table in page.inlineTables { content = content.union(table.frame) }
        for image in page.floatingImages { content = content.union(image.rect) }
        for image in page.spanningImages { content = content.union(image.rect) }
        let margin = configuration.margin
        switch mode {
        case .horizontal:
            let end = content.isNull ? margin : content.maxY + margin
            return CGRect(x: 0, y: 0, width: sheet.width, height: max(1, min(sheet.height, end)))
        case .verticalLeftToRight:
            let end = content.isNull ? margin : content.maxX + margin
            return CGRect(x: 0, y: 0, width: max(1, min(sheet.width, end)), height: sheet.height)
        case .verticalRightToLeft:
            let start = content.isNull ? sheet.width - margin : content.minX - margin
            let x = max(0, min(sheet.width - 1, start))
            return CGRect(x: x, y: 0, width: sheet.width - x, height: sheet.height)
        }
    }

    public func continuousLeadingOffset(forFixedPoint point: LayoutPagePoint, onPage index: Int, mode: EBookWritingMode) -> CGFloat? {
        guard let paper = fixedPageBounds(onPage: index) else { return nil }
        let frame = continuousFrame(onPage: index, mode: mode)
        switch mode {
        case .horizontal: return paper.minY + paper.height * point.y - frame.minY
        case .verticalLeftToRight: return paper.minX + paper.width * point.x - frame.minX
        case .verticalRightToLeft: return frame.maxX - paper.minX - paper.width * point.x
        }
    }

    public func continuousLeadingOffset(forLogicalOffset offset: Int, onPage index: Int, mode: EBookWritingMode) -> CGFloat? {
        guard let range = logicalRange(onPage: index), offset > range.lowerBound,
              let target = readingAnchorRects(at: offset, onPage: index).first else { return nil }
        return continuousLeadingOffset(of: target, onPage: index, mode: mode)
    }

    public func continuousLeadingOffset(forRubyMatch match: EBookChapter.RubySearchMatch, onPage index: Int,
                                 mode: EBookWritingMode) -> CGFloat? {
        guard let target = searchTargetRects(.ruby(match), onPage: index).first else { return nil }
        return continuousLeadingOffset(of: target, onPage: index, mode: mode)
    }

    private func continuousLeadingOffset(of target: CGRect, onPage index: Int, mode: EBookWritingMode) -> CGFloat {
        let frame = continuousFrame(onPage: index, mode: mode)
        switch mode {
        case .horizontal: return target.minY - frame.minY
        case .verticalLeftToRight: return target.minX - frame.minX
        case .verticalRightToLeft: return frame.maxX - target.maxX
        }
    }

    public func readingAnchorVisibility(at offset: Int, onPage index: Int, in visible: CGRect,
                                 tableOffset: CGFloat? = nil) -> Bool? {
        exposed(readingAnchorRects(at: offset, onPage: index), onPage: index, in: visible, tableOffset: tableOffset)
    }

    public func hasReadingAnchor(at offset: Int, onPage index: Int) -> Bool {
        !readingAnchorRects(at: offset, onPage: index).isEmpty
    }

    public func searchTargetVisibility(_ target: EBookChapter.SearchTarget, onPage index: Int, in visible: CGRect,
                                tableOffset: CGFloat? = nil) -> Bool? {
        exposed(searchTargetRects(target, onPage: index), onPage: index, in: visible, tableOffset: tableOffset)
    }

    public func hasSearchTarget(_ target: EBookChapter.SearchTarget, onPage index: Int) -> Bool {
        !searchTargetRects(target, onPage: index).isEmpty
    }

    private func searchTargetRects(_ target: EBookChapter.SearchTarget, onPage index: Int) -> [CGRect] {
        guard pages.indices.contains(index) else { return [] }
        let table = pages[index].table
        let rectangles: [CGRect]
        switch target {
        case .body(let range):
            rectangles = table == nil ? selectionRects(for: range, onPage: index) : tableSelectionRects(for: range, onPage: index)
            if rectangles.isEmpty, let drawing = pages[index].fixedDrawing {
                return fixedEllipsisRects(for: range, drawing: drawing)
            }
            if rectangles.isEmpty, table == nil, pages[index].fixedDrawing == nil,
               text.alternative(at: text.layoutOffset(forSource: range.lowerBound, affinity: .after)) != nil {
                return readingAnchorRects(at: range.lowerBound, onPage: index)
            }
        case .ruby(let match):
            rectangles = rubySearchRects(for: match, onPage: index)
        }
        guard let table else { return rectangles }
        return rectangles.map { $0.offsetBy(dx: table.frame.minX, dy: table.frame.minY) }
    }

    private func exposed(_ rectangles: [CGRect], onPage index: Int, in visible: CGRect, tableOffset: CGFloat?) -> Bool? {
        guard !rectangles.isEmpty else { return nil }
        guard !visible.isEmpty else { return false }
        guard pages.indices.contains(index), let table = pages[index].table else {
            return rectangles.contains { !$0.intersection(visible).isEmpty }
        }
        if table.needsScroll && tableOffset == nil { return false }
        let scroll = table.displacement(tableOffset ?? 0)
        let exposure = visible.intersection(table.frame).offsetBy(dx: scroll.x, dy: scroll.y)
        return rectangles.contains { !$0.intersection(exposure).isEmpty }
    }

    private func readingAnchorRects(at offset: Int, onPage index: Int) -> [CGRect] {
        guard let range = logicalRange(onPage: index), (range.lowerBound...range.upperBound).contains(offset) else { return [] }
        let page = pages[index]
        let layoutOffset = text.layoutOffset(forSource: offset, affinity: .before)
        let graphics = page.floatingImages.filter { $0.layoutOffset == layoutOffset }.map(\.rect)
            + page.spanningImages.filter { $0.layoutOffset == layoutOffset }.map(\.rect)
        if !graphics.isEmpty { return graphics }

        let source = chapter.text.string as NSString
        // Paragraph separators and the book's terminal position map to the adjacent rendered character.
        let following = source.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                                range: NSRange(offset..<range.upperBound))
        let character = following.location == NSNotFound
            ? source.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                      options: .backwards, range: NSRange(range.lowerBound..<offset))
            : following
        if let table = page.table, character.location != NSNotFound {
            let cluster = source.rangeOfComposedCharacterSequence(at: character.location)
            return tableSelectionRects(for: cluster.location..<NSMaxRange(cluster), onPage: index).map {
                $0.offsetBy(dx: table.frame.minX, dy: table.frame.minY)
            }
        }

        let characterRange: Range<Int>? = if character.location == NSNotFound {
            nil
        } else {
            Range(source.rangeOfComposedCharacterSequence(at: character.location))
        }
        let rectangles = page.columns.flatMap { column -> [CGRect] in
            var rectangles = column.lines.filter { $0.layoutRange.contains(layoutOffset) }.flatMap { line in
                text.attachments(in: line.layoutRange).filter { $0.layoutOffset == layoutOffset }.map {
                    inlineImageRect($0, on: line)
                }
            }
            if rectangles.isEmpty, let characterRange {
                rectangles = selectionRects(for: characterRange, in: [column])
                if rectangles.isEmpty {
                    let offset = text.layoutOffset(forSource: characterRange.lowerBound, affinity: .after)
                    if let alt = text.alternative(at: offset) {
                        rectangles = column.lines.filter { $0.layoutRange.overlaps(alt.layoutRange) }.map(\.bounds)
                    }
                }
            }
            let clip = column.clipInPage ?? CGRect(origin: .zero, size: page.size)
            return rectangles.map {
                Self.clippedFixedBounds($0, transform: column.transform, clip: clip, pathClip: column.clipPathInPage, warp: column.warp)
            }.filter { !$0.isEmpty }
        }
        if rectangles.isEmpty, let characterRange, let drawing = page.fixedDrawing {
            return fixedEllipsisRects(for: characterRange, drawing: drawing)
        }
        return rectangles
    }

    private func fixedEllipsisRects(for sourceRange: Range<Int>, drawing: FixedDrawing) -> [CGRect] {
        drawing.page.ellipsisBounds(for: text.inclusiveLayoutRange(sourceRange)).map {
            $0.applying(drawing.transform).intersection(drawing.rect)
        }.filter { !$0.isEmpty }
    }

    public func firstVisibleOffset(onPage index: Int, in rect: CGRect) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        let fixed = page.fixedDrawing?.transform ?? .identity
        for column in page.columns {
            let transform = column.transform.concatenating(fixed)
            let clip = column.clipInPage?.applying(fixed) ?? column.bounds.applying(transform)
            let visible = rect.intersection(clip)
            guard !visible.isEmpty else { continue }
            if let cell = column.warpedCell {
                guard cell.boundingBoxOfPath.applying(fixed).intersects(visible) else { continue }
                return firstVisibleTextOffset(onPage: index, in: rect, tableOffset: nil)
            }
            let localVisible = visible.applying(transform.inverted())
            for line in column.lines {
                let exposure = line.bounds.intersection(localVisible)
                guard !exposure.isEmpty else { continue }
                // A horizontal inset can be clipped along the line when the book scrolls sideways.
                let clipped = line.mode == .horizontal ? exposure.width + 0.01 < line.bounds.width
                    : exposure.height + 0.01 < line.bounds.height
                if clipped || column.clipPathInPage != nil {
                    return firstVisibleTextOffset(onPage: index, in: rect, tableOffset: nil)
                }
                return text.sourceOffset(forLayout: line.layoutRange.lowerBound)
            }
        }
        return nil
    }

    public func firstVisibleTextOffset(onPage index: Int, in rect: CGRect, tableOffset: CGFloat?) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        let columns: [Column]
        let visible: CGRect
        if let table = page.table {
            if table.needsScroll && tableOffset == nil { return nil }
            let scroll = table.displacement(tableOffset ?? 0)
            visible = rect.intersection(table.frame)
                .offsetBy(dx: scroll.x - table.frame.minX, dy: scroll.y - table.frame.minY)
            columns = table.fragment.cells.filter { !$0.repeatHeading }.map { Column(bounds: $0.rect, lines: $0.lines, frame: nil) }
        } else {
            visible = rect.intersection(page.fixedDrawing?.rect ?? CGRect(origin: .zero, size: page.size))
            columns = page.columns
        }
        guard !visible.isEmpty else { return nil }
        let fixedTransform = page.fixedDrawing?.transform ?? .identity
        let source = chapter.text.string as NSString
        var first: Int?
        for column in columns {
            let transform = column.transform.concatenating(fixedTransform)
            let clip = column.clipInPage?.applying(fixedTransform) ?? column.bounds.applying(transform)
            let exposure = visible.intersection(clip)
            guard !exposure.isEmpty else { continue }
            let clipPath = column.clipPathInPage.map { EBookSVGClips.map($0, through: fixedTransform) }
            for line in column.lines where (column.warpedCell?.boundingBoxOfPath ?? line.bounds).applying(transform).intersects(exposure) {
                let start = text.sourceOffset(forLayout: line.layoutRange.lowerBound)
                let end = min(first ?? source.length, text.sourceOffset(forLayout: line.layoutRange.upperBound))
                let singleLine = Column(bounds: column.bounds, lines: [line], frame: nil)
                var offset = start
                while offset < end {
                    let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                    offset = NSMaxRange(cluster)
                    guard !source.substring(with: cluster).allSatisfy(\.isWhitespace) else { continue }
                    let rectangles = selectionRects(for: cluster.location..<NSMaxRange(cluster), in: [singleLine])
                    if rectangles.contains(where: {
                        !Self.clippedFixedBounds($0, transform: transform, clip: exposure, pathClip: clipPath, warp: column.warp).isEmpty
                    }) {
                        first = cluster.location
                        break
                    }
                }
            }
        }
        return first
    }

    public func continuousAnchorOffset(onPage index: Int, in rect: CGRect, tableOffset: CGFloat? = nil) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        if page.table != nil {
            if let offset = firstVisibleTextOffset(onPage: index, in: rect, tableOffset: tableOffset) { return offset }
        } else if let offset = firstVisibleOffset(onPage: index, in: rect) { return offset }
        let hasVisibleMedia = [page.table?.frame, page.image?.rect, page.fixedDrawing?.rect]
            .compactMap { $0 }.contains(where: rect.intersects)
            || page.floatingImages.contains { rect.intersects($0.rect) }
            || page.spanningImages.contains { rect.intersects($0.rect) }
        return hasVisibleMedia ? logicalRange(onPage: index)?.lowerBound ?? 0 : nil
    }

    public func hit(at point: CGPoint, onPage index: Int) -> Hit? {
        guard chapter.text.length > 0, pages.indices.contains(index) else { return nil }
        let page = pages[index]
        guard !page.floatingImages.contains(where: { $0.rect.contains(point) && $0.exclusion.contains(point) }),
              !page.spanningImages.contains(where: { $0.rect.contains(point) }) else { return nil }
        if let table = page.table {
            guard table.frame.contains(point) else { return nil }
            return tableHit(at: CGPoint(x: point.x - table.frame.minX, y: point.y - table.frame.minY), onPage: index)
        }
        if let fixed = page.fixedDrawing, !fixed.rect.contains(point) { return nil }
        let point = page.fixedDrawing.map { point.applying($0.transform.inverted()) } ?? point
        let target = page.fixedDrawing?.page.pointerTarget(at: point)
        let columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        for column in columns {
            if column.isSVGText, column.fixedLayerAddress != target?.address { continue }
            if let container = column.svgContainerAddress, target?.address.starts(with: container) != true { continue }
            if let target, target.layer.usesPaintOrderForHitTesting, let address = column.fixedLayerAddress,
               address.lexicographicallyPrecedes(target.address) { continue }
            guard column.admits(point) else { continue }
            let point = column.warp?.sourcePoint(at: point) ?? point.applying(column.transform.inverted())
            guard column.bounds.contains(point) else { continue }
            for line in column.lines where line.bounds.contains(point) {
                if let formula = formulaPlacements(on: line).first(where: { $0.rect.contains(point) }) {
                    let along = line.mode == .horizontal ? point.x >= formula.rect.midX : point.y >= formula.rect.midY
                    let affinity: TextAffinity = along ? .before : .after
                    let offset = along ? formula.item.formula.range.upperBound : formula.item.formula.range.lowerBound
                    if let source = chapter.text.sourcePoint(at: offset, affinity: affinity) {
                        return Hit(logicalOffset: offset, source: source, affinity: affinity)
                    }
                }
            }
            for line in column.lines where line.bounds.contains(point) {
                if let hit = rubyHit(at: point, on: line) { return hit }
            }
            for line in column.lines where line.bounds.insetBy(dx: -1, dy: -1).contains(point) {
                if let hit = textHit(at: point, on: line) { return hit }
            }
        }
        return nil
    }

    private func layoutHit(at coordinate: CGFloat, on line: Line) -> (offset: Int, affinity: TextAffinity?)? {
        let candidate = CTLineGetStringIndexForPosition(line.line, CGPoint(x: coordinate, y: 0))
        guard candidate != kCFNotFound else { return nil }
        guard let projection = line.projection else {
            return (min(max(candidate, line.layoutRange.lowerBound), line.layoutRange.upperBound), nil)
        }
        // Core Text returns either adjacent caret when the tap is in the advance of an
        // invisible inline box. Its reserved paper area is owned by the box, not the prose.
        for run in CTLineGetGlyphRuns(line.line) as! [CTRun] {
            let range = CTRunGetStringRange(run)
            guard range.length == 1, range.location == candidate || range.location + 1 == candidate,
                  projection.originalRange(for: range.location..<range.location + 1) == nil,
                  (CTRunGetAttributes(run) as NSDictionary)[kCTRunDelegateAttributeName] != nil else { continue }
            let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil))
            if let interval = Self.caretBounds(on: line.line, range: range.location..<range.location + 1, width: width),
               interval.lowerBound < coordinate, coordinate < interval.upperBound { return nil }
        }
        let raw = CTLineGetStringRange(line.line)
        let atEnd = candidate == raw.location + raw.length
        if let original = projection.originalIndex(at: candidate, affinity: atEnd ? .before : .after) {
            return (original, atEnd ? .before : nil)
        }
        // The trailing caret of the preceding glyph can have the marker's local index.
        return projection.originalIndex(at: candidate, affinity: .before).map { ($0, .before) }
    }

    private func textHit(at point: CGPoint, on line: Line) -> Hit? {
        if let placement = combinedPlacements(on: line).first(where: { $0.rect.contains(point) }) {
            let group = placement.item.group
            let x = (point.x - placement.baseline.x) / group.scale.width
            let index = CTLineGetStringIndexForPosition(group.line, CGPoint(x: x, y: 0))
            if index != kCFNotFound {
                let local = min(max(0, index), group.source.count)
                let affinity: TextAffinity = local == group.source.count ? .before
                    : Self.caretAffinity(on: group.line, at: local, to: x)
                let offset = scalarBoundary(group.source.lowerBound + local, affinity: affinity)
                if let source = chapter.text.sourcePoint(at: offset, affinity: affinity) {
                    return Hit(logicalOffset: offset, source: source, affinity: affinity)
                }
            }
        }
        let coordinate = inlineCoordinate(point, on: line)
        guard let hit = layoutHit(at: coordinate, on: line) else { return nil }
        let offset = hit.offset
        let ownership = hit.affinity == .before ? max(line.layoutRange.lowerBound, offset - 1) : offset
        guard text.alternative(at: ownership) == nil, line.isFloatingCaption || !text.isConcealedCaption(at: ownership) else { return nil }
        let edge = hit.affinity ?? (offset == line.layoutRange.upperBound ? .before : nil)
        guard let raw = line.stringIndex(offset, affinity: edge ?? .after) else { return nil }
        let affinity = edge ?? Self.caretAffinity(on: line.line, at: raw, to: coordinate)
        let source = text.sourceOffset(forLayout: offset)
        let logical = scalarBoundary(source, affinity: affinity)
        guard let point = chapter.text.sourcePoint(at: logical, affinity: affinity) else { return nil }
        return Hit(logicalOffset: logical, source: point, affinity: affinity)
    }

    public func tableHit(at point: CGPoint, onPage index: Int) -> Hit? {
        guard let cell = tableCell(at: point, onPage: index) else { return nil }
        return tableHit(at: point, in: cell)
    }

    public func tableHit(at point: CGPoint, in fragment: EBookTableLayout.Fragment) -> Hit? {
        guard let cell = fragment.cells.first(where: { $0.rect.contains(point) }) else { return nil }
        return tableHit(at: point, in: cell)
    }

    private func tableHit(at point: CGPoint, in cell: EBookTableLayout.PlacedCell) -> Hit? {
        for line in cell.lines where line.bounds.insetBy(dx: -1, dy: -1).contains(point) {
            if let hit = rubyHit(at: point, on: line) ?? textHit(at: point, on: line) { return hit }
        }
        return nil
    }

    public func sourceCharacter(at point: CGPoint, onPage index: Int, inTableFragment: Bool = false) -> Range<Int>? {
        let result = inTableFragment ? tableHit(at: point, onPage: index) : hit(at: point, onPage: index)
        guard let hit = result, !hit.isRuby else { return nil }
        let source = chapter.text.string as NSString
        let offset = hit.logicalOffset
        let candidates = hit.affinity == .before ? [offset - 1, offset] : [offset, offset - 1]
        for candidate in candidates where (0..<source.length).contains(candidate) {
            let cluster = source.rangeOfComposedCharacterSequence(at: candidate)
            let range = chapter.expandingFormulas(in: cluster.location..<NSMaxRange(cluster))
            let rectangles = inTableFragment ? tableSelectionRects(for: range, onPage: index) : selectionRects(for: range, onPage: index)
            if rectangles.contains(where: { $0.contains(point) }) { return range }
        }
        return nil
    }

    private func rubyHit(at point: CGPoint, on line: Line) -> Hit? {
        for note in rubyPlacements(on: line) where note.bounds.contains(point) {
            let along = line.mode == .horizontal ? point.x - note.baseline.x : point.y - note.baseline.y
            let offset = CTLineGetStringIndexForPosition(note.group.line, CGPoint(x: along / note.scale, y: 0))
            if offset != kCFNotFound, let source = note.group.reading.sourcePoint(at: offset, affinity: .after) {
                return Hit(logicalOffset: note.group.base.lowerBound, source: source, affinity: .after, isRuby: true)
            }
        }
        return nil
    }

    public func tableCell(at point: CGPoint, onPage index: Int) -> EBookTableLayout.PlacedCell? {
        guard pages.indices.contains(index) else { return nil }
        return pages[index].table?.fragment.cells.first { $0.rect.contains(point) }
    }

    /// Dedicated tables receive points in their scroll content coordinates. Inline tables use page coordinates.
    public func tablePreview(at point: CGPoint, onPage index: Int) -> EBookTableLayout.Fragment? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.table {
            let size = CGSize(width: table.fragment.width, height: table.fragment.height)
            return CGRect(origin: .zero, size: size).contains(point) ? table.whole : nil
        }
        return page.inlineTables.first { $0.frame.contains(point) }?.whole
    }

    public func inlineTableCell(at point: CGPoint, onPage index: Int) -> EBookTableLayout.PlacedCell? {
        guard pages.indices.contains(index),
              let table = pages[index].inlineTables.first(where: { $0.frame.contains(point) }) else { return nil }
        let local = CGPoint(x: point.x - table.frame.minX, y: point.y - table.frame.minY)
        return table.fragment.cells.first { $0.rect.contains(local) }
    }

    public func tableCellText(_ cell: EBookTableLayout.PlacedCell) -> String {
        let string = chapter.text.string as NSString
        let text = cell.lines.map { line in
            self.text.accessibleText(in: line.layoutRange, source: string).trimmingCharacters(in: .whitespacesAndNewlines)
        }.joined(separator: " ")
        return (cell.headings + [text]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    public func tableFormula(at point: CGPoint, onPage index: Int) -> EmbeddedFormula? {
        guard pages.indices.contains(index), let table = pages[index].table else { return nil }
        return tableFormula(at: point, in: table.fragment)
    }

    public func tableFormula(at point: CGPoint, in table: EBookTableLayout.Fragment) -> EmbeddedFormula? {
        guard let cell = table.cells.first(where: { $0.rect.contains(point) }) else { return nil }
        return cell.lines.lazy.flatMap(formulaPlacements).first { $0.rect.contains(point) }?.item
    }

    public func tableScrollOffset(for offset: Int, onPage index: Int, rubyMatch: EBookChapter.RubySearchMatch? = nil) -> CGFloat? {
        guard pages.indices.contains(index), let table = pages[index].table else { return nil }
        let rectangles = rubyMatch.map { searchTargetRects(.ruby($0), onPage: index) }
            ?? readingAnchorRects(at: offset, onPage: index)
        guard let anchor = rectangles.first else { return nil }
        let offset = table.needsVerticalScroll ? anchor.midY - table.frame.midY : anchor.midX - table.frame.midX
        return min(max(0, offset), table.maximumScrollOffset)
    }

    public func imagePoint(at point: CGPoint, onPage index: Int) -> LayoutPagePoint? {
        guard let rect = fixedPageBounds(onPage: index),
              rect.contains(point) else { return nil }
        return LayoutPagePoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    public func visibleFixedPoint(onPage index: Int, in visible: CGRect) -> LayoutPagePoint? {
        guard let bounds = fixedPageBounds(onPage: index) else { return nil }
        let exposed = bounds.intersection(visible)
        guard !exposed.isEmpty else { return nil }
        return imagePoint(at: CGPoint(x: exposed.midX, y: exposed.midY), onPage: index)
    }

    public func imagePreview(at point: CGPoint, onPage index: Int) -> ImagePreview? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        func preview(_ reference: EBookReference, description: String? = nil) -> ImagePreview {
            let attributes = chapter.elements.first { $0.image == reference }?.attributes
            let alt = description ?? attributes?["alt"] ?? attributes?["aria-label"] ?? ""
            return ImagePreview(reference: reference, description: alt, package: package)
        }
        if let image = page.followingIllustration, image.placement.rect.contains(point) {
            return preview(image.placement.reference, description: image.description)
        }
        if let image = page.image, image.rect.contains(point) { return preview(image.reference) }
        if let image = page.floatingImages.last(where: { $0.rect.contains(point) }) {
            return hit(at: point, onPage: index) == nil ? preview(image.reference) : nil
        }
        if let image = page.spanningImages.last(where: { $0.rect.contains(point) }) { return preview(image.reference) }
        if let fixed = page.fixedDrawing {
            guard fixed.rect.contains(point) else { return nil }
            let local = point.applying(fixed.transform.inverted())
            if let layer = fixed.page.pointerTarget(at: local)?.layer {
                guard layer.svgVisible else { return nil }
                switch layer.content {
                case .image(let reference, _):
                    if layer.usesPaintOrderForHitTesting, hit(at: point, onPage: index) != nil { return nil }
                    return preview(reference)
                case .positionedImage(let image):
                    return hit(at: point, onPage: index) == nil ? preview(image.reference) : nil
                case .background(let background): return background.source.reference.map { preview($0) }
                default: return nil
                }
            }
        }
        for column in page.columns where column.bounds.contains(point) {
            for line in column.lines where line.bounds.contains(point) {
                if let image = text.attachments(in: line.layoutRange).first(where: { inlineImageRect($0, on: line).contains(point) }) {
                    return preview(image.reference)
                }
            }
        }
        return nil
    }

    public func imagePanOffset(for point: LayoutPagePoint, onPage index: Int, viewport: CGSize, at viewportPoint: CGPoint? = nil) -> CGPoint? {
        guard let rect = fixedPageBounds(onPage: index) else { return nil }
        return point.panOffset(in: rect, canvas: pages[index].size, viewport: viewport,
                                                 at: viewportPoint ?? CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }

    public func showsFixedPoint(_ point: LayoutPagePoint, onPage index: Int, in visible: CGRect) -> Bool {
        guard let rect = fixedPageBounds(onPage: index), !rect.isEmpty, !visible.isEmpty,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return false }
        let x = rect.minX + rect.width * point.x
        let y = rect.minY + rect.height * point.y
        return (visible.minX...visible.maxX).contains(x) && (visible.minY...visible.maxY).contains(y)
    }

    public func showsFixedRegion(_ region: CGRect, onPage index: Int, in visible: CGRect) -> Bool {
        guard let page = fixedPageBounds(onPage: index), !page.isEmpty, !visible.isEmpty else { return false }
        let target = CGRect(x: page.minX + page.width * region.minX, y: page.minY + page.height * region.minY,
                            width: page.width * region.width, height: page.height * region.height)
        return visible.insetBy(dx: -1, dy: -1).contains(target)
    }

    public func fixedRegion(for fragment: String) -> CGRect? {
        guard let fixedAuthorSize else { return nil }
        if let id = EBookPageRegion.svgElementID(fragment),
           let element = chapter.element(withFragment: id), element.namespace == EBookMarkup.svgNamespace,
           let drawing = pages.first?.fixedDrawing, let bounds = drawing.page.graphicAnchors[element.path] {
            return EBookPageRegion.normalized(bounds, in: drawing.page.size)
        }
        return EBookPageRegion(fragment)?.normalized(in: fixedAuthorSize)
    }

    public var focusedRegionMagnification: CGFloat? {
        guard configuration.focusedRegion != nil, let fixedAuthorSize,
              let page = fixedPageBounds(onPage: 0) else { return nil }
        return (page.width / fixedAuthorSize.width) / Self.fixedPreset(fixedAuthorSize, configuration: configuration)
    }

    public func fixedPageBounds(onPage index: Int) -> CGRect? {
        guard pages.indices.contains(index) else { return nil }
        return pages[index].fixedDrawing?.rect ?? pages[index].image?.rect
    }

    public func fixedTextPoint(for offset: Int, onPage index: Int) -> LayoutPagePoint? {
        guard pages.indices.contains(index), let drawing = pages[index].fixedDrawing, chapter.text.length > 0 else { return nil }
        let start = scalarBoundary(min(offset, chapter.text.length - 1), affinity: .before)
        let end = scalarBoundary(start + 1, affinity: .after)
        let range = start..<end
        guard let rect = selectionRects(for: range, onPage: index).first
            ?? fixedEllipsisRects(for: range, drawing: drawing).first else { return nil }
        return imagePoint(at: CGPoint(x: rect.midX, y: rect.midY), onPage: index)
    }

    public func fixedGraphicPoint(for element: EBookChapter.Element) -> LayoutPagePoint? {
        guard let drawing = pages.first?.fixedDrawing,
              let rect = drawing.page.graphicAnchors[element.path] else { return nil }
        return LayoutPagePoint(x: rect.midX / drawing.page.size.width, y: rect.midY / drawing.page.size.height)
    }

    public func graphicalLink(at point: CGPoint, onPage index: Int) -> EBookChapter.Link? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let image = page.floatingImages.last(where: { $0.rect.contains(point) }) {
            return hit(at: point, onPage: index) == nil ? image.link : nil
        }
        if let image = page.spanningImages.first(where: { $0.rect.contains(point) }) { return image.link }
        if text.hasImageAlternatives || text.hasLinkedInlineImages, page.table == nil, page.fixedDrawing == nil {
            for column in page.columns where column.admits(point) {
                let local = point.applying(column.transform.inverted())
                guard column.bounds.contains(local) else { continue }
                for line in column.lines where line.bounds.contains(local) {
                    if let attachment = text.attachments(in: line.layoutRange).first(where: {
                        inlineImageRect($0, on: line).contains(local)
                    }) {
                        return attachment.link
                    }
                    if text.hasImageAlternatives, let hit = layoutHit(at: inlineCoordinate(local, on: line), on: line),
                       let alternative = text.alternative(at: hit.offset) { return alternative.link }
                }
            }
        }
        guard let fixed = page.fixedDrawing, fixed.rect.contains(point) else { return nil }
        let source = point.applying(fixed.transform.inverted())
        guard let layer = fixed.page.pointerTarget(at: source)?.layer else { return nil }
        if case .positionedText(let positioned) = layer.content {
            guard !layer.svgVisible, let range = positioned.cluster?.range else { return nil }
            return chapter.link(at: text.sourceOffset(forLayout: range.lowerBound), affinity: .after) ?? layer.link
        }
        if layer.usesPaintOrderForHitTesting, hit(at: point, onPage: index) != nil { return nil }
        return layer.link
    }

    /// Keep whole marks in painting order, including those spanning a page break.
    public func pageHighlights(_ highlights: [Highlight], onPage index: Int) -> [Highlight] {
        guard !highlights.isEmpty, pages.indices.contains(index) else { return [] }
        let page = pages[index]
        // Fixed drawings and table fragments have their own selection geometry.
        guard page.fixedDrawing == nil, page.table == nil else { return highlights }

        // Captions can be placed outside the main flow. Use the same line offsets
        // and source mapping as selectionRects, without inspecting individual runs.
        var lower = Int.max
        var upper = Int.min
        for column in page.columns {
            for line in column.lines {
                lower = min(lower, line.layoutRange.lowerBound)
                upper = max(upper, line.layoutRange.upperBound)
            }
        }
        guard lower <= upper else { return [] }
        return highlights.filter { mark in
            guard !mark.range.isEmpty, mark.range.lowerBound >= 0, mark.range.upperBound <= chapter.text.length else {
                return false
            }
            let range = chapter.expandingFormulas(in: mark.range)
            return text.layoutOffset(forSource: range.lowerBound, affinity: .after) < upper
                && text.layoutOffset(forSource: range.upperBound, affinity: .before) > lower
        }
    }

    public func selectionRects(for selection: Range<Int>, onPage index: Int) -> [CGRect] {
        guard pages.indices.contains(index), !selection.isEmpty, selection.lowerBound >= 0,
              selection.upperBound <= chapter.text.length else { return [] }
        if let table = pages[index].table {
            return tableSelectionRects(for: selection, onPage: index).map {
                $0.offsetBy(dx: table.frame.minX, dy: table.frame.minY).intersection(table.frame)
            }.filter { !$0.isEmpty }
        }
        let page = pages[index]
        if let fixed = page.fixedDrawing {
            return fixedSelection(selection, columns: page.columns, drawing: fixed).map {
                Self.clippedFixedBounds($0.rect, transform: $0.transform, clip: $0.clip, pathClip: $0.pathClip, warp: $0.warp)
            }.filter { !$0.isEmpty }
        }
        return selectionRects(for: selection, in: page.columns)
    }

    private func fixedSelection(_ selection: Range<Int>, columns: [Column], drawing: FixedDrawing)
        -> [(rect: CGRect, transform: CGAffineTransform, clip: CGRect, pathClip: CGPath?, warp: EBookFixedPage.TextWarp?)] {
        columns.flatMap { column in
            let transform = column.transform.concatenating(drawing.transform)
            let clip = column.clipInPage.map { $0.applying(drawing.transform).intersection(drawing.rect) } ?? drawing.rect
            let pathClip = column.clipPathInPage.map { EBookSVGClips.map($0, through: drawing.transform) }
            return selectionRects(for: selection, in: [column]).map { ($0, transform, clip, pathClip, column.warp) }
        }
    }

    private static func clippedFixedBounds(_ rect: CGRect, transform: CGAffineTransform,
                                           clip: CGRect, pathClip: CGPath?, warp: EBookFixedPage.TextWarp? = nil) -> CGRect {
        if let warp {
            let outline = EBookSVGClips.map(warp.outline(CGPath(rect: rect, transform: nil)), through: transform)
            let bounds = outline.boundingBoxOfPath
            guard bounds.intersects(clip) else { return .null }
            let visible = clip.contains(bounds) ? outline : outline.intersection(CGPath(rect: clip, transform: nil))
            return (pathClip.map { visible.intersection($0) } ?? visible).boundingBoxOfPath
        }
        let bounds = rect.applying(transform).intersection(clip)
        guard !bounds.isEmpty, let pathClip else { return bounds }
        let outline = EBookSVGClips.map(CGPath(rect: rect, transform: nil), through: transform)
        return outline.intersection(pathClip).intersection(CGPath(rect: clip, transform: nil)).boundingBoxOfPath
    }

    #if os(macOS)
    public struct DictionaryPresentation {
        public init(string: NSAttributedString, baseline: CGPoint) {
            self.string = string
            self.baseline = baseline
        }

        public let string: NSAttributedString
        public let baseline: CGPoint
    }

    public func dictionaryPresentation(for selection: Range<Int>, word: String, onPage index: Int,
                                at point: CGPoint, inTableFragment: Bool) -> DictionaryPresentation? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        let start = text.layoutOffset(forSource: selection.lowerBound, affinity: .after)
        let end = text.layoutOffset(forSource: selection.upperBound, affinity: .before)
        guard start < end, end <= text.attributed.length,
              (text.attributed.string as NSString).substring(with: NSRange(start..<end)) == word else { return nil }

        let columns: [Column]
        if inTableFragment, let table = page.table {
            columns = table.fragment.cells.filter { $0.rect.contains(point) && selection.overlaps($0.source.range) }
                .map { Column(bounds: $0.rect, lines: $0.lines, frame: nil) }
        } else {
            columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        }
        let pageTransform = page.fixedDrawing?.transform ?? .identity
        for column in columns {
            let transform = column.transform.concatenating(pageTransform)
            guard column.warp == nil, transform.a > 0, transform.d > 0, abs(transform.a - transform.d) < 0.001,
                  abs(transform.b) < 0.001, abs(transform.c) < 0.001 else { continue }
            let local = point.applying(transform.inverted())
            guard column.bounds.contains(local),
                  column.admits(point.applying(pageTransform.inverted())),
                  let line = column.lines.first(where: {
                      $0.mode == .horizontal && $0.layoutRange.lowerBound <= start && end <= $0.layoutRange.upperBound
                          && $0.bounds.insetBy(dx: -1, dy: -1).contains(local)
                  }) else { continue }

            guard let leading = line.inlineOffset(at: start), let trailing = line.inlineOffset(at: end, affinity: .before),
                  leading.isFinite, trailing.isFinite, leading != trailing else { continue }
            let query = NSMutableAttributedString(string: word)
            var styled = 0
            for run in CTLineGetGlyphRuns(line.line) as! [CTRun] {
                guard let source = line.originalRange(of: run) else { continue }
                let a = max(start, source.lowerBound)
                let b = min(end, source.upperBound)
                guard a < b else { continue }
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let font = attributes[kCTFontAttributeName] as AnyObject?,
                      CFGetTypeID(font) == CTFontGetTypeID() else { continue }
                let textFont = font as! CTFont
                let size = CTFontGetSize(textFont) * transform.a
                let scaled = CTFontCreateCopyWithAttributes(textFont, size, nil, nil)
                var style: [NSAttributedString.Key: Any] = [.font: scaled]
                if let color = attributes[kCTForegroundColorAttributeName] as AnyObject?,
                   CFGetTypeID(color) == CGColor.typeID {
                    style[.foregroundColor] = NSColor(cgColor: color as! CGColor)
                }
                if let kern = attributes[kCTKernAttributeName] as? NSNumber {
                    style[.kern] = CGFloat(kern.doubleValue) * transform.a
                }
                if let tracking = attributes[kCTTrackingAttributeName] as? NSNumber {
                    style[.init(kCTTrackingAttributeName as String)] = CGFloat(tracking.doubleValue) * transform.a
                }
                if let ligatures = attributes[kCTLigatureAttributeName] { style[.ligature] = ligatures }
                query.addAttributes(style, range: NSRange(location: a - start, length: b - a))
                styled += b - a
            }
            guard styled == query.length else { continue }
            let baseline = CGPoint(x: line.baseline.x + min(leading, trailing), y: line.baseline.y).applying(transform)
            return DictionaryPresentation(string: query, baseline: baseline)
        }
        return nil
    }
    #endif

    public func selectionCaret(at offset: Int, edge: LayoutSelectionEdge, onPage index: Int) -> SelectionCaret? {
        guard pages.indices.contains(index), pages[index].table == nil, pages[index].fixedDrawing == nil,
              chapter.text.isScalarBoundary(offset) else { return nil }
        let target = text.layoutOffset(forSource: offset, affinity: edge.affinity)
        let character = edge == .start ? target : target - 1
        for column in pages[index].columns {
            for line in column.lines where line.layoutRange.contains(character) {
                if !line.isFloatingCaption, text.isConcealedCaption(at: character) { continue }
                if let placement = combinedPlacements(on: line).first(where: {
                    let source = $0.item.group.source
                    return source.lowerBound < offset && offset < source.upperBound
                }) {
                    let group = placement.item.group
                    let local = offset - group.source.lowerBound
                    let inline = CTLineGetOffsetForStringIndex(group.line, local, nil)
                    let rect = placement.rect.intersection(column.bounds)
                    guard !rect.isEmpty, inline.isFinite else { return nil }
                    let x = min(max(placement.x(at: inline), rect.minX), rect.maxX)
                    let knob = CGPoint(x: x, y: edge == .start ? rect.minY - 3 : rect.maxY + 3)
                    return SelectionCaret(bar: CGRect(x: x - 1, y: rect.minY, width: 2, height: rect.height), knob: knob)
                }
                let runs = CTLineGetGlyphRuns(line.line) as! [CTRun]
                let run = runs.first { candidate in
                    line.originalRange(of: candidate)?.contains(character) == true
                }
                guard let raw = line.stringIndex(target, affinity: edge.affinity) else { continue }
                let visual = run.flatMap { line.mode == .horizontal ? Self.runBounds($0) : Self.verticalRunBounds($0, on: line.line) }
                let inline = visual.map { Self.caret(on: line.line, at: raw, inside: $0) }
                    ?? CTLineGetOffsetForStringIndex(line.line, raw, nil)
                guard inline.isFinite else { return nil }
                let visible = line.bounds.intersection(column.bounds)
                guard !visible.isEmpty else { return nil }
                if line.mode == .horizontal {
                    let x = min(max(column.bounds.minX, line.baseline.x + inline), column.bounds.maxX)
                    let y = edge == .start ? visible.minY - 3 : visible.maxY + 3
                    return SelectionCaret(bar: CGRect(x: x - 1, y: visible.minY, width: 2, height: visible.height),
                                          knob: CGPoint(x: x, y: y))
                }
                let y = min(max(column.bounds.minY, line.baseline.y + inline), column.bounds.maxY)
                let right = (edge == .start) == (line.mode == .verticalRightToLeft)
                let x = right ? visible.maxX + 3 : visible.minX - 3
                return SelectionCaret(bar: CGRect(x: visible.minX, y: y - 1, width: visible.width, height: 2),
                                      knob: CGPoint(x: x, y: y))
            }
        }
        return nil
    }

    public func tableSelectionRects(for selection: Range<Int>, onPage index: Int, underline: Bool = false) -> [CGRect] {
        guard pages.indices.contains(index), let table = pages[index].table else { return [] }
        let columns = table.fragment.cells.filter { selection.overlaps($0.source.range) }
            .map { Column(bounds: $0.rect, lines: $0.lines, frame: nil) }
        return selectionRects(for: selection, in: columns, underline: underline)
    }

    private func selectionRects(for selection: Range<Int>, in columns: [Column], underline: Bool = false) -> [CGRect] {
        let selection = chapter.expandingFormulas(in: selection)
        let start = text.layoutOffset(forSource: selection.lowerBound, affinity: .after)
        let end = text.layoutOffset(forSource: selection.upperBound, affinity: .before)
        var rectangles: [CGRect] = []
        for column in columns {
            for line in column.lines where start < line.layoutRange.upperBound && end > line.layoutRange.lowerBound {
                let firstRect = rectangles.count
                let formulas = formulaPlacements(on: line).filter { selection.overlaps($0.item.formula.range) }
                rectangles += formulas.map { $0.rect.intersection(column.bounds) }.filter { !$0.isEmpty }
                let combinations = combinedPlacements(on: line).filter { selection.overlaps($0.item.group.source) }
                rectangles += combinations.flatMap { combinedSelection(selection, in: $0) }
                    .map { $0.intersection(column.bounds) }.filter { !$0.isEmpty }
                let runs = CTLineGetGlyphRuns(line.line) as! [CTRun]
                // Projected inlines contain invisible object runs that can widen or heighten
                // the line. The object reserves layout space, while selection follows the text.
                let hasInlineObject = line.projection != nil && runs.contains { run in
                    line.originalRange(of: run) == nil
                        && (CTRunGetAttributes(run) as NSDictionary)[kCTRunDelegateAttributeName] != nil
                }
                for run in runs {
                    guard let range = line.originalRange(of: run) else { continue }
                    if !line.isFloatingCaption, text.isConcealedCaption(at: range.lowerBound) { continue }
                    if text.alternative(at: range.lowerBound) != nil ||
                        formulas.contains(where: { $0.item.layoutOffset == range.lowerBound && range.count == 1 }) ||
                        combinations.contains(where: { $0.item.layoutOffset == range.lowerBound && range.count == 1 }) { continue }
                    let lower = max(range.lowerBound, start, line.layoutRange.lowerBound)
                    let upper = min(range.upperBound, end, line.layoutRange.upperBound)
                    guard lower < upper, let first = line.stringIndex(lower),
                          let last = line.stringIndex(upper, affinity: .before) else { continue }
                    let nativeVertical = (CTRunGetAttributes(run) as NSDictionary)[kCTVerticalFormsAttributeName] as? Bool == true
                    let visual = line.mode == .horizontal && !nativeVertical
                        ? Self.runBounds(run) : Self.verticalRunBounds(run, on: line.line)
                    if let visual {
                        let a = Self.caret(on: line.line, at: first, inside: visual)
                        let b = Self.caret(on: line.line, at: last, inside: visual)
                        let band = hasInlineObject ? Self.selectionBand(for: run, upright: line.mode != .horizontal && nativeVertical) : nil
                        let rect = inlineRect(on: line, start: min(a, b), length: abs(b - a), band: band)
                            .intersection(column.bounds)
                        if !rect.isNull, rect.width > 0, rect.height > 0 { rectangles.append(rect) }
                    }
                }
                if underline {
                    for index in firstRect..<rectangles.count {
                        rectangles[index] = underlineRect(rectangles[index], mode: line.mode)
                    }
                }
            }
        }
        return rectangles
    }

    private func underlineRect(_ rect: CGRect, mode: EBookWritingMode) -> CGRect {
        if mode == .horizontal {
            let thickness = min(2.5, rect.height * 0.09)
            return CGRect(x: rect.minX, y: rect.maxY - thickness, width: rect.width, height: thickness)
        }
        let thickness = min(2.5, rect.width * 0.09)
        let x = mode == .verticalRightToLeft ? rect.maxX - thickness : rect.minX
        return CGRect(x: x, y: rect.minY, width: thickness, height: rect.height)
    }

    /// The caller provides a context whose origin is the top left and whose y axis points down.
    public func draw(page index: Int, in context: CGContext, selection: Range<Int>? = nil, highlights: [Highlight] = [],
              rubyMatch: EBookChapter.RubySearchMatch? = nil, fillsPaper: Bool = true) {
        guard pages.indices.contains(index) else { return }
        let page = pages[index]
        context.saveGState()
        defer { context.restoreGState() }
        let sheet = CGRect(origin: .zero, size: page.size)
        context.clip(to: sheet)
        if fillsPaper {
            context.setFillColor(EBookTypography.background(configuration.appearance.theme))
            context.fill(sheet)
        }
        if let table = page.table {
            context.clip(to: table.frame)
            context.translateBy(x: table.frame.minX, y: table.frame.minY)
            drawTable(onPage: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch)
            return
        }
        if let fixed = page.fixedDrawing {
            drawFixed(fixed, in: context)
            drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
            drawRubyMatch(rubyMatch, page: index, in: context)
            return
        }
        for table in page.inlineTables {
            context.saveGState()
            context.clip(to: table.frame)
            context.translateBy(x: table.frame.minX, y: table.frame.minY)
            drawTableGrid(table.fragment, in: context)
            context.restoreGState()
        }
        for image in page.floatingImages { drawImage(.init(reference: image.reference, rect: image.rect), in: context) }
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights)
        if let image = page.image { drawImage(image, in: context) }
        for column in page.columns { drawColumn(column, pageHeight: page.size.height, in: context) }
        for image in page.spanningImages { drawImage(.init(reference: image.reference, rect: image.rect), in: context) }
        if let image = page.followingIllustration { drawImage(image.placement, in: context) }
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    private func drawHighlights(page index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                                table: Bool = false) {
        func fill(_ range: Range<Int>, underline: Bool = false) {
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= chapter.text.length else { return }
            if let fixed = pages[index].fixedDrawing {
                for selection in fixedSelection(range, columns: pages[index].columns, drawing: fixed) {
                    context.saveGState()
                    context.clip(to: selection.clip)
                    if let path = selection.pathClip {
                        context.addPath(path)
                        context.clip()
                    }
                    context.concatenate(selection.transform)
                    let rect = underline ? underlineRect(selection.rect, mode: writingMode) : selection.rect
                    if let warp = selection.warp {
                        context.addPath(warp.outline(CGPath(rect: rect, transform: nil)))
                        context.fillPath()
                    } else {
                        context.fill(rect)
                    }
                    context.restoreGState()
                }
            } else if table {
                context.fill(tableSelectionRects(for: range, onPage: index, underline: underline))
            } else {
                context.fill(selectionRects(for: range, in: pages[index].columns, underline: underline))
            }
        }
        for highlight in highlights {
            let underline = highlight.style == .underline
            context.setFillColor(underline ? LayoutDecoration.underlineInk : highlight.color.epubColor(alpha: 0.40))
            fill(highlight.range, underline: underline)
        }
        if let selection {
            context.setFillColor(CGColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42))
            fill(selection)
        }
    }

    public func drawTable(onPage index: Int, in context: CGContext, selection: Range<Int>?, highlights: [Highlight],
                   rubyMatch: EBookChapter.RubySearchMatch? = nil) {
        guard pages.indices.contains(index), let table = pages[index].table else { return }
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(table.fragment, in: context)
        drawHighlights(page: index, in: context, selection: selection, highlights: highlights, table: true)
        drawTableText(table.fragment, in: context)
        drawRubyMatch(rubyMatch, page: index, in: context)
    }

    public func drawTablePreview(_ fragment: EBookTableLayout.Fragment, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        drawTableGrid(fragment, in: context, insetOuterBorder: true)
        drawTableText(fragment, in: context)
    }

    private func drawTableText(_ fragment: EBookTableLayout.Fragment, in context: CGContext) {
        let visible = context.boundingBoxOfClipPath
        for cell in fragment.cells where cell.rect.intersects(visible) {
            for line in cell.lines {
                drawColumn(Column(bounds: cell.rect, lines: [line], frame: nil), pageHeight: fragment.height, in: context)
            }
        }
    }

    private func drawTableGrid(_ fragment: EBookTableLayout.Fragment, in context: CGContext,
                               insetOuterBorder: Bool = false) {
        let dark = configuration.appearance.theme == .dark
        let bounds = CGRect(x: 0, y: 0, width: fragment.width, height: fragment.height)
        let lineWidth: CGFloat = 0.65
        // Leave room for the outer stroke when the preview clip rounds down to a device pixel.
        let strokeBounds = bounds.insetBy(dx: lineWidth, dy: lineWidth)
        context.setFillColor(EBookTypography.background(configuration.appearance.theme))
        context.fill(bounds)
        let visible = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        for cell in fragment.cells where !cell.caption && cell.rect.intersects(visible) {
            if cell.header {
                context.setFillColor(CGColor(gray: dark ? 0.19 : 0.86, alpha: 0.48))
                context.fill(cell.rect)
            }
            context.setStrokeColor(CGColor(gray: dark ? 0.7 : 0.2, alpha: 0.45))
            context.setLineWidth(lineWidth)
            context.stroke(insetOuterBorder ? cell.rect.intersection(strokeBounds) : cell.rect)
        }
    }

    /// Table results use the scrollable table's local coordinates, like its selection rectangles.
    public func rubySearchRects(for match: EBookChapter.RubySearchMatch, onPage index: Int) -> [CGRect] {
        guard pages.indices.contains(index) else { return [] }
        let page = pages[index]
        let columns = page.table.map { table in
            table.fragment.cells.filter { !$0.repeatHeading && $0.source.range.overlaps(match.base) }
                .map { Column(bounds: $0.rect, lines: $0.lines, frame: nil) }
        } ?? page.columns
        return columns.flatMap { column in
            let fixed = page.fixedDrawing?.transform ?? .identity
            let transform = column.transform.concatenating(fixed)
            let clip = column.clipInPage.map { $0.applying(fixed) } ?? page.fixedDrawing?.rect
            return column.lines.flatMap { line in
                rubyPlacements(on: line).filter { $0.group.source.path == match.path }.flatMap { note in
                    rubySearchRects(for: match.range, in: note, mode: line.mode)
                        .map { $0.intersection(column.bounds) }
                        .filter { !$0.isEmpty }
                        .map { $0.applying(transform) }
                        .map { rect in clip.map { rect.intersection($0) } ?? rect }
                        .filter { !$0.isEmpty }
                }
            }
        }
    }

    private func drawRubyMatch(_ match: EBookChapter.RubySearchMatch?, page: Int, in context: CGContext) {
        guard let match else { return }
        context.setFillColor(CGColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42))
        context.fill(rubySearchRects(for: match, onPage: page))
    }

    private func drawColumn(_ column: Column, pageHeight: CGFloat, in context: CGContext) {
        drawText(column, pageHeight: pageHeight, in: context)
        guard text.hasInlineDrawings else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: column.bounds)
        for line in column.lines {
            for placement in combinedPlacements(on: line) { drawCombinedText(placement, in: context) }
            for note in rubyPlacements(on: line) { drawRuby(note, mode: line.mode, in: context) }
            for placement in formulaPlacements(on: line) {
                context.saveGState()
                if line.mode == .horizontal {
                    context.translateBy(x: placement.rect.minX, y: placement.rect.minY)
                } else {
                    context.translateBy(x: placement.rect.maxX, y: placement.rect.minY)
                    context.rotate(by: .pi / 2)
                }
                drawFormula(placement.item, in: context, scale: placement.item.pageScale)
                context.restoreGState()
            }
            for attachment in text.attachments(in: line.layoutRange) {
                let rect = inlineImageRect(attachment, on: line)
                drawImage(.init(reference: attachment.reference, rect: rect), in: context)
            }
        }
    }

    private func inlineImageRect(_ attachment: EBookLayoutText.Attachment, on line: Line) -> CGRect {
        let a = CTLineGetOffsetForStringIndex(line.line, attachment.layoutOffset, nil)
        let b = CTLineGetOffsetForStringIndex(line.line, attachment.layoutOffset + 1, nil)
        let inline = min(a, b)
        let origin = line.mode == .horizontal
            ? CGPoint(x: line.baseline.x + inline, y: line.baseline.y - attachment.size.height)
            : CGPoint(x: line.baseline.x, y: line.baseline.y + inline)
        return CGRect(origin: origin, size: attachment.size)
    }

    public func formula(at point: CGPoint, onPage index: Int) -> EmbeddedFormula? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.inlineTables.first(where: { $0.frame.contains(point) }) {
            return tableFormula(at: CGPoint(x: point.x - table.frame.minX, y: point.y - table.frame.minY),
                                in: table.fragment)
        }
        if let fixed = page.fixedDrawing, !fixed.rect.contains(point) { return nil }
        let point = page.fixedDrawing.map { point.applying($0.transform.inverted()) } ?? point
        let columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        for column in columns where column.admits(point) {
            let point = column.warp?.sourcePoint(at: point) ?? point.applying(column.transform.inverted())
            guard column.bounds.contains(point) else { continue }
            for line in column.lines where line.bounds.contains(point) {
                if let item = formulaPlacements(on: line).first(where: { $0.rect.contains(point) })?.item { return item }
            }
        }
        return nil
    }

    public func expandableFormulas(onPage index: Int) -> [EmbeddedFormula] {
        guard pages.indices.contains(index) else { return [] }
        if let table = pages[index].table {
            return table.fragment.readingRanges.flatMap { text.formulas(in: $0) }.filter(\.canExpand)
        }
        let page = pages[index]
        return text.formulas(in: page.layoutRange).filter {
            $0.canExpand && (page.fixedDrawing == nil || !selectionRects(for: $0.formula.range, onPage: index).isEmpty)
        }
    }

    private func formulaPlacements(on line: Line) -> [FormulaPlacement] {
        text.formulas(in: line.layoutRange).compactMap { item in
            guard let a = line.inlineOffset(at: item.layoutOffset),
                  let b = line.inlineOffset(at: item.layoutOffset + 1, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            let start = min(a, b)
            let scale = item.pageScale
            let rect: CGRect
            if line.mode == .horizontal {
                rect = CGRect(x: line.baseline.x + start, y: line.baseline.y - item.ascent * scale,
                              width: item.width * scale, height: item.size.height * scale)
            } else {
                rect = CGRect(x: line.baseline.x - item.descent * scale, y: line.baseline.y + start,
                              width: item.size.height * scale, height: item.width * scale)
            }
            return FormulaPlacement(item: item, rect: rect)
        }
    }

    public func drawFormula(_ item: EmbeddedFormula, in context: CGContext, scale: CGFloat) {
        switch item.drawing {
        case .math(let math): math.draw(in: context, baseline: CGPoint(x: 0, y: item.ascent * scale), scale: scale)
        case .image(let reference):
            let size = CGSize(width: item.width * scale, height: item.size.height * scale)
            drawImage(.init(reference: reference, rect: CGRect(origin: .zero, size: size)), in: context, followsTheme: false)
        }
    }

    private func drawFixed(_ fixed: FixedDrawing, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: fixed.rect)
        context.concatenate(fixed.transform)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: fixed.page.size))
        fixed.page.draw(in: context, scale: fixed.scale) { address, _, _, _, context in
            if let column = fixed.textLayers[address] { self.drawColumn(column, pageHeight: fixed.page.size.height, in: context) }
        } drawImage: { reference, rect, context, decodeSize, svgImageElement, sampling in
            self.drawImage(.init(reference: reference, rect: rect), in: context,
                           decodeSize: decodeSize, svgImageElement: svgImageElement, sampling: sampling)
        }
    }

    private func rubyPlacements(on line: Line) -> [RubyPlacement] {
        text.rubies(in: line.layoutRange).compactMap { mark in
            let group = mark.group
            let start = text.layoutOffset(forSource: group.base.lowerBound, affinity: .after)
            let end = min(line.layoutRange.upperBound, text.layoutOffset(forSource: group.base.upperBound, affinity: .before))
            guard start < end, start >= line.layoutRange.lowerBound else { return nil }
            guard let a = line.inlineOffset(at: start), let b = line.inlineOffset(at: end, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(group.line, &ascent, &descent, nil))
            guard width.isFinite, width > 0 else { return nil }
            let scale = min(1, max(0.55, abs(b - a) / width))
            let along = (a + b - width * scale) / 2
            let separation = group.baseAscent + (descent + 1) * scale
            if line.mode == .horizontal {
                let baseline = CGPoint(x: line.baseline.x + along, y: line.baseline.y - separation)
                let bounds = CGRect(x: baseline.x, y: baseline.y - ascent * scale, width: width * scale, height: (ascent + descent) * scale)
                return RubyPlacement(group: group, baseline: baseline, bounds: bounds, scale: scale)
            }
            let baseline = CGPoint(x: line.baseline.x + separation, y: line.baseline.y + along)
            let bounds = CGRect(x: baseline.x - descent * scale, y: baseline.y, width: (ascent + descent) * scale, height: width * scale)
            return RubyPlacement(group: group, baseline: baseline, bounds: bounds, scale: scale)
        }
    }

    private func rubySearchRects(for range: Range<Int>, in note: RubyPlacement, mode: EBookWritingMode) -> [CGRect] {
        let line = note.group.line
        return (CTLineGetGlyphRuns(line) as! [CTRun]).compactMap { run in
            let indices = CTRunGetStringRange(run)
            let start = max(range.lowerBound, indices.location)
            let end = min(range.upperBound, indices.location + indices.length)
            guard start < end else { return nil }
            let bounds = mode == .horizontal ? Self.runBounds(run) : Self.verticalRunBounds(run, on: line)
            guard let bounds else { return nil }
            let a = Self.caret(on: line, at: start, inside: bounds) * note.scale
            let b = Self.caret(on: line, at: end, inside: bounds) * note.scale
            let offset = min(a, b)
            let width = abs(b - a)
            if mode == .horizontal {
                return CGRect(x: note.baseline.x + offset, y: note.bounds.minY, width: width, height: note.bounds.height)
            }
            return CGRect(x: note.bounds.minX, y: note.baseline.y + offset, width: note.bounds.width, height: width)
        }
    }

    private func combinedPlacements(on line: Line) -> [CombinedPlacement] {
        text.combinations(in: line.layoutRange).compactMap { item in
            guard let a = line.inlineOffset(at: item.layoutOffset),
                  let b = line.inlineOffset(at: item.layoutOffset + 1, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            let rect = CGRect(x: line.baseline.x - item.group.descent, y: line.baseline.y + min(a, b),
                              width: item.group.em, height: item.group.em)
            return CombinedPlacement(item: item, rect: rect)
        }
    }

    private func combinedSelection(_ selection: Range<Int>, in placement: CombinedPlacement) -> [CGRect] {
        let group = placement.item.group
        let overlap = group.source.clamped(to: selection)
        if overlap == group.source { return [placement.rect] }
        let lower = overlap.lowerBound - group.source.lowerBound
        let upper = overlap.upperBound - group.source.lowerBound
        return (CTLineGetGlyphRuns(group.line) as! [CTRun]).compactMap { run in
            let range = CTRunGetStringRange(run)
            let start = max(lower, range.location)
            let end = min(upper, range.location + range.length)
            guard start < end, let visual = Self.runBounds(run) else { return nil }
            let a = placement.x(at: Self.caret(on: group.line, at: start, inside: visual))
            let b = placement.x(at: Self.caret(on: group.line, at: end, inside: visual))
            return CGRect(x: min(a, b), y: placement.rect.minY, width: abs(b - a), height: placement.rect.height)
                .intersection(placement.rect)
        }
    }

    private func drawCombinedText(_ placement: CombinedPlacement, in context: CGContext) {
        let group = placement.item.group
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: placement.baseline.x, y: placement.baseline.y)
        context.scaleBy(x: group.scale.width, y: -group.scale.height)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(group.line, context)
    }

    private func drawRuby(_ note: RubyPlacement, mode: EBookWritingMode, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: note.baseline.x, y: note.baseline.y)
        context.scaleBy(x: note.scale, y: -note.scale)
        if mode != .horizontal { context.rotate(by: -.pi / 2) }
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(note.group.line, context)
    }

    private func drawText(_ column: Column, pageHeight: CGFloat, in context: CGContext) {
        let vertical = column.lines.first.map { $0.mode != .horizontal } ?? false
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: pageHeight)
        context.scaleBy(x: 1, y: -1)
        let textBounds = CGRect(x: column.bounds.minX, y: pageHeight - column.bounds.maxY,
                                width: column.bounds.width, height: column.bounds.height)
        context.saveGState()
        context.clip(to: textBounds)
        context.textMatrix = .identity
        if let frame = column.frame {
            CTFrameDraw(frame, context)
        } else {
            for line in column.lines {
                context.saveGState()
                context.translateBy(x: line.baseline.x, y: pageHeight - line.baseline.y)
                if vertical { context.rotate(by: -.pi / 2) }
                context.textPosition = .zero
                CTLineDraw(line.line, context)
                context.restoreGState()
            }
        }
        context.restoreGState()
        if vertical {
            // The top margin gives shifted glyphs at the start of a column room to draw.
            context.clip(to: CGRect(x: textBounds.minX, y: textBounds.minY, width: textBounds.width,
                                    height: pageHeight - textBounds.minY))
            for line in column.lines { drawLiftedDescenders(on: line, pageHeight: pageHeight, in: context) }
        }
    }

    private func drawLiftedDescenders(on line: Line, pageHeight: CGFloat, in context: CGContext) {
        let colorKey = kCTUnderlineColorAttributeName as String
        let liftKey = EBookTypography.verticalDescenderLift.rawValue
        let runs = (CTLineGetGlyphRuns(line.line) as! [CTRun]).compactMap { run -> (CTRun, CTFont, CGFloat, CGColor)? in
            let attributes = CTRunGetAttributes(run) as! [String: Any]
            guard let lift = attributes[liftKey] as? CGFloat, let color = attributes[colorKey],
                  let font = attributes[kCTFontAttributeName as String] else { return nil }
            return (run, font as! CTFont, lift, color as! CGColor)
        }
        guard !runs.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: line.baseline.x, y: pageHeight - line.baseline.y)
        context.rotate(by: -.pi / 2)
        for (run, font, lift, color) in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &positions)
            context.setFillColor(color)
            context.textMatrix = CTRunGetTextMatrix(run)
            // Negative inline displacement moves the rotated glyph toward the top of the page.
            for index in positions.indices { positions[index].x -= lift }
            CTFontDrawGlyphs(font, &glyphs, &positions, count, context)
        }
    }

    private func drawImage(_ placement: ImagePlacement, in context: CGContext, decodeSize: CGFloat? = nil,
                           followsTheme: Bool = true, svgImageElement: Bool = false,
                           sampling: EBookImageSampling = .auto) {
        guard imageDimensions[placement.reference] != .pending else { return }
        if package.isSVGImage(placement.reference) {
            svgImages.draw(placement.reference, in: placement.rect, context: context, svgImageElement: svgImageElement)
            return
        }
        let length = decodeSize ?? max(placement.rect.width, placement.rect.height)
        let maxSize = sampling.preservesSourcePixels ? 4096 : Int(min(4096, max(1, (length * 3).rounded(.up))))
        let removesWhite = followsTheme && !chapter.fixedMarkup && configuration.appearance.theme == .paper
        let request = EBookDecodedImages.Request(reference: placement.reference, maxSize: maxSize, removesWhite: removesWhite)
        guard let image = imageCache.image(request, in: package) else { return }
        sampling.draw(image, in: placement.rect, context: context)
    }

    public func illustrationsToDecode(onPage index: Int) -> [EBookDecodedImages.Request] {
        guard pages.indices.contains(index) else { return [] }
        let page = pages[index]
        var illustrations = page.floatingImages.map { ImagePlacement(reference: $0.reference, rect: $0.rect) }
        illustrations += page.spanningImages.map { ImagePlacement(reference: $0.reference, rect: $0.rect) }
        if let image = page.image { illustrations.append(image) }
        if let following = page.followingIllustration { illustrations.append(following.placement) }
        for column in page.columns {
            for line in column.lines {
                illustrations += text.attachments(in: line.layoutRange).map {
                    .init(reference: $0.reference, rect: inlineImageRect($0, on: line))
                }
            }
        }
        let requests = illustrations.filter { !package.isSVGImage($0.reference) }.map { item in
            let size = Int(min(4096, max(1, (max(item.rect.width, item.rect.height) * 3).rounded(.up))))
            return EBookDecodedImages.Request(reference: item.reference, maxSize: size,
                                                   removesWhite: !chapter.fixedMarkup && configuration.appearance.theme == .paper)
        }
        return requests + (page.continuation?.layout.illustrationsToDecode(onPage: 0) ?? [])
    }

    private func scalarBoundary(_ offset: Int, affinity: TextAffinity) -> Int {
        guard offset > 0, offset < chapter.text.length else { return offset }
        let characters = chapter.text.string as NSString
        let cluster = characters.rangeOfComposedCharacterSequence(at: offset)
        guard offset != cluster.location else { return offset }
        return affinity == .before ? cluster.location : NSMaxRange(cluster)
    }

    private func inlineCoordinate(_ point: CGPoint, on line: Line) -> CGFloat {
        line.mode == .horizontal ? point.x - line.baseline.x : point.y - line.baseline.y
    }

    private static func selectionBand(for run: CTRun, upright: Bool) -> ClosedRange<CGFloat>? {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        _ = CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, nil)
        if upright, let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as AnyObject?,
           CFGetTypeID(font) == CTFontGetTypeID() {
            // Upright runs use the central baseline. Their typographic bounds can include
            // vertical layout bearings, while the painted glyph is centered in its em box.
            ascent = CTFontGetSize(font as! CTFont) / 2
            descent = ascent
        }
        guard ascent.isFinite, descent.isFinite, ascent + descent > 0 else { return nil }
        let ink = CTRunGetImageBounds(run, nil, CFRange())
        if !ink.isEmpty, ink.minY.isFinite, ink.maxY.isFinite {
            ascent = max(ascent, ink.maxY)
            descent = max(descent, -ink.minY)
        }
        return -descent...ascent
    }

    private func inlineRect(on line: Line, start: CGFloat, length: CGFloat, band: ClosedRange<CGFloat>?) -> CGRect {
        if line.mode == .horizontal {
            let top = band.map { line.baseline.y - $0.upperBound } ?? line.bounds.minY
            let bottom = band.map { line.baseline.y - $0.lowerBound } ?? line.bounds.maxY
            return CGRect(x: line.baseline.x + start, y: top, width: length, height: bottom - top)
        }
        let left = band.map { line.baseline.x + $0.lowerBound } ?? line.bounds.minX
        let right = band.map { line.baseline.x + $0.upperBound } ?? line.bounds.maxX
        return CGRect(x: left, y: line.baseline.y + start, width: right - left, height: length)
    }

    private static func caretAffinity(on line: CTLine, at offset: Int, to value: CGFloat) -> TextAffinity {
        var secondary: CGFloat = 0
        let primary = CTLineGetOffsetForStringIndex(line, offset, &secondary)
        return abs(value - primary) <= abs(value - secondary) ? .after : .before
    }

    private static func runBounds(_ run: CTRun) -> ClosedRange<CGFloat>? {
        let count = CTRunGetGlyphCount(run)
        guard count > 0 else { return nil }
        var start = CGPoint.zero
        var end = CGPoint.zero
        var lastAdvance = CGSize.zero
        CTRunGetPositions(run, CFRange(location: 0, length: 1), &start)
        CTRunGetPositions(run, CFRange(location: count - 1, length: 1), &end)
        CTRunGetAdvances(run, CFRange(location: count - 1, length: 1), &lastAdvance)
        let last = end.x + lastAdvance.width
        if start.x.isFinite, last.isFinite { return min(start.x, last)...max(start.x, last) }
        var positions = [CGPoint](repeating: .zero, count: count)
        var advances = [CGSize](repeating: .zero, count: count)
        CTRunGetPositions(run, CFRange(), &positions)
        CTRunGetAdvances(run, CFRange(), &advances)
        let boundaries = zip(positions, advances).flatMap { [$0.x, $0.x + $1.width] }.filter(\.isFinite)
        guard let lower = boundaries.min(), let upper = boundaries.max() else { return nil }
        return lower...upper
    }

    private static func verticalRunBounds(_ run: CTRun, on line: CTLine) -> ClosedRange<CGFloat>? {
        // A vertical run's glyph positions are in the rotated frame, but line carets use
        // distance along the line. At a bidi boundary, choose the caret pair for this run.
        let range = CTRunGetStringRange(run)
        let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil))
        return caretBounds(on: line, range: range.location..<range.location + range.length, width: width)
    }

    static func caretBounds(on line: CTLine, range: Range<Int>, width: CGFloat) -> ClosedRange<CGFloat>? {
        guard width.isFinite, width > 0 else { return nil }
        var secondaryStart: CGFloat = 0
        var secondaryEnd: CGFloat = 0
        let start = CTLineGetOffsetForStringIndex(line, range.lowerBound, &secondaryStart)
        let end = CTLineGetOffsetForStringIndex(line, range.upperBound, &secondaryEnd)
        var best: ClosedRange<CGFloat>?
        var error = CGFloat.infinity
        for a in [start, secondaryStart] where a.isFinite {
            for b in [end, secondaryEnd] where b.isFinite {
                let difference = abs(abs(b - a) - width)
                if difference < error {
                    error = difference
                    best = min(a, b)...max(a, b)
                }
            }
        }
        return best
    }

    private static func caret(on line: CTLine, at offset: Int, inside visual: ClosedRange<CGFloat>) -> CGFloat {
        var secondary: CGFloat = 0
        let primary = CTLineGetOffsetForStringIndex(line, offset, &secondary)
        let clippedPrimary = min(max(primary, visual.lowerBound), visual.upperBound)
        let clippedSecondary = min(max(secondary, visual.lowerBound), visual.upperBound)
        return abs(primary - clippedPrimary) <= abs(secondary - clippedSecondary) ? clippedPrimary : clippedSecondary
    }

    private static func columnBounds(_ configuration: Configuration, rightToLeft: Bool) -> [CGRect] {
        let viewport = configuration.viewport
        let margin = configuration.margin
        let inner = CGRect(origin: .zero, size: viewport).insetBy(dx: margin, dy: margin)
        guard configuration.columnCount == 2 else { return [inner] }
        let gutter = margin * 0.90
        let width = (inner.width - gutter) / 2
        let left = CGRect(x: inner.minX, y: inner.minY, width: width, height: inner.height)
        let right = CGRect(x: inner.midX + gutter / 2, y: inner.minY, width: width, height: inner.height)
        return rightToLeft ? [right, left] : [left, right]
    }

    private static func paginate(_ tables: [EBookTable], in chapter: EBookChapter, text: EBookLayoutText,
                                 css: EBookCSS, bounds: [CGRect], mode: EBookWritingMode,
                                 axes: [[Int]: EBookTableAxes], viewport: CGSize, range chapterRange: Range<Int>,
                                 inlineTables: Bool, continuedCaption: Int?) throws -> [Page] {
        var pages: [Page] = []
        let start = chapterRange.lowerBound
        var offset = start
        let string = text.attributed.string as NSString
        let setter = CTFramesetterCreateWithAttributedString(text.flowText)
        let captionSetter = text.hasFloatingCaptions ? CTFramesetterCreateWithAttributedString(text.attributed) : setter

        func appendText(endingAt end: Int) throws {
            guard offset < end, !string.substring(with: NSRange(offset..<end)).allSatisfy(\.isWhitespace) else { return }
            let usesMixedModes = text.horizontalBlocks.contains { $0.range.overlaps(offset..<end) }
            if let index = pages.indices.last, !pages[index].inlineTables.isEmpty, !usesMixedModes,
               text.nextSpan(in: offset..<end) == nil {
                let available = remainingTableColumns(in: pages[index], bounds: bounds, mode: mode)
                let fitted = try fillColumns(setter, captionSetter: captionSetter, layoutText: text, string: string,
                                             range: offset..<end, bounds: available, mode: mode,
                                             pageHeight: viewport.height, allowClippedLine: false)
                if fitted.end > offset {
                    pages[index].columns += fitted.columns
                    pages[index].floatingImages += fitted.floats
                    pages[index].layoutRange = pages[index].layoutRange.lowerBound..<fitted.end
                    offset = fitted.end
                }
            }
            if offset < end {
                if usesMixedModes {
                    pages += try paginateMixedWritingModes(text, bounds: bounds, mode: mode, viewport: viewport, range: offset..<end)
                } else {
                    pages += try paginate(text, bounds: bounds, mode: mode, viewport: viewport, range: offset..<end,
                                          continuedCaption: offset == start ? continuedCaption : nil)
                }
            }
        }

        func position(in slot: CGRect, width: CGFloat) -> CGPoint {
            CGPoint(x: mode == .verticalRightToLeft ? slot.maxX - width : slot.minX, y: slot.minY)
        }

        func appendInline(_ fragment: EBookTableLayout.Fragment, range: Range<Int>) {
            // Follow the previous text in the current column before advancing to the next.
            if let index = pages.indices.last, pages[index].table == nil, pages[index].continuedCaption == nil,
               let slot = remainingTableColumns(in: pages[index], bounds: bounds, mode: mode)
                .first(where: { fragment.height <= $0.height && fragment.width <= $0.width + 0.5 }) {
                placeInlineTable(fragment, at: position(in: slot, width: fragment.width), on: &pages[index])
                pages[index].layoutRange = pages[index].layoutRange.lowerBound..<range.upperBound
            } else {
                var page = Page(size: viewport, columns: [], layoutRange: range)
                placeInlineTable(fragment, at: position(in: bounds[0], width: fragment.width), on: &page)
                pages.append(page)
            }
        }

        for table in tables {
            let range = text.inclusiveLayoutRange(table.element.range)
            if range.lowerBound >= chapterRange.upperBound { break }
            guard !range.isEmpty, range.upperBound > offset else { continue }
            try appendText(endingAt: range.lowerBound)
            let slot = bounds[0]
            let tableAxes = axes[table.element.path] ?? EBookTableAxes(mode: mode, rightToLeft: false)
            let capacity = tableAxes.transpose(slot.size)
            let layout = try EBookTableLayout(table: table, text: text.attributed, chapter: chapter, css: css,
                                                  width: capacity.width, fitColumn: inlineTables, axes: tableAxes,
                                                  layoutRange: text.inclusiveLayoutRange)
            let whole = layout.whole
            if inlineTables, whole.width <= slot.width + 0.5, whole.height <= slot.height {
                appendInline(whole, range: range)
                offset = range.upperBound
                continue
            }
            for fragment in try layout.fragments(height: capacity.height) {
                let visible = CGSize(width: min(fragment.width, slot.width), height: min(fragment.height, slot.height))
                let rect = CGRect(origin: position(in: slot, width: visible.width), size: visible)
                pages.append(Page(size: viewport, columns: [], layoutRange: range,
                                  table: TablePage(fragment: fragment, whole: whole, frame: rect)))
            }
            offset = range.upperBound
        }
        try appendText(endingAt: chapterRange.upperBound)
        return pages
    }

    private static func remainingTableColumns(in page: Page, bounds: [CGRect], mode: EBookWritingMode = .horizontal) -> [CGRect] {
        var content = page.columns.flatMap { $0.lines.map(\.bounds) }
            + page.floatingImages.flatMap { [$0.exclusion, $0.rect] } + page.spanningImages.map(\.rect) + page.inlineTables.map(\.frame)
        if let image = page.followingIllustration { content.append(image.placement.rect) }
        let ends = bounds.map { slot -> CGFloat? in
            let used = content.lazy.filter { $0.intersects(slot) }
            switch mode {
            case .horizontal: return used.map(\.maxY).max()
            case .verticalRightToLeft: return used.map(\.minX).min()
            case .verticalLeftToRight: return used.map(\.maxX).max()
            }
        }
        let first = ends.lastIndex { $0 != nil } ?? bounds.startIndex
        return bounds.indices.dropFirst(first).compactMap { index in
            let slot = bounds[index]
            switch mode {
            case .horizontal:
                let top = ends[index].map { $0 + 8 } ?? slot.minY
                return top < slot.maxY ? CGRect(x: slot.minX, y: top, width: slot.width, height: slot.maxY - top) : nil
            case .verticalRightToLeft:
                let right = ends[index].map { $0 - 8 } ?? slot.maxX
                return right > slot.minX ? CGRect(x: slot.minX, y: slot.minY, width: right - slot.minX, height: slot.height) : nil
            case .verticalLeftToRight:
                let left = ends[index].map { $0 + 8 } ?? slot.minX
                return left < slot.maxX ? CGRect(x: left, y: slot.minY, width: slot.maxX - left, height: slot.height) : nil
            }
        }
    }

    private static func appendFollowingIllustration(to page: inout Page, after chapter: EBookChapter,
                                                     in package: any LayoutPublication, configuration: Configuration, bounds: [CGRect]) {
        guard chapter.text.length > 0, page.table == nil, page.continuedCaption == nil,
              page.followingIllustration == nil, let flowBook = package as? any ChapterFlowPublication,
              let section = flowBook.spine.indices.dropFirst(chapter.spineIndex + 1).first(where: { flowBook.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? flowBook.chapter(at: section), let element = following.standaloneIllustration,
              let reference = element.image, let original = try? imageSize(reference, in: flowBook) else { return }
        let column = bounds[0]
        let scale = min(1, column.width / original.width, column.height / original.height)
        let size = CGSize(width: original.width * scale, height: original.height * scale)
        guard let slot = remainingTableColumns(in: page, bounds: bounds).first(where: { size.height <= $0.height }) else { return }
        let frame = CGRect(x: slot.midX - size.width / 2, y: slot.minY, width: size.width, height: size.height)
        page.followingIllustration = .init(section: section, placement: .init(reference: reference, rect: frame),
                                           description: element.attributes["alt"] ?? "",
                                           speech: ImageSpeech.authored(for: element, in: following))
    }

    private static func openingPage(_ text: EBookLayoutText, in leaf: CGRect, viewport: CGSize,
                                    before end: Int) throws -> Page? {
        let limit = text.nextSpan(in: 0..<end)?.offset ?? end
        guard limit > 0 else { return nil }
        let setter = CTFramesetterCreateWithAttributedString(text.flowText)
        let caption = text.hasFloatingCaptions ? CTFramesetterCreateWithAttributedString(text.attributed) : setter
        let fitted = try fillColumns(setter, captionSetter: caption, layoutText: text, string: text.attributed.string as NSString,
                                     range: 0..<limit, bounds: [leaf], mode: .horizontal,
                                     pageHeight: viewport.height, allowClippedLine: false)
        guard fitted.end > 0, !fitted.columns.isEmpty else { return nil }
        return Page(size: viewport, columns: fitted.columns, layoutRange: 0..<fitted.end, floatingImages: fitted.floats)
    }

    private static func continuation(after page: Page, chapter: EBookChapter, in package: any LayoutPublication,
                                     configuration: Configuration, bounds: [CGRect]) -> Continuation? {
        let imageSection: Int
        if let image = page.followingIllustration {
            guard bounds[0].contains(image.placement.rect) else { return nil }
            imageSection = image.section
        } else {
            guard chapter.standaloneIllustration != nil, !page.columns.isEmpty else { return nil }
            imageSection = chapter.spineIndex
        }
        guard let leaf = remainingTableColumns(in: page, bounds: bounds).last,
              let section = package.spine.indices.dropFirst(imageSection + 1).first(where: { package.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? package.chapter(at: section), !following.isFixedPage,
              let first = following.elements.first(where: { !$0.range.isEmpty && $0.isBlock && !["html", "body", "section", "div"].contains($0.name) }),
              first.name == "p",
              let images = try? measureImages(reflowImages(in: following), in: package),
              let layout = try? EBookLayout(package: package, chapter: following, configuration: configuration,
                                                 imageDimensions: images, previous: nil, openingLeaf: leaf),
              let firstPage = layout.pages.first, firstPage.table == nil, !firstPage.columns.isEmpty,
              firstPage.columns.allSatisfy({ leaf.contains($0.bounds) }) else { return nil }
        return Continuation(layout: layout, frame: leaf)
    }

    private static func chapterContinuation(after page: Page, chapter: EBookChapter,
                                            in package: any LayoutPublication, configuration: Configuration,
                                            bounds: [CGRect]) -> Continuation? {
        guard package is any ChapterFlowPublication, bounds.count == 2,
              page.table == nil, page.continuedCaption == nil, page.followingIllustration == nil,
              page.spanningImages.isEmpty, !page.columns.isEmpty,
              page.columns.allSatisfy({ bounds[0].contains($0.bounds) }),
              let leaf = remainingTableColumns(in: page, bounds: bounds).last, leaf == bounds[1],
              let section = package.spine.indices.dropFirst(chapter.spineIndex + 1).first(where: { package.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? package.chapter(at: section), !following.isFixedPage,
              following.standaloneIllustration == nil,
              let images = try? measureImages(reflowImages(in: following), in: package),
              let layout = try? EBookLayout(package: package, chapter: following, configuration: configuration,
                                                 imageDimensions: images, previous: nil, openingLeaf: leaf),
              layout.writingMode == .horizontal, let first = layout.pages.first, first.table == nil,
              !first.columns.isEmpty, first.columns.allSatisfy({ leaf.contains($0.bounds) }) else { return nil }
        return Continuation(layout: layout, frame: leaf, isChapterOpening: true)
    }

    public static func illustrationHost(for chapter: EBookChapter, in package: any LayoutPublication,
                                 configuration: Configuration) -> EBookLayout? {
        guard configuration.appearance.flow == .paginated, let flowBook = package as? any ChapterFlowPublication, !chapter.isFixedPage,
              let image = flowBook.spine.indices.prefix(chapter.spineIndex).last(where: { flowBook.spine[$0].isLinear }),
              let imageChapter = try? flowBook.chapter(at: image), imageChapter.standaloneIllustration != nil else { return nil }
        if let previous = flowBook.spine.indices.prefix(image).last(where: { flowBook.spine[$0].isLinear }),
           let preceding = try? flowBook.chapter(at: previous),
           let host = try? EBookLayout(package: flowBook, chapter: preceding, configuration: configuration),
           host.followingIllustrationSection == image {
            return host.followingContinuation?.layout.chapter.spineIndex == chapter.spineIndex ? host : nil
        }
        let host = try? EBookLayout(package: flowBook, chapter: imageChapter, configuration: configuration)
        return host?.followingContinuation?.layout.chapter.spineIndex == chapter.spineIndex ? host : nil
    }

    private static func placeInlineTable(_ fragment: EBookTableLayout.Fragment, at origin: CGPoint, on page: inout Page) {
        let frame = CGRect(origin: origin, size: CGSize(width: fragment.width, height: fragment.height))
        page.inlineTables.append(TablePage(fragment: fragment, whole: fragment, frame: frame))
        for cell in fragment.cells {
            let bounds = cell.rect.offsetBy(dx: origin.x, dy: origin.y)
            for line in cell.lines {
                page.columns.append(Column(bounds: bounds, lines: [line.translated(x: origin.x, y: origin.y)], frame: nil))
            }
        }
    }

    private static func paginateMixedWritingModes(_ text: EBookLayoutText, bounds: [CGRect], mode: EBookWritingMode,
                                                   viewport: CGSize, range: Range<Int>) throws -> [Page] {
        let setter = CTFramesetterCreateWithAttributedString(text.flowText)
        let string = text.attributed.string as NSString
        let start = range.lowerBound
        let end = range.upperBound
        let rightToLeft = mode == .verticalRightToLeft
        var widths: [Int: CGFloat] = [:]
        var offset = start
        var blockIndex = lowerBound(text.horizontalBlocks.count) { text.horizontalBlocks[$0].range.upperBound > start }
        var lineCount = 0
        var pages: [Page] = []

        func advance(_ rect: CGRect, past used: CGRect) -> CGRect {
            let gap = min(8, rect.height * 0.025)
            if rightToLeft {
                return CGRect(x: rect.minX, y: rect.minY, width: max(0, used.minX - gap - rect.minX), height: rect.height)
            }
            let left = min(rect.maxX, used.maxX + gap)
            return CGRect(x: left, y: rect.minY, width: max(0, rect.maxX - left), height: rect.height)
        }

        while offset < end {
            try Task.checkCancellation()
            let pageStart = offset
            var rendered: [Column] = []
            for rect in bounds where offset < end {
                var remaining = rect
                while offset < end, remaining.width > 0.5 {
                    try Task.checkCancellation()
                    let block = text.horizontalBlocks.indices.contains(blockIndex) ? text.horizontalBlocks[blockIndex] : nil
                    let isHorizontal = block?.range.contains(offset) == true
                    var limit = block?.range.lowerBound ?? end
                    var field = remaining
                    if let block, isHorizontal {
                        limit = min(end, block.range.upperBound)
                        let width: CGFloat
                        if let cached = widths[block.range.lowerBound] {
                            width = cached
                        } else {
                            let intrinsic = CTFramesetterSuggestFrameSizeWithConstraints(setter,
                                CFRange(location: block.range.lowerBound, length: block.range.count), nil,
                                CGSize(width: rect.width, height: CGFloat.greatestFiniteMagnitude), nil).width
                            width = block.style.fittedWidth(natural: ceil(intrinsic) + 2, available: rect.width)
                            widths[block.range.lowerBound] = width
                        }
                        guard width <= remaining.width + 0.01 else { break }
                        let x = rightToLeft ? remaining.maxX - width : remaining.minX
                        field = CGRect(x: x, y: remaining.minY, width: width, height: remaining.height)
                    } else { limit = min(end, limit) }

                    let fragment = try fillColumns(setter, captionSetter: setter, layoutText: text, string: string,
                        range: offset..<limit, bounds: [field], mode: isHorizontal ? .horizontal : mode,
                        pageHeight: viewport.height, allowClippedLine: remaining == rect)
                    guard fragment.end > offset else { break }
                    rendered += fragment.columns
                    lineCount += fragment.columns.reduce(0) { $0 + $1.lines.count }
                    guard lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
                    offset = fragment.end

                    if isHorizontal {
                        if offset == limit { blockIndex += 1 }
                        remaining = advance(remaining, past: field)
                    } else {
                        guard offset == limit, block != nil else { break }
                        let used = fragment.columns.lazy.flatMap(\.lines).reduce(CGRect.null) { $0.union($1.bounds.intersection(remaining)) }
                        guard !used.isNull else { break }
                        remaining = advance(remaining, past: used)
                    }
                }
            }
            guard offset > pageStart else { throw PublicationReadError.resourceLimit }
            pages.append(Page(size: viewport, columns: rendered, layoutRange: pageStart..<offset))
        }
        return pages
    }

    private static func paginate(_ layoutText: EBookLayoutText, bounds: [CGRect], mode: EBookWritingMode,
                                 viewport: CGSize, range: Range<Int>, continuedCaption initialCaption: Int?) throws -> [Page] {
        let text = layoutText.attributed
        guard text.length > 0 else { return [Page(size: viewport, columns: [], layoutRange: 0..<0)] }
        let setter = CTFramesetterCreateWithAttributedString(layoutText.flowText)
        let captionSetter = layoutText.hasFloatingCaptions ? CTFramesetterCreateWithAttributedString(text) : setter
        let string = text.string as NSString
        let end = range.upperBound
        var offset = range.lowerBound
        var lineCount = 0
        var pages: [Page] = []
        let page = bounds.dropFirst().reduce(bounds[0]) { $0.union($1) }
        let spacing = min(9, page.height * 0.035)
        var continuedCaption = initialCaption

        func finishCaption() {
            continuedCaption = nil
            // The band break already separates the caption from the next paragraph visually.
            if offset < end, string.character(at: offset) == 0x0a { offset += 1 }
        }

        func columns(in band: CGRect, range: Range<Int>, spanning: Bool = false) throws -> ColumnSet {
            let regions = spanning ? [band] : bounds.map { CGRect(x: $0.minX, y: band.minY, width: $0.width, height: band.height) }
            return try fillColumns(setter, captionSetter: captionSetter, layoutText: layoutText, string: string, range: range, bounds: regions,
                                   mode: mode, pageHeight: viewport.height, allowClippedLine: band == page)
        }

        func balancedPrefix(_ range: Range<Int>, top: CGFloat, bottom: CGFloat) throws -> ColumnSet? {
            guard bottom - top > 1 else { return nil }
            func fit(to y: CGFloat) throws -> ColumnSet {
                try columns(in: CGRect(x: page.minX, y: top, width: page.width, height: y - top), range: range)
            }
            var fitted = try fit(to: bottom)
            guard fitted.end == range.upperBound, fitted.bottom <= bottom + 0.01 else { return nil }
            var lower = top
            var upper = bottom
            for _ in 0..<6 where upper - lower > 1 {
                let candidate = (lower + upper) / 2
                let prefix = try fit(to: candidate)
                if prefix.end == range.upperBound, prefix.bottom <= candidate + 0.01 { fitted = prefix; upper = candidate }
                else { lower = candidate }
            }
            return fitted
        }

        while offset < end {
            try Task.checkCancellation()
            let start = offset
            var top = page.minY
            var renderedColumns: [Column] = []
            var floatingImages: [FloatingImage] = []
            var spanningImages: [SpanningImage] = []
            func append(_ set: ColumnSet) {
                renderedColumns += set.columns
                floatingImages += set.floats
                offset = set.end
                lineCount += set.columns.reduce(0) { $0 + $1.lines.count }
            }

            while offset < end, top < page.maxY {
                try Task.checkCancellation()
                guard lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
                let remaining = CGRect(x: page.minX, y: top, width: page.width, height: page.maxY - top)
                if let captionEnd = continuedCaption {
                    let caption = try columns(in: remaining, range: offset..<captionEnd, spanning: true)
                    append(caption)
                    if offset < captionEnd { break }
                    finishCaption()
                    top = caption.bottom + spacing
                    continue
                }

                guard let image = layoutText.nextSpan(in: offset..<end) else {
                    append(try columns(in: remaining, range: offset..<end))
                    break
                }
                let preceding = offset..<image.offset
                let prefix = preceding.isEmpty ? nil : try columns(in: remaining, range: preceding)
                if let prefix, prefix.end < image.offset {
                    append(prefix)
                    break
                }
                let plan = spanningPlan(image, in: page.size, spacing: spacing, end: end,
                                        layoutText: layoutText, setter: setter, string: string)
                if let prefix {
                    guard let balanced = try balancedPrefix(preceding, top: top, bottom: page.maxY - plan.height - spacing) else {
                        append(prefix)
                        break
                    }
                    append(balanced)
                    top = balanced.bottom + spacing
                }
                guard top + plan.height <= page.maxY + 0.01 else { break }
                let x = page.midX - plan.size.width / 2
                let rect = CGRect(origin: CGPoint(x: x, y: top), size: plan.size)
                spanningImages.append(SpanningImage(layoutOffset: image.offset, reference: image.reference,
                                                     rect: rect, link: image.link, speech: image.speech))
                offset = plan.caption.lowerBound
                top = rect.maxY + spacing
                if !plan.caption.isEmpty {
                    let band = CGRect(x: page.minX, y: top, width: page.width, height: min(plan.captionHeight, page.maxY - top))
                    let caption = try columns(in: band, range: plan.caption, spanning: true)
                    append(caption)
                    if offset < plan.caption.upperBound {
                        continuedCaption = plan.caption.upperBound
                        break
                    }
                    finishCaption()
                    top = caption.bottom + spacing
                }
            }
            guard offset > start, lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
            pages.append(Page(size: viewport, columns: renderedColumns, layoutRange: start..<offset,
                              floatingImages: floatingImages, spanningImages: spanningImages, continuedCaption: continuedCaption))
        }
        return pages
    }

    private struct ColumnSet {
        let columns: [Column]
        let floats: [FloatingImage]
        let end: Int

        var bottom: CGFloat {
            max(columns.lazy.flatMap(\.lines).map(\.bounds.maxY).max() ?? 0,
                floats.lazy.map { max($0.exclusion.maxY, $0.rect.maxY) }.max() ?? 0)
        }
    }

    private struct PlacedFloat {
        let exclusion: CGRect
        let images: [FloatingImage]
        let caption: Column?
        let left: Bool
        let end: Int
    }

    private static func fillColumns(_ setter: CTFramesetter, captionSetter: CTFramesetter, layoutText: EBookLayoutText, string: NSString,
                                    range: Range<Int>, bounds: [CGRect], mode: EBookWritingMode,
                                    pageHeight: CGFloat, allowClippedLine: Bool) throws -> ColumnSet {
        var offset = range.lowerBound
        var columns: [Column] = []
        var floats: [FloatingImage] = []
        for rect in bounds where offset < range.upperBound {
            let range = offset..<range.upperBound
            if mode != .horizontal {
                let vertical = try verticalColumns(setter, text: string, range: range, bounds: rect, mode: mode, pageHeight: pageHeight)
                if vertical.end > offset {
                    columns += vertical.columns
                    offset = vertical.end
                    continue
                }
            }
            let (frame, placed) = try columnFrame(setter, captionSetter: captionSetter, range: range, bounds: rect, pageHeight: pageHeight,
                                                 mode: mode, events: layoutText.floatEvents(in: range))
            guard let frame else { continue }
            let visible = CTFrameGetVisibleStringRange(frame)
            let column = framedColumn(frame, in: rect, mode: mode)
            if visible.location == offset, visible.length > 0, !column.lines.isEmpty {
                columns.append(column)
                offset += visible.length
            } else {
                guard allowClippedLine || !placed.isEmpty else { break }
                // A tall inline image can make Core Text reject the entire first line.
                // Try the text before it as a unit before falling back to a single glyph.
                if mode == .horizontal, placed.isEmpty, let image = layoutText.attachments(in: range).first,
                   image.layoutOffset > offset {
                    let prefix = CTFramesetterCreateFrame(setter, CFRange(location: offset, length: image.layoutOffset - offset),
                                                          CTFrameGetPath(frame), nil)
                    let fitted = CTFrameGetVisibleStringRange(prefix)
                    if fitted.location == offset, fitted.length > 0 {
                        columns.append(framedColumn(prefix, in: rect, mode: mode))
                        offset += fitted.length
                        continue
                    }
                }
                // An unusually large glyph or attachment may not fit in an empty frame.
                // Consume its entire cluster once and let drawing clip it to the column.
                let cluster = string.rangeOfComposedCharacterSequence(at: offset)
                let length = min(range.upperBound, NSMaxRange(cluster)) - offset
                let line = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter), CFRange(location: offset, length: length))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                let baseline: CGPoint = switch mode {
                case .horizontal: CGPoint(x: rect.minX, y: rect.minY + ascent)
                case .verticalRightToLeft: CGPoint(x: rect.maxX - ascent, y: rect.minY)
                case .verticalLeftToRight: CGPoint(x: rect.minX + descent, y: rect.minY)
                }
                columns.append(Column(bounds: rect, lines: [makeLine(line, baseline: baseline, mode: mode)], frame: nil))
                offset += length
            }
            floats += placed.flatMap(\.images)
            columns += placed.compactMap(\.caption)
            offset = max(offset, placed.last?.end ?? offset)
        }
        return ColumnSet(columns: columns, floats: floats, end: offset)
    }

    static func framedColumn(_ frame: CTFrame, in bounds: CGRect, mode: EBookWritingMode) -> Column {
        let raw = CTFrameGetLines(frame) as! [CTLine]
        guard !raw.isEmpty else { return Column(bounds: bounds, lines: [], frame: frame) }
        var origins = [CGPoint](repeating: .zero, count: raw.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        let lines = zip(raw, origins).map { line, origin in
            let baseline = CGPoint(x: bounds.minX + origin.x, y: bounds.maxY - origin.y)
            return makeLine(line, baseline: baseline, mode: mode)
        }
        return Column(bounds: bounds, lines: lines, frame: frame)
    }

    private static func verticalColumns(_ setter: CTFramesetter, text: NSString, range: Range<Int>, bounds: CGRect,
                                        mode: EBookWritingMode, pageHeight: CGFloat) throws -> ColumnSet {
        let attributes = [kCTFrameProgressionAttributeName: mode.progression.rawValue] as CFDictionary
        var available = bounds
        var offset = range.lowerBound
        var columns: [Column] = []
        while offset < range.upperBound, available.width > 0.01 {
            try Task.checkCancellation()
            let rect = CGRect(x: available.minX, y: pageHeight - available.maxY, width: available.width, height: available.height)
            let path = CGPath(rect: rect, transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: offset, length: range.upperBound - offset), path, attributes)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.location == offset, visible.length > 0 else { break }
            let native = framedColumn(frame, in: available, mode: mode)
            guard !native.lines.isEmpty else { break }

            func prefix(endingAt end: Int) -> Column? {
                let frame = CTFramesetterCreateFrame(setter, CFRange(location: offset, length: end - offset), path, attributes)
                let extent = CTFrameGetVisibleStringRange(frame)
                guard extent.location == offset, extent.length == end - offset else { return nil }
                let column = framedColumn(frame, in: available, mode: mode)
                return column.lines.isEmpty ? nil : column
            }

            var adjustment: (index: Int, end: Int, columns: [Column])?
            for (index, line) in native.lines.enumerated() {
                let start = line.layoutRange.lowerBound
                guard let end = verticalBreak(in: text, after: start, at: line.layoutRange.upperBound,
                                              before: range.upperBound) else { continue }
                if end < line.layoutRange.upperBound {
                    guard let corrected = prefix(endingAt: end), corrected.lines.count <= index + 1 else { continue }
                    adjustment = (index, end, [corrected])
                } else {
                    let fragment = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter), CFRange(location: start, length: end - start))
                    let hanging = makeLine(fragment, baseline: line.baseline, mode: mode)
                    guard hanging.bounds.maxY <= pageHeight + 0.01 else { continue }
                    var corrected: [Column] = []
                    if start > offset {
                        guard let preceding = prefix(endingAt: start), preceding.lines.count <= index else { continue }
                        corrected.append(preceding)
                    }
                    // When the marks and their base nearly fit in an empty column, use the bottom margin.
                    let clip = available.union(hanging.bounds).intersection(CGRect(x: available.minX, y: 0,
                                                                                  width: available.width, height: pageHeight))
                    corrected.append(Column(bounds: clip, lines: [hanging], frame: nil))
                    adjustment = (index, end, corrected)
                }
                break
            }
            if let adjustment {
                columns += adjustment.columns
                offset = adjustment.end
                let next = adjustment.index + 1
                guard native.lines.indices.contains(next) else { break }
                // Use the next native column's outer edge so Core Text retains authored column spacing.
                let box = native.lines[next].bounds
                let suffix = mode == .verticalRightToLeft
                    ? CGRect(x: available.minX, y: available.minY, width: box.maxX - available.minX, height: available.height)
                    : CGRect(x: box.minX, y: available.minY, width: available.maxX - box.minX, height: available.height)
                guard suffix.width > 0.01, suffix.width < available.width - 0.01 else { break }
                available = suffix
                continue
            }
            columns.append(native)
            offset += visible.length
            break
        }
        return ColumnSet(columns: columns, floats: [], end: offset)
    }

    static func verticalTableLines(_ setter: CTFramesetter, text: NSString, range: Range<Int>, inline: CGFloat,
                                   mode: EBookWritingMode) throws -> (lines: [Line], block: CGFloat) {
        let rightToLeft = mode == .verticalRightToLeft
        let chunkWidth: CGFloat = 768
        var used: CGFloat = 0
        var offset = range.lowerBound
        var lines: [Line] = []
        while offset < range.upperBound {
            try Task.checkCancellation()
            let bounds = CGRect(x: rightToLeft ? -used - chunkWidth : used, y: 0, width: chunkWidth, height: inline)
            let framed = try verticalColumns(setter, text: text, range: offset..<range.upperBound,
                                             bounds: bounds, mode: mode, pageHeight: inline)
            let chunk: [Line]
            if framed.end > offset {
                chunk = framed.columns.flatMap(\.lines)
                offset = framed.end
            } else {
                // Keep even a glyph taller than the allocated track in the source sequence.
                let end = min(range.upperBound, NSMaxRange(text.rangeOfComposedCharacterSequence(at: offset)))
                let line = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter),
                                                  CFRange(location: offset, length: end - offset))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                let baseline = CGPoint(x: rightToLeft ? -used - ascent : used + descent, y: 0)
                chunk = [makeLine(line, baseline: baseline, mode: mode)]
                offset = end
            }
            lines += chunk
            guard lines.count <= 120_000 else { throw PublicationReadError.resourceLimit }
            if let extent = chunk.map({ rightToLeft ? -$0.bounds.minX : $0.bounds.maxX }).max() {
                used = max(used, extent)
            }
        }
        return (rightToLeft ? lines.map { $0.translated(x: used, y: 0) } : lines, used)
    }

    private static func verticalBreak(in text: NSString, after start: Int, at proposed: Int, before end: Int) -> Int? {
        func adjacent(to offset: Int, step: Int) -> Int? {
            var index = step < 0 ? offset - 1 : offset
            while (start..<end).contains(index) {
                switch text.character(at: index) {
                case 0x0a, 0x0d, 0x2028, 0x2029: return nil
                case 0x09, 0x20, 0x2060, 0x3000: index += step
                default: return index
                }
            }
            return nil
        }
        func disallowed(left: Int, right: Int) -> Bool {
            let leading = Unicode.Scalar(text.character(at: left))?.properties.generalCategory
            let trailing = Unicode.Scalar(text.character(at: right))
            return leading == .openPunctuation || leading == .initialPunctuation || trailing.map {
                $0.properties.generalCategory == .closePunctuation || $0.properties.generalCategory == .finalPunctuation
                    || verticalNonStarters.contains($0)
            } == true
        }
        guard let left = adjacent(to: proposed, step: -1), let right = adjacent(to: proposed, step: 1),
              disallowed(left: left, right: right) else { return nil }
        var candidate = text.rangeOfComposedCharacterSequence(at: left).location
        while candidate > start, let earlier = adjacent(to: candidate, step: -1), let later = adjacent(to: candidate, step: 1) {
            if !disallowed(left: earlier, right: later), text.character(at: candidate - 1) != 0x2060,
               text.character(at: candidate) != 0x2060 {
                return candidate
            }
            candidate = text.rangeOfComposedCharacterSequence(at: earlier).location
        }
        // If no earlier break is usable, see whether the following marks can hang in the margin.
        candidate = proposed
        while candidate - proposed < 12, let before = adjacent(to: candidate, step: -1),
              let after = adjacent(to: candidate, step: 1), disallowed(left: before, right: after) {
            candidate = NSMaxRange(text.rangeOfComposedCharacterSequence(at: after))
        }
        if let before = adjacent(to: candidate, step: -1), let after = adjacent(to: candidate, step: 1),
           disallowed(left: before, right: after) { return nil }
        return candidate > proposed ? candidate : nil
    }

    private static let verticalNonStarters = CharacterSet(charactersIn: "、，。．：；！？…⋯｡､︐︑︒︓︔︕︖︙")

    private static func spanningPlan(_ image: EBookLayoutText.SpanningAttachment, in page: CGSize, spacing: CGFloat, end: Int,
                                     layoutText: EBookLayoutText, setter: CTFramesetter, string: NSString)
        -> (size: CGSize, caption: Range<Int>, captionHeight: CGFloat, height: CGFloat) {
        let next = layoutText.nextSpan(in: (image.offset + 1)..<end)?.offset ?? end
        let captionEnd = image.caption.map { min(next, layoutText.layoutOffset(forSource: $0.upperBound, affinity: .before)) }
        var offset = image.offset + 1
        while offset < (captionEnd ?? next), string.character(at: offset) == 0x0a { offset += 1 }
        let caption = offset..<max(offset, captionEnd ?? offset)
        guard !caption.isEmpty else { return (image.size, caption, 0, image.size.height) }
        let measure = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: caption.lowerBound, length: caption.count),
            nil, CGSize(width: page.width, height: CGFloat.greatestFiniteMagnitude), nil)
        let needed = ceil(measure.height) + 2
        let available = page.height - spacing
        let captionHeight = min(needed, max(available - image.size.height, available * 0.4))
        let scale = min(1, (available - captionHeight) / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return (size, caption, captionHeight, size.height + spacing + captionHeight)
    }

    private static func columnFrame(_ setter: CTFramesetter, captionSetter: CTFramesetter, range: Range<Int>, bounds: CGRect, pageHeight: CGFloat,
                                    mode: EBookWritingMode, events: ArraySlice<EBookLayoutText.FloatEvent>)
        throws -> (CTFrame?, [PlacedFloat])
    {
        func path(for rect: CGRect) -> CGPath {
            CGPath(rect: CGRect(x: rect.minX, y: pageHeight - rect.maxY, width: rect.width, height: rect.height), transform: nil)
        }
        let columnPath = path(for: bounds)
        var clearances: [CGRect] = []
        func makeFrame(end: Int, images: [PlacedFloat]) -> CTFrame {
            var attributes: [CFString: Any] = [kCTFrameProgressionAttributeName: mode.progression.rawValue]
            let exclusions = images.map(\.exclusion).filter { !$0.isEmpty } + clearances
            if !exclusions.isEmpty { attributes[kCTFrameClippingPathsAttributeName] = exclusions.map(path) }
            return CTFramesetterCreateFrame(setter, CFRange(location: range.lowerBound, length: end - range.lowerBound),
                                             columnPath, attributes as CFDictionary)
        }

        func clearedBottom(_ side: EBookLayoutText.FloatClearance?, among images: [PlacedFloat]) -> CGFloat {
            guard let side else { return bounds.minY }
            return images.lazy.filter { side.applies(toLeft: $0.left) }.map(\.exclusion.maxY).max() ?? bounds.minY
        }

        var images: [PlacedFloat] = []
        var frame = makeFrame(end: range.upperBound, images: images)
        for event in events {
            try Task.checkCancellation()
            let offset = event.offset
            if case .clearance = event, images.isEmpty { continue }
            let visible = CTFrameGetVisibleStringRange(frame)
            let first = offset == range.lowerBound
            guard first || (visible.location == range.lowerBound && offset < visible.location + visible.length) else { break }

            let top: CGFloat
            if first { top = bounds.minY }
            else {
                let lines = CTFrameGetLines(frame) as! [CTLine]
                guard let lineIndex = lines.firstIndex(where: {
                    let extent = CTLineGetStringRange($0)
                    return extent.location <= offset && offset < extent.location + extent.length
                }) else { break }
                var origin = CGPoint.zero
                CTFrameGetLineOrigins(frame, CFRange(location: lineIndex, length: 1), &origin)
                var ascent: CGFloat = 0
                CTLineGetTypographicBounds(lines[lineIndex], &ascent, nil, nil)
                top = max(bounds.minY, bounds.maxY - origin.y - ascent)
            }
            guard case .image(let item) = event else {
                if case let .clearance(_, side) = event {
                    let bottom = clearedBottom(side, among: images)
                    if top < bottom {
                        clearances.append(CGRect(x: bounds.minX, y: top, width: bounds.width, height: bottom - top))
                        frame = makeFrame(end: range.upperBound, images: images)
                    }
                }
                continue
            }
            if images.count < 24, item.end <= range.upperBound,
               let image = placeFloat(item, top: max(top, clearedBottom(item.clearance, among: images)), bounds: bounds,
                                      after: images, captionSetter: captionSetter, pageHeight: pageHeight) {
                let adjusted = makeFrame(end: range.upperBound, images: images + [image])
                let extent = CTFrameGetVisibleStringRange(adjusted)
                if first || (extent.location == range.lowerBound && item.end <= extent.location + extent.length) {
                    images.append(image)
                    frame = adjusted
                    continue
                }
            }
            // Move the image and its source marker together to the next column.
            // Core Text interprets a zero-length range as the rest of the text.
            guard !first else { return (nil, []) }
            frame = makeFrame(end: item.offset, images: images)
            break
        }
        return (frame, images)
    }

    private static func placeFloat(_ item: EBookLayoutText.FloatAttachment, top: CGFloat, bounds: CGRect,
                                   after placed: [PlacedFloat], captionSetter: CTFramesetter, pageHeight: CGFloat) -> PlacedFloat? {
        let margin = item.margin
        let x = item.left ? bounds.minX + margin.left : bounds.maxX - margin.right - item.size.width
        let outerX = item.left ? bounds.minX : x - margin.left
        var box = CGRect(x: outerX, y: top, width: max(0, item.size.width + margin.left + margin.right),
                         height: max(0, item.size.height + margin.top + margin.bottom))
        let minTextWidth = min(60, bounds.width * 0.24)
        for earlier in placed.sorted(by: { $0.exclusion.minY < $1.exclusion.minY })
        where !box.isEmpty && !earlier.exclusion.isEmpty
            && box.insetBy(dx: -minTextWidth, dy: 0).intersects(earlier.exclusion) {
            box.origin.y = earlier.exclusion.maxY
        }
        var y = box.minY + margin.top
        guard max(box.maxY, y + item.size.height) <= bounds.maxY + 0.0001 else { return nil }
        let images = item.images.map { image in
            let rect = CGRect(x: x + (item.size.width - image.size.width) / 2, y: y, width: image.size.width, height: image.size.height)
            y = rect.maxY + item.spacing
            return FloatingImage(layoutOffset: item.offset, reference: image.reference, rect: rect,
                                 exclusion: box, link: image.link, speech: image.speech)
        }
        let caption = item.caption.map { caption in
            let rect = CGRect(x: x, y: y, width: item.size.width, height: caption.height)
            let path = CGPath(rect: CGRect(x: x, y: pageHeight - rect.maxY, width: rect.width, height: rect.height), transform: nil)
            let frame = CTFramesetterCreateFrame(captionSetter, CFRange(location: caption.layout.lowerBound, length: caption.layout.count), path, nil)
            let raw = CTFrameGetLines(frame) as! [CTLine]
            var origins = [CGPoint](repeating: .zero, count: raw.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            let lines = zip(raw, origins).map { line, origin in
                var layout = makeLine(line, baseline: CGPoint(x: rect.minX + origin.x, y: rect.maxY - origin.y), mode: .horizontal)
                layout.isFloatingCaption = true
                return layout
            }
            return Column(bounds: rect, lines: lines, frame: frame)
        }
        return PlacedFloat(exclusion: box, images: images, caption: caption, left: item.left, end: item.end)
    }

    static func makeLine(_ line: CTLine, baseline: CGPoint, mode: EBookWritingMode) -> Line {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let measure = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let bounds: CGRect
        if mode == .horizontal {
            bounds = CGRect(x: baseline.x, y: baseline.y - ascent, width: max(1, measure), height: ascent + descent)
        } else {
            bounds = CGRect(x: baseline.x - descent, y: baseline.y, width: ascent + descent, height: max(1, measure))
        }
        let range = CTLineGetStringRange(line)
        return Line(bounds: bounds, baseline: baseline, layoutRange: range.location..<range.location + range.length, mode: mode, line: line)
    }

    static func inlineLines(_ lines: [Line], projection: InlineProjection) -> [Line] {
        lines.map { line in
            let range = projection.originalRange(for: line.layoutRange) ?? 0..<0
            return Line(bounds: line.bounds, baseline: line.baseline, layoutRange: range, mode: line.mode,
                        line: line.line, projection: projection)
        }
    }

    static func inlineObjects(_ lines: [Line], offsets: Set<Int>)
        -> [(offset: Int, baseline: CGPoint, lineBox: CGRect)] {
        lines.flatMap { line in
            (CTLineGetGlyphRuns(line.line) as! [CTRun]).compactMap { run in
                let range = CTRunGetStringRange(run)
                guard range.length == 1, offsets.contains(range.location), CTRunGetGlyphCount(run) > 0 else { return nil }
                var origin = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &origin)
                // An invisible, sideways marker has no vertical glyph bearings. Core Text reports
                // its position on the line's inline axis for either frame progression.
                let baseline = line.mode == .horizontal
                    ? CGPoint(x: line.baseline.x + origin.x, y: line.baseline.y)
                    : CGPoint(x: line.baseline.x, y: line.baseline.y + origin.x)
                return (range.location, baseline, line.bounds)
            }
        }
    }

    private static func imagePage(_ reference: EBookReference, imageSize: CGSize, configuration: Configuration) -> Page {
        let placement = fixedPlacement(imageSize, configuration: configuration)
        return Page(size: placement.canvas, columns: [], layoutRange: 0..<0,
                    image: ImagePlacement(reference: reference, rect: placement.rect))
    }

    private static func fixedPage(_ page: EBookFixedPage, text: NSAttributedString,
                                  configuration: Configuration) -> Page {
        let placement = fixedPlacement(page.size, configuration: configuration)
        let setter = CTFramesetterCreateWithAttributedString(text)
        var columns: [Column] = []
        var textLayers: [[Int]: Column] = [:]
        EBookFixedPage.forEachLayer(page.layers) { item in
            let layer = item.layer
            if case .positionedText(let text) = layer.content {
                guard item.selectable, layer.svgVisible else { return }
                let line = if let cluster = text.cluster {
                    Line(bounds: cluster.bounds, baseline: text.baseline, layoutRange: cluster.range, mode: .horizontal,
                         line: text.line, projection: cluster.projection)
                } else {
                    makeLine(text.line, baseline: text.baseline, mode: .horizontal)
                }
                let crop = item.clip()
                let transform = text.transform.concatenating(item.transform)
                let warp = text.warp.map { $0.transformed(by: item.transform) }
                let warpedCell = warp.map { _ in EBookSVGClips.map(text.cellOutline.0, through: item.transform) }
                let localBounds = if text.warp != nil {
                    layer.visibleBounds(of: text.cellOutline.0, transform: .identity)
                } else {
                    layer.visibleBounds(of: line.bounds, transform: text.transform)
                }
                guard crop.rect.intersects(localBounds.applying(item.transform)) else { return }
                let column = Column(bounds: line.bounds, lines: [line], frame: nil,
                                    transform: warp == nil ? transform : .identity, clipInPage: crop.rect,
                                    clipPathInPage: crop.path, warp: warp, warpedCell: warpedCell,
                                    fixedLayerAddress: item.address, isSVGText: true)
                columns.append(column)
                return
            }
            let rect: CGRect
            let frame: CTFrame?
            let lines: [Line]
            switch layer.content {
            case let .text(range, bounds, mode) where !range.isEmpty:
                rect = bounds
                let shaped = EBookFixedPage.textFrame(range, in: rect, mode: mode, height: page.size.height, using: setter)
                frame = shaped
                lines = framedColumn(shaped, in: rect, mode: mode).lines
            case let .inlineText(shaped, bounds):
                rect = bounds
                frame = nil
                lines = shaped
            default: return
            }
            let clip = rect.intersection(layer.clip)
            let crop = item.clip(in: rect)
            guard !clip.isEmpty, !crop.rect.isEmpty else { return }
            guard !lines.isEmpty else { return }
            let column = Column(bounds: clip, lines: lines, frame: frame, transform: item.transform,
                                clipInPage: crop.rect, clipPathInPage: crop.path, fixedLayerAddress: item.address,
                                svgContainerAddress: item.pointerContainer)
            if item.selectable { columns.append(column) }
            textLayers[item.address] = column
        }
        let drawing = FixedDrawing(page: page, rect: placement.rect, scale: placement.scale, textLayers: textLayers)
        return Page(size: placement.canvas, columns: columns, layoutRange: 0..<text.length, fixedDrawing: drawing)
    }

    private static func fixedPreset(_ imageSize: CGSize, configuration: Configuration) -> CGFloat {
        let viewport = configuration.viewport
        return switch configuration.appearance.fixedZoom {
        case .fitPage: min(viewport.width / imageSize.width, viewport.height / imageSize.height)
        case .fitWidth: viewport.width / imageSize.width
        case .actualSize: 1
        }
    }

    private static func fixedPlacement(_ imageSize: CGSize, configuration: Configuration) -> (canvas: CGSize, rect: CGRect, scale: CGFloat) {
        let viewport = configuration.viewport
        let preset = fixedPreset(imageSize, configuration: configuration)
        let zoom: CGFloat
        if let region = configuration.focusedRegion {
            zoom = min(preset * 8, viewport.width / (imageSize.width * region.width),
                       viewport.height / (imageSize.height * region.height))
        } else {
            zoom = configuration.fixedScale ?? preset * configuration.fixedMagnification
        }
        let size = CGSize(width: imageSize.width * zoom, height: imageSize.height * zoom)
        let canvas = CGSize(width: max(size.width, viewport.width), height: max(size.height, viewport.height))
        let rect = CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2, width: size.width, height: size.height)
        return (canvas, rect, zoom)
    }

    public static func imageSize(_ reference: EBookReference, in package: any LayoutPublication) throws -> CGSize? {
        if package.isSVGImage(reference) { return EBookSVGImages(publication: package).size(of: reference) }
        return try rasterSize(reference, in: package)
    }

    static func rasterSize(_ reference: EBookReference, in package: any LayoutPublication) throws -> CGSize? {
        guard let source = try imageSource(reference, in: package) else { return nil }
        return rasterSize(of: source)
    }

    private static func rasterSize(of source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(width), (1...32_768).contains(height), width * height <= 32_000_000 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    public static func fixedDimensions(_ chapter: EBookChapter, in package: any LayoutPublication, viewport: CGSize) throws -> CGSize? {
        if let image = chapter.imagePage { return try imageSize(image, in: package) }
        return chapter.fixedMarkup ? EBookFixedPage.dimensions(chapter, viewport: viewport) : nil
    }

    private static func imageSource(_ reference: EBookReference, in package: any LayoutPublication) throws -> CGImageSource? {
        guard let data = try package.imageData(for: reference),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        if let inline = reference.inlineImage {
            guard CGImageSourceGetType(source) as String? == inline.format.imageType.identifier,
                  CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        }
        return source
    }

    nonisolated static func decodedImage(_ reference: EBookReference, in package: any LayoutPublication,
                                         maxSize: Int) -> CGImage? {
        guard let source = try? imageSource(reference, in: package),
              reference.inlineImage == nil || rasterSize(of: source) != nil else { return nil }
        return thumbnail(source, maxSize: maxSize)
    }

    public static func isDecodableRasterImage(_ reference: EBookReference, in package: any LayoutPublication) -> Bool {
        guard reference.fragment == nil, let source = try? imageSource(reference, in: package),
              let identifier = CGImageSourceGetType(source) as String?, UTType(identifier)?.conforms(to: .image) == true,
              CGImageSourceGetStatus(source) == .statusComplete, rasterSize(of: source) != nil else { return false }
        return thumbnail(source, maxSize: 1) != nil
    }

    private static func thumbnail(_ source: CGImageSource, maxSize: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ] as CFDictionary)
    }

    public static func supportsFixedMarkup(_ chapter: EBookChapter, in package: any LayoutPublication) -> Bool {
        let css = EBookCSS(chapter: chapter, publication: package)
        let svgImages = EBookSVGImages(publication: package)
        guard EBookFixedPage.supports(chapter, css: css, svgResources: svgImages.resources) else { return false }
        return chapter.elements.allSatisfy { element in
            (element.image.map(svgImages.supports) ?? true) &&
                css.backgrounds(for: element).layers.compactMap(\.source.reference).allSatisfy(svgImages.supports)
        }
    }

    fileprivate static func lowerBound(_ count: Int, predicate: (Int) -> Bool) -> Int {
        var lower = 0
        var upper = count
        while lower < upper {
            let center = lower + (upper - lower) / 2
            if predicate(center) { upper = center } else { lower = center + 1 }
        }
        return lower
    }
}

private struct EBookLayoutText {
    struct Attachment {
        let reference: EBookReference
        let layoutOffset: Int
        let size: CGSize
        let speech: EBookLayout.ImageSpeech?
        let link: EBookChapter.Link?
    }

    enum FloatClearance {
        case left, right, both

        func applies(toLeft left: Bool) -> Bool {
            self == .both || (self == .left) == left
        }
    }

    enum FloatEvent {
        case image(FloatAttachment)
        case clearance(Int, FloatClearance)

        var offset: Int {
            switch self {
            case .image(let image): image.offset
            case .clearance(let offset, _): offset
            }
        }
    }

    struct FloatAttachment {
        struct Image {
            let reference: EBookReference
            let size: CGSize
            let link: EBookChapter.Link?
            let speech: EBookLayout.ImageSpeech?
        }

        struct Caption {
            let source: Range<Int>
            let height: CGFloat
            var layout: Range<Int> = 0..<0
            var end = 0
        }

        let images: [Image]
        let size: CGSize
        let left: Bool
        let margin: EBookBoxInsets
        var clearance: FloatClearance?
        var spacing: CGFloat = 0
        var caption: Caption?
        var offset = 0
        var end: Int { caption?.end ?? offset + 1 }

        static func gap(in column: CGSize) -> CGFloat { min(10, column.width * 0.04, column.height * 0.08) }

        static func contentLimit(in column: CGSize, margin: EBookBoxInsets) -> CGSize {
            CGSize(width: column.width - max(0, margin.left + margin.right) - min(60, column.width * 0.24),
                   height: column.height - max(0, margin.top + max(0, margin.bottom)))
        }
    }

    struct SpanningAttachment {
        let reference: EBookReference
        let size: CGSize
        let link: EBookChapter.Link?
        let caption: Range<Int>?
        let speech: EBookLayout.ImageSpeech?
        var offset = 0
    }

    struct RubyMark {
        let group: EBookTypography.Ruby
        let layoutOffset: Int
    }

    struct CombinedMark {
        let group: EBookTypography.CombinedText
        let layoutOffset: Int
    }

    struct ImageAlternative {
        let layoutRange: Range<Int>
        let link: EBookChapter.Link?
        let text: String
        let speech: EBookLayout.ImageSpeech?
        let usesDisplayedLabel: Bool

        func spoken(in range: Range<Int>) -> String? {
            guard let speech, range.overlaps(layoutRange) else { return nil }
            if !usesDisplayedLabel {
                return range.contains(layoutRange.lowerBound) ? speech.label : nil
            }
            let visible = layoutRange.clamped(to: range)
            let relative = NSRange(location: visible.lowerBound - layoutRange.lowerBound, length: visible.count)
            return (text as NSString).substring(with: relative)
        }
    }

    struct HorizontalBlock {
        let style: EBookTypography.HorizontalBlock
        let range: Range<Int>
    }

    private enum Insertion {
        case lineBreak, rubyJoiner, rubyMarker(EBookTypography.Ruby)
        case image(EBookReference, CGSize, speech: EBookLayout.ImageSpeech?, link: EBookChapter.Link?)
        case formula(EBookLayout.EmbeddedFormula), floatingImage(FloatAttachment)
        case clearFloat(FloatClearance)
        case combined(EBookTypography.CombinedText)
        case spanningImage(SpanningAttachment)
        case imageAlternative(String, inline: Bool, link: EBookChapter.Link?, speech: EBookLayout.ImageSpeech?, usesDisplayedLabel: Bool)
    }

    private struct Edit {
        let sourceOffset: Int
        let value: Insertion
        var mode: EBookWritingMode? = nil

        var sourceRange: Range<Int> {
            if case .combined(let group) = value { return group.source }
            if case .formula(let item) = value { return item.formula.range }
            return sourceOffset..<sourceOffset
        }
    }

    private struct OffsetEdit {
        let source: Range<Int>
        let layout: Range<Int>
    }

    let attributed: NSAttributedString
    let flowText: NSAttributedString
    let horizontalBlocks: [HorizontalBlock]
    private let attachments: [Attachment]
    let hasLinkedInlineImages: Bool
    private let floatingImages: [FloatAttachment]
    private let floatEvents: [FloatEvent]
    private let concealedCaptions: [Range<Int>]
    var hasFloatingCaptions: Bool { !concealedCaptions.isEmpty }
    private let spanningImages: [SpanningAttachment]
    private let imageAlternatives: [ImageAlternative]
    var hasImageAlternatives: Bool { !imageAlternatives.isEmpty }
    private let rubyMarks: [RubyMark]
    private let readingsByBaseEnd: [EBookChapter.RubyReading]
    var hasAccessibilityAdditions: Bool { hasImageAlternatives || hasImageLabels || !readingsByBaseEnd.isEmpty }
    private let hasImageLabels: Bool
    private let combinedMarks: [CombinedMark]
    private let formulaMarks: [EBookLayout.EmbeddedFormula]
    private let offsets: [OffsetEdit]

    var hasInlineDrawings: Bool {
        !attachments.isEmpty || !rubyMarks.isEmpty || !combinedMarks.isEmpty || !formulaMarks.isEmpty
    }

    init(chapter: EBookChapter, typography: EBookTypography, css: EBookCSS, mode: EBookWritingMode,
         maxAttachmentSize: CGSize, spanningSize: CGSize?, viewport: CGSize, package: any LayoutPublication,
         imageDimensions: [EBookReference: EBookLayout.ImageDimensions]) throws {
        let attributed = typography.attributed
        let originalText = chapter.text.string as NSString
        let authoredBlocks = typography.horizontalBlocks
        func horizontalBlock(at offset: Int, path: [Int]? = nil) -> EBookTypography.HorizontalBlock? {
            let index = EBookLayout.lowerBound(authoredBlocks.count) { item in
                let upper = authoredBlocks[item].element.range.upperBound
                return path == nil ? upper > offset : upper >= offset
            }
            for item in authoredBlocks.dropFirst(index).prefix(2) {
                let range = item.element.range
                if let path {
                    if offset >= range.lowerBound, offset <= range.upperBound, path.starts(with: item.element.path) { return item }
                } else if range.contains(offset) { return item }
            }
            return nil
        }
        func attachmentLimit(in block: EBookTypography.HorizontalBlock?) -> CGSize {
            guard let block else { return maxAttachmentSize }
            return CGSize(width: block.fittedWidth(natural: maxAttachmentSize.width, available: maxAttachmentSize.width),
                          height: maxAttachmentSize.height)
        }
        var sizes: [String: CGSize] = [:]
        func dimensions(_ element: EBookChapter.Element) -> CGSize {
            guard let reference = element.image else { return .zero }
            switch imageDimensions[reference] {
            case .pending:
                let style = css.declarations(for: element)
                func size(width: String?, height: String?) -> CGSize? {
                    guard let width = EBookFixedPage.length(width, relative: maxAttachmentSize.width), width > 0,
                          let height = EBookFixedPage.length(height, relative: maxAttachmentSize.height), height > 0 else { return nil }
                    return CGSize(width: width, height: height)
                }
                return size(width: element.attributes["width"], height: element.attributes["height"])
                    ?? size(width: style["width"], height: style["height"]) ?? .zero
            case .unavailable: return .zero
            case .measured(let size): return size
            case nil: break
            }
            if let cached = sizes[reference.path] { return cached }
            let size = (try? EBookLayout.imageSize(reference, in: package)) ?? .zero
            sizes[reference.path] = size
            return size
        }
        var edits = typography.authoredBlockBreaks.map { Edit(sourceOffset: $0, value: .lineBreak) }
        var figures: [[Int]: [EBookChapter.Element]] = [:]
        var captions: [[Int]: EBookChapter.Element] = [:]
        var grouped: Set<[Int]> = []
        var floatingFigures: [[Int]: Edit] = [:]
        if !chapter.fixedMarkup, mode == .horizontal {
            for element in chapter.elements {
                if element.name == "img", let figure = Self.figure(for: element, in: chapter) {
                    figures[figure.path, default: []].append(element)
                } else if element.name == "figcaption", !element.range.isEmpty {
                    let owner = Array(element.path.dropLast())
                    if captions[owner] == nil { captions[owner] = element }
                }
            }
            for figure in chapter.elements where figure.name == "figure" {
                try Task.checkCancellation()
                guard let images = figures[figure.path], let first = images.first,
                      let floating = Self.floatingFigure(figure, images: images, caption: captions[figure.path], column: maxAttachmentSize, viewport: viewport,
                                                         chapter: chapter, typography: typography, css: css, dimensions: dimensions) else { continue }
                grouped.formUnion(images.map(\.path))
                floatingFigures[first.path] = Edit(sourceOffset: floating.caption?.source.lowerBound ?? figure.range.lowerBound,
                                                   value: .floatingImage(floating))
            }
        }
        for group in typography.rubyGroups {
            let base = group.base
            edits.append(Edit(sourceOffset: base.lowerBound, value: .rubyMarker(group)))
            edits.append(Edit(sourceOffset: base.lowerBound, value: .rubyJoiner))
            var offset = NSMaxRange(originalText.rangeOfComposedCharacterSequence(at: base.lowerBound))
            while offset < base.upperBound {
                edits.append(Edit(sourceOffset: offset, value: .rubyJoiner))
                offset = NSMaxRange(originalText.rangeOfComposedCharacterSequence(at: offset))
            }
        }
        for element in chapter.elements where !chapter.fixedMarkup {
            try Task.checkCancellation()
            if let clear = typography.floatClearances[element.path] {
                let offset = element.range.lowerBound
                let index = min(offset, attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                if let side = Self.floatClearance(clear, element: element, attributes: style) {
                    edits.append(Edit(sourceOffset: offset, value: .clearFloat(side)))
                }
            }
            // Images can share a text offset. Emit grouped and standalone figures in document order.
            if let figure = floatingFigures[element.path] {
                edits.append(figure)
                continue
            }
            guard !grouped.contains(element.path), !element.isFormula,
                  element.image != nil || (element.name == "img" && element.attributes["alt"] != nil) else { continue }
            let original = dimensions(element)
            let sourceOffset = element.range.lowerBound
            let horizontal = horizontalBlock(at: sourceOffset, path: element.path)
            let localMode: EBookWritingMode? = horizontal != nil ? .horizontal : nil
            let limit = attachmentLimit(in: horizontal)
            let parent = chapter.element(at: Array(element.path.dropLast()))
            let linked = parent?.name == "a"
            let container = linked ? parent.flatMap { chapter.element(at: Array($0.path.dropLast())) } : parent
            let path = linked ? parent?.path ?? element.path : element.path
            let nextBlock = path.last.map { step in
                chapter.element(at: Array(path.dropLast()) + [step + 2])?.isBlock == true
            } ?? false
            // An image between two block siblings occupies its own line even when
            // the enclosing div also contains the figure title and source credit.
            let betweenBlocks = nextBlock && path.last.map { step in
                guard let previous = chapter.element(at: Array(path.dropLast()) + [step - 2]) else { return false }
                return previous.isBlock && previous.range.upperBound == sourceOffset
            } == true
            let followsParagraph = sourceOffset < originalText.length && originalText.character(at: sourceOffset) == 0x0a
                && container.map { $0.isBlock && $0.range.lowerBound > sourceOffset } == true
            let style = css.declarations(for: element)
            let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
            let block = container.map { $0.range.isEmpty && ["p", "figure", "div"].contains($0.name) } == true
                || container?.name == "figure" || style["display"] == "block" || betweenBlocks || (followsParagraph && nextBlock)
            // Before the first source character of a new block, the image can share that
            // character's paragraph, but it must never extend the preceding paragraph.
            let position = followsParagraph && !block ? sourceOffset + 1 : sourceOffset
            let insertion: Insertion
            if let reference = element.image, original.width > 0, original.height > 0 {
                if mode == .horizontal, element.name == "img",
                   let float = Self.floatingImage(element, reference: reference, original: original, column: maxAttachmentSize, viewport: viewport,
                                                 chapter: chapter, css: css, attributes: attributed) {
                    edits.append(Edit(sourceOffset: sourceOffset, value: .floatingImage(float)))
                    continue
                }
                if let spanningSize, element.name == "img" {
                    let figure = Self.figure(for: element, in: chapter)
                    let caption = figure.flatMap { figures[$0.path]?.count == 1 ? captions[$0.path]?.range : nil }.flatMap { range in
                        range.lowerBound >= sourceOffset && originalText.substring(with: NSRange(sourceOffset..<range.lowerBound))
                            .allSatisfy(\.isWhitespace) ? range : nil
                    }
                    if let image = Self.spanningImage(element, reference: reference, original: original, wholePage: spanningSize,
                                                      column: maxAttachmentSize, block: block, figure: figure, caption: caption,
                                                      chapter: chapter, css: css, attributes: attributed) {
                        edits.append(Edit(sourceOffset: sourceOffset, value: .spanningImage(image)))
                        continue
                    }
                }
                func maximum(_ property: String, relativeTo available: CGFloat) -> CGFloat {
                    guard let value = EBookFixedPage.length(style[property], relative: available), value > 0 else { return available }
                    return min(value, available)
                }
                let scale = min(1, maximum("max-width", relativeTo: limit.width) / original.width,
                                maximum("max-height", relativeTo: limit.height) / original.height)
                let size = CGSize(width: max(1, original.width * scale), height: max(1, original.height * scale))
                insertion = .image(reference, size, speech: speech, link: Self.imageLink(element, in: chapter))
            } else {
                guard element.name == "img", let alt = element.attributes["alt"] else { continue }
                let value = alt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !value.isEmpty, style["display"] != "none", style["visibility"] != "hidden" else { continue }
                let before = block && position > 0 && originalText.character(at: position - 1) != 0x0a
                let after = block && position < originalText.length && originalText.character(at: position) != 0x0a
                let display = (before ? "\n" : "") + value + (after ? "\n" : "")
                edits.append(Edit(sourceOffset: position,
                                  value: .imageAlternative(display, inline: !block, link: Self.imageLink(element, in: chapter),
                                                           speech: speech, usesDisplayedLabel: speech?.label == value), mode: localMode))
                continue
            }
            if block, position > 0, originalText.character(at: position - 1) != 0x0a {
                edits.append(Edit(sourceOffset: position, value: .lineBreak, mode: localMode))
            }
            edits.append(Edit(sourceOffset: position, value: insertion, mode: localMode))
            if block, position < originalText.length, originalText.character(at: position) != 0x0a {
                edits.append(Edit(sourceOffset: position, value: .lineBreak, mode: localMode))
            }
        }
        // Fixed-layout image elements keep their authored boxes in EBookFixedPage.
        let fixedMathRanges = chapter.fixedMarkup ? Set(chapter.elements.lazy.filter { $0.name == "math" }.map(\.range)) : []
        for formula in chapter.formulas where !chapter.fixedMarkup || fixedMathRanges.contains(formula.range) {
            try Task.checkCancellation()
            let horizontal = horizontalBlock(at: formula.range.lowerBound)
            let localMode = typography.localTextMode(at: formula.range.lowerBound) ?? (horizontal == nil ? mode : .horizontal)
            let item = Self.formula(formula, in: attributed, mode: localMode,
                                    limit: attachmentLimit(in: horizontal), package: package)
            edits.append(Edit(sourceOffset: formula.range.lowerBound, value: .formula(item)))
        }
        edits += typography.combinedText.map { Edit(sourceOffset: $0.source.lowerBound, value: .combined($0)) }
        let ordered = edits.enumerated().sorted { ($0.element.sourceOffset, $0.offset) < ($1.element.sourceOffset, $1.offset) }.map(\.element)
        let output = NSMutableAttributedString()
        var attachments: [Attachment] = []
        var floatingImages: [FloatAttachment] = []
        var clearances: [FloatEvent] = []
        var spanningImages: [SpanningAttachment] = []
        var imageAlternatives: [ImageAlternative] = []
        var rubyMarks: [RubyMark] = []
        var combinedMarks: [CombinedMark] = []
        var formulaMarks: [EBookLayout.EmbeddedFormula] = []
        var offsets: [OffsetEdit] = []
        let blockEnds = Set(authoredBlocks.map(\.element.range.upperBound))
        var trailingImages: [Int: Int] = [:]
        var offset = 0
        for edit in ordered where edit.sourceOffset >= offset {
            output.append(attributed.attributedSubstring(from: NSRange(offset..<edit.sourceOffset)))
            let start = output.length
            let localMode = edit.mode ?? typography.localTextMode(at: edit.sourceOffset)
                ?? (horizontalBlock(at: edit.sourceOffset) == nil ? mode : .horizontal)
            switch edit.value {
            case .lineBreak, .rubyJoiner:
                let isJoiner = if case .rubyJoiner = edit.value { true } else { false }
                let index = min(max(0, edit.sourceOffset - 1), attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                output.append(NSAttributedString(string: isJoiner ? "\u{2060}" : "\n", attributes: style))
            case let .image(reference, size, speech, link):
                attachments.append(.init(reference: reference, layoutOffset: output.length, size: size, speech: speech, link: link))
                let ascent = localMode == .horizontal ? size.height : size.width
                let advance = localMode == .horizontal ? size.width : size.height
                output.append(Self.marker(ascent: ascent, advance: advance, mode: localMode))
            case .floatingImage(var item):
                item.offset = output.length
                floatingImages.append(item)
                let index = min(edit.sourceOffset, attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                output.append(Self.marker(ascent: 0, advance: 0, mode: mode, attributes: style))
            case .clearFloat(let side):
                clearances.append(.clearance(start, side))
                offset = edit.sourceRange.upperBound
                continue
            case .spanningImage(var item):
                item.offset = start
                spanningImages.append(item)
                output.append(Self.marker(ascent: 0, advance: 0, mode: mode))
            case let .imageAlternative(value, inline, link, speech, usesDisplayedLabel):
                let leading = inline && start > 0 && Self.needsSpace(nextTo: output.mutableString.character(at: start - 1))
                let trailing = inline && edit.sourceOffset < originalText.length
                    && Self.needsSpace(nextTo: originalText.character(at: edit.sourceOffset))
                let display = (leading ? " " : "") + value + (trailing ? " " : "")
                let replacement = typography.imageAlternative(display, at: edit.sourceOffset, mode: localMode)
                replacement.addAttribute(Self.imageAlternativeKey, value: true, range: NSRange(location: 0, length: replacement.length))
                output.append(replacement)
                imageAlternatives.append(ImageAlternative(layoutRange: start..<output.length, link: link, text: display,
                                                          speech: speech, usesDisplayedLabel: usesDisplayedLabel))
            case .rubyMarker(let group):
                rubyMarks.append(.init(group: group, layoutOffset: output.length))
                output.append(Self.marker(ascent: group.reservedAscent, advance: 0, mode: localMode))
            case .combined(let group):
                combinedMarks.append(.init(group: group, layoutOffset: start))
                var style = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                style[.init(kCTUnderlineColorAttributeName as String)] = style[.init(kCTForegroundColorAttributeName as String)]
                output.append(Self.marker(ascent: group.em - group.descent, descent: group.descent, advance: group.em,
                                          mode: localMode, attributes: style))
            case .formula(var item):
                item.layoutOffset = output.length
                formulaMarks.append(item)
                let attributes = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                output.append(Self.marker(ascent: item.ascent * item.pageScale, descent: item.descent * item.pageScale,
                                          advance: item.width * item.pageScale, mode: localMode, attributes: attributes))
            }
            offsets.append(OffsetEdit(source: edit.sourceRange, layout: start..<output.length))
            if edit.mode == .horizontal, blockEnds.contains(edit.sourceOffset) { trailingImages[edit.sourceOffset] = output.length }
            offset = edit.sourceRange.upperBound
        }
        output.append(attributed.attributedSubstring(from: NSRange(offset..<attributed.length)))
        if mode != .horizontal || chapter.fixedMarkup || typography.tableAxes.values.contains(where: \.vertical) {
            let foreground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
            let underline = NSAttributedString.Key(kCTUnderlineColorAttributeName as String)
            let clear = CGColor(gray: 0, alpha: 0)
            output.enumerateAttributes(in: NSRange(location: 0, length: output.length)) { attributes, range, _ in
                guard attributes[EBookTypography.verticalDescenderLift] != nil, let color = attributes[foreground] else { return }
                // Core Text draws decorations in place. Draw the shaped glyphs separately at their shifted positions.
                output.addAttributes([foreground: clear, underline: color], range: range)
            }
        }
        var flowing: NSMutableAttributedString?
        var concealed: [Range<Int>] = []
        for index in floatingImages.indices {
            guard var caption = floatingImages[index].caption else { continue }
            let lower = Self.layoutOffset(forSource: caption.source.lowerBound, affinity: .after, edits: offsets)
            let upper = Self.layoutOffset(forSource: caption.source.upperBound, affinity: .before, edits: offsets)
            caption.layout = lower..<upper
            caption.end = upper < output.length && output.mutableString.character(at: upper) == 0x0a ? upper + 1 : upper
            floatingImages[index].caption = caption
            concealed.append(floatingImages[index].offset..<caption.end)
            if flowing == nil { flowing = NSMutableAttributedString(attributedString: output) }
            // Keep Core Text's indices aligned with the original layout while the caption is drawn in the float.
            let range = lower..<caption.end
            let markerStyle = Self.marker(ascent: 0, advance: 0, mode: mode).attributes(at: 0, effectiveRange: nil)
            let hidden = NSAttributedString(string: String(repeating: "\u{2060}", count: range.count), attributes: markerStyle)
            flowing?.replaceCharacters(in: NSRange(range), with: hidden)
        }
        self.attachments = attachments
        hasLinkedInlineImages = attachments.contains { $0.link != nil }
        hasImageLabels = attachments.contains { $0.speech != nil }
        self.floatingImages = floatingImages
        // At a shared offset clearance comes before the image's layout marker.
        floatEvents = (clearances + floatingImages.map(FloatEvent.image)).sorted { $0.offset < $1.offset }
        concealedCaptions = concealed
        self.spanningImages = spanningImages
        self.imageAlternatives = imageAlternatives
        self.rubyMarks = rubyMarks
        readingsByBaseEnd = chapter.rubyReadings.sorted { $0.base.upperBound < $1.base.upperBound }
        self.combinedMarks = combinedMarks
        self.formulaMarks = formulaMarks
        self.offsets = offsets
        var blocks: [HorizontalBlock] = []
        for style in authoredBlocks {
            let source = style.element.range
            let lower = Self.layoutOffset(forSource: source.lowerBound, affinity: .before, edits: offsets)
            var upper = trailingImages[source.upperBound] ?? Self.layoutOffset(forSource: source.upperBound, affinity: .before, edits: offsets)
            if upper < output.length, output.mutableString.character(at: upper) == 0x0a { upper += 1 }
            let start = max(lower, blocks.last?.range.upperBound ?? 0)
            if start < upper { blocks.append(.init(style: style, range: start..<upper)) }
        }
        horizontalBlocks = blocks
        self.attributed = NSAttributedString(attributedString: output)
        flowText = flowing.map { NSAttributedString(attributedString: $0) } ?? self.attributed
    }

    func sourceOffset(forLayout offset: Int) -> Int {
        let index = EBookLayout.lowerBound(offsets.count) { offsets[$0].layout.upperBound > offset }
        if index < offsets.count, offsets[index].layout.contains(offset) { return offsets[index].source.lowerBound }
        guard index > 0 else { return offset }
        let previous = offsets[index - 1]
        return offset + previous.source.upperBound - previous.layout.upperBound
    }

    func layoutOffset(forSource offset: Int, affinity: TextAffinity) -> Int {
        Self.layoutOffset(forSource: offset, affinity: affinity, edits: offsets)
    }

    private static func layoutOffset(forSource offset: Int, affinity: TextAffinity, edits offsets: [OffsetEdit]) -> Int {
        let index = EBookLayout.lowerBound(offsets.count) {
            let source = offsets[$0].source
            return source.upperBound > offset || (source.isEmpty && source.lowerBound == offset && affinity == .before)
        }
        if index < offsets.count, offsets[index].source.contains(offset) {
            let edit = offsets[index]
            return offset > edit.source.lowerBound && affinity == .before ? edit.layout.upperBound : edit.layout.lowerBound
        }
        guard index > 0 else { return offset }
        let previous = offsets[index - 1]
        return offset + previous.layout.upperBound - previous.source.upperBound
    }

    func alternative(at offset: Int) -> ImageAlternative? {
        let index = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.upperBound > offset }
        guard index < imageAlternatives.count, imageAlternatives[index].layoutRange.contains(offset) else { return nil }
        return imageAlternatives[index]
    }

    func alternatives(in range: Range<Int>) -> ArraySlice<ImageAlternative> {
        let start = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.upperBound > range.lowerBound }
        let end = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.lowerBound >= range.upperBound }
        return imageAlternatives[start..<max(start, end)]
    }

    func accessibleText(in range: Range<Int>, source: NSString) -> String {
        var chunks: [String] = []
        var offset = range.lowerBound
        func appendSource(upTo end: Int) {
            let original = sourceOffset(forLayout: offset)..<sourceOffset(forLayout: end)
            if !original.isEmpty { chunks.append(accessibleSourceText(in: original, source: source)) }
        }
        var images = alternatives(in: range).compactMap { alternate in
            alternate.spoken(in: range).map { (range: alternate.layoutRange.clamped(to: range), label: $0) }
        }
        for attachment in attachments(in: range) {
            if let speech = attachment.speech {
                let start = attachment.layoutOffset
                images.append((start..<start + 1, " \(speech.label) "))
            }
        }
        for image in images.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            appendSource(upTo: image.range.lowerBound)
            chunks.append(image.label)
            offset = image.range.upperBound
        }
        appendSource(upTo: range.upperBound)
        return chunks.joined()
    }

    func accessibleSourceText(in range: Range<Int>, source: NSString) -> String {
        let start = EBookLayout.lowerBound(readingsByBaseEnd.count) { readingsByBaseEnd[$0].base.upperBound > range.lowerBound }
        var result = ""
        var offset = range.lowerBound
        for reading in readingsByBaseEnd[start...] {
            let end = reading.base.upperBound
            guard end <= range.upperBound else { break }
            // Give the reading to the fragment that contains the group's last base character.
            result += source.substring(with: NSRange(offset..<end))
            result += " (\(reading.text.string))"
            offset = end
        }
        result += source.substring(with: NSRange(offset..<range.upperBound))
        return result
    }

    private static let imageAlternativeKey = NSAttributedString.Key("ReaderImageAlternative")

    private static func needsSpace(nextTo unit: UInt16) -> Bool {
        UnicodeScalar(unit).map { !CharacterSet.whitespacesAndNewlines.contains($0) } ?? true
    }

    private static func imageLink(_ element: EBookChapter.Element, in chapter: EBookChapter) -> EBookChapter.Link? {
        var current: EBookChapter.Element? = element
        while let node = current {
            if let link = node.link { return link }
            guard !node.path.isEmpty else { break }
            current = chapter.element(at: Array(node.path.dropLast()))
        }
        return nil
    }

    func inclusiveLayoutRange(_ range: Range<Int>) -> Range<Int> {
        layoutOffset(forSource: range.lowerBound, affinity: .before)..<layoutOffset(forSource: range.upperBound, affinity: .before)
    }

    func attachments(in range: Range<Int>) -> ArraySlice<Attachment> {
        let lower = EBookLayout.lowerBound(attachments.count) { attachments[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(attachments.count) { attachments[$0].layoutOffset >= range.upperBound }
        return attachments[lower..<upper]
    }

    func floatEvents(in range: Range<Int>) -> ArraySlice<FloatEvent> {
        let lower = EBookLayout.lowerBound(floatEvents.count) { floatEvents[$0].offset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(floatEvents.count) { floatEvents[$0].offset >= range.upperBound }
        return floatEvents[lower..<upper]
    }

    func isConcealedCaption(at offset: Int) -> Bool {
        let index = EBookLayout.lowerBound(concealedCaptions.count) { concealedCaptions[$0].upperBound > offset }
        return index < concealedCaptions.count && concealedCaptions[index].contains(offset)
    }

    func pageBreak(forSource offset: Int) -> Int {
        let position = layoutOffset(forSource: offset, affinity: .before)
        if let image = floatingImages.last(where: { $0.offset < position && position < $0.end }) {
            return image.offset
        }
        if let image = spanningImages.last(where: { $0.offset < position }),
           let caption = image.caption, position < layoutOffset(forSource: caption.upperBound, affinity: .before) {
            return image.offset
        }
        return position
    }

    func nextSpan(in range: Range<Int>) -> SpanningAttachment? {
        let index = EBookLayout.lowerBound(spanningImages.count) { spanningImages[$0].offset >= range.lowerBound }
        guard index < spanningImages.count, range.contains(spanningImages[index].offset) else { return nil }
        return spanningImages[index]
    }

    private static func figure(for element: EBookChapter.Element, in chapter: EBookChapter) -> EBookChapter.Element? {
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { break }
            if parent.name == "figure" { return parent }
            if !["a", "p", "div", "span"].contains(parent.name) { break }
        }
        return nil
    }

    private static func spanningImage(_ element: EBookChapter.Element, reference: EBookReference, original: CGSize,
                                      wholePage: CGSize, column: CGSize, block: Bool, figure: EBookChapter.Element?,
                                      caption: Range<Int>?, chapter: EBookChapter, css: EBookCSS,
                                      attributes: NSAttributedString) -> SpanningAttachment? {
        let style = css.declarations(for: element)
        guard style["display"] != "none", style["float"] == nil || style["float"] == "none" else { return nil }
        let span = style["column-span"] ?? figure.flatMap { css.declarations(for: $0)["column-span"] }
        let authored = span == "all"
        guard authored || (span == nil && (block || figure != nil || style["display"] == "block")) else { return nil }
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            if chapter.element(at: path)?.name == "table" { return nil }
        }
        let index = min(element.range.lowerBound, attributes.length - 1)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let em = index >= 0 ? attributes.attribute(fontKey, at: index, effectiveRange: nil)
            .map { CTFontGetSize($0 as! CTFont) } ?? 18 : 18
        let widthBase = authored ? wholePage.width : column.width
        let maxWidth = EBookFixedPage.length(style["max-width"], relative: widthBase, em: em) ?? wholePage.width
        let maxHeight = EBookFixedPage.length(style["max-height"], relative: wholePage.height, em: em) ?? wholePage.height
        let width = EBookFixedPage.length(style["width"] ?? element.attributes["width"], relative: widthBase, em: em)
        let height = EBookFixedPage.length(style["height"] ?? element.attributes["height"], relative: wholePage.height, em: em)
        let requested = width ?? height.map { $0 * original.width / original.height } ?? original.width
        let naturalWidth = min(requested, maxWidth, min(maxHeight, wholePage.height) * original.width / original.height, wholePage.width)
        guard naturalWidth > 0, authored || naturalWidth > column.width + 1 else { return nil }
        let size = CGSize(width: naturalWidth, height: naturalWidth * original.height / original.width)
        return SpanningAttachment(reference: reference, size: size, link: Self.imageLink(element, in: chapter),
                                  caption: caption, speech: EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css))
    }

    func rubies(in range: Range<Int>) -> ArraySlice<RubyMark> {
        let lower = EBookLayout.lowerBound(rubyMarks.count) { rubyMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(rubyMarks.count) { rubyMarks[$0].layoutOffset >= range.upperBound }
        return rubyMarks[lower..<upper]
    }

    func combinations(in range: Range<Int>) -> ArraySlice<CombinedMark> {
        let lower = EBookLayout.lowerBound(combinedMarks.count) { combinedMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(combinedMarks.count) { combinedMarks[$0].layoutOffset >= range.upperBound }
        return combinedMarks[lower..<upper]
    }

    func formulas(in range: Range<Int>) -> ArraySlice<EBookLayout.EmbeddedFormula> {
        let lower = EBookLayout.lowerBound(formulaMarks.count) { formulaMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(formulaMarks.count) { formulaMarks[$0].layoutOffset >= range.upperBound }
        return formulaMarks[lower..<upper]
    }

    private static func floatMargins(_ style: [String: String], column: CGSize, viewport: CGSize, em: CGFloat,
                                     left: Bool) -> EBookBoxInsets {
        let sides = EBookBoxBorder.Side.allCases.map { style["margin-\($0.rawValue)"] }
        guard sides.contains(where: { $0 != nil }) else {
            let gap = FloatAttachment.gap(in: column)
            return .init(right: left ? gap : 0, bottom: gap, left: left ? 0 : gap)
        }
        let points = sides.map { value in
            value.flatMap { EBookCSSMeasurement($0, allowsViewportUnits: true) }?
                .resolve(relative: column.width, em: em, viewport: viewport) ?? 0
        }
        return .init(top: points[0], right: points[1], bottom: points[2], left: points[3])
    }

    private static func floatingImage(_ element: EBookChapter.Element, reference: EBookReference, original: CGSize,
                                      column: CGSize, viewport: CGSize, chapter: EBookChapter, css: EBookCSS,
                                      attributes: NSAttributedString) -> FloatAttachment? {
        let declarations = css.declarations(for: element)
        let index = min(element.range.lowerBound, attributes.length - 1)
        let style = index >= 0 ? attributes.attributes(at: index, effectiveRange: nil) : [:]
        guard let left = floatLeft(declarations["float"], element: element, attributes: style) else { return nil }

        var link = element.link
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { break }
            if parent.name == "table" { return nil }
            link = link ?? parent.link
        }
        let font = style[.init(kCTFontAttributeName as String)].map { CTFontGetSize($0 as! CTFont) } ?? 18
        func dimension(_ value: String?, relative: CGFloat) -> CGFloat? {
            guard let dimension = EBookFixedPage.length(value, relative: relative, em: font), dimension > 0 else { return nil }
            return dimension
        }
        let width = dimension(declarations["width"] ?? element.attributes["width"], relative: column.width)
        let height = dimension(declarations["height"] ?? element.attributes["height"], relative: column.height)
        let maxWidth = dimension(declarations["max-width"], relative: column.width) ?? column.width
        let maxHeight = dimension(declarations["max-height"], relative: column.height) ?? column.height
        let margin = floatMargins(declarations, column: column, viewport: viewport, em: font, left: left)
        let limit = FloatAttachment.contentLimit(in: column, margin: margin)
        let requestedScale = width.map { $0 / original.width } ?? height.map { $0 / original.height } ?? 1
        let scale = min(requestedScale, maxWidth / original.width, maxHeight / original.height,
                        limit.width / original.width, limit.height / original.height)
        guard scale > 0 else { return nil }
        let size = CGSize(width: original.width * scale, height: original.height * scale)
        let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
        return FloatAttachment(images: [.init(reference: reference, size: size, link: link, speech: speech)], size: size, left: left, margin: margin,
                               clearance: floatClearance(declarations["clear"], element: element, attributes: style))
    }

    private static func floatClearance(_ value: String?, element: EBookChapter.Element,
                                       attributes: [NSAttributedString.Key: Any]) -> FloatClearance? {
        if value?.lowercased() == "both" || value?.lowercased() == "all" { return .both }
        return floatLeft(value, element: element, attributes: attributes).map { $0 ? .left : .right }
    }

    private static func floatLeft(_ value: String?, element: EBookChapter.Element,
                                  attributes: [NSAttributedString.Key: Any]) -> Bool? {
        var direction = CTWritingDirection.natural
        if let paragraph = attributes[.init(kCTParagraphStyleAttributeName as String)] {
            CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .baseWritingDirection,
                                                MemoryLayout<CTWritingDirection>.size, &direction)
        }
        let rightToLeft = direction == .rightToLeft || (direction == .natural && element.direction == "rtl")
        return switch value?.lowercased() {
        case "left": true
        case "right": false
        case "inline-start": !rightToLeft
        case "inline-end": rightToLeft
        default: nil
        }
    }

    private static func floatingFigure(_ figure: EBookChapter.Element, images: [EBookChapter.Element],
                                       caption: EBookChapter.Element?, column: CGSize, viewport: CGSize, chapter: EBookChapter,
                                       typography: EBookTypography, css: EBookCSS,
                                       dimensions: (EBookChapter.Element) -> CGSize) -> FloatAttachment? {
        let style = css.declarations(for: figure)
        let source = chapter.text.string as NSString
        let index = min(caption?.range.lowerBound ?? figure.range.lowerBound, typography.attributed.length - 1)
        let attributes = index >= 0 ? typography.attributed.attributes(at: index, effectiveRange: nil) : [:]
        guard style["display"] != "none", let left = floatLeft(style["float"], element: figure, attributes: attributes) else { return nil }
        var path = figure.path
        while !path.isEmpty {
            path.removeLast()
            if let ancestor = chapter.element(at: path), ["table", "figcaption"].contains(ancestor.name) { return nil }
        }
        if let caption {
            let range = caption.range
            guard figure.range.lowerBound <= range.lowerBound, range.upperBound <= figure.range.upperBound,
                  source.substring(with: NSRange(figure.range.lowerBound..<range.lowerBound)).allSatisfy(\.isWhitespace),
                  source.substring(with: NSRange(range.upperBound..<figure.range.upperBound)).allSatisfy(\.isWhitespace),
                  images.allSatisfy({ $0.range.lowerBound <= range.lowerBound }),
                  !chapter.formulas.contains(where: { $0.range.overlaps(range) }),
                  !typography.rubyGroups.contains(where: { $0.base.overlaps(range) }),
                  !chapter.elements.contains(where: { $0.name == "img" && $0.path.starts(with: caption.path) }) else { return nil }
        } else if !figure.range.isEmpty { return nil }

        let available = images.compactMap { element -> FloatAttachment.Image? in
            guard !element.isFormula, let reference = element.image else { return nil }
            let natural = dimensions(element)
            guard natural.width > 0, natural.height > 0 else { return nil }
            let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
            return .init(reference: reference, size: natural, link: imageLink(element, in: chapter), speech: speech)
        }
        guard !available.isEmpty, available.count == images.count else { return nil }
        let em = attributes[.init(kCTFontAttributeName as String)].map { CTFontGetSize($0 as! CTFont) } ?? 18
        let margin = floatMargins(style, column: column, viewport: viewport, em: em, left: left)
        let limit = FloatAttachment.contentLimit(in: column, margin: margin)
        let maxWidth = EBookFixedPage.length(style["max-width"], relative: column.width, em: em) ?? column.width
        let chosen = EBookFixedPage.length(style["width"], relative: column.width, em: em) ?? available.map(\.size.width).max()!
        let width = min(chosen, maxWidth, limit.width)
        guard width > 1 else { return nil }
        var label: FloatAttachment.Caption?
        if let sourceRange = caption?.range {
            let text = typography.attributed.attributedSubstring(from: NSRange(sourceRange))
            let setter = CTFramesetterCreateWithAttributedString(text)
            let height = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude), nil).height
            let rect = CGRect(x: 0, y: 0, width: width, height: ceil(height) + 4)
            guard rect.height < limit.height else { return nil }
            let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil)
            guard CTFrameGetVisibleStringRange(frame).length == text.length else { return nil }
            label = .init(source: sourceRange, height: rect.height)
        }
        let spacing = FloatAttachment.gap(in: column) / 2
        let spaces = CGFloat(available.count - (label == nil ? 1 : 0)) * spacing
        let heightForImages = limit.height - spaces - (label?.height ?? 0)
        guard heightForImages > 1 else { return nil }
        let widths = available.map { min(1, width / $0.size.width) }
        let naturalHeight = zip(available, widths).reduce(CGFloat(0)) { $0 + $1.0.size.height * $1.1 }
        let fit = min(1, heightForImages / naturalHeight)
        let placed = zip(available, widths).map { item, width in
            let scale = width * fit
            let size = CGSize(width: item.size.width * scale, height: item.size.height * scale)
            return FloatAttachment.Image(reference: item.reference, size: size, link: item.link, speech: item.speech)
        }
        return FloatAttachment(images: placed, size: CGSize(width: width, height: naturalHeight * fit + spaces + (label?.height ?? 0)),
                               left: left, margin: margin, clearance: floatClearance(style["clear"], element: figure, attributes: attributes),
                               spacing: spacing, caption: label)
    }

    private static func formula(_ formula: EBookFormula, in text: NSAttributedString, mode: EBookWritingMode,
                                limit: CGSize, package: any LayoutPublication) -> EBookLayout.EmbeddedFormula {
        let attributes = text.attributes(at: formula.range.lowerBound, effectiveRange: nil)
        let font = attributes[.init(kCTFontAttributeName as String)]! as! CTFont
        let color = attributes[.init(kCTForegroundColorAttributeName as String)]! as! CGColor
        let drawing: EBookLayout.EmbeddedFormula.Drawing
        let size: CGSize
        let ascent: CGFloat
        if formula.expression == nil, let image = formula.fallbackImage, let dimensions = try? EBookLayout.imageSize(image, in: package) {
            drawing = .image(image)
            size = dimensions
            ascent = dimensions.height
        } else {
            let math = EBookMathLayout(formula.expression ?? .token(formula.description, .text),
                                            font: font, color: color, display: formula.display)
            drawing = .math(math)
            size = CGSize(width: math.width, height: math.ascent + math.descent)
            ascent = math.ascent
        }
        let inline = mode == .horizontal ? limit.width : limit.height
        let cross = mode == .horizontal ? limit.height : limit.width
        let scale = min(1, max(1, inline - 4) / size.width, max(1, cross - 24) / size.height)
        return EBookLayout.EmbeddedFormula(formula: formula, layoutOffset: 0, drawing: drawing, width: size.width,
                                               ascent: ascent, descent: size.height - ascent, pageScale: scale)
    }

    private static func marker(ascent: CGFloat, descent: CGFloat = 0, advance: CGFloat, mode: EBookWritingMode,
                               attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        var style = attributes
        style[.init(kCTForegroundColorAttributeName as String)] = CGColor(gray: 0, alpha: 0)
        style[.init(kCTVerticalFormsAttributeName as String)] = mode != .horizontal
        style.removeValue(forKey: EBookTypography.verticalDescenderLift)
        style[.init(kCTRunDelegateAttributeName as String)] = AttachmentMetrics.delegate(ascent: ascent, descent: descent, advance: advance)
        return NSAttributedString(string: "\u{fffc}", attributes: style)
    }
}

final class AttachmentMetrics {
    let ascent: CGFloat
    let descent: CGFloat
    let advance: CGFloat

    private init(ascent: CGFloat, descent: CGFloat, advance: CGFloat) {
        self.ascent = ascent
        self.descent = descent
        self.advance = advance
    }

    static func delegate(ascent: CGFloat, descent: CGFloat, advance: CGFloat) -> CTRunDelegate? {
        var callbacks = CTRunDelegateCallbacks(version: kCTRunDelegateVersion1,
            dealloc: { Unmanaged<AttachmentMetrics>.fromOpaque($0).release() },
            getAscent: { context in Unmanaged<AttachmentMetrics>.fromOpaque(context).takeUnretainedValue().ascent },
            getDescent: { context in Unmanaged<AttachmentMetrics>.fromOpaque(context).takeUnretainedValue().descent },
            getWidth: { context in Unmanaged<AttachmentMetrics>.fromOpaque(context).takeUnretainedValue().advance })
        let context = Unmanaged.passRetained(AttachmentMetrics(ascent: ascent, descent: descent, advance: advance))
        guard let result = CTRunDelegateCreate(&callbacks, context.toOpaque()) else {
            context.release()
            return nil
        }
        return result
    }
}


public extension LayoutDecoration {
    static var underlineInk: CGColor { CGColor(red: 0.88, green: 0.21, blue: 0.24, alpha: 1) }
}

public extension LayoutDecoration.Color {
    func epubColor(alpha: CGFloat = 1) -> CGColor {
        let components: (CGFloat, CGFloat, CGFloat) = switch self {
        case .yellow: (0.95, 0.75, 0.13)
        case .green: (0.20, 0.73, 0.38)
        case .blue: (0.21, 0.61, 0.96)
        case .pink: (0.94, 0.37, 0.62)
        case .purple: (0.62, 0.43, 0.92)
        }
        return CGColor(red: components.0, green: components.1, blue: components.2, alpha: alpha)
    }
}
