@_spi(Reader) import EBook
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookSystemRenderer
@_spi(Reader) import EBookLayout
import EBookStyles
import SwiftUI
import Translation
import OSLog
import QuartzCore
@_spi(Reader) import EBookRenderer
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

extension EnvironmentValues {
    @Entry var readerEditEPUBHighlightNote: ReaderAction<ReaderTextMark>? = nil
    @Entry var readerSearchEPUBHighlight: ReaderAction<String>? = nil
    @Entry var readerEPUBShowsAI = false
    @Entry var readerEPUBPageBookmarks: EBookPageBookmarks? = nil
    #if os(macOS)
    @Entry var readerEPUBBookmarkNavigatorIsOpen = false
    #endif
}

struct EBookPageBookmarks {
    let bookmarks: [ReaderBookmark]
    let canChange: Bool
    var showsUnmarked: Bool = true
    let add: (ReaderLocation) -> Void
    let remove: (Set<String>) -> Void
}

/// One pending endpoint per display refresh. End gestures synchronously
/// drain the last sample, even if the display hasn't refreshed yet.
@MainActor final class EBookSelectionClock: NSObject {
    private var link: CADisplayLink?
    private var pending: (() -> Void)?

    func submit(_ action: @escaping () -> Void) {
        pending = action
        guard link == nil else { return }
        #if os(macOS)
        link = NSApp.keyWindow?.displayLink(target: self, selector: #selector(tick))
        #else
        link = CADisplayLink(target: self, selector: #selector(tick))
        #endif
        guard let link else { finish(cancelled: false); return }
        link.preferredFrameRateRange = .init(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        // Respond to initial contact without waiting for another refresh.
        tick()
    }

    @objc private func tick() {
        // A slower pointer can skip display ticks. Keep one link until finishDrag.
        guard let action = pending else { return }
        pending = nil
        action()
    }

    func finish(cancelled: Bool) {
        link?.invalidate()
        link = nil
        let action = pending
        pending = nil
        if !cancelled { action?() }
    }
}

struct EBookReadingSurface: View {
    // Keep only the last published generation. The active Metal player can
    // already be a frame ahead when SwiftUI cancels the outgoing page task.
    @MainActor private final class PageClock {
        var next: EBookImagePlayback?
        func publish(_ player: EBookImagePlayback) {
            next = player.hasAnimations ? player.nextPage() : nil
        }
    }
    @State private var pageClock = PageClock()
    @State private var animatedScrollPages = Set<EBookPageFrames.Address>()
    @State private var metalWindow = EBookMetalSurface()
    @State private var turnWindow = EBookMetalSurface(pageBudget: 0)
    private struct PublishedPage {
        var request: DisplayRequest
        var edits: [EBookMetalPatch] = []
        let raster: EBookMetalFrame
        let updates: EBookLayerUpdates?
    }
    @State private var published: PublishedPage?
    @State private var failedRequest: DisplayRequest?
    @State private var retryID = 0
    @State private var visitedLinks = Set<EBookChapter.Link>()
    @State private var linkPointer: LinkPointer?

    private struct LinkPointer: Equatable {
        let address: EBookPageFrames.Address
        let path: [Int]
        let active: Bool
    }
    private struct RenderKey: Equatable {
        let request: DisplayRequest?
        let retry: Int
    }
    private static let renderLog = Logger(subsystem: "Synomancer", category: "EBookRendering")

    // Hold the layout references for identity checks only on the main actor.
    private struct Sheet: Equatable {
        let layout: EBookLayout
        let index: Int
        let selection: Range<Int>?
        var highlights: [EBookLayout.Highlight]
        let ruby: EBookChapter.RubySearchMatch?
        let offset: CGFloat
        var origin: CGPoint

        var linkState = EBookCSS.LinkState()

        var page: EBookNativePage {
            var page = EBookNativePage(layout: layout, index: index, selection: selection,
                            highlights: highlights, rubyMatch: ruby, tableOffset: offset)
            page.linkState = linkState
            return page
        }

        static func == (lhs: Sheet, rhs: Sheet) -> Bool {
            lhs.layout === rhs.layout && lhs.index == rhs.index && lhs.origin == rhs.origin
                && lhs.selection == rhs.selection && lhs.highlights == rhs.highlights
                && lhs.ruby == rhs.ruby && lhs.offset == rhs.offset && lhs.linkState == rhs.linkState
        }
    }

    private struct DisplayRequest: Equatable {
        enum Mode { case paged, continuous, fixed }
        let animates: Bool
        let mode: Mode
        let presentation: UUID
        let scale: CGFloat
        let bounds: CGRect
        var sheets: [Sheet]

        @MainActor func capture(_ window: EBookMetalSurface, region: CGRect? = nil) throws -> EBookMetalSurface.Frame {
            guard let first = sheets.first else { throw EBookFallbackReason.unsupported }
            switch mode {
            case .paged:
                if region == nil, (1...2).contains(sheets.count),
                   let frame = try window.capturePage(first.page, following: sheets.count == 2 ? sheets[1].page : nil,
                                                      pixelsPerPoint: scale) {
                    return frame
                }
                if sheets.count == 1, region != nil, let page = try EBookTextPageSnapshot(first.page, region: region?.bookRect, pixelsPerPoint: scale) {
                    return .page(page)
                }
                if sheets.count == 2, let pair = try EBookTextSpreadSnapshot(
                    leading: first.page, following: sheets[1].page, region: region?.bookRect, pixelsPerPoint: scale) {
                    return .spread(pair)
                }
            case .continuous:
                let pages = try sheets.map { sheet -> EBookTextViewportSnapshot.Placement in
                    guard let page = try EBookTextPageSnapshot(continuous: sheet.page, pixelsPerPoint: scale)
                    else { throw EBookFallbackReason.unsupported }
                    return .init(page: page, origin: sheet.origin)
                }
                return .viewport(try .init(placements: pages, viewport: region ?? bounds, pixelsPerPoint: scale))
            case .fixed:
                let pages = try sheets.map { sheet -> EBookFixedViewportSnapshot.Placement in
                    guard let page = try EBookFixedPageSnapshot(sheet.page, pixelsPerPoint: scale)
                    else { throw EBookFallbackReason.unsupported }
                    return .init(page: page, origin: sheet.origin)
                }
                return .fixed(try .init(placements: pages, viewport: bounds, pixelsPerPoint: scale))
            }
            throw EBookFallbackReason.unsupported
        }
    }

    private func displayRequest(size: CGSize) -> DisplayRequest? {
        guard scenePhase == .active, let layout = session.layout,
              layout.pages.indices.contains(session.pageIndex), size.width > 0, size.height > 0 else { return nil }
        let mode: DisplayRequest.Mode = session.fixed ? .fixed : pageMode ? .paged : .continuous
        var bounds = CGRect(origin: .zero, size: size)
        func sheet(_ chapter: EBookLayout, _ index: Int, origin: CGPoint) -> Sheet {
            let markup = pageMarkup(in: chapter, index: index)
            let offset = tableOffset(for: pageAddress(in: chapter, index: index), in: chapter) ?? 0
            var sheet = Sheet(layout: chapter, index: index, selection: session.fixed ? markup.selection : nil,
                highlights: chapter.pageHighlights(markup.highlights, onPage: index),
                ruby: chapter === layout ? session.rubySearchMatch : nil, offset: offset, origin: origin)
            if mode != .fixed {
                sheet.linkState.visited = visitedLinks
                if let pointer = linkPointer, pointer.address == pageAddress(in: chapter, index: index) {
                    sheet.linkState.hoveredPath = pointer.path
                    if pointer.active { sheet.linkState.activePath = pointer.path }
                }
            }
            return sheet
        }
        var sheets = [Sheet]()
        if mode == .paged {
            sheets.append(sheet(layout, session.pageIndex, origin: .zero))
            if let continuation = session.visibleContinuation {
                sheets.append(sheet(continuation.layout, 0, origin: .zero))
            }
        } else {
            var layouts = [ObjectIdentifier(layout): layout]
            for item in session.continuousLayouts { layouts[ObjectIdentifier(item)] = item }
            if let spread = session.fixedSpread {
                for item in spread.layouts.values { layouts[ObjectIdentifier(item)] = item }
            }
            for (key, rect) in pageFrames where !key.tableContent && key.presentation == session.presentation {
                guard let item = layouts[key.layout], item.pages.indices.contains(key.page) else { return nil }
                let frame = mode == .fixed ? rect : item.continuousFrame(onPage: key.page, mode: item.writingMode)
                    .offsetBy(dx: rect.minX, dy: rect.minY).platformRect
                if frame.intersects(bounds) { sheets.append(sheet(item, key.page, origin: rect.origin)) }
            }
            sheets.sort {
                ($0.layout.chapter.spineIndex, $0.index) < ($1.layout.chapter.spineIndex, $1.index)
            }
        }
        guard !sheets.isEmpty else { return nil }
        if mode == .continuous, !reduceMotion &&
                  sheets.contains(where: { animatedScrollPages.contains(pageAddress(in: $0.layout, index: $0.index)) }) {
            // Anchor animated artwork to the complete visible sheets. The
            // SwiftUI stack supplies the translation, including fractional pans.
            var canvas = CGRect.null
            for item in sheets {
                let crop = item.layout.continuousFrame(onPage: item.index, mode: item.layout.writingMode).platformRect
                canvas = canvas.union(crop.offsetBy(dx: item.origin.x, dy: item.origin.y))
            }
            let width = ceil(canvas.width * displayScale), height = ceil(canvas.height * displayScale)
            if width > 0, height > 0, width <= 16384, height <= 16384, width * height <= 16 * 1024 * 1024 {
                for i in sheets.indices {
                    sheets[i].origin.x -= canvas.minX
                    sheets[i].origin.y -= canvas.minY
                }
                bounds = CGRect(origin: .zero, size: canvas.size)
            }
        }
        return DisplayRequest(animates: !reduceMotion, mode: mode, presentation: session.presentation, scale: displayScale,
                            bounds: bounds, sheets: sheets)
    }

    // Keep a static Metal page mounted during a palette change. Dropping it
    // exposes a temporary system redraw before the new highlight is ready.
    private func bridgesHighlight(to request: DisplayRequest?) -> Bool {
        guard let request, let current = published, current.updates == nil else { return false }
        let old = current.request
        guard old.presentation == request.presentation, old.mode == request.mode,
              old.scale == request.scale, old.bounds == request.bounds,
              old.sheets.count == request.sheets.count else { return false }
        var changed = false
        for (before, after) in zip(old.sheets, request.sheets) {
            guard before.layout === after.layout, before.index == after.index,
                  before.origin == after.origin, before.offset == after.offset,
                  before.ruby == after.ruby, after.selection == nil else { return false }
            if before.highlights != after.highlights || before.linkState != after.linkState { changed = true }
        }
        return changed
    }

    // Keep overlapping leaves visible while the next viewport is prepared.
    private func keepsFixedPages(_ next: DisplayRequest?) -> Bool {
        guard let next, let previous = published?.request,
              next.mode == .fixed, next.mode == previous.mode,
              next.presentation == previous.presentation, next.scale == previous.scale else { return false }
        return next.sheets.contains { leaf in
            previous.sheets.contains { $0.layout === leaf.layout && $0.index == leaf.index }
        }
    }

    private func bridgesTurn(to request: DisplayRequest?) -> Bool {
        #if os(iOS)
        guard let request, request.mode == .paged, request.animates,
              let current = published, current.updates != nil, current.request.mode == .paged,
              current.request.scale == request.scale, current.request.bounds == request.bounds,
              current.request.sheets.count == 1, request.sheets.count == 1,
              let old = current.request.sheets.first, let next = request.sheets.first,
              old.layout !== next.layout || old.index != next.index,
              old.layout.pages.indices.contains(old.index), next.layout.pages.indices.contains(next.index)
        else { return false }
        return old.layout.pages[old.index].size == next.layout.pages[next.index].size
        #else
        return false
        #endif
    }

    private func renderPoster(_ frame: EBookMetalSurface.Frame, player: EBookImagePlayback,
                              animates: Bool) async throws -> EBookMetalFrame {
        #if os(iOS)
        return try await metalWindow.displayFrame(frame, compactingFor: animates ? player : nil)
        #else
        return try await metalWindow.displayFrame(frame)
        #endif
    }

    // A prepared frame belongs to the outgoing geometry only. Capture the
    // incoming poster from the same cursor generation and overlap its render
    // with the remaining wait. Never let a cancelled task publish either one.
    private func turnFrame(_ request: DisplayRequest, outgoing: EBookLayerUpdates,
                           prepared: EBookMetalPlayback.Prepared) async throws
        -> (EBookImagePlayback, EBookMetalSurface.Frame, EBookMetalFrame) {
        let player = prepared.player.nextPage()
        let frame = try player.capture { try request.capture(metalWindow) }
        let animates = request.animates
        async let poster = renderPoster(frame, player: player, animates: animates)
        try await prepared.wait()
        try Task.checkCancellation()
        guard published?.updates === outgoing, outgoing.pending != nil else { throw CancellationError() }
        publish(prepared, on: outgoing, paged: true, bridging: true)
        return try await (player, frame, poster)
    }

    private func publish(_ prepared: EBookMetalPlayback.Prepared, on updates: EBookLayerUpdates,
                         paged: Bool, bridging: Bool = false) {
        updates.pending = nil
        let player = prepared.player
        if paged { pageClock.publish(player) }
        let patches = prepared.patches
        updates.patches = patches
    }

    // The base texture is immutable. Replay the marked region with paper and ink
    // so switching to an underline also erases the old fill, including overlaps.
    private func repaintMarks(_ request: DisplayRequest, preparing: Bool = false) async throws -> Bool {
        guard request.mode != .fixed, bridgesHighlight(to: request), var output = published,
              output.raster.posterInset == 0 else { return false }
        let scale = request.scale
        var dirty = CGRect.null
        for (old, sheet) in zip(output.request.sheets, request.sheets) {
            guard old.linkState == sheet.linkState, old.selection == nil, old.highlights.count == sheet.highlights.count else { return false }
            for (before, after) in zip(old.highlights, sheet.highlights) where before != after {
                guard before.markID != nil, before.markID == after.markID,
                      before.range == after.range else { return false }
                let bands = sheet.layout.highlightBands(for: after.range, onPage: sheet.index, tableOffset: sheet.offset)
                for band in bands {
                    dirty = dirty.union(band.rect.platformRect.offsetBy(dx: sheet.origin.x, dy: sheet.origin.y))
                }
            }
        }
        guard !dirty.isEmpty else { return false }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(output.raster.width), height: CGFloat(output.raster.height))
        let pixels = dirty.applying(CGAffineTransform(scaleX: scale, y: scale))
            .integral.insetBy(dx: -1, dy: -1).intersection(bounds)
        guard !pixels.isEmpty else { return false }
        let region = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        // Retire fully covered edits. Newer patches win partial overlaps.
        output.edits.removeAll { edit in
            pixels.contains(CGRect(x: (edit.origin.x * scale).rounded(), y: (edit.origin.y * scale).rounded(),
                                   width: CGFloat(edit.frame.width), height: CGFloat(edit.frame.height)))
        }
        let retained = output.edits.reduce(0) { $0 + $1.frame.width * $1.frame.height }
        guard output.edits.count < 8, retained + Int(pixels.width * pixels.height) < output.raster.width * output.raster.height else { return false }
        #if os(iOS)
        if !preparing, palettePatch.confirmed, let ready = palettePatch.ready, ready.base === output.raster,
           ready.previous == output.request, ready.request == request {
            palettePatch.clear()
            published = ready.output
            return true
        }
        if preparing, pixels.width * pixels.height > 2_000_000 { return false }
        #endif
        let player = EBookImagePlayback()
        let frame = try player.capture { try request.capture(metalWindow, region: region) }
        guard !player.hasAnimations else { return false }
        #if os(iOS)
        let patch = try await preparing ? metalWindow.prepareHighlight(frame) : metalWindow.displayFrame(frame)
        #else
        let patch = try await metalWindow.displayFrame(frame)
        #endif
        try Task.checkCancellation()
        guard patch.width == Int(pixels.width), patch.height == Int(pixels.height) else { return false }
        output.edits.append(EBookMetalPatch(preparedImage: nil, origin: region.origin, frame: patch))
        #if os(iOS)
        if preparing {
            let previous = output.request
            output.request = request
            palettePatch.ready = (output.raster, previous, request, output)
            return true
        }
        #endif
        output.request = request
        published = output
        return true
    }

    private func renderVisiblePages(_ request: DisplayRequest?) async {
        guard !Task.isCancelled else { return }
        #if os(iOS)
        if palettePatch.ready?.request != request { palettePatch.clear() }
        #endif
        if request?.mode != .paged || request?.animates != true { pageClock.next = nil }
        let previous = published?.request.sheets.first
        failedRequest = nil
        if !bridgesTurn(to: request) && !bridgesHighlight(to: request) && !keepsFixedPages(request) { published = nil }
        guard let request else {
            if scenePhase != .active || session.layout == nil { metalWindow.releaseResources() }
            else { metalWindow.invalidate() }
            return
        }
        do {
            if (try? await repaintMarks(request)) == true { return }
            try Task.checkCancellation()
            try await session.prepareFirstFrame(in: metalWindow)
            let player: EBookImagePlayback
            var frame: EBookMetalSurface.Frame?
            var raster: EBookMetalFrame
            let lookupStart = ContinuousClock.now
            if request.mode == .paged, (1...2).contains(request.sheets.count), let sheet = request.sheets.first,
               published?.updates == nil, pageClock.next == nil,
               let cached = metalWindow.displayCachedPage(sheet.page, following: request.sheets.dropFirst().first?.page,
                                                          pixelsPerPoint: request.scale) {
                raster = cached
                player = EBookImagePlayback()
                EBookTiming.record("frame.hitBeforeCapture", since: lookupStart)
            } else if let outgoing = published?.updates, let prepared = outgoing.pending,
               prepared.imminent(at: .now) {
                (player, frame, raster) = try await turnFrame(request, outgoing: outgoing, prepared: prepared)
                try Task.checkCancellation()
                pageClock.publish(player)
            } else {
                published?.updates?.pending = nil
                player = pageClock.next ?? EBookImagePlayback()
                let captureStart = ContinuousClock.now
                let captured = try player.capture { try request.capture(metalWindow) }
                frame = captured
                EBookTiming.record("frame.capture", since: captureStart)
                if request.mode == .continuous && request.animates && player.hasAnimations {
                    let pages = Set(request.sheets.map { pageAddress(in: $0.layout, index: $0.index) })
                    if pages != animatedScrollPages {
                        animatedScrollPages = pages
                        // A different canvas starts its own task. Don't allocate
                        // the old viewport's poster just to discard it immediately.
                        if request.bounds.size == surfaceSize, displayRequest(size: surfaceSize) != request {
                            return
                        }
                    }
                }
                if request.mode == .paged { pageClock.publish(player) }
                let renderStart = ContinuousClock.now
                let hits = metalWindow.pageHits
                let promotions = metalWindow.promotions
                raster = try await renderPoster(captured, player: player, animates: request.animates)
                let phase = metalWindow.pageHits != hits ? "frame.hit" :
                    (metalWindow.promotions != promotions ? "frame.promoted" : "frame.render")
                EBookTiming.record(phase, since: renderStart)
            }
            try Task.checkCancellation()
            let animation = try frame.flatMap {
                request.animates && player.hasAnimations ? try metalWindow.animation($0, player: player) : nil
            }
            var margin = raster.posterInset
            var edgeImage: CGImage?
            #if os(iOS)
            if margin > 0 {
                edgeImage = try raster.systemImage()
            } else if let animation, let compact = try? await animation.compactPoster(raster),
               let image = try? compact.image.systemImage() {
                raster = compact.image
                margin = compact.inset
                edgeImage = image
            }
            #endif
            try Task.checkCancellation()
            if !raster.hasTiles { _ = try raster.presentationBytes() }
            let updates = animation.map {
                EBookLayerUpdates(bounds: $0.pixelBounds?.platformRect, raster: raster, margin: margin, edgeImage: edgeImage)
            }
            let output = PublishedPage(request: request, raster: raster, updates: updates)
            published = output
            Self.renderLog.debug("MVG generation \(metalWindow.generation) \(String(describing: request.mode))")
            if let updates, let animation {
                var playback = EBookMetalPlayback(animation: animation, player: player, scale: request.scale)
                playback.textureOnly = raster.texture != nil
                playback.inset = margin
                while let prepared = try await playback.prepare() {
                    try Task.checkCancellation()
                    if request.mode == .paged { updates.pending = prepared }
                    try await prepared.wait()
                    try Task.checkCancellation()
                    publish(prepared, on: updates, paged: request.mode == .paged)
                }
                return
            }
            guard request.mode == .paged, let sheet = request.sheets.first else { return }
            let forward = previous.map {
                $0.layout === sheet.layout ? $0.index <= sheet.index :
                    $0.layout.chapter.spineIndex < sheet.layout.chapter.spineIndex
            } ?? true
            let next = sheet.index + (forward ? 1 : -1)
            let token = metalWindow.generation
            #if os(macOS)
            // Give input and the first visible frame priority over synchronous snapshot capture.
            try await Task.sleep(for: .milliseconds(32))
            while session.draggingSpineSelection { try await Task.sleep(for: .milliseconds(60)) }
            guard token == metalWindow.generation, published?.request == request else { return }
            #else
            await Task.yield()
            #endif
            let target: (EBookLayout, Int)
            if sheet.layout.pages.indices.contains(next), next != 0 || sheet.layout.openingLeaf == nil {
                target = (sheet.layout, next)
            } else if let leaf = await session.preparedTurnLeaf(from: sheet.layout, forward: forward) {
                target = leaf
            } else { return }
            guard !Task.isCancelled, token == metalWindow.generation, published?.request == request else { return }
            let neighbor = EBookNativePage(layout: target.0, index: target.1)
            if target.0.pages[target.1].continuation == nil,
               !metalWindow.needsPageCaptureForPrefetch(neighbor, pixelsPerPoint: request.scale) { return }
            // Keep speculative captures out of the visible cursor. A poster
            // with live resources must be captured again by its own player.
            let probe = EBookImagePlayback()
            let prepared = try? probe.capture { () throws -> EBookMetalSurface.Frame? in
                let next = target.0.pages[target.1].continuation.map { EBookNativePage(layout: $0.layout, index: 0) }
                return try metalWindow.capturePage(neighbor, following: next, pixelsPerPoint: request.scale)
            }
            if let prepared, !probe.hasAnimations { metalWindow.prefetch(prepared) }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            published = nil
            metalWindow.invalidate()
            failedRequest = request
            Self.renderLog.error("Metal page failed: \(String(describing: error))")
        }
    }

    private static let selectionSpace = "EPUB selection viewport"

    let session: EBookSession
    let acceptsArrows: Bool
    let pageMode: Bool
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readerReadingPositionWriter) private var positionWriter
    @Environment(\.readerEbookProgressOverlayVisible) private var progressOverlayVisible
    @Environment(\.addEbookSelectionToNote) private var addSelectionToNote
    @Environment(\.readerEditEPUBHighlightNote) private var editHighlightNote
    @GestureState private var magnification: MagnifyGesture.Value?
    @State private var scroll = ScrollPosition(idType: EBookContinuousPageID.self)
    @State private var continuousRestore: ContinuousRestore?
    @State private var continuousGeometry: ContinuousGeometry?
    @State private var adjustingContinuousRestore: Task<Void, Never>?
    @State private var continuousScrollPhase: ScrollPhase = .idle
    @State private var scrollSettling: Task<Void, Never>?
    @State private var pan = ScrollPosition()
    @State private var fixedVisible = CGRect.zero
    @State private var fixedScrollPhase: ScrollPhase = .idle
    @State private var fixedPanOrigin: (presentation: UUID, offset: CGPoint)?
    @State private var fixedScrollSettling: Task<Void, Never>?
    @State private var userScrolling = false
    @State private var expandedFormula: EBookFormulaDetail?
    @State private var expandedMedia: EBookMediaDetail?
    #if os(macOS)
    @Environment(\.ebookMediaHost) private var mediaHost
    #endif
    @State private var showingTranslation = false
    @State private var translationText = ""
    @State private var translationAnchor = UnitPoint.bottom
    @State private var pageFrames: [EBookPageFrames.Address: CGRect] = [:]
    private struct ReadingViewport: Equatable, Sendable {
        let size: CGSize
        let showsAI: Bool
    }

    @Environment(\.readerEPUBShowsAI) private var showsAI
    @State private var surfaceSize = CGSize.zero
    @Environment(\.readerControls) private var readingControls
    @Environment(\.readerEPUBPageBookmarks) private var pageBookmarks
    #if os(macOS)
    @Environment(\.readerEPUBBookmarkNavigatorIsOpen) private var bookmarkNavigatorIsOpen
    @State private var paintedPages: Set<EBookPageFrames.Address> = []
    #endif
    @State private var selectionClock = EBookSelectionClock()
    @State private var trackingDrag = false
    @State private var edgeDirection: Bool?
    @State private var edgeTask: Task<Void, Never>?
    @GestureState private var gestureActive = false
    #if os(macOS)
    @State private var lookupConsumedPress = false
    @State private var selectionActionsAnchor: ReaderSelectionAnchor?
    @State private var contextWordID: UUID?
    @State private var contextLookup: (() -> Void)?
    @State private var lookupAfterDismissal: (() -> Void)?
    @State private var showsSelectionActions = false
    @State private var contextAnchor = EBookMouseSelection.ContextAnchor()
    @State private var highlightActionIDs: [String] = []
    @State private var activeHighlightID: String?
    #endif
    #if os(iOS)
    @GestureState private var handleGestureActive = false
    @State private var holdingPadSelection = false
    @State private var grabbedHandle: EBookSpineSelection.Edge?
    @State private var handleDragOffset = CGSize.zero
    @State private var padMenuTarget: PadMenuTarget?
    @State private var padMenuPage: PadMenuPage = .compact
    @State private var padMenuSize = CGSize.zero
    @ScaledMetric(relativeTo: .body) private var padExpandedMenuRowHeight: CGFloat = 44
    @State private var savingPadPencilHighlight = false
    @State private var padPencilColor: ReaderTextMark.Color?
    @State private var padHighlightMarkID: String?
    @State private var padHighlightShare: EBookHighlightShare?
    @State private var padDictionary: EBookLookupAnchor.Request?
    @State private var padDictionaryFallback: EBookLookupAnchor.Request?
    @Environment(\.readerSearchEPUBHighlight) private var searchHighlight

    private enum PadMenuTarget {
        case selection
        case highlight(PadHighlight)
    }

    private enum PadMenuPage { case compact, palette, expanded }

    private struct PadHighlight {
        let hit: EBookPageView.PadHighlightHit
        let layout: EBookLayout
        let address: EBookPageFrames.Address
    }

    private var usesPadTextSelection: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var holdsViewportForPadSelection: Bool { usesPadTextSelection && (holdingPadSelection || grabbedHandle != nil) }
    private var readingTheme: ReaderWebAppearance.Theme { session.layout?.configuration.appearance.theme ?? .light }
    #endif

    private var usesUIKitPageKeys: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && (pageMode || usesFixedPageViewport)
        #else
        false
        #endif
    }

