# SwiftMVG V1 绘制与渲染接口设计

**状态**　SwiftMVG V1 源代码接口已重新冻结。当前可用 API 见 [README](README.md)。第一阶段已实现整页记录、编译与 Metal 重放。第二阶段已支持空间索引、局部重放、异步提交、有序分批和 GPU 资源预算。第三阶段已实现 Core Text 字体桥、已有排版提取、轮廓缓存、字形图集与 Metal 实例绘制，第四阶段已接入静态 SVG 单页文档、CSS 背景、边框、渐变与文字装饰。PDF 和电子书阅读路径保持原状。

**版本边界**　第 2 至 5 节及第 7 节的 Swift 声明、坐标与文字语义、资源所有权、错误与提交规则构成 V1。第 6 节是宿主适配示例。内部存储、Target 拆分、性能调优参数、第四至七阶段的格式功能和应用策略允许独立演进。破坏调用方或协议实现方兼容性的改动需要新的主版本和迁移说明。新增可选能力使用独立细化协议或带默认实现的扩展。

**冻结验证**　保留既有声明，新增资源冻结与预算准入契约。第 7 节的 CoreTextFontBridge 可与资源冻结协议组合。使用 Swift 6 为 arm64 macOS 14 和 iOS 17 编译声明模块，外部客户端核对字体提取与记录器共享资源、宿主页面快照及 compile、prepare、encode 的调用。两端均拒绝外部直接构造 DisplayList、CompiledScene、PreparedScene、RenderedTile 和 EncodedRender。第 9 节的渲染与性能验收随实现分阶段执行。

**本轮冻结复核**　运行 [跨模块校验](../../Tests/verify-swiftebook-v1.py) 先单独编译当前包源码，再补入后续阶段声明检查跨模块客户端。另在 Mac 执行[资源与预算测试](../../Tests/SwiftMVGResourceTests.swift)。新增接口均独立于原协议的必选成员。合成提供者验证作用域、清单与生命周期，准入函数验证数值边界。记录器、整页与瓦片路径由包测试覆盖。调度队列及多帧 GPU 租约仍按第 9 节验收。

**接口文本基线**　按文档顺序提取第 2 至 5 节及第 7 节的九个 Swift 代码块，去掉围栏，保留各块末尾换行，以单个 LF 连接。UTF-8、LF 文本的 SHA-256 为 `2ef5c883d0210050f86a69b28558bbced976c82bcfe993de3e7e91ab50cf3c80`。文本变化时需复核兼容性，示例内部存储方式不属于公开接口。

**目标**　SVG、PDF 和 EPUB 共用绘制列表、文字资源、Metal 栅格化和呈现能力。EPUB 继续由阅读器解释 XHTML/CSS、排版和分页。每份布局只记录一次静态内容，选区和朗读跟随只更新受影响的动态内容。固定版式可以直接缩放，可重排章节在可用行宽等排版条件改变时重新布局。

| 阶段 | 对外能力 | 完成标志 |
| --- | --- | --- |
| 一 | 可组合绘制列表、定位字形、资源快照、整页请求 | 同一正文可跨任务重放，替换高亮后字形位置与绘制顺序不变 |
| 二 | 分层索引、独立文字策略、瓦片重放、异步 Metal 提交 | 局部更新复用正文，瓦片拼接正确，多帧在途时资源互不覆盖 |

先在现有 SwiftMVG 产品内实现。主机端用 Swift 6，GPU 端用 Metal。文档解析、PDFKit 交互、翻页调度和呈现不进入核心。后续拆分 Target 时，SVG 与 PDF 只依赖绘制、文字和资源接口，Metal 后端不依赖解析器。

## 1. 数据流和兼容性

```text
EPUB 章节 → Core Text 排版与分页 → 页面快照（绘制内容 + 独立交互映射）
SVG / PDF / EPUB 页面绘制内容 / 自定义绘制
    → MVGContext（由 MVGRecorder 实现）
    → finish() → DisplayList（页面坐标、资源快照、绘制顺序）
    → compile(list) → CompiledScene（路径、状态与空间索引）
    → prepare(compiled, options) → PreparedScene（设备、变换、区域、可见指令）
    → encode → Metal → 完成检查 → 可发布的纹理
```

- 保留 [Scene](Sources/SwiftMVG/Scene.swift) 和 [VectorRenderer](Sources/SwiftMVG/Renderer.swift) 的同步入口及其默认面积抗锯齿。调用方需更新本地包路径、产品依赖和 import 到 SwiftMVG，绘制调用保持不变。仅在瓦片局部化后复用旧 Encoding 和 Arena。旧 Float 场景不能反向恢复高精度输入。
- 新列表不持有窗口、解析器、文件句柄、Metal 纹理或按倍率展平的曲线。固定页以文档修订、页索引、裁剪框和固有方向标识。可重排页还要绑定章节与布局修订，详见第 6 节。仅改变显示倍率、滚动位置、画布底色或抗锯齿不会触发重新排版。
- Swift 片段按顺序组成可独立校验的接口模型，借用现有包的颜色、混合和枚举类型。输入值提供公开初始化器，首次接收该值的操作统一校验。其余有内部存储的结果类型只能由引擎产生。示意的内部载荷和闭包不限定实现布局。

## 2. 第一阶段 · 记录绘制

### 页面和资源

```swift
import Foundation
import CoreGraphics
import Metal
import SwiftMVG

public enum MVGError: Error, Sendable {
    case invalidGeometry, invalidState, invalidResource, missingGlyph
    case unsupportedFeature, deviceMismatch, invalidTarget, invalidSubmission
    case resourceBusy, staleResource, capacityExceeded, abandoned, gpuFailure
}

public typealias Point64 = SIMD2<Double>
public typealias Matrix64 = CGAffineTransform

public enum PathElement: Sendable {
    case move(Point64), line(Point64), quad(Point64, Point64)
    case cubic(Point64, Point64, Point64), close
}
public typealias Path64 = [PathElement]

public enum Brush: Sendable {
    case solid(RGBA)
    case linear(Gradient, from: Point64, to: Point64)
    case radial(Gradient, center: Point64, radius: Double)
    case sweep(Gradient, center: Point64, startRadians: Double, endRadians: Double)
    case image(ImageID, imageToUser: Matrix64, extend: Gradient.Extend)
}

public struct Stroke64: Sendable {
    public let width: Double
    public let join: Stroke.Join
    public let startCap: Stroke.Cap
    public let endCap: Stroke.Cap
    public let miterLimit: Double
    public let dash: [Double]
    public let phase: Double

    public init(
        width: Double, join: Stroke.Join, startCap: Stroke.Cap, endCap: Stroke.Cap,
        miterLimit: Double, dash: [Double], phase: Double
    ) {
        self.width = width
        self.join = join
        self.startCap = startCap
        self.endCap = endCap
        self.miterLimit = miterLimit
        self.dash = dash
        self.phase = phase
    }
}

public protocol MVGDocument: Sendable {
    var pageCount: Int { get }
    func page(at index: Int) async throws -> any MVGPage
}

public protocol MVGPage: Sendable {
    var bounds: CGRect { get }
    func displayList() async throws -> DisplayList
}

public struct DisplayList: Sendable {
    public let id: UUID
    public let bounds: CGRect
    public let commandCount: Int
    internal let storage: any Sendable
}

public struct CompiledScene: Sendable {
    public let listID: UUID
    public let bounds: CGRect
    internal let storage: any Sendable
}

public struct ImageID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}
public struct FontID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}
public struct MaskID: Hashable, Sendable {
    public let value: UUID

    public init(
        value: UUID
    ) {
        self.value = value
    }
}

public enum TextOrientation: Sendable {
    case horizontal, verticalRightToLeft, verticalLeftToRight
}

public enum TextDrawingMode: Sendable {
    case fill
    case stroke(Stroke64)
    case fillAndStroke(strokePaint: Brush, style: Stroke64)
}

public struct GlyphRun: Sendable {
    public let id: UUID
    public let font: FontID
    public let fontSize: Double
    public let glyphs: [UInt32]
    public let positions: [Point64]
    public let advances: [Point64]
    public let orientation: TextOrientation
    public let glyphTransforms: [Matrix64]?
    public let runToUser: Matrix64
    public let drawingMode: TextDrawingMode

    public init(
        id: UUID, font: FontID, fontSize: Double, glyphs: [UInt32], positions: [Point64],
        advances: [Point64], orientation: TextOrientation, glyphTransforms: [Matrix64]?,
        runToUser: Matrix64, drawingMode: TextDrawingMode
    ) {
        self.id = id
        self.font = font
        self.fontSize = fontSize
        self.glyphs = glyphs
        self.positions = positions
        self.advances = advances
        self.orientation = orientation
        self.glyphTransforms = glyphTransforms
        self.runToUser = runToUser
        self.drawingMode = drawingMode
    }
}

public struct GlyphBitmap: Sendable {
    public let image: ImageID
    public let boundsInEm: CGRect
    public let isColor: Bool

    public init(
        image: ImageID, boundsInEm: CGRect, isColor: Bool
    ) {
        self.image = image
        self.boundsInEm = boundsInEm
        self.isColor = isColor
    }
}

public protocol MVGResources: Sendable {
    func mask(_ id: MaskID) throws -> DisplayList
    func image(_ id: ImageID) throws -> CGImage
    func outline(font: FontID, glyph: UInt32) throws -> Path64?
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap?
}

public struct MVGResourceUse: Sendable, Equatable {
    public let images: Set<ImageID>
    public let fonts: Set<FontID>
    public let masks: Set<MaskID>

    public init(images: Set<ImageID> = [], fonts: Set<FontID> = [], masks: Set<MaskID> = []) {
        self.images = images
        self.fonts = fonts
        self.masks = masks
    }
}

public protocol MVGResourceSnapshot: MVGResources {
    var scopeID: UUID { get }
    var references: MVGResourceUse { get }
}

public protocol MVGResourceFreezing: MVGResources {
    var scopeID: UUID { get }
    func freeze(_ use: MVGResourceUse) throws -> any MVGResourceSnapshot
}

public extension MVGResourceFreezing {
    func checkedSnapshot(for use: MVGResourceUse) throws -> any MVGResourceSnapshot {
        let snapshot = try freeze(use)
        guard snapshot.scopeID == scopeID, snapshot.references == use else {
            throw MVGError.invalidResource
        }
        return snapshot
    }
}
```

DisplayList 由 finish 产生，内部载荷必须保留不可变命令、资源快照和子列表。CompiledScene 保留列表及可重放的编译数据。两者均无公开构造器，不接受仅提供边界和计数的外部对象。不同引擎实例可共享同一 V1 列表及无设备的编译结果。拒绝不兼容的内部编码版本，禁止根据调用方元数据猜测命令。

**MVGGeometry 精度契约**　在支持的 64 位 Apple 平台上，CGRect 与 Matrix64 使用 64 位 CGFloat。路径、画刷控制点、字形定位、线宽、包围盒、索引和矩阵运算均使用 Double 精度。quad 与 cubic 按控制点在前、终点在后排列。颜色、渐变归一化色标及透明度可用 Float。仅在 CPU 以双精度完成组合、保守裁切和瓦片原点抵消后才转换局部坐标到 Float。记录器不得先转旧 VectorPath、Paint 或 Transform。矩阵按列向量定义，A × B 表示先应用 B 再应用 A。

