# SwiftGraphicsCore · 共享颜色、几何、画刷、字体与文字

**状态**　第一阶段设计草案。以下三个新包均面向 Swift 6、macOS 14、iOS 17。文档中的 Swift 片段用于检查类型和调用方向，fatalError 代表待实现的方法体。尚未创建清单或冻结接口。

## 包边界

一个包提供三个独立产品及同名 Target。SwiftGraphicsCore 仅依赖 Swift 标准库，内部按 Color、Geometry、Paint、Font、Text 分目录。SwiftGraphicsCoreCG → SwiftGraphicsCore、CoreGraphics，集中管理 Apple 图形类型转换。SwiftGraphicsCoreCT 在这两个 Target 之上提供字体和文字桥接。公共值不可变、Sendable，无设备、缓存和全局颜色环境。下表也是五包的目标依赖清单，每行列直接本地包依赖。

| 包 | 依赖 | 入口 |
| --- | --- | --- |
| SwiftGraphicsCore | 无 | 颜色、几何、绘制样式、字体与已定位文字 |
| [SwiftCSS](../SwiftCSS/DESIGN.md) | SwiftGraphicsCore | CSS 语法、值、层叠 |
| [SwiftSVG](../SwiftSVG/DESIGN.md) | SwiftGraphicsCore、SwiftCSS | 静态场景、系统绘制 |
| [SwiftMVG](../SwiftMVG/DESIGN.md) | SwiftGraphicsCore、SwiftSVG | 直接录制 SVGScene 和共享文字快照 |
| [SwiftEBook](../SwiftEBook/DESIGN.md) | SwiftGraphicsCore、SwiftCSS、SwiftSVG、可选 SwiftMVG | 书内环境、排版与后端选择 |

SwiftPM 以包为单位检查环。SVG 到 MVG 的转换随 SwiftMVG 分发，禁止 SwiftSVG 反向引用它。可选指 Target 链接关系，启用本地包依赖后 SwiftPM 仍可能解析清单。系统阅读客户端必须能在不链接 Metal 绘制产品的情况下构建。

## 公开接口草案

```swift
public struct Point2D: Sendable, Hashable {
    public let x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct Size2D: Sendable, Hashable {
    public let width, height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}
public struct Rect2D: Sendable, Hashable {
    public let origin: Point2D
    public let size: Size2D
    public init(origin: Point2D, size: Size2D) { self.origin = origin; self.size = size }
}
public struct Affine2D: Sendable, Hashable {
    public let a, b, c, d, tx, ty: Double
    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}
public enum PathElement2D: Sendable, Hashable {
    case move(Point2D), line(Point2D), quad(Point2D, Point2D)
    case cubic(Point2D, Point2D, Point2D), close
}

public enum GraphicsValueError: Error { case nonFinite, outOfRange, singular }
public struct SRGBA: Hashable, Sendable {
    public let components: SIMD4<Double>
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) throws { fatalError() }
    public func interpolated(to other: SRGBA, fraction: Double) throws -> SRGBA { fatalError() }
}
public enum Geometry64 {
    public static func compose(_ outer: Affine2D, _ inner: Affine2D)
        throws -> Affine2D { fatalError() }
    public static func inverse(_ transform: Affine2D) throws -> Affine2D { fatalError() }
    public static func fittedRadii(in size: Size2D, topLeft: Size2D, topRight: Size2D,
        bottomRight: Size2D, bottomLeft: Size2D) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) { fatalError() }
}
```

