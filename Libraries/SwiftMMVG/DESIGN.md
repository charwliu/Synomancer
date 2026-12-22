# SwiftMMVG 绘制与渲染接口设计

**状态**　第一、二阶段为待实现的接口契约，第三至七阶段为实施计划。当前可调用的 API 见 [README](README.md)。本设计保留现有 PDF 和 EPUB 阅读路径，接入由后续对照验收决定。

**目标**　SVG、PDF 和 EPUB 共用绘制列表、文字资源、Metal 栅格化和呈现能力。EPUB 继续由阅读器解释 XHTML/CSS、排版和分页。每份布局只记录一次静态内容，选区和朗读跟随只更新受影响的动态内容。固定版式可以直接缩放，可重排章节在可用行宽等排版条件改变时重新布局。

| 阶段 | 对外能力 | 完成标志 |
| --- | --- | --- |
| 一 | 可组合绘制列表、定位字形、资源快照、整页请求 | 同一正文可跨任务重放，替换高亮后字形位置与绘制顺序不变 |
| 二 | 分层索引、独立文字策略、瓦片重放、异步 Metal 提交 | 局部更新复用正文，瓦片拼接正确，多帧在途时资源互不覆盖 |

先在现有 SwiftMMVG 产品内实现。主机端用 Swift 6，GPU 端用 Metal。文档解析、PDFKit 交互、翻页调度和呈现不进入核心。后续拆分 Target 时，SVG 与 PDF 只依赖绘制、文字和资源接口，Metal 后端不依赖解析器。

## 1. 数据流和兼容性

```text
EPUB 章节 → Core Text 排版与分页 → 页面快照（绘制内容 + 独立交互映射）
SVG / PDF / EPUB 页面绘制内容 / 自定义绘制
    → MMVGContext（由 MMVGRecorder 实现）
    → finish() → MMVGDisplayList（页面坐标、资源快照、绘制顺序）
    → prepare(list, options) → PreparedScene（设备、变换、区域、可见指令）
    → encode → Metal → 完成检查 → 可发布的纹理
```

- 保留 [Scene](Sources/SwiftMMVG/Scene.swift) 和 [VectorRenderer](Sources/SwiftMMVG/Renderer.swift) 的同步入口及其默认面积抗锯齿。现有调用方无须迁移。第一阶段可将新列表重放到 Scene，复用 Encoding 和 Arena。第二阶段只替换重放与提交实现。
- 新列表不持有窗口、解析器、文件句柄、Metal 纹理或按倍率展平的曲线。固定页以文档修订、页索引、裁剪框和固有方向标识。可重排页还要绑定章节与布局修订，详见第 6 节。仅改变显示倍率、滚动位置、画布底色或抗锯齿不会触发重新排版。
- 下方 Swift 片段按顺序组成接口草案。协议表示调用方可依赖的能力，具体存储与构造器留给实现。新值类型应提供公开构造器，校验失败抛错。最后一节给出验收标准。

## 2. 第一阶段 · 记录绘制

### 页面和资源

```swift
import Foundation
import CoreGraphics
import Metal
import SwiftMMVG

public protocol MMVGDocument: Sendable {
    var pageCount: Int { get }
    func page(at index: Int) async throws -> any MMVGPage
}

public protocol MMVGPage: Sendable {
    var bounds: CGRect { get }
    func displayList() async throws -> any MMVGDisplayList
}

public protocol MMVGDisplayList: Sendable {
    var id: UUID { get }
    var bounds: CGRect { get }
    var commandCount: Int { get }
}

public struct ImageID: Hashable, Sendable { public let value: UUID }
public struct FontID: Hashable, Sendable { public let value: UUID }

public enum TextOrientation: Sendable {
    case horizontal, verticalRightToLeft, verticalLeftToRight
}

public enum TextDrawingMode: Sendable {
    case fill
    case stroke(Stroke)
    case fillAndStroke(strokePaint: Paint, style: Stroke)
}

public struct GlyphRun: Sendable {
    public let id: UUID
    public let font: FontID
    public let fontSize: Float
    public let glyphs: [UInt32]
    public let positions: [Point]
    public let advances: [Point]
    public let orientation: TextOrientation
    public let glyphTransforms: [Transform]?
    public let runToUser: Transform
    public let drawingMode: TextDrawingMode
}

public struct GlyphBitmap: Sendable {
    public let image: ImageID
    public let boundsInEm: CGRect
    public let isColor: Bool
}

public protocol MMVGResources: Sendable {
    func image(_ id: ImageID) throws -> CGImage
    func outline(font: FontID, glyph: UInt32) throws -> VectorPath?
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap?
}
```