页索引从 0 开始，SVG 按单页处理。MVGDocument 表示页数已知的稳定分页结果。EPUB 按需分页期间直接交付已完成的页面快照，无需先求出全书 pageCount。适配器负责 PDF 页框、固有旋转、坐标翻转和 SVG 的 viewBox 映射。输出页面以左上为原点、向右向下为正。PDF 使用点，SVG 使用解析后的用户单位，EPUB 使用布局器给出的页面逻辑点。可变视口若触发 SVG 百分比布局重算，必须生成新列表。调用方仅需缩放时不重新排版。

资源 ID 标识不可变内容版本。finish 时固定资源提供者及所引用的图片和字体版本，验证 ID 可解析。允许以不可变字库数据延迟生成轮廓和位图，不能回读已关闭的 EPUB 或 PDF。资源提供者负责并发安全，禁止共享仍会被修改的图片数据。FontID 区分字体文件修订、字体面、可变轴与合成样式。字体回退后按实际字体分 run。

#### finish 的原子资源快照

1. 记录器先校验状态栈与嵌套深度，收集本级所有命令直接引用的图片、字体和遮罩，包含图案、文字描边画刷及被裁掉的命令。按类型去重。子列表和遮罩列表保留自己的快照，禁止把不同作用域的同名 ID 展平到父表。按列表身份在当前递归路径检测环，重复放置合法。
2. 对实现 MVGResourceFreezing 的提供者调用一次 checkedSnapshot。scopeID 在一次打开内稳定，字体桥与冻结器共用该值。references 精确列出直接引用。冻结器在同一版本下解析并固定全部依赖，返回前验证每项可用。checkedSnapshot 只检查作用域与清单，实际内容和延迟资源由提供者保证。只实现原 MVGResources 的提供者仍可使用，前提是它本身符合原有不可变持有约定。记录器强持有该提供者并验证直接引用，无法保证独立重放时须先生成自持副本或拒绝封存。
3. 图片保留不可变像素或独立数据副本，遮罩固定已封存列表。字体固定实际字面、轴及轮廓或位图所需数据。延迟 bitmap 返回的 ImageID 由同一快照的 image 解析，属于字体的传递依赖，无需改写直接清单。缓存淘汰后仍须能从固定数据重建。禁止依赖原文件、活跃布局、可变注册表或关闭后的回调。
4. 冻结与关闭在资源域内串行决定归属。冻结先取得完整租约则允许成功，关闭先发生且无法取得资源则抛 invalidResource。缺失字形遵循 missingGlyph 规则。任何失败都释放本次临时引用，不发布半成品，记录器保留原命令。成功后一次封存。列表、编译结果、准备结果和在途命令沿依赖链持有各自所需资源，最后一个消费者释放后才归还。CPU 数据与设备缓存分别记账，同一分配只计一次。

**GlyphRun 的唯一定位规则**

- glyphs、positions、advances 按视觉绘制顺序等长，逐字形变换允许为空，否则必须等长。fontSize 为有限正数。位置为相对 run 原点的绝对偏移，单位为页面逻辑单位。advances 供度量使用，重放时不能再累加。结合符允许零推进，双向文字的位置不必单调。
- 资源轮廓以 1 em 归一化，原点为字形基线，Y 向下。对第 i 个字形依次应用字号缩放、可选局部变换、positions[i] 平移、runToUser、当前 CTM 和 pageToPixels。runToUser 映射到当前列表的用户空间，嵌套列表仍受父变换控制。orientation 仅提供书写方向，禁止再隐式旋转。适配器只做一次坐标翻转。
- outline 返回 nil 表示无轮廓，空路径表示已知无墨迹，如空格。位图 boundsInEm 保留基线偏移，单色遮罩使用画刷，彩色字形保留原色并应用透明度。两种表示都不可用时返回 missingGlyph，由宿主决定回退，不能静默漏字。PDF 直接提交已定位字形，文字裁剪需独立累积轮廓，禁止将不可见文本绘制为可见内容。

图片在录制时使用 ImageID。准备阶段将本次可见图片映射到稠密纹理槽。现有 Paint.image(Int) 仅在旧接口和内部编码中使用，新接口收到裸索引时拒绝记录。图片输入在准备阶段统一成预乘 sRGB 纹理。跨页面共享解码图和字形轮廓，GPU 资源另外按设备区分。

### 图形状态和命令

```swift
public enum MaskMode: Sendable { case alpha, luminosity }
public enum BlendSpace: Sendable { case sRGB, linearSRGB }

public struct LayerOptions: Sendable {
    public let bounds: CGRect?
    public let opacity: Float
    public let blend: Blend
    public let isolated: Bool
    public let knockout: Bool
    public let mask: MaskID?
    public let maskMode: MaskMode
    public let space: BlendSpace

    public init(
        bounds: CGRect? = nil, opacity: Float = 1, blend: Blend = .normal, isolated: Bool = true,
        knockout: Bool = false, mask: MaskID? = nil, maskMode: MaskMode = .alpha,
        space: BlendSpace = .sRGB
    ) {
        self.bounds = bounds
        self.opacity = opacity
        self.blend = blend
        self.isolated = isolated
        self.knockout = knockout
        self.mask = mask
        self.maskMode = maskMode
        self.space = space
    }
}

public protocol MVGContext: AnyObject {
    var transform: Matrix64 { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Matrix64) throws
    func setFillOpacity(_ value: Float) throws
    func setStrokeOpacity(_ value: Float) throws
    func setBlend(_ mode: Blend) throws
    func clip(_ path: Path64, rule: FillRule) throws
    func fill(_ path: Path64, paint: Brush, rule: FillRule) throws
    func stroke(_ path: Path64, paint: Brush, style: Stroke64) throws
    func drawImage(_ image: ImageID, in rect: CGRect) throws
    func drawGlyphs(_ run: GlyphRun, paint: Brush) throws
    func draw(_ child: DisplayList, transform: Matrix64, opacity: Float) throws
    func beginLayer(_ options: LayerOptions) throws
    func endLayer() throws
}

public protocol MVGRecording: MVGContext {
    init(bounds: CGRect, resources: any MVGResources) throws
    func finish() throws -> DisplayList
}
```

MVGRecorder 由单个任务独占。初始变换为单位矩阵，填充和描边透明度均为 1，混合为 normal，裁剪为页面边界。所有变换沿用列向量约定，concat(M) 更新为 CTM × M。平移、旋转和缩放使用 Matrix64 构造。

| 操作 | 必须保持的语义 |
| --- | --- |
| save / restore | 保存和恢复变换、透明度、混合和裁剪链。栈为空或跨图层恢复时抛错 |
| clip | 按调用时的 CTM 固定路径，与现有裁剪求交。后续变换不移动已有裁剪。空裁剪屏蔽绘制，restore 可恢复 |
| fill / stroke | 每次记录独立路径和样式。描边在用户空间构造后变换。单对象透明度只应用一次 |
| drawImage / drawGlyphs | 图片完整映射到目标矩形，字形保持原始顺序与定位。不得在重放时重新排版 |
| draw(child) | 按调用位置插入已封存子列表，继承父裁剪，使用父 CTM × 子变换。子状态不得泄漏。按隔离组合处理，在结果上应用显式透明度、父填充透明度与父混合一次 |
| beginLayer / endLayer | 第一阶段支持隔离组。子组继承变换和裁剪，内部透明度与混合重置为 1 和 normal。合成时应用父填充透明度乘组透明度及显式组混合一次，随后恢复父状态 |
| finish | 要求状态栈和图层栈平衡，允许空列表。成功后封存记录器，禁止再次写入或结束 |

填充、图片和文字填充使用填充透明度，描边使用描边透明度。文字填充加描边先填后描，各自乘对应透明度与源 alpha。save 复制两种透明度及混合状态。组 bounds 在 beginLayer 时按当前 CTM 固定并与父裁剪求交，nil 继承父裁剪。滤镜输入可外扩，合成不能越过输出边界。非隔离组读取背景，knockout 使组内对象独立面对初始背景。遮罩与组共享用户坐标，alpha 取遮罩透明度，luminosity 取指定混合空间中非预乘颜色亮度乘 alpha。遮罩列表计入循环与深度检查。第一阶段只承诺 sRGB、隔离、非挖空、无遮罩、实线。其余选项先校验再返回 unsupportedFeature，不得悄悄改成默认值。

Blend.clip 属于底层裁剪控制值，禁止作为用户的合成模式。拒绝非有限坐标、不可逆矩阵、非法描边和超出 [0, 1] 的透明度。失败操作不得留下半条命令。现有内核不能精确表达的效果必须返回明确的 unsupportedFeature，不能静默丢弃。虚线、软遮罩、非隔离组、挖空组、复杂色彩空间和 SVG 滤镜由后续格式阶段补齐。

内部保留绘制顺序、图形状态快照、共享裁剪链、组层次及保守包围盒。对外不暴露 Metal 标签、缓冲区偏移和可变命令数组。状态可去重，重叠图形不得为了合并画刷而改变顺序。

### 组合和替换

父列表强持有子列表和各自的资源快照，只能引用已完成的列表。相同子列表可按不同变换重复出现，保留每次放置的顺序和边界。拒绝循环引用和超过实现深度限制的嵌套。commandCount 统计本级命令，编码预算按展开后的可见命令计费。

录制时将高亮、选区、朗读标记等放在实际绘制顺序指定的位置。更新时仅录制有变化的子列表并生成新的父列表，未变化子列表保留原 ID。分组透明度、依赖背景的混合、跨组裁剪都必须保持原有语义。只有独立可合成的片段才能缓存成透明纹理。遇到不可分割的混合组时重放最小完整组，不能把全部动态内容移到最上层。

## 3. 两阶段共用的渲染契约

```swift
public struct PixelRect: Hashable, Sendable {
    public let x, y, width, height: Int

    public init(
        x: Int, y: Int, width: Int, height: Int
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum TextRasterization: Hashable, Sendable {
    case automatic, outline, glyphAtlas, nativeBitmap
}

public enum TextAntialiasing: Hashable, Sendable {
    case automatic, grayscale, none
}

public struct RenderOptions: Sendable {
    public let canvas: PixelRect
    public let pageToPixels: Matrix64
    public let region: PixelRect
    public let bleed: Int
    public let background: RGBA
    public let antialiasing: Antialiasing
    public let textRasterization: TextRasterization
    public let textAntialiasing: TextAntialiasing
    public let priority: RenderPriority

    public init(
        canvas: PixelRect, pageToPixels: Matrix64, region: PixelRect, bleed: Int = 0,
        background: RGBA = .clear, antialiasing: Antialiasing = .area,
        textRasterization: TextRasterization = .automatic,
        textAntialiasing: TextAntialiasing = .automatic, priority: RenderPriority = .visible
    ) {
        self.canvas = canvas
        self.pageToPixels = pageToPixels
        self.region = region
        self.bleed = bleed
        self.background = background
        self.antialiasing = antialiasing
        self.textRasterization = textRasterization
        self.textAntialiasing = textAntialiasing
        self.priority = priority
    }
}

public struct RenderedTile: Sendable {
    public let region: PixelRect
    public let sample: PixelRect
    internal let bind: @Sendable (any MTLRenderCommandEncoder, Int) throws -> Void

    public func bindFragmentTexture(to encoder: any MTLRenderCommandEncoder, index: Int) throws {
        try bind(encoder, index)
    }
}
```