- SRGBA 表示编码后的 sRGB 直通道，分量及插值参数范围为 0…1。非有限值和越界分别报错。CSS 在调用前按属性规则裁切。插值先预乘，插值后解除预乘，零透明度输出透明黑。透明红到不透明蓝的中点为 (0,0,1,0.5)。线性光、广色域或感知色空间插值保留原空间与算法，禁止先压到 sRGB 再插值。后端按目标格式做最终量化与预乘。
- 点按 x′ = ax + cy + tx、y′ = bx + dy + ty 映射。曲线控制点在前、终点在后，路径保持 Double 精度至后端局部化。列向量 compose(A,B) 先 B 后 A。检查输入和结果有限性，求逆遇奇异矩阵抛 singular。布局的零尺寸可表示，负尺寸或负半径报 outOfRange。
- 圆角按左上、右上、右下、左下传入。统一系数取 1 和四条边长除以各自相邻半径分量之和的最小值，忽略零分母。百分比和逻辑边方向由上层先解算。100×60 的盒子四角均为 (80,20) 时得到 (50,12.5)。
- 本层不解释 currentColor、CSS 单位、viewBox、路径语法或像素倍率。格式特有的色标补全与重复周期、段落排版、布尔路径、GPU 缓冲布局留在调用方。新增共享算法需有两个相同语义的调用点及独立测试。

## Paint · 路径与文字共用的绘制值

Paint 与 Font、Text 并列。几何和定位结果可独立复用，绘制命令组合形状、填充与描边。以下为已求值的最小子集。

```swift
public enum FillRule: Sendable { case nonZero, evenOdd }
public enum LineCap: Sendable { case butt, round, square }
public enum LineJoin: Sendable { case miter, round, bevel }
public struct StrokeStyle: Sendable {
    public let width, miterLimit, phase: Double
    public let join: LineJoin
    public let startCap, endCap: LineCap
    public let dash: [Double]
    public init(width: Double, join: LineJoin = .miter, startCap: LineCap = .butt,
        endCap: LineCap = .butt, miterLimit: Double = 4, dash: [Double] = [],
        phase: Double = 0) throws { fatalError() }
}
public enum SpreadMode: Sendable { case pad, repeatPattern, reflect }
public struct ColorStop: Sendable {
    public let offset: Double
    public let color: SRGBA
    public init(offset: Double, color: SRGBA) throws { fatalError() }
}
public enum GradientGeometry: Sendable {
    case linear(start: Point2D, end: Point2D)
    case radial(center: Point2D, radius: Double, focus: Point2D, focalRadius: Double)
    case sweep(center: Point2D, startRadians: Double, endRadians: Double)
}
public enum Brush: Sendable {
    case solid(SRGBA)
    case gradient(GradientGeometry, stops: [ColorStop], spread: SpreadMode, toUser: Affine2D)
}
public struct Paint: Sendable {
    public let fill: Brush?
    public let rule: FillRule
    public let stroke: Brush?
    public let style: StrokeStyle?
    public init(fill: Brush?, rule: FillRule = .nonZero, stroke: Brush? = nil,
        style: StrokeStyle? = nil) throws { fatalError() }
}
```

- Paint 校验至少有一种绘制，stroke 与 style 同时存在或同时缺省。默认先填充后描边，其他顺序由上层拆成有序操作。无绘制的节点仍可参与布局和命中。宽度为正的用户单位，零宽由上层省略，斜接限制至少 1。虚线段非负、非空时总长为正，奇数段重复一遍，phase 按周期取正余数。所有值及派生量必须有限。
- 色标至少两个，位置在 0…1 内非递减，等位置保留输入次序形成硬边。按 SRGBA 预乘插值。线性端点不同，径向外半径为正、焦半径非负，扫角跨度非零。画刷到用户空间变换须可逆。CSS 与 SVG 各自处理继承、百分比、退化值、重复周期和对象包围盒。其他插值空间、图案和图片画刷须另行定义资源快照或沿用上层完整路径，禁止丢弃效果。
- Paint 不拥有纹理、图集或 MVG 的 ImageID。画刷变化仅使绘制缓存失效，描边变化还需更新墨迹边界、空间索引和命中区域。若宿主布局依赖这些边界，按依赖重新布局。逐项验证透明硬边、不同端点、斜接、负相位和文本描边，后端不能等价表达时必须报告。

