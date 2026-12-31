import GraphicsCore
import Metal

public struct MVGBudget: Sendable {
    public let cpuBytes, gpuBytes, inFlight: Int
    let maxRetries: Int

    public init(cpuBytes: Int, gpuBytes: Int, inFlight: Int) throws {
        guard cpuBytes > 0, gpuBytes > 0, inFlight > 0 else { throw MVGError.invalidState }
        self.cpuBytes = cpuBytes
        self.gpuBytes = gpuBytes
        self.inFlight = inFlight
        maxRetries = 6
    }

    init(gpuBytes: Int, inFlight: Int, maxRetries: Int) {
        cpuBytes = 256 << 20
        self.gpuBytes = gpuBytes
        self.inFlight = inFlight
        self.maxRetries = maxRetries
    }
}

public enum MVGSampling: Sendable { case analytic, msaa4 }
public enum MVGTextMode: Sendable { case automatic, outlines, atlas }

public struct PixelRegion: Hashable, Sendable {
    public let x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) throws {
        guard width > 0, height > 0, x <= Int.max - width, y <= Int.max - height,
              Double(exactly: x) != nil, Double(exactly: y) != nil,
              Double(exactly: x + width) != nil, Double(exactly: y + height) != nil
        else { throw MVGError.invalidGeometry }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct RenderRequest: Sendable {
    public let pageToPixels: Affine2D
    public let region: PixelRegion
    public let sampling: MVGSampling
    public let text: MVGTextMode
    public let output: ColorSpace
    enum PageAtlas: Sendable { case outlines, quarterPixelOutlines, pageLocal, singleSample }
    let pageAtlas: PageAtlas?

    public init(pageToPixels: Affine2D, region: PixelRegion, sampling: MVGSampling = .analytic,
                text: MVGTextMode = .automatic, output: ColorSpace = .sRGB) throws {
        try self.init(pageToPixels: pageToPixels, region: region, sampling: sampling, text: text,
                      output: output, pageAtlas: nil)
    }

    /// Rasterize positioned outline glyphs into the atlas without native font lookup.
    @_spi(EBook) public static func outlinePage(pageToPixels: Affine2D, region: PixelRegion, quantize: Bool = false) throws -> RenderRequest {
        try RenderRequest(pageToPixels: pageToPixels, region: region, sampling: .analytic, text: .atlas,
                          output: .sRGB, pageAtlas: quantize ? .quarterPixelOutlines : .outlines)
    }

    /// The caller retains the prepared viewport. Glyphs are local to this
    /// recording and do not need a second CPU atlas cache between submissions.
    @_spi(PDFReplay) public static func pdfPage(pageToPixels: Affine2D, region: PixelRegion,
                                         antialias: Bool = true) throws -> RenderRequest {
        try RenderRequest(pageToPixels: pageToPixels, region: region, sampling: .analytic,
                          text: antialias ? .atlas : .outlines, output: .sRGB,
                          pageAtlas: antialias ? .pageLocal : .singleSample)
    }

    private init(pageToPixels: Affine2D, region: PixelRegion, sampling: MVGSampling,
                 text: MVGTextMode, output: ColorSpace, pageAtlas: PageAtlas?) throws {
        self.pageToPixels = try pageToPixels.checked()
        self.region = region
        self.sampling = sampling
        self.text = text
        self.pageAtlas = pageAtlas
        if case .icc = output { throw MVGError.unsupportedFeature }
        self.output = output
    }

    var format: MTLPixelFormat { output == .sRGB ? .bgra8Unorm : .rgba16Float }

    func options() throws -> RenderOptions {
        let area = PixelRect(x: 0, y: 0, width: region.width, height: region.height)
        let shift = Affine2D(translationX: -Double(region.x), y: -Double(region.y))
        let mode: TextRasterization
        if pageAtlas == .pageLocal {
            mode = .pageLocalAtlas
        } else if pageAtlas == .quarterPixelOutlines {
            mode = .quarterPixelAtlas
        } else {
            mode = switch text {
            case .automatic: .automatic
            case .outlines: .outline
            case .atlas: .glyphAtlas
            }
        }
        let aa: CoverageSampling = pageAtlas == .singleSample ? .singleSample : (sampling == .analytic ? .area : .msaa4)
        var options = try RenderOptions(canvas: area, pageToPixels: shift.compose(pageToPixels), region: area,
                                        antialiasing: aa, textRasterization: mode)
        options.gridOffset = SIMD2(RenderOptions.gridCoordinate(region.x), RenderOptions.gridCoordinate(region.y))
        return options
    }
}

extension CompiledScene {
    public func intersecting(_ bounds: Rect2D) throws -> [Int] {
        guard bounds.validMVGRect else { throw MVGError.invalidGeometry }
        guard let plan = storage as? PagePlan else { throw MVGError.invalidState }
        let hits = try plan.spatial.query(bounds).commands
        // Mask lowering replaces the group body with one effect. Report its
        // original command span conservatively; never expose synthetic ends.
        if let ranges = plan.recording.sourceRanges {
            return hits.flatMap { ranges[$0].clamped(to: 0..<plan.commandCount) }
        }
        return hits.filter { $0 < plan.commandCount }
    }
}

public struct PreparedScene: Sendable {
    public let request: RenderRequest
    let work: PreparedWork
    let owner: ResourcePool
}

public struct RenderedTile: Sendable {
    public let region: PixelRegion
    let output: PageOutput
    public var texture: any MTLTexture { output.texture }
}

public protocol MVGTicket: Sendable {
    func cancel()
    func result() async throws -> RenderedTile
}

public struct MVGUsage: Sendable {
    public let cpuBytes, gpuBytes, peakCPUBytes, peakGPUBytes, inFlight: Int
}