所有像素矩形采用整数半开区间。canvas 原点为零，宽高为正。pageToPixels 包含设备像素比例、用户缩放和额外旋转，映射到整页像素坐标。不得再次乘屏幕比例。region 为非空的画布内显示区域，bleed 为非负外扩像素。所有加减、乘法和取整必须检查溢出。整页请求使用 region = canvas、bleed = 0。默认透明背景和 .area，PDF 可显式选择白底。

```text
sample         = intersect(expand(region, bleed), canvas)
pageToTexture  = translate(-sample.x, -sample.y) × pageToPixels
sourceOrigin   = region.origin - sample.origin
sourceSize     = region.size
```

输出纹理大小等于 sample.size。返回值保留 region 与 sample，宿主只合成内部有效区域。背景在纹理初始化时应用一次。输出沿用单采样、预乘 RGBA8Unorm，.msaa8 和 .msaa16 只改变覆盖率计算。托管输出仅通过 RenderedTile.bindFragmentTexture 绑定到同一设备的片段采样槽。句柄强持有已完成且不再改写的纹理租约，绑定在调用方编码器的隔离域同步执行，不跨任务传递裸 MTLTexture。宿主必须持有 RenderedTile 到最后一次采样命令完成。需要直接持有纹理、计算采样或 CPU 回读的宿主使用第 5 节的外部目标接口。

文字两项默认均为 automatic。文字栅格化策略选择字形表示，文字抗锯齿控制单色墨迹的覆盖率，矢量 antialiasing 只控制普通路径。第一阶段可使用独立的面积覆盖文字遮罩及原生位图。第二阶段把策略解析和字形批次接入 prepare，第三阶段启用图集。不得因为开启 16× MSAA 而改变正文度量或自动放大文字缓存。强制指定尚未支持的策略返回 unsupportedFeature。自动策略可在兼容实现间选择，结果应记录实际策略及版本用于诊断和缓存。

**边界示例**　画布 1000 × 800，右下瓦片 region 为 (512, 512, 488, 288)，bleed 为 2。采样区为 (510, 510, 490, 290)，输出为 490 × 290。从纹理 (2, 2) 起取 488 × 288 合成。左上瓦片从 (0, 0) 取样。禁止在每块瓦片独立拟合或舍入页面变换。

### 第一阶段的整页入口

```swift
public protocol MVGRendering: Sendable {
    func compile(_ list: DisplayList) async throws -> CompiledScene
    func render(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile
}
```

新增 MVGRenderer 实现此协议。render 内部按列表身份复用 compile 的结果，首次并发请求合并编译。第一阶段可以顺序重放编译结果，第二阶段才要求索引加速。第一阶段只接收整页请求，局部请求返回 unsupportedFeature。可用独立串行执行器桥接旧的同步 VectorRenderer，禁止在主线程或共享协作线程池中阻塞等待 GPU。第二阶段保持同一签名并支持局部请求。整页与瓦片共用 render，避免再引入一组独立的缩放和裁剪参数。

### 第一阶段实现与限制

- [Contracts](Sources/SwiftMVG/Contracts.swift) 收录冻结的记录、整页请求和预算声明。[Recorder](Sources/SwiftMVG/Recorder.swift) 在写入前校验状态、样式和几何，保存调用时的矩阵和裁剪次序。子列表只引用已封存结果，嵌套上限为 64 层。资源提供者实现冻结协议时以清单取得独立快照，否则必须自行保证资源不可变并可长期读取。直接图像在封存时解析，位图字形按输出倍率请求。
- [Compiler](Sources/SwiftMVG/Compiler.swift) 以列表 UUID 缓存最近 16 个编译入口，父计划强持有子计划。嵌套放置共享资源与字形轮廓，每次重放独立应用父矩阵。并发请求通过同一渲染器的串行执行器复用编译结果。CPU 编译缓存按条目淘汰，GPU 分配由第 5 节的预算单独控制。
- [PageReplay](Sources/SwiftMVG/PageReplay.swift) 以双精度组合变换并在可见性判断后局部化，之后才生成旧内核的 Float 输入。普通填充与裁剪直接使用像素坐标，描边和渐变保留局部线性变换。整页重放复用原计算内核，受单批资源上限约束。路径使用 MSAA 时，连续普通混合文字先合并为面积覆盖层，遇到非文字操作或裁剪边界即合成。每个独立文字层占用一个整页纹理槽。
- [PageRenderer](Sources/SwiftMVG/PageRenderer.swift) 使用专用串行执行器。取消时已经提交的 GPU 工作仍会安全结束，完成检查通过且任务没有取消才返回结果。输出纹理由 RenderedTile 保留。带图案的描边、非纯色单色位图着色、MSAA 下的非普通文字混合、图集不支持的画刷或无抗锯齿文字会明确返回 unsupportedFeature。
- [整页回归](Tests/SwiftMVGTests/WholePageTests.swift) 覆盖大坐标的像素对照、裁剪、图层透明度、跨作用域图片、资源释放、冻结重试、文字定位、动态高亮复用、取消与绑定。Mac 与 iPad 模拟器分别执行 27 项包测试，包含原始 tiger.svg 的旧入口回归。尚未测量真机性能或第 9 节的瓦片和多帧指标。

## 4. 第二阶段 · 空间索引和局部重放

**MVGSceneCompiler**　一次编译完成路径标准化、几何与样式去重、资源依赖收集、裁剪链和绘制范围计算。键为列表 ID、资源快照版本及编译器版本。相邻瓦片、窗口和倍率共享 CompiledScene。禁止将设备句柄、纹理槽、最终倍率的曲线展平或可写 Arena 放入编译结果。编译失败不发布缓存。prepare 绑定设备、视口和策略，encode 才借用本次提交的临时空间。

1. **建索引**　按页面坐标为叶子绘制命令建立不可变的包围盒层次结构（BVH）。允许第一次局部请求时惰性构建，同一列表并发访问只构建一次。命令保留原始序号和祖先组 ID。描边范围包含端帽、斜接和非均匀变换，模糊包含核的有效半径。不能证明范围时以整个组或整页为界。
2. **查询**　将 sample 扩大抗锯齿保守边界后，通过 pageToPixels 的逆矩阵映射四角，取向外包围盒。候选集允许多选，不能漏选。索引只减少遍历量，最终裁剪仍由真实路径决定。
3. **重放**　按原始序号恢复候选的状态及祖先裁剪、透明组和闭合命令。共享组只开启一次。排除与区域无关的绘制，保留背景依赖。对于不能局部求值的效果，先求出所需的更大源区并裁回 sample，能力不足时显式报错。
4. **编码**　先选择可见指令再分配 GPU 缓冲区。维持全页采样相位，使用同一条路径的同一展平精度。仅在最终映射时减去 sample 原点。内部 Metal 的 16 × 16 像素工作瓦片与宿主请求的缓存瓦片各自独立。

**组合列表的局部更新**　父索引记录每次放置的变换、裁剪及子边界。查询时将相交区域逆变换到子空间，复用子索引。文字按 run 和字形实际墨迹范围建界，覆盖负边距、描边、注音、装饰及阴影。替换片段的脏区取新旧边界并集，扩展到受影响的混合组和滤镜范围。先恢复原有背景再重放受影响部分，避免移除选区后残留颜色。只更新动态层时允许重新合成有效区，静态文字的排版、编码和可复用纹理应保持命中。

**大坐标检验**　对 8,388,608.25 减 8,388,608，局部结果必须为 0.25。若先把绝对位置转为 Float 会得到 0。对跨越远距离的曲线先用 Double 分割并保留填充绕数和虚线相位，避免局部原点正确但控制点仍过大。局部化后无法达到 1/256 像素坐标误差要求时继续细分，仍不满足时报告 invalidGeometry。

当前后端每个批次最多 65,536 条绘制指令、64 张外部图片、256 个 256 × 256 像素分区。临时缓冲区还受设备上限和 512 MiB 上限约束。这些限制作用于选取后的批次。超大画布允许小区域请求。按第 5 节安全分批后仍超限时应报告 capacityExceeded，宿主可缩小区域。不得截断命令，也不能假定减小区域一定能解决图片或绘制数超限。

### 当前局部重放实现

[SpatialIndex](Sources/SwiftMVG/SpatialIndex.swift) 随每个列表的编译计划构建。列表 UUID 唯一标识本次封存和资源快照，缓存仅在当前渲染器内有效。编译成功后统一发布计划和淘汰顺序。每个节点沿较长轴按中心位置二分，叶节点最多包含八个条目。描边在用户空间先扩展再变换，字形用轮廓墨迹范围，无法预知的位图保守使用祖先裁剪范围。强制原生位图模式会检查所有文字 run 的裁剪范围。取得目标倍率的位图边界后，先剔除采样区外的字形，再读取图片和分配纹理槽。

[PageReplay](Sources/SwiftMVG/PageReplay.swift) 默认对整页顺序重放，对局部请求查询外扩两个像素的采样区。子列表按各自逆变换查询，恢复父组和闭合命令后按序绘制。剔除不可见命令时仍保留原有的文字合成分界。[LocalPath](Sources/SwiftMVG/LocalPath.swift) 对远距离路径使用双精度细分，位于同一外侧半平面的曲线段可缩为外侧弦段，保留填充绕数和隐式闭边。坐标转换误差超限会报错。

[瓦片回归](Tests/SwiftMVGTests/TileTests.swift) 在 Mac Release 与 iPad 模拟器上随包测试各通过 33 项。三种抗锯齿模式各测 0 和 2 像素外扩，旋转及非整数缩放下四块拼接与整页逐通道差不超过 1。2,048 个对象的稀疏页查询最多检查 16 个叶条目，交替倍率和优先级请求 100 次只编译一次。另覆盖超大画布、远距离曲线、子列表与字形筛选。测试为合成场景，不代表真机性能。

单批容量限制在空间筛选和第 5 节的有序分批后生效。动态层替换由宿主提交完整新列表及受影响区域，当前可复用静态子计划，尚无自动脏区计算和跨请求纹理复用。

## 5. 第二阶段 · 异步 Metal 提交