## Font 与 Text · SwiftGraphicsCore 的两个分区

Font 负责文档内的字体身份、匹配请求、度量和资源快照。Text 负责已定位字形及其来源。两个分区与几何同属纯 Swift Target，不引入 UUID、Data、CTFont、CSS 类型或后端画刷。下列声明与上面的几何声明一起组成该 Target 的接口草案。

```swift
public enum FontError: Error {
    case invalidResource, wrongScope, missingGlyph, invalidRun, unsupported, limitExceeded
}
public struct FontID: Hashable, Sendable {
    public let scope: SIMD2<UInt64>
    public let instance: SIMD2<UInt64>
    public init(scope: SIMD2<UInt64>, instance: SIMD2<UInt64>) {
        self.scope = scope; self.instance = instance
    }
}
public struct FontDescriptor: Sendable {
    public let families: [String]
    public let face: String?
    public let weight, width: Double
    public let slant: Double
    public let variations: [String: Double]
    public init(families: [String], face: String? = nil, weight: Double = 400,
        width: Double = 1, slant: Double = 0, variations: [String: Double] = [:]) throws { fatalError() }
}
public struct FontMetrics: Sendable {
    public let unitsPerEm: Int
    public let ascent, descent, leading: Double
    public let capHeight, xHeight: Double?
    public init(unitsPerEm: Int, ascent: Double, descent: Double, leading: Double,
        capHeight: Double?, xHeight: Double?) throws { fatalError() }
}
public struct FontFace: Sendable {
    public let id: FontID
    public let metrics: FontMetrics
    public init(id: FontID, metrics: FontMetrics) { self.id = id; self.metrics = metrics }
}
public enum GlyphImageFormat: Sendable { case alpha8, premultipliedSRGBA8 }
public struct GlyphImage: Sendable {
    public let format: GlyphImageFormat
    public let width, height: Int
    public let bytes: [UInt8]
    public let emBounds: Rect2D
    public init(format: GlyphImageFormat, width: Int, height: Int,
        bytes: [UInt8], emBounds: Rect2D) throws { fatalError() }
}
public protocol FontSnapshot: Sendable {
    var fonts: Set<FontID> { get }
    func face(_ id: FontID) throws -> FontFace
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]?
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage
}
public protocol FontProvider: Sendable {
    var scope: SIMD2<UInt64> { get }
    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID
    func resolve(_ descriptor: FontDescriptor, size: Double) throws -> FontFace
    func freeze(_ ids: Set<FontID>) throws -> any FontSnapshot
}
public struct GlyphID: Hashable, Sendable {
    public let value: UInt32
    public init(_ value: UInt32) { self.value = value }
}
public enum WritingOrientation: Sendable { case horizontal, verticalRightToLeft, verticalLeftToRight }
public enum TextIndexUnit: Hashable, Sendable { case utf8, utf16, unicodeScalar }
public enum TextIndexError: Error {
    case wrongSource, outOfBounds, splitScalar, splitGrapheme, invalidMapping, unavailable
}
public enum TextAffinity: Sendable { case upstream, downstream }
public struct TextRange: Hashable, Sendable {
    public let source: TextIndexMap
    public let unit: TextIndexUnit
    public let bounds: Range<Int>
    fileprivate init(source: TextIndexMap, unit: TextIndexUnit, bounds: Range<Int>) { fatalError() }
}
public final class TextIndexMap: Hashable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public static func == (lhs: TextIndexMap, rhs: TextIndexMap) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    public func range(_ bounds: Range<Int>, in unit: TextIndexUnit) throws -> TextRange { fatalError() }
    public func convert(_ range: TextRange, to unit: TextIndexUnit) throws -> TextRange { fatalError() }
    public func graphemes(overlapping range: TextRange) throws -> [TextRange] { fatalError() }
    public func caret(at point: TextRange, affinity: TextAffinity) throws -> TextRange { fatalError() }
}
public struct GlyphCluster: Sendable {
    public let source: TextRange
    public let runIndex: Int
    public let glyphRange: Range<Int>
    public init(source: TextRange, runIndex: Int, glyphRange: Range<Int>) { fatalError() }
}
public struct TextCaret: Sendable {
    public let point: TextRange
    public let affinity: TextAffinity
    public let position: Point2D
    public init(point: TextRange, affinity: TextAffinity, position: Point2D) { fatalError() }
}
public struct TextMapping: Sendable {
    public let runs: [GlyphRun]
    public let coverage: TextRange
    public let clusters: [GlyphCluster]
    public let carets: [TextCaret]
    public init(runs: [GlyphRun], coverage: TextRange, clusters: [GlyphCluster], carets: [TextCaret]) throws { fatalError() }
    public func clusters(overlapping range: TextRange) throws -> [GlyphCluster] { fatalError() }
    public func sources(runIndex: Int, glyphIndex: Int) throws -> [TextRange] { fatalError() }
}
public struct PositionedGlyph: Sendable {
    public let id: GlyphID
    public let position, advance: Point2D
    public let transform: Affine2D?
    public init(id: GlyphID, position: Point2D, advance: Point2D,
        transform: Affine2D? = nil) { fatalError() }
}
public struct GlyphRun: Sendable {
    public let font: FontID
    public let fontSize: Double
    public let glyphs: [PositionedGlyph]
    public let orientation: WritingOrientation
    public let runToUser: Affine2D
    public init(font: FontID, fontSize: Double, glyphs: [PositionedGlyph],
        orientation: WritingOrientation, runToUser: Affine2D) throws { fatalError() }
}
public struct TextSnapshot: Sendable {
    public let runs: [GlyphRun]
    public let fonts: any FontSnapshot
    public let mapping: TextMapping?
    public init(mapping: TextMapping, fonts: any FontSnapshot) throws { fatalError() }
    public init(drawingOnly runs: [GlyphRun], fonts: any FontSnapshot) throws { fatalError() }
}
```

