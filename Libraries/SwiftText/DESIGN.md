# SwiftText · 文档文字提取

独立 Swift Package，Swift 6，macOS 14 / iOS 17。向 LLM、朗读和索引提供按需读取的正文与来源。宿主管理授权、版本、语言选择、OCR、模型分词、语音合成、引用展示和缓存。模块不会发送文本或启动播放。

| 当前产品 | 直接依赖 | 范围 |
| --- | --- | --- |
| SwiftText | Foundation、CryptoKit | DocumentText、TextUnit、TextChunk、TextAnchor、TextSegmenter、PDFTextSegmenter |
| SwiftTextPDF | SwiftText、Foundation、PDFCore、AppKit 或 UIKit | 在私有 actor 内打开授权 PDF 数据，提取原生行，可合入区域识别或请求整页 OCR |
| SwiftTextEBook | SwiftText、Foundation、EBook | 复用 Reader SPI 的 ParsedChapter 及 narrationParagraphs，支持现有 EPUB、KF8 和 MOBI 章节加载器 |
| SwiftTextMarkdown | SwiftText | 复用宿主 Markdown 预览的逻辑正文和可读区间 |

格式包不依赖 SwiftText。现有书籍由宿主打开，传入惰性章节加载器，避免再解析一份容器、样式和权限信息。独立调用者可通过 DocumentText 的异步加载闭包接入其他格式。包级依赖解析需要相邻的 [PDF](../PDF/Package.swift)、[EBook](../EBook/Package.swift) 及其依赖 [SwiftMath](../SwiftMath/Package.swift)、[CSS](../CSS/Package.swift)、[GraphicsCore](../GraphicsCore/Package.swift)，核心 Target 可独立编译。[跨包客户端](../../Tests/TextContractClient.swift)验证后续按 BookSession 或 PDFSnapshot 接入的调用方向，纳入[九包冻结清单](../GraphicsContracts.md)。