    private var usesFixedPageViewport: Bool {
        session.fixed && (pageMode || session.continuousWritingMode == nil || session.isReadingPanels)
    }

    private var spaceTurnsRight: Bool? {
        #if os(iOS)
        return usesUIKitPageKeys ? session.progress?.rightToLeft != true : nil
        #elseif os(macOS)
        return (pageMode || session.fixed) ? session.progress?.rightToLeft != true : nil
        #else
        return nil
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let request = displayRequest(size: geometry.size)
            Group {
                if let layout = session.layout, layout.pages.indices.contains(session.pageIndex) {
                    if let spread = session.fixedSpread, let offset = spread.geometry.focusedPanOffset {
                        let viewport = CGRect(origin: offset, size: geometry.size)
                        let (canvas, placements) = Self.pagePlacements(layout, spread: spread, index: session.pageIndex)
                        fixedPageCanvas(layout, spread: spread, canvas: canvas, placements: placements)
                            .offset(x: -offset.x, y: -offset.y)
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                            .clipped()
                            .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
                            .simultaneousGesture(fixedMagnifyGesture(in: geometry.size) { viewport })
                    } else if session.isReadingPanels, layout.configuration.focusedRegion != nil, let offset = session.fixedPanOffset() {
                        let viewport = CGRect(origin: offset, size: geometry.size)
                        page(layout, index: session.pageIndex, crop: viewport, joinsSpread: true)
                            .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
                            .simultaneousGesture(fixedMagnifyGesture(in: geometry.size) { viewport })
                    } else if usesFixedPageViewport {
                        fixedPage(layout, viewport: geometry.size)
                    } else if pageMode {
                        let continuation = session.visibleContinuation
                        let companion = spreadCompanion(continuation)
                        ZStack(alignment: .topLeading) {
                            pageContent(layout, index: session.pageIndex, spreadCompanion: companion)
                            if let continuation {
                                pageContent(continuation.layout, index: 0, crop: continuation.frame.platformRect, joinsSpread: true,
                                            artworkDrawnBySpread: companion != nil)
                                    .position(x: continuation.frame.midX, y: continuation.frame.midY)
                            }
                        }
                        .frame(width: layout.pages[session.pageIndex].size.width, height: layout.pages[session.pageIndex].size.height)
                        .overlay {
                            // Both leaves use spread coordinates. The next chapter's
                            // crop is the text column, inset from the physical page.
                            bookmarkCorners(in: layout, page: session.pageIndex, crop: nil)
                            if let continuation {
                                bookmarkCorners(in: continuation.layout, page: 0, crop: nil)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        continuous(layout)
                    }
                } else {
                    Color.clear
                }
            }
            .environment(\.ebookMetalOutput, published.flatMap { output in
                guard let request, output.request == request || bridgesTurn(to: request) || bridgesHighlight(to: request)
                        || keepsFixedPages(request) else { return nil }
                let origins = keepsFixedPages(request) ? output.request.sheets : request.sheets
                return EBookMetalOutput(raster: output.raster, edits: output.edits, updates: output.updates, scale: output.request.scale,
                    bridgingMarks: !bridgesHighlight(to: request) ? [:] : Dictionary(uniqueKeysWithValues: output.request.sheets.map {
                        (pageAddress(in: $0.layout, index: $0.index), $0.highlights.compactMap(\.markID))
                    }),
                    origins: Dictionary(uniqueKeysWithValues: origins.map {
                        (pageAddress(in: $0.layout, index: $0.index), $0.origin)
                    }))
            })
            .task(id: RenderKey(request: request, retry: retryID)) { await renderVisiblePages(request) }
            .overlay {
                if let failedRequest, failedRequest == request {
                    VStack {
                        Text("Metal couldn’t render this page.")
                        Button("Retry") { retryID &+= 1 }
                    }.padding().background(.regularMaterial)
                }
            }
            .onDisappear {
                pageClock.next = nil
                published = nil
                metalWindow.releaseResources()
                turnWindow.releaseResources()
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                published = nil
                metalWindow.releaseResources()
                turnWindow.releaseResources()
                retryID &+= 1
            }
            #endif
            .clipped()
            .overlay {
                let scene = transitionScene(viewport: geometry.size)
                #if os(iOS)
                ReaderInteractivePageCurl(scene: scene, wholeWindow: session.curlsReaderWindow, canTurn: canStartPageTurn,
                                          configureCommands: { session.animatePageTurn = $0 }) { right in
                    await transitionDestination(right: right, viewport: geometry.size)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                #elseif os(macOS)
                ReaderSlidingPageTurn(scene: scene, animate: session.curlsPages && !reduceMotion,
                                      canTurn: canStartPageTurn, directTurn: session.turnFromEdge,
                                      configureCommands: { command in
                                          session.animatePageTurn = command.map { turn in { right, _ in turn(right) } }
                                      },
                                      tracksPagePaint: pageMode && !session.fixed,
                                      paintedPresentation: paintedPresentation) { right in
                    await transitionDestination(right: right, viewport: geometry.size)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                #endif
            }
        }
        #if os(macOS)
        .background(ReaderMacWindowAttachment { window in
            session.attachReadingWindow(window)
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { notification in
            guard let window = notification.object as? NSWindow else { return }
            session.refreshReadingWindowPageMode(for: window)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            session.refreshReadingWindowPageMode()
        }
        #endif
        .onPreferenceChange(EBookPageFrames.self) { frames in
            pageFrames = frames
            reportReadingViewport()
            updateContinuousViewport(recording: userScrolling)
            if !userScrolling { adjustContinuousRestoreWhenSettled() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderReadingPositionWriter.captureVisiblePositions)) { event in
            guard acceptsArrows, let positionWriter,
                  event.object as? ReaderReadingPositionWriter === positionWriter else { return }
            if usesFixedPageViewport {
                finishFixedPan(in: fixedVisible)
                fixedScrollPhase = .idle
            } else if !pageMode {
                suspendContinuousScroll(recording: true)
            }
        }
        .onGeometryChange(for: ReadingViewport.self) { [showsAI] geometry in
            ReadingViewport(size: geometry.size, showsAI: showsAI)
        } action: { viewport in
            surfaceSize = viewport.size
            session.setViewport(viewport.size, showsAI: viewport.showsAI)
            reportNarrationViewport()
        }
        #if os(iOS)
        .simultaneousGesture(spineSelectionGesture, including: acceptsArrows && session.supportsSpineSelection && !usesPadTextSelection ? .all : .none)
        .onChange(of: gestureActive) { _, active in
            if !active, trackingDrag {
                Task { @MainActor in
                    await Task.yield()
                    if !gestureActive, trackingDrag, grabbedHandle == nil { finishDrag(cancelled: true) }
                }
            }
        }
        .overlay { selectionHandles }
        .overlay { padAnnotationMenu }
        .sheet(item: $padHighlightShare) { $0 }
        .overlay {
            if usesPadTextSelection {
                EBookLookupAnchor(request: padDictionary, theme: readingTheme) { request in
                    guard padDictionary?.id == request.id else { return }
                    padDictionaryFallback = request
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topLeading) { padDictionaryFallbackPopover }
        .onChange(of: session.presentation) { _, _ in padMenuTarget = nil }
        .onChange(of: acceptsArrows) { _, active in
            if !active {
                holdingPadSelection = false
                padMenuTarget = nil
                savingPadPencilHighlight = false
                padPencilColor = nil
            }
        }
        .onChange(of: session.draggingSpineSelection) { _, dragging in
            if !dragging { savePadPencilHighlight() }
        }
        .overlay(alignment: .bottom) {
            if acceptsArrows, session.hasCompletedSelection, !usesPadTextSelection {
                HStack {
                    if session.readOnly {
                        Button("Copy Selection", systemImage: "document.on.document", action: copySelection)
                    }
                    Button("Translate Selection", systemImage: "translate", action: translateSelection)
                    if !session.readOnly, let addSelectionToNote {
                        Button("Add to Note", systemImage: "note.text") { addSelectionToNote() }
                    }
                    Menu("Read Aloud", systemImage: "speaker.wave.2") {
                        Button("Read from Here") { session.readAloudFromSelectionContext() }
                        Button("Read Selection") {
                            if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
                        }
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .padding(.bottom, 12)
            }
        }
        .onChange(of: handleGestureActive) { _, active in
            if !active, grabbedHandle != nil {
                Task { @MainActor in
                    await Task.yield()
                    if !handleGestureActive, grabbedHandle != nil { releaseHandle(cancelled: true) }
                }
            }
        }
        #endif
        .coordinateSpace(name: Self.selectionSpace)
        .onDisappear { finishDrag(cancelled: true) }
        .modifier(ReaderPageArrowKeys(enabled: acceptsArrows && expandedMedia == nil && !usesUIKitPageKeys,
                                      spaceTurnsRight: spaceTurnsRight, turn: session.turnWithArrow))
        #if os(iOS)
        .background { pageKeyboard }
        #endif
        .sheet(item: $expandedFormula) { $0 }
        #if os(iOS)
        .fullScreenCover(item: $expandedMedia) { $0 }
        .overlay {
            if usesPadTextSelection {
                EBookTranslationAnchor(isPresented: $showingTranslation, text: translationText,
                                            anchor: translationAnchor, theme: readingTheme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .translationPresentation(isPresented: usesPadTextSelection ? .constant(false) : $showingTranslation,
                                 text: translationText, attachmentAnchor: .point(translationAnchor))
        #else
        .onChange(of: expandedMedia?.id) { old, new in
            if new != nil { mediaHost?.wrappedValue = expandedMedia }
            else if mediaHost?.wrappedValue?.id == old { mediaHost?.wrappedValue = nil }
        }
        .onDisappear {
            if let id = expandedMedia?.id, mediaHost?.wrappedValue?.id == id { mediaHost?.wrappedValue = nil }
            expandedMedia = nil
        }
        .overlay {
            if mediaHost == nil, let expandedMedia { expandedMedia }
        }
        .translationPresentation(isPresented: $showingTranslation, text: translationText,
                                 attachmentAnchor: .point(translationAnchor))
        #endif
        .onChange(of: showingTranslation) { _, visible in
            if !visible {
                translationText = ""
                translationAnchor = .bottom
            }
        }
        .onChange(of: acceptsArrows) { _, active in
            if active { reportReadingViewport() }
            else {
                session.showNarrationViewport([], for: session.presentation)
                showingTranslation = false
                suspendContinuousScroll(recording: false)
            }
        }
        #if os(macOS)
        .overlay(alignment: .topLeading) { selectionActionsPopover }
        .onChange(of: showsSelectionActions) { _, visible in
            guard !visible else { return }
            hideSelectionActions()
        }
        .onChange(of: session.marks) { _, marks in
            let ids = Set(marks.map(\.id))
            if let activeHighlightID, !ids.contains(activeHighlightID) { hideSelectionActions() }
            else if !highlightActionIDs.isEmpty, highlightActionIDs.allSatisfy({ !ids.contains($0) }) { hideSelectionActions() }
        }
        .onChange(of: session.hasCompletedSelection) { _, completed in
            if !completed, highlightActionIDs.isEmpty { hideSelectionActions() }
        }
        .onChange(of: acceptsArrows) { _, active in
            if !active {
                hideSelectionActions()
                expandedMedia = nil
            }
        }
        .background {
            if acceptsArrows, expandedMedia == nil {
                EBookMouseSelection(progressOverlayVisible: progressOverlayVisible,
                                         contextAnchor: contextAnchor,
                                         began: beginMouseSelection,
                                         changed: { start, current in
                                             if !lookupConsumedPress { updateDrag(from: start, to: current, beginsAtWord: false) }
                                         },
                                         finished: { finishDrag() },
                                         cancelled: { finishDrag(cancelled: true) },
                                         cancelActions: cancelSelectionActions,
                                         hasDraft: { session.draggingSpineSelection })
            }
        }
        .background {
            ReaderTrackpadPageInput(enabled: acceptsArrows && expandedMedia == nil && transitionScene(viewport: surfaceSize) == nil
                                    && (session.continuousWritingMode == nil || session.isReadingPanels)
                                    && (session.fixed ? fixedFitsHorizontally || session.isReadingPanels : pageMode),
                                    canTurn: { session.selectedLocation == nil && !currentTableScrolls }, turn: session.turnWithArrow)
        }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var pageKeyboard: some View {
        // Keep one responder for the viewport when page and continuation views are replaced.
        if (usesUIKitPageKeys || session.hasCompletedSelection), acceptsArrows, scenePhase == .active,
           expandedFormula == nil, expandedMedia == nil, !showingTranslation,
           padHighlightShare == nil, padDictionary == nil, padDictionaryFallback == nil {
            let turn: ((Bool) -> Void)? = usesUIKitPageKeys ? { session.turnFromKeyboard($0) } : nil
            let copy: (() -> Void)? = session.hasCompletedSelection ? { copySelection() } : nil
            EBookPageKeyboard(presentation: session.presentation, spaceTurnsRight: session.progress?.rightToLeft != true,
                             turn: turn, copy: copy)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
    #endif

    private func page(_ layout: EBookLayout, index: Int, crop: CGRect? = nil, joinsSpread: Bool = false) -> some View {
        pageContent(layout, index: index, crop: crop, joinsSpread: joinsSpread)
            .overlay { bookmarkCorners(in: layout, page: index, crop: crop) }
    }

    private func spreadCompanion(_ continuation: EBookLayout.Continuation?)
        -> EBookPageView.SpreadCompanion? {
        guard let continuation else { return nil }
        let next = continuation.layout
        let markup = pageMarkup(in: next, index: 0)
        return .init(layout: next, crop: continuation.frame.platformRect,
                     selection: session.fixed ? markup.selection : nil,
                     highlights: next.pageHighlights(markup.highlights, onPage: 0),
                     tableOffset: tableOffset(for: pageAddress(in: next, index: 0), in: next) ?? 0)
    }

    private func pageContent(_ layout: EBookLayout, index: Int, crop: CGRect? = nil, joinsSpread: Bool = false,
                             spreadCompanion: EBookPageView.SpreadCompanion? = nil,
                             artworkDrawnBySpread: Bool = false) -> some View {
        let continuous = crop != nil && !joinsSpread
        var page = EBookPageView(layout: layout, index: index, viewportCrop: crop)
        let address = pageAddress(in: layout, index: index)
        page.spreadCompanion = spreadCompanion
        if spreadCompanion != nil {
            page.spreadTableOffset = tableOffset(for: address, in: layout) ?? 0
        }
        page.artworkDrawnExternally = artworkDrawnBySpread
        page.usesContinuousArtwork = continuous && session.continuousWritingMode == layout.writingMode
        let scrollingTable = page.usesContinuousTableSnapshot
        let allowsSpineDrag = layout.pages[index].table == nil || scrollingTable || spreadCompanion != nil || artworkDrawnBySpread
        let markup = pageMarkup(in: layout, index: index)
        page.overlaysSelection = !session.fixed
        page.selection = markup.selection
        page.highlights = layout.pageHighlights(markup.highlights, onPage: index)
        if acceptsArrows, page.selection != nil, session.hasCompletedSelection, let selector = session.selectedLocation?.selector {
            page.onTranslateSelection = translateSelection
            if !session.readOnly { page.onAddSelectionToNote = addSelectionToNote.map { action in { action() } } }
            page.onReadSelection = { if session.acceptsPageArrows { session.readAloud(selection: selector) } }
        }
        if layout === session.layout {
            page.rubyMatch = session.rubySearchMatch
            if index == session.pageIndex { page.tableFocus = session.readingOffset }
        }
        if artworkDrawnBySpread || scrollingTable, layout.pages[index].table?.needsScroll == true,
           let start = speech.readingHighlight(for: session.speechID)?.start,
           start.section == layout.chapter.spineIndex, layout.pageIndex(forLogicalOffset: start.offset) == index {
            page.tableFocus = start.offset
        }
        if let cursor = session.readingCursor, cursor.section == layout.chapter.spineIndex,
           page.selection == nil, !session.draggingSpineSelection, layout.logicalRange(onPage: index)?.contains(cursor.offset) == true {
            page.readingOffset = cursor.offset
        }
        // Keep keyboard navigation anchored while the spoken passage replaces the caret.
        let isNarrating = speech.isReading(for: session.speechID)
        if !isNarrating, let offset = page.readingOffset {
            if layout.pages[index].table == nil,
               let caret = layout.selectionCaret(at: offset, edge: .start, onPage: index) {
                page.readingCaret = caret.bar.platformRect
            } else if offset < layout.chapter.text.length {
                let cluster = (layout.chapter.text.string as NSString).rangeOfComposedCharacterSequence(at: offset)
                let range = cluster.location..<NSMaxRange(cluster)
                let rects = layout.pages[index].table == nil ? layout.selectionRects(for: range, onPage: index)
                    : layout.tableSelectionRects(for: range, onPage: index)
                if let rect = rects.first {
                    page.readingCaret = CGRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height)
                }
            }
        }
        #if os(iOS)
        // While narration owns the cursor, ordinary taps reveal or dismiss controls.
        let allowsCursorPlacement = !isNarrating
        #else
        let allowsCursorPlacement = true
        #endif
        if acceptsArrows && allowsCursorPlacement {
            page.onReadingCursor = { offset, point in
                if continuous { session.interactWithContinuousPage(layout, index: index) }
                session.placeReadingCursor(at: offset, on: layout, point: point)
                readingControls?.show()
            }
        }
        #if os(macOS)
        if !session.fixed {
            if !continuous { page.spineDragActive = { session.draggingSpineSelection } }
            page.onLinkPointer = { path, active in
                guard path != nil || linkPointer?.address == address else { return }
                let next = path.map { LinkPointer(address: address, path: $0, active: active) }
                if next != linkPointer { linkPointer = next }
            }
        }
        #endif
        page.onTextHit = { hit, point in
            if let link = layout.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) {
                visitedLinks.insert(link)
                linkPointer = nil
            }
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tap(hit, on: layout, point: point)
        }
        page.onGraphicalLink = { link, point in
            visitedLinks.insert(link)
            linkPointer = nil
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tapLink(link, on: layout, point: point)
        }
        page.onImageHit = { point in
            if continuous { session.interactWithContinuousPage(layout, index: index) }
            session.tapImage(at: point, on: layout)
        }
        page.onBlankHit = { session.tapBlank() }
        page.onOpenFormula = { formula in expandedFormula = EBookFormulaDetail(layout: layout, formula: formula) }
        if acceptsArrows {
            page.onOpenImage = { image in expandedMedia = .image(EBookImageDetail(preview: image, close: { expandedMedia = nil })) }
            page.onOpenTable = { table in
                expandedMedia = .table(EBookTableDetail(layout: layout, table: table, close: { expandedMedia = nil }) { hit in
                    expandedMedia = nil
                    if continuous { session.interactWithContinuousPage(layout, index: index) }
                    session.dismissSelection()
                    session.tap(hit, on: layout, point: nil)
                })
            }
        }
        #if os(macOS)
        if acceptsArrows {
            if expandedMedia == nil { page.onArrowKey = session.turnWithArrow }
            if session.hasCompletedSelection { page.onCopySelection = copySelection }
            page.spaceTurnsRight = spaceTurnsRight
            page.onShowContextActions = presentContextActions
            page.onSelectLookupWord = { range, temporary in
                session.selectLookupWord(range, on: layout, index: index, temporary: temporary)
            }
            page.onDictionaryLookup = {
                lookupConsumedPress = true
                hideSelectionActions()
            }
        }
        #endif
        #if os(iOS)
        if acceptsArrows, session.supportsSpineSelection, allowsSpineDrag, !usesPadTextSelection {
            page.onWordPress = { beginWordSelection(at: $0, index: index, in: layout) }
            page.onWordPressEnd = { cancelled in
                // The enclosing gesture continues across pages. This also handles
                // a stationary long press that produced no SwiftUI drag.
                if !gestureActive, grabbedHandle == nil { finishDrag(cancelled: cancelled) }
            }
        }
        #endif
        page.onSelection = { range, pressedOffset in
            guard acceptsArrows, !session.draggingSpineSelection else { return }
            if continuous, range != nil { session.interactWithContinuousPage(layout, index: index) }
            if let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
            session.select(range, on: layout, pressedOffset: pressedOffset)
        }
        if acceptsArrows, !session.draggingSpineSelection {
            page.onReadFromHere = { offset in
                if continuous { session.interactWithContinuousPage(layout, index: index) }
                session.readAloudFromContext(at: offset, on: layout)
            }
        }
        if acceptsArrows, !continuous, session.fixed ? fixedFitsHorizontally || session.isReadingPanels : pageMode {
            page.onSwipe = { session.turnWithArrow($0) }
        }
        if pageMode, !joinsSpread, !session.fixed, layout.pages[index].table == nil, session.curlsPages {
            page.curlRight = session.pageTurnRight
        }
        #if os(macOS)
        if pageMode, !session.fixed {
            page.frameAddress = address
            page.onPagePainted = {
                guard address.presentation == session.presentation, !paintedPages.contains(address) else { return }
                var pages = paintedPages.filter { $0.presentation == address.presentation }
                pages.insert(address)
                paintedPages = pages
            }
        }
        #endif
        page.frameAddress = address
        #if os(iOS)
        if acceptsArrows, usesPadTextSelection {
            page.onPadSelection = { range, fromPencil in
                padMenuTarget = nil
                savingPadPencilHighlight = false
                beginPadSelectionPreview(fromPencil: fromPencil)
                if let range { session.selectLookupWord(range, on: layout, index: index) }
                else { session.dismissSelection() }
            }
            page.onPadSelectionTap = {
                guard session.hasCompletedSelection else { return false }
                showPadMenu(.selection)
                return true
            }
            page.onPadHighlightTap = { hit in
                guard let hit, session.marks.contains(where: { hit.ids.contains($0.id) }) else {
                    padMenuTarget = nil
                    return false
                }
                session.dismissSelection()
                showPadMenu(.highlight(PadHighlight(hit: hit, layout: layout, address: address)))
                return true
            }
            page.onPadSelectionEnd = { cancelled, fromPencil in
                holdingPadSelection = false
                guard grabbedHandle == nil else { return }
                if trackingDrag { finishDrag(cancelled: cancelled) }
                else if cancelled { session.dismissSelection() }
                if !cancelled, fromPencil, !session.readOnly {
                    padMenuTarget = nil
                    savingPadPencilHighlight = true
                    savePadPencilHighlight()
                } else {
                    padPencilColor = nil
                    if cancelled { padMenuTarget = nil }
                    else { showPadMenu(.selection) }
                }
            }
            if session.supportsSpineSelection, allowsSpineDrag {
                page.onPadSelectionDrag = { origin, current, beginsAtWord, fromPencil in
                    guard grabbedHandle == nil, let frame = pageFrames[address] else { return }
                    padMenuTarget = nil
                    beginPadSelectionPreview(fromPencil: fromPencil)
                    // Table gestures originate in fragment coordinates, including the scrolled part.
                    let shift = layout.pages[index].table?.viewport(at: tableOffset(for: address, in: layout) ?? 0)
                        .contentOrigin ?? .zero
                    func surfacePoint(_ point: CGPoint) -> CGPoint {
                        CGPoint(x: point.x + frame.minX + shift.x, y: point.y + frame.minY + shift.y)
                    }
                    updateDrag(from: surfacePoint(origin), to: surfacePoint(current), beginsAtWord: beginsAtWord)
                }
            }
        }
        #endif
        if acceptsArrows, layout.pages[index].table?.needsScroll == true {
            page.positionWriter = positionWriter
            page.onTablePan = { offset in
                guard let frame = pageFrames[address] else { return }
                let visible = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
                session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset,
                                    for: address.presentation)
            }
        }
        #if os(iOS)
        if let output = published, output.updates != nil || output.raster.hasTiles,
           output.request.sheets.contains(where: { $0.layout === layout && $0.index == index }) {
            page.hasMetalSurface = true
        }
        #endif
        return page
            .overlay {
                if !artworkDrawnBySpread {
                    EBookMetalSlice(address: address, crop: crop)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if page.overlaysSelection || page.readingCaret != nil {
                    EBookSelectionOverlay(address: address, crop: crop, layout: layout, index: index,
                                          storedRange: page.overlaysSelection ? markup.selection : nil,
                                          liveSession: page.overlaysSelection && session.draggingSpineSelection ? session : nil,
                                          pencil: pencilPreview,
                                          highlights: page.highlights, caret: page.readingCaret,
                                          tableOffset: tableOffset(for: address, in: layout) ?? 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            #if os(iOS)
            .overlay {
                if UIDevice.current.userInterfaceIdiom != .pad && pageMode && !joinsSpread && !session.fixed && session.curlsPages {
                    EBookTurnOverlay(page: page)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            #endif
            .background {
                GeometryReader { geometry in
                    // Page frames use uncropped page coordinates for selection and reading positions.
                    let origin = geometry.frame(in: .named(Self.selectionSpace)).origin
                    let uncropped = CGPoint(x: origin.x - (crop?.minX ?? 0), y: origin.y - (crop?.minY ?? 0))
                    Color.clear.preference(key: EBookPageFrames.self, value: [
                        address: CGRect(origin: uncropped, size: layout.pages[index].size.platformSize)
                    ])
                }
            }
    }

    @ViewBuilder
    private func bookmarkCorners(in layout: EBookLayout, page index: Int, crop: CGRect?) -> some View {
        if let pageBookmarks {
            let surface = crop ?? CGRect(origin: .zero, size: layout.pages[index].size.platformSize)
            let size = ReaderPageBookmarkButton.size
            let leaves = layout.bookmarkLeaves(onPage: index)
            let idsByLeaf = session.bookmarkIDs(on: leaves, in: layout, page: index, bookmarks: pageBookmarks.bookmarks)
            ZStack {
                ForEach(leaves, id: \.right) { leaf in
                    if let edge = layout.bookmarkEdge(for: leaf, in: surface.bookRect), edge >= size.width + 8 {
                        let ids = idsByLeaf[leaf] ?? []
                        if pageBookmarks.showsUnmarked || !ids.isEmpty {
                            ReaderPageBookmarkButton(ids: ids, enabled: pageBookmarks.canChange, remove: pageBookmarks.remove) {
                                if let location = session.bookmarkLocation(for: leaf, in: layout) {
                                    pageBookmarks.add(location)
                                }
                            }
                            .accessibilityIdentifier("ReaderEPUBCornerBookmark-\(leaf.section)-\(index)-\(leaf.start)")
                            .position(x: edge - 8 - size.width / 2, y: size.height / 2)
                        }
                    }
                }
            }
        }
    }

    private func pageAddress(in layout: EBookLayout, index: Int) -> EBookPageFrames.Address {
        .init(layout: ObjectIdentifier(layout), page: index, presentation: session.presentation)
    }

    #if os(macOS)
    private var paintedPresentation: UUID? {
        guard let layout = session.layout,
              paintedPages.contains(pageAddress(in: layout, index: session.pageIndex)) else { return nil }
        if let continuation = session.visibleContinuation,
           !paintedPages.contains(pageAddress(in: continuation.layout, index: 0)) { return nil }
        return session.presentation
    }
    #endif

    private func tableOffset(for address: EBookPageFrames.Address, in layout: EBookLayout) -> CGFloat? {
        guard layout.pages.indices.contains(address.page), let table = layout.pages[address.page].table,
              let content = pageFrames[address.table] else { return nil }
        return -table.contentOffset(content.bookRect)
    }

    private var pencilPreview: ReaderTextMark.Color? {
        #if os(iOS)
        padPencilColor
        #else
        nil
        #endif
    }

    private func pageMarkup(in layout: EBookLayout, index: Int? = nil)
        -> (selection: Range<Int>?, highlights: [EBookLayout.Highlight]) {
        #if os(macOS)
        let selection = !session.fixed && session.draggingSpineSelection ? nil : session.selectionRange(in: layout)
        #else
        var selection = session.selectionRange(in: layout)
        #endif
        var highlights = session.displayedHighlights(in: layout)
        #if os(iOS)
        if let color = padPencilColor, let range = selection, index == nil || session.fixed {
            highlights.append(.init(markID: nil, range: range, color: color))
            selection = nil
        }
        #endif
        if let passage = speech.readingHighlight(for: session.speechID),
           passage.start.section == layout.chapter.spineIndex,
           passage.start.section == passage.end.section {
            highlights.append(.readingAloud(passage.start.offset..<passage.end.offset))
        }
        return (selection, highlights)
    }

    private func reportReadingViewport() {
        reportNarrationViewport()
        #if os(macOS)
        let observesViewport = acceptsArrows || bookmarkNavigatorIsOpen
        #else
        let observesViewport = acceptsArrows
        #endif
        guard observesViewport || session.readOnly, magnification == nil, !userScrolling, let layout = session.layout else { return }
        let address = pageAddress(in: layout, index: session.pageIndex)
        guard let frame = pageFrames[address] else { return }
        var visible = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
        if let mode = session.continuousWritingMode, !pageMode, !usesFixedPageViewport {
            visible = visible.intersection(layout.continuousFrame(onPage: address.page, mode: mode).platformRect)
        }
        let tableOffset = tableOffset(for: address, in: layout)
        session.showReadingViewport(visible, tableOffset: tableOffset, for: address.presentation)
    }

    private func reportNarrationViewport() {
        guard acceptsArrows, let layout = session.layout else { return }
        let presentation = session.presentation
        let mode: EBookWritingMode?
        let layouts: [EBookLayout]
        if session.fixed && (pageMode || session.continuousWritingMode == nil) {
            mode = nil
            layouts = session.fixedSpread.map { Array($0.layouts.values) } ?? [layout]
        } else if pageMode {
            mode = nil
            layouts = [layout] + [session.visibleContinuation?.layout].compactMap { $0 }
        } else {
            mode = session.continuousWritingMode ?? layout.writingMode
            layouts = session.continuousLayouts.isEmpty ? [layout] : session.continuousLayouts
        }
        let active = Dictionary(uniqueKeysWithValues: layouts.map { (ObjectIdentifier($0), $0) })
        let pages = pageFrames.compactMap { key, frame -> EBookSession.NarrationPage? in
            guard !key.tableContent, key.presentation == presentation, let page = active[key.layout],
                  page.pages.indices.contains(key.page) else { return nil }
            let viewport = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: surfaceSize)
            let content = mode.map { page.continuousFrame(onPage: key.page, mode: $0).platformRect }
                ?? (session.visibleContinuation?.layout === page ? session.visibleContinuation?.frame.platformRect : nil)
                ?? CGRect(origin: .zero, size: page.pages[key.page].size.platformSize)
            let visible = viewport.intersection(content)
            guard !visible.isEmpty else { return nil }
            return .init(layout: page, index: key.page)
        }
        session.showNarrationViewport(pages, for: presentation)
    }

    private func translateSelection() {
        guard acceptsArrows else { return }
        let text = session.translationSelectionText()
        guard !text.isEmpty else { return }
        translationText = text
        showingTranslation = true
    }

    @ViewBuilder
    private func highlightNotePreview(_ mark: ReaderTextMark?, width: CGFloat) -> some View {
        if let note = mark?.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(note)
                .font(.callout)
                .lineLimit(4)
                .frame(maxWidth: width, alignment: .leading)
                .padding([.horizontal, .top], 12)
                .accessibilityIdentifier("ReaderEPUBHighlightNotePreview")
        }
    }

    // Resolving the same localized resource on every popover refresh can
    // reload the string table while the Metal patch waits for the main actor.
    @MainActor private static var paletteNames: [AppInterfaceLanguage: [ReaderTextMark.Color: String]] = [:]

    private static func paletteName(_ color: ReaderTextMark.Color) -> String {
        let language = AppInterfaceLanguageSettings.shared.language
        if let name = paletteNames[language]?[color] { return name }
        let name = color.name
        paletteNames[language, default: [:]][color] = name
        return name
    }

    #if os(macOS)
    @ViewBuilder
    private var selectionActionsPopover: some View {
        if let anchor = selectionActionsAnchor {
            Color.clear
                .frame(width: anchor.rect.width, height: anchor.rect.height)
                .allowsHitTesting(false)
                .popover(isPresented: $showsSelectionActions,
                         arrowEdge: anchor.prefersAbove ? .bottom : .top) {
                    Group {
                        if highlightActionIDs.count > 1 && activeHighlightID == nil {
                            highlightActionsChooser
                        } else {
                            let mark = session.marks.first { $0.id == activeHighlightID }
                            VStack(alignment: .leading, spacing: 0) {
                                highlightNotePreview(mark, width: 360)
                                selectionActions(for: mark)
                            }
                        }
                    }
                    // Keep the action symbols legible over artwork and saturated highlights.
                    .presentationBackground(Color(nsColor: .windowBackgroundColor))
                    .onExitCommand { _ = cancelSelectionActions() }
                    .onDisappear {
                        guard let lookupAfterDismissal else { return }
                        self.lookupAfterDismissal = nil
                        Task { @MainActor in
                            await Task.yield()
                            lookupAfterDismissal()
                        }
                    }
                }
                .position(x: anchor.rect.midX, y: anchor.rect.midY)
        }
    }

    private var highlightActionsChooser: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(session.marks.filter { highlightActionIDs.contains($0.id) }) { mark in
                Button {
                    activeHighlightID = mark.id
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(Color(cgColor: mark.color.epubColor().systemColor)).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mark.location.quote ?? String(appLocalized: "Highlighted Text")).lineLimit(2)
                            if !mark.note.isEmpty { Text(mark.note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(Self.paletteName(mark.color)))
            }
        }
        .frame(idealWidth: 270, maxWidth: 300, alignment: .leading)
        .padding(12)
        .accessibilityIdentifier("ReaderEbookHighlightChooser")
    }

    private func selectionActions(for mark: ReaderTextMark?) -> some View {
        HStack(spacing: 9) {
            ReaderSelectionButtons(canMark: !session.readOnly, selectedColor: mark?.style == .underline ? nil : mark?.color,
                                   underlined: mark?.style == .underline, paletteName: Self.paletteName,
                                   apply: { color in
                if let mark {
                    if let color {
                        if color != mark.color || mark.style == .underline {
                            session.updateTextMark(mark.id, note: nil, color: color)
                        }
                    } else if mark.style != .underline {
                        session.updateTextMark(mark.id, note: nil, color: nil, style: .underline)
                    }
                    hideSelectionActions()
                } else {
                    highlightSelection(color ?? .yellow, style: color == nil ? .underline : nil)
                }
            }, copy: {
                if let mark { useHighlightText(mark, translating: false) }
                else { copySelection() }
            }, lookup: contextLookup.map { lookup in
                {
                    guard let selection = session.selectedLocation else { return }
                    let wordID = contextWordID
                    lookupAfterDismissal = {
                        defer { session.dismissMenuWord(wordID) }
                        guard session.acceptsPageArrows, session.selectedLocation == selection else { return }
                        lookup()
                    }
                    hideSelectionActions(keepingWord: true)
                }
            }, translate: {
                if let mark { useHighlightText(mark, translating: true) }
                else {
                    translateSelection()
                    hideSelectionActions()
                }
            })
            if !session.readOnly, let mark, let editHighlightNote {
                let title = mark.note.isEmpty ? String(appLocalized: "Add Note") : String(appLocalized: "Edit Note")
                Button(title, systemImage: "note.text") {
                    hideSelectionActions()
                    editHighlightNote(mark)
                }
            } else if !session.readOnly, mark == nil, let addSelectionToNote {
                Button("Add to Note", systemImage: "note.text") {
                    hideSelectionActions(keepingWord: true)
                    addSelectionToNote()
                }
            }
            Button("Read Selection", systemImage: "speaker.wave.2") {
                if let mark { Task { await session.readAloud(highlight: mark) } }
                else if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
                hideSelectionActions()
            }
            if !session.readOnly, let mark {
                Button("Delete Highlight", systemImage: "trash", role: .destructive) {
                    hideSelectionActions()
                    session.removeTextMark(mark)
                }
                .help("Delete Highlight")
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(12)
        .accessibilityIdentifier("ReaderEbookSelectionActions")
    }

    private func presentContextActions(isSelected: Bool, highlightIDs: [String], windowPoint: CGPoint,
                                       windowLine: CGRect?, lookup: (() -> Void)?) -> Bool {
        guard let anchor = contextAnchor.placement(at: windowPoint, line: windowLine) else {
            session.dismissMenuWord(session.menuWordID)
            return false
        }
        let hasSelection = isSelected && session.hasCompletedSelection
        let matches = hasSelection ? [] : session.marks.filter { highlightIDs.contains($0.id) }.map(\.id)
        if !hasSelection { session.dismissSelection() }
        guard hasSelection || !matches.isEmpty else {
            hideSelectionActions()
            return false
        }
        contextWordID = session.menuWordID
        contextLookup = hasSelection ? lookup : nil
        highlightActionIDs = matches
        activeHighlightID = matches.count == 1 ? matches.first : nil
        selectionActionsAnchor = anchor
        showsSelectionActions = true
        return true
    }

    private func beginMouseSelection(insideSelection: Bool) {
        session.deferBackgroundPagination()
        if !insideSelection, session.selection != nil || session.selectedLocation != nil {
            session.dismissSelection()
        }
        hideSelectionActions()
        lookupConsumedPress = false
    }

    private func hideSelectionActions(keepingWord: Bool = false) {
        if !keepingWord { session.dismissMenuWord(contextWordID) }
        contextWordID = nil
        showsSelectionActions = false
        selectionActionsAnchor = nil
        contextLookup = nil
        highlightActionIDs = []
        activeHighlightID = nil
    }

    private func cancelSelectionActions() -> Bool {
        guard showsSelectionActions else { return false }
        hideSelectionActions()
        return true
    }

    private func highlightSelection(_ color: ReaderTextMark.Color, style: ReaderTextMark.Style? = nil) {
        guard session.hasCompletedSelection else { return }
        session.addTextMark(color: color, style: style)
        hideSelectionActions()
        session.dismissSelection()
    }
    #endif

    private func useHighlightText(_ mark: ReaderTextMark, translating: Bool) {
        #if os(macOS)
        hideSelectionActions()
        #endif
        Task {
            guard let text = await session.highlightText(mark, translating: translating), !text.isEmpty, acceptsArrows,
                  session.acceptsPageArrows else { return }
            if translating {
                translationText = text
                showingTranslation = true
            } else {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #elseif os(iOS)
                UIPasteboard.general.string = text
                #endif
            }
        }
    }

    private func copySelection() {
        guard let location = session.selectedLocation, let selector = location.selector else { return }
        let wordID = session.menuWordID
        #if os(macOS)
        hideSelectionActions(keepingWord: true)
        #endif
        Task {
            defer { session.dismissMenuWord(wordID) }
            guard let text = await session.selectionText(selector), !text.isEmpty, !Task.isCancelled,
                  session.acceptsPageArrows, session.selectedLocation == location else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #elseif os(iOS)
            UIPasteboard.general.string = text
            #endif
            if wordID == nil { session.dismissSelection() }
        }
    }

    #if os(iOS)
    private var spineSelectionGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.42, maximumDistance: 12)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.selectionSpace)))
            .updating($gestureActive) { value, active, _ in
                if case .second(true, _) = value { active = true }
            }
            .onChanged { value in
                if grabbedHandle == nil, case .second(true, let drag?) = value {
                    updateDrag(from: drag.startLocation, to: drag.location, beginsAtWord: true)
                }
            }
            .onEnded { value in
                guard grabbedHandle == nil else { return }
                if trackingDrag, case .second(true, let drag?) = value {
                    updateDrag(from: drag.startLocation, to: drag.location, beginsAtWord: true)
                }
                finishDrag()
            }
    }

    private var padSelectionMenuTarget: CGRect? {
        guard session.hasCompletedSelection else { return nil }
        let viewport = CGRect(origin: .zero, size: surfaceSize)
        var layouts = session.continuousLayouts
        if let layout = session.layout { layouts.append(layout) }
        if let continuation = session.visibleContinuation { layouts.append(continuation.layout) }
        if let spread = session.fixedSpread { layouts.append(contentsOf: spread.layouts.values) }
        let frames = pageFrames.filter { !$0.key.tableContent && $0.value.intersects(viewport) }
            .sorted { ($0.value.minY, $0.value.minX) < ($1.value.minY, $1.value.minX) }
        for (address, frame) in frames {
            guard let layout = layouts.first(where: { ObjectIdentifier($0) == address.layout }),
                  layout.pages.indices.contains(address.page), let range = session.selectionRange(in: layout) else { continue }
            let page = layout.pages[address.page]
            let scale = frame.width / page.size.width
            let rects: [CGRect]
            if let table = page.table {
                let window = table.viewport(at: tableOffset(for: address, in: layout) ?? 0)
                rects = layout.tableSelectionRects(for: range, onPage: address.page).map(window.pageRect).filter { !$0.isEmpty }.map(\.platformRect)
            } else {
                rects = layout.selectionRects(for: range, onPage: address.page).map(\.platformRect)
            }
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: frame.minX, ty: frame.minY)
            let visible = rects.reduce(CGRect.null) { bounds, rect in
                let rect = rect.applying(transform).intersection(viewport)
                return rect.isEmpty ? bounds : bounds.union(rect)
            }
            if !visible.isEmpty { return visible }
        }
        return nil
    }

    private func savePadPencilHighlight() {
        guard savingPadPencilHighlight, !session.draggingSpineSelection else { return }
        savingPadPencilHighlight = false
        defer { padPencilColor = nil }
        guard acceptsArrows, session.hasCompletedSelection else { return }
        session.addTextMark(color: padPencilColor ?? session.lastHighlightColor)
        session.dismissSelection()
    }

    private func beginPadSelectionPreview(fromPencil: Bool) {
        holdingPadSelection = true
        if fromPencil, !session.readOnly {
            if padPencilColor == nil { padPencilColor = session.lastHighlightColor }
        } else {
            padPencilColor = nil
        }
    }

    private func anchorPadTranslation() {
        let rect: CGRect?
        if case .highlight(let target)? = padMenuTarget { rect = padHighlightAnchor(target) }
        else { rect = padSelectionMenuTarget }
        guard let rect, surfaceSize.width > 0, surfaceSize.height > 0 else { return }
        translationAnchor = UnitPoint(x: rect.midX / surfaceSize.width, y: rect.maxY / surfaceSize.height)
    }

    @ViewBuilder
    private var padDictionaryFallbackPopover: some View {
        if let dictionary = padDictionaryFallback {
            let rect = dictionary.anchor
            let arrow: Edge = rect.midX < surfaceSize.width / 2 ? .leading : .trailing
            Color.clear
                .frame(width: rect.width, height: rect.height)
                .allowsHitTesting(false)
                .popover(item: $padDictionaryFallback, arrowEdge: arrow) { item in
                    ReaderDictionaryView(term: item.term, theme: readingTheme)
                        .frame(width: min(360, max(1, surfaceSize.width - 32)),
                               height: min(420, max(1, surfaceSize.height - 32)))
                        .presentationCompactAdaptation(.popover)
                        .preferredColorScheme(readingTheme == .dark ? .dark : .light)
                }
                .position(x: rect.midX, y: rect.midY)
        }
    }

    private struct PadMenuAction {
        let title: LocalizedStringKey
        let icon: String
        var role: ButtonRole?
        let perform: () -> Void
    }

    private func showPadMenu(_ target: PadMenuTarget) {
        padHighlightMarkID = nil
        padMenuPage = .compact
        padMenuTarget = target
    }

    private var padAnnotationMenu: some View {
        GeometryReader { geometry in
            if acceptsArrows, let target = padMenuTarget {
                switch target {
                case .selection:
                    if let anchor = padSelectionMenuTarget {
                        anchoredPadMenu(at: anchor, viewport: geometry.size, mark: nil)
                    }
                case .highlight(let highlight):
                    let marks = session.marks.filter { highlight.hit.ids.contains($0.id) }.sorted { $0.createdAt > $1.createdAt }
                    if !marks.isEmpty, let anchor = padHighlightAnchor(highlight) {
                        let mark = marks.first(where: { $0.id == padHighlightMarkID }) ?? (marks.count == 1 ? marks.first : nil)
                        anchoredPadMenu(at: anchor, viewport: geometry.size, mark: mark, choices: mark == nil ? marks : [])
                    }
                }
            }
        }
    }

    private func padHighlightAnchor(_ highlight: PadHighlight) -> CGRect? {
        guard let frame = pageFrames[highlight.address] else { return nil }
        let page = highlight.layout.pages[highlight.address.page]
        let scale = frame.width / page.size.width
        var rect = highlight.hit.rect
        if let table = page.table {
            let window = table.viewport(at: tableOffset(for: highlight.address, in: highlight.layout) ?? 0)
            rect = window.pageRect(rect.bookRect).platformRect
            guard !rect.isEmpty else { return nil }
        }
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: frame.minX, ty: frame.minY)
        let visible = rect.applying(transform).intersection(CGRect(origin: .zero, size: surfaceSize))
        return visible.isEmpty ? nil : visible
    }

    private func anchoredPadMenu(at anchor: CGRect, viewport: CGSize, mark: ReaderTextMark?,
                                 choices: [ReaderTextMark] = []) -> some View {
        let inset: CGFloat = 8
        let theme = readingTheme
        let paper = Color(cgColor: EBookTypography.background(theme).systemColor)
        let ink = Color(cgColor: EBookTypography.foreground(theme).systemColor)
        let shape = RoundedRectangle(cornerRadius: padMenuPage == .expanded ? 18 : 24)
        let halfWidth = min(padMenuSize.width / 2, max(0, viewport.width / 2 - inset))
        let halfHeight = min(padMenuSize.height / 2, max(0, viewport.height / 2 - inset))
        let below = anchor.maxY + inset + halfHeight
        let preferredY = below + halfHeight <= viewport.height - inset ? below : anchor.minY - inset - halfHeight
        let x = min(max(anchor.midX, halfWidth + inset), viewport.width - halfWidth - inset)
        let y = min(max(preferredY, halfHeight + inset), viewport.height - halfHeight - inset)
        return padMenuContent(mark: mark, choices: choices, viewport: viewport)
            .padding(4)
            .background(paper, in: shape)
            .overlay {
                shape.strokeBorder(ink.opacity(0.15))
                    .allowsHitTesting(false)
            }
            .environment(\.colorScheme, theme == .dark ? .dark : .light)
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { padMenuSize = $0 }
            .position(x: x, y: y)
            .accessibilityIdentifier("ReaderEPUBAnnotationMenu")
    }

    @ViewBuilder
    private func padMenuContent(mark: ReaderTextMark?, choices: [ReaderTextMark], viewport: CGSize) -> some View {
        if !choices.isEmpty {
            Menu {
                ForEach(choices) { choice in
                    Button(choice.location.quote ?? String(appLocalized: "Highlighted Text")) { padHighlightMarkID = choice.id }
                }
            } label: {
                Label("Highlights", systemImage: "highlighter").padding(.horizontal, 14).frame(minHeight: 44)
            }
        } else {
            switch padMenuPage {
            case .compact:
                let items = padPrimaryActions(mark) + [.init(title: "More", icon: "chevron.right") { padMenuPage = .expanded }]
                VStack(alignment: .leading, spacing: 0) {
                    highlightNotePreview(mark, width: min(340, max(1, viewport.width - 48)))
                    ViewThatFits(in: .horizontal) {
                        padMenuRow(items, showsLabels: true)
                        padMenuRow(items, showsLabels: false)
                    }
                }
            case .palette:
                padPalette(mark)
            case .expanded:
                let actions = padPrimaryActions(mark) + padExtraActions(mark)
                ScrollView {
                    padExpandedMenu(actions)
                }
                .frame(width: min(216, max(1, viewport.width - 24)),
                       height: min(CGFloat(actions.count) * padExpandedMenuRowHeight, max(1, viewport.height - 24)))
            }
        }
    }

    private func padMenuRow(_ actions: [PadMenuAction], showsLabels: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                if index > 0 { Divider().frame(height: 24) }
                Button(role: action.role, action: action.perform) {
                    Group {
                        if showsLabels && action.icon != "chevron.right" { Text(action.title) }
                        else { Image(systemName: action.icon) }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, showsLabels ? 10 : 6)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(action.title))
                .foregroundStyle(action.role == .destructive ? Color.red : Color.primary)
            }
        }
        .buttonStyle(.plain)
        .font(.callout)
        .fixedSize()
    }

    private func padExpandedMenu(_ actions: [PadMenuAction]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(role: action.role, action: action.perform) {
                    Label(action.title, systemImage: action.icon)
                        .frame(maxWidth: .infinity, minHeight: padExpandedMenuRowHeight, alignment: .leading)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(action.role == .destructive ? Color.red : Color.primary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ReaderEPUBExpandedAnnotationMenu")
    }

    // One unpublished candidate per surface. A press never edits the model.
    @MainActor private final class PalettePatch {
        var confirmed = false
        var task: Task<Void, Never>?
        var ready: (base: EBookMetalFrame, previous: DisplayRequest, request: DisplayRequest, output: PublishedPage)?
        func clear() {
            confirmed = false
            task?.cancel()
            task = nil
            ready = nil
        }
    }

    @State private var palettePatch = PalettePatch()

    private func preparePadColor(_ color: ReaderTextMark.Color, for mark: ReaderTextMark?) {
        palettePatch.clear()
        guard let mark, mark.color != color || mark.style == .underline,
              var request = published?.request, request.mode == .paged else { return }
        for i in request.sheets.indices {
            request.sheets[i].highlights = request.sheets[i].highlights.map { old in
                guard old.markID == mark.id else { return old }
                return .init(markID: old.markID, range: old.range, color: color,
                             style: old.style == .underline ? .highlight : old.style)
            }
        }
        palettePatch.task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            _ = try? await repaintMarks(request, preparing: true)
        }
    }

    private struct PadColorButton: ButtonStyle {
        let prepare: @MainActor () -> Void
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .opacity(configuration.isPressed ? 0.7 : 1)
                .onChange(of: configuration.isPressed) { _, down in
                    if down { prepare() }
                }
        }
    }

    private func padPalette(_ mark: ReaderTextMark?) -> some View {
        HStack(spacing: 3) {
            ForEach(ReaderTextMark.Color.allCases) { color in
                let selected = mark?.style != .underline && mark?.color == color
                Button {
                    applyPadMarkup(to: mark, color: color)
                } label: {
                    Circle()
                        .fill(Color(cgColor: color.epubColor().systemColor))
                        .frame(width: 22, height: 22)
                        .overlay {
                            if selected { Image(systemName: "checkmark").font(.caption2.weight(.semibold)).foregroundStyle(.black) }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PadColorButton { preparePadColor(color, for: mark) })
                .accessibilityLabel(Text(Self.paletteName(color)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Divider().frame(height: 24)
            Button {
                applyPadMarkup(to: mark, color: nil)
            } label: {
                Image(systemName: "underline")
                    .foregroundStyle(mark?.style == .underline ? Color.accentColor : Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Underline")
            .accessibilityAddTraits(mark?.style == .underline ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("ReaderEPUBAnnotationPalette")
        .onDisappear { if !palettePatch.confirmed { palettePatch.clear() } }
    }

    private func applyPadMarkup(to mark: ReaderTextMark?, color: ReaderTextMark.Color?) {
        if let ready = palettePatch.ready, let mark, let color,
           ready.previous == published?.request, ready.base === published?.raster,
           ready.request.sheets.contains(where: { $0.highlights.contains { $0.markID == mark.id && $0.color == color } }) {
            // Keep the result until the confirmed display request consumes it.
            palettePatch.confirmed = true
        }
        padMenuTarget = nil
        if let mark {
            if let color {
                session.updateTextMark(mark.id, note: nil, color: color)
            } else if mark.style != .underline {
                session.updateTextMark(mark.id, note: nil, color: nil, style: .underline)
            }
        } else {
            session.addTextMark(color: color ?? session.lastHighlightColor, style: color == nil ? .underline : nil)
            session.dismissSelection()
        }
    }

    private func padPrimaryActions(_ mark: ReaderTextMark?) -> [PadMenuAction] {
        var actions: [PadMenuAction] = []
        if !session.readOnly {
            actions.append(.init(title: "Highlight", icon: "highlighter") { padMenuPage = .palette })
            if let editHighlightNote, let note = mark ?? session.draftTextMark(color: session.lastHighlightColor) {
                actions.append(.init(title: note.note.isEmpty ? "Add Note" : "Edit Note", icon: "note.text") {
                    padMenuTarget = nil
                    editHighlightNote(note)
                })
            }
            if let mark {
                actions.append(.init(title: "Remove", icon: "minus.circle", role: .destructive) {
                    padMenuTarget = nil
                    session.removeTextMark(mark)
                })
            }
        }
        if mark == nil, let word = session.selectedDictionaryWord ?? ReaderWordSelection.dictionaryTerm(session.translationSelectionText()),
           let anchor = padSelectionMenuTarget {
            actions.append(.init(title: "Look Up", icon: "book") {
                padMenuTarget = nil
                padDictionary = .init(term: word, anchor: anchor)
            })
            return actions
        }
        actions.append(.init(title: "Translate", icon: "translate") {
            anchorPadTranslation()
            padMenuTarget = nil
            if let mark { useHighlightText(mark, translating: true) }
            else { translateSelection() }
        })
        return actions
    }

    private func padExtraActions(_ mark: ReaderTextMark?) -> [PadMenuAction] {
        var actions: [PadMenuAction] = []
        if let searchHighlight {
            actions.append(.init(title: "Search", icon: "magnifyingglass") {
                padMenuTarget = nil
                withPadAnnotationText(mark) { searchHighlight($0) }
            })
        }
        actions.append(.init(title: "Copy", icon: "document.on.document") {
            padMenuTarget = nil
            if let mark { useHighlightText(mark, translating: false) }
            else { copySelection() }
        })
        actions.append(.init(title: "Share", icon: "square.and.arrow.up") {
            padMenuTarget = nil
            withPadAnnotationText(mark) { text in
                padHighlightShare = EBookHighlightShare(text: text) { padHighlightShare = nil }
            }
        })
        if mark == nil, let selector = session.selectedLocation?.selector {
            actions.append(.init(title: "Read Selection", icon: "speaker.wave.2") {
                padMenuTarget = nil
                session.readAloud(selection: selector)
            })
            if !session.readOnly, let addSelectionToNote {
                actions.append(.init(title: "Add to Note", icon: "note.text") {
                    padMenuTarget = nil
                    addSelectionToNote()
                })
            }
        }
        return actions
    }

    private func withPadAnnotationText(_ mark: ReaderTextMark?, action: @escaping (String) -> Void) {
        let selector = session.selectedLocation?.selector
        Task {
            let text: String?
            if let mark { text = await session.highlightText(mark, translating: false) }
            else if let selector { text = await session.selectionText(selector) }
            else { return }
            guard let text, !text.isEmpty, !Task.isCancelled, session.acceptsPageArrows else { return }
            action(text)
        }
    }

    private var selectionHandles: some View {
        GeometryReader { geometry in
            let viewport = CGRect(origin: .zero, size: geometry.size)
            ForEach(EBookSpineSelection.Edge.allCases, id: \.self) { identity in
                let edge = displayedEdge(for: identity)
                let caret = visibleCaret(for: edge, in: viewport)
                let active = grabbedHandle == identity
                if caret != nil || active {
                    EBookSelectionHandle(caret: caret)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.selectionSpace))
                            .updating($handleGestureActive) { _, active, _ in active = true }
                            .onChanged { drag in moveHandle(identity, caret: caret, drag: drag) }
                            .onEnded { drag in
                                guard grabbedHandle == identity else { return }
                                moveHandle(identity, caret: caret, drag: drag)
                                releaseHandle()
                            })
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(edge == .start ? Text("Selection Start") : Text("Selection End"))
                        .accessibilityAdjustableAction { direction in
                            guard let section = session.selectionBounds?[edge].section, let layout = visibleLayout(for: section) else { return }
                            switch direction {
                            case .increment: session.adjustSelectionByCharacter(edge, forward: true, on: layout)
                            case .decrement: session.adjustSelectionByCharacter(edge, forward: false, on: layout)
                            @unknown default: break
                            }
                        }
                        .accessibilityHidden(grabbedHandle != nil)
                        .allowsHitTesting(active || grabbedHandle == nil)
                        .position(caret?.knob.platformPoint ?? .zero)
                }
            }
        }
        .allowsHitTesting(acceptsArrows && session.supportsSpineSelection && padPencilColor == nil)
    }

    private func displayedEdge(for identity: EBookSpineSelection.Edge) -> EBookSpineSelection.Edge {
        guard let grabbedHandle, let moving = session.movingSelectionEdge else { return identity }
        return identity == grabbedHandle ? moving : moving.opposite
    }

    private func visibleCaret(for edge: EBookSpineSelection.Edge, in viewport: CGRect) -> EBookLayout.SelectionCaret? {
        guard acceptsArrows, padPencilColor == nil, session.supportsSpineSelection, let point = session.selectionBounds?[edge],
              let layout = visibleLayout(for: point.section) else { return nil }
        let identity = ObjectIdentifier(layout)
        for (key, rect) in pageFrames where key.layout == identity && rect.intersects(viewport) {
            if let caret = layout.selectionCaret(at: point.offset, edge: edge, onPage: key.page)?.translated(by: rect.origin.bookPoint),
               viewport.contains(caret.knob.platformPoint) { return caret }
        }
        return nil
    }

    private func moveHandle(_ identity: EBookSpineSelection.Edge, caret: EBookLayout.SelectionCaret?, drag: DragGesture.Value) {
        if grabbedHandle == nil {
            guard let section = session.selectionBounds?[identity].section, let layout = visibleLayout(for: section), let caret, !trackingDrag,
                  session.beginSelectionAdjustment(identity, on: layout) else { return }
            grabbedHandle = identity
            if usesPadTextSelection { padMenuTarget = nil }
            trackingDrag = true
            handleDragOffset = CGSize(width: caret.bar.midX - drag.startLocation.x, height: caret.bar.midY - drag.startLocation.y)
        }
        guard grabbedHandle == identity, hypot(drag.translation.width, drag.translation.height) >= 2 else { return }
        let point = CGPoint(x: drag.location.x + handleDragOffset.width, y: drag.location.y + handleDragOffset.height)
        let edge = drag.location
        selectionClock.submit { updateFocus(at: point, edgePosition: edge) }
    }

    private func releaseHandle(cancelled: Bool = false) {
        grabbedHandle = nil
        handleDragOffset = .zero
        finishDrag(cancelled: cancelled)
        if usesPadTextSelection { showPadMenu(.selection) }
    }
    #endif

    private func pagePoint(at position: CGPoint, in layout: EBookLayout) -> (index: Int, point: CGPoint)? {
        let identity = ObjectIdentifier(layout)
        guard let (key, frame) = pageFrames.first(where: { key, frame in
            guard !key.tableContent, key.layout == identity, key.presentation == session.presentation,
                  layout.pages.indices.contains(key.page), frame.contains(position) else { return false }
            // A cropped table's uncropped page can overlap the next page.
            guard let mode = session.continuousWritingMode else { return true }
            return layout.continuousFrame(onPage: key.page, mode: mode)
                .offsetBy(dx: frame.minX, dy: frame.minY).contains(position.bookPoint)
        }) else { return nil }
        return (key.page, CGPoint(x: position.x - frame.minX, y: position.y - frame.minY))
    }

    private func selectionPage(at position: CGPoint) -> (layout: EBookLayout, index: Int, point: CGPoint)? {
        let continuation = session.visibleContinuation
        func selectionPoint(_ point: CGPoint, in layout: EBookLayout, index: Int) -> CGPoint? {
            guard let table = layout.pages[index].table else { return point }
            let continuousTable = session.continuousWritingMode == .horizontal && layout.writingMode == .horizontal
            guard continuation?.isChapterOpening == true || continuousTable else { return nil }
            let offset = tableOffset(for: pageAddress(in: layout, index: index), in: layout) ?? 0
            return table.viewport(at: offset).contentPoint(point.bookPoint)?.platformPoint
        }
        if let continuation, let hit = pagePoint(at: position, in: continuation.layout),
           continuation.frame.contains(hit.point.bookPoint) {
            return selectionPoint(hit.point, in: continuation.layout, index: hit.index).map {
                (continuation.layout, hit.index, $0)
            }
        }
        let layouts = session.continuousWritingMode == nil ? [session.layout].compactMap { $0 } : session.continuousLayouts
        for layout in layouts where !layout.chapter.isFixedPage {
            if let hit = pagePoint(at: position, in: layout),
               let point = selectionPoint(hit.point, in: layout, index: hit.index) {
                return (layout, hit.index, point)
            }
        }
        return nil
    }

    private func visibleLayout(for section: Int) -> EBookLayout? {
        if session.layout?.chapter.spineIndex == section { return session.layout }
        let continuation = session.visibleContinuation?.layout
        return continuation?.chapter.spineIndex == section ? continuation : nil
    }

    // selectionPage already maps table points into the scrolled fragment.
    private func selectionHit(_ target: (layout: EBookLayout, index: Int, point: CGPoint)) -> EBookLayout.Hit? {
        if target.layout.pages[target.index].table != nil {
            return target.layout.tableHit(at: target.point.bookPoint, onPage: target.index)
        }
        return target.layout.hit(at: target.point.bookPoint, onPage: target.index)
    }

    private func updateDrag(from origin: CGPoint, to current: CGPoint, beginsAtWord: Bool) {
        if !trackingDrag {
            guard let start = selectionPage(at: origin) else { return }
            if beginsAtWord {
                beginWordSelection(at: start.point, index: start.index, in: start.layout)
            } else if let hit = selectionHit(start) {
                session.interactWithContinuousPage(start.layout, index: start.index)
                session.beginSpineSelection(hit.logicalOffset..<hit.logicalOffset, on: start.layout)
                trackingDrag = session.draggingSpineSelection
            }
        }
        guard trackingDrag else { return }
        selectionClock.submit { updateFocus(at: current, edgePosition: current) }
    }

    private func beginWordSelection(at point: CGPoint, index: Int, in layout: EBookLayout) {
        guard acceptsArrows, !trackingDrag else { return }
        session.interactWithContinuousPage(layout, index: index)
        guard session.layout === layout || session.visibleContinuation?.layout === layout else { return }
        let page = EBookPageView(layout: layout, index: index)
        let character = page.sourceCharacter(at: point)
        let pressedOffset = character?.lowerBound
        #if os(iOS)
        if !usesPadTextSelection, let pressedOffset, session.retainSelectionForContext(at: pressedOffset, on: layout) { return }
        #endif
        guard let word = page.word(at: point, character: character) else { return }
        session.beginSpineSelection(word, on: layout, pressedOffset: pressedOffset)
        trackingDrag = session.draggingSpineSelection
    }

    private func updateFocus(at position: CGPoint, edgePosition: CGPoint) {
        guard let layout = session.layout else { return }
        if let position = selectionPage(at: position),
           let hit = selectionHit(position) {
            session.interactWithContinuousPage(position.layout, index: position.index)
            session.extendSpineSelection(to: hit.logicalOffset, on: position.layout)
        }
        let mode = session.continuousWritingMode ?? layout.writingMode
        let horizontal = pageMode || mode != .horizontal
        let reversed = horizontal && (pageMode ? session.progress?.rightToLeft == true : mode == .verticalRightToLeft)
        let coordinate = horizontal ? edgePosition.x : edgePosition.y
        let extent = horizontal ? surfaceSize.width : surfaceSize.height
        let advance: Bool? = coordinate < 24 ? reversed : coordinate > extent - 24 ? !reversed : nil
        trackEdge(advance)
    }

    private func trackEdge(_ advance: Bool?) {
        guard edgeDirection != advance else { return }
        edgeTask?.cancel()
        edgeDirection = advance
        guard let advance else { return }
        edgeTask = Task { @MainActor in
            while trackingDrag, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(420)) }
                catch { return }
                session.turnDuringSelection(advance: advance)
            }
        }
    }

    private func finishDrag(cancelled: Bool = false) {
        selectionClock.finish(cancelled: cancelled)
        trackEdge(nil)
        guard trackingDrag else {
            if cancelled { session.cancelSpineSelection() }
            return
        }
        trackingDrag = false
        if cancelled { session.cancelSpineSelection() }
        else { session.finishSpineSelection() }
    }

    private var currentTableScrolls: Bool {
        guard let layout = session.layout, layout.pages.indices.contains(session.pageIndex) else { return false }
        return layout.pages[session.pageIndex].table?.needsHorizontalScroll == true
    }

    private struct ContinuousPage: Identifiable {
        let layout: EBookLayout
        let id: EBookContinuousPageID
    }

    private struct ContinuousRestore {
        let presentation: UUID
        let page: EBookContinuousPageID
        let leadingOffset: CGFloat
    }

    private struct ContinuousGeometry: Equatable {
        let offset: CGFloat
        let scrollExtent: CGFloat
        let viewportExtent: CGFloat
        let atEnd: Bool
    }

    private func continuous(_ layout: EBookLayout) -> some View {
        let mode = session.continuousWritingMode ?? layout.writingMode
        let horizontal = mode != .horizontal
        let rightToLeft = mode == .verticalRightToLeft
        let chapters = session.continuousLayouts.isEmpty ? [layout] : session.continuousLayouts
        let pages = chapters.flatMap { chapter in
            chapter.pages.indices.map { index in
                ContinuousPage(layout: chapter, id: .init(section: chapter.chapter.spineIndex, page: index))
            }
        }
        let edge: UnitPoint = horizontal ? .leading : .top
        let mountedSections = chapters.map { $0.chapter.spineIndex }
        return ScrollView(horizontal ? .horizontal : .vertical) {
            if horizontal {
                LazyHStack(spacing: 0) {
                    ForEach(pages) { item in
                        continuousPage(item, mode: mode).environment(\.layoutDirection, .leftToRight)
                    }
                }
                .scrollTargetLayout()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(pages) { item in continuousPage(item, mode: mode) }
                }
                .scrollTargetLayout()
            }
        }
        #if os(iOS)
        .scrollDisabled(holdsViewportForPadSelection)
        #endif
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        .scrollPosition($scroll, anchor: edge)
        .onScrollGeometryChange(for: ContinuousGeometry.self) { geometry in
            if horizontal {
                // SwiftUI geometry uses logical coordinates for both layout directions.
                return ContinuousGeometry(offset: geometry.visibleRect.minX,
                                          scrollExtent: geometry.contentSize.width, viewportExtent: geometry.containerSize.width,
                                          atEnd: geometry.visibleRect.maxX >= geometry.contentSize.width - 1)
            }
            return ContinuousGeometry(offset: geometry.visibleRect.minY,
                                      scrollExtent: geometry.contentSize.height, viewportExtent: geometry.containerSize.height,
                                      atEnd: geometry.visibleRect.maxY >= geometry.contentSize.height - 1)
        } action: { old, value in
            continuousGeometry = value
            let wasScrolling = userScrolling
            // A Mac wheel or scrollbar can move the viewport without a trackpad scroll phase.
            if canRecordContinuousScroll, scroll.isPositionedByUser,
               old.offset != value.offset, continuousScrollPhase == .idle {
                beginContinuousScroll()
                scrollSettling?.cancel()
                scrollSettling = Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(160)) }
                    catch { return }
                    finishContinuousScroll()
                }
            } else {
                adjustContinuousRestoreWhenSettled()
            }
            if userScrolling, !wasScrolling || old.atEnd != value.atEnd { updateContinuousViewport(recording: true) }
        }
        .onChange(of: session.presentation, initial: true) { _, _ in
            scrollSettling?.cancel()
            adjustingContinuousRestore?.cancel()
            continuousRestore = nil
            userScrolling = false
            session.setContinuousScrollActive(false)
            guard let current = session.layout else { return }
            let page = EBookContinuousPageID(section: current.chapter.spineIndex, page: session.pageIndex)
            let leading: CGFloat?
            if current.chapter.isFixedPage, let point = session.fixedPagePoint {
                let center = (horizontal ? surfaceSize.width : surfaceSize.height) / 2
                leading = current.continuousLeadingOffset(forFixedPoint: point, onPage: page.page, mode: mode).map { $0 - center }
            } else if let rubyMatch = session.rubySearchMatch {
                leading = current.continuousLeadingOffset(forRubyMatch: rubyMatch, onPage: page.page, mode: mode).map { CGFloat($0) }
            } else {
                leading = session.readingOffset.flatMap {
                    current.continuousLeadingOffset(forLogicalOffset: $0, onPage: page.page, mode: mode).map { CGFloat($0) }
                }
            }
            if let leading {
                continuousRestore = ContinuousRestore(presentation: session.presentation, page: page, leadingOffset: leading)
            }
            scroll.scrollTo(id: page, anchor: edge)
            adjustContinuousRestoreWhenSettled()
        }
        .onChange(of: mountedSections) { _, _ in
            guard let restore = continuousRestore, restore.presentation == session.presentation else { return }
            guard let current = session.layout else { return }
            let key = pageAddress(in: current, index: restore.page.page)
            if pageFrames[key] == nil { scroll.scrollTo(id: restore.page, anchor: edge) }
            adjustContinuousRestoreWhenSettled()
        }
        .onScrollPhaseChange { _, phase in
            continuousScrollPhase = phase
            if phase == .interacting || phase == .decelerating {
                scrollSettling?.cancel()
                beginContinuousScroll()
            }
            if phase == .idle { finishContinuousScroll() }
        }
        .onDisappear {
            suspendContinuousScroll(recording: false)
            adjustingContinuousRestore?.cancel()
            continuousGeometry = nil
            continuousRestore = nil
        }
    }

    private func adjustContinuousRestoreWhenSettled() {
        guard continuousRestore != nil else { return }
        adjustingContinuousRestore?.cancel()
        adjustingContinuousRestore = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(65)) }
            catch { return }
            adjustContinuousRestore()
        }
    }

    private func adjustContinuousRestore() {
        guard let restore = continuousRestore, restore.presentation == session.presentation,
              let layout = session.layout, layout.chapter.spineIndex == restore.page.section,
              let mode = session.continuousWritingMode, let geometry = continuousGeometry,
              let page = pageFrames[pageAddress(in: layout, index: restore.page.page)] else { return }
        // The lazy stack may estimate the positions of pages it has not measured yet.
        let frame = layout.continuousFrame(onPage: restore.page.page, mode: mode).offsetBy(dx: page.minX, dy: page.minY).platformRect
        let pageLeading: CGFloat
        switch mode {
        case .horizontal: pageLeading = frame.minY
        case .verticalLeftToRight: pageLeading = frame.minX
        case .verticalRightToLeft: pageLeading = geometry.viewportExtent - frame.maxX
        }
        let maximum = max(0, geometry.scrollExtent - geometry.viewportExtent)
        let offset = min(maximum, max(0, geometry.offset + pageLeading + restore.leadingOffset))
        guard abs(geometry.offset - offset) > 1 else { return }
        if mode == .horizontal { scroll.scrollTo(y: offset) }
        else { scroll.scrollTo(x: offset) }
    }

    private var canRecordContinuousScroll: Bool {
        guard acceptsArrows, scenePhase == .active else { return false }
        #if os(macOS)
        return NSApp.isActive
        #else
        return true
        #endif
    }

    private func beginContinuousScroll() {
        guard canRecordContinuousScroll, !userScrolling else { return }
        adjustingContinuousRestore?.cancel()
        continuousRestore = nil
        session.cancelPositionRestoration()
        userScrolling = true
        session.setContinuousScrollActive(true)
    }

    private func finishContinuousScroll(whileSuspending: Bool = false) {
        guard userScrolling else { return }
        userScrolling = false
        updateContinuousViewport(recording: true, whileSuspending: whileSuspending)
        session.setContinuousScrollActive(false)
    }

    private func suspendContinuousScroll(recording: Bool) {
        scrollSettling?.cancel()
        continuousScrollPhase = .idle
        if recording {
            finishContinuousScroll(whileSuspending: true)
        } else {
            userScrolling = false
            session.setContinuousScrollActive(false)
        }
    }

    private func continuousPage(_ item: ContinuousPage, mode: EBookWritingMode) -> some View {
        page(item.layout, index: item.id.page, crop: item.layout.continuousFrame(onPage: item.id.page, mode: mode).platformRect)
    }

    private func updateContinuousViewport(recording: Bool, whileSuspending: Bool = false) {
        guard let mode = session.continuousWritingMode else { return }
        let viewport = CGRect(origin: .zero, size: surfaceSize)
        let layouts = Dictionary(uniqueKeysWithValues: session.continuousLayouts.map { (ObjectIdentifier($0), $0) })
        typealias Exposure = (page: ContinuousPage, local: CGRect, tableOffset: CGFloat?)
        let visible = pageFrames.compactMap { key, rect -> Exposure? in
            guard !key.tableContent, key.presentation == session.presentation,
                  let layout = layouts[key.layout], layout.pages.indices.contains(key.page) else { return nil }
            let frame = layout.continuousFrame(onPage: key.page, mode: mode).offsetBy(dx: rect.minX, dy: rect.minY).platformRect
            let exposure = frame.intersection(viewport)
            guard exposure.width > 1, exposure.height > 1 else { return nil }
            let page = ContinuousPage(layout: layout, id: .init(section: layout.chapter.spineIndex, page: key.page))
            return (page, exposure.offsetBy(dx: -rect.minX, dy: -rect.minY), tableOffset(for: key, in: layout))
        }

        // Short chapters can share a viewport before the scroll view has any scrollable distance.
        session.setContinuousVisibleSections(Set(visible.map { $0.page.id.section }))
        guard recording, canRecordContinuousScroll || (whileSuspending && acceptsArrows) else { return }
        let atEnd = continuousGeometry?.atEnd == true
        let ordered = visible.sorted {
            let left = $0.page.id
            let right = $1.page.id
            return (left.section, left.page) < (right.section, right.page)
        }
        func anchor(in item: Exposure) -> (offset: Int?, point: ReaderPagePoint?) {
            let layout = item.page.layout
            if layout.chapter.isFixedPage {
                return (nil, layout.visibleFixedPoint(onPage: item.page.id.page, in: item.local.bookRect))
            }
            return (layout.continuousAnchorOffset(onPage: item.page.id.page, in: item.local.bookRect,
                                                  tableOffset: item.tableOffset.map { Double($0) }), nil)
        }
        if atEnd, let last = ordered.last, last.page.id == session.continuousLastPage {
            let position = anchor(in: last)
            session.pageScrolled(to: last.page.id, visibleOffset: position.offset, visibleFixedPoint: position.point,
                                 reachedScrollEnd: true)
            return
        }
        // Prefer the first visible content in reading order, skipping any exposed page margins.
        for item in ordered {
            let position = anchor(in: item)
            if position.offset != nil || position.point != nil {
                session.pageScrolled(to: item.page.id, visibleOffset: position.offset, visibleFixedPoint: position.point,
                                     reachedScrollEnd: false)
                return
            }
        }
        if !whileSuspending, let id = ordered.first?.page.id ?? scroll.viewID(type: EBookContinuousPageID.self) {
            session.pageScrolled(to: id, visibleOffset: nil, reachedScrollEnd: false)
        }
    }

    private struct PagePlacement {
        let layout: EBookLayout
        let index: Int
        let center: CGPoint
        var clip: CGRect?

        var section: Int { layout.chapter.spineIndex }
    }

    private static func pagePlacements(_ layout: EBookLayout, spread: EBookFixedSpread?, index: Int)
        -> (canvas: CGSize, pages: [PagePlacement]) {
        if let spread {
            let pages = spread.geometry.slots.compactMap { slot in
                spread.layouts[slot.section].map {
                    PagePlacement(layout: $0, index: 0, center: CGPoint(x: slot.rect.midX, y: slot.rect.midY))
                }
            }
            return (spread.geometry.canvas, pages)
        }
        let page = layout.pages[index]
        let size = page.size.platformSize
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var pages = [PagePlacement(layout: layout, index: index, center: center)]
        if let continuation = page.continuation {
            pages.append(PagePlacement(layout: continuation.layout, index: 0, center: center, clip: continuation.frame.platformRect))
        }
        return (size, pages)
    }

    private func canStartPageTurn(_ right: Bool) -> Bool {
        guard acceptsArrows, session.selectedLocation == nil, !session.draggingSpineSelection else { return false }
        return right != (session.progress?.rightToLeft == true) ? session.canGoToNextPage : session.canGoToPreviousPage
    }

    private func transitionScene(viewport: CGSize) -> ReaderMetalTurnScene? {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad, session.curlsPages, !reduceMotion else { return nil }
        #endif
        guard acceptsArrows, let layout = session.layout,
              viewport.width > 0, viewport.height > 0, layout.pages.indices.contains(session.pageIndex),
              pageMode || usesFixedPageViewport else { return nil }
        if layout.pages[session.pageIndex].table?.needsScroll == true
            || session.visibleContinuation?.layout.pages.first?.table?.needsScroll == true { return nil }
        let offset = session.isReadingPanels ? session.fixedPanOffset() : nil
        return transitionScene(layout, spread: session.fixedSpread, index: session.pageIndex, viewport: viewport,
                               identity: session.presentation, requireWholePage: offset == nil, viewportOffset: offset)
    }

    private func transitionDestination(right: Bool, viewport: CGSize) async -> ReaderPageTurnDestination? {
        guard let preview = try? await session.previewPageTurn(right: right) else { return nil }
        let placements = Self.pagePlacements(preview.layout, spread: preview.spread, index: preview.index)
        let fixed = preview.layout.chapter.isFixedPage
        let origin = preview.viewportOffset.map { CGPoint(x: -$0.x, y: -$0.y) }
            ?? ReaderPageTurnMotion.slideCanvasOrigin(viewport: viewport, canvas: placements.canvas,
                                                      centeredVertically: pageMode && !fixed)
        let sheets = placements.pages.map { page in
            let size = page.layout.pages[page.index].size
            let position = CGPoint(x: origin.x + page.center.x - size.width / 2,
                                   y: origin.y + page.center.y - size.height / 2)
            let markup = pageMarkup(in: page.layout, index: page.index)
            return Sheet(layout: page.layout, index: page.index, selection: nil,
                         highlights: page.layout.pageHighlights(markup.highlights, onPage: page.index),
                         ruby: nil, offset: 0, origin: fixed ? position : .zero)
        }
        let request = DisplayRequest(animates: false, mode: fixed ? .fixed : .paged,
                                     presentation: session.presentation, scale: displayScale,
                                     bounds: CGRect(origin: .zero, size: viewport), sheets: sheets)
        guard let frame = try? await turnWindow.displayFrame(request.capture(turnWindow)), !Task.isCancelled else { return nil }
        guard let scene = transitionScene(preview.layout, spread: preview.spread, index: preview.index, viewport: viewport,
                                          identity: session.presentation, requireWholePage: false,
                                          viewportOffset: preview.viewportOffset, prepared: frame) else { return nil }
        return ReaderPageTurnDestination(scene: scene, commit: { session.commitPageTurn(preview) })
    }

    private func transitionScene(_ layout: EBookLayout, spread: EBookFixedSpread?, index: Int, viewport: CGSize,
                                 identity: UUID, requireWholePage: Bool, viewportOffset: CGPoint? = nil,
                                 prepared: EBookMetalFrame? = nil) -> ReaderMetalTurnScene? {
        let placements = Self.pagePlacements(layout, spread: spread, index: index)
        let canvas = placements.canvas
        guard !requireWholePage || (canvas.width <= viewport.width + 0.5 && canvas.height <= viewport.height + 0.5) else { return nil }
        let paperColor = EBookTypography.background(layout.configuration.appearance.theme).systemColor
        let canvasOrigin = if let viewportOffset { CGPoint(x: -viewportOffset.x, y: -viewportOffset.y) }
            else { ReaderPageTurnMotion.slideCanvasOrigin(viewport: viewport, canvas: canvas,
                                                          centeredVertically: pageMode && !layout.chapter.isFixedPage) }
        let viewportBounds = CGRect(origin: .zero, size: viewport)
        var paperBounds = CGRect.null
        for page in placements.pages {
            let size = page.layout.pages[page.index].size
            let origin = CGPoint(x: canvasOrigin.x + page.center.x - size.width / 2,
                                 y: canvasOrigin.y + page.center.y - size.height / 2)
            paperBounds = paperBounds.union((page.layout.fixedPageBounds(onPage: page.index)?.platformRect
                ?? CGRect(origin: .zero, size: size.platformSize)).offsetBy(dx: origin.x, dy: origin.y))
        }
        let paper = paperBounds.intersection(viewportBounds)
        guard !paper.isEmpty, !paper.isNull else { return nil }
        // Page-turn effects consume the Metal pixels, never replay the glyphs.
        let frame: EBookMetalFrame
        if let prepared {
            frame = prepared
        } else {
            guard let output = published, output.request == displayRequest(size: viewport),
                  output.request.sheets.contains(where: { $0.layout === layout && $0.index == index }),
                  output.raster.posterInset == 0 else { return nil }
            frame = output.raster
        }
        let target = layout.chapter.isFixedPage ? viewportBounds : CGRect(origin: canvasOrigin, size: canvas)
        guard let texture = frame.texture ?? frame.leaves.first?.texture, target.width > 0, target.height > 0 else { return nil }
        let rgb = paperColor.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent,
                                       options: nil)?.components ?? [1, 1, 1, 1]
        let region = SIMD4(Float(target.minX / viewport.width), Float(target.minY / viewport.height),
                           Float(target.width / viewport.width), Float(target.height / viewport.height))
        var page = ReaderTurnPage(texture: texture, rightTexture: frame.leaves.last?.texture,
                                  lease: frame, region: region,
                                 paper: SIMD4(Float(rgb[0]), Float(rgb[1]), Float(rgb[2]), 1))
        #if os(macOS)
        if let output = published, output.raster === frame, output.edits.isEmpty, output.updates == nil {
            page.displayedPixels = frame.isShared ? try? frame.systemImage() : nil
        }
        #endif
        return ReaderMetalTurnScene(identity: identity, viewport: viewport, paper: paper, page: page)
    }

    private func fixedPageCanvas(_ layout: EBookLayout, spread: EBookFixedSpread?, canvas: CGSize,
                                 placements: [PagePlacement]) -> some View {
        ZStack(alignment: .topLeading) {
            Color(cgColor: EBookTypography.background(layout.configuration.appearance.theme).systemColor)
                .onTapGesture { session.tapBlank() }
            if spread != nil {
                ForEach(placements, id: \.section) { placement in
                    page(placement.layout, index: placement.index).position(placement.center)
                }
            } else if let placement = placements.first {
                page(placement.layout, index: placement.index).position(placement.center)
            }
            if let seam = spread?.geometry.seam {
                Color.clear.contentShape(Rectangle())
                    .frame(width: 1 / max(1, displayScale), height: canvas.height)
                    .position(x: seam, y: canvas.height / 2)
                    .onTapGesture { session.tapBlank() }
                    .accessibilityHidden(true)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
    }

    private func fixedPage(_ layout: EBookLayout, viewport: CGSize) -> some View {
        let spread = session.fixedSpread
        let presentation = session.presentation
        let (canvas, placements) = Self.pagePlacements(layout, spread: spread, index: session.pageIndex)
        let axes: Axis.Set = canvas.width > viewport.width + 0.5 ? [.horizontal, .vertical] : .vertical
        return ScrollView(axes) {
            fixedPageCanvas(layout, spread: spread, canvas: canvas, placements: placements)
        }
        #if os(iOS)
        .scrollDisabled(holdsViewportForPadSelection)
        #endif
        .scrollPosition($pan)
        .onChange(of: session.presentation, initial: true) { _, _ in
            clearFixedPan()
            if let offset = session.fixedPanOffset() { pan.scrollTo(point: offset) }
        }
        .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { old, visible in
            fixedVisible = visible
            guard acceptsArrows, magnification == nil, old.size == visible.size, old.origin != visible.origin else { return }
            if pan.isPositionedByUser || fixedPanOrigin?.presentation == presentation {
                session.showFixedPanViewport(visible, for: presentation)
            }
            // A wheel or scrollbar may move this viewport without a scroll phase.
            guard pan.isPositionedByUser, fixedScrollPhase == .idle else { return }
            if fixedPanOrigin == nil {
                session.cancelPositionRestoration()
                fixedPanOrigin = (session.presentation, old.origin)
            }
            fixedScrollSettling?.cancel()
            fixedScrollSettling = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(160)) }
                catch { return }
                finishFixedPan(in: fixedVisible)
            }
        }
        .onScrollPhaseChange { old, phase, context in
            fixedScrollPhase = phase
            switch phase {
            case .tracking, .interacting:
                fixedScrollSettling?.cancel()
                if phase == .interacting, acceptsArrows, magnification == nil { session.cancelPositionRestoration() }
                if fixedPanOrigin == nil, acceptsArrows, magnification == nil {
                    fixedPanOrigin = (session.presentation, context.geometry.visibleRect.origin)
                }
            case .idle:
                if old == .interacting || old == .decelerating {
                    finishFixedPan(in: context.geometry.visibleRect)
                } else {
                    clearFixedPan()
                }
            case .decelerating:
                break
            case .animating:
                clearFixedPan()
            @unknown default:
                clearFixedPan()
            }
        }
        .onDisappear {
            clearFixedPan()
            fixedScrollPhase = .idle
        }
        .onChange(of: acceptsArrows) { _, active in
            if !active { clearFixedPan() }
        }
        .onChange(of: magnification != nil) { _, magnifying in
            if magnifying { clearFixedPan() }
        }
        .scaleEffect(magnification?.magnification ?? 1, anchor: magnification?.startAnchor ?? .center)
        .simultaneousGesture(fixedMagnifyGesture(in: viewport) { fixedVisible })
    }

    private func fixedMagnifyGesture(in viewport: CGSize, visible: @escaping () -> CGRect) -> some Gesture {
        MagnifyGesture().updating($magnification) { value, state, _ in
            state = value
        }.onEnded { value in
            guard acceptsArrows else { return }
            let target = CGPoint(x: value.startAnchor.x * viewport.width, y: value.startAnchor.y * viewport.height)
            session.magnifyFixedPage(by: value.magnification, at: target, in: visible())
        }
    }

    private func clearFixedPan() {
        fixedScrollSettling?.cancel()
        fixedScrollSettling = nil
        fixedPanOrigin = nil
    }

    private func finishFixedPan(in visible: CGRect) {
        defer { clearFixedPan() }
        guard acceptsArrows, magnification == nil, let origin = fixedPanOrigin,
              origin.presentation == session.presentation,
              hypot(visible.minX - origin.offset.x, visible.minY - origin.offset.y) >= 0.5 else { return }
        session.imagePanned(in: visible)
    }

    private var fixedFitsHorizontally: Bool {
        if let spread = session.fixedSpread {
            return spread.geometry.canvas.width <= spread.geometry.viewport.width + 0.5
        }
        if let layout = session.layout, layout.pages.indices.contains(session.pageIndex) {
            return layout.pages[session.pageIndex].size.width <= layout.configuration.viewport.width + 0.5
        }
        return false
    }
}

#if os(macOS)
private extension EnvironmentValues {
    @Entry var ebookMediaHost: Binding<EBookMediaDetail?>? = nil
}

/// Cover just this reader window, including its sidebar, page arrows and footer.
struct EBookMediaWindow: ViewModifier {
    @State private var detail: EBookMediaDetail?