### 身份、坐标与所有权

1. 每个文档会话分配独立 128 位 scope。实例键包括实际字体数据修订（系统字体用可验证的系统版本与面身份）、面索引、有效轴、光学尺寸、合成样式和影响轮廓的字体矩阵。同一作用域内按完整键去重，instance 为不复用的 128 位令牌。相同请求可能因字符回退生成多个实际面。禁止只凭家族名、URL 或令牌重建字体。外部构造的 ID 仍须查注册表，跨域报 wrongScope，未知实例报 invalidResource。不得将 ID 持久化为书签或跨启动缓存键。
2. 匹配按有序家族、具体面和可用特征进行。weight 为 1…1000，width 为正比例，slant 为倾角度数，轴标签为四字节 OpenType 标记。缺失面、非法索引、未知显式轴与非有限值均拒绝。字号为正的用户单位，参与光学尺寸选择。度量除正整数 unitsPerEm 外均按 em，升部与降部取非负距离。书内字体仅在本会话可见。
3. 每个 run 对应一个实际字体实例。按视觉顺序保存字形，字形号仅在对应面内有效。PositionedGlyph 只保存绘制几何，来源、字素与插入点通过快照的独立映射关联。
4. 轮廓以基线为原点、1 em、Y 向下。先按字号缩放，再做可选字形变换、position 平移、runToUser 和宿主变换。position 与 advance 已是 run 用户单位，后者不再累加到位置。orientation 不触发二次旋转。构造时校验数值、变换和区间。路径空数组表示合法无墨迹，nil 表示需位图，缺字报 missingGlyph。彩色字形必须保留颜色。位图按行紧排，检查尺寸乘法溢出、字节数和预算，按 emBounds 定位。
5. 布局完成后按实际引用集合一次 freeze。TextSnapshot 校验所有 run 引用均存在且属于同一作用域。快照强持有不可变字体数据或等价的原生面租约，允许线程安全的惰性轮廓与位图缓存。关闭文档拒绝新任务，已发布快照可继续重放，最后一份在途引用释放后回收。取消、缺失或超限不发布半成品。字体修订变化使匹配、排版和绘制失效，纯缩放只更新设备资源。

