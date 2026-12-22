# SwiftMMVG 绘制与渲染接口设计

**状态**　第一、二阶段的目标契约，供实现和评审使用。当前可调用的 API 见 [README](README.md)。本文没有改变应用的默认 PDF 渲染路径。

**目标**　SVG 和 PDF 适配器各自解释文档，向同一个绘制上下文发出指令。页面内容只记录一次。窗口改尺寸、滚动、放大和切换抗锯齿时，复用页面记录，按需生成整页或瓦片纹理。

| 阶段 | 对外能力 | 完成标志 |
| --- | --- | --- |
| 一 | 图形状态、不可变绘制列表、资源引用、统一整页请求 | 同一份列表能跨任务重放，结果与直接绘制一致 |
| 二 | 空间索引、局部重放、异步渲染、外部命令缓冲区 | 瓦片拼接通过对照测试，多帧在途时资源互不覆盖 |

先在现有 SwiftMMVG 产品内实现。主机端用 Swift 6，GPU 端用 Metal。文档解析、PDFKit 交互、翻页调度和呈现不进入核心。后续拆分 Target 时，SVG 与 PDF 只依赖绘制、文字和资源接口，Metal 后端不依赖解析器。

## 1. 数据流和兼容性

```text
SVG / PDF / 自定义绘制
    → MMVGContext（由 MMVGRecorder 实现）
    → finish() → MMVGDisplayList（页面坐标、资源快照、绘制顺序）
    → prepare(list, options) → PreparedScene（设备、变换、区域、可见指令）
    → encode → Metal → 完成检查 → 可发布的纹理
```

- 保留 [Scene](Sources/SwiftMMVG/Scene.swift) 和 [VectorRenderer](Sources/SwiftMMVG/Renderer.swift) 的同步入口及其默认面积抗锯齿。现有调用方无须迁移。第一阶段可将新列表重放到 Scene，复用 Encoding 和 Arena。第二阶段只替换重放与提交实现。
- 新列表不持有窗口、解析器、文件句柄、Metal 纹理或按倍率展平的曲线。页面身份由内容修订、页索引、裁剪框和固有方向共同决定。内容变更产生新的列表身份。缩放、滚动、背景色和抗锯齿仅改变渲染请求。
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

public struct GlyphRun: Sendable {
    public let font: FontID
    public let glyphs: [UInt32]
    public let positions: [Point]
    public let glyphTransform: Transform
}

public protocol MMVGResources: Sendable {
    func image(_ id: ImageID) throws -> CGImage
    func outline(font: FontID, glyph: UInt32) throws -> VectorPath
}
```

页索引从 0 开始，SVG 按单页处理。适配器负责 PDF 页框、固有旋转、坐标翻转和 SVG 的 viewBox 映射。输出页面以左上为原点、向右向下为正。PDF 使用点，SVG 使用解析后的用户单位。可变视口若触发 SVG 百分比布局重算，必须生成新列表。调用方仅需缩放时不重新排版。

资源 ID 标识不可变内容版本。记录器创建时接受资源集合，finish 时固定所引用图片和字形的快照，缺失资源立即报告。跨任务共享时禁止依赖仍会被修改的图片数据提供者。字形路径采用归一化的字体坐标，先应用 glyphTransform，再加每个字形的绝对位置，最后应用当前图形变换。字形和位置数量必须一致。字体身份包含字库、字体面和可变轴设置。普通文字由排版层生成字形序列，PDF 已定位字形直接重放。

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
| beginLayer / endLayer | 第一阶段支持隔离组。子组继承变换和裁剪，内部透明度与混合重置为 1 和 normal。合成时应用父透明度乘组透明度及显式组混合一次，随后恢复父状态 |
| finish | 要求状态栈和图层栈平衡，允许空列表。成功后封存记录器，禁止再次写入或结束 |

Blend.clip 属于底层裁剪控制值，禁止作为用户的合成模式。拒绝非有限坐标、不可逆矩阵、非法描边和超出 [0, 1] 的透明度。失败操作不得留下半条命令。现有内核不能精确表达的效果必须返回明确的 unsupportedFeature，不能静默丢弃。虚线、软遮罩、非隔离组、挖空组、复杂色彩空间和 SVG 滤镜由后续格式阶段补齐。

内部保留绘制顺序、图形状态快照、共享裁剪链、组层次及保守包围盒。对外不暴露 Metal 标签、缓冲区偏移和可变命令数组。状态可去重，重叠图形不得为了合并画刷而改变顺序。

## 3. 两阶段共用的渲染契约

```swift
public struct PixelRect: Hashable, Sendable {
    public let x, y, width, height: Int
}

