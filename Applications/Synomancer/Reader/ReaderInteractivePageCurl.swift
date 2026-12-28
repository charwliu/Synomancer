#if os(iOS)
import MetalKit
import SwiftUI
import UIKit

/// Handles drags that start on the sheet itself. Ordinary swipes and button taps keep their own routes.
struct ReaderInteractivePageCurl: UIViewRepresentable {
    let scene: ReaderMetalTurnScene?
    let canTurn: (Bool) -> Bool
    let configureCommands: (((Bool, EBookSession.TurnSource) -> Bool)?) -> Void
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.configure(scene, canTurn: canTurn, destination: destination)
        configureCommands(scene == nil ? nil : { [weak surface] right, source in
            surface?.turn(right, source: source) ?? false
        })
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        private struct Grab {
            let origin: CGPoint
            let right: Bool
        }

        private struct Settlement {
            let from: CGPoint
            let to: CGPoint
            let commit: Bool
            var start: CFTimeInterval?
        }

        private let pan = UIPanGestureRecognizer()
        private var revealingLivePage = false
        private var scene: ReaderMetalTurnScene?
        private var canTurn: ((Bool) -> Bool)?
        private var destination: ((Bool) async -> ReaderPageTurnDestination?)?
        private var candidate: Grab?
        private var grab: Grab?
        private var finger = CGPoint.zero
        private var renderer: ReaderTurnMetalView?
        private var preparing: Task<Void, Never>?
        private var target: ReaderPageTurnDestination?
        private var pendingCompletion = false
        private var settlement: Settlement?
        private var clock: CADisplayLink?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.addTarget(self, action: #selector(didPan))
        }

