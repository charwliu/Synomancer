# SwiftMarkdown · 源码、编辑与预览

**首版接口**　[九包接口契约](../GraphicsContracts.md) · Swift 6.2 或更新版本 · macOS 14 / iOS 17

Reader 笔记、独立文档和聊天共用语法树。SwiftMarkdown 内部分 MarkdownCore、MarkdownParser、MarkdownEditing、MarkdownLayout，按产品提供统一入口。模块名避开 Markdown。布局依赖 [SwiftMath](../SwiftMath/DESIGN.md) 和共享图形值，内部使用共享 CT 桥。无需导入 EBookLayout。原始 HTML 只作文本，禁止脚本、自动联网与任意路径读取。首版不解释网页 CSS 或直接加载 SVG。

[从源码到预览](#从源码到预览) · [冻结接口](#冻结接口) · [迁移验收](#迁移验收) · [实施进展](#实施进展)

## 从源码到预览

源码及其修订是编辑、预览和引用共同的依据。配置随解析请求固定，块级扫描先界定围栏、段落、列表和表格，再在允许的范围解析行内标记。行内代码和转义序列先保护，剩余位置再识别公式和强调。节点保留源码范围，显示文字去除定界符后仍可映射到原文。预览中的换行、项目符号和表格边框不能写回源码。

### 编辑与增量失效

编辑前校验文档域、修订、范围单位和字素边界。变更与新选区一起返回，撤销栈和输入法组合状态归宿主。增量实现从受影响的外层块开始，向后寻找块状态重新一致的位置。插入未闭合围栏可能改变后续整段文档，不能只重算当前行。找不到稳定边界时允许全量解析。流式聊天末尾的未完成片段保持可见，下一次追加后重新判定。

例如表格单元格里的转义竖线只贡献一个可见字符，行内代码中的美元符号不发起公式解析。点击公式按对象返回源码范围，编辑时恢复完整定界符。范围换算只在源码和显示串之间执行一次，平台选区不能直接用作持久化位置。

### 布局、资源与输出

布局按可用宽度、字体环境、配置和资源修订生成页面与交互区域。图片只通过宿主提供的资源接口解析，尺寸改变使相关块及后续位置失效。代码高亮若只改颜色可复用行界。公式以基线对齐，表格保留单元格与内容的变换。系统和矢量后端读取同一顺序，局部重绘保持背景、内容和装饰的叠放。异步结果发布前检查修订，迟到的图片或语法高亮不能覆盖新文本。

## 冻结接口

### 源码模型

```swift
// Module: SwiftMarkdown
import GraphicsCore
import SwiftMath

public enum MarkdownProfile: Sendable { case document, note, chat }
public enum MarkdownFailure: Error { case wrongSource, invalidEdit, limitExceeded, invalidLayout, missingResource }
public enum MarkdownKind: Sendable {
    case paragraph, heading(Int), quote, list(ordered: Bool), item, rule, table, row, cell
    case task(checked: Bool), inlineCode, codeBlock(language: String?), diagram(engine: String)
    case text, emphasis, strong, strike, link(String), image(String)
    case formula(display: Bool), wikiLink, embed, citation
}
public struct MarkdownNode: Sendable {
    public let kind: MarkdownKind
    public let source: TextRange
    public let body: TextRange
    public let children: [MarkdownNode]
}
public struct MarkdownEdit: Sendable {
    public let range: TextRange
    public let replacement: String
    public init(range: TextRange, replacement: String) { fatalError() }
}
public struct MarkdownEditResult: Sendable {
    public let document: MarkdownDocument
    public let invalidated, reparsed: TextRange
    public let sourceChanges: TextProjection
    public func selection(_ previous: TextRange, affinity: TextAffinity) throws -> TextRange { fatalError() }
}
public struct MarkdownDocument: Sendable {
    public let source: TextIndexMap
    public let profile: MarkdownProfile
    public let blocks: [MarkdownNode]
    public static func parse(_ text: String, profile: MarkdownProfile, maxBytes: Int,
                             maxNodes: Int, maxDepth: Int) throws -> Self { fatalError() }
    public func applying(_ edits: [MarkdownEdit]) throws -> MarkdownEditResult { fatalError() }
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

#### 编辑事务与可读正文

所有配置支持任务列表，task 是 item 的首个标记，source 含方括号，body 为勾选字符。区分行内代码、围栏或缩进代码和图表。仅将 mermaid 围栏归为 diagram，宿主可通过 image 提供静态结果，失败显示代码。预览不得执行源文中的脚本。代码语言取首个信息词。任务切换只替换 body。

applying 以旧域坐标接收非空、升序、互不重叠的编辑，拒绝同起点或切开字素。先校验整批和输出预算，再一次提交；失败保留原文。replacing 委托单项事务。invalidated 和 reparsed 分别为旧、新域实际失效块的最小包围范围；上下文不稳定时可覆盖全文。sourceChanges 按未变字素及不可分替换段映射，删除和插入使用空端。选区首尾向外对齐，空插入点按 affinity 决定替换前后。错域拒绝。编辑映射与正文显示映射分开，禁止用可见文字偏移修改源码。

### 排版与输出

```swift
// Module: SwiftMarkdown
public enum MarkdownItem: Sendable {
    case glyphs(TextBlob, Paint, Affine2D)
    case image(ImageID, Rect2D)
    case formula(MathBox, Affine2D)
    case path([PathElement2D], Paint)
}
public struct MarkdownPage: Sendable {
    public let document: MarkdownDocument
    public let size: Size2D
    public let items: [MarkdownItem]
    public let resources: ResourceTable
    public let displayText: TextIndexMap
    public let projection: TextProjection
    public func hitTest(_ point: Point2D) throws -> TextRange? { fatalError() }
    public func selection(_ source: TextRange) throws -> [TextSelectionGeometry] { fatalError() }
}
public enum MarkdownLayout {
    public static func layout(_ document: MarkdownDocument, width: Double, font: FontRequest,
        color: ColorValue, fonts: any MathFontService, resources: (any MarkdownResources)?,
        maxBytes: Int) async throws -> MarkdownPage { fatalError() }
}
```

MarkdownPage 是当前宽度下一张连续的逻辑画布。左上原点、排版点、y 向下。宽度有限且为正。表格和代码可水平溢出，size 覆盖全部内容。projection 连接源码和 displayText，按逻辑顺序保存正文、段间换行和公式替代文本，隐藏标记保留边界，实体和转义映射回完整词元。公式用 body 解析，行高计入上升部与下降部，解析失败保留源码。附件和公式按整项选择，空白外命中为 nil。布局预算含字体、解码图片、公式、投影与排版结果，按资源身份去重。取消抛 CancellationError，异步资源结果按文档域和本次布局请求隔离。

```swift
// Module: MarkdownRenderer
import SwiftMarkdown
import GraphicsCore

public protocol MarkdownBackend: Sendable {
    func render(_ page: MarkdownPage, region: Rect2D, scale: Double, maxBytes: Int) async throws -> ImageResource
}
```

```swift
// Module: MarkdownSystemRenderer
import SwiftMarkdown
import MarkdownRenderer
import GraphicsCore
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
import GraphicsCore
import MVG
import MathMVGRenderer

public struct MarkdownVector: MarkdownBackend {
    public init(renderer: MVGRenderer) { fatalError() }
    public func render(_ page: MarkdownPage, region: Rect2D, scale: Double,
                       maxBytes: Int) async throws -> ImageResource { fatalError() }
}
```

后端按 items 顺序绘制，公式使用同一 MathBox。region 为画布内非空区域，正倍率下最小边向下、最大边向上取整，超界或非有限输入失败。仅分配可见区域和必要临时缓冲，含行填充，超过正预算即失败。缓存键含版面身份、区域、倍率、色域与后端。编辑器焦点、撤销、文件保存、同步与 AI 均由宿主管理。

## 迁移验收

先用已迁入的 [MarkdownParser](Sources/SwiftMarkdown/MarkdownParser.swift) 验证笔记源码坐标，再让 [ReaderMarkdownDocument](../../Applications/Synomancer/Reader/ReaderMarkdownDocument.swift) 和聊天的 [NativeMarkdownParser](../../Applications/Synomancer/UI/Shared/Chat/Components/ChatMessages/NativeMarkdownParser.swift) 接入同一源码模型。已迁入的格式操作按新编辑结果验证，预览按后端分别验收。对同一源码逐块比对三个配置，逐字符追加与全量解析须一致。覆盖组合字符、双向文字、表格转义、嵌套列表、代码内公式、未完输入、错域编辑、资源取消、公式基线、局部与整页拼接。系统客户端单独运行，MVG 路径独立验收。

## 实施进展

[SwiftMarkdown](Package.swift) 承接 Reader 的 Markdown 解析、源码坐标、公式遮罩、代码块、表格、语法标记与格式操作。ReaderMarkdownDocument 继续在应用层组合笔记附件、嵌入、AI 引用、朗读及编辑状态。冻结声明描述目标分层，现有包尚未完成全部产品拆分。

标准块级与行内解析使用固定版本的 [swift-markdown](https://github.com/swiftlang/swift-markdown/tree/0.9.0)。投影层把上游语法树转换成编辑器已有的展示属性，并将半开 UTF-8 范围转换为现有源码坐标格式。裸链接和任务项继续走 Foundation 兼容路径，保留旧版显示与勾选位置。公式保护、表格原地修改和保存继续以原始字符串为准。
