# SwiftMarkdown · 源码、编辑与预览

**首版接口**　[八包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

Reader 笔记、独立文档和聊天共用语法树。SwiftMarkdown 内部分 MarkdownCore、MarkdownParser、MarkdownEditing、MarkdownLayout，按产品提供统一入口。模块名避开 Markdown。布局依赖 [SwiftMath](../SwiftMath/DESIGN.md) 和共享图形值，内部使用共享 CT 桥。无需导入 EBookLayout。原始 HTML 只作文本，禁止脚本、自动联网与任意路径读取。首版不解释网页 CSS 或直接加载 SVG。

## 源码模型

```swift
// Module: SwiftMarkdown
import SwiftGraphicsCore
import SwiftMath

public enum MarkdownProfile: Sendable { case document, note, chat }
public enum MarkdownFailure: Error { case wrongSource, invalidEdit, limitExceeded, invalidLayout, missingResource }
public enum MarkdownKind: Sendable {
    case paragraph, heading(Int), quote, list(ordered: Bool), item, rule, table, row, cell
    case text, emphasis, strong, strike, code(language: String?), link(String), image(String)
    case formula(display: Bool), wikiLink, embed, citation
}
public struct MarkdownNode: Sendable {
    public let kind: MarkdownKind
    public let source: TextRange
    public let body: TextRange
    public let children: [MarkdownNode]
}
public struct MarkdownDocument: Sendable {
    public let source: TextIndexMap
    public let profile: MarkdownProfile
    public let blocks: [MarkdownNode]
    public static func parse(_ text: String, profile: MarkdownProfile, maxBytes: Int,
                             maxNodes: Int, maxDepth: Int) throws -> Self { fatalError() }
    public func replacing(_ span: TextRange, with text: String) throws -> Self { fatalError() }
}
public protocol MarkdownResources: Sendable {
    func image(for node: MarkdownNode, maxBytes: Int) async throws -> ImageResource?
    func label(for node: MarkdownNode) async throws -> String?
}
```

- 以原始字符串为真值，保留 CRLF、空白、转义和未闭合定界符。source 包括标记，body 为标记内部的内容，纯文本两者相同。各节点使用同一源域的 UTF-8 半开区间，兄弟按原文排序。先识别围栏、缩进代码及行内代码，再处理表格、链接、强调和公式。代码中的竖线、美元符号和链接保持字面值。未闭合围栏至文末，未匹配行内语法按文本处理。
- document 支持标题、段落、列表、引用、分隔、代码、表格、链接、图像、强调、删除线和行内或块公式。note 增加双括号链接、嵌入与引用，chat 支持流式追加和引用，禁用笔记嵌入。扩展只产生节点，标签、附件、可点击目标和高亮主题由宿主处理。资源回调对图片和嵌入提供静态图，对扩展提供纯文本标签，nil 使用原文或替代文字。资源不得隐式执行代码。
- 正上限分别约束输入 UTF-8 字节、全部节点和从 1 起的嵌套深度。编辑沿用上限，先验证同源、标量与字素边界，再一次替换并分配新域。末端空范围可追加。重新分析受影响的块直至上下文稳定；无法证明等价时完整重解析。旧快照不变，旧域不得写回，失败不产生部分更新。

## 排版与输出

```swift
// Module: SwiftMarkdown
public enum MarkdownItem: Sendable {
    case glyphs(TextSnapshot, Paint, Affine2D)
    case image(ImageID, Rect2D)
    case formula(MathBox, Affine2D)
    case path([PathElement2D], Paint)
}
public struct MarkdownPage: Sendable {
    public let document: MarkdownDocument
    public let size: Size2D
    public let items: [MarkdownItem]
    public let resources: ResourceSnapshot
    public let projection: TextProjection
    public func hitTest(_ point: Point2D) throws -> TextRange? { fatalError() }
    public func selection(_ source: TextRange) throws -> [TextSelectionGeometry] { fatalError() }
}
public enum MarkdownLayout {
    public static func layout(_ document: MarkdownDocument, width: Double, font: FontRequest,
        color: ColorValue, fonts: any FontProvider, resources: (any MarkdownResources)?,
        maxBytes: Int) async throws -> MarkdownPage { fatalError() }
}
```

MarkdownPage 是当前宽度下一张连续的逻辑画布。左上原点、排版点、y 向下。宽度有限且为正。表格和代码可水平溢出，size 覆盖全部内容。projection 连接源码和显示文本，隐藏标记保留边界，实体和转义映射回完整词元。公式用 body 解析，行高计入上升部与下降部，解析失败保留源码。附件和公式按整项选择，空白外命中为 nil。布局预算含字体、解码图片、公式、投影与排版结果，按资源身份去重。取消抛 CancellationError，异步资源结果按文档域和本次布局请求隔离。

```swift
// Module: MarkdownRenderer
import SwiftMarkdown
import SwiftGraphicsCore

public protocol MarkdownBackend: Sendable {
    func render(_ page: MarkdownPage, region: Rect2D, scale: Double, maxBytes: Int) async throws -> ImageResource
}
```

```swift
// Module: MarkdownSystemRenderer
import SwiftMarkdown
import MarkdownRenderer
import SwiftGraphicsCore
import MathSystemRenderer

public struct MarkdownSystem: MarkdownBackend {
    public init() {}
    public func render(_ page: MarkdownPage, region: Rect2D, scale: Double,
                       maxBytes: Int) async throws -> ImageResource { fatalError() }
}
```

```swift
// Module: MarkdownMVGRenderer
import SwiftMarkdown
import MarkdownRenderer
import SwiftGraphicsCore
import SwiftMVG
import MathMVGRenderer

public struct MarkdownVector: MarkdownBackend {
    public init(renderer: MVGRenderer) { fatalError() }
    public func render(_ page: MarkdownPage, region: Rect2D, scale: Double,
                       maxBytes: Int) async throws -> ImageResource { fatalError() }
}
```

后端按 items 顺序绘制，公式使用同一 MathBox。region 为画布内非空区域，正倍率下最小边向下、最大边向上取整，超界或非有限输入失败。仅分配可见区域和必要临时缓冲，含行填充，超过正预算即失败。缓存键含版面身份、区域、倍率、色域与后端。编辑器焦点、撤销、文件保存、同步与 AI 均由宿主管理。

## 迁移验收

先接入 ReaderMarkdownDocument 与 NativeMarkdownParser，再迁移预览和编辑操作。对同一源码逐块比对三个配置，逐字符追加与全量解析须一致。覆盖组合字符、双向文字、表格转义、嵌套列表、代码内公式、未完输入、错域编辑、资源取消、公式基线、局部与整页拼接。系统客户端单独运行，MVG 路径独立验收。