### 文本索引、字素簇与字形簇

**命名**　客户端同时导入存在同名类型的平台模块时，使用 SwiftGraphicsCore.TextRange 全名。

**坐标域**　TextIndexMap 绑定一份不可变、已解码的逻辑字符串。UTF-8 按字节、UTF-16 按码元、unicodeScalar 按 Unicode 标量计数，均以该字符串开头为零。宿主为每份新修订或不同起点创建新映射，同一段的行与样式片段共用它。相同内容、规范等价的字符串和子串都不能凭值相等互换映射。TextRange 强持有映射，结构相等要求同源、同单位和同边界。跨单位比较先显式转换。对象身份仅限进程内，持久化交给宿主。

**精确转换**　range 和 convert 校验两个端点，长度末端及空串的 0 均合法。负值、越界或偏移加法溢出报 outOfBounds，跨源报 wrongSource，UTF-8 多字节内部及 UTF-16 代理对中间报 splitScalar。端点可以在组合序列内。换算只使用同一标量序列的累计偏移，不做正规化、截断或字素吸附。不得用只能在 Character 边界切片的操作实现任意标量位置转换。原始文件字节、替换字符、实体解码和折叠空白的对应由格式层另存。优先按段共享边界索引，避免每个字形从头扫描；内存预算和释放跟随快照。

**字素簇**　以完整逻辑上下文中的 Swift Character（扩展字素簇）划分用户可选单元，跨样式、字体或节点边界不得重新分段。graphemes 返回与非空查询相交的完整字素范围，保持逻辑序和查询单位，空查询返回空数组。非空拖选取首末字素的外边界。caret 只接受空范围，合法边界原样返回，簇内标量边界按 upstream 向逻辑起点、downstream 向终点移动。无效码元不能借此修补。写入 TextCaret 的点必须已是空的字素边界，否则报 invalidMapping 或 splitGrapheme。分段规则版本变化后重建派生索引。

**字形簇**　TextMapping 是唯一的来源映射。coverage 标识该片段在输入中的逻辑范围及输出单位。所有记录必须同源同单位并落在 coverage 内。GlyphCluster 的 runIndex 指向当前快照的 runs，glyphRange 是该 run 内非空的局部字形半开区间。允许多个记录共享源区间或字形区间，跨字体或不连续片段分别记录。连字、重排和组合标记均无需强制一一对应。合成断字符用逻辑锚点处的空源范围，隐藏文字可无字形，附件由宿主定位。仅有绘制数据时 mapping 为 nil，不能提供准确命中。重排、拆分或合并 run 必须同步重建索引，禁止沿用旧下标。

**查询与校验**　TextMapping 持有构造时校验过的不可变 runs，逐项核对 run 和字形上下界、坐标及来源。带映射的 TextSnapshot 只从 mapping.runs 取得绘制序列并校验字体租约，防止将映射误配给字形数相同但顺序不同的另一组 runs。drawingOnly 入口只校验绘制数据与字体租约，mapping 固定为 nil。clusters 查询先精确换算到 coverage 单位，返回与非空逻辑选区相交的全部记录，按 run 和字形绘制次序排列，空锚点不参与重叠。sources 反查返回去重后的逻辑有序区间，保留不连续段和合成锚点。越出片段或 run 报 outOfBounds。选区使用逻辑顺序，插入点以最终用户坐标保存，双向边界允许同一索引按亲和性对应两个位置。命中取实际可用插入点，缺少连字内部位置时使用已知边界或报告 unavailable，禁止按字形宽度均分。仅有字形范围不能推导精确插入点。