    func body(content: Content) -> some View {
        content
            .environment(\.ebookMediaHost, $detail)
            .disabled(detail != nil)
            .accessibilityHidden(detail != nil)
            .overlay {
                if let detail {
                    detail
                        .id(detail.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .toolbarVisibility(.hidden, for: .windowToolbar)
                }
            }
    }
}

private struct EBookMediaControls: ViewModifier {
    let title: LocalizedStringKey
    @Binding var immersive: Bool
    let close: () -> Void
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if !immersive {
                    EBookMediaHeader(title: title, close: close)
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onExitCommand {
                if immersive { immersive = false }
                else { close() }
            }
    }
}
#endif

private struct EBookMediaHeader: View {
    let title: LocalizedStringKey
    let close: () -> Void

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.black)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .overlay(alignment: .trailing) {
                Button("Done", systemImage: "checkmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(.black)
                    .controlSize(.large)
                    .padding(.trailing, 12)
            }
            .background(Color.white)
            .environment(\.colorScheme, .light)
    }
}

private enum EBookMediaDetail: View, Identifiable {
    case image(EBookImageDetail)
    case table(EBookTableDetail)

    nonisolated var id: UUID {
        switch self {
        case .image(let image): image.id
        case .table(let table): table.id
        }
    }

    var body: some View {
        switch self {
        case .image(let image): image
        case .table(let table): table
        }
    }
}

/// Reuse one renderer for all visible tiles of a detail sheet.
@MainActor private final class EBookDetailRenderer {
    private var renderer: EBookMetalPageRenderer?

