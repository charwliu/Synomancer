# CSS · 样式解析与计算

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**状态**　平台与依赖见[共享基础层](../GraphicsCore/DESIGN.md)。支持范围以[书内 CSS 用例](../EBook/DESIGN.md#样式与层叠)及 SVG 回归为准。

[模块边界](#模块边界) · [从规则到绘制值](#从规则到绘制值) · [颜色与量纲](#颜色与量纲) · [规则索引与层叠](#规则索引与层叠) · [背景、边框、文字与字体](#背景边框文字与字体) · [宿主与失效边界](#宿主与失效边界) · [冻结接口](#冻结接口) · [失败、缓存与验收](#失败缓存与验收) · [实施进展](#实施进展)

## 模块边界

首版一个 CSS 产品和同名 Target。下列分区先用目录隔离，避免客户端导入多个模块。所有分区只向下使用系统基础类型及 GraphicsCore。

| 分区 | 输入与输出 | 限制 |
| --- | --- | --- |
| CSSCore | UTF-8 文本 → token、声明、规则、来源区间 | 处理注释、转义、字符串和嵌套函数，保留未知规则以供诊断 |
| CSSValues → CSSCore | 声明 → 颜色、长度表达式、渐变、背景、边框和装饰值 | 保留单位、资源基址和未决百分比，无绘图对象 |
| CSSCascade → CSSCore、CSSValues | 样式表、元素视图、媒体环境 → 计算样式 | 按属性表处理简写、继承与初始值，无 DOM 所有权 |

[SVG](../SVG/DESIGN.md) 提供表现属性、实例树和 SVG 单位环境。[EBook](../EBook/DESIGN.md) 提供 XHTML、阅读偏好、字体注册、书包资源与分页上下文。[MVG](../MVG/DESIGN.md) 接收求值后的物理绘制参数。三者均不把宿主对象交给样式缓存。

## 从规则到绘制值

样式表保存规则、条件、声明次序和来源。宿主提供只读元素树、环境与属性语义。匹配只生成候选集，完整选择器决定是否参与竞争。层叠得到每个属性的胜出声明，计算阶段沿父链处理继承和变量。等布局提供参考盒、方向及字体度量后再求使用值。模型中不保存设备画布或书籍会话。

例如同一份样式表给两个宽度分别为 240 和 400 的容器指定 50% 背景尺寸。二者可复用同一声明与表达式，使用宽度分别为 120 和 200。若图片 URL 来自导入表，即使通过变量传递，宿主也要按声明来源核准资源。媒体变化重选规则，尺寸变化至少重算依赖该尺寸的使用值。

## 颜色与量纲

CSS 解析器把颜色值和渐变插值空间统一映射到 `GraphicsCore.ColorSpace`，保留 CSS 语法层对线性 Display P3 等输入的区分。

[CSS 包](Package.swift) 仅依赖 [GraphicsCore](../GraphicsCore/Package.swift) 的纯值产品。提供 CSSError、CSSColor、CSSLengthContext、CSSLength 和 CSSComputedStyle 的颜色、长度及原始值访问器。

- [颜色](Sources/CSS/CSSValues/CSSColorParser.swift) 支持命名色、透明色、短长十六进制、RGB、HSL、HWB、Lab、LCH、Oklab、Oklch，以及 color 的 sRGB、Display P3 和对应线性变体、A98 RGB、ProPhoto RGB、Rec.2020、XYZ D50 与 XYZ D65。currentColor 保留到继承或使用阶段。普通颜色用 ColorValue 保存，Oklab 和 Oklch 转为线性 sRGB，线性 P3 使用带符号的传递函数转为 Display P3，超出常规范围的通道不提前裁切。
- [CSS Color 4 绝对颜色转换](https://www.w3.org/TR/css-color-4/#color-conversion-code)使用双精度。Lab 与 LCH 的 L 范围为 0 到 100，a/b 和 C 的 100% 分别映射到 125 和 150。LCH 负色度归零。还原 D50 XYZ 后，以包含 Bradford 白点适配的矩阵转换到线性 sRGB。xyz 等价于 xyz-d65。ProPhoto RGB 使用 D50，暗部除以 16，其余通道按 1.8 次幂解码。A98 RGB 和 Rec.2020 分别使用 563/256 和 2.4 次幂。负值保留符号。仅在绘制时预乘 Alpha，不为新语法扩展公共色彩空间枚举。
- [数值](Sources/CSS/CSSValues/CSSNumeric.swift) 先校验量纲再保存表达式。支持绝对单位、百分比、em、rem、ex、ch、视口单位、calc、min、max、clamp、round 和数学函数。vi、vb 按水平书写模式，动态视口变体使用同一个宿主视口。每值限 4096 个 UTF-8 字节、数值表达式限 256 个词元、嵌套深度小于 24。单个数值字面量绝对值不超过 1000000。非法或超限的值访问器返回 nil，原始声明仍可查询。缺少百分比基准或结果非有限时抛 invalidEnvironment。
- [值访问器](Sources/CSS/CSSValues/Values.swift) 的输入是已处理的属性名、值文本及来源，普通属性键用小写，自定义属性区分大小写。应用通过 CSSCascade 获取计算样式。测试和 EBook 通过 `@_spi(Values)` 访问数值和颜色分量。EBook 保留既有视口开关、限幅与原生颜色空间，未提供实际字体度量时不自行推算 ex、ch。

## 规则索引与层叠

- [样式表](Sources/CSS/CSSCore/Sheet.swift) 和[声明](Sources/CSS/CSSCore/Declarations.swift) 按 UTF-8 字节记录位置。注释在字符串外用等长空白替换。无效声明、未知选择器、无法展开的导入和未知规则提供含来源、位置的诊断。导入由调用方显式展开，回调先接收当前表来源，再接收已解码引用。返回表的 source 作为递归链身份，继承顶层来源级别。未展开的导入不参与匹配。
- 位于样式表末尾的有效 `@import` 可由文件结束终止。导入仍按顶层顺序检查并交由调用方展开，保留相对地址、来源和媒体条件。[CSS Syntax at-rule 解析](https://www.w3.org/TR/css-syntax-3/#consume-at-rule)
- [选择器](Sources/CSS/CSSCascade/Selector.swift) 按最右端 ID、类、类型或通配符分桶。支持命名空间、属性比较、四种组合器、结构伪类、:lang、:is、:where 和 :not。外层列表和 :not 严格检查，:is 和 :where 忽略无效分支。原始树由宿主提供。无前缀属性使用 nil 命名空间，通配属性另以 "*" 请求宿主提供命名空间值。EBook 适配器可枚举全部同名属性，并按原文 CFI 和实例根缓存筛选位置。
- [层叠器](Sources/CSS/CSSCascade/Cascade.swift) 依据[媒体查询](Sources/CSS/CSSCascade/Media.swift) 选择规则和字体候选。调用方按父到子的顺序传入计算样式。普通与重要来源、行内权重、SVG 表现属性及源序共同决定胜出声明。继承值保留来源，行内与表现属性使用空来源表示宿主文档。支持自定义属性、循环检测、var 回退、margin、padding、inset、四边宽度、样式和颜色、gap、overflow、marker 的展开。未指定的普通属性按需由宿主取默认值，color 默认黑色。
- `image-rendering` 参与继承，初始值为 `auto`。SVG 层叠允许 SVG 旧式提示和 CSS Images 关键字，忽略无效关键字。由宿主根据计算值选择采样方式。[SVG 图片绘制提示](https://www.w3.org/TR/SVG11/painting.html#ImageRenderingProperty) · [CSS Images 图片缩放](https://www.w3.org/TR/css-images-3/#the-image-rendering)
- 单表上限 2 MiB、4096 条规则或语句，最多 16 层媒体嵌套。展开后上限 8 MiB、16384 条规则或语句、256 次导入、16 层导入链。层叠器最多 256 份表、16384 个有效选择器、256 个活动字体声明。每次匹配独立限制树遍历和选择器工作量，变量与普通属性展开分别受 2 MiB 总量约束。超限和取消通过抛错退出。每表至多保留 256 条诊断。

候选索引不能替代结构匹配。隐藏兄弟仍参与位置计数，作用域根限制祖先查询。逗号列表的多个分支命中同一元素时，按命中分支的最高优先级参与排序。简写与长写必须在同一属性粒度上竞争，禁止在所有长写求值后再整体覆盖。语法无效的声明不参选，变量替换后才失效的胜出值按属性的继承或初始规则处理。

## 背景、边框、文字与字体

- [复杂值](Sources/CSS/CSSValues/Styles.swift) 通过 CSSComputedStyle 提供。普通简写在比较优先级前展开，无效简写不覆盖已接受的长属性。含变量的简写先按长属性竞争，再按胜出的声明替换变量并统一拆分。相对 URL 保留胜出图像声明的来源。
- [背景](Sources/CSS/CSSValues/Background.swift) 按图像列表循环取用位置、大小、重复和盒类型。none 占用列表索引但不生成可绘制层。tile 的输入为已选取的定位盒，结果包含盒原点。支持物理边偏移、内在比例、cover、contain、round 和 space。背景简写上限为 16 KiB，每个列表至多 32 层。非 scroll 附着与不支持的图像函数由类型访问器报告 unsupported。
- [渐变](Sources/CSS/CSSValues/Gradient.swift) 到使用时才解算直线、圆形、椭圆或锥形几何，归一化后由 `Brush.gradient` 交付完整的 `GraphicsCore.Gradient`。支持双位置色标、缺省位置分配、重复周期、currentColor、sRGB、线性 sRGB 和 Display P3。函数参数至多 1025 段。GraphicsCore 不能直接表示的插值空间、色标提示和负起始半径返回 unsupported。EBook 继续通过原生采样处理 Oklab、OkLCh 与提示点。
- [边框](Sources/CSS/CSSValues/Border.swift) 保留声明宽度、线型及颜色。宿主根据 none、hidden 和表格冲突规则决定实际宽度。圆角分别以盒宽、高为基准，重叠时四角按同一比例缩小。
- [文字装饰](Sources/CSS/CSSValues/Decoration.swift) 保留发起元素的颜色与层次，子元素的 none 不清除祖先装饰。原子行内盒中断传播，最多保留 256 层祖先装饰。厚度和偏移仍是相对量。
- [字体请求](Sources/CSS/CSSValues/Font.swift) 按父请求计算相对字号、字重，保留语言、脚本、轴、特性及方向。兼容 SVG 的 writing-mode 简写，tb、tb-rl 映射至 vertical-rl，lr、lr-tb、rl、rl-tb 映射至 horizontal-tb。保留计算样式中的原始模式供 SVG 区分旧式基线。SVG 层叠时忽略无效字面量，变量替换后才失效的值按继承处理。有效但未实现的 sideways-rl 和 sideways-lr 仍显式报错。此处只确定书写轴，双向排序由排版端处理。继承字号不会再次乘以 em 或百分比。无单位行高随当前字号变化，normal 留给宿主。字体选择、注册和字形塑形由宿主完成。
- [字体相对长度](Sources/CSS/CSSValues/CSSNumeric.swift)在同一表达式内支持 em、rem、ex、ch、cap、ic、lh、rlh。SVG 通过长度上下文提供字形度量与当前及根行高，只有表达式使用相对单位时才求取字体环境。SVG 无单位字号按用户单位解释。绝对行高继承已计算的值，无单位行高在当前字号上求值。[CSS Values 4 字体相对单位](https://www.w3.org/TR/css-values-4/#font-relative-lengths)
- SVG 的 `stroke-width` 与虚线长度接受相同的字体度量单位，CSS 层保留表达式并拒绝负线宽，SVG 层使用声明元素的字体环境求值。
- SVG 的 [mask-type 级联](Sources/CSS/CSSCascade/Cascade.swift)接受 alpha、luminance 和 CSS 全局关键字。非法字面量在排序前丢弃，保留前一个有效声明。胜出的变量展开为非法值时，使用非继承属性的初始值 luminance。

## 宿主与失效边界

EBook 负责书内导入、授权、原文树、分页环境和用户偏好。SVG 负责实例树、呈现属性、画刷引用和视口。CSS 返回值及其来源。属性消费端决定哪些值影响排版、命中或仅影响绘制。字体族与字重变化需要重新匹配和度量，装饰颜色变化通常只需更新绘制值。继承值、语言及自定义属性变化要检查依赖它们的后代。

交互伪类由宿主提供的 `CSSElementTree.interaction(_:)` 决定。默认返回空集，静态宿主无需实现。带有普通 href 或 XLink href 的 a、area 匹配 :any-link，未访问时匹配 :link，已访问时匹配 :visited。:hover 和 :active 可作用于非链接元素，也可与访问状态组合。宿主逐节点提供状态，包括悬停的祖先。CSS 不读取访问历史，也不从子节点推断祖先状态。

交互状态变化时，宿主可复用解析结果和规则索引，但应使受影响的匹配与计算样式失效，包括组合器涉及的后代和兄弟节点。一次求值内使用同一份状态快照。

解析缓存按内容和基址区分，规则索引依赖导入结果与顺序，匹配缓存还依赖树修订、作用域和环境。计算结果需区分父样式及宿主策略。任何缺少可靠修订的输入只在本次求值内复用。取消或超限不能发布截断的样式表。

## 冻结接口

结果由库创建，使用者提供元素视图及资源标识。样式表按传入顺序排列。

```swift
// Module: CSS
import GraphicsCore

public enum CSSError: Error { case limitExceeded, invalidEnvironment, unsupported(String) }
public enum CSSProfile: Sendable { case xhtml, svg }
public enum CSSOrigin: Sendable { case userAgent, user, author }
public protocol CSSElementTree: Sendable {
    associatedtype ID: Hashable & Sendable
    func name(_ id: ID) -> (namespace: String?, local: String)
    func attribute(_ local: String, namespace: String?, of id: ID) -> String?
    func parent(_ id: ID) -> ID?
    func children(_ id: ID) -> [ID]
    func presentation(_ id: ID) -> [String: String]
    func interaction(_ id: ID) -> CSSInteraction
}
public struct CSSInteraction: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let visited = Self(rawValue: 1)
    public static let hover = Self(rawValue: 2)
    public static let active = Self(rawValue: 4)
}
public extension CSSElementTree {
    func interaction(_ id: ID) -> CSSInteraction { [] }
}
public enum CSSFontSource: Sendable {
    case local(String)
    case url(reference: String, base: String, format: String?)
}
public struct CSSFontFaceRule: Sendable {
    public let family: String
    public let sources: [CSSFontSource]
    public let descriptors: [String: String]
}
public struct CSSSheet: Sendable {
    public init(_ text: String, source: String, origin: CSSOrigin = .author) throws { fatalError() }
    public func expandingImports(_ resolve: (String, String) throws -> CSSSheet?) throws -> CSSSheet { fatalError() }
    public var diagnostics: [String] { fatalError() }
    public var imports: [(reference: String, media: String, byteOffset: Int)] { fatalError() }
}
public enum CSSColor: Sendable { case currentColor, value(ColorValue) }
public struct CSSLengthContext: Sendable {
    public let basis: Double?
    public let em, rem, ex, ch: Double
    public let viewport: Size2D
    public init(basis: Double?, em: Double, rem: Double, ex: Double, ch: Double,
        viewport: Size2D) throws { fatalError() }
}
public struct CSSLength: Sendable {
    public func resolve(in context: CSSLengthContext) throws -> Double { fatalError() }
}
public struct CSSFont: Sendable {
    public let request: FontRequest
    public let lineHeight: Double?
}
public struct CSSGradient: Sendable {
    public let repeating: Bool
    public func brush(in box: Rect2D, context: CSSLengthContext, current: ColorValue) throws -> Brush { fatalError() }
}
public enum CSSImage: Sendable {
    case gradient(CSSGradient)
    case url(reference: String, base: String)
}
public enum CSSBox: Sendable { case border, padding, content }
public enum CSSRepeat: Sendable { case none, tile, round, space }
public struct CSSBackgroundLayer: Sendable {
    public let image: CSSImage
    public let origin, clip: CSSBox
    public let horizontal, vertical: CSSRepeat
    public func tile(in box: Rect2D, intrinsic: Size2D?, context: CSSLengthContext) throws -> Rect2D { fatalError() }
}
public struct CSSBackground: Sendable {
    public let color: CSSColor
    public let layers: [CSSBackgroundLayer]
}
public enum CSSLineStyle: Sendable { case none, hidden, solid, double, dotted, dashed, groove, ridge, inset, outset }
public struct CSSBorderEdge: Sendable {
    public let width: CSSLength
    public let color: CSSColor
    public let style: CSSLineStyle
}
public struct CSSBorder: Sendable {
    public let top, right, bottom, left: CSSBorderEdge
    public func radii(in box: Rect2D, context: CSSLengthContext) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) { fatalError() }
}
public enum CSSDecorationLine: Hashable, Sendable { case underline, overline, lineThrough }
public enum CSSDecorationStyle: Sendable { case solid, double, dotted, dashed, wavy }
public struct CSSTextDecoration: Sendable {
    public let lines: Set<CSSDecorationLine>
    public let style: CSSDecorationStyle
    public let color: CSSColor
    public let thickness, offset: CSSLength?
}
public struct CSSComputedStyle: Sendable {
    public func font(parent: FontRequest, context: CSSLengthContext) throws -> CSSFont { fatalError() }
    public func background() throws -> CSSBackground { fatalError() }
    public func border() throws -> CSSBorder { fatalError() }
    public func decorations() throws -> [CSSTextDecoration] { fatalError() }
    public func color(_ property: String) -> CSSColor? { fatalError() }
    public func length(_ property: String) -> CSSLength? { fatalError() }
    public subscript(_ property: String) -> (tokens: String, source: String)? { fatalError() }
}
public struct CSSCascade: Sendable {
    public init(sheets: [CSSSheet], profile: CSSProfile, viewport: Size2D) throws { fatalError() }
    public var activeFontFaces: [CSSFontFaceRule] { fatalError() }
    public func style<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSComputedStyle? = nil) throws -> CSSComputedStyle { fatalError() }
}
```

### 求值顺序

1. 每份样式表独立解析命名空间和相对地址。expandingImports 按 imports 的原始位置递归展开有效导入，回调接收来源基址与引用，返回宿主预取的表或 nil（缺失并记录诊断），保留媒体条件、来源和重复出现的位置。仅当前递归链判环。宿主用展开后的表序列创建 CSSCascade，层叠器按视口判定媒体条件。字体声明、URL 和资源下载由宿主处理。
2. 匹配原始元素树，children 排除文本和注释，包含隐藏节点。支持类型、类、ID、属性、后代、子级和兄弟关系。SVG use 的实例根限定选择器作用域，继承父样式可来自实例宿主。不得用可见绘制次序替代元素次序。
3. 先展开简写并保留重要性。普通规则来源优先级从低到高为 UA、用户、作者，重要规则高于普通规则且来源逆序。同来源同重要性内先比较内联声明、选择器权重，再按源序。SVG 表现属性置于作者规则之前，权重为零。内联 style 从元素属性读取。随后处理 inherit、initial、unset、默认继承和 currentColor。color 本身的 currentColor 使用继承色。
4. 计算值仍可含相对量。CSSLength 的 basis 由属性指定，50% 在 400 宽的包含块内为 200，在 120 宽的 SVG 用户视口内为 60。缺少基准时推迟调用。绝对单位以 96 CSS px/in 换算，设备倍率不进入样式。颜色共用 SRGBA，复杂渐变保留色标、重复方式和插值空间，最终端点与色标位置到盒尺寸确定后计算。
5. 类型访问器返回 nil 表示没有该类型的值，调用方须检查原始 token，区分缺省和暂不支持的合法值。背景层按从前到后排列，底色最后。border 返回物理边，折叠与绘制由宿主处理。渐变在使用值阶段解析几何、色标和重复周期。装饰保留发起层次，nil 厚度与偏移使用字体默认值。表格边框冲突、行盒、字体回退和绘制顺序由宿主决定。

### 样式源码与正文索引

CSSSheet.imports 的 byteOffset 仅指原样式表 UTF-8 字节位置。它和声明诊断均不进入正文坐标。需要跨模块展示源码范围时使用该表独立的 TextIndexMap 与 .utf8。转义、换行归一化和生成内容由生产者保留单独的投影。样式分段在宿主文本域中使用 TextRange，跨节点组合字符必须在完整逻辑文本上分段，不能按样式边界重新计算字素。CSS 不生成 GlyphCluster。

### 字体与画刷的交接

- activeFontFaces 按有效媒体条件及源序返回 @font-face 声明，保留 src 候选顺序、基址、格式和字重范围等描述符。宿主决定 local 访问策略，完成书内 URL 校验、解混淆、解码、字符范围筛选和作用域注册。CSS 不读取字节或持有字体实例。
- CSSSyntax.fontWidth 通过 Parsing SPI 向 SVG 字体声明解析器提供与文字请求相同的字宽比例。常规宽度为 1，关键字和正的有限百分比使用同一量纲。
- SVG 样式层叠复用字体特征解析器校验 font-variant-ligatures 和 font-feature-settings。冲突的连字关键字和非法 OpenType 标签不覆盖较早的有效声明。CSS 全局关键字与变量继续走通用层叠和代换逻辑。
- font 使用父级字号和父字体 ex、ch 解算字号，继承斜体、轴和 OpenType 特征，生成 FontRequest。其余值使用当前字体实测 x 高与零字推进量。百分比缺少 basis 时抛 invalidEnvironment 并等待包含块确定。normal 行高用 nil。媒体条件、字体实例和视口变化都必须验证失效。未知插值或复杂样式不能安全求值时抛 unsupported，禁止静默近似。
- CSS 背景和边框在宿主确定物理盒、色标和单位后转换为共享 Brush、StrokeStyle 与 Paint。多层背景、边框冲突和文字装饰的绘制顺序留在上层。纯颜色变化应复用文字定位。模块不导入 GraphicsCoreCT、CoreText 或 Metal。

## 失败、缓存与验收

- 非法声明按 CSS 恢复边界跳过并记录来源与偏移。未知选择器不得退化为通配符。遇影响可见输出且无法等价转换的值，适配器报告 unsupported。限制输入字节、嵌套、规则数、导入链及匹配工作量，耗尽即失败。长循环检查任务取消，禁止发布半成品。树必须有限无环，遍历仍受工作量限制。
- 宿主拥有缓存。解析键包括内容修订、来源基址和来源级别。层叠键另含有序样式表版本、树与实例修订、元素、父样式、profile、媒体视口和阅读偏好。使用值另含字体和百分比基准。仅滚动或改变绘制倍率复用计算结果。
- 先提取颜色和长度，再迁移声明、选择器及层叠，最后迁移复杂值。每步在 macOS 和 iPad 模拟器核对预定义样本。覆盖转义 URL、同名不同目录、循环导入、命名空间、隐藏兄弟、行内与重要规则、媒体切换、字体变化、渐变透明边界及超限取消。对照计算值与来源，再核对电子书页界、文字可见性、命中和 SVG 像素。差异需有明确预期和独立断言。

在包目录运行 `swift test` 和 `xcodebuild -scheme CSS -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test`。EBook 中的 [适配测试](../EBook/Tests/EBookTests/CSSValuesTests.swift) 另行验证读者使用的原生颜色和度量。仓库根目录运行 `bash Tests/run-reader-library-tests.sh --epub-css-values` 检查 macOS 样书的颜色、字间距、裁剪和渐变。九包验证直接比对 CSS 全部公开符号。

## 实施进展

已完成基础颜色与数值、规则匹配与层叠、复合绘制值和字体请求。EBook 与 SVG 按各自文档语义消费结果，排版和绘制验收分别由宿主执行。

- [独立行为测试](Tests/CSSTests/CascadeTests.swift) 通过公开接口验证声明恢复、来源、优先级、字体与预算。[章节测试](../EBook/Tests/EBookTests/ChapterTests.swift) 验证共享解析与匹配。macOS 另运行 `bash Tests/run-reader-library-tests.sh --epub-render` 覆盖原生 EPUB 与内嵌 SVG 的显示、命中和文字位置。

- [类型测试](Tests/CSSTests/StyleTests.swift) 从样式表走到绘制参数，覆盖声明优先级、来源、尺寸、周期、装饰传播、字体继承与失败路径。[EBook 适配测试](../EBook/Tests/EBookTests/LayoutTests.swift) 另检查章节简写与逻辑位置。两端运行 CSS 与 EBook 包测试。macOS 额外运行上述两组阅读器回归。

### SVG 静态输出的系统颜色

SVG 配置支持 CSS2 的 28 个系统颜色关键字。静态输出使用固定的浅色 sRGB 调色板，避免依赖 UI 线程、设备外观和动态系统色。级联先允许系统色参与 fill 与 stroke 的候选竞争，再在变量替换后将有效颜色转换为六位 RGB。URL 仅转换备用色，保留片段引用。color、stop-color、flood-color 和 lighting-color 共用此规则。自定义属性原值、字体名、XHTML 配置和通用绝对颜色解析器保持不变。

测试按线性化 sRGB 相对亮度核算九组界面文字和底色的对比度，包含高亮文字在普通三维控件表面的组合。4.5 的下限用于调色板可读性检查，与 W3C 整图像素验收独立。

### SVG 文字的字偶距开关

`font-kerning` 可继承，`font` 简写重置为 `auto`。SVG 级联忽略非法关键字，变量替换后再次检查。计算字体请求时同时处理横排 `kern` 和竖排 `vkrn`，`none` 关闭，`normal` 开启，`auto` 交由塑形器默认策略。随后应用 `font-feature-settings` 的逐标签覆盖。SVG 旧式数值 `kerning` 仍由排版层处理，避免叠加原生字偶距。

### SVG 路径属性 d

第 425 阶段补齐 SVG 配置下的 `d` 声明。该属性缺省不继承，初始值为 `none`。接受 CSS 通用关键字、`none` 和带单个引号字符串的 `path()`。级联时过滤非法函数外形，保留自定义属性替换，路径命令和几何预算由 SVG 处理。XML 的裸路径数据仍由 SVG 文档解析器读取。

### SVG 同级绘制层级

第 430 阶段为 SVG 配置下的 `z-index` 增加声明校验。支持 `auto`、带符号整数和 CSS 通用关键字，默认不继承。忽略无效的字面值，避免小数或带单位的长度覆盖此前的有效声明。变量替换后沿用计算值校验。层级与实际遍历顺序由 SVG 场景构建器处理。

### SVG 路径校准长度

第 431 阶段在 SVG 配置中校验 `path-length`，允许 none、零、非负长度和 CSS 通用关键字。忽略字面负值与百分比，变量替换后再次检查。该属性默认不继承。SVG 将数值型 `pathLength` 作为表现属性传入，样式表与内联声明按级联优先级覆盖。

### SVG 实例的选择器边界

第 434 阶段为 Parsing SPI 增加 inShadowTree 标志。普通 style 调用沿用无父元素即文档根的判断。SVG 2 的 use 实例在适配器中截断定义树的父链，匹配上下文同时禁止 :root，避免把无父节点的实例根当作文档根。结构伪类和 of 子选择器共享这一上下文。属性继承仍从调用方提供的计算样式开始。

### SVG 首字母绘制样式

第 438 阶段支持顶层选择器末尾的双冒号 ::first-letter。解析器保留主体选择器及伪元素标志，级联分别建立普通规则和首字母规则索引。所有候选首字母规则都带同一个伪元素，比较主体优先级即可。普通元素、XHTML 与 visitRules 的普通选择器输出不匹配这类规则。

SVG 通过 Parsing SPI 按 text 元素匹配，使用首个内联片段的计算样式提供继承和自定义属性，另行级联 color、fill、stroke、fill-opacity、stroke-opacity。保留原布局、分组及装饰状态。本阶段未实现首字母字号重排、浮动和复杂标点选取。