| 验收输入 | 必须成立 |
| --- | --- |
| 空串、甲🙂乙 | 空串仅允许 0。🙂 对应 UTF-8 3..<7、UTF-16 1..<3、标量 1..<2。UTF-16 偏移 2 和 UTF-8 偏移 4 均拒绝 |
| e + U+0301、预组 é | 前者标量偏移 1 可精确转换，光标按亲和性落在标量 0 或 2。后者是独立域 |
| 𠀀、👨‍👩‍👧‍👦、🇨🇳、跨样式组合符 | 各为一个字素，家庭序列为 25 字节、11 个 UTF-16 单元、7 个标量。选择不切开序列 |
| ffi 连字、阿拉伯文与数字混排、字体回退 | 用合成映射验证三字素共一字形、一字素跨 run、逆序、双位置和空锚点，不假定某字体必然产生连字 |
| 同文不同修订、非零起点、长段落 | 拒绝错源和溢出。每个标量边界在三种单位间往返相同，比较按段建表和重复查询的时间及峰值内存 |

## SwiftGraphicsCoreCT · Core Text 适配

独立同名产品和 Target，直接依赖 SwiftGraphicsCore、SwiftGraphicsCoreCG、CoreText 和 CoreGraphics。注册表按文档共享，提取器在布局任务内使用。公开的 CT 类型仅出现在平台模块。以下接口用同一注册表支持新文本塑形和已有行提取。

```swift
import CoreText
import SwiftGraphicsCore

public protocol CoreTextFontRegistry: FontProvider {
    func identify(_ actualFont: CTFont) throws -> FontID
    func makeExtractor() -> any CoreTextGlyphExtractor
}
public protocol CoreTextGlyphExtractor {
    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
        unit: TextIndexUnit) throws -> TextSnapshot
    func shape(_ input: TextRange, descriptor: FontDescriptor, size: Double,
        language: String?, orientation: WritingOrientation) throws -> TextSnapshot
}
public enum CoreTextFonts {
    public static func makeRegistry() -> any CoreTextFontRegistry { fatalError() }
}
```

- shape 处理独立的单一样式文本片段，返回基线原点处的 runs。使用书内匹配及系统回退，按实际 CTRun 字体切分。复杂段落、显式双向控制、富文本、断行和分页由宿主先排好再 extract。shape 用 input.source 和 input.unit，在独立片段中塑形后先加回片段的 UTF-16 起点，再转换到请求单位。extract 要求 source 精确对应 CTLine 所在的完整属性字符串，行范围已含原始偏移，禁止重复加行首。调用方保证输入来源，桥接检查范围和溢出。两者均返回带映射的快照。已有 CTFrame 由宿主逐行传入，行原点只计入 lineToUser 一次。提取不再次匹配或塑形。
- 原生 UTF-16 索引只在 CT 适配器内解释。先检查 CFRange、无效索引及代理对边界，再按行覆盖范围、逻辑簇边界和实际字形顺序建立映射。禁止将视觉相邻索引相减作为簇长度。缺少可信映射时报告 TextIndexError.unavailable，不能伪造来源。
- identify 在原生对象所属任务内同步读取字体，结果和 freeze 使用同一注册表。CTLine、CTRun、CTFrame、CTFont 不随共享值传出，提取器不要求 Sendable。平台实现负责同步原生访问、提取轮廓与彩色位图，路径转换复用 SwiftGraphicsCoreCG。系统后端可通过同一平台实现访问已封存的实际面，无法原生还原时使用快照轮廓或位图，禁止按名称重匹配。
- 文字模型不持有段落样式、SVG 锚点、画刷、字形图集或 GPU 资源。无 Apple 依赖的客户端可以自行实现 FontProvider 和 FontSnapshot，直接提交已定位文字。

## SwiftGraphicsCoreCG · 平台边界