```swift
public enum RenderPriority: Int, Sendable {
    case prefetch, adjacent, visible
}

public struct ResourceBudget: Sendable {
    public let residentBytes: Int
    public let maxInFlight: Int
    public let maxRetries: Int

    public init(
        residentBytes: Int, maxInFlight: Int, maxRetries: Int
    ) {
        self.residentBytes = residentBytes
        self.maxInFlight = maxInFlight
        self.maxRetries = maxRetries
    }
}

public enum MVGAdmission: Sendable, Equatable {
    case admit, wait, resourceBusy, capacityExceeded
}

public extension ResourceBudget {
    func admission(requiredBytes: Int, pinnedBytes: Int, transientBytes: Int,
                   inFlight: Int, submitted: Int, external: Bool) throws -> MVGAdmission {
        guard residentBytes > 0, maxInFlight > 0, maxRetries >= 0,
              requiredBytes >= 0, pinnedBytes >= 0, pinnedBytes <= residentBytes,
              transientBytes >= 0, transientBytes <= residentBytes - pinnedBytes,
              inFlight >= 0, inFlight <= maxInFlight, submitted >= 0, submitted <= inFlight,
              transientBytes == 0 || submitted > 0
        else { throw MVGError.invalidState }
        guard requiredBytes <= residentBytes else { return .capacityExceeded }
        let available = residentBytes - pinnedBytes
        guard requiredBytes <= available else { return .resourceBusy }
        if inFlight == maxInFlight || requiredBytes > available - transientBytes {
            return external || submitted == 0 ? .resourceBusy : .wait
        }
        return .admit
    }
}

public struct PreparedScene: Sendable {
    public let listID: UUID
    public let options: RenderOptions
    public let sample: PixelRect
    public let deviceID: UInt64
    internal let storage: any Sendable
}

public enum SubmissionState: Sendable {
    case encoded, submitted, completed, failed, abandoned
}

public struct EncodedRender: Sendable {
    internal let readState: @Sendable () -> SubmissionState
    internal let discard: @Sendable () throws -> Void
    internal let wait: @Sendable () async throws -> Void
    public var state: SubmissionState { readState() }
    public func abandon() throws { try discard() }
    public func completion() async throws { try await wait() }
}

public protocol MVGMetalRendering: MVGRendering {
    init(device: any MTLDevice, budget: ResourceBudget) throws
    func prepare(_ scene: CompiledScene, options: RenderOptions) async throws -> PreparedScene
    func encode(
        _ scene: PreparedScene,
        into texture: any MTLTexture,
        commandBuffer: any MTLCommandBuffer
    ) throws -> EncodedRender
}
```

MVGRenderer 初始化时绑定设备和资源预算。prepare 可异步解析资源、查询索引并准备管线。PreparedScene 固定本次请求的完整选项和设备，只读，可重复编码。encode 同步记录命令，不持有跨 await 的活动编码器。宿主必须独占尚未入队的命令缓冲区，结束已有编码器，提供同设备、尺寸等于 sample、支持 shaderWrite 的单采样二维 RGBA8Unorm 纹理。后续采样还需要 shaderRead。输出不能与正在读取的输入别名。

| 责任 | render 托管提交 | prepare + encode 外部提交 |
| --- | --- | --- |
| 分配输出、创建和提交命令缓冲区 | 引擎 | 宿主 |
| 借用临时资源、编码、注册完成回调 | 引擎 | 引擎 |
| 等待 | 异步等待完成后返回纹理 | 宿主 commit 后 await 票据的 completion() |
| GPU 溢出 | 在预算内扩容并以新命令缓冲区有限重试 | 票据返回 capacityExceeded，引擎更新容量估计，宿主决定是否重新 prepare 并提交 |
| 结果发布 | 返回成功且调用方代次仍有效 | 票据成功且宿主代次仍有效 |

外部 encode 不调用 commit、present 或 waitUntilCompleted。所有能提前发现的错误应在写入第一条命令前报告。若编码中途失败，宿主必须丢弃整条命令缓冲区。成功编码后宿主负责最终提交或释放未提交缓冲区，未提交时不得等待票据。禁用自动资源保留的命令缓冲区在首版拒绝使用。

### 第二阶段实现与验证

- [RasterPlan](Sources/SwiftMVG/RasterPlan.swift) 在 CPU 侧准备可重复编码的指令。大采样区沿纵向分区，输出坐标保留采样区内的行偏移。图片和指令按顺序分批，前一批结果通过独立 RGBA32Float 纹理传递。跨批普通裁剪先绘制组内内容再应用一次裁剪，避免分数像素边缘重复混合。不可分的透明组超限时拒绝编码。文字覆盖层和浮点中间层按目标像素位置读取。
- [MetalSubmission](Sources/SwiftMVG/MetalSubmission.swift) 和 [MetalWork](Sources/SwiftMVG/MetalWork.swift) 为每次编码单独分配可写资源，跨批只共享只读输入。新路径与旧同步入口复用 Arena 的计算编码。提交记录检查所有批次的失败标志，一个失败会使同一命令缓冲区内全部票据失败。扩容提示按列表、采样区、矩阵及渲染模式保留，最多 128 项，增长系数上限为 64。
- [Submission](Sources/SwiftMVG/Submission.swift) 通过关联对象随命令缓冲区保留提交记录，记录只弱引用缓冲区。提交和放弃由宿主串行决定。同一命令缓冲区内拒绝复用相同输出及其纹理视图，多个票据的名额和字节在一次加锁内转移或归还，再检查排队请求。多个等待者独立取消，托管取消后等待 GPU 安全结束。未提交缓冲区释放时，即使驱动仍调用完成回调，也按放弃处理。
- [ResourcePool](Sources/SwiftMVG/ResourcePool.swift) 默认限制 512 MiB、3 个在途名额、6 次重试。按设备堆估算向系统页对齐后预留，实际分配逐项核对并退还差额。驱动报告零大小时保留预留量。计费包括引擎分配的输出、输入副本、渐变表、中间目标及 Arena。外部目标、CPU 数据、管线与驱动内部开销不计入该预算。没有闲置 GPU 缓存，压力解除后按优先级与入队顺序重新准入。预算不足以容纳一次完整编码时拒绝请求。
- [提交回归](Tests/SwiftMVGTests/SubmissionTests.swift) 包含 63、64、65、129 张图片与分数像素裁剪对照，真实 Arena 溢出、重试上限、提交前释放、共享票据和等待取消。压力场景在两条队列逆序提交，三名额共编码 1,000 次，其中 59 次主动放弃，逐组检查名额与计费归零。纯轮廓合成字形在 1 倍与 1.5 倍下对照同形路径。测试设备为 Mac 和 iPad 模拟器，未验证 iPad 真机、跨物理 GPU 和系统级 GPU 故障。

### 外部提交状态机

| 当前状态 | 事件 | 结果与资源动作 |
| --- | --- | --- |
| 尚无票据 | 完成参数校验和预算预留后编码成功 | encoded，同一命令缓冲区内的票据共用提交记录，各自持有独立输出 |
| encoded | 宿主独占调用 commit | submitted，由命令缓冲区状态或回调观察，允许直接观察到终态 |
| encoded | 宿主在 commit 前调用任一票据的 abandon，或释放未提交缓冲区 | 全部 abandoned，唤醒等待者并清理本批资源。宿主必须丢弃整条缓冲区 |
| submitted | Metal 成功且本次 bump.failed 为零 | completed，允许发布该输出 |
| submitted | Metal 失败或容量溢出 | failed，GPU 错误影响整条缓冲区，容量溢出至少使相关输出及依赖它的输出失效 |
| 任一终态 | 再次查询或等待 | 返回同一结果。资源回收不改变终态 |

commit 与 abandon 必须由同一宿主串行仲裁。abandon 对已放弃的记录幂等，对已提交或已完成的工作返回 invalidSubmission。引擎无法撤销宿主手中的原始 Metal 命令，放弃后再 commit 属于调用方违约。同一命令缓冲区中的 MVG 提交只允许来自同一个渲染器实例，宿主负责保证这一条件。共享记录不能强持有命令缓冲区，票据释放不代表放弃。中途写入失败后使同一命令缓冲区已有票据全部失效，禁止继续编码。没有写入的预检失败不影响已有票据。未提交的 completion 返回 invalidSubmission，之后仍可正常提交。abandoned 返回 abandoned，单个等待任务取消抛 CancellationError，不能取消其他等待者。失败、取消或回调竞争只能完成一次。Recycled 是租约内部状态，不覆盖票据可观察的终态。

**发布条件**　[当前渲染器](Sources/SwiftMVG/Renderer.swift) 在 GPU 完成后检查 Arena 的 bump.failed。新接口同样需要同时确认 Metal 成功和失败标志为零。外部命令缓冲区可包含其他工作，但不能直接无条件呈现尚未验证的纹理。首版先写离屏纹理，成功后再交给呈现队列。失败时保留上一张有效纹理。

**资源生命周期**

- 每次 encode 独占一份可写 Arena、间接调度参数及输出。管线和不可变图片共享。可变渐变表不能被下一帧覆盖，按版本持有或使用独立槽。每个在途请求都要计入预算。
- 已提交工作由完成回调持有资源租约，票据提前释放或调用方取消都不能提前归还。回调读取错误与计数后只归还一次，解除资源引用，唤醒等待者。未提交缓冲区被丢弃时随之释放租约，避免回调强持有命令缓冲区形成循环。输出纹理由返回对象或宿主持有，不能在合成仍在读取时重用。
- 资源不足时，托管请求按下文准入规则决定是否异步排队，等待可取消。外部 encode 立即返回 resourceBusy，避免阻塞宿主提交线程。预算按实际唯一分配统计，区分缓存、在途和峰值，淘汰只释放空闲资源。
- 取消在准备前、提交前和完成后检查。提交前取消直接终止，提交后等待 GPU 安全回收并丢弃结果。外部提交的宿主负责抑制过期结果。completion 可重复等待，成功或失败结果保持一致，取消一个等待者不影响其他等待者。

### 有序分批与预算

1. **预检**　对可见命令按顺序估算图像槽、标签、线段、渐变、组中间纹理及输出字节。当前后端每批还要求输出每边不超过 16,384，实际取设备与内核上限的较小值。先在空间上切分可独立瓦片，再按连续命令区间分批。
2. **图片分页**　每批按实际引用重新分配至多 64 个纹理槽。跨批图片继续使用同一 ImageID。同一输出按批次顺序读写，首批初始化背景，后续批次用前一批预乘结果继续合成。需要读取背景时使用独立中间目标，禁止同一纹理同时作为输入和输出。仅发布全部批次成功的结果。
3. **安全切点**　只在可恢复裁剪和状态的边界切开，重建祖先状态但不重复绘制前批对象。透明组、遮罩、滤镜和背景相关混合是原子单元，必要时先单独完成组的离屏渲染，再合成一次。单个不可分单元仍超限时返回 capacityExceeded。若中间量化超过误差门槛，使用更高精度中间结果或拒绝该批次。不能用改变顺序换取容量。
4. **硬预算**　residentBytes 和 maxInFlight 必须为正，maxRetries 非负且仅计首次尝试之后的重试。每次 encode 占一个在途名额，内部子批不另计名额。按唯一底层分配统计引擎持有的 Arena、图集、输入副本、中间目标及输出，包含交给调用方仍存活的托管纹理。宿主借入的资源单列，不重复收费。设备限制、512 MiB 单 Arena 限制与总预算同时生效。
5. **背压**　先清理闲置缓存和远端预取，再缩减并发或批次大小。可见页优先于相邻页和预取，同优先级先进先出，合并请求取最高优先级。priority 不进入图像缓存键。内存压力下降时在硬预算内逐步恢复。无法在空池中容纳的请求立即失败，可独立消退的临时争用才排队。外部提交不排队。托管重试以 maxRetries 为上限且必须改变容量或切分计划。外部重试次数由宿主控制。

