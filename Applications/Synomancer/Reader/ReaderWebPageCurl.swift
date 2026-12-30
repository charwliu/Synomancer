import MetalKit

/// Both effects sample the same immutable page textures. Only the geometry differs.
@MainActor
final class ReaderTurnMetalView: MTKView, MTKViewDelegate {
    private struct Pipelines {
        let queue: any MTLCommandQueue
        let slide: any MTLRenderPipelineState
        #if os(iOS)
        let paper, shadow: any MTLRenderPipelineState
        let depth: any MTLDepthStencilState
        #endif

        @MainActor init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: ReaderTurnMetalView.shader, options: nil)
            else { return nil }
            func pipeline(_ vertex: String, _ fragment: String, blend: Bool = false) -> (any MTLRenderPipelineState)? {
                let spec = MTLRenderPipelineDescriptor()
                spec.vertexFunction = library.makeFunction(name: vertex)
                spec.fragmentFunction = library.makeFunction(name: fragment)
                #if os(iOS)
                spec.depthAttachmentPixelFormat = .depth32Float
                #endif
                let color = spec.colorAttachments[0]!
                color.pixelFormat = .bgra8Unorm
                color.isBlendingEnabled = blend
                color.sourceRGBBlendFactor = .sourceAlpha
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                return try? device.makeRenderPipelineState(descriptor: spec)
            }
            guard let slide = pipeline("flatVertex", "flatFragment") else { return nil }
            self.queue = queue
            self.slide = slide
            #if os(iOS)
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .lessEqual
            depth.isDepthWriteEnabled = true
            guard let paper = pipeline("paperVertex", "paperFragment"),
                  let shadow = pipeline("shadowVertex", "shadowFragment", blend: true),
                  let state = device.makeDepthStencilState(descriptor: depth) else { return nil }
            self.paper = paper
            self.shadow = shadow
            self.depth = state
            #endif
        }
    }

    private static let shared = Pipelines()
    private let pipelines: Pipelines
    private var source: ReaderTurnPage?
    var destination: ReaderTurnPage?
    private var shift: Float = 0
    #if os(iOS)
    private var mesh: ReaderPageCurlMesh?
    #endif

    static func prepare() { _ = shared }

    static func tune(_ link: CADisplayLink, maximum: Int) {
        let hz = Float(min(120, max(1, maximum)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
    }

    init?(page: ReaderTurnPage, frame: CGRect) {
        guard let pipelines = Self.shared, pipelines.queue.device.registryID == page.texture.device.registryID else { return nil }
        self.pipelines = pipelines
        source = page
        super.init(frame: frame, device: pipelines.queue.device)
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        #if os(iOS)
        depthStencilPixelFormat = .depth32Float
        depthStencilStorageMode = .memoryless
        isOpaque = false
        layer.isOpaque = false
        isUserInteractionEnabled = false
        #else
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.maximumDrawableCount = 2
        #endif
        isPaused = true
        enableSetNeedsDisplay = false
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func reuse(_ page: ReaderTurnPage, in bounds: CGRect) {
        frame = bounds
        source = page
        isHidden = false
    }

    func retire() {
        #if os(iOS)
        mesh = nil
        chrome = nil
        barScale = 1
        bodyUV = SIMD4(0, 0, 1, 1)
        #endif
        isHidden = true
        source = nil
        destination = nil
    }

    #if os(iOS)
    private var barScale: Float = 1
    private var chrome: (any MTLTexture)?
    private var bodyUV = SIMD4<Float>(0, 0, 1, 1)

    // The live Metal page stays on the GPU. Render the surrounding window
    // once into shared memory, packing the top and bottom bars for full-width pages.
    func prepareWindow(_ window: UIWindow, area: CGRect, body: CGRect) -> Bool {
        guard let device, let scene = window.windowScene else { return false }
        let scale = scene.screen.scale
        let width = Int((area.width * scale).rounded())
        let height = Int((area.height * scale).rounded())
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return false }
        let rect = body.offsetBy(dx: -area.minX, dy: -area.minY)
        bodyUV = SIMD4(Float(rect.minX / area.width), Float(rect.minY / area.height),
                       Float(rect.width / area.width), Float(rect.height / area.height))
        let packed = rect.minX <= 0 && rect.maxX >= area.width
        let top = max(0, min(height, Int((rect.minY * scale).rounded(.up))))
        let bottom = max(top, min(height, Int((rect.maxY * scale).rounded(.down))))
        let rows = packed ? top + height - bottom : height
        guard rows > 0 else { return true }
        let alignment = max(64, device.minimumLinearTextureAlignment(for: .bgra8Unorm))
        let stride = (width * 4 + alignment - 1) / alignment * alignment
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                            height: rows, mipmapped: false)
        spec.storageMode = .shared
        spec.usage = .shaderRead
        guard let buffer = device.makeBuffer(length: stride * rows, options: .storageModeShared),
              let texture = buffer.makeTexture(descriptor: spec, offset: 0, bytesPerRow: stride),
              let context = CGContext(data: buffer.contents(), width: width, height: rows, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return false }
        context.translateBy(x: 0, y: CGFloat(rows))
        context.scaleBy(x: scale, y: -scale)
        func capture(_ clip: CGRect, shift: CGFloat) {
            guard !clip.isEmpty else { return }
            context.saveGState()
            context.clip(to: clip)
            context.translateBy(x: -area.minX, y: -area.minY - shift)
            window.layer.render(in: context)
            context.restoreGState()
        }
        if packed {
            capture(CGRect(x: 0, y: 0, width: area.width, height: CGFloat(top) / scale), shift: 0)
            capture(CGRect(x: 0, y: CGFloat(top) / scale, width: area.width, height: CGFloat(height - bottom) / scale),
                    shift: CGFloat(bottom - top) / scale)
        } else {
            context.addRect(CGRect(origin: .zero, size: area.size))
            context.addRect(rect)
            context.clip(using: .evenOdd)
            capture(CGRect(origin: .zero, size: area.size), shift: 0)
        }
        context.flush()
        barScale = Float(height) / Float(rows)
        chrome = texture
        return true
    }

    func present(_ mesh: ReaderPageCurlMesh) {
        self.mesh = mesh
        draw()
    }
    #else
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func slide(by distance: CGFloat) {
        guard bounds.width > 0 else { return }
        let scale = window?.backingScaleFactor ?? 1
        shift = Float((distance * scale).rounded() / (bounds.width * scale))
        draw()
    }
    #endif

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let source, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let command = pipelines.queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        func bind(_ page: ReaderTurnPage) {
            var region = page.region, paper = page.paper
            encoder.setFragmentTexture(page.texture, index: 0)
            var paired: UInt32 = page.rightTexture == nil ? 0 : 1
            encoder.setFragmentTexture(page.rightTexture ?? page.texture, index: 2)
            encoder.setFragmentBytes(&paired, length: MemoryLayout<UInt32>.size, index: 4)
            encoder.setFragmentBytes(&paper, length: MemoryLayout.size(ofValue: paper), index: 0)
            encoder.setFragmentBytes(&region, length: MemoryLayout.size(ofValue: region), index: 1)
        }
        func flat(_ page: ReaderTurnPage, offset: Float) {
            var position = offset
            encoder.setRenderPipelineState(pipelines.slide)
            encoder.setVertexBytes(&position, length: MemoryLayout<Float>.stride, index: 0)
            bind(page)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        #if os(iOS)
        if let destination {
            // The live controls behind the curl remain visible while dragging.
            let w = Double(drawable.texture.width), h = Double(drawable.texture.height)
            encoder.setViewport(MTLViewport(originX: w * Double(bodyUV.x), originY: h * Double(bodyUV.y),
                                            width: w * Double(bodyUV.z), height: h * Double(bodyUV.w), znear: 0, zfar: 1))
            flat(destination, offset: 0)
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: w, height: h, znear: 0, zfar: 1))
        }
        if let mesh, !mesh.vertices.isEmpty, let buffer = mesh.vertices.withUnsafeBytes({ bytes in
            bytes.baseAddress.flatMap { pipelines.queue.device.makeBuffer(bytes: $0, length: bytes.count) }
        }) {
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setRenderPipelineState(pipelines.shadow)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count)
            encoder.setRenderPipelineState(pipelines.paper)
            encoder.setDepthStencilState(pipelines.depth)
            bind(source)
            var body = bodyUV
            encoder.setFragmentBytes(&body, length: MemoryLayout.size(ofValue: body), index: 2)
            encoder.setFragmentTexture(chrome ?? source.texture, index: 1)
            var aspect = barScale
            encoder.setFragmentBytes(&aspect, length: MemoryLayout<Float>.size, index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count)
        }
        #else
        if let destination { flat(destination, offset: 0) }
        flat(source, offset: shift)
        #endif
        encoder.endEncoding()
        command.addCompletedHandler { [front = source.lease, back = destination?.lease] _ in
            withExtendedLifetime((front, back)) {}
        }
        command.present(drawable)
        command.commit()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Flat { float4 position [[position]]; float2 uv; };
    vertex Flat flatVertex(uint i [[vertex_id]], constant float &offset [[buffer(0)]]) {
        float2 uv = float2(i & 1, i >> 1);
        return {float4(2 * (uv.x + offset) - 1, 1 - 2 * uv.y, 0, 1), uv};
    }
    float4 readPage(texture2d<float> page, texture2d<float> second, uint paired, float2 uv, float4 region, float4 paper) {
        float2 coord = (uv - region.xy) / region.zw;
        constexpr sampler pixel(filter::linear, address::clamp_to_edge);
        if (any(coord < 0) || any(coord > 1)) return paper;
        if (!paired) return page.sample(pixel, coord);
        coord.x *= 2;
        return coord.x < 1 ? page.sample(pixel, coord) : second.sample(pixel, coord - float2(1, 0));
    }
    fragment float4 flatFragment(Flat in [[stage_in]], texture2d<float> page [[texture(0)]],
                                  texture2d<float> second [[texture(2)]], constant uint &paired [[buffer(4)]],
                                  constant float4 &paper [[buffer(0)]], constant float4 &region [[buffer(1)]]) {
        return readPage(page, second, paired, in.uv, region, paper);
    }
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
                                  texture2d<float> second [[texture(2)]], constant uint &paired [[buffer(4)]],
                                  constant float4 &backside [[buffer(0)]], constant float4 &region [[buffer(1)]],
                                  texture2d<float> chrome [[texture(1)]], constant float4 &body [[buffer(2)]],
                                  constant float &ratio [[buffer(3)]]) {
        float2 local = (in.uv - body.xy) / body.zw;
        float3 color;
        if (all(local >= 0) && all(local <= 1)) {
            color = readPage(paper, second, paired, local, region, backside).rgb;
        } else {
            constexpr sampler pixel(filter::linear, address::clamp_to_edge);
            float2 uv = in.uv;
            if (ratio > 1) {
                uv.y = local.y < 0 ? uv.y * ratio : 1 - (1 - uv.y) * ratio;
            }
            float4 bar = chrome.sample(pixel, uv);
            color = bar.rgb + backside.rgb * (1 - bar.a);
        }
        if (in.normal < 0) color = mix(backside.rgb, color, 0.36);
        float curvature = sqrt(saturate(1 - in.normal * in.normal));
        return float4(color * (1 - 0.26 * curvature), 1);
    }
    fragment float4 shadowFragment(Varying in [[stage_in]]) {
        return float4(0, 0, 0, 0.28 * smoothstep(0.0, 0.07, in.elevation));
    }
    """
}
