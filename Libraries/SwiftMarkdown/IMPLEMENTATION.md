# SwiftMarkdown · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 实施进展

[SwiftMarkdown](Package.swift) 承接 Reader 的 Markdown 解析、源码坐标、公式遮罩、代码块、表格、语法标记与格式操作。ReaderMarkdownDocument 继续在应用层组合笔记附件、嵌入、AI 引用和朗读。冻结声明描述目标分层，现有包尚未完成全部产品拆分。

笔记与聊天的标准块级和行内解析统一使用 Foundation 的 `AttributedString(markdown:options:)`，并启用原文位置属性。笔记在原文模式中编辑与保存，预览只读。表格、公式、附件和引用沿用应用层布局，原文与预览的坐标映射用来恢复选区和滚动位置。