页索引从 0 开始，SVG 按单页处理。MMVGDocument 表示页数已知的稳定分页结果。EPUB 按需分页期间直接交付已完成的页面快照，无需先求出全书 pageCount。适配器负责 PDF 页框、固有旋转、坐标翻转和 SVG 的 viewBox 映射。输出页面以左上为原点、向右向下为正。PDF 使用点，SVG 使用解析后的用户单位，EPUB 使用布局器给出的页面逻辑点。可变视口若触发 SVG 百分比布局重算，必须生成新列表。调用方仅需缩放时不重新排版。

资源 ID 标识不可变内容版本。finish 时固定资源提供者及所引用的图片和字体版本，验证 ID 可解析。允许以不可变字库数据延迟生成轮廓和位图，不能回读已关闭的 EPUB 或 PDF。资源提供者负责并发安全，禁止共享仍会被修改的图片数据。FontID 区分字体文件修订、字体面、可变轴与合成样式。字体回退后按实际字体分 run。

**GlyphRun 的唯一定位规则**

- glyphs、positions、advances 按视觉绘制顺序等长，逐字形变换允许为空，否则必须等长。fontSize 为有限正数。位置为相对 run 原点的绝对偏移，单位为页面逻辑单位。advances 供度量使用，重放时不能再累加。结合符允许零推进，双向文字的位置不必单调。
- 资源轮廓以 1 em 归一化，原点为字形基线，Y 向下。对第 i 个字形依次应用字号缩放、可选局部变换、positions[i] 平移、runToUser、当前 CTM 和 pageToPixels。runToUser 映射到当前列表的用户空间，嵌套列表仍受父变换控制。orientation 仅提供书写方向，禁止再隐式旋转。适配器只做一次坐标翻转。
- outline 返回 nil 表示无轮廓，空路径表示已知无墨迹，如空格。位图 boundsInEm 保留基线偏移，单色遮罩使用画刷，彩色字形保留原色并应用透明度。两种表示都不可用时返回 missingGlyph，由宿主决定回退，不能静默漏字。PDF 直接提交已定位字形，文字裁剪需独立累积轮廓，禁止将不可见文本绘制为可见内容。

图片在录制时使用 ImageID。准备阶段将本次可见图片映射到稠密纹理槽。现有 Paint.image(Int) 仅在旧接口和内部编码中使用，新接口收到裸索引时拒绝记录。图片输入在准备阶段统一成预乘 sRGB 纹理。跨页面共享解码图和字形轮廓，GPU 资源另外按设备区分。

### 图形状态和命令

```swift
public protocol MMVGContext: AnyObject {
    var transform: Transform { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Transform) throws
    func setOpacity(_ value: Float) throws
    func setBlend(_ mode: Blend) throws
    func clip(_ path: VectorPath, rule: FillRule) throws
    func fill(_ path: VectorPath, paint: Paint, rule: FillRule) throws
    func stroke(_ path: VectorPath, paint: Paint, style: Stroke) throws
    func drawImage(_ image: ImageID, in rect: CGRect) throws
    func drawGlyphs(_ run: GlyphRun, paint: Paint) throws
    func draw(_ child: any MMVGDisplayList, transform: Transform, opacity: Float) throws
    func beginLayer(opacity: Float, blend: Blend) throws
    func endLayer() throws
}

public protocol MMVGRecording: MMVGContext {
    init(bounds: CGRect, resources: any MMVGResources) throws
    func finish() throws -> any MMVGDisplayList
}
```

MMVGRecorder 由单个任务独占。初始变换为单位矩阵，透明度为 1，混合为 normal，裁剪为页面边界。所有变换沿用现有列向量约定，concat(M) 更新为 CTM × M。平移、旋转和缩放可直接使用 Transform 工厂方法。