        required init?(coder: NSCoder) { nil }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow !== window {
                reset()
                renderer?.removeFromSuperview()
                renderer = nil
            }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if pan.view !== window {
                pan.view?.removeGestureRecognizer(pan)
                window?.addGestureRecognizer(pan)
            }

        }

        func configure(_ next: ReaderMetalTurnScene?, canTurn: @escaping (Bool) -> Bool,
                       destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if revealingLivePage && next == nil { return }
            if (!revealingLivePage && scene?.identity != next?.identity) || scene?.viewport != next?.viewport
                || next == nil { reset() }
            scene = next
            self.canTurn = canTurn
            self.destination = destination
            if next != nil { ReaderTurnMetalView.prepare() }
            pan.isEnabled = next != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            candidate = nil
            guard touch.type == .direct, !UIAccessibility.isReduceMotionEnabled, let scene, window != nil,
                  grab == nil, settlement == nil, !isHidden else { return false }
            let point = touch.location(in: self)
            let paper = scene.paper
            guard bounds.contains(point), (paper.minY...paper.maxY).contains(point.y) else { return false }
            let right = point.x >= paper.midX
            let edge = right ? paper.maxX : paper.minX
            guard abs(edge - point.x) <= 18, canTurn?(right) == true else { return false }
            candidate = Grab(origin: CGPoint(x: edge, y: point.y), right: right)
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard candidate != nil, otherGestureRecognizer is UISwipeGestureRecognizer, let view = otherGestureRecognizer.view,
                  view.window === window else { return false }
            return bounds.intersects(convert(view.bounds, from: view))
        }

        func turn(_ right: Bool, source: EBookSession.TurnSource) -> Bool {
            if grab != nil {
                guard revealingLivePage else { return true }
                reset()
                return false
            }
            guard let scene, canTurn?(right) == true else { return false }
            let edge = CGPoint(x: right ? scene.paper.maxX : scene.paper.minX, y: scene.paper.maxY * 0.9)
            // The session already resolves commands and promotes prefetched
            // pages. Only a reversible drag needs a second preview renderer.
            guard begin(Grab(origin: edge, right: right), source: source) else { return false }
            revealingLivePage = true
            settle(commit: true)
            return false
        }

        private func begin(_ candidate: Grab, source: EBookSession.TurnSource?) -> Bool {
            let command = source != nil
            guard let scene, window != nil, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled else { return false }
            if let renderer {
                renderer.reuse(scene.page, in: bounds)
            } else {
                guard let view = ReaderTurnMetalView(page: scene.page, frame: bounds) else { return false }
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(view)
                renderer = view
            }
            grab = candidate
            if command {
                // Commit the leading edge before navigation replaces the live
                // surface. Otherwise the first drawable can be coalesced away.
                let inset: CGFloat = candidate.right ? -2 : 2
                frame(at: CGPoint(x: candidate.origin.x + inset, y: candidate.origin.y))
                CATransaction.flush()
                return true
            }
            frame(at: pan.location(in: self))
            preparing = Task { [weak self] in
                guard let self else { return }
                let next = await destination?(candidate.right)
                guard !Task.isCancelled, grab != nil else { return }
                preparing = nil
                guard let next else { reset(); return }
                target = next
                renderer?.destination = next.scene.page
                frame(at: finger)
                if pendingCompletion { settle(commit: true) }
            }
            return true
        }

        @objc private func didPan() {
            switch pan.state {
            case .began:
                if let candidate { _ = begin(candidate, source: nil) }
            case .changed:
                frame(at: pan.location(in: self))
            case .ended:
                frame(at: pan.location(in: self))
                guard let grab, let scene else { reset(); return }
                let sign: CGFloat = grab.right ? -1 : 1
                let distance = sign * (finger.x - grab.origin.x)
                let velocity = sign * pan.velocity(in: self).x
                let commit = ReaderPageTurnMotion.completes(distance: distance, velocity: velocity, width: scene.paper.width)
                if commit, preparing != nil { pendingCompletion = true }
                else { settle(commit: commit && target != nil) }
            case .cancelled, .failed:
                settle(commit: false)
            default:
                break
            }
        }

        private func frame(at point: CGPoint) {
            guard let renderer, let scene, let grab else { return }
            finger = point
            let paper = scene.paper
            renderer.present(ReaderPageCurlMesh(viewport: bounds.size, paper: paper, anchor: grab.origin, touch: point))
        }

        private func settle(commit: Bool) {
            guard let grab, settlement == nil else { if self.grab == nil { reset() }; return }
            pendingCompletion = false
            let endpoint = commit
                ? CGPoint(x: grab.right ? -bounds.width * 1.25 : bounds.width * 2.25, y: grab.origin.y)
                : grab.origin
            settlement = Settlement(from: finger, to: endpoint, commit: commit)
            let link = CADisplayLink(target: self, selector: #selector(animate(_:)))
            ReaderTurnMetalView.tune(link, maximum: window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
            clock = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func animate(_ link: CADisplayLink) {
            guard var settlement else { reset(); return }
            if settlement.start == nil {
                settlement.start = link.timestamp
                self.settlement = settlement
            }
            let progress = min(1, (link.targetTimestamp - (settlement.start ?? link.timestamp)) / (settlement.commit ? 0.25 : 0.20))
            if progress >= 1, revealingLivePage {
                reset()
                return
            }
            let eased = 1 - pow(1 - progress, 3)
            frame(at: CGPoint(x: settlement.from.x + (settlement.to.x - settlement.from.x) * eased,
                              y: settlement.from.y + (settlement.to.y - settlement.from.y) * eased))
            if progress >= 1 {
                clock?.invalidate()
                clock = nil
                let source = scene?.identity
                if settlement.commit, target?.commit() == true {
                    // The prepared page now owns the reading position. Keep its preview until SwiftUI lays it out.
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(100))
                        if self?.scene?.identity == source { self?.reset() }
                    }
                } else { reset() }
            }
        }

        private func reset() {
            clock?.invalidate()
            clock = nil
            preparing?.cancel()
            preparing = nil
            target = nil
            pendingCompletion = false
            settlement = nil
            candidate = nil
            grab = nil
            renderer?.retire()
            revealingLivePage = false
        }
    }
}
#endif