    func image(_ snapshot: EBookDetailSnapshot) async throws -> CGImage {
        let engine = try renderer ?? EBookMetalPageRenderer.makeDefault()
        renderer = engine
        let frame = try await engine.frame(snapshot)
        try Task.checkCancellation()
        return try frame.systemImage()
    }
}

private struct EBookDetailImage: View {
    let renderer: EBookDetailRenderer
    let zoom: CGFloat
    let snapshot: (CGFloat) throws -> EBookDetailSnapshot
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        let scale = displayScale * zoom
        Color.clear.overlay {
            if failed {
                VStack {
                    Text("Metal couldn’t render this page.")
                    Button("Retry") { retry += 1 }
                }
            } else if let image {
                Image(decorative: image, scale: displayScale).interpolation(.none)
            } else {
                ProgressView()
            }
        }
        .clipped()
        .task(id: [scale, CGFloat(retry)]) {
            failed = false
            do {
                image = try await renderer.image(snapshot(scale))
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct EBookTableDetail: View {
    let layout: EBookLayout
    let table: EBookTableLayout.Fragment
    let close: () -> Void
    let onLink: (EBookLayout.Hit) -> Void
    nonisolated let id = UUID()
    @State private var immersive = false
    @State private var expandedFormula: EBookFormulaDetail?

    @State private var renderer = EBookDetailRenderer()
    private let tileHeight: CGFloat = 480
    private let margin: CGFloat = 16

    var body: some View {
        #if os(macOS)
        tableContent
            .modifier(EBookMediaControls(title: "Table", immersive: $immersive, close: close))
            .accessibilityAction(named: immersive ? Text("Show or Hide Reading Controls") : Text("Show Full Screen")) {
                immersive.toggle()
            }
            .sheet(item: $expandedFormula) { $0 }
        #else
        NavigationStack {
            tableContent
                .navigationTitle("Table")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark", action: close)
                            .labelStyle(.iconOnly)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
        }
        .sheet(item: $expandedFormula) { $0 }
        #endif
    }

    private var tableContent: some View {
        GeometryReader { geometry in
            let margin = immersive ? 0 : self.margin
            let scale = min(1.75, max(1, (geometry.size.width - 2 * margin) / table.width))
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: 0) {
                    ForEach(0..<Int(ceil(table.height / tileHeight)), id: \.self) { index in
                        tile(at: CGFloat(index) * tileHeight, scale: scale)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityChildren {
                    let blocks = layout.accessibilityTableBlocks(table)
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(blocks.enumerated()), id: \.element.id) { order, block in
                            let element = Color.clear
                                .frame(width: block.frame.width * scale, height: block.frame.height * scale)
                                .accessibilityElement()
                                .accessibilityLabel(Text(verbatim: block.label))
                                .accessibilitySortPriority(Double(blocks.count - order))
                                .position(x: block.frame.midX * scale, y: block.frame.midY * scale)
                            let formula = block.formula.flatMap { $0.canExpand ? $0 : nil }
                            if let link = block.link, case .text(let hit) = link.activation {
                                element.accessibilityAddTraits(.isLink)
                                    .accessibilityAction { onLink(hit) }
                                    .accessibilityActions {
                                        if let formula { Button("Open Formula") { openFormula(formula) } }
                                    }
                            } else if let formula {
                                element.accessibilityAddTraits(.isButton).accessibilityAction { openFormula(formula) }
                            } else {
                                element.accessibilityAddTraits(.isStaticText)
                            }
                        }
                    }
                    .frame(width: table.width * scale, height: table.height * scale, alignment: .topLeading)
                }
                .padding(margin)
                #if os(macOS)
                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height, alignment: .top)
                .background {
                    Color.clear.contentShape(Rectangle()).onTapGesture { immersive.toggle() }
                }
                #else
                .frame(minWidth: geometry.size.width)
                #endif
            }
        }
        .background(Color(cgColor: EBookTypography.background(layout.configuration.appearance.theme).systemColor))
    }

