# SwiftText · 文档文字提取

独立 Swift Package，Swift 6，macOS 14 / iOS 17。向 LLM、朗读和索引提供按需读取的正文与来源。宿主管理授权、版本、语言选择、OCR、模型分词、语音合成、引用展示和缓存。模块不会发送文本或启动播放。

| 产品 | 直接依赖 | 范围 |
| --- | --- | --- |
| SwiftText | Foundation | DocumentText、TextUnit、TextPurpose、TextChunk、TextAnchor |
| SwiftTextPDF | SwiftText、PDFKit | 在私有 actor 内打开授权 PDF 数据，提取原生行，按需请求整页 OCR |
| SwiftTextEBook | SwiftText、SwiftEBook | 复用 Reader SPI 的 ParsedChapter 及 narrationParagraphs，支持现有 EPUB、KF8 和 MOBI 章节加载器 |

格式包不依赖 SwiftText。现有书籍由宿主打开，传入惰性章节加载器，避免再解析一份容器、样式和权限信息。独立调用者可通过 DocumentText 的异步加载闭包接入其他格式。包级依赖解析需要相邻的 SwiftEBook，核心 Target 可独立编译。[跨包客户端](../../Tests/TextContractClient.swift)验证后续按 BookSession 或 PDFSnapshot 接入的调用方向，保持[八包冻结清单](../GraphicsContracts.md)独立。

## 调用

```swift
import Foundation
import SwiftText
import SwiftTextPDF

func extract(_ bytes: Data, revision: String) async throws -> String {
    let document = try DocumentText.pdf(data: bytes, identity: "manual", revision: revision)
    return try await document.fullText(pageBreak: "\n--- PAGE BREAK ---\n")
}
```

```swift
import SwiftText
@_spi(Reader) import SwiftTextEBook
@_spi(Reader) import SwiftEBook

func chapters(id: String, revision: String, count: Int,
              load: @escaping @Sendable (Int) async throws -> ParsedChapter) throws -> DocumentText {
    try DocumentText.ebook(identity: id, revision: revision, count: count, chapter: load)
}
```

- 一页或一个书脊项对应一个从零起算的单元。大文档用 unit(at:) 或 chunks(in:for:) 逐个拉取，无全书预读。fullText 会在内存中拼接全文。调用方保证同一身份和修订下的原文、可见范围与 OCR 结果稳定。
- LLM 用 .llm(maxUTF8Bytes:) 限制每个正文片段的字节数。按顺序拼接 separatorBefore 与 text 恢复单元正文。分隔符独立于正文预算，模型的实际 token 预算由调用方计算。单个字素已超过上限时抛 oversizedGrapheme。
- 朗读用 .speech(maxCharacters:) 按可见段、行和句末标点分段，以扩展字素计数。跳过空白片段，不合成分页标记。当前语言提示按书传入，句读为启发式。语音回调使用 source(forUTF16:) 扩展到完整字素。引用保留文档、修订、单元、来源和该单元原始逻辑字符串中的 UTF-8 半开区间；resolve 校验来源、版本和可见范围。原始文件字节、不同 PDF 解码器或 OCR 版本之间不能直接复用偏移。
- 取消在加载前后与分段时检查。空页返回空内容，受保护或禁止复制的 PDF 拒绝打开。原生文字缺失时才调用宿主提供的 OCR，混排页不会将两份文字相加。

## PDF 结构

默认用 U+000C 分页，相邻每两页之间恰好插入一次，保留空白页位置，无附加首尾标记。行框转为显示方向后按基线分组，左右相邻的行检测公共栏间空隙，跨栏行分隔上下区域。普通行用一个换行，行中心间距达到较大行高的 1.7 倍后按比例增加换行，最多八个。间距表达相对空间，不保证像素级复原。无法获得完整且不重叠的行范围时保留 PDFKit 原文，避免静默丢字。复杂表格、竖排、从右向左的分栏和多于两栏的阅读顺序仍需额外规则。

## 验证

在仓库根目录执行 `swift test --package-path Libraries/SwiftText` 和 `python3 Tests/verify-shared-contracts.py`。测试包含合成三页 PDF、空页、双栏、段距、OCR 回调、真实章节解析器处理的 XHTML、字素边界、来源往返与修订隔离。SDK 类型检查不替代真机阅读与语音验收。