| 操作 | 必须保持的语义 |
| --- | --- |
| save / restore | 保存和恢复变换、透明度、混合和裁剪链。栈为空或跨图层恢复时抛错 |
| clip | 按调用时的 CTM 固定路径，与现有裁剪求交。后续变换不移动已有裁剪。空裁剪屏蔽绘制，restore 可恢复 |
| fill / stroke | 每次记录独立路径和样式。描边在用户空间构造后变换。单对象透明度只应用一次 |
| drawImage / drawGlyphs | 图片完整映射到目标矩形，字形保持原始顺序与定位。不得在重放时重新排版 |
| draw(child) | 按调用位置插入已封存子列表，继承父裁剪，使用父 CTM × 子变换。子状态不得泄漏。显式透明度与父透明度在组合结果上只应用一次 |
| beginLayer / endLayer | 第一阶段支持隔离组。子组继承变换和裁剪，内部透明度与混合重置为 1 和 normal。合成时应用父透明度乘组透明度及显式组混合一次，随后恢复父状态 |
| finish | 要求状态栈和图层栈平衡，允许空列表。成功后封存记录器，禁止再次写入或结束 |

Blend.clip 属于底层裁剪控制值，禁止作为用户的合成模式。拒绝非有限坐标、不可逆矩阵、非法描边和超出 [0, 1] 的透明度。失败操作不得留下半条命令。现有内核不能精确表达的效果必须返回明确的 unsupportedFeature，不能静默丢弃。虚线、软遮罩、非隔离组、挖空组、复杂色彩空间和 SVG 滤镜由后续格式阶段补齐。

内部保留绘制顺序、图形状态快照、共享裁剪链、组层次及保守包围盒。对外不暴露 Metal 标签、缓冲区偏移和可变命令数组。状态可去重，重叠图形不得为了合并画刷而改变顺序。

### 组合和替换

父列表强持有子列表和各自的资源快照，只能引用已完成的列表。相同子列表可按不同变换重复出现，保留每次放置的顺序和边界。拒绝循环引用和超过实现深度限制的嵌套。commandCount 统计本级命令，编码预算按展开后的可见命令计费。

录制时将高亮、选区、朗读标记等放在实际绘制顺序指定的位置。更新时仅录制有变化的子列表并生成新的父列表，未变化子列表保留原 ID。分组透明度、依赖背景的混合、跨组裁剪都必须保持原有语义。只有独立可合成的片段才能缓存成透明纹理。遇到不可分割的混合组时重放最小完整组，不能把全部动态内容移到最上层。

## 3. 两阶段共用的渲染契约

```swift
public struct PixelRect: Hashable, Sendable {
    public let x, y, width, height: Int
}

public enum TextRasterization: Hashable, Sendable {
    case automatic, outline, glyphAtlas, nativeBitmap
}

public enum TextAntialiasing: Hashable, Sendable {
    case automatic, grayscale, none
}

public struct RenderOptions: Sendable {
    public let canvas: PixelRect
    public let pageToPixels: Transform
    public let region: PixelRect
    public let bleed: Int
    public let background: RGBA
    public let antialiasing: Antialiasing
    public let textRasterization: TextRasterization
    public let textAntialiasing: TextAntialiasing
}

public protocol RenderedTile: Sendable {
    var region: PixelRect { get }
    var sample: PixelRect { get }
    var texture: any MTLTexture { get }
}
```

所有像素矩形采用整数半开区间。canvas 原点为零，宽高为正。pageToPixels 包含设备像素比例、用户缩放和额外旋转，映射到整页像素坐标。不得再次乘屏幕比例。region 为非空的画布内显示区域，bleed 为非负外扩像素。所有加减、乘法和取整必须检查溢出。整页请求使用 region = canvas、bleed = 0。默认透明背景和 .area，PDF 可显式选择白底。

```text
sample         = intersect(expand(region, bleed), canvas)
pageToTexture  = translate(-sample.x, -sample.y) × pageToPixels
sourceOrigin   = region.origin - sample.origin
sourceSize     = region.size
```

输出纹理大小等于 sample.size。返回值保留 region 与 sample，宿主只合成内部有效区域。背景在纹理初始化时应用一次。输出沿用单采样、预乘 RGBA8Unorm，.msaa8 和 .msaa16 只改变覆盖率计算。发布后的纹理按只读使用，跨任务传递须满足 Metal 和 Swift 6 的资源隔离约束。

