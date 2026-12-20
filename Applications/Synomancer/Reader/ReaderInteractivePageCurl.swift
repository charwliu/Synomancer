#if os(iOS)
import MetalKit
import SwiftUI
import UIKit

/// Handles drags that start on the sheet itself. Ordinary swipes and button taps keep their own routes.
struct ReaderInteractivePageCurl: UIViewRepresentable {
    let scene: ReaderPageTurnScene?
    let windowTurn: Bool
    let canTurn: (Bool) -> Bool
    let configureCommands: (((Bool, ReaderEPUBSession.TurnSource) -> Bool)?) -> Void
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.configure(scene, windowTurn: windowTurn, canTurn: canTurn, destination: destination)
        configureCommands(scene == nil || !windowTurn ? nil : { [weak surface] right, source in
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
        private let underneath = UIImageView()
        private var windowTurn = false
        private var windowImage: CGImage?
        private var revealingLivePage = false
        private var canvas: UIView { windowImage != nil ? (window ?? self) : self }
        private var scene: ReaderPageTurnScene?
        private var canTurn: ((Bool) -> Bool)?
        private var destination: ((Bool) async -> ReaderPageTurnDestination?)?
        private var candidate: Grab?
        private var grab: Grab?
        private var finger = CGPoint.zero
        private var renderer: ReaderCurlMetalSurface?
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
            underneath.contentMode = .scaleToFill
            underneath.isHidden = true
            underneath.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            underneath.isUserInteractionEnabled = false
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.addTarget(self, action: #selector(didPan))
        }

        required init?(coder: NSCoder) { nil }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow !== window { reset() }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if pan.view !== window {
                pan.view?.removeGestureRecognizer(pan)
                window?.addGestureRecognizer(pan)
            }

        }

        func configure(_ next: ReaderPageTurnScene?, windowTurn: Bool, canTurn: @escaping (Bool) -> Bool,
                       destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if (!revealingLivePage && scene?.identity != next?.identity) || scene?.viewport != next?.viewport
                || self.windowTurn != windowTurn || next == nil { reset() }
            self.windowTurn = windowTurn
            scene = next
            self.canTurn = canTurn
            self.destination = destination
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

        func turn(_ right: Bool, source: ReaderEPUBSession.TurnSource) -> Bool {
            if grab != nil { return true }
            guard windowTurn, let scene, canTurn?(right) == true else { return false }
            let edge = CGPoint(x: right ? scene.paper.maxX : scene.paper.minX, y: scene.paper.maxY * 0.9)
            return begin(Grab(origin: edge, right: right), source: source)
        }

        private func begin(_ candidate: Grab, source: ReaderEPUBSession.TurnSource?) -> Bool {
            let command = source != nil
            guard let scene, let window, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled else { return false }
            let scale = traitCollection.displayScale
            let host: UIView = windowTurn ? window : self
            let area = host.bounds
            let origin = ReaderPageTurnMotion.pixelAligned(convert(bounds, to: host).origin, scale: scale)
            let shot: CGImage?
            if windowTurn {
                let format = UIGraphicsImageRendererFormat()
                format.opaque = true
                format.preferredRange = .standard
                format.scale = scale
                var captured = false
                let image = UIGraphicsImageRenderer(bounds: area, format: format).image { _ in
                    captured = window.drawHierarchy(in: area, afterScreenUpdates: false)
                }
                shot = captured ? image.cgImage : nil
            } else {
                shot = scene.snapshot(scale: scale)
            }
            guard let shot, let renderer = ReaderCurlMetalSurface(paper: scene.paperColor, image: shot, frame: area)
            else { return false }
            // Edge taps fold horizontally, so the header never crosses into the body.
            // Leave it live while the full-window mesh turns. Drags can fold diagonally.
            if source == .edgeTap, windowTurn {
                renderer.fixedHeaderHeight = origin.y - area.minY
            }
            windowImage = windowTurn ? shot : nil
            let edge = windowTurn ? CGPoint(x: candidate.right ? area.maxX : area.minX, y: candidate.origin.y + origin.y)
                                  : candidate.origin
            grab = Grab(origin: edge, right: candidate.right)
            underneath.frame = area
            underneath.backgroundColor = UIColor(cgColor: scene.paperColor)
            underneath.image = UIImage(cgImage: shot, scale: scale, orientation: .up)
            underneath.isHidden = false
            host.addSubview(underneath)
            renderer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(renderer)
            self.renderer = renderer
            frame(at: command ? edge : pan.location(in: host))
            preparing = Task { [weak self] in
                guard let self else { return }
                let next = await destination?(candidate.right)
                guard !Task.isCancelled, grab != nil else { return }
                preparing = nil
                guard let next else { reset(); return }
                if command {
                    revealingLivePage = true
                    guard next.commit() else { reset(); return }
                    settle(commit: true)
                } else {
                    let prepared = windowImage.map {
                        next.scene.framed(in: $0, size: area.size, pageOrigin: origin)
                    } ?? next.scene
                    guard let image = prepared.snapshot(scale: scale) else { reset(); return }
                    target = next
                    underneath.image = UIImage(cgImage: image, scale: scale, orientation: .up)
                    if pendingCompletion { settle(commit: true) }
                }
            }
            return true
        }

        @objc private func didPan() {
            switch pan.state {
            case .began:
                if let candidate { _ = begin(candidate, source: nil) }
            case .changed:
                frame(at: pan.location(in: canvas))
            case .ended:
                frame(at: pan.location(in: canvas))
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
            let paper = windowImage == nil ? scene.paper : canvas.bounds
            renderer.present(ReaderPageCurlMesh(viewport: canvas.bounds.size, paper: paper, anchor: grab.origin, touch: point))
        }

        private func settle(commit: Bool) {
            guard let grab, settlement == nil else { if self.grab == nil { reset() }; return }
            pendingCompletion = false
            let endpoint = commit
                ? CGPoint(x: grab.right ? -canvas.bounds.width * 1.25 : canvas.bounds.width * 2.25, y: grab.origin.y)
                : grab.origin
            settlement = Settlement(from: finger, to: endpoint, commit: commit)
            let link = CADisplayLink(target: self, selector: #selector(animate(_:)))
            clock = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func animate(_ link: CADisplayLink) {
            guard var settlement else { reset(); return }
            if settlement.start == nil {
                settlement.start = link.timestamp
                self.settlement = settlement
            }
            if revealingLivePage { underneath.isHidden = true }
            let progress = min(1, (link.targetTimestamp - (settlement.start ?? link.timestamp)) / (settlement.commit ? 0.25 : 0.20))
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
            renderer?.removeFromSuperview()
            renderer = nil
            underneath.removeFromSuperview()
            windowImage = nil
            revealingLivePage = false
            underneath.image = nil
            underneath.isHidden = true
        }
    }
}

@MainActor
private final class ReaderCurlMetalSurface: MTKView, MTKViewDelegate {
    @MainActor
    private struct Pipelines {
        let device: any MTLDevice
        let queue: any MTLCommandQueue
        let paper: any MTLRenderPipelineState
        let shadow: any MTLRenderPipelineState
        let depth: any MTLDepthStencilState

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: ReaderCurlMetalSurface.shader, options: nil) else { return nil }
            func pipeline(_ vertex: String, _ fragment: String, blends: Bool) -> (any MTLRenderPipelineState)? {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: vertex)
                descriptor.fragmentFunction = library.makeFunction(name: fragment)
                let target = descriptor.colorAttachments[0]!
                target.pixelFormat = .bgra8Unorm
                target.isBlendingEnabled = blends
                target.sourceRGBBlendFactor = .sourceAlpha
                target.destinationRGBBlendFactor = .oneMinusSourceAlpha
                target.sourceAlphaBlendFactor = .one
                target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                descriptor.depthAttachmentPixelFormat = .depth32Float
                return try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .lessEqual
            depth.isDepthWriteEnabled = true
            guard let paper = pipeline("paperVertex", "paperFragment", blends: false),
                  let shadow = pipeline("shadowVertex", "shadowFragment", blends: true),
                  let depthState = device.makeDepthStencilState(descriptor: depth) else { return nil }
            self.device = device
            self.queue = queue
            self.paper = paper
            self.shadow = shadow
            self.depth = depthState
        }
    }

    private static let pipelines = Pipelines()
    private let pipelines: Pipelines
    private let texture: any MTLTexture
    private var backside: SIMD4<Float>
    private var mesh: ReaderPageCurlMesh?
    var fixedHeaderHeight: CGFloat = 0

    init?(paper: CGColor, image: CGImage, frame: CGRect) {
        guard let pipelines = Self.pipelines,
              let texture = try? MTKTextureLoader(device: pipelines.device).newTexture(cgImage: image,
                            options: [.origin: MTKTextureLoader.Origin.topLeft, .SRGB: false]) else { return nil }
        self.pipelines = pipelines
        self.texture = texture
        var red: CGFloat = 1, green: CGFloat = 1, blue: CGFloat = 1, alpha: CGFloat = 1
        UIColor(cgColor: paper).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        backside = SIMD4(Float(red), Float(green), Float(blue), 1)
        super.init(frame: frame, device: pipelines.device)
        self.colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .depth32Float
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        isOpaque = false
        layer.isOpaque = false
        isUserInteractionEnabled = false
        isPaused = true
        enableSetNeedsDisplay = true
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func present(_ mesh: ReaderPageCurlMesh) {
        self.mesh = mesh
        setNeedsDisplay()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let mesh, !mesh.vertices.isEmpty, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let buffer = mesh.vertices.withUnsafeBytes({ bytes in
                  bytes.baseAddress.flatMap { pipelines.device.makeBuffer(bytes: $0, length: bytes.count) }
              }), let command = pipelines.queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        if fixedHeaderHeight > 0, bounds.height > fixedHeaderHeight {
            let texture = drawable.texture
            let top = Int((fixedHeaderHeight * CGFloat(texture.height) / bounds.height).rounded())
            if top < texture.height {
                encoder.setScissorRect(MTLScissorRect(x: 0, y: top, width: texture.width, height: texture.height - top))
            }
        }
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setRenderPipelineState(pipelines.shadow)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count)
        encoder.setRenderPipelineState(pipelines.paper)
        encoder.setDepthStencilState(pipelines.depth)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&backside, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 positionAndNormal; float2 uv; };
    struct Varying { float4 position [[position]]; float2 uv; float normal; float elevation; };
    vertex Varying paperVertex(const device Vertex *mesh [[buffer(0)]], uint i [[vertex_id]]) {
        Vertex v = mesh[i];
        return { float4(v.positionAndNormal.xyz, 1), v.uv, v.positionAndNormal.w, 0.5 - v.positionAndNormal.z };
    }
    vertex Varying shadowVertex(const device Vertex *mesh [[buffer(0)]], uint i [[vertex_id]]) {
        Vertex v = mesh[i];
        float height = 0.5 - v.positionAndNormal.z;
        float2 offset = float2(0.45, -0.38) * height;
        return { float4(v.positionAndNormal.xy + offset, 0.9, 1), v.uv, v.positionAndNormal.w, height };
    }
    fragment float4 paperFragment(Varying in [[stage_in]], texture2d<float> paper [[texture(0)]],
                                  constant float4 &backside [[buffer(0)]]) {
        constexpr sampler pixel(filter::linear, address::clamp_to_edge);
        float3 color = paper.sample(pixel, in.uv).rgb;
        if (in.normal < 0) color = mix(backside.rgb, color, 0.36);
        float curvature = sqrt(saturate(1 - in.normal * in.normal));
        return float4(color * (1 - 0.26 * curvature), 1);
    }
    fragment float4 shadowFragment(Varying in [[stage_in]]) {
        return float4(0, 0, 0, 0.28 * smoothstep(0.0, 0.07, in.elevation));
    }
    """
}
#endif