    private func tile(at y: CGFloat, scale: CGFloat) -> some View {
        let height = min(tileHeight, table.height - y)
        return EBookDetailImage(renderer: renderer, zoom: scale) { pixels in
            try EBookDetailSnapshot(layout: layout, table: table,
                                    crop: .init(x: 0, y: y, width: table.width, height: height),
                                    pixelsPerPoint: pixels)
        }
        .frame(width: table.width * scale, height: height * scale)
        .contentShape(Rectangle())
        .onTapGesture { location in
            let point = CGPoint(x: location.x / scale, y: y + location.y / scale)
            if let formula = layout.tableFormula(at: point.bookPoint, in: table), formula.canExpand {
                openFormula(formula)
                return
            }
            if let hit = layout.tableHit(at: point.bookPoint, in: table),
               layout.chapter.link(at: hit.logicalOffset, affinity: hit.affinity) != nil {
                onLink(hit)
                return
            }
            #if os(macOS)
            immersive.toggle()
            #endif
        }
    }

    private func openFormula(_ formula: EBookLayout.EmbeddedFormula) {
        expandedFormula = EBookFormulaDetail(layout: layout, formula: formula)
    }
}

private struct EBookImageDetail: View, Identifiable {
    let preview: EBookLayout.ImagePreview
    nonisolated let id = UUID()
    let close: () -> Void
    @State private var image: CGImage?
    @State private var finished = false
    @State private var isFullScreen = false
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        ZStack {
            (isFullScreen ? Color.black : Color.white).ignoresSafeArea()
            if let image {
                GeometryReader { geometry in
                    let fit = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
                    let zoom = min(4, max(1, scale * magnification))
                    ScrollView([.horizontal, .vertical]) {
                        Image(image, scale: 1, label: preview.description.isEmpty ? Text("Image") : Text(verbatim: preview.description))
                            .resizable()
                            .frame(width: CGFloat(image.width) * fit * zoom, height: CGFloat(image.height) * fit * zoom)
                            .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture { isFullScreen.toggle() }
                            .accessibilityAction(named: isFullScreen ? Text("Show Image Controls") : Text("Show Full Screen")) {
                                isFullScreen.toggle()
                            }
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($magnification) { value, state, _ in state = value.magnification }
                        .onEnded { scale = min(4, max(1, scale * $0.magnification)) })
                }
                .padding(.horizontal, isFullScreen ? 0 : 18)
            } else if finished {
                Text("Image unavailable")
            } else {
                ProgressView()
            }
        }
        .foregroundStyle(isFullScreen ? Color.white : Color.black)
        #if os(macOS)
        .modifier(EBookMediaControls(title: "Image", immersive: $isFullScreen, close: close))
        #else
        .safeAreaInset(edge: .top, spacing: 0) {
            if !isFullScreen { EBookMediaHeader(title: "Image", close: close) }
        }
        .preferredColorScheme(isFullScreen ? .dark : .light)
        #endif
        .task {
            image = await preview.load()?.systemImage
            finished = true
        }
        #if os(iOS)
        .statusBarHidden(isFullScreen)
        .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
        #endif
    }
}