文字两项默认均为 automatic。文字栅格化策略选择字形表示，文字抗锯齿控制单色墨迹的覆盖率，矢量 antialiasing 只控制普通路径。第一阶段可使用独立的面积覆盖文字遮罩及原生位图。第二阶段把策略解析和字形批次接入 prepare，第三阶段启用图集。不得因为开启 16× MSAA 而改变正文度量或自动放大文字缓存。强制指定尚未支持的策略返回 unsupportedFeature。自动策略可在兼容实现间选择，结果应记录实际策略及版本用于诊断和缓存。

**边界示例**　画布 1000 × 800，右下瓦片 region 为 (512, 512, 488, 288)，bleed 为 2。采样区为 (510, 510, 490, 290)，输出为 490 × 290。从纹理 (2, 2) 起取 488 × 288 合成。左上瓦片从 (0, 0) 取样。禁止在每块瓦片独立拟合或舍入页面变换。

### 第一阶段的整页入口

```swift
public protocol MMVGRendering: Sendable {
    func render(_ list: any MMVGDisplayList, options: RenderOptions) async throws -> any RenderedTile
}
```

新增 MMVGRenderer 实现此协议。第一阶段只接收整页请求，局部请求返回 unsupportedFeature。可用独立串行执行器桥接旧的同步 VectorRenderer，禁止在主线程或共享协作线程池中阻塞等待 GPU。第二阶段保持同一签名并支持局部请求。整页与瓦片共用 render，避免再引入一组独立的缩放和裁剪参数。

## 4. 第二阶段 · 空间索引和局部重放

1. **建索引**　按页面坐标为叶子绘制命令建立不可变的包围盒层次结构（BVH）。允许第一次局部请求时惰性构建，同一列表并发访问只构建一次。命令保留原始序号和祖先组 ID。描边范围包含端帽、斜接和非均匀变换，模糊包含核的有效半径。不能证明范围时以整个组或整页为界。
2. **查询**　将 sample 扩大抗锯齿保守边界后，通过 pageToPixels 的逆矩阵映射四角，取向外包围盒。候选集允许多选，不能漏选。索引只减少遍历量，最终裁剪仍由真实路径决定。
3. **重放**　按原始序号恢复候选的状态及祖先裁剪、透明组和闭合命令。共享组只开启一次。排除与区域无关的绘制，保留背景依赖。对于不能局部求值的效果，先求出所需的更大源区并裁回 sample，能力不足时显式报错。
4. **编码**　先选择可见指令再分配 GPU 缓冲区。维持全页采样相位，使用同一条路径的同一展平精度。仅在最终映射时减去 sample 原点。内部 Metal 的 16 × 16 像素工作瓦片与宿主请求的缓存瓦片各自独立。

**组合列表的局部更新**　父索引记录每次放置的变换、裁剪及子边界。查询时将相交区域逆变换到子空间，复用子索引。文字按 run 和字形实际墨迹范围建界，覆盖负边距、描边、注音、装饰及阴影。替换片段的脏区取新旧边界并集，扩展到受影响的混合组和滤镜范围。先恢复原有背景再重放受影响部分，避免移除选区后残留颜色。只更新动态层时允许重新合成有效区，静态文字的排版、编码和可复用纹理应保持命中。

当前每次编码最多 65,536 条绘制指令、64 张外部图片、256 个 256 × 256 像素分区。临时缓冲区还受设备上限和 512 MiB 上限约束。这些限制作用于选取后的批次。超大画布允许小区域请求。单个区域仍超限时应报告 capacityExceeded，宿主可缩小区域。不得截断命令，也不能假定减小区域一定能解决图片或绘制数超限。

## 5. 第二阶段 · 异步 Metal 提交

```swift
public protocol PreparedScene: Sendable {
    var listID: UUID { get }
    var options: RenderOptions { get }
    var region: PixelRect { get }
    var sample: PixelRect { get }
    var deviceID: UInt64 { get }
}

public protocol EncodedRender: Sendable {
    func completion() async throws
}

public protocol MMVGMetalRendering: MMVGRendering {
    func prepare(_ list: any MMVGDisplayList, options: RenderOptions) async throws -> any PreparedScene
    func encode(
        _ scene: any PreparedScene,
        into texture: any MTLTexture,
        commandBuffer: any MTLCommandBuffer
    ) throws -> any EncodedRender
}
```