public struct RenderOptions: Sendable {
    public let canvas: PixelRect
    public let pageToPixels: Transform
    public let region: PixelRect
    public let bleed: Int
    public let background: RGBA
    public let antialiasing: Antialiasing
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

当前每次编码最多 65,536 条绘制指令、64 张外部图片、256 个 256 × 256 像素分区。临时缓冲区还受设备上限和 512 MiB 上限约束。这些限制作用于选取后的批次。超大画布允许小区域请求。单个区域仍超限时应报告 capacityExceeded，宿主可缩小区域。不得截断命令，也不能假定减小区域一定能解决图片或绘制数超限。

## 5. 第二阶段 · 异步 Metal 提交

```swift
public protocol PreparedScene: Sendable {
    var listID: UUID { get }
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

### 缓存键和失效

| 对象 | 键中必须包含 | 失效范围 |
| --- | --- | --- |
| 页面列表与索引 | 文档内容修订、页索引、页框、固有旋转、布局版本 | 内容变化重建受影响页面 |
| 字形轮廓、图片 | 类型化资源身份与修订，字形另含 glyph ID | 资源替换生成新 ID，旧快照可读至最后一次使用 |
| 准备结果 | 列表 ID、设备、完整 RenderOptions、编码版本 | 变换、采样区、抗锯齿等变化重新准备 |
| 完成纹理 | 准备结果键、像素格式、输出颜色空间、渲染版本 | 只缓存通过完成检查的结果 |

相同请求可以合并，等待者分别持有取消权。窗口滚动不应清空页面列表。宿主已有瓦片缓存时由宿主拥有完成纹理缓存，引擎不再保留第二份。显示代次用于丢弃过期回调，不参与不可变内容的身份计算。

## 6. Synomancer 集成边界

[ReaderPDFRaster 与调度器](../../Applications/Synomancer/Reader/ReaderPDFRendering.swift) 已按整页 size、有效区 region、采样区 sample 和 bleed 划分任务，默认边长 512 像素、外扩 2 像素。后续适配器从同一整页像素网格生成 RenderOptions。若来自 CGRect 的边界带小数，先统一计算全页整数边界和公共切线，不能分别给相邻瓦片向外取整。校验推导的 sample 与调度器一致，禁止二次外扩或重复旋转。

现有调度器继续管理优先级、预渲染、换向、缓存预算和显示代次。未来切换时更新 rasterVersion，并将抗锯齿模式纳入缓存身份。正文和可变批注维持独立修订。阅读器负责 PDFKit 的搜索、选区、链接及交互。前两阶段不替换现有 drawPDFPage 调用，不引入 PDF 或 SVG 文件解析器。

## 7. 验收清单

| 阶段 | 用例 | 通过条件 |
| --- | --- | --- |
| 一 | 相同路径分别用 Scene 和记录器绘制 | 同设备、同变换、同模式的确定性样例像素一致。列表跨任务重放后指令数和资源快照不变 |
| 一 | 保存恢复、裁剪交集、透明组、异常指令 | 嵌套恢复后不漏裁剪。两个重叠不透明对象组成 50% 透明组，透明背景上重叠处 alpha 仍约 0.5。非法栈或缺失资源给出明确错误 |
| 一 | 字形与图片复用 | 更改缩放不重排字形，改变可见图片顺序不串图。释放文档后已封存列表仍可绘制 |
| 二 | 整页、索引开关、瓦片拼接三路对照 | 覆盖三种抗锯齿、非整数缩放、旋转、跨缝曲线和页面四角。索引开关结果一致。确定性图元拼接逐通道误差至多 1 个 8 位色阶，超限输出差异图并定位 |
| 二 | 密集与稀疏场景、超大画布 | 稀疏页的局部请求排除区外对象，遍历和编码计数下降。超出整页上限的画布仍能渲染合法小块 |
| 二 | 两个窗口、三个并发请求、乱序完成、取消和内存压力 | 无串帧、无过早复用，过期结果不发布。排空队列和释放输出后在途资源计数归零 |
| 二 | 强制溢出、设备不匹配、缓存不足、丢弃未提交命令 | 两种提交方式都不发布半成品。失败可重复观察，重试有界，无永久占用或死锁 |

在 Mac 和 iPad 上分别记录冷、热缓存的页面记录、索引查询、CPU 编码、GPU 执行、排队等待及端到端耗时的 P50/P95，并记录命令数、资源峰值和命中率。对照同设备、同内容、同倍率和相同抗锯齿模式。持续滚动帧率由宿主实际呈现测量，独立包的 GPU 执行时间不能代替呈现帧率。
