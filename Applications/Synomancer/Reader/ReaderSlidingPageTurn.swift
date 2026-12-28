#if os(macOS)
import AppKit
import SwiftUI

struct ReaderSlidingPageTurn: NSViewRepresentable {
    let scene: ReaderMetalTurnScene?
    let animate: Bool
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
        surface.configure(scene, animate: animate, vertical: vertical, acceptsScrollAt: acceptsScrollAt,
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
            var start: TimeInterval?
            let from: CGFloat
            let to: CGFloat
            let commit: Bool
        }

        private let thresholds = ReaderPageTurnMotion.SlideThresholds()
        private var scene: ReaderMetalTurnScene?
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
        private var metal: ReaderTurnMetalView?
        private var sheet: CALayer?

        // A command moves a rigid sheet over the live destination. Present the
        // texture once and let the compositor move it without new GPU submissions.
        private var slideID: UUID?

        private func moveSheet(by distance: CGFloat, completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
            guard let layer = sheet ?? metal?.layer, let screen = window?.screen else { return false }
            let token = UUID()
            slideID = token
            let effect = CABasicAnimation(keyPath: "transform.translation.x")
            effect.fromValue = distance.sign == .minus ? -1.0 : 1.0
            effect.toValue = distance
            effect.duration = 0.24
            effect.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1)
            effect.fillMode = .forwards
            effect.isRemovedOnCompletion = false
            let hz = Float(min(120, max(1, screen.maximumFramesPerSecond)))
            effect.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard self?.slideID == token else { return }
                    completion()
                }
            }
            layer.add(effect, forKey: "turn")
            CATransaction.commit()
            return true
        }


        private var target: ReaderPageTurnDestination?
        private var preparation: Task<Void, Never>?
        private var waitingForDestination = false
        private var committedOrigin: UUID?
        private var handoff: Task<Void, Never>?
        private var tracksPagePaint = false
        private var settlement: Settlement?
        private var clock: CADisplayLink?
        private var revealingLivePage = false
        private var extent: CGFloat { vertical ? bounds.height : bounds.width }

        override var isFlipped: Bool { true }

        private func redraw() {
            guard let right, sheet == nil else { return }
            metal?.slide(by: right ? -travel : travel)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() }
        }

        func configure(_ next: ReaderMetalTurnScene?, animate: Bool, vertical: Bool,
                       acceptsScrollAt: ((NSPoint) -> Bool)?, tracksPagePaint: Bool, paintedPresentation: UUID?,
                       canTurn: @escaping (Bool) -> Bool,
                       directTurn: @escaping (Bool) -> Void, destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            // A page change temporarily unpublishes the old frame. Its lease
            // belongs to the running transition until the new frame arrives.
            if revealingLivePage, next == nil, animate, window != nil { return }
            if next != nil, animate { ReaderTurnMetalView.prepare() }
            if scene?.viewport != next?.viewport || animateTurns != animate || self.vertical != vertical
                || next == nil
                || self.tracksPagePaint != tracksPagePaint {
                reset()
            } else if let committedOrigin, tracksPagePaint {
                if let next, next.identity != committedOrigin, paintedPresentation == next.identity { reset() }
            } else if !revealingLivePage, scene?.identity != next?.identity {
                reset()
            }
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
            metal?.removeFromSuperview()
            metal = nil
        }

        func turn(right: Bool) -> Bool {
            if self.right != nil {
                // A live page turn has already handed navigation to the session.
                // Finish its visual effect and let the next key through immediately.
                guard tracksPagePaint, revealingLivePage else { return true }
                reset()
                return false
            }
            guard begin(right: right, command: true) else { return false }
            if revealingLivePage, moveSheet(by: right ? -extent : extent, completion: { [weak self] in
                self?.reset()
            }) == true { return false }
            settle(commit: true)
            // For paged prose the session commits or queues this relative turn
            // directly. The overlay only slides away the outgoing page.
            return !revealingLivePage
        }

        private func begin(right: Bool, command: Bool = false) -> Bool {
            guard let scene, canTurn?(right) == true else { return false }
            if !animateTurns {
                self.right = right
                return true
            }
            wantsLayer = true
            layer?.masksToBounds = true
            if command, tracksPagePaint, let pixels = scene.page.displayedPixels, let layer {
                // The immutable display image already owns the Metal storage.
                // Moving it avoids waking a render queue for a static page.
                let container = CALayer()
                container.frame = bounds
                let color = scene.page.paper
                container.backgroundColor = CGColor(red: CGFloat(color.x), green: CGFloat(color.y),
                                                     blue: CGFloat(color.z), alpha: 1)
                let region = scene.page.region
                let content = CALayer()
                content.frame = CGRect(x: CGFloat(region.x) * bounds.width, y: CGFloat(region.y) * bounds.height,
                                       width: CGFloat(region.z) * bounds.width, height: CGFloat(region.w) * bounds.height)
                content.contents = pixels
                container.addSublayer(content)
                layer.addSublayer(container)
                sheet = container
            } else if let metal {
                metal.reuse(scene.page, in: bounds)
            } else {
                guard let overlay = ReaderTurnMetalView(page: scene.page, frame: bounds) else { return false }
                metal = overlay
                addSubview(overlay)
            }
            self.right = right
            travel = 0
            if command, tracksPagePaint {
                revealingLivePage = true
                redraw()
                return true
            }
            preparation = Task { [weak self] in
                guard let self else { return }
                let next = await destination?(right)
                guard !Task.isCancelled, self.right != nil else { return }
                target = next
                metal?.destination = next?.scene.page
                preparation = nil
                redraw()
                if waitingForDestination { settle(commit: revealingLivePage || metal?.destination != nil) }
            }
            redraw()
            return true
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
            let commit = commit && (revealingLivePage || metal?.destination != nil)
            settlement = Settlement(start: nil, from: travel, to: commit ? extent : 0, commit: commit)
            let link = displayLink(target: self, selector: #selector(animate(_:)))
            ReaderTurnMetalView.tune(link, maximum: window?.screen?.maximumFramesPerSecond ?? 60)
            clock = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func animate(_ link: CADisplayLink) {
            guard var settlement else { reset(); return }
            if settlement.start == nil {
                settlement.start = link.timestamp
                self.settlement = settlement
            }
            let elapsed = link.targetTimestamp - (settlement.start ?? link.timestamp)
            let progress = min(1, max(0, elapsed / (settlement.commit ? 0.24 : 0.19)))
            let eased = progress * progress * (3 - 2 * progress)
            travel = settlement.from + (settlement.to - settlement.from) * eased
            redraw()
            if progress >= 1 {
                clock?.invalidate()
                clock = nil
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

        private func reset() {
            slideID = nil
            metal?.layer?.removeAnimation(forKey: "turn")
            sheet?.removeFromSuperlayer()
            sheet = nil
            metal?.retire()
            revealingLivePage = false
            clock?.invalidate()
            clock = nil
            preparation?.cancel()
            preparation = nil
            handoff?.cancel()
            handoff = nil
            committedOrigin = nil
            target = nil
            waitingForDestination = false
            settlement = nil
            right = nil
            travel = 0
            redraw()
        }
    }
}
#endif
