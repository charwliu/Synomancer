#if os(iOS)
import MetalKit
import SwiftUI
import UIKit

// Resolve the reader column directly in UIKit coordinates at the start of a turn.
// This includes the header and footer without capturing the adjacent AI panel.
@MainActor
final class ReaderCurlRegion {
    weak var view: UIView?

    func frame(in window: UIWindow) -> CGRect? {
        guard let view, view.window === window else { return nil }
        let frame = view.convert(view.bounds, to: window).intersection(window.bounds)
        guard !frame.isEmpty else { return nil }
        // The header extends under the status bar, outside the SwiftUI column's safe area.
        // Keep both side edges and the bottom edge clear of the AI panel.
        return CGRect(x: frame.minX, y: window.bounds.minY, width: frame.width,
                      height: frame.maxY - window.bounds.minY)
    }
}

extension EnvironmentValues {
    @Entry var readerCurlRegion: ReaderCurlRegion? = nil
}

struct ReaderCurlRegionMarker: UIViewRepresentable {
    let region: ReaderCurlRegion

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        region.view = view
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ view: UIView, context: Context) {
        region.view = view
    }
}

/// Handles drags that start on the sheet itself. Ordinary swipes and button taps keep their own routes.
struct ReaderInteractivePageCurl: UIViewRepresentable {
    let scene: ReaderMetalTurnScene?
    @Environment(\.readerCurlRegion) private var region
    @Environment(\.readerControls) private var controls
    let wholeWindow: Bool
    let canTurn: (Bool) -> Bool
    let configureCommands: (((Bool, EBookSession.TurnSource) -> Bool)?) -> Void
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.controls = controls
        surface.configure(scene, wholeWindow: wholeWindow, region: region, canTurn: canTurn, destination: destination)
        configureCommands(scene == nil ? nil : { [weak surface] right, source in
            surface?.turn(right, source: source) ?? false
        })
    }

    static func dismantleUIView(_ surface: Surface, coordinator: ()) {
        surface.reset()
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
        weak var controls: ReaderControls?
        private var restoreStatusBar: (() -> Void)?
        private var wholeWindow = false
        private var region: ReaderCurlRegion?
        private var hostBounds = CGRect.zero
        private var turnBounds = CGRect.zero
        private var turnPaper = CGRect.zero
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

        func configure(_ next: ReaderMetalTurnScene?, wholeWindow: Bool, region: ReaderCurlRegion?,
                       canTurn: @escaping (Bool) -> Bool,
                       destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if self.wholeWindow != wholeWindow || self.region !== region { reset() }
            self.region = region
            self.wholeWindow = wholeWindow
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
            let paper = wholeWindow ? bounds : scene.paper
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
            guard let scene, let window, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled else { return false }
            let host: UIView = wholeWindow ? window : self
            let body = convert(bounds, to: host)
            guard !body.isEmpty, host.bounds.intersects(body) else { return false }
            let area: CGRect
            if wholeWindow, let region {
                guard let frame = region.frame(in: window), frame.intersects(body) else { return false }
                area = frame
            } else {
                area = host.bounds
            }
            let view: ReaderTurnMetalView
            if let renderer {
                view = renderer
                view.reuse(scene.page, in: area)
            } else {
                guard let metal = ReaderTurnMetalView(page: scene.page, frame: area) else { return false }
                view = metal
                renderer = metal
            }
            if wholeWindow {
                guard view.prepareWindow(window, area: area, body: body) else { reset(); return false }
            }
            if wholeWindow, UIDevice.current.userInterfaceIdiom == .pad, let controls {
                let token = UUID()
                controls.activeEPUBCurl = token
                restoreStatusBar = { [weak controls] in
                    // reset() can run during updateUIView. A newer turn may already own the bar.
                    Task { @MainActor in
                        guard controls?.activeEPUBCurl == token else { return }
                        controls?.activeEPUBCurl = nil
                    }
                }
            }
            host.addSubview(view)
            hostBounds = host.bounds
            turnBounds = area
            turnPaper = wholeWindow ? CGRect(origin: .zero, size: area.size) : scene.paper
            let y = convert(candidate.origin, to: host).y - area.minY
            let edge = CGPoint(x: candidate.right ? turnPaper.maxX : turnPaper.minX, y: y)
            grab = Grab(origin: edge, right: candidate.right)
            if command {
                // Commit the leading edge before navigation replaces the live
                // surface. Otherwise the first drawable can be coalesced away.
                let inset: CGFloat = candidate.right ? -2 : 2
                frame(at: CGPoint(x: edge.x + inset, y: edge.y))
                CATransaction.flush()
                return true
            }
            frame(at: pan.location(in: renderer))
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
                frame(at: pan.location(in: renderer))
            case .ended:
                frame(at: pan.location(in: renderer))
                guard let grab else { reset(); return }
                let sign: CGFloat = grab.right ? -1 : 1
                let distance = sign * (finger.x - grab.origin.x)
                let velocity = sign * pan.velocity(in: self).x
                let commit = ReaderPageTurnMotion.completes(distance: distance, velocity: velocity, width: turnPaper.width)
                if commit, preparing != nil { pendingCompletion = true }
                else { settle(commit: commit && target != nil) }
            case .cancelled, .failed:
                settle(commit: false)
            default:
                break
            }
        }

        private func frame(at point: CGPoint) {
            guard let renderer, let grab else { return }
            guard renderer.superview?.bounds == hostBounds else { reset(); return }
            if wholeWindow, let region {
                guard let window, region.frame(in: window) == turnBounds else { reset(); return }
            }
            finger = point
            renderer.present(ReaderPageCurlMesh(viewport: turnBounds.size, paper: turnPaper, anchor: grab.origin, touch: point))
        }

        private func settle(commit: Bool) {
            guard let grab, settlement == nil else { if self.grab == nil { reset() }; return }
            pendingCompletion = false
            let endpoint = commit
                ? CGPoint(x: grab.right ? -turnBounds.width * 1.25 : turnBounds.width * 2.25, y: grab.origin.y)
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

        fileprivate func reset() {
            restoreStatusBar?()
            restoreStatusBar = nil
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
            renderer?.removeFromSuperview()
            revealingLivePage = false
        }
    }
}
#endif
