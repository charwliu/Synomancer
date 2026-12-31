# SwiftMath · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 实施进展

[SwiftMathCore](Package.swift) 承接共享的 EBookMathExpression。SwiftMath 导出核心模块并负责 LaTeX 解析和笔记字体选择。EBook 的 EBookStyles 负责 MathML 解析，EBookLayout 继续负责电子书公式布局。宿主提供字体资源。冻结声明描述目标分层，现有包尚未完成全部产品拆分。