MMVGRenderer 初始化时绑定设备和资源预算。prepare 可异步解析资源、查询索引并准备管线。PreparedScene 固定本次请求的完整选项和设备，只读，可重复编码。encode 同步记录命令，不持有跨 await 的活动编码器。宿主必须独占尚未入队的命令缓冲区，结束已有编码器，提供同设备、尺寸等于 sample、支持 shaderWrite 的单采样二维 RGBA8Unorm 纹理。后续采样还需要 shaderRead。输出不能与正在读取的输入别名。

| 责任 | render 托管提交 | prepare + encode 外部提交 |
| --- | --- | --- |
| 分配输出、创建和提交命令缓冲区 | 引擎 | 宿主 |
| 借用临时资源、编码、注册完成回调 | 引擎 | 引擎 |
| 等待 | 异步等待完成后返回纹理 | 宿主 commit 后 await 票据的 completion() |
| GPU 溢出 | 在预算内扩容并以新命令缓冲区有限重试 | 票据返回 capacityExceeded，引擎更新容量估计，宿主决定是否重新 prepare 并提交 |
| 结果发布 | 返回成功且调用方代次仍有效 | 票据成功且宿主代次仍有效 |

外部 encode 不调用 commit、present 或 waitUntilCompleted。所有能提前发现的错误应在写入第一条命令前报告。若编码中途失败，宿主必须丢弃整条命令缓冲区。成功编码后宿主负责最终提交或释放未提交缓冲区，未提交时不得等待票据。禁用自动资源保留的命令缓冲区在首版拒绝使用。

**发布条件**　[当前渲染器](Sources/SwiftMMVG/Renderer.swift) 在 GPU 完成后检查 Arena 的 bump.failed。新接口同样需要同时确认 Metal 成功和失败标志为零。外部命令缓冲区可包含其他工作，但不能直接无条件呈现尚未验证的纹理。首版先写离屏纹理，成功后再交给呈现队列。失败时保留上一张有效纹理。

**资源生命周期**

- 每次 encode 独占一份可写 Arena、间接调度参数及输出。管线和不可变图片共享。可变渐变表不能被下一帧覆盖，按版本持有或使用独立槽。每个在途请求都要计入预算。
- 已提交工作由完成回调持有资源租约，票据提前释放或调用方取消都不能提前归还。回调读取错误与计数后只归还一次，解除资源引用，唤醒等待者。未提交缓冲区被丢弃时随之释放租约，避免回调强持有命令缓冲区形成循环。输出纹理由返回对象或宿主持有，不能在合成仍在读取时重用。
- 资源不足时，托管请求异步排队并允许取消。外部 encode 立即返回 resourceBusy，避免阻塞宿主提交线程。预算按实际唯一分配统计，区分缓存、在途和峰值，淘汰只释放空闲资源。
- 取消在准备前、提交前和完成后检查。提交前取消直接终止，提交后等待 GPU 安全回收并丢弃结果。外部提交的宿主负责抑制过期结果。completion 可重复等待，成功或失败结果保持一致，取消一个等待者不影响其他等待者。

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
| 准备结果 | 子列表 ID、放置变换、相关父状态、设备、完整 RenderOptions、解析后策略、编码版本 | 变换、采样区、抗锯齿等变化重新准备 |
| 完成纹理 | 准备结果键、像素格式、输出颜色空间、渲染版本 | 只缓存通过完成检查的结果 |

合成结果的键包含父列表 ID 和有序子列表引用。跨帧复用的静态片段单独以透明底准备，键中仅包含该片段实际依赖的状态，不包含外层页面修订或无关兄弟片段的 ID。相同请求可以合并，等待者分别持有取消权。窗口滚动不应清空页面列表。宿主已有瓦片缓存时由宿主拥有完成纹理缓存，引擎不再保留第二份。显示代次用于丢弃过期回调，不参与不可变内容的身份计算。

## 6. Synomancer 集成边界