private struct EBookFormulaDetail: View, Identifiable {
    let layout: EBookLayout
    let formula: EBookLayout.EmbeddedFormula
    let id = UUID()
    @Environment(\.dismiss) private var dismiss
    @State private var renderer = EBookDetailRenderer()
    @State private var scale = 1.0

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                EBookDetailImage(renderer: renderer, zoom: scale) { pixels in
                    try EBookDetailSnapshot(layout: layout, formula: formula, pixelsPerPoint: pixels)
                }
                .frame(width: formula.size.width * scale, height: formula.size.height * scale)
                .padding(24)
                .accessibilityRepresentation {
                    Text(verbatim: formula.formula.description)
                }
            }
            .background(Color(cgColor: EBookTypography.background(layout.configuration.appearance.theme).systemColor))
            .simultaneousGesture(MagnifyGesture().onEnded { adjust(by: $0.magnification) })
            .navigationTitle("Formula")
            .toolbar {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { adjust(by: 0.8) }.disabled(scale <= 0.25)
                Button("Zoom In", systemImage: "plus.magnifyingglass") { adjust(by: 1.25) }.disabled(scale >= 4)
                Button("Done") { dismiss() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 300)
        #endif
    }

    private func adjust(by amount: CGFloat) { scale = min(4, max(0.25, scale * amount)) }
}

