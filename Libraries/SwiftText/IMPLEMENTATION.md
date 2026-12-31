# SwiftText · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 实施进展

核心、PDF、EBook 和 Markdown 预览适配已有独立产品。Mac 和 iPad 的 PDF、EPUB 和 Markdown 预览通过 TextSegmenter 提取翻译和朗读正文。现有 PDF 与 EPUB Chat 入口使用相同的来源投影。核心契约由源码直接校验。上文的目标格式接口规定统一快照、出版物会话及 Markdown 页面的接入方向。具体产品以[包清单](Package.swift)为准，调用示例与冻结声明分开验证。