[ReaderPDFRaster 与调度器](../../Applications/Synomancer/Reader/ReaderPDFRendering.swift) 已按整页 size、有效区 region、采样区 sample 和 bleed 划分任务，默认边长 512 像素、外扩 2 像素。后续适配器从同一整页像素网格生成 RenderOptions。若来自 CGRect 的边界带小数，先统一计算全页整数边界和公共切线，不能分别给相邻瓦片向外取整。校验推导的 sample 与调度器一致，禁止二次外扩或重复旋转。

现有调度器继续管理优先级、预渲染、换向、缓存预算和显示代次。未来切换时更新 rasterVersion，并将抗锯齿模式纳入缓存身份。正文和可变批注维持独立修订。阅读器负责 PDFKit 的搜索、选区、链接及交互。前两阶段不替换现有 drawPDFPage 调用，不引入 PDF 或 SVG 文件解析器。

### EPUB 页面快照和交互

[ReaderEPUBLayout](../../Applications/Synomancer/Reader/ReaderEPUBLayout.swift) 保留断行、分页、列布局、表格、注音和命中几何。[ReaderEPUBPageView](../../Applications/Synomancer/Reader/ReaderEPUBPageView.swift) 负责视口裁切、手势及卷页快照。[ReaderEPUBFixedPage](../../Applications/Synomancer/Reader/ReaderEPUBFixedPage.swift) 保留固定页的变换、路径文字、嵌入图片和可访问性信息。适配器消费这些布局结果，输出以下阅读器侧快照。该类型不进入 SwiftMMVG 公共产品。

```swift
public struct PageRevision: Hashable, Sendable {
    public let layout: UInt64
    public let appearance: UInt64
    public let overlay: UInt64
}

public struct TextCluster: Sendable {
    public let sourceUTF16: Range<Int>
    public let runID: UUID
    public let glyphRange: Range<Int>
    public let hitBounds: CGRect
}

public protocol InteractionMap: Sendable {
    var clusters: [TextCluster] { get }
    func sourceOffset(at pagePoint: CGPoint) -> Int?
    func selectionRects(for sourceUTF16: Range<Int>) -> [CGRect]
    func hitIDs(at pagePoint: CGPoint) -> [UUID]
}

public struct ReaderPageSnapshot: Sendable {
    public let chapterID: String
    public let sourceUTF16: Range<Int>
    public let revision: PageRevision
    public let displayList: any MMVGDisplayList
    public let interactionMap: any InteractionMap
}
```

- 快照隶属书籍会话和内容修订。以章节内 UTF-16 半开区间衔接现有 NSRange，保存与 EPUB CFI、锚点及原文范围的映射。页码只用于当前布局。重新分页后按阅读锚点定位，双页的左右页各持有自己的快照。
- TextCluster.runID 引用同一布局快照中的 GlyphRun.id，glyphRange 为该 run 内的字形下标半开区间。仅更新高亮时保留 run ID。重排后重新建立映射，持久化书签使用原文锚点。
- 字符、字形和视觉顺序可能是多对多关系。一个簇可跨多个 run，用多条映射记录。连字、组合符号、双向文本、注音、合字、附件和合成断字符由排版层维护源位置与插入点。选择和朗读不能根据图集像素或字形数组下标反推原文。
- hitBounds 用于粗筛。链接、脚注、图片、笔记与高亮按原有变换和裁剪精确命中，必要时保留路径几何。无障碍阅读顺序来自文档。页面坐标转屏幕坐标时统一应用 viewportCrop、列及双页偏移，命中走逆变换。不可将依赖主线程的视图对象放进 Sendable 快照。
- 呈现时原子替换同一布局修订的画面与交互映射。布局变化前继续使用上一份完整快照。卷页动画固定起止快照，页眉、工具栏和页角书签留在阅读器视图层。取消翻页或窗口尺寸变化后丢弃过期结果。

| 页面 | 现有绘制顺序，按片段保留 |
| --- | --- |
| 可重排正文 | 纸张、内嵌表格底图与浮图 → 高亮和选区 → 正文列及随文对象 → 跨栏图和后续插图 → 注音搜索命中 |
| 独立表格 | 表格背景和网格 → 高亮和选区 → 单元格文字 → 注音搜索命中 |
| 固定版式 | 原始图层与嵌入 SVG → 按原路径裁剪和变形的高亮、选区 → 注音搜索命中 |

