# SwiftMath · 数学表达式与排版

**首版接口**　[八包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

[SwiftEBook](../SwiftEBook/docs/MathML.md) 提交 Presentation MathML，[SwiftMarkdown](../SwiftMarkdown/DESIGN.md) 提交去掉定界符的 LaTeX。两者提供原文 TextRange、字体环境与可用宽度。PDF 公式工具由宿主将公式结果转为独立批注外观，SwiftPDF 不解析数学语言。宿主持有源码、附件、无障碍焦点和缩放状态。

## 解析与布局

SwiftMath 产品内分 MathCore、MathLaTeX、MathML、MathLayout 四个目录。保留一套带原文范围的树，只有语法前端按输入切换。解析无需字体，布局可对同一棵树反复执行。内部通过 SwiftGraphicsCoreCT 获取字形，禁止导入出版物、Markdown 或 UI 模块。

```swift
// Module: SwiftMath
import SwiftGraphicsCore

public enum MathSyntax: Sendable { case latex, presentationMathML }
public enum MathError: Error { case invalidInput, unsupported, limitExceeded, invalidLayout, missingFont }
public enum MathRole: Sendable { case row, token, fraction, root, scripts, matrix, cell, space }
public struct MathNode: Sendable {
    public let role: MathRole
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
    case glyphs(TextSnapshot, Paint, Affine2D)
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
                               font: FontRequest, color: ColorValue, fonts: any FontProvider,
                               maxBytes: Int) throws -> MathBox { fatalError() }
}
```

- 输入范围沿用原始 TextIndexMap 和单位。每个子节点范围包含于父节点，实体和命令展开仍定位到输入词法单元。行按阅读顺序，分式先分子再分母，根式先被开方项再可选根指数，上下标按基体、下标、上标，缺位用空行。矩阵按行再按格。命中重叠时取最深节点，同深度取最后绘制者，空白外返回 nil。accessibleText 优先非空作者替代文本，再按结构生成线性读法。
- 支持标识符、数字、运算符、分组、分式、根式、上下标、矩阵与间距。LaTeX 限定命令表，拒绝文件、进程、宏定义和递归展开。MathML 禁止 DTD、外部实体和任意资源加载。语法错误与合法但不支持的结构分开报告。按 UTF-8 字节、节点数和根为 1 的深度在分配前检查正上限，溢出即失败。
- 左上原点、y 向下、排版点。baseline 为上沿到基线的距离，下降部为高度减 baseline。宽度有限且为正，超宽保留固有尺寸并标记 overflow。display 控制大型运算符和间距。按字体数学度量或确定的字号比例计算轴线、脚标和线宽。仅生成纯色路径与已定位字形，字体租约随 TextSnapshot 保留。布局预算含树、字形、字体快照与路径，超限整式失败。缓存按来源域、范围、语法、替代文本、样式、宽度和字体注册表版本隔离。

## 输出

```swift
// Module: MathSystemRenderer
import SwiftMath
import SwiftGraphicsCore

public enum MathSystem {
    public static func render(_ box: MathBox, scale: Double, maxBytes: Int) throws -> ImageResource { fatalError() }
}
```

```swift
// Module: MathMVGRenderer
import SwiftMath
import SwiftMVG

public enum MathRecorder {
    public static func record(_ box: MathBox) throws -> DisplayList { fatalError() }
}
```

系统产品内部通过共享 CG/CT 桥输出透明背景，按正倍率向上取整，预算含行填充和临时表面。向量产品按 marks 顺序封存字体与命令。宿主内嵌时直接消费 MathBox，不重复解析或塑形。两个产品独立链接，排版器不创建 Metal 设备。

## 迁移验收

先从 ReaderLaTeXMath 和 EBookMathLayout 抽取上述共同逻辑，再接入两类调用者。用等义的两种输入核对分数线、上下标、矩阵、中文和缺字。固定字体比较基线和墨迹边界，允许光栅边缘差一设备像素。覆盖超宽、截断、恶意嵌套、零预算、替代朗读与原文命中，保留编辑中的不完整源码。
