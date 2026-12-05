#if os(iOS)
import MetalKit
import SwiftUI
import UIKit

/// Handles drags that start on the sheet itself. Ordinary swipes and button taps keep their own routes.
struct ReaderInteractivePageCurl: UIViewRepresentable {
    let scene: ReaderPageTurnScene?
    let canTurn: (Bool) -> Bool
    let destination: (Bool) async -> ReaderPageTurnDestination?

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.configure(scene, canTurn: canTurn, destination: destination)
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
            addSubview(underneath)
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.addTarget(self, action: #selector(didPan))
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if pan.view !== window {
                pan.view?.removeGestureRecognizer(pan)
                window?.addGestureRecognizer(pan)
            }
            if window == nil { reset() }
        }

        func configure(_ next: ReaderPageTurnScene?, canTurn: @escaping (Bool) -> Bool,
                       destination: @escaping (Bool) async -> ReaderPageTurnDestination?) {
            if scene?.identity != next?.identity || scene?.viewport != next?.viewport { reset() }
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

        @objc private func didPan() {
            switch pan.state {
            case .began:
                guard let candidate, let scene, let shot = scene.snapshot(),
                      let renderer = ReaderCurlMetalSurface(paper: scene.paperColor, image: shot, frame: bounds) else { return }
                grab = candidate
                underneath.frame = bounds
                underneath.backgroundColor = UIColor(cgColor: scene.paperColor)
                underneath.isHidden = false
                renderer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(renderer)
                self.renderer = renderer
                frame(at: pan.location(in: self))
                preparing = Task { [weak self] in
                    guard let self else { return }
                    let next = await destination?(candidate.right)
                    guard !Task.isCancelled, grab != nil else { return }
                    target = next
                    if let snapshot = next?.scene.snapshot() { underneath.image = UIImage(cgImage: snapshot) }
                    preparing = nil
                    if pendingCompletion { settle(commit: next != nil) }
                }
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
            renderer.present(ReaderPageCurlMesh(viewport: scene.viewport, paper: scene.paper, anchor: grab.origin, touch: point))
        }

        private func settle(commit: Bool) {
            guard let grab, settlement == nil else { if self.grab == nil { reset() }; return }
            pendingCompletion = false
            let endpoint = commit
                ? CGPoint(x: grab.right ? -bounds.width * 1.25 : bounds.width * 2.25, y: grab.origin.y)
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