**失效示例**　朗读从句 A 移到句 B 时，只增加 overlay，重建标记片段，重绘 A、B 的联合脏区。纯色主题切换增加 appearance，更新用到该颜色的资源，保留布局和单色字形遮罩。字号、字体回退度量、行距或可用列宽改变时增加 layout，重新分页并映射选区。固定版式仅改变显示比例时只更新请求。三项修订与章节和页面身份共同校验最终合成结果，禁止将 overlay 加入静态正文缓存键。

### 共享呈现的范围

PDF 和 EPUB 可共享预算管理、在途任务去重、前后向预渲染、纹理池、提交票据和显示统计。队列按会话与窗口隔离，按实际分配统一记账。PDF 保留按视口预测瓦片的策略。EPUB 按阅读方向预取相邻完整页或双页组合，连续模式可复用局部请求。卷页、窗口工具栏、PDFKit 交互和 Handoff 继续由应用管理。

## 7. MMVGText 和 Core Text 的边界

**近期交付**　先能重放系统已排版的文字。EPUB 接入时读取已有的 CTFrame、CTLine 和 CTRun。PDF 直接提供已定位的字形和字体资源。两条路径都能绕过重新塑形。完整的纯 Swift 塑形、断行和排版引擎属于长期选项，不作为 EPUB 或 PDF 接入的前提。

| 逻辑模块 | 拥有的职责 | 边界 |
| --- | --- | --- |
| MMVGCore | 几何、画刷、裁剪、列表、基本资源身份 | 不依赖文档与视图。共享绘制值类型放在依赖图下层 |
| MMVGFont | 字体描述、字体匹配接口、字体度量、FontID、轮廓及位图来源 | 引用稳定字体面，不公开 CTFont |
| MMVGText | 样式文本、字形序列、行、文本框、装饰、塑形与布局协议 | 以 Swift 值传递结果，不依赖 Core Text 或 Metal |
| MMVGCoreText | 字体匹配与回退、塑形、断行、提取已有排版、原生字形位图 | Core Text 对象留在适配器内，转换为可共享快照 |
| MMVGMetal | 字形遮罩、图集、实例批次、路径与图像合成 | 不解释 Unicode、CSS 或 PDF 操作符 |
| SwiftMMVG | 对外绘制上下文、记录器、统一渲染入口 | 组合下层能力，避免 MMVGCore 与 MMVGText 相互依赖 |

以上是逻辑分工。实际拆分时，MMVGContext 等引用 GlyphRun 的协议放在依赖 MMVGText 的绘制层，几何与资源 ID 放在基础层。MMVGCoreText 和 MMVGMetal 可以各自实现下层协议，互不导入。现有 VectorPath.text 保持兼容，作为单行轮廓便利接口，阅读器不把正文预先拼成一条大路径。

### 文字接口方向

下方为第三阶段可替换协议草案。StyledText 表示已经解析样式的段落，字体选择、语言、脚本、方向及 OpenType 特性由生产者提供。TextLine 中每个 run 的位置已包含行基线变换，bounds 用于度量和命中，不再叠加一次偏移。

```swift
public protocol StyledText: Sendable {
    var string: String { get }
    var spans: [TextSpan] { get }
}

public struct TextSpan: Sendable {
    public let sourceUTF16: Range<Int>
    public let preferredFonts: [FontID]
    public let fontSize: Float
    public let language: String?
    public let script: String?
    public let rightToLeft: Bool?
    public let features: [String: Int]
}

public struct TextLine: Sendable {
    public let sourceUTF16: Range<Int>
    public let bounds: CGRect
    public let runs: [GlyphRun]
}

public struct TextFrame: Sendable {
    public let lines: [TextLine]
    public let consumedUTF16: Range<Int>
}

public protocol TextShaper: Sendable {
    func shape(_ text: any StyledText, orientation: TextOrientation) throws -> [GlyphRun]
}

public protocol TextLayoutEngine: Sendable {
    func layout(_ text: any StyledText, in bounds: CGRect,
                orientation: TextOrientation) throws -> TextFrame
}
```