#### 预算准入与释放进度

执行淘汰和可行的分批后，在同一临界区计算准入并预留字节与名额。按实际分配身份划分三个互斥集合，使用检查溢出的整数求和。requiredBytes 是当前计划的完整峰值，含已复用的常驻分配及新增输出。其余分配中，pinnedBytes 包含宿主持有的托管结果、尚未提交的外部租约、不能保证回收的准备资源及已预留给其他调用方的输出。transientBytes 只计已提交且完成后可独立回收的临时占用。共享资源优先归入当前计划，其余重叠以固定占用为先。inFlight 包含已预留、已编码未提交和已提交名额。submitted 是其中已提交且能独立完成的名额数。外部提供的目标不计引擎分配。

| 决策 | 动作 |
| --- | --- |
| admit | 原子预留，取消或编码失败回滚。实际分配可能超出估计时先追加预留，无法通过则释放本次预留后重新规划 |
| capacityExceeded | 空池也无法容纳该计划。用尽允许的切分方案后立即报错 |
| resourceBusy | 外部请求立即返回。托管请求若依赖宿主释放也立即返回，不消耗 GPU 重试次数 |
| wait | 仅托管调用可等。只有已提交任务的独立完成能释放所缺资源与名额时才入队。名额全被未提交工作占用时改报 resourceBusy。不得持有部分预留等待，也不得阻塞提交或完成回调 |

队列注册与条件检查在同一隔离域完成。提交、放弃、完成、取消、缓存淘汰及最后一个输出租约释放时重新计算，失去进展来源的等待者立即得到 resourceBusy。前序请求无法准入时允许无资源冲突的后续请求推进。取消只移除对应等待者。宿主保留旧画面时，优先释放非可见结果或切分新目标，无法腾出空间则走可恢复回退。禁止一边持有唯一可释放的旧纹理一边无限重试。输出被采样期间按最后一个 GPU 读者的租约计费。

**失败分类**　非法几何、状态栈和无效资源分别返回 invalidGeometry、invalidState、invalidResource。缺字和未支持效果区分 missingGlyph 和 unsupportedFeature。跨设备、纹理参数不匹配、提交状态非法分别返回 deviceMismatch、invalidTarget、invalidSubmission。已失效的图集引用返回 staleResource，需重新 prepare。临时争用返回 resourceBusy，硬限额失败返回 capacityExceeded，GPU 执行异常返回 gpuFailure。任务取消使用 Swift CancellationError。

### 文字批次和在途保护

prepare 按设备、实际字体、字号、像素相位及目标变换选择资源，解析子列表引用。字形实例只保存位置、变换、图集页和 UV 等绘制信息。只能合并相邻且画刷、混合、裁剪、图集格式与采样策略兼容的实例。矢量与文字交错时保持顺序，不能将所有文字集中到最后绘制。

图集条目具有页 ID 和代次。PreparedScene 持有稳定资源引用或可重新解析的资源键，不得长期保存无保护的 UV。encode 先确认条目代次并固定本次槽位，失效时重新准备或明确返回资源失效错误。上传先于采样，同一帧多个命令缓冲区各自持有租约。直到最后一个使用者完成才可覆盖或回收。预算不足时按提交模式排队或返回 resourceBusy。淘汰不能改变已发布页面。

### 缓存键和失效

| 对象 | 键中必须包含 | 失效范围 |
| --- | --- | --- |
| 文档与布局 | 内容修订、章节、可用行宽与高度、字体度量、字号、行距、书写方向、排版版本 | 可重排内容按受影响章节及后续分页依赖失效 |
| 子列表与索引 | 稳定页面身份、布局修订、片段身份、片段内容与相关样式版本 | 高亮变动保留正文列表，颜色变化仅更新相关画刷或列表 |
| 字形轮廓、图片 | 类型化资源身份与修订，字形另含 glyph ID | 资源替换生成新 ID，旧快照可读至最后一次使用 |
| 字形位图与图集 | 字体与字形身份、有效像素字号、变换类别、整页亚像素相位、文字策略、栅格器版本、格式、设备 | 纯平移保持相位时复用。单色遮罩与文字颜色解耦，彩色字形另含调色板身份 |
| 准备结果 | 子列表 ID、放置变换、相关父状态、设备、RenderOptions 中影响输出的字段、解析后策略、编码版本 | 变换、采样区、抗锯齿等变化重新准备 |
| 完成纹理 | 准备结果键、像素格式、输出颜色空间、渲染版本 | 只缓存通过完成检查的结果 |

合成结果的键包含父列表 ID 和有序子列表引用。跨帧复用的静态片段单独以透明底准备，键中仅包含该片段实际依赖的状态，不包含外层页面修订或无关兄弟片段的 ID。相同请求可以合并，等待者分别持有取消权。窗口滚动不应清空页面列表。宿主已有瓦片缓存时由宿主拥有完成纹理缓存，引擎不再保留第二份。显示代次用于丢弃过期回调，不参与不可变内容的身份计算。

## 6. Synomancer 集成边界

[ReaderPDFRaster 与调度器](../../Applications/Synomancer/Reader/ReaderPDFRendering.swift) 已按整页 size、有效区 region、采样区 sample 和 bleed 划分任务，默认边长 512 像素、外扩 2 像素。后续适配器从同一整页像素网格生成 RenderOptions。若来自 CGRect 的边界带小数，先统一计算全页整数边界和公共切线，不能分别给相邻瓦片向外取整。校验推导的 sample 与调度器一致，禁止二次外扩或重复旋转。

现有调度器继续管理优先级、预渲染、换向、缓存预算和显示代次。未来切换时更新 rasterVersion，并将抗锯齿模式纳入缓存身份。正文和可变批注维持独立修订。阅读器负责 PDFKit 的搜索、选区、链接及交互。前两阶段不替换现有 drawPDFPage 调用，不引入 PDF 或 SVG 文件解析器。

### EPUB 页面快照和交互

以下宿主示例使用 [SwiftEBook 的显示单元](../SwiftEBook/DESIGN.md)。当前布局与固定页分别由 [EBookLayout](../SwiftEBook/Sources/EBookLayout/EBookLayout.swift) 和 [EBookFixedPage](../SwiftEBook/Sources/EBookLayout/EBookFixedPage.swift) 生成，[EBookPageView](../../Applications/Synomancer/Reader/EBookPageView.swift) 处理手势和卷页。示例独立编译，SwiftMVG 无需导入 SwiftEBook。

```swift
import SwiftEBook
import SwiftMVG
import Foundation

struct TextCluster: Sendable {
    let span: EBookSpan
    let runID: UUID
    let glyphRange: Range<Int>
    let hitBounds: CGRect
}

struct ReaderPageSnapshot: Sendable {
    let snapshot: any EBookPageSnapshot
    let displayList: DisplayList
    let links: [TextCluster]
    var spans: [EBookSpan] { snapshot.request.page.spans }
    var interactionMap: any EBookInteractionMap { snapshot.interaction }
}
```

- 一次 EBookPage 对应一个完整显示单元、一份快照和一份根列表。左右叶可分别录制子列表，原子发布同一显示单元。按 EBookDisplayUnit.readingLeaves 读取逐叶锚点与片段。跨章时每个 EBookSpan 保留书脊下标和章节内 UTF-16 半开范围。图片叶无需伪造文字。链接、朗读与书签沿用格式层的原文定位。
- TextCluster.runID 引用同一布局快照中的 GlyphRun.id，glyphRange 为该 run 内的字形下标半开区间。仅更新高亮时保留 run ID。重排后重新建立映射，持久化书签使用原文锚点。
- 字符、字形和视觉顺序可能是多对多关系。一个簇可跨多个 run，用多条映射记录。连字、组合符号、双向文本、注音、合字、附件和合成断字符由排版层维护源位置与插入点。选择和朗读不能根据图集像素或字形数组下标反推原文。
- hitBounds 用于粗筛。链接、脚注、图片、笔记与高亮按原有变换和裁剪精确命中，必要时保留路径几何。无障碍阅读顺序来自文档。页面坐标转屏幕坐标时只应用一次 pageToViewport 和窗口偏移，列和双页偏移已在页面几何中，命中走逆变换。不可将依赖主线程的视图对象放进 Sendable 快照。
- 呈现时原子替换同一布局修订的画面与交互映射。布局变化前继续使用上一份完整快照。卷页动画固定起止快照，页眉、工具栏和页角书签留在阅读器视图层。取消翻页或窗口尺寸变化后丢弃过期结果。

| 页面 | 现有绘制顺序，按片段保留 |
| --- | --- |
| 可重排正文 | 纸张、内嵌表格底图与浮图 → 高亮和选区 → 正文列及随文对象 → 跨栏图和后续插图 → 注音搜索命中 |
| 独立表格 | 表格背景和网格 → 高亮和选区 → 单元格文字 → 注音搜索命中 |
| 固定版式 | 原始图层与嵌入 SVG → 按原路径裁剪和变形的高亮、选区 → 注音搜索命中 |

**失效示例**　朗读从句 A 移到句 B 时，只增加 overlay，重建标记片段，重绘 A、B 的联合脏区。纯色主题切换增加 appearance，更新用到该颜色的资源，保留布局和单色字形遮罩。字号、字体回退度量、行距或可用列宽改变时增加 layout，重新分页并映射选区。固定版式仅改变显示比例时只更新请求。三项修订与章节和页面身份共同校验最终合成结果，禁止将 overlay 加入静态正文缓存键。

SwiftEBook 的 [EBookFragmentSnapshot](../SwiftEBook/docs/Rendering.md) 是双后端共用输入。系统直接重放，MVG 适配器依序生成子列表并冻结对应的资源子集。快照的资源域对应 scopeID，页面身份和图层身份独立于设备。系统回退沿用同一快照与交互图。MVG 不读取电子书会话或视图。

### 共享呈现的范围

电子书由 EBookRenderer 组合层统一管理完成输出，SwiftMVG 保留编译和在途资源。显示单元内任一子任务失败均不得发布部分书叶。页面局部点经 pageToViewport 转为视口点，再乘一次设备比例得到 pageToPixels。命中使用相反顺序。详见 [SwiftEBook 统一入口](../SwiftEBook/DESIGN.md)。

PDF 和 EPUB 可共享预算管理、在途任务去重、前后向预渲染、纹理池、提交票据和显示统计。队列按会话与窗口隔离，按实际分配统一记账。PDF 保留按视口预测瓦片的策略。EPUB 按阅读方向预取相邻完整显示单元，连续模式可复用局部请求。卷页、窗口工具栏、PDFKit 交互和 Handoff 继续由应用管理。

## 7. MVGText 和 Core Text 的边界

**近期交付**　先能重放系统已排版的文字。EPUB 接入时读取已有的 CTFrame、CTLine 和 CTRun。PDF 直接提供已定位的字形和字体资源。两条路径都能绕过重新塑形。完整的纯 Swift 塑形、断行和排版引擎属于长期选项，不作为 EPUB 或 PDF 接入的前提。

