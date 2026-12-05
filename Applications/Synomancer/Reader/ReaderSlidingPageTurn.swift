#if os(macOS)
import AppKit
import SwiftUI

struct ReaderSlidingPageTurn: NSViewRepresentable {
    let scene: ReaderPageTurnScene?
    let animate: Bool
    let canTurn: (Bool) -> Bool
    let directTurn: (Bool) -> Void
    var configureCommands: (((Bool) -> Bool)?) -> Void = { _ in }
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.configure(scene, animate: animate, canTurn: canTurn, directTurn: directTurn, destination: destination)
        configureCommands(scene == nil || !animate ? nil : { [weak surface] right in surface?.turn(right: right) ?? false })
    }

    static func dismantleNSView(_ surface: Surface, coordinator: ()) { surface.stop() }

    final class Surface: NSView {
        private enum Axis { case undecided, vertical, horizontal }

        private struct Translation {
            var axis = Axis.undecided
            var total = CGSize.zero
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
        private var settlement: Settlement?
        private var timer: Timer?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() }
        }

        func configure(_ next: ReaderPageTurnScene?, animate: Bool, canTurn: @escaping (Bool) -> Bool,
                       directTurn: @escaping (Bool) -> Void, destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if scene?.identity != next?.identity || scene?.viewport != next?.viewport || animateTurns != animate { reset() }
            scene = next
            animateTurns = animate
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
            if self.right != nil { return true }
            guard begin(right: right) else { return false }
            settle(commit: true)
            return true
        }

        private func begin(right: Bool) -> Bool {
            guard let scene, canTurn?(right) == true else { return false }
            let image = animateTurns ? scene.snapshot() : nil
            if animateTurns, image == nil { return false }
            self.right = right
            travel = 0
            guard let image else { return true }
            origin = NSImage(cgImage: image, size: scene.viewport)
            preparation = Task { [weak self] in
                guard let self else { return }
                let next = await destination?(right)
                guard !Task.isCancelled, self.right != nil else { return }
                target = next
                if let next, let image = next.scene.snapshot() {
                    revealing = NSImage(cgImage: image, size: next.scene.viewport)
                }
                preparation = nil
                needsDisplay = true
                if waitingForDestination { finishCommittedTurn() }
            }
            needsDisplay = true
            return true
        }

        private func receive(_ event: NSEvent) -> NSEvent? {
            guard let window, scene != nil || lockedGesture, !isHiddenOrHasHiddenAncestor, event.hasPreciseScrollingDeltas,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            let location: NSPoint
            if event.window === window { location = event.locationInWindow }
            else if event.windowNumber == 0, window.isKeyWindow { location = window.convertPoint(fromScreen: event.locationInWindow) }
            else { return event }
            let inside = bounds.contains(convert(location, from: nil))
            if !event.momentumPhase.isEmpty { return lockedGesture || tracking.axis == .horizontal ? nil : event }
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
                let captured = tracking.axis == .horizontal
                if animateTurns { settle(commit: false) }
                else { reset() }
                return captured ? nil : event
            }
            if tracking.axis == .vertical { return event }
            guard settlement == nil, !waitingForDestination else { return nil }
            let delta = event.scrollingDeltaX * (event.isDirectionInvertedFromDevice ? 1 : -1)
            tracking.total.width += delta
            tracking.total.height += event.scrollingDeltaY
            if tracking.axis == .undecided {
                let horizontal = abs(tracking.total.width)
                let vertical = abs(tracking.total.height)
                if vertical >= 8, vertical > 1.3 * horizontal { tracking.axis = .vertical }
                guard horizontal >= 8, horizontal > 1.3 * vertical, begin(right: tracking.total.width < 0) else { return event }
                tracking.axis = .horizontal
            }
            guard let right else { return nil }
            let direction: CGFloat = right ? -1 : 1
            travel = min(bounds.width, max(0, direction * tracking.total.width))
            needsDisplay = true
            switch thresholds.action(distance: travel, width: bounds.width, movingRight: !right,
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
            waitingForDestination = false
            settlement = Settlement(start: ProcessInfo.processInfo.systemUptime,
                                    from: travel, to: commit ? bounds.width : 0, commit: commit)
            let timer = Timer(timeInterval: 1 / 60, target: self, selector: #selector(animate), userInfo: nil, repeats: true)
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        @objc private func animate() {
            guard let settlement else { reset(); return }
            let progress = min(1, (ProcessInfo.processInfo.systemUptime - settlement.start) / (settlement.commit ? 0.24 : 0.19))
            travel = settlement.from + (settlement.to - settlement.from) * (1 - pow(1 - progress, 3))
            needsDisplay = true
            if progress >= 1 {
                timer?.invalidate()
                timer = nil
                if settlement.commit { finishCommittedTurn() }
                else { reset() }
            }
        }

        private func finishCommittedTurn() {
            if preparation != nil {
                waitingForDestination = true
                return
            }
            let source = scene?.identity
            if target?.commit() == true {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(100))
                    if self?.scene?.identity == source { self?.reset() }
                }
            } else {
                settlement = nil
                settle(commit: false)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let right, let origin, let scene, bounds.width > 0 else { return }
            let width = bounds.width
            let height = bounds.height
            let fraction = travel / width
            let foreground = right ? origin : revealing
            let background = right ? revealing : origin
            let foregroundX = right ? -travel : travel - width
            let backgroundX = right ? width * 0.12 * (1 - fraction) : travel * 0.12
            let seam = foregroundX + width

            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(rect: bounds).addClip()
            NSColor(cgColor: scene.paperColor)?.setFill()
            NSBezierPath(rect: bounds).fill()
            background?.draw(in: NSRect(x: backgroundX, y: 0, width: width, height: height),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.black.withAlphaComponent(0.16 * min(1, fraction * 8, (1 - fraction) * 8)).setFill()
            NSBezierPath(rect: bounds).fill()
            NSGradient(starting: .black.withAlphaComponent(0.19), ending: .clear)?
                .draw(in: NSRect(x: seam, y: 0, width: 20, height: height), angle: 0)
            foreground?.draw(in: NSRect(x: foregroundX, y: 0, width: width, height: height),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        private func reset() {
            timer?.invalidate()
            timer = nil
            preparation?.cancel()
            preparation = nil
            target = nil
            waitingForDestination = false
            settlement = nil
            right = nil
            origin = nil
            revealing = nil
            travel = 0
            needsDisplay = true
        }
    }
}
#endif
