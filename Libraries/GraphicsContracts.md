# 九包公开接口 · 首版

**状态**　公开声明已冻结。九个包采用同一次接口评审，按模块独立记录指纹。首版从当前声明建立，不需要任何历史版本的源码、接口或测试结果。设计冻结针对公开声明、依赖方向与相应语义，不承诺 ABI，不代表 Package 已创建、实现已切换或性能验收完成。

| 包 | 模块与边界 |
| --- | --- |
| [GraphicsCore](GraphicsCore/DESIGN.md) | GraphicsCore 位图接口使用 Foundation.Data，公开类型不依赖 CoreGraphics。GraphicsCoreCG 提供平台转换，GraphicsCoreHB 和 GraphicsCoreCT 分别提供 HarfBuzz 和原生文字服务 |
| [CSS](CSS/DESIGN.md) | CSS 只消费共享值 |
| [SVG](SVG/DESIGN.md) | SVG 使用 CSS 与共享值，SVGHBText 提供文字塑形，SVGRenderer 录制场景交由 Metal 绘制 |
| [MVG](MVG/DESIGN.md#冻结接口) | MVG 核心不导入格式模块，SVGRenderer 单向引入 SVG，PDFRenderer 单向引入 PDFCore，PDFViewer 提供阅读器界面 |
| [SwiftMath](SwiftMath/DESIGN.md) | SwiftMath 负责公式树与基线，MathSystemRenderer 和 MathMVGRenderer 复用 MathBox |
| [SwiftMarkdown](SwiftMarkdown/DESIGN.md) | SwiftMarkdown、MarkdownRenderer 与两种后端，和电子书独立消费公式 |
| [PDF](PDF/DESIGN.md) | PDF、PDFFrameRendering、PDFKitInteraction 与 PDFMetalRenderer。直接使用 Metal，不经过 MVG |
| [EBook](EBook/DESIGN.md#冻结接口) | EBook 和 EBookRendering 独立于 MVG。EBookSystemRenderer 通过 MVGCG 绘制 SVG 位图。EBookRenderer 组合 MVG、SVGRenderer 和 MathMVGRenderer |
| [SwiftText](SwiftText/DESIGN.md) | 核心和四个适配模块。按需输出纯文本、AttributedString、引用与朗读片段 |

## 当前 SwiftPM 产品与依赖

下表记录仓库中的实际产品及**直接本地包依赖**。读者使用 SwiftText 的现有适配器时，需同时检出 EBook 和它依赖的 SwiftMath、CSS、GraphicsCore、SVG、PDF 和 MVG。GraphicsCore 已提供共享核心、GraphicsCoreCG、GraphicsCoreCT 和 GraphicsCoreHB，CSS 已提供样式表、层叠和复杂值求值，SVG 已提供静态文档、几何、渐变、图案、裁剪、蒙版、滤镜、标记和文字场景命令。SVGHBText 提供 HarfBuzz 塑形，MVGCG 为导出提供位图桥接。MVG 包中的 SVGRenderer 已接入同一场景的录制与 Metal 重放。上表描述迁移完成后的产品，不能据此在现有工程中导入模块。

| 当前包 | 已发布到本地工程的产品 | 直接本地包依赖 |
| --- | --- | --- |
| GraphicsCore | GraphicsCore、GraphicsCoreCG、GraphicsCoreCT、GraphicsCoreHB、GraphicsCoreHBCG | 无 |
| CSS | CSS | GraphicsCore |
| SVG | SVG、SVGHBText | CSS、GraphicsCore |
| SwiftMath | SwiftMath、SwiftMathCore | 无 |
| PDF | PDF、PDFCore、PDFCatalogCore、PDFLabelCore | GraphicsCore |
| SwiftMarkdown | SwiftMarkdown | SwiftMath |
| EBook | EBook、EBookLayout、EBookLayoutDynamic、EBookRenderers、EBookRendering、EBookSystemRenderer、EBookRenderer、BookCompression | CSS、GraphicsCore、MVG、PDF、SVG、SwiftMath |
| MVG | MVG、MVGCG、MVGPresentation、SVGRenderer、PDFRenderer、PDFViewer | GraphicsCore、PDF、SVG |
| SwiftText | SwiftText、SwiftTextPDF、SwiftTextEBook、SwiftTextMarkdown | EBook、PDF |

## 边界与冻结范围

GraphicsCore 的声明模型包含 RGBColor、RasterPixels、ImageInput、ImageDecoder 和 ImageAnimationDecoder。CImageCodec 保持内部依赖。SwiftText 核心指纹覆盖 PDFTextSegmenter，SwiftTextPDF 的类型别名、PDFCore 提取实现及依赖清单由 swiftTextFiles 逐文件记录。行为测试验证两个模块入口共享同一段落类型和原文坐标。

颜色值、图像资源、画刷插值及 MVG 输出共享 `GraphicsCore.ColorSpace`。跨包客户端核验该类型的传递，边界测试禁止通过别名重新导出旧名称。

包级直接依赖以 [GraphicsCore 表格](GraphicsCore/DESIGN.md) 为准。验证器从公开导入与声明的内部依赖合并推导包图，检查表格一致性和包级环。内部依赖按公开产品汇总，包括 EBookLayout 和 EBookStyles 等下层实现所需的本地模块。冻结清单记录每模块归属、声明指纹和依赖。冻结指纹约束目标接口。当前产品表单独通过 SwiftPM 清单核对，不把尚未迁移的产品当作已实现的目标接口。

PDF、EBook、SwiftMarkdown 之间没有依赖。三者使用各自的页面身份、编辑语义和输出请求。跨包共享 TextIndexMap、几何和字体资源协议 `FontResources`。SwiftMath 只处理传入范围，逻辑源域由格式层映射，不能将 PDF 页文本范围当作 Markdown 源码。格式包不能从渲染器反向获取源文件。系统客户端在 PDF 部分仅使用文档、帧请求与原生交互，独立 Metal 客户端在没有 MVG 的目录中验证 PDF 呈现，最后组合所有向量产品。

## 可重复验证

在安装双平台 SDK 的 Mac 仓库根目录运行 `python3 Tests/verify-shared-contracts.py`。每个包只维护一份 DESIGN.md。冻结接口与实施进展分别成节，进展置于文末。脚本核对设计文档链接与章节锚点，从九份 DESIGN.md 中按 Module 标记提取 Swift 声明。SwiftText 核心直接按路径排序编译实际源码，另记录包清单及已实现适配器的源码指纹。示例使用 swift-example 围栏。各模块内部按出现顺序保留块末换行、块间加一个 LF。每模块 UTF-8 的 SHA-256 见冻结清单 `GraphicsContracts.lock.json`。签名、默认参数与示意函数体都在指纹内，语义文字须同时人工评审。fatalError 仅为声明模型占位。测试从空目录构建，不依赖已安装的业务包。

1. 核查链接、模块归属、允许的公开导入、依赖顺序与冻结指纹。内部实现依赖仍按各包设计核验。
2. 在 arm64 macOS 14 与 iOS 17 的 SDK 目标上使用 Swift 6，把警告当错误。分别检查位图接口客户端、PDF Metal 客户端和完整调用链。检查共享层与 MVG 的同名 Paint、Gradient 能分别构造，检查显式坐标单位、不可伪造结果与快照绑定。独立客户端见[示例](../Tests/SharedContractClient.swift)。
3. 变更须评审模块、调用方及错误语义。仅在批准重新冻结时运行 `python3 Tests/verify-shared-contracts.py --freeze`。冻结时同时运行下述各包的 macOS 行为测试和 iOS 构建，双端全部通过才写清单，随后以默认模式复核。CI 和普通验证不能自动更新基准。

## 实现验收单独执行

两个 SDK 分别比对 GraphicsCore、GraphicsCoreCG 和 GraphicsCoreCT 的冻结声明与实际源码导出的公开符号及其声明，再用实际模块检查下游客户端。联合客户端通过泛型元素树读取 CSSInteraction，检查访问、悬停和按下状态的组合。SVG 与 CSS 的全部冻结公开符号也在两个 SDK 上与实际模块比对，包括 SVG 文档和场景、背景层、渐变画刷、边框、文字装饰和字体请求。下游客户端直接导入实际 SVG 和 CSS 模块。

MVG 与 SVGRenderer 在每个 SDK 上由 SwiftPM 构建，包含包资源访问器和包内依赖。声明模型与产品使用分离的模块搜索路径。同一工具链分别提取主符号图和跨模块扩展图，按 Swift 符号标识比较种类、可见性、声明片段（含默认参数）、协议遵循、继承和协议要求。新增、缺失、冲突或变更都会阻止冻结。跳过编译器合成成员，排除 SPI 和包内接口。符号图不保证枚举原始值、实现语义或二进制兼容性。仅导入实际产品的[客户端](../Tests/MVGResourceTests.swift)检查 SVG 桥、资源、录制、列表身份和异步提交。下游组合客户端也使用实际 MVG 产品。运行 `python3 -B Tests/test_mvg_contracts.py` 可单独检查默认参数、跨模块扩展、协议要求和冲突标识的反向用例。

普通校验还用 `swift package dump-package` 对照当前产品表，检查九份清单的包名、产品和本地包依赖。加 `--behavior` 或执行冻结时，执行全部九包的 macOS 测试与 iOS 构建，并使用 SwiftText 的实际构建产物在两个 SDK 上分别编译检查调用示例。接口检查不运行占位函数。实现后以真实产品重编译同一客户端，并以手工标注的独立样本做测试。文本验证三种单位每个合法端点往返、异域拒绝、双向插入点、字素完整性和投影。CSS 使用预期计算值，SVG 使用指定实例、路径点和颜色。电子书按书脊、链接、引文、分页锚点与跨章选区验证。Metal 独立检查整页与分块像素、异步取消、资源释放和峰值。两平台分别记录设备、倍率、时延分位数、内存峰值和异常。跳过、回退、模拟器与真机结果分开报告。


### HarfBuzz 接口和双端验收

版本 4 清单在 `modules` 中保留 27 个声明模型及其依赖，在 `shipped` 中按 SDK 分别记录 GraphicsCoreHB、SVGHBText 和 MVGCG。三者直接从 SwiftPM 产物提取公开符号，按符号标识和协议关系排序后取指纹。主图和跨模块扩展图都参与检查。显式声明的成员必须匹配，GraphicsCore 和 CSS 导入 Foundation 带来的编译器合成 `localizedDescription` 不参与比对。HarfBuzz 接口通过[实际调用方](../Tests/MVGResourceTests.swift)和 GraphicsCore 的富文本示例检查。

`python3 Tests/verify-shared-contracts.py --freeze` 在 macOS 与 iOS SDK 的接口校验、九包测试和构建通过后原子更新清单。无参数运行可复核冻结结果。iOS SDK 构建与模拟器运行分别验收。在每个包目录使用 `xcodebuild -scheme <scheme> -configuration Release ENABLE_TESTABILITY=YES -destination 'platform=iOS Simulator,id=<UDID>' -parallel-testing-enabled NO test`。CSS 和 SwiftMarkdown 使用包名，其他包使用包名加 `-Package`。记录各包的通过、失败及跳过数量。