[提取与投影](#提取与投影) · [调用](#调用) · [PDF 结构](#pdf-结构) · [引用与富文本](#引用与富文本) · [冻结接口](#冻结接口) · [验证](#验证) · [实施进展](#实施进展)

## 提取与投影

宿主固定文档身份、修订和提取策略，按页或按章惰性读取。格式适配器提供原文、可见范围、阅读顺序和格式信息。翻译、朗读和书籍 Chat 复用 TextSegmenter 的选区和可读片段。Chat 在提取后组装上下文、保留引用并应用独立的预算。原始字符串、拼接后的字符和模型 token 属于不同坐标空间。

例如 PDF 的两页之间有一张空白页，导出时仍保留两个分页符。引文跨页时按来源单元分别保存锚点，合成的分页符不指向任一页的字形。电子书同一段在两个阅读字号下可以跨不同的页，只要原文、可见范围与提取策略相同，章内引用应可复用。朗读回调先回到片段，再映射到原文，不能把发音时长或窗口偏移当作来源位置。

宿主缓存按文档、修订、单元、来源、策略和格式需求分区。分词窗口另依赖分词器与预算。OCR 覆盖范围变化后重建身份，样式改变只更新富文本投影。取消时停止拉取下一单元，失败不能被当成空白页缓存。调用方在展示恢复结果前再次核对当前文档身份。

## 调用

```swift-example
import Foundation
import SwiftText
import SwiftTextPDF

func extract(_ bytes: Data, revision: String) async throws -> String {
    let document = try DocumentText.pdf(data: bytes, identity: "manual", revision: revision)
    return try await document.fullText(pageBreak: "\n--- PAGE BREAK ---\n")
}
```

```swift-example
import SwiftText
import SwiftTextPDF

func passage(_ strings: [String], at index: Int, hasOCR: Bool) throws -> TextSegmenter.Fragment? {
    let source = try SwiftText.PDFTextSegmenter(passages: strings, hasOCR: hasOCR)
    let adapter: SwiftTextPDF.PDFTextSegmenter = source
    return try adapter.passage(at: index)
}
```

```swift-example
import SwiftText
@_spi(Reader) import SwiftTextEBook
@_spi(Reader) import EBook

func chapters(id: String, revision: String, count: Int,
              load: @escaping @Sendable (Int) async throws -> ParsedChapter) throws -> DocumentText {
    try DocumentText.ebook(identity: id, revision: revision, count: count, chapter: load)
}
```

- 一页或一个书脊项对应一个从零起算的单元。大文档用 `unit(at:)` 或 `chunks(in:maxUTF8Bytes:)` 逐个拉取，无全书预读。`fullText` 会在内存中拼接全文。调用方保证同一身份和修订下的原文、可见范围与 OCR 结果稳定。
- `chunks(in:maxUTF8Bytes:)` 限制每个正文片段的 UTF-8 字节数。顺序拼接 `separatorBefore` 与 `text` 可恢复单元正文。分隔符不占正文预算，模型的实际 token 预算由调用方计算。单个字素超过上限时抛出 `oversizedGrapheme`。
- `TextSegmenter.text(in:render:)` 按阅读顺序拼接选区内的可见段落，保留格式适配器的段落分隔符。翻译可用渲染回调保留 Markdown 代码换行和公式结构。书籍 Chat 使用提取的正文，并保留 PDF 页区或 EPUB 章节锚点。
- `next(in:bySentence:byLanguageRun:pageEnd:render:)` 从光标、选区或续读位置拉取下一个片段，按可见范围、行内语言及可选的句子或页面边界切分。默认按语言切分，传入 `byLanguageRun: false` 可跨语言读取同一可见段落，仍遵守选区、句子和页面限制。宿主可替换供合成的文本，片段仍保留原范围，供续读和高亮使用。PDF 适配器保留原生和 OCR 段落的顺序，宿主保留页坐标。
- 片段文本是 Swift `String`，传输和分块预算使用其 UTF-8 表示。原生选区和高亮使用逻辑正文的 UTF-16 范围，`utf8Range(for:)` 可转换为同一逻辑正文中的 UTF-8 字节偏移。公式替换和清理后的字符串可能与源片段长度不同，位置始终以源片段为准。
- 引用保留文档、修订、单元、来源和该单元原始逻辑字符串中的 UTF-8 半开区间。`resolve` 校验来源、版本和可见范围。原始文件字节、不同 PDF 解码器或 OCR 版本之间不能直接复用偏移。
- 取消在加载前后与分段时检查。空页返回空内容，受保护或禁止复制的 PDF 拒绝打开。regions 提供未旋转页坐标的识别行，先放原生行，再按输入顺序去除与已放置行重叠达到较小面积 60% 的识别行，剩余部分共同排序。超出裁切框或原生几何不完整时拒绝不可靠的合并。ocr 仅用于合并后仍无文字的页。

## PDF 结构

已加载的 PDF 阅读段落直接传给 [SwiftText.PDFTextSegmenter](Sources/SwiftText/PDFTextSegmenter.swift)。该值仅依赖有序字符串和 OCR 标记，不持有 PDF 文档。段间插入一个换行，passage(at:) 返回的范围以拼接原文的 UTF-16 计数，朗读时去掉软连字符，原文偏移保持不变。空白段和越界索引返回 nil。SwiftTextPDF 通过[类型别名](Sources/SwiftTextPDF/PDFTextSegmenter.swift)暴露同一类型，原始 PDF 数据的解析仍由 SwiftTextPDF 调用 PDFCore。

没有区域 OCR 输入且本页结构树能完整映射正文时，SwiftTextPDF 按结构树顺序提取，沿用原文范围并排除装饰标记，策略为 `pdfcore/tagged/1`。其余页面使用行框排序。默认用 U+000C 分页，相邻每两页之间恰好插入一次，保留空白页位置，无附加首尾标记。行框转为显示方向后按行框中心与高度分组，左右相邻的行检测公共栏间空隙，跨栏行分隔上下区域。同一行内的片段在水平间隙大于较大行高的 0.15 倍时插入一个空格，否则直接拼接。普通行用一个换行，行中心间距达到较大行高的 1.7 倍后按比例增加换行，最多八个。间距表达相对空间，不保证像素级复原。无法获得完整且不重叠的原生行范围时，若没有区域识别输入则保留 PDFCore 原文，否则抛出 invalidRange，禁止在缺少几何信息时猜测去重。复杂表格、竖排、从右向左的分栏和多于两栏的阅读顺序仍需额外规则。

## 引用与富文本

本包的 [来源身份](Sources/SwiftText/Identity.swift)、[富文本](Sources/SwiftText/Formatting.swift)、[分词窗口](Sources/SwiftText/Windows.swift) 和 [提取入口](Sources/SwiftText/DocumentText.swift) 共同组成核心契约。SwiftText 核心不导入任何格式、UI 或绘图模块。

TextSourceIdentity 将提取策略版本和 SHA-256 指纹绑定。指纹以大端 UInt64 长度加 UTF-8 原文字节开头，随后按显示顺序加入每个可见区间的起止 UTF-8 偏移及带长度的分隔符。原文、隐藏范围、分栏顺序与分隔符任何变化均使旧偏移失效。纯格式变化不使原文失效。自定义加载器更换解码规则必须更新 policy。OCR 和原生混排将保留的识别行按输入顺序追加到原生字符串，每行前加 LF，再使用显示顺序的区间切片。锚点按显示顺序解析，不能直接当作 PDFPage 的字符索引。迁移后的策略使用 pdfcore/ 前缀，旧版 pdfkit/ 锚点需重新提取并建立索引。

resolve、attributedText(for:) 必须同时校验文档、修订、单元、来源、提取身份、字素边界、可见性及引文字节。不同提取身份报 staleSource，旧的无指纹数据不能自动恢复。需要恢复时显式调用 relocate，仅在同版同单元同来源的可见片段中匹配完全相同的 UTF-8 引文。唯一命中可重定位，多解时要求前后各最多 16 个可见字素的上下文唯一匹配，仍有歧义报 ambiguousQuote。返回新锚点后由调用方决定是否保存。序列化锚点含原文和局部上下文，遵循原文访问控制，不写诊断日志。

TextUnit.attributedContent 和 DocumentText.attributedText(for:) 按需生成 Foundation AttributedString。输出字符须分别与 content 和 resolve 相同，分隔符不附带链接。TextStyleRun 的 UTF-16 区间只用于适配平台输入，输出锚点沿用原文 UTF-8。内嵌粗体、斜体、代码语义叠加，内层语言与 HTTP(S) 链接优先。EPUB 使用显式标记和 lang 属性，PDF 仅在原生富文本与原文字节一致时采集字体特征和链接，纯文本任务可传 formatting: false。不会重现完整 CSS、字体或页面布局，富文本索引不能持久化为原文位置。

`windows` 接受宿主分词计数函数、上下文预算、预留量与重叠片段数。按完整拼接结果重新计数，超限片段按字素二分，无法再分报 `tokenBudgetExceeded`。重叠不足以容纳新片段时减少重叠，保证每个窗口推进。分词器须确定且返回非负结果。`TextChunk.source(forUTF16:)` 将块内的非空 UTF-16 区间扩展到完整字素，再返回带独立引文的子锚点。

## 冻结接口

SwiftText 核心以[提取](Sources/SwiftText/DocumentText.swift)、[朗读](Sources/SwiftText/TextSegmenter.swift)和 [PDF 段落](Sources/SwiftText/PDFTextSegmenter.swift)的实际声明为准。以下四个模块给出依赖格式包冻结接口的目标设计。当前 PDFCore、Reader SPI 和 Markdown 预览入口由独立包测试，目标投影桥和格式快照适配接口参加声明验证。

```swift
// Module: SwiftTextProjection
import SwiftText
import GraphicsCore

public struct TextFragment: Sendable {
    public let range: TextRange
    public let language: String?
    public let region: Rect2D?
    public let resourceID: String?
    public init(range: TextRange, language: String?, region: Rect2D?, resourceID: String?) throws { fatalError() }
}
public struct TextBlock: Sendable {
    public let fragments: [TextFragment]
    public let separatorBefore: String
    public init(fragments: [TextFragment], separatorBefore: String) throws { fatalError() }
}
public struct TextSection: Sendable {
    public let document, revision: String
    public let index: Int
    public let unit: TextUnit
    public let logical: TextIndexMap
    public let blocks: [TextBlock]
    public let projections: [TextProjection]
    public init(document: String, revision: String, index: Int, unit: TextUnit,
                logical: TextIndexMap, blocks: [TextBlock], projections: [TextProjection]) throws { fatalError() }
    public func logicalRange(for anchor: TextAnchor) throws -> TextRange { fatalError() }
    public func originalRanges(for anchor: TextAnchor) throws -> [TextRange] { fatalError() }
}
public protocol TextSource: Sendable {
    var document: DocumentText { get }
    func section(at index: Int) async throws -> TextSection
}
```

TextUnit 自身不携带文档 ID、修订或单元序号。适配器须从同一次加载构造单元和索引，校验文档与修订非空、序号在 document.count 范围内。TextSection 构造时拒绝空身份和负序号，通过 SwiftText 包内校验方法比对 logical 与单元原始字符串的 UTF-8 字节。不能用删除隐藏内容、调整栏序后的 content 代替原始字符串，也不向包外暴露隐藏文本。

每个 fragment 必须属于同一 logical 映射，边界落在完整字素上。按阅读顺序逐块拼接，首块 separatorBefore 为空，后续先加入 separatorBefore，再按顺序追加块内可见片段。必须逐段核对单元的可见范围、顺序与分隔符，拼接结果逐字节等于 content。即便两段文字相同也不能交换来源。空页使用空块列表。每个底层源域各有一份 [TextProjection](../GraphicsCore/DESIGN.md)，目标域均为 logical。logicalRange 先校验同一快照内的完整锚点再换算；originalRanges 逐份逆投影，按资源及逻辑顺序保留所有不连续命中。缺映射返回空列表，区域可独立命中。合成分隔符不产生可点击的原始字形。一次调用绑定同一次加载，禁止重复读取后套用旧偏移。

```swift
// Module: SwiftTextPDF
import SwiftText
import SwiftTextProjection
import PDF
import GraphicsCore

public struct PDFTextSource: TextSource {
    public init(snapshot: PDFSnapshot, regions: @escaping @Sendable (PDFPageKey) async throws -> [PDFOCRRegion]) throws { fatalError() }
    public var document: DocumentText { fatalError() }
    public func section(at index: Int) async throws -> TextSection { fatalError() }
    public func selection(for anchor: TextAnchor) async throws -> [GraphicsCore.TextSelectionGeometry] { fatalError() }
}
```

```swift
// Module: SwiftTextEBook
import SwiftText
import SwiftTextProjection
import EBook

public struct PublicationTextSource: TextSource {
    public init(book: BookSession) async throws { fatalError() }
    public var document: DocumentText { fatalError() }
    public func section(at index: Int) async throws -> TextSection { fatalError() }
}
```

```swift
// Module: SwiftTextMarkdown
import SwiftText
import SwiftTextProjection
import SwiftMarkdown

public struct MarkdownTextSource: TextSource {
    public init(page: MarkdownPage, identity: String, revision: String) throws { fatalError() }
    public var document: DocumentText { fatalError() }
    public func section(at index: Int) async throws -> TextSection { fatalError() }
}
```

PDFTextSource 使用 PDFPageText.source、lines 和 nativeProjection，策略独立于 PDFKit。selection 只接受同域已校验锚点并通过同一个 PDFPageText 查询。PublicationTextSource 从会话获取发布身份、版本及书脊正文。MarkdownTextSource 用 displayText 和 projection 生成一个单元，将隐藏标记和附件映射回源码。格式包不得反向导入 SwiftText。关闭、取消、权限和预算错误原样抛出，不得转为空文本。

## 验证

在仓库根目录执行 `swift test --package-path Libraries/SwiftText` 和 `python3 Tests/verify-shared-contracts.py`。测试包含合成三页 PDF、空页、双栏、段距、OCR 回调、真实章节解析器处理的 XHTML、字素边界、来源往返与修订隔离。SDK 类型检查不替代真机阅读与语音验收。

覆盖原生行与 OCR 区域重叠、多栏跨栏行、空白页、同文多次出现、组合字素及双向文本。对每个窗口核对完整计数与新增内容。对每个可恢复锚点核对原文字节、可见性和来源。纯文本与富文本的字符应相同，跨版本或有歧义的恢复不得静默命中。

## 实施进展

核心、PDF、EBook 和 Markdown 预览适配已有独立产品。Mac 和 iPad 的 PDF、EPUB 和 Markdown 预览通过 TextSegmenter 提取翻译和朗读正文。现有 PDF 与 EPUB Chat 入口使用相同的来源投影。核心契约由源码直接校验。上文的目标格式接口规定统一快照、出版物会话及 Markdown 页面的接入方向。具体产品以[包清单](Package.swift)为准，调用示例与冻结声明分开验证。