#if os(macOS)
/// The window-level monitor keeps a single mouse drag alive when a page's NSView is replaced.
private struct EBookMouseSelection: NSViewRepresentable {
    let progressOverlayVisible: Bool
    let contextAnchor: ContextAnchor
    let began: (Bool) -> Void
    let changed: (CGPoint, CGPoint) -> Void
    let finished: () -> Void
    let cancelled: () -> Void
    let cancelActions: () -> Bool
    let hasDraft: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        contextAnchor.view = view
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        context.coordinator.callbacks = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Surface: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class ContextAnchor {
        weak var view: Surface?

        func placement(at windowPoint: CGPoint, line: CGRect?) -> ReaderSelectionAnchor? {
            guard let view, view.window != nil else { return nil }
            return ReaderSelectionAnchor(click: view.convert(windowPoint, from: nil),
                                         line: line.map { view.convert($0, from: nil) },
                                         viewport: view.visibleRect, flipped: view.isFlipped)
        }
    }

    @MainActor
    final class Coordinator {
        weak var view: Surface?
        var callbacks: EBookMouseSelection?
        private var monitor: Any?
        private var origin: CGPoint?

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) {
                [weak self] event in
                guard let self else { return event }
                return self.receive(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            origin = nil
        }

        private func receive(_ event: NSEvent) -> NSEvent? {
            guard let view, let callbacks, let window = view.window, event.window == window,
                  !view.isHiddenOrHasHiddenAncestor else { return event }
            let point = view.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown where event.modifierFlags.contains(.control):
                origin = nil
            case .leftMouseDown:
                let content = window.contentView
                let hit = content?.hitTest(content?.superview?.convert(event.locationInWindow, from: nil)
                                           ?? event.locationInWindow)
                let insideSelection = (hit as? EBookSelectionHitTarget)?
                    .containsSelection(at: event.locationInWindow) ?? false
                callbacks.began(insideSelection)
                let onProgress = callbacks.progressOverlayVisible && ReaderEbookProgressBar.contains(point, in: view.bounds)
                origin = view.bounds.contains(point) && !onProgress ? point : nil
            case .leftMouseDragged:
                if let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 {
                    callbacks.changed(origin, point)
                }
            case .leftMouseUp:
                let selected = callbacks.hasDraft()
                if selected, let origin { callbacks.changed(origin, point) }
                if origin != nil { callbacks.finished() }
                origin = nil
                if selected { return nil }
            case .keyDown where event.keyCode == 53:
                if callbacks.hasDraft() {
                    callbacks.cancelled()
                    origin = nil
                    return nil
                }
                if callbacks.cancelActions() { return nil }
            default: break
            }
            return event
        }
    }
}
#endif