| 逻辑模块 | 拥有的职责 | 边界 |
| --- | --- | --- |
| MVGGeometry | 双精度坐标、曲线、矩阵、保守包围盒 | 仅在局部化完成后转 Float |
| MVGSceneCompiler | 列表编译、索引、资源依赖与分批计划 | 不持有 GPU 可写空间 |
| MVGCore | 画刷、裁剪、基本资源身份 | 不依赖文档与视图。共享绘制值类型放在依赖图下层 |
| MVGFont | 字体描述、字体匹配接口、字体度量、FontID、轮廓及位图来源 | 引用稳定字体面，不公开 CTFont |
| MVGText | 样式文本、字形序列、行、文本框、装饰、塑形与布局协议 | 以 Swift 值传递结果，不依赖 Core Text 或 Metal |
| MVGCoreText | 字体匹配与回退、塑形、断行、提取已有排版、原生字形位图 | Core Text 对象留在适配器内，转换为可共享快照 |
| MVGMetal | 字形遮罩、图集、实例批次、路径与图像合成 | 不解释 Unicode、CSS 或 PDF 操作符 |
| SwiftMVG | 对外绘制上下文、记录器、统一渲染入口 | 组合下层能力，避免 MVGCore 与 MVGText 相互依赖 |

以上是逻辑分工。实际拆分时，MVGContext 等引用 GlyphRun 的协议放在依赖 MVGText 的绘制层，几何与资源 ID 放在基础层。MVGCoreText 和 MVGMetal 可以各自实现下层协议，互不导入。现有 VectorPath.text 保持兼容，作为单行轮廓便利接口，阅读器不把正文预先拼成一条大路径。

### 字体注册与作用域

```swift
public struct FontDescriptor: Sendable {
    public let family: String
    public let face: String?
    public let variations: [String: Double]

    public init(
        family: String, face: String?, variations: [String: Double]
    ) {
        self.family = family
        self.face = face
        self.variations = variations
    }
}

public struct FontMetrics: Sendable {
    public let unitsPerEm: Int
    public let ascent: Double
    public let descent: Double
    public let leading: Double
    public let capHeight: Double?
    public let xHeight: Double?

    public init(
        unitsPerEm: Int, ascent: Double, descent: Double, leading: Double, capHeight: Double?,
        xHeight: Double?
    ) {
        self.unitsPerEm = unitsPerEm
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.capHeight = capHeight
        self.xHeight = xHeight
    }
}

public protocol FontProvider: Sendable {
    var scopeID: UUID { get }
    func register(data: Data, faceIndex: Int) throws -> FontID
    func resolve(_ descriptor: FontDescriptor) throws -> FontID
    func metrics(for font: FontID) throws -> FontMetrics
}
```

每个文档使用自己的注册作用域，禁止将私有字体注册到全局。先在当前作用域按字体面和可变轴解析，再匹配系统字体。PDF 子集字形直接使用 register 返回的身份，禁止仅按名称替换。相同数据、字体面与轴实例在同一作用域内稳定去重，同名字体跨书不混用。字体缺失、无效 faceIndex 或未知轴返回 invalidResource。字体数据及实例信息由已封存资源快照独立持有。FontMetrics 除 unitsPerEm 外均以 em 表示，ascent 和 descent 为非负距离。

### 文字接口方向

下方为第三阶段实现的 V1 文字契约。StyledText 表示已经解析样式的段落，字体选择、语言、脚本、方向及 OpenType 特性由生产者提供。TextLine 中每个 run 的位置已包含行基线变换，行边界用于度量和命中，不再叠加一次偏移。

```swift
public protocol StyledText: Sendable {
    var string: String { get }
    var spans: [TextSpan] { get }
    var attachments: [InlineObject] { get }
}

public struct TextSpan: Sendable {
    public let sourceUTF16: Range<Int>
    public let preferredFonts: [FontID]
    public let fontSize: Double
    public let language: String?
    public let script: String?
    public let rightToLeft: Bool?
    public let features: [String: Int]

    public init(
        sourceUTF16: Range<Int>, preferredFonts: [FontID], fontSize: Double, language: String?,
        script: String?, rightToLeft: Bool?, features: [String: Int]
    ) {
        self.sourceUTF16 = sourceUTF16
        self.preferredFonts = preferredFonts
        self.fontSize = fontSize
        self.language = language
        self.script = script
        self.rightToLeft = rightToLeft
        self.features = features
    }
}

public struct GlyphCluster: Sendable {
    public let sourceUTF16: Range<Int>
    public let runID: UUID
    public let glyphRange: Range<Int>

    public init(
        sourceUTF16: Range<Int>, runID: UUID, glyphRange: Range<Int>
    ) {
        self.sourceUTF16 = sourceUTF16
        self.runID = runID
        self.glyphRange = glyphRange
    }
}

public enum CaretAffinity: Sendable { case upstream, downstream }

public struct CaretStop: Sendable {
    public let sourceUTF16: Int
    public let position: Point64
    public let affinity: CaretAffinity

    public init(
        sourceUTF16: Int, position: Point64, affinity: CaretAffinity
    ) {
        self.sourceUTF16 = sourceUTF16
        self.position = position
        self.affinity = affinity
    }
}

public struct ShapedText: Sendable {
    public let runs: [GlyphRun]
    public let clusters: [GlyphCluster]
    public let caretStops: [CaretStop]

    public init(
        runs: [GlyphRun], clusters: [GlyphCluster], caretStops: [CaretStop]
    ) {
        self.runs = runs
        self.clusters = clusters
        self.caretStops = caretStops
    }
}

public enum LineBreakMode: Sendable { case word, character, clip }
public enum TextAlignment: Sendable { case leading, trailing, center, justified }

public struct LayoutConstraints: Sendable {
    public let bounds: CGRect
    public let orientation: TextOrientation
    public let alignment: TextAlignment
    public let lineBreak: LineBreakMode
    public let firstLineIndent: Double
    public let lineSpacing: Double
    public let paragraphBefore: Double
    public let paragraphAfter: Double

    public init(
        bounds: CGRect, orientation: TextOrientation, alignment: TextAlignment,
        lineBreak: LineBreakMode, firstLineIndent: Double, lineSpacing: Double,
        paragraphBefore: Double, paragraphAfter: Double
    ) {
        self.bounds = bounds
        self.orientation = orientation
        self.alignment = alignment
        self.lineBreak = lineBreak
        self.firstLineIndent = firstLineIndent
        self.lineSpacing = lineSpacing
        self.paragraphBefore = paragraphBefore
        self.paragraphAfter = paragraphAfter
    }
}

public struct InlineObject: Sendable {
    public let id: UUID
    public let sourceUTF16: Range<Int>
    public let advance: Double
    public let ascent: Double
    public let descent: Double
    public let baselineOffset: Double

    public init(
        id: UUID, sourceUTF16: Range<Int>, advance: Double, ascent: Double, descent: Double,
        baselineOffset: Double
    ) {
        self.id = id
        self.sourceUTF16 = sourceUTF16
        self.advance = advance
        self.ascent = ascent
        self.descent = descent
        self.baselineOffset = baselineOffset
    }
}

public struct PlacedInlineObject: Sendable {
    public let object: InlineObject
    public let bounds: CGRect

    public init(
        object: InlineObject, bounds: CGRect
    ) {
        self.object = object
        self.bounds = bounds
    }
}

public struct TextLine: Sendable {
    public let sourceUTF16: Range<Int>
    public let baseline: Point64
    public let ascent: Double
    public let descent: Double
    public let leading: Double
    public let typographicBounds: CGRect
    public let inkBounds: CGRect
    public let shaped: ShapedText
    public let attachments: [PlacedInlineObject]

    public init(
        sourceUTF16: Range<Int>, baseline: Point64, ascent: Double, descent: Double,
        leading: Double, typographicBounds: CGRect, inkBounds: CGRect, shaped: ShapedText,
        attachments: [PlacedInlineObject]
    ) {
        self.sourceUTF16 = sourceUTF16
        self.baseline = baseline
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.typographicBounds = typographicBounds
        self.inkBounds = inkBounds
        self.shaped = shaped
        self.attachments = attachments
    }
}

public struct TextFrame: Sendable {
    public let lines: [TextLine]
    public let consumedUTF16: Range<Int>

    public init(
        lines: [TextLine], consumedUTF16: Range<Int>
    ) {
        self.lines = lines
        self.consumedUTF16 = consumedUTF16
    }
}

public protocol TextShaper: Sendable {
    func shape(_ text: any StyledText, orientation: TextOrientation) throws -> ShapedText
}

public protocol TextLayoutEngine: Sendable {
    func layout(_ text: any StyledText, constraints: LayoutConstraints) throws -> TextFrame
}
```

所有范围均相对于输入字符串的 UTF-16 起点，按半开区间计数。独立塑形的坐标相对行原点，排版后按最终用户坐标返回，每行提供重新定位的 ShapedText。多对多簇允许重复源区间，glyphRange 必须落在对应 run 内。合成字符可用空源区间，零字形附件由独立 InlineObject 定位。插入点允许同一逻辑索引在双向边界拥有上下游两个视觉位置，不能切开代理对或不可分字素。阅读器把这些范围经章节偏移和原文映射转换成 TextCluster。不可从视觉序号推导逻辑顺序。

行度量使用页面单位。baseline 为基线起点，正的 baselineOffset 沿字形上方移动。typographicBounds 包括推进量与行内对象，inkBounds 为实际可见墨迹的保守范围。缩进与对齐沿书写方向解释。段前段后间距相加，行距只在相邻行之间加入。consumedUTF16 用于续排，未容纳任何内容时返回空范围，调用者禁止原参数无限重试。

已有排版的适配接口单独放在 MVGCoreText。输入的行或文本框在所属排版任务内同步读取，输出只含 Swift 值。lineToUser 和 frameToUser 已包含基线或框位置及坐标系转换。适配器使用与记录器共享的字体注册表，保证输出 FontID 能解析到同一字体面。

```swift
import CoreText

public protocol CoreTextLayoutAdapter {
    func extract(_ line: CTLine, lineToUser: Matrix64) throws -> TextLine
    func extract(_ frame: CTFrame, frameToUser: Matrix64) throws -> TextFrame
}
```

CoreTextFontProvider、CoreTextShaper 和 CoreTextLayoutEngine 首先实现系统后端。普通样式文本允许排版器在断行后按上下文重新塑形。EPUB 已有分页时只用提取适配器，逐 run 读取实际字体、字形、位置、推进量、文本矩阵、方向和源字符串索引。保留原有行原点和裁剪。横中横、竖排、Ruby、上标、下标和路径文字按各自变换录制。附件占位符由图片或公式片段绘制。下划线、波浪线、删除线、强调符号及阴影由布局输出的装饰几何独立绘制。精确源区间和插入点由阅读器适配器同步导出，不能仅依赖 TextLine 的整体范围。

### 实际字体桥接

```swift
public protocol CoreTextFontBridge: FontProvider, MVGResources {
    func fontID(for actualFont: CTFont) throws -> FontID
    func makeLayoutAdapter() throws -> any CoreTextLayoutAdapter
}
```

