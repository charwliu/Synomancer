#if os(macOS)
import AppKit
import SwiftUI

struct ReaderSlidingPageTurn: NSViewRepresentable {
    let scene: ReaderPageTurnScene?
    let animate: Bool
    var windowTurn = false
    var vertical = false
    var acceptsScrollAt: ((NSPoint) -> Bool)? = nil
    let canTurn: (Bool) -> Bool
    let directTurn: (Bool) -> Void
    var configureCommands: (((Bool) -> Bool)?) -> Void = { _ in }
    var tracksPagePaint = false
    var paintedPresentation: UUID?
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.configure(scene, animate: animate, windowTurn: windowTurn, vertical: vertical, acceptsScrollAt: acceptsScrollAt,
                          tracksPagePaint: tracksPagePaint, paintedPresentation: paintedPresentation,
                          canTurn: canTurn, directTurn: directTurn, destination: destination)
        configureCommands(scene == nil || !animate ? nil : { [weak surface] right in surface?.turn(right: right) ?? false })
    }

    static func dismantleNSView(_ surface: Surface, coordinator: ()) { surface.stop() }

    final class Surface: NSView {
        private enum Axis { case undecided, pageTurn, other }

        private struct Translation {
            var axis = Axis.undecided
            var along: CGFloat = 0
            var across: CGFloat = 0
        }

        private struct Settlement {
            let start: TimeInterval
            let from: CGFloat
            let to: CGFloat
            let commit: Bool
        }

        private let thresholds = ReaderPageTurnMotion.SlideThresholds()
        private var scene: ReaderPageTurnScene?
        private var canTurn: ((Bool) -> Bool)?
        private var directTurn: ((Bool) -> Void)?
        private var animateTurns = false
        private var vertical = false
        private var acceptsScrollAt: ((NSPoint) -> Bool)?
        private var destination: ((Bool) async -> ReaderPageTurnDestination?)?
        private var monitor: Any?
        private var tracking = Translation()
        private var lockedGesture = false
        private var right: Bool?
        private var travel: CGFloat = 0
        private var origin: NSImage?
        private var revealing: NSImage?
        private var target: ReaderPageTurnDestination?
        private var preparation: Task<Void, Never>?
        private var waitingForDestination = false
        private var committedOrigin: UUID?
        private var handoff: Task<Void, Never>?
        private var tracksPagePaint = false
        private var settlement: Settlement?
        private var timer: Timer?

        override var isFlipped: Bool { true }

        private final class WindowSheet: NSView {
            weak var owner: Surface?
            override var isFlipped: Bool { true }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func draw(_ dirtyRect: NSRect) { owner?.drawTurn(in: bounds) }
        }

        private var windowTurn = false
        private var sheet: WindowSheet?
        private var windowImage: CGImage?
        private var pageOrigin = CGPoint.zero
        private var revealingLivePage = false
        private var extent: CGFloat {
            let frame = sheet?.bounds ?? bounds
            return vertical ? frame.height : frame.width
        }

        private func captureWindow() -> CGImage? {
            guard windowTurn, let window, let root = window.contentView?.superview,
                  !root.bounds.isEmpty, let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return nil }
            root.cacheDisplay(in: root.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            let overlay = WindowSheet(frame: root.bounds)
            overlay.owner = self
            overlay.wantsLayer = true
            overlay.setAccessibilityElement(false)
            root.addSubview(overlay, positioned: .above, relativeTo: nil)
            sheet = overlay
            windowImage = image
            pageOrigin = ReaderPageTurnMotion.pixelAligned(convert(bounds, to: overlay).origin, scale: window.backingScaleFactor)
            return image
        }

        private func redraw() {
            if let sheet { sheet.needsDisplay = true }
            else { needsDisplay = true }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() }
        }

        func configure(_ next: ReaderPageTurnScene?, animate: Bool, windowTurn: Bool, vertical: Bool,
                       acceptsScrollAt: ((NSPoint) -> Bool)?, tracksPagePaint: Bool, paintedPresentation: UUID?,
                       canTurn: @escaping (Bool) -> Bool,
                       directTurn: @escaping (Bool) -> Void, destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if scene?.viewport != next?.viewport || animateTurns != animate || self.vertical != vertical
                || self.windowTurn != windowTurn || next == nil
                || self.tracksPagePaint != tracksPagePaint {
                reset()
            } else if let committedOrigin, tracksPagePaint {
                if let next, next.identity != committedOrigin, paintedPresentation == next.identity { reset() }
            } else if !revealingLivePage, scene?.identity != next?.identity {
                reset()
            }
            self.windowTurn = windowTurn
            scene = next
            animateTurns = animate
            self.vertical = vertical
            self.acceptsScrollAt = acceptsScrollAt
            self.tracksPagePaint = tracksPagePaint
            self.canTurn = canTurn
            self.directTurn = directTurn
            self.destination = destination
            if next == nil, !lockedGesture { stop() }
            else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self else { return event }
                    return receive(event)
                }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            reset()
        }

        func turn(right: Bool) -> Bool {
            if self.right != nil {
                // A live EPUB turn has already handed navigation to the session.
                // Finish its visual effect and let the next key through immediately.
                guard tracksPagePaint, revealingLivePage else { return true }
                reset()
                return false
            }
            guard begin(right: right, command: true) else { return false }
            settle(commit: true)
            // For paged prose the session commits or queues this relative turn
            // directly. The overlay only slides away the outgoing page.
            return !revealingLivePage
        }

        private func begin(right: Bool, command: Bool = false) -> Bool {
            guard let scene, canTurn?(right) == true else { return false }
            let image = animateTurns ? captureWindow() ?? snapshot(scene) : nil
            if animateTurns, image == nil { return false }
            self.right = right
            travel = 0
            guard let image else { return true }
            origin = NSImage(cgImage: image, size: sheet?.bounds.size ?? scene.viewport)
            if command, tracksPagePaint, !vertical {
                revealingLivePage = true
                redraw()
                return true
            }
            preparation = Task { [weak self] in
                guard let self else { return }
                let next = await destination?(right)
                guard !Task.isCancelled, self.right != nil else { return }
                // Slide the captured window off the live destination, with no second bitmap handoff.
                if command, sheet != nil, let next {
                    revealingLivePage = true
                    if !next.commit() { reset(); return }
                } else {
                    target = next
                    if let next, let image = snapshot(next.scene) {
                        revealing = NSImage(cgImage: image, size: sheet?.bounds.size ?? next.scene.viewport)
                    }
                }
                preparation = nil
                redraw()
                if waitingForDestination { settle(commit: revealingLivePage || revealing != nil) }
            }
            redraw()
            return true
        }

        private func snapshot(_ scene: ReaderPageTurnScene) -> CGImage? {
            let scale = window?.backingScaleFactor ?? 2
            if let windowImage, let sheet {
                return scene.framed(in: windowImage, size: sheet.bounds.size, pageOrigin: pageOrigin).snapshot(scale: scale)
            }
            return scene.snapshot(scale: scale)
        }

        private func receive(_ event: NSEvent) -> NSEvent? {
            guard let window, scene != nil || lockedGesture, !isHiddenOrHasHiddenAncestor,
                  vertical || event.hasPreciseScrollingDeltas,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            let location: NSPoint
            if event.window === window { location = event.locationInWindow }
            else if event.windowNumber == 0, window.isKeyWindow { location = window.convertPoint(fromScreen: event.locationInWindow) }
            else { return event }
            let inside = bounds.contains(convert(location, from: nil)) && (acceptsScrollAt?(location) ?? true)
            if !event.momentumPhase.isEmpty { return lockedGesture || tracking.axis == .pageTurn ? nil : event }
            if vertical && !event.hasPreciseScrollingDeltas {
                let delta = event.scrollingDeltaY
                let forward = delta < 0
                guard inside, abs(delta) > abs(event.scrollingDeltaX), canTurn?(forward) == true else { return event }
                if !animateTurns || !turn(right: forward) { directTurn?(forward) }
                return nil
            }
            guard !event.phase.isEmpty else { return event }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                if right != nil { return inside ? nil : event }
                lockedGesture = false
                tracking = Translation()
                guard inside else { return event }
                if scene == nil { stop(); return event }
            }
            guard lockedGesture || right != nil || inside else { return event }
            if lockedGesture { return nil }
            if event.phase.contains(.cancelled) {
                let captured = tracking.axis == .pageTurn
                if animateTurns { settle(commit: false) }
                else { reset() }
                return captured ? nil : event
            }
            if tracking.axis == .other { return event }
            guard settlement == nil, !waitingForDestination else { return nil }
            let horizontal = event.scrollingDeltaX * (event.isDirectionInvertedFromDevice ? 1 : -1)
            tracking.along += vertical ? event.scrollingDeltaY : horizontal
            tracking.across += vertical ? horizontal : event.scrollingDeltaY
            if tracking.axis == .undecided {
                let along = abs(tracking.along)
                let across = abs(tracking.across)
                if across >= 8, across > 1.3 * along { tracking.axis = .other }
                guard along >= 8, along > 1.3 * across else { return event }
                guard begin(right: tracking.along < 0) else {
                    if vertical { tracking.axis = .other }
                    return event
                }
                tracking.axis = .pageTurn
            }
            guard let right else { return nil }
            let direction: CGFloat = right ? -1 : 1
            travel = min(extent, max(0, direction * tracking.along))
            redraw()
            switch thresholds.action(distance: travel, width: extent, movingRight: !right,
                                     released: event.phase.contains(.ended)) {
            case .follow:
                break
            case .complete:
                lockedGesture = true
                if !animateTurns {
                    reset()
                    directTurn?(right)
                } else { settle(commit: true) }
            case .rebound:
                if animateTurns { settle(commit: false) }
                else { reset() }
            }
            return nil
        }

        private func settle(commit: Bool) {
            guard settlement == nil, right != nil else { return }
            if commit, preparation != nil {
                waitingForDestination = true
                return
            }
            waitingForDestination = false
            let commit = commit && (revealingLivePage || revealing != nil)
            settlement = Settlement(start: ProcessInfo.processInfo.systemUptime,
                                    from: travel, to: commit ? extent : 0, commit: commit)
            let timer = Timer(timeInterval: 1 / 60, target: self, selector: #selector(animate), userInfo: nil, repeats: true)
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        @objc private func animate() {
            guard let settlement else { reset(); return }
            let progress = min(1, (ProcessInfo.processInfo.systemUptime - settlement.start) / (settlement.commit ? 0.24 : 0.19))
            travel = settlement.from + (settlement.to - settlement.from) * (1 - pow(1 - progress, 3))
            redraw()
            if progress >= 1 {
                timer?.invalidate()
                timer = nil
                if settlement.commit && !revealingLivePage { finishCommittedTurn() }
                else { reset() }
            }
        }

        private func finishCommittedTurn() {
            let source = scene?.identity
            if tracksPagePaint { committedOrigin = source }
            if target?.commit() == true {
                handoff = Task { [weak self, tracksPagePaint] in
                    do { try await Task.sleep(for: .milliseconds(tracksPagePaint ? 500 : 100)) }
                    catch { return }
                    if tracksPagePaint || self?.scene?.identity == source { self?.reset() }
                }
            } else {
                committedOrigin = nil
                settlement = nil
                settle(commit: false)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            if sheet == nil { drawTurn(in: bounds) }
        }

        private func drawTurn(in bounds: CGRect) {
            guard let right, let origin, let scene, extent > 0 else { return }
            let width = bounds.width
            let height = bounds.height
            let scale = window?.backingScaleFactor ?? 1
            func aligned(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            if revealingLivePage {
                let dx = aligned(right ? -travel : travel)
                origin.draw(in: bounds.offsetBy(dx: dx, dy: 0), from: .zero, operation: .sourceOver,
                            fraction: 1, respectFlipped: true, hints: nil)
                return
            }
            let fraction = travel / extent
            // While the target is prepared, keep the source fixed. After committing,
            // keep the target still until the native drawing has replaced the preview.
            if committedOrigin != nil || revealing == nil || travel == 0 || travel >= extent {
                let still = committedOrigin != nil || travel >= extent ? revealing ?? origin : origin
                still.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                return
            }
            let foreground = right ? origin : revealing
            let background = right ? revealing : origin
            var positions = ReaderPageTurnMotion.slidePageOrigins(width: extent, travel: travel, right: right)
            positions = (aligned(positions.foreground), aligned(positions.background))
            let seam = positions.foreground + extent

            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(rect: bounds).addClip()
            NSColor(cgColor: scene.paperColor)?.setFill()
            NSBezierPath(rect: bounds).fill()
            background?.draw(in: bounds.offsetBy(dx: vertical ? 0 : positions.background, dy: vertical ? positions.background : 0),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.black.withAlphaComponent(0.16 * min(1, fraction * 8, (1 - fraction) * 8)).setFill()
            NSBezierPath(rect: bounds).fill()
            let shadow = vertical ? CGRect(x: 0, y: seam, width: width, height: 20)
                : CGRect(x: seam, y: 0, width: 20, height: height)
            NSGradient(starting: .black.withAlphaComponent(0.19), ending: .clear)?
                .draw(in: shadow, angle: vertical ? 90 : 0)
            foreground?.draw(in: bounds.offsetBy(dx: vertical ? 0 : positions.foreground, dy: vertical ? positions.foreground : 0),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        private func reset() {
            sheet?.removeFromSuperview()
            sheet = nil
            windowImage = nil
            revealingLivePage = false
            timer?.invalidate()
            timer = nil
            preparation?.cancel()
            preparation = nil
            handoff?.cancel()
            handoff = nil
            committedOrigin = nil
            target = nil
            waitingForDestination = false
            settlement = nil
            right = nil
            origin = nil
            revealing = nil
            travel = 0
            redraw()
        }
    }
}
#endif
