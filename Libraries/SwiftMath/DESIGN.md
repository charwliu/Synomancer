# SwiftMath · 数学表达式与排版

**首版接口**　[九包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

[EBook](../EBook/DESIGN.md#数学公式与嵌入对象) 提交 Presentation MathML，[SwiftMarkdown](../SwiftMarkdown/DESIGN.md) 提交去掉定界符的 LaTeX。两者提供原文 TextRange、字体环境与可用宽度。PDF 公式工具由宿主将公式结果转为独立批注外观，PDF 不解析数学语言。宿主持有源码、附件、无障碍焦点和缩放状态。

[从语法树到公式盒](#从语法树到公式盒) · [冻结接口](#冻结接口) · [迁移验收](#迁移验收) · [实施进展](#实施进展)

## 从语法树到公式盒

LaTeX 和 Presentation MathML 分别读取控制序列与元素结构，归一到同一种表达式树。宿主在剥离外层定界符时保留正文起点。节点沿用源域，合成的分数线、根号与定界符可以回指所属结构。解析器只解释受支持的数学语法，不执行外部命令或读取文件。超深嵌套、节点超限与普通的未完成输入分开处理。编辑宿主保留源码，不能把部分排版结果当成新原文。

### 度量和递归布局

从父节点向下传递数学样式、字体环境与宽度约束，从叶子向上合并推进量、基线上下的占用和墨迹边界。行内公式以基线加入周围文字，墨迹越过推进框时仍须覆盖绘制和命中。脚标按嵌套层级选择样式，不能在后端再次缩小。矩阵先收集列宽及逐行基线，再定位单元。可用宽度不足时向调用方报告实际占用，由外层决定独立展示或滚动。

以带上标的分式为例，先分别度量分子与分母，取较宽者并加入横向留白，按数学轴、线厚和最小间隙安排上下盒。上标相对整个分式定位。只有最后一步把各子盒的局部坐标合成到外层基线。分子文字命中返回分子范围，分数线命中返回分式范围，替代朗读按结构顺序生成。

### 复用与绘制

语法树复用要求输入语法、原文及映射一致。布局缓存还要区分样式、字体实例与度量、可用宽度及排版策略。绘制倍率只影响设备输出。系统绘制和 MVG 录制消费同一份字形、线条、位置和来源，不能各自重新选择字体。缺字、无效度量、超预算或取消时不发布半个公式。

## 冻结接口

### 解析与布局

SwiftMath 产品内分 MathCore、MathLaTeX、MathML、MathLayout 四个目录。保留一套带原文范围的树，只有语法前端按输入切换。解析无需字体，布局可对同一棵树反复执行。内部通过 GraphicsCoreCT 获取字形，禁止导入出版物、Markdown 或 UI 模块。

```swift
// Module: SwiftMath
import GraphicsCore
import GraphicsCoreCT

public enum MathSyntax: Sendable { case latex, presentationMathML }
public enum MathError: Error { case invalidInput, unsupported, limitExceeded, invalidLayout, missingFont }
public enum MathVariant: Sendable { case automatic, normal, italic, bold, boldItalic, doubleStruck }
public enum MathTokenKind: Sendable { case identifier, number, op, literal }
public enum MathStyle: Sendable { case display, inline, script, scriptScript }
public enum MathRole: Sendable {
    case row, fraction, root, scripts, matrix, cell
    case token(MathTokenKind, value: String, variant: MathVariant)
    case space(em: Double)
}
public struct MathFontMetrics: Sendable {
    public let axisHeight, ruleWidth, scriptScale, scriptScriptScale: Double
    public init(axisHeight: Double, ruleWidth: Double, scriptScale: Double,
                scriptScriptScale: Double) throws { fatalError() }
}
public protocol MathFontService: Sendable {
    var provider: any FontProvider { get }
    var revision: UInt64 { get }
    func metrics(for font: FontID) throws -> MathFontMetrics?
    func shape(_ token: TextRange, request: FontRequest, variant: MathVariant) throws -> TextBlob
}
public enum MathFonts {
    public static func system(_ registry: any CoreTextFontRegistry) -> any MathFontService { fatalError() }
}
public struct MathNode: Sendable {
    public let role: MathRole
    public let styleOverride: MathStyle?
    public let source: TextRange
    public let children: [MathNode]
}
public struct MathExpression: Sendable {
    public let root: MathNode
    public let accessibleText: String
    public static func parse(_ source: TextRange, syntax: MathSyntax, alternative: String? = nil,
                             maxBytes: Int, maxNodes: Int, maxDepth: Int) throws -> Self { fatalError() }
}
public enum MathMark: Sendable {
    case glyphs(TextBlob, Paint, Affine2D)
    case path([PathElement2D], Paint)
}
public struct MathBox: Sendable {
    public let expression: MathExpression
    public let size: Size2D
    public let baseline: Double
    public let marks: [MathMark]
    public let overflow: Bool
    public func source(at point: Point2D) -> TextRange? { fatalError() }
}
public enum MathLayout {
    public static func typeset(_ expression: MathExpression, display: Bool, width: Double,
                               font: FontRequest, color: ColorValue, fonts: any MathFontService,
                               maxBytes: Int) throws -> MathBox { fatalError() }
}
```

- token.value 保存解码后的数学词元，source 始终指向原始标记。实体与命令展开按词元整体投影。styleOverride 缺省时继承父节点，根由 display 选择，脚标递降至 scriptScript。space 为有限 em 数。禁止通过重新解析源码恢复词元。
- MathFontService 绑定同一 provider.scope 与 revision。shape 接收解码词元的独立范围，输出的字体与字形映射必须属于该服务；系统实现每任务独立获取 CT 提取器。度量按实际 FontID 查询，轴高与正线宽以 em 计，脚标倍率满足 0 < scriptScriptScale ≤ scriptScale ≤ 1。无数学表时采用 0.25、0.04、0.7、0.5，缺字走共享回退链，耗尽报 missingFont。服务版本变化丢弃旧布局。
- 输入范围沿用原始 TextIndexMap 和单位。每个子节点范围包含于父节点，实体和命令展开仍定位到输入词法单元。行按阅读顺序，分式先分子再分母，根式先被开方项再可选根指数，上下标按基体、下标、上标，缺位用空行。矩阵按行再按格。命中重叠时取最深节点，同深度取最后绘制者，空白外返回 nil。accessibleText 优先非空作者替代文本，再按结构生成线性读法。
- 支持标识符、数字、运算符、分组、分式、根式、上下标、矩阵与间距。LaTeX 限定命令表，拒绝文件、进程、宏定义和递归展开。MathML 禁止 DTD、外部实体和任意资源加载。语法错误与合法但不支持的结构分开报告。按 UTF-8 字节、节点数和根为 1 的深度在分配前检查正上限，溢出即失败。
- 左上原点、y 向下、排版点。baseline 为上沿到基线的距离，下降部为高度减 baseline。宽度有限且为正，超宽保留固有尺寸并标记 overflow。display 控制大型运算符和间距。按字体数学度量或确定的字号比例计算轴线、脚标和线宽。仅生成纯色路径与已定位字形，字体租约随 TextBlob 保留。布局预算含树、字形、字体资源与路径，超限整式失败。缓存按来源域、范围、语法、替代文本、样式、宽度和字体注册表版本隔离。

### 输出

```swift
// Module: MathSystemRenderer
import SwiftMath
import GraphicsCore

public enum MathSystem {
    public static func render(_ box: MathBox, scale: Double, maxBytes: Int) throws -> ImageResource { fatalError() }
}
```

```swift
// Module: MathMVGRenderer
import SwiftMath
import MVG

public enum MathRecorder {
    public static func record(_ box: MathBox) throws -> DisplayList { fatalError() }
}
```

系统产品内部通过共享 CG/CT 桥输出透明背景，按正倍率向上取整，预算含行填充和临时表面。向量产品按 marks 顺序封存字体与命令。宿主内嵌时直接消费 MathBox，不重复解析或塑形。两个产品独立链接，排版器不创建 Metal 设备。

## 迁移验收

在已迁入的 [LaTeX 解析器](Sources/SwiftMath/LaTeXMath.swift) 和 [表达式模型](Sources/SwiftMathCore/EBookMathExpression.swift) 上接入原文范围，再迁入 MathML 前端与公式布局。分别验证电子书和 Markdown 调用方。用等义的两种输入核对分数线、上下标、矩阵、中文和缺字。固定字体比较基线和墨迹边界，允许光栅边缘差一设备像素。覆盖超宽、截断、恶意嵌套、零预算、替代朗读与原文命中，保留编辑中的不完整源码。

## 实施进展

[SwiftMathCore](Package.swift) 承接共享的 EBookMathExpression。SwiftMath 导出核心模块并负责 LaTeX 解析和笔记字体选择。EBook 的 EBookStyles 负责 MathML 解析，EBookLayout 继续负责电子书公式布局。宿主提供字体资源。冻结声明描述目标分层，现有包尚未完成全部产品拆分。