```swift
import CoreGraphics
import SwiftGraphicsCore

public enum GraphicsCG {
    public static func point(_ value: CGPoint) throws -> Point2D { fatalError() }
    public static func point(_ value: Point2D) throws -> CGPoint { fatalError() }
    public static func size(_ value: CGSize) throws -> Size2D { fatalError() }
    public static func size(_ value: Size2D) throws -> CGSize { fatalError() }
    public static func rect(_ value: CGRect) throws -> Rect2D { fatalError() }
    public static func rect(_ value: Rect2D) throws -> CGRect { fatalError() }
    public static func transform(_ value: CGAffineTransform) throws -> Affine2D { fatalError() }
    public static func transform(_ value: Affine2D) throws -> CGAffineTransform { fatalError() }
    public static func path(_ value: CGPath) throws -> [PathElement2D] { fatalError() }
    public static func path(_ value: [PathElement2D]) throws -> CGPath { fatalError() }
    public static func color(_ value: CGColor) throws -> SRGBA { fatalError() }
    public static func color(_ value: SRGBA) throws -> CGColor { fatalError() }
}
```

- 所有通用转换在此实现。拒绝非有限数、负尺寸、null 和 infinite 矩形。逐段复制不可变路径，保留闭合和子路径顺序。颜色按显式 sRGB 空间转换，无法转换或超出目标范围时报错。坐标翻转、单位和缩放由宿主提供，桥接保持数值。
- SwiftCSS 和 SwiftSVG 核心不得导入 CoreGraphics 或 SwiftGraphicsCoreCG，也不能通过 Foundation 在公开声明中泄漏 CG 类型。独立构建纯 Swift 目标并检查导出接口。禁止通过重新导出 CoreGraphics 或将 CGPoint 换个名字隐藏依赖。
- 共享模型使用 Rect2D、Affine2D 和 Point2D。系统绘制、Core Text 字形提取、图像解码及平台适配层可直接调用平台 API，统一使用本模块转换。绘制策略和 CGContext 生命周期留在后端。两个消费者直接迁移，禁止重导出旧类型。
- 双端验证点、矩形、仿射、曲线路径往返及透明色、灰度、色域外输入。无损几何逐值比较，颜色按目标通道精度比较。

## 迁移门槛

先对照现有 SwiftMVG 的 RGBA、Point64、Matrix64 和 SwiftEBook 盒模型做双端测试。覆盖透明边界、无效输入、非交换矩阵、大坐标小位移、退化盒与非对称圆角。以既有输出作为行为对照，调用处直接使用共享类型。随后依次迁移 CSS 值、SVG 场景、两个绘制后端。用迁移前构建采集基准，不并存两套入口。


### 直接接入与退出条件

1. 先独立编译纯值模块、CG 和 CT 两个桥接模块。双端外部客户端验证协议可实现、跨作用域拒绝、同名异源、集合字体面、可变轴、失效与关闭后重放。CT 提取与新塑形分别测试。无平台依赖的客户端只导入 SwiftGraphicsCore。
2. 接入 [SwiftCSS](../SwiftCSS/DESIGN.md) 的匹配请求和 [SwiftSVG](../SwiftSVG/DESIGN.md) 的已定位快照。两个新包尚未冻结，直接使用共享类型。对照拉丁连字、中文回退、组合字符、RTL、竖排、彩色 emoji 和文字填描顺序。
3. [SwiftMVG](../SwiftMVG/SHARED-API.md) 与 [SwiftEBook](../SwiftEBook/SHARED-API.md) 同步切换至共享核心，按破坏性版本发布。生产代码、示例和测试直接使用新声明。移除重复定义、兼容重载、旧协议和 UUID 转译表，禁止通过 typealias 或重导出恢复旧接口。独立编译正向客户程序和预期失败的旧调用，核对定位、几何、资源、像素和性能。持久化数据升级由出版物层处理。
