# SwiftMVG · 录制与 Metal 提交

[主设计](DESIGN.md) · [共享值与坐标](../SwiftGraphicsCore/DESIGN.md) · [统一验收](../GraphicsContracts.md)

## SwiftMVG

```swift
// Module: SwiftMVG
import SwiftGraphicsCore
import Metal

public enum MVGError: Error {
    case invalidState, invalidGeometry, staleResource, unsupportedFeature, deviceMismatch
    case invalidTarget, capacityExceeded, busy, abandoned, gpuFailure
}
public enum MVGBlend: Sendable { case normal, multiply, screen, overlay, darken, lighten }
public enum MVGMask: Sendable { case alpha(ImageID), luminance(ImageID) }
public struct MVGLayer: Sendable {
    public init(bounds: Rect2D, opacity: Double, blend: MVGBlend = .normal,
        mask: MVGMask? = nil, isolated: Bool = true) throws { fatalError() }
}
public protocol MVGContext: AnyObject {
    var transform: Affine2D { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Affine2D) throws
    func clip(_ path: [PathElement2D], rule: FillRule) throws
    func beginLayer(_ layer: MVGLayer) throws
    func endLayer() throws
    func draw(path: [PathElement2D], paint: Paint) throws
    func draw(text: TextSnapshot, paint: Paint) throws
    func draw(image: ImageID, in frame: Rect2D) throws
    func draw(list: DisplayList, transform: Affine2D, opacity: Double) throws
}
public struct DisplayList: Sendable {
    public var bounds: Rect2D { fatalError() }
    public var resources: ResourceSnapshot { fatalError() }
    public var commandCount: Int { fatalError() }
}
public final class MVGRecorder: MVGContext {
    public init(bounds: Rect2D, resources: ResourceSnapshot) throws { fatalError() }
    public var transform: Affine2D { fatalError() }
    public func save() throws { fatalError() }
    public func restore() throws { fatalError() }
    public func concat(_ matrix: Affine2D) throws { fatalError() }
    public func clip(_ path: [PathElement2D], rule: FillRule) throws { fatalError() }
    public func beginLayer(_ layer: MVGLayer) throws { fatalError() }
    public func endLayer() throws { fatalError() }
    public func draw(path: [PathElement2D], paint: Paint) throws { fatalError() }
    public func draw(text: TextSnapshot, paint: Paint) throws { fatalError() }
    public func draw(image: ImageID, in frame: Rect2D) throws { fatalError() }
    public func draw(list: DisplayList, transform: Affine2D, opacity: Double) throws { fatalError() }
    public func finish() throws -> DisplayList { fatalError() }
}
public struct MVGBudget: Sendable {
    public let cpuBytes, gpuBytes, inFlight: Int
    public init(cpuBytes: Int, gpuBytes: Int, inFlight: Int) throws { fatalError() }
}
public enum MVGSampling: Sendable { case analytic, msaa4 }
public enum MVGTextMode: Sendable { case automatic, outlines, atlas }
public struct PixelRegion: Hashable, Sendable {
    public let x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) throws { fatalError() }
}
public struct RenderRequest: Sendable {
    public let pageToPixels: Affine2D
    public let region: PixelRegion
    public let sampling: MVGSampling
    public let text: MVGTextMode
    public let output: GraphicsSpace
    public init(pageToPixels: Affine2D, region: PixelRegion, sampling: MVGSampling = .analytic,
        text: MVGTextMode = .automatic, output: GraphicsSpace = .sRGB) throws { fatalError() }
}
public struct CompiledScene: Sendable {
    public var bounds: Rect2D { fatalError() }
    public func intersecting(_ bounds: Rect2D) throws -> [Int] { fatalError() }
}
public struct PreparedScene: Sendable {
    public var request: RenderRequest { fatalError() }
}
public struct RenderedTile: Sendable {
    public var region: PixelRegion { fatalError() }
    public var texture: any MTLTexture { fatalError() }
}
public protocol MVGTicket: Sendable {
    func cancel()
    func result() async throws -> RenderedTile
}
public struct MVGUsage: Sendable {
    public let cpuBytes, gpuBytes, peakCPUBytes, peakGPUBytes, inFlight: Int
}
public actor MVGRenderer {
    public init(device: any MTLDevice, budget: MVGBudget) throws { fatalError() }
    public func compile(_ list: DisplayList) async throws -> CompiledScene { fatalError() }
    public func prepare(_ scene: CompiledScene, request: RenderRequest) async throws -> PreparedScene { fatalError() }
    public func submit(_ prepared: PreparedScene, target: (any MTLTexture)? = nil)
        async throws -> any MVGTicket { fatalError() }
    public func render(_ scene: CompiledScene, request: RenderRequest) async throws -> RenderedTile { fatalError() }
    public func usage() -> MVGUsage { fatalError() }
    public func trim() { fatalError() }
}
```

1. 单任务录制，初始 CTM 为单位矩阵，concat 右乘。save 与图层分别配对，禁止跨层恢复。失败操作回滚。finish 仅成功一次，验证栈、子列表深度和传递资源。子列表保留各自的作用域。绘制仅使用文字快照的 runs 与 fonts，绝不按字符串重塑。颜色改变不重建行。图片蒙版映射到图层边界。
2. compile 构造保守墨迹索引，intersecting 按绘制序返回去重的零基命令序号。prepare 逆变换像素半开区域，保留祖先状态、裁剪、透明组与跨界采样，先以 Double 抵消瓦片原点。全页就是覆盖完整页框的请求。区域宽高为正，像素外扩只参与中间计算，不写到相邻瓦片。
3. submit 为唯一异步提交入口，内部按顺序编码和提交。render 等于 prepare、submit、result。准备结果绑定设备和渲染器。目标纹理必须同设备、区域等尺寸、单采样、允许 renderTarget，输出 sRGB 使用 bgra8Unorm，线性及 P3 使用 rgba16Float，预乘 alpha。MSAA 内部解析到单采样。其他色域或设备缺能力须明确拒绝。提交成功至终态调用方不得写目标，失败后的内容不可发布。
4. CPU 与 GPU 正预算分别计入编译、暂存、字形、纹理、离屏、MSAA 和在途资源，外部目标单列由宿主计费。按唯一驻留分配去重，先预留后分配。仅在语义安全的边界拆批，单个不可拆组超限报 capacityExceeded。在途满或暂时无可回收空间报 busy，不无限排队。trim 只淘汰无租约资源，峰值从创建开始累计。输出纹理只读，结果存活时禁止复用底层存储。
5. result 可多次等待同一终态。提交前取消释放预留；提交后取消只禁止发布，GPU 回调仍负责释放。cancel 幂等，与成功发布在同一状态机互斥，先到的终态获胜。调用任务取消传播给 render 自有票据。共享票据等待者取消只退出自身等待。GPU 失败不得返回成功结果。

## SVGMVGRenderer

```swift
// Module: SVGMVGRenderer
import SwiftGraphicsCore
import SwiftSVG
import SwiftMVG

public enum SVGRecorder {
    public static func record(_ scene: SVGScene) throws -> DisplayList { fatalError() }
}
```

独立 Target 预检全部定义与效果，用 scene.resources 录制临时列表，成功后作为子列表插入。失败丢弃整个临时列表，禁止在核心声明 draw(svg:)。不支持的滤镜、混合或非缩放描边必须报告 unsupportedFeature。