这是可选细化协议，原有 FontProvider、MVGResources 与 CoreTextLayoutAdapter 保持原签名。逻辑上由 MVGCoreText 的集成层实现，依赖字体与资源协议，不能让 MVGFont 反向导入绘制层。每次打开分配独立 scopeID。同一桥接对象生成提取器并作为 MVGRecording 的 resources。提取器在布局任务内同步读取每个 CTRun 的实际 CTFont，调用 fontID(for:)。禁止跨隔离域传递行、框或延迟回读这些对象。

身份包含作用域、字体数据版本、面索引、有效可变轴、合成样式及影响轮廓的矩阵与光学尺寸。字号与定位按 GlyphRun 约定应用一次。相同实例稳定复用，回退字体逐 run 解析。注册阶段无法确认字体身份抛 invalidResource，缺少轮廓及可用位图抛 missingGlyph。彩色字形必须保留颜色与位图比例。finish 固定被引用字体及其数据的不可变租约，关闭文档后仍能按 ID 生成轮廓与位图。跨书拒绝解析其他作用域的 ID。无桥接能力时，适配器须证明等价或回到同一快照的系统绘制。

### 字形策略

| 策略 | 适用条件和约束 |
| --- | --- |
| automatic | 优先保证实际字体、位置及彩色字形完整。记录选中的后端，阈值由真机画质和耗时决定 |
| outline | 矢量放大、旋转、描边及复杂变换。按 FontID 和 glyph ID 共享轮廓 |
| glyphAtlas | 重复的常规正文字形。单色覆盖率与画刷分离，分配防串色边界，按整页像素相位取样 |
| nativeBitmap | 使用系统栅格化结果，保留 Emoji、彩色字体和小字号原生外观。缺少必要表示时报告能力不足 |

图集属于存储策略，原生位图也可以上传到图集。实现分别记录字形来源与实际存储位置。任何策略切换都不能改变 advance、行断点或点击位置。字形边缘灰度、对比度和细笔画保留情况需要与同设备 Core Text 输出对照，不能仅以 MSAA 采样数判定质量。

### 第三阶段实现边界

- [字体桥](Sources/SwiftMVG/CoreTextFonts.swift) 用数据描述符私有加载字体。封存时只保留引用的字面，每个字面缓存最多 4096 个归一化轮廓。空白字形只保留推进量。无轮廓且有墨迹的字形可请求位图。
- [布局提取](Sources/SwiftMVG/CoreTextAdapter.swift) 读取已排版的 CTLine 和 CTFrame，保留回退字体、行原点、竖排方向、矩阵、簇及插入点。横中横和 Ruby 由宿主提供独立定位的行。附件、装饰和独立 StyledText 塑形与断行仍由上层负责，当前不自动拆解 Ruby 属性。
- [图集](Sources/SwiftMVG/GlyphAtlas.swift) 在每个渲染器内按资源作用域、字形、线性变换、像素小数位置和文字策略缓存字形像素，达到 8 MiB 或 4096 项时清理。内置字体桥可跨列表复用不可变字形。外部资源按封存列表隔离，避免同一作用域的新快照读到旧字形。默认优先走矢量轮廓。强制图集用轮廓生成覆盖率，原生模式在 Core Text 快照上按最终像素相位直接绘制。彩色字形与单色覆盖率分批。
- 每页最多 1024 × 1024，字形四周留两个像素。相邻的普通混合纯色填充可共用一个 Metal 实例绘制，每批至多 65536 个实例。遇到裁剪、图形或子列表边界先结束当前批。每次编码独占上传纹理、实例缓冲与裁剪后的合成目标，计入 GPU 硬预算，直到命令结束。缓存淘汰不修改已准备或在途的图集页。当前跨帧复用 CPU 字形像素，GPU 图集页按提交上传。
- [双端测试](Tests/SwiftMVGTests/CoreTextTests.swift) 对照 CTLineDraw 和 CTFrameDraw。覆盖率误差取逐像素 alpha 绝对差之和除以参考 alpha 总和，另验彩色输出、局部与整页一致性，以及三帧在途时清空缓存的资源隔离。


### 第四阶段静态 SVG

[SVGDocument](Sources/SwiftMVG/SVGDocument.swift) 在格式层实现单页 MVGDocument 和 MVGPage，页号为 0。构造时解析并封存 DisplayList，后续整页、瓦片、异步提交和预算共用既有 Metal 后端。单纯变换不解析 XML。新的视口生成新列表。此入口不改变已冻结的协议。

- **几何**　[路径解析](Sources/SwiftMVG/SVGPath.swift) 共用双精度扫描器，兼容入口在构造 VectorPath 时才收窄至 Float。支持相对与绝对路径、椭圆弧、基本图形、变换列表、物理长度和百分比。根与嵌套视口处理 viewBox、preserveAspectRatio、meet、slice、none 和对齐。支持 g、defs、symbol 与文档内 use。
- **样式**　[样式解析](Sources/SwiftMVG/SVGStyle.swift) 依次应用继承值、表现属性、通配符、标签、类、ID 和内联声明。支持十六进制、RGB、RGBA、常用命名色及 currentColor。支持填充规则、描边连接与端点、整组透明度、单个基本图形的用户坐标裁剪。单行 text 由 Core Text 定位，支持锚点和基本文字装饰。
- **渐变**　[渐变适配](Sources/SwiftMVG/SVGGradient.swift) 支持线性、同心径向渐变、同类引用、渐变变换与三种延展模式。按真实几何边界计算 objectBoundingBox，先将几何逆变换到渐变坐标，再通过记录器恢复变换。渐变描边在变换前展开，避免非等比变换改变线宽。
- **资源与限制**　[图片](Sources/SwiftMVG/SVGImage.swift) 只接受内嵌 Base64 PNG 和 JPEG，缓存独立的图片子列表。UTF-8 输入上限 16 MiB，XML 深度与引用嵌套分别限制为 96 层，节点和绘制访问分别不超过 10 万次，图片总计不超过 16 Mi 像素。拒绝 DTD、实体声明、脚本、事件处理器和循环引用。解析失败不发布部分列表。
- **范围**　不支持网络或文件资源、外部样式表、复杂 CSS 选择器、动画、滤镜、软遮罩、图案、虚线、复合裁剪、tspan 和路径文字。未知绘制元素和已识别但无法表达的效果报 unsupportedFeature。非绘制元数据可忽略。HTML 表格的布局和边框冲突由上层确定。
- **验证**　[SVGTests](Tests/SwiftMVGTests/SVGTests.swift) 将真实 tiger.svg 的文档输出与旧路径入口逐通道比较，另用合成图验证大坐标精度、裁剪、视口重排、分组透明度、渐变与局部重放、文字、内嵌图片、符号复用及错误处理。旧入口与新入口共用路径扫描器，独立坐标和颜色断言用于发现共用逻辑的错误。

### 第四阶段 CSS 绘制

SwiftEBook 继续解释样式并生成页面布局，SwiftMVG 接收已解析的物理坐标、颜色、字形位置与图片标识。下列入口扩展具体记录器，保持 V1 协议和模块依赖不变。

- [盒几何](Sources/SwiftMVG/CSSBox.swift) 从边框盒推导内边距盒和内容盒。四个椭圆角按相邻半径之和统一缩小。每次复合操作保存绘制状态，在参数错误、取消或超限时撤销本次命令和待解析的图片引用。
- [多层背景](Sources/SwiftMVG/CSSBackground.swift) 从底色向前绘制，各层独立定位、裁剪、缩放、偏移和平铺。冻结图片后将单位图块映射到纹素，重复背景共用一次图片填充。水平和垂直的整周期线性渐变在渐变轴重复时使用连续色带，避免分数坐标上的相邻图块分别抗锯齿后出现透明缝。重复周期边界在色带采样间隔的百分之一内对齐，避免整页与局部重放选中相反的端点。线性渐变按角度投影盒尺寸，径向渐变允许独立横纵半径，锥形渐变旋转坐标系对齐起始角。透明色标按预乘 sRGB 插值，复用后端 512 个色带采样点。
- [边框](Sources/SwiftMVG/CSSBorder.swift) 支持独立边宽、颜色及 none、hidden、solid、double、dotted、dashed、inset、outset、groove、ridge。等宽同色实线使用奇偶填充。异色边按角部区域分割，合并同色几何。宿主可对共享网格线只录制一次。
- [文字装饰](Sources/SwiftMVG/CSSTextDecoration.swift) 按基线法向偏移，支持实线、双线、点线、虚线和波浪线。SVG 单行文字复用同一入口。路径在记录时生成，局部重放保持原始相位。
- [Metal 面积覆盖率](Sources/SwiftMVG/Kernels/fine.metal) 在单像素内对线性边界用梯形平均值，跨像素时只对相交区间积分，避免竖边用极小分母相除而产生瓦片色差。
- **限制**　渐变背景每个盒最多展开 4096 个图块，虚线边框每圈最多 4096 个周期，非实线和非双线装饰长度最多为粗细的 8192 倍。超限返回 capacityExceeded。space、round、复杂色彩空间、文字避墨分段、阴影和背景混合不在本轮接口内。宿主保留系统渲染路径。
- [回归测试](Tests/SwiftMVGTests/CSSDrawingTests.swift) 使用合成表格、真实 Core Text 中英文字形和 SVG 样例检查叠放顺序、边框、渐变、重复图片、装饰和失败回滚。整页与局部重放逐通道最大差不超过一个 8 位色阶。

### 第四阶段之后的共享包迁移（设计草案）

依赖方向见[共享基础层](../SwiftGraphicsCore/DESIGN.md)。上述第四阶段描述现有实现。迁移时保持 SwiftMVG 产品、SVGDocument(data:viewport:) 和已冻结的绘制接口。包内分区的目标依赖如下。

| 分区 | 依赖与约束 |
| --- | --- |
| 通用几何与画刷 | 使用 SwiftGraphicsCore 的 Geometry64、SRGBA。保留 Point64、Matrix64 和 RGBA 的公开身份及原有精度。在边界使用 SwiftGraphicsCoreCG，Metal 内核不解析颜色文本 |
| SVG 适配 | 使用 [SwiftSVG](../SwiftSVG/DESIGN.md) 的场景和 SwiftGraphicsCore。SwiftMVG.SVGDocument 内部调用 SwiftSVG.SVGDocument，双 import 客户端显式限定模块名。适配器先留在现有 Target 内，避免入口与下游 Target 互相引用 |
| CSS 盒绘制 | [SwiftCSS](../SwiftCSS/DESIGN.md) 的宿主传入物理边距、角半径、已定位装饰线与求值后的画刷。共用半径约束，保留边框分区、路径生成、图片 ID、渐变采样和事务性录制 |
| Metal 后端 | 只消费编译后的场景、文字和资源快照。禁止读取样式表、XML 或调用宿主资源服务 |

拟新增 MVGRecorder.recordSVG(_ scene: SwiftSVG.SVGScene) throws 供书内片段直接录制。先检查整组能力和资源，再在一次记录事务内转换路径、组状态、字形和图片。失败时回滚、报告具体原因，独立入口不自行选择电子书回退。已有入口的安全限制和单页行为保持不变。先验证旧客户端及真实 SVG 全页与瓦片，再逐项删除重复扫描器。冻结协议不增加必选方法。

### V1 字体、文字与画刷兼容迁移