已有排版的适配接口单独放在 MMVGCoreText。输入的行或文本框在所属排版任务内同步读取，输出只含 Swift 值。lineToUser 和 frameToUser 已包含基线或框位置及坐标系转换。适配器使用与记录器共享的字体注册表，保证输出 FontID 能解析到同一字体面。

```swift
import CoreText

public protocol CoreTextLayoutAdapter {
    func extract(_ line: CTLine, lineToUser: Transform) throws -> TextLine
    func extract(_ frame: CTFrame, frameToUser: Transform) throws -> TextFrame
}
```

CoreTextFontProvider、CoreTextShaper 和 CoreTextLayoutEngine 首先实现系统后端。普通样式文本允许排版器在断行后按上下文重新塑形。EPUB 已有分页时只用提取适配器，逐 run 读取实际字体、字形、位置、推进量、文本矩阵、方向和源字符串索引。保留原有行原点和裁剪。横中横、竖排、Ruby、上标、下标和路径文字按各自变换录制。附件占位符由图片或公式片段绘制。下划线、波浪线、删除线、强调符号及阴影由布局输出的装饰几何独立绘制。精确源区间和插入点由阅读器适配器同步导出，不能仅依赖 TextLine 的整体范围。

### 字形策略

| 策略 | 适用条件和约束 |
| --- | --- |
| automatic | 优先保证实际字体、位置及彩色字形完整。记录选中的后端，阈值由真机画质和耗时决定 |
| outline | 矢量放大、旋转、描边及复杂变换。按 FontID 和 glyph ID 共享轮廓 |
| glyphAtlas | 重复的常规正文字形。单色覆盖率与画刷分离，分配防串色边界，按整页像素相位取样 |
| nativeBitmap | 使用系统栅格化结果，保留 Emoji、彩色字体和小字号原生外观。缺少必要表示时报告能力不足 |

图集属于存储策略，原生位图也可以上传到图集。实现分别记录字形来源与实际存储位置。任何策略切换都不能改变 advance、行断点或点击位置。字形边缘灰度、对比度和细笔画保留情况需要与同设备 Core Text 输出对照，不能仅以 MSAA 采样数判定质量。

## 8. 后续实施计划

| 阶段 | 交付范围 | 进入下一阶段前的验证 |
| --- | --- | --- |
| 一 | 组合列表、资源快照、定位 GlyphRun、整页重放 | 嵌套裁剪及透明度正确，静态正文可复用 |
| 二 | 子列表索引、瓦片、异步提交、文字策略和在途保护 | 瓦片对照、取消和资源回收通过 |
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

### EPUB 和文字专项验收

- 一、二阶段用合成 GlyphRun 和页面片段验证。切换抗锯齿和文字策略后位置不变。替换选区或朗读片段时静态子列表 ID 和排版次数保持不变。第二阶段另验证可独立合成且缓存命中的正文不重复编码，依赖背景的混合组按需重放。多次放置同一子列表时各自裁剪正确。
- 第三阶段在同一设备、字体版本、页面尺寸和缩放下对照 CTLineDraw 与新输出。覆盖中英文、阿拉伯文、连字、组合符、字体回退、竖排、横中横、Ruby、Emoji 和小字号正文。逐项核对字形位置、基线和缺字。强制图集淘汰与三帧在途，确认无槽位串用。
- 第五阶段对照可重排和固定版式 EPUB。相同布局的页首尾 UTF-16 范围、换行、书签与 CFI 往返位置保持一致。检查跨页选择、查词、朗读、链接、笔记预览、表格和路径文字命中。更改字号后回到同一段落，连续卷页和取消动画时不出现半页换代或页眉位移。
- 第七阶段按格式分别报告首屏、预取命中、反向翻页、文字图集命中率、峰值显存、每次动态更新的重录命令数和实际呈现帧间隔。区分冷启动与稳定阅读，保留旧路径同条件基线。

在 Mac 和 iPad 上分别记录冷、热缓存的页面记录、索引查询、CPU 编码、GPU 执行、排队等待及端到端耗时的 P50/P95，并记录命令数、资源峰值和命中率。对照同设备、同内容、同倍率和相同抗锯齿模式。持续滚动帧率由宿主实际呈现测量，独立包的 GPU 执行时间不能代替呈现帧率。