#if os(iOS)
private struct EBookLookupAnchor: UIViewControllerRepresentable {
    struct Request: Identifiable {
        let id = UUID()
        let term: String
        let anchor: CGRect
    }

    let request: Request?
    let theme: ReaderWebAppearance.Theme
    let unavailable: @MainActor (Request) -> Void

    func makeUIViewController(context: Context) -> Host { Host() }

    func updateUIViewController(_ controller: Host, context: Context) {
        controller.overrideUserInterfaceStyle = theme == .dark ? .dark : .light
        controller.unavailable = unavailable
        controller.request = request
        controller.scheduleLookup()
    }

    final class Host: UIViewController, @preconcurrency UIEditMenuInteractionDelegate {
        var request: Request?
        var unavailable: (@MainActor (Request) -> Void)?

        private let textView = UITextView()
        private lazy var editMenu = UIEditMenuInteraction(delegate: self)
        private var pending: Request?
        private var opened: UUID?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            textView.backgroundColor = .clear
            textView.textColor = .clear
            textView.tintColor = .clear
            // UIKit requires a visible anchor for the dictionary popover.
            textView.alpha = 0.03
            textView.isEditable = false
            textView.isScrollEnabled = false
            textView.isAccessibilityElement = false
            textView.textContainerInset = .zero
            textView.textContainer.lineFragmentPadding = 0
            textView.textContainer.maximumNumberOfLines = 1
            textView.addInteraction(editMenu)
            view.addSubview(textView)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            scheduleLookup()
        }

        func scheduleLookup() {
            guard viewIfLoaded?.window != nil, let request, opened != request.id else { return }
            opened = request.id
            Task { @MainActor [weak self] in
                self?.startLookup(request)
            }
        }

        private func startLookup(_ request: Request) {
            guard self.request?.id == request.id, viewIfLoaded?.window != nil else { return }
            textView.frame = request.anchor
            let font = UIFont.systemFont(ofSize: max(1, request.anchor.height / 1.25))
            let textWidth = (request.term as NSString).size(withAttributes: [.font: font]).width
            let scale = min(1, request.anchor.width / max(1, textWidth))
            textView.font = font.withSize(max(1, font.pointSize * scale))
            textView.text = request.term
            guard textView.becomeFirstResponder() else {
                unavailable?(request)
                return
            }
            textView.selectedRange = NSRange(location: 0, length: request.term.utf16.count)
            textView.layoutIfNeeded()
            pending = request
            let sourcePoint = CGPoint(x: textView.bounds.midX, y: textView.bounds.midY)
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: sourcePoint))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, pending?.id == request.id else { return }
                pending = nil
                finishLookup(request, command: nil)
            }
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let request = pending else { return UIMenu(children: []) }
            pending = nil
            let command = lookupCommand(in: suggestedActions)
            Task { @MainActor [weak self] in
                // Let UIKit finish handling the edit menu before its command presents the popover.
                try? await Task.sleep(for: .milliseconds(200))
                self?.finishLookup(request, command: command)
            }
            return UIMenu(children: [])
        }

        private func lookupCommand(in elements: [UIMenuElement]) -> UICommand? {
            for case let menu as UIMenu in elements {
                if menu.identifier == .lookup {
                    // Identify UIKit's supplied command without depending on its localized title.
                    return menu.children.compactMap { $0 as? UICommand }.first { NSStringFromSelector($0.action) == "_define:" }
                }
                if let command = lookupCommand(in: menu.children) { return command }
            }
            return nil
        }

        private func finishLookup(_ request: Request, command: UICommand?) {
            guard self.request?.id == request.id else { return }
            let handled = textView.isFirstResponder && command.map {
                UIApplication.shared.sendAction($0.action, to: nil, from: $0, for: nil)
            } == true
            textView.resignFirstResponder()
            if !handled { unavailable?(request) }
        }

        override func present(_ viewControllerToPresent: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
            viewControllerToPresent.overrideUserInterfaceStyle = overrideUserInterfaceStyle
            super.present(viewControllerToPresent, animated: animated, completion: completion)
        }
    }
}

private struct EBookTranslationAnchor: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let text: String
    let anchor: UnitPoint
    let theme: ReaderWebAppearance.Theme

    private var content: Content { Content(isPresented: $isPresented, text: text, anchor: anchor) }
    private var style: UIUserInterfaceStyle { theme == .dark ? .dark : .light }

    func makeUIViewController(context: Context) -> Host {
        let controller = Host(rootView: content)
        controller.overrideUserInterfaceStyle = style
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: Host, context: Context) {
        controller.overrideUserInterfaceStyle = style
        controller.rootView = content
    }

    struct Content: View {
        @Binding var isPresented: Bool
        let text: String
        let anchor: UnitPoint

        var body: some View {
            Color.clear.translationPresentation(isPresented: $isPresented, text: text, attachmentAnchor: .point(anchor))
        }
    }

    final class Host: UIHostingController<Content> {
        override func present(_ viewControllerToPresent: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
            viewControllerToPresent.overrideUserInterfaceStyle = overrideUserInterfaceStyle
            super.present(viewControllerToPresent, animated: animated) { [weak viewControllerToPresent] in
                if let controller = viewControllerToPresent, controller.popoverPresentationController != nil,
                   let view = controller.viewIfLoaded, !UIAccessibility.isReduceTransparencyEnabled {
                    Self.showPopoverMaterial(in: view)
                }
                completion?()
            }
        }

        private static func showPopoverMaterial(in view: UIView) {
            let backgrounds = backgroundEffects(in: view, filling: view)
            guard backgrounds.count == 1 else { return }
            // The popover already supplies a blur behind the system translation content.
            backgrounds.first?.alpha = 0
        }

        private static func backgroundEffects(in view: UIView, filling content: UIView) -> [UIVisualEffectView] {
            if let effect = view as? UIVisualEffectView {
                let frame = effect.convert(effect.bounds, to: content)
                let bounds = content.bounds
                let fillsContent = abs(frame.minX - bounds.minX) < 1 && abs(frame.maxX - bounds.maxX) < 1
                    && frame.height >= bounds.height - 32
                return fillsContent && effect.contentView.subviews.isEmpty ? [effect] : []
            }
            return view.subviews.flatMap { backgroundEffects(in: $0, filling: content) }
        }
    }
}

private struct EBookHighlightShare: UIViewControllerRepresentable, Identifiable {
    let id = UUID()
    let text: String
    let completed: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in completed() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct EBookSelectionHandle: View {
    let caret: EBookLayout.SelectionCaret?

    var body: some View {
        Color.clear
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .overlay {
                if let caret {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: caret.bar.width, height: caret.bar.height)
                        .offset(x: caret.bar.midX - caret.knob.x, y: caret.bar.midY - caret.knob.y)
                        .allowsHitTesting(false)
                    Circle().fill(Color.accentColor)
                        .frame(width: 12, height: 12)
                        .allowsHitTesting(false)
                }
            }
    }
}
#endif

// Only the slice observes patch mutations. The parent layout, native
// responder and viewport task keep their original page identity.
@MainActor @Observable fileprivate final class EBookLayerUpdates {
    @ObservationIgnored var pending: EBookMetalPlayback.Prepared?
    let bounds: CGRect?
    let poster: CGImage?

    let margin: Int

    init(bounds: CGRect?, raster: EBookMetalFrame, margin: Int, edgeImage: CGImage?) {
        self.margin = margin
        self.bounds = bounds?.offsetBy(dx: -CGFloat(margin), dy: 0)
        #if os(iOS)
        // Both immutable bands share one view of the completed Metal buffer.
        // Never request a CPU readback for this optimization.
        poster = edgeImage ?? (raster.isShared ? try? raster.systemImage() : nil)
        #else
        poster = nil
        #endif
    }
    var patches = [EBookMetalPatch]()
}

struct EBookMetalOutput: Sendable {
    let raster: EBookMetalFrame
    let edits: [EBookMetalPatch]
    fileprivate let updates: EBookLayerUpdates?
    @MainActor var pixelWidth: Int { raster.width + 2 * (updates?.margin ?? 0) }
    let scale: CGFloat
    let bridgingMarks: [EBookPageFrames.Address: [String]]
    let origins: [EBookPageFrames.Address: CGPoint]
}

extension EnvironmentValues {
    @Entry var ebookMetalOutput: EBookMetalOutput? = nil
}

private struct EBookSelectionOverlay: View {
    let address: EBookPageFrames.Address
    let crop: CGRect?
    let layout: EBookLayout
    let index: Int
    let storedRange: Range<Int>?
    let liveSession: EBookSession?
    let pencil: ReaderTextMark.Color?
    let highlights: [EBookLayout.Highlight]
    let caret: CGRect?
    let tableOffset: CGFloat
    @Environment(\.ebookMetalOutput) private var output

    var body: some View {
        #if os(macOS)
        let range = liveSession?.selectionRange(in: layout) ?? storedRange
        #else
        let range = storedRange
        #endif
        let previous = output?.bridgingMarks[address]
        if range != nil || previous != nil {
            let ink = pencil.map { color in
                let rgba = color.epubColor(alpha: 0.40).channels
                return Color(red: rgba.x, green: rgba.y, blue: rgba.z, opacity: rgba.w)
            } ?? Color(red: 0.97, green: 0.77, blue: 0.19, opacity: 0.42)
            Canvas { context, _ in
                context.translateBy(x: -(crop?.minX ?? 0), y: -(crop?.minY ?? 0))
                let background: (Range<Int>) -> Path = { range in
                    var path = Path()
                    for band in layout.highlightBands(for: range, onPage: index, tableOffset: tableOffset) {
                        path.addRoundedRect(in: band.rect.platformRect,
                                            cornerSize: CGSize(width: band.radius, height: band.radius))
                    }
                    return path
                }
                if let range { context.fill(background(range), with: .color(ink)) }
                // The old raster remains visible while a new mark is saved.
                if let previous {
                    for mark in highlights {
                        guard let id = mark.markID, !previous.contains(id) else { continue }
                        let rgba = mark.color.epubColor(alpha: 0.40).channels
                        guard mark.style != .underline else { continue }
                        let color = Color(red: rgba.x, green: rgba.y, blue: rgba.z, opacity: rgba.w)
                        context.fill(background(mark.range), with: .color(color))
                    }
                }
            }
            // Tint paper without washing out the glyphs beneath the drag.
            .blendMode(layout.configuration.appearance.theme == .dark ? .screen : .multiply)
        }
        if let caret {
            Canvas { context, _ in
                context.translateBy(x: -(crop?.minX ?? 0), y: -(crop?.minY ?? 0))
                let table = layout.pages[index].table?.viewport(at: tableOffset)
                let bar = table?.pageRect(caret.bookRect).platformRect ?? caret
                context.fill(Path(bar), with: .color(Color(red: 0.05, green: 0.46, blue: 0.98)))
            }
        }
    }
}

/// All slices are taken from the same published frame. The native responder,
/// selection handles and bookmark controls retain their original coordinates.
private struct EBookMetalSlice: View {
    let address: EBookPageFrames.Address
    let crop: CGRect?
    @Environment(\.ebookMetalOutput) private var output

    var body: some View {
        if let output, let origin = output.origins[address] {
            GeometryReader { geometry in
                let offset = CGPoint(x: origin.x + (crop?.minX ?? 0), y: origin.y + (crop?.minY ?? 0))
                let patches = output.updates?.patches ?? output.edits
                let inset = CGFloat(output.updates?.margin ?? 0) / output.scale
                #if os(iOS)
                if inset > 0, let poster = output.updates?.poster {
                    let height = CGFloat(poster.height)
                    StaticBand(image: poster, rect: CGRect(x: 0, y: 0, width: 1, height: height), scale: output.scale)
                        .frame(width: inset, height: height / output.scale)
                        .offset(x: -offset.x, y: -offset.y)
                    StaticBand(image: poster, rect: CGRect(x: CGFloat(poster.width - 1), y: 0, width: 1, height: height),
                               scale: output.scale)
                        .frame(width: inset, height: height / output.scale)
                        .offset(x: inset + CGFloat(poster.width) / output.scale - offset.x, y: -offset.y)
                }
                #endif
                EBookTextureSlice(frame: output.raster, patches: patches, animated: output.updates?.bounds,
                                  poster: output.updates?.poster, scale: output.scale,
                                  viewport: CGRect(origin: CGPoint(x: offset.x - inset, y: offset.y),
                                                   size: geometry.size))
            }
            .clipped()
        }
    }
}