第 7 节保留原有对外分工。迁移后，MVGFont、MVGText 和 MVGCoreText 的通用实现委托给 [SwiftGraphicsCore 与 SwiftGraphicsCoreCT](../SwiftGraphicsCore/DESIGN.md)。SwiftMVG 的平台适配文件直接依赖 SwiftGraphicsCoreCT、SwiftGraphicsCoreCG。MVGMetal 只接收录制结果。原有模块名、公开类型、枚举分支、构造器与协议要求均不变。适配器显式限定模块名，不重新导出共享模块。旧客户端仍只需 import SwiftMVG。

| V1 入口 | 转换与所有权 |
| --- | --- |
| FontProvider、CoreTextFontBridge、CoreTextFontProvider | 保留 [现有桥](Sources/SwiftMVG/CoreTextFonts.swift) 的入口。每个桥绑定一个共享注册表，scopeID 与 scope 按 UUID 字节序一一对应。fontID(for:)、行提取和资源冻结使用同一注册表。旧第三方实现无需实现新协议，不能取得实际实例时继续使用原桥 |
| SwiftMVG.FontID | 在作用域内维护 V1 UUID 与共享 FontID 的双向表。先检查作用域，再查完整实例。相同实例复用 UUID，跨域或缺失映射报 invalidResource。finish 连同被引用的映射冻结 FontSnapshot，在途重放不查活动会话 |
| FontDescriptor、FontMetrics | 家族转单元素列表，保留具体面、轴及 em 度量。旧 resolve 缺少字号，保持旧匹配行为，禁止臆造字号参与光学匹配。已排版文字按实际 CTFont 注册 |
| SwiftMVG.GlyphRun | 新适配器接收共享 TextSnapshot、对应 Paint 与每个 run 各自的稳定 UUID。按视觉顺序展开 UInt32、位置、向量和逐字矩阵，混合缺省矩阵补单位阵。保留字号、书写方向及 runToUser。来源簇与插入点由宿主另存。反向转换须保留原 UUID 和绘制状态，不能从字形号推测原文 |
| Brush、Stroke64、TextDrawingMode | 将共享填充与描边分别映射到记录器画刷及 fill、stroke、fillAndStroke。保留轮廓规则、两端线帽、连接、虚线与相位。图像画刷继续绑定原 ImageID。双圆焦点、非等价矩阵、插值或虚线无法表达时报告 unsupportedFeature，不能简化后提交 |
| MVGResources | 共享轮廓以 1 em 交付，位图转入原快照的图片资源，核对像素格式、边界和比例。GPU 图集、设备、相位、批次及提交预算仍归 SwiftMVG |

先验证旧实现和第三方 V1 客户端，再让新旧路径读取同一行与字体实例进行对照。检查字形序列、变换、像素、关闭后重放和跨书拒绝。缺字映射 missingGlyph，预算超限映射 capacityExceeded，取消原样传播。组内失败整组撤销。只有通过等价验证的调用点才改用共享实现，撤回时保留原桥及资源生命周期。第 7 节声明和摘要不变。

## 8. 后续实施计划

| 阶段 | 交付范围 | 进入下一阶段前的验证 |
| --- | --- | --- |
| 一 | 双精度几何、组合列表、资源快照、定位 GlyphRun、CompiledScene 与整页重放 | 嵌套裁剪及透明度正确，静态正文可复用 |
| 二 | 子列表索引、瓦片、有序分批、异步提交、硬预算、文字策略和在途保护 | 瓦片对照、取消和资源回收通过 |
| 三 | Core Text 适配、字体资源、字形轮廓缓存、图集和 Metal 批量绘制 | 既有布局导出无重排，混排、竖排和位图字形可用 |
| 四 | SVG 解析与绘制、CSS 背景、边框、渐变及文字装饰 | 对照真实 SVG、表格和固定页资源，记录未支持的效果 |
| 五 | EPUB 先接普通正文，再接表格、公式、固定版式和卷页快照 | 同书同配置对照页界、交互和翻页。功能未覆盖的页面保留原绘制路径 |
| 六 | PDF 内容流、嵌入字体、图片、裁剪、透明组和颜色管理 | 与现有 PDF 路径逐页对照，核验特殊字体与批注 |
| 七 | 共享缓存、调度和 Metal 呈现，按格式独立切换 | Mac 和 iPad 分别完成画质、内存、延迟和连续滚动验收 |

先以可切换后端做同一布局的对照。EPUB 和 PDF 各自满足验收条件后再调整默认路径。后续原生 Swift 塑形或段落排版实现需要单独评审字体兼容、Unicode 分段、双向文字、断行和 OpenType 特性的测试集。

## 9. 验收清单

| 阶段 | 用例 | 通过条件 |
| --- | --- | --- |
| 一 | 相同路径分别用 Scene 和记录器绘制 | 同设备、同变换、同模式的确定性样例像素一致。列表跨任务重放后指令数和资源快照不变 |
| 一 | 保存恢复、裁剪交集、透明组、异常指令 | 嵌套恢复后不漏裁剪。两个重叠不透明对象组成 50% 透明组，透明背景上重叠处 alpha 仍约 0.5。非法栈或缺失资源给出明确错误 |
| 一 | 字形与图片复用 | 更改缩放不重排字形，改变可见图片顺序不串图。释放文档后已封存列表仍可绘制 |
| 二 | 整页、索引开关、瓦片拼接三路对照 | 覆盖三种抗锯齿、非整数缩放、旋转、跨缝曲线和页面四角。索引开关结果一致。确定性图元拼接逐通道误差至多 1 个 8 位色阶，超限输出差异图并定位 |
| 二 | 密集与稀疏场景、超大画布 | 稀疏页的局部请求排除区外对象，遍历和编码计数下降。超出整页上限的画布仍能渲染合法小块 |
| 二 | 两个窗口、三个并发请求、乱序完成、取消和内存压力 | 无串帧、无过早复用，过期结果不发布。排空队列和释放输出后在途资源计数归零 |
| 二 | 强制溢出、设备不匹配、缓存不足、丢弃未提交命令 | 两种提交方式都不发布半成品。失败可重复观察，重试有界，无永久占用或死锁 |

### 封存和背压专项

- 用两个作用域复用同一外部 ID，交替封存、关闭、替换源数据，再对旧列表按两个倍率重放。图片、遮罩和延迟彩色字形均与封存时一致，关闭后源读取次数为零。注入中途失败，检查无列表发布、无租约残留，并复用记录器重试。
- 用 100 单位预算，已交付结果占 70，新计划需 40，立即返回 resourceBusy。释放结果后可准入。改为 70 单位已提交临时占用，托管等待，外部立即失败。补测全部名额未提交、取消与完成竞争、共享分配去重、Int.max 边界及释放后队列恢复。设备验收须采集实际分配和等待离队原因。

### V1 定量门槛

以下为实施验收目标，数值属于初始基线方案，不能解释为已测成绩。每个测试固定设备、系统、页面、窗口、倍率、字体与抗锯齿配置，报告实际样本数和失败数。

| 场景 | 测量方式和判据 |
| --- | --- |
| 双精度与接缝 | 原点及 ±8,388,608 偏移各测 0.25、0.5、0.75 像素位置，局部化误差 ≤ 1/256 像素。平移等价样例和瓦片拼接逐通道差 ≤ 1 |
| 编译复用 | 固定列表及预算，预热后交替两个倍率查询 100 个瓦片，新增编译、解析和布局次数均为 0。切换 priority 不新建内容键 |
| 有序分批 | 用 63、64、65、129 张独立纹理和跨边界的裁剪组，对比单批等效参考图，逐通道差 ≤ 1。不可切分的超限组必须显式失败，发布数为 0 |
| 字体与交互 | 两本同名字体的书交替 100 次，错误字体命中为 0。验证连字、组合符及双向插入点的合法位置集合。相同排版输入下页界和 UTF-16 范围完全一致 |
| 资源与提交 | 以 3 个在途名额跑 1,000 次提交，覆盖放弃、取消、溢出与乱序完成。峰值 ≤ 指定引擎预算，重试 ≤ maxRetries。释放输出、清理缓存并排空后在途数及未归还租约数均为 0 |
| 动态高亮 | 静态层可独立合成且常驻时，100 次位置变化后正文重新编码为 0，旧标记残留为 0。覆盖高亮在正文之前、之后两种顺序 |
| 宿主持续呈现 | 预热后固定速度滚动 30 秒，重复 3 次。对每个稳定刷新档位单独报告，目标为实际呈现帧数 ≥ 目标帧数的 99%，P95 帧间隔 ≤ 1.1 个刷新周期。统计不同内容的呈现时间，重复提交不计为新帧。刷新率变化先分段，样本不足标为未验证 |

呈现目标用于第七阶段。120 Hz 的周期约为 8.33 ms，60 Hz 约为 16.67 ms。单页冷栅格化另行报告耗时和吞吐量，不能把 8.33 ms 当成每张复杂页面的硬上限。同步报告每秒滚动的屏幕高度、预取命中率与资源配置，避免靠降低滚速掩盖退化。

### EPUB 和文字专项验收

- 使用跨章双叶、RTL 反序叶、图片叶和同章跨叶样例，按书脊与 UTF-16 区间验证命中。坐标往返误差不超过 0.01 逻辑点。不同书籍注册同名字体、不同轴和系统回退字体，核验 run 与资源 ID、彩色字形及关书后重放。正文不重新塑形。
- 以 [联合验证脚本](../../Tests/verify-swiftebook-v1.py) 编译宿主示例、桥接协议和外部调用。脚本对照真实包的全部 V1 声明。真实字形轮廓、像素与 GPU 票据由 SwiftMVG 包测试验证。

- 一、二阶段用合成 GlyphRun 和页面片段验证。切换抗锯齿和文字策略后位置不变。替换选区或朗读片段时静态子列表 ID 和排版次数保持不变。第二阶段另验证可独立合成且缓存命中的正文不重复编码，依赖背景的混合组按需重放。多次放置同一子列表时各自裁剪正确。
- 第三阶段在同一设备、字体版本、页面尺寸和缩放下对照 CTLineDraw 与新输出。覆盖中英文、阿拉伯文、连字、组合符、字体回退、竖排、横中横、Ruby、Emoji 和小字号正文。逐项核对字形位置、基线和缺字。强制图集淘汰与三帧在途，确认无槽位串用。
- 第五阶段对照可重排和固定版式 EPUB。相同布局的页首尾 UTF-16 范围、换行、书签与 CFI 往返位置保持一致。检查跨页选择、查词、朗读、链接、笔记预览、表格和路径文字命中。更改字号后回到同一段落，连续卷页和取消动画时不出现半页换代或页眉位移。
- 第七阶段按格式分别报告首屏、预取命中、反向翻页、文字图集命中率、峰值显存、每次动态更新的重录命令数和实际呈现帧间隔。区分冷启动与稳定阅读，保留旧路径同条件基线。

在 Mac 和 iPad 上分别记录冷、热缓存的页面记录、索引查询、CPU 编码、GPU 执行、排队等待及端到端耗时的 P50/P95，并记录命令数、资源峰值和命中率。对照同设备、同内容、同倍率和相同抗锯齿模式。持续滚动帧率由宿主实际呈现测量，独立包的 GPU 执行时间不能代替呈现帧率。
