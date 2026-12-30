# GraphicsCore · 共享颜色、几何、画刷、字体与文字

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**状态**　九个包均面向 Swift 6、macOS 14、iOS 17。文档中的 Swift 片段用于检查类型和调用方向，fatalError 代表待实现的方法体。运行验证见[统一验收](../GraphicsContracts.md)。

[包边界](#包边界) · [数据流与所有权](#数据流与所有权) · [几何和颜色的数值约束](#几何和颜色的数值约束) · [资源与平台转换](#资源与平台转换) · [文字处理链](#文字处理链) · [冻结接口](#冻结接口) · [验收条件](#验收条件) · [实施进展](#实施进展)

## 包边界

包提供五个独立产品及同名 Target。GraphicsCore 公开接口使用 Swift 标准库及 Foundation 的 Data，通过内部 CImageCodec 解码图像。源码按 Color、Geometry、Paint、Image、Resource、Font、Text、TextMapping、TextGeometry 分目录。GraphicsCoreCG → GraphicsCore、CoreGraphics，集中管理 Apple 图形类型转换。GraphicsCoreCT 在这两个 Target 之上提供字体和文字桥接。公共值不可变、Sendable，无设备、缓存和全局颜色环境。下表也是九包的目标依赖清单，每行列直接本地包依赖。

GraphicsCoreHBCG 集中提供 [CGFont 桥接](Sources/GraphicsCoreHBCG/FontBridge.swift)。GraphicsCoreHB 提供字体数据和身份，PDF 搜索字体与可见绘制字体分别解析。字体族映射通过 synthesizeBold 显式控制合成粗体，默认关闭。

排版支持矩形排除区域、HBLineStrut 的行框基准和 HBLineHeight 行高策略。段落可指定末行对齐、换行、空格断行及制表间隔。以上接口与字体映射随 GraphicsCoreHB 的实际符号图冻结。

GraphicsCoreHB 是独立的塑形与排版产品，使用包内 CHarfBuzz、CTextBoundary 和共享 GraphicsCore 类型。它随 SwiftPM 构建。九包校验从两个 SDK 的实际公开符号图计算接口指纹，另用宿主传入的字体请求、字体集合和路径编译下列两个示例。[HarfBuzz 来源与许可证](Sources/CHarfBuzz/README.md)

[系统字面](Sources/GraphicsCoreHB/InstalledFace.swift) 通过启用 HAVE_CORETEXT 的 CHarfBuzz 访问 Apple 平台已安装字体。iPad 宿主使用 Use Installed Fonts 的 app-usage 权限，不主动下载字体。默认系统目录之外的自定义目录保持隔离。按 PostScript 名核对实际字面，拒绝系统静默替换，再结合样式名、轴和字重特征选面。Core Text 提供字面、度量和轮廓，塑形显式限定为 HarfBuzz ot，MVG 使用 Metal 绘制矢量轮廓。

目录扫描可直接读取的静态字面若报告字重 400，按英文排印子族名、字体子族名的顺序查找样式，沿用系统字面的字重映射。这使同一 TTC 的 Regular、Bold、Black 能分别选中。保留可变字体轴、显式非 400 字重及书内嵌入字体原有的选面规则。

Heiti SC 和 Heiti TC 的 Light、Medium 四个静态字面可能在首次枚举时缺席。系统目录快照将四个 PostScript 名与枚举结果去重，逐一探测。首次失败按完整英文名重试一次。只有 Core Text 返回的 PostScript 名和 HarfBuzz 读取的 OpenType name ID 6 都匹配目标时才注册系统字面。连续失败时保留已有文件字面，不将苹方登记为黑体。此项双重校验仅用于这四个静态字面，可变字体的不同实例可能共用默认名称表。

Hannotate TC 和 HanziPen TC 缺字时，在显式候选之后、通用回退之前尝试同族 SC 对应字重，保留原字符和字素边界。只允许主家族时不跨家族补字。验收分开记录字面覆盖、回退来源、缺字、空轮廓和 Metal 空白。扩展区覆盖取决于设备已安装的字体，不能从开发机覆盖率推断 iPad 覆盖率。

[HBFonts.layout](Sources/GraphicsCoreHB/Typesetter.swift) 支持统一样式和富文本两种入口。
调用方可传入字体文件，系统 ICU 通过 CTextBoundary 提供双向算法和断行机会。
横排按段落解析方向，软换行继承段落上下文。竖排沿正 y 轴推进，列按书写方向排列。
当整词无法放入一行时按字素换行，至少容纳一个完整字素。
每行的 `consumed` 包含行末换行符和溢出的普通空格，`mapping.coverage` 仅覆盖实际排版的文字。
绘制时先平移到 `origin`，命中测试时从段落坐标减去同一个原点。
连字内部仅使用 GDEF 提供的完整光标数据，否则按整簇命中和选择。
SVG 文字塑形由 `SVGHBText` 提供。SVGRenderer 统一录制，MVG 执行 Metal 绘制。

### GraphicsCoreHB 富文本

传入同一 `TextIndexMap` 上互不重叠的 [HBSpan](Sources/GraphicsCoreHB/RichText.swift)。
范围可混用 UTF-8、UTF-16、Unicode 标量单位，边界须落在完整字素之间。每个片段提供完整样式，
间隙继承默认样式。同一排版任务共用横排或竖排方向。各片段可指定不同的字体、语言、
OpenType 特性、字距、基线偏移、前景色、背景色、下划线、删除线及链接。
段首样式决定方向、缩进、段间距、行高、制表位和对齐。两端对齐仅扩展非末行，
优先使用词间空格，无空格时使用允许断行的簇边界，含制表符的行保留制表位置。

[HBAttributedText](Sources/GraphicsCoreHB/AttributedText.swift) 对 Foundation 富文本做不可变快照。
使用 `.hbStyle` 或单项 `.hbFont`、`.hbForeground`、`.hbTracking` 等属性，单项属性优先。
这里使用 GraphicsCore 值类型，不会把系统 CTFont、NSFont 或平台段落对象自动转成 HB 样式。
以下示例中的 `fonts` 为已加载字体文件的 `HBFonts`，`body` 和 `heading` 为 `FontRequest`。

```swift-example
let text = NSMutableAttributedString(string: "标题\n正文")
text.addAttributes([.hbFont: heading, .hbUnderline: true], range: NSRange(location: 0, length: 2))
let snapshot = try HBAttributedText(text, defaultStyle: .init(font: body))
let setter = try snapshot.framesetter(fonts: fonts, extent: 320)
let page = try setter.frame(capacity: 480)
```

[HBFramesetter](Sources/GraphicsCoreHB/Framesetter.swift) 先对全文断行，再按固定行宽或列高分配矩形页面。
下一页从 `page.nextLineIndex` 继续。若整行放不下，返回空页且索引不前进。
页面查询使用页面所在坐标系，单行查询使用行基线局部坐标。
按视觉顺序读取 `line.fragments`。宿主绘制背景、`runIndex` 对应的字形及装饰线，
使用 `underlineBounds`、`strikethroughBounds` 和样式颜色。单个 U+FFFC 可绑定
`HBAttachment`，由宿主按其标识和片段矩形绘制图片或公式。
制表符和附件保留光标和选择区域，不生成占位字形。

#### 异形文本框、Ruby 与连字符

公开类型统一使用 `HB` 前缀，调用方使用 `HBFonts`、`HBSpan`、`HBLine` 和 `HBFrame` 等名称。
模块名仍为 `GraphicsCoreHB`，旧类型名没有兼容别名。

[HBTextPath](Sources/GraphicsCoreHB/PathFrame.swift) 接收直线、二次和三次贝塞尔曲线构成的复合路径，
默认使用奇偶填充，也支持非零环绕。开放子路径按填充规则隐式闭合。
排版器在展平路径上按整行高度寻找安全区间，按实际行度量重新检查，保守避开与边界相交的区域。
孔洞两侧的同行片段分别产生一条 `HBLine`，竖排时沿列搜索。容差控制曲线展平误差，
可用区间约束排版框，字形墨迹若有悬垂可由绘制端按原路径裁切。
异形框换页时保持原始输入和样式，用 `visibleRange.bounds.upperBound` 作为 `startingAt`。
空范围表示没有进展，须停止或更换文本框。

```swift-example
let source = TextIndexMap("漢字 typography")
let input = try source.range(0..<source.text.utf16.count, in: .utf16)
var annotated = HBTextStyle(font: body)
annotated.ruby = try HBRuby("かんじ", font: reading, gap: 1)
let span = HBSpan(range: try source.range(0..<2, in: .utf16), style: annotated)
var paragraph = HBParagraphStyle()
paragraph.hyphenation = .automatic(language: "en-US")
let page = try fonts.frame(input, defaultStyle: .init(font: body), spans: [span],
                           path: HBTextPath(outline, rule: .evenOdd), paragraph: paragraph)
```

示例中 `reading` 是与正文同方向的小字号 `FontRequest`，`outline` 是宿主给出的路径元素数组。
[HBRuby](Sources/GraphicsCoreHB/Supplements.swift) 也可以通过 `.hbRuby` 指定。
一个注音片段作为一个断行单位，支持前后两侧和起点、居中、终点对齐。
横排默认置于上方，竖排从右往左时默认置于右侧。较宽的注音会为基字预留空间。
[HBHyphenation](Sources/GraphicsCoreHB/Hyphenation.swift) 默认只识别软连字符 U+00AD。
自动模式按单词首字的字体语言或指定的后备语言查询 Core Foundation 词典，
语言缺少词典时保留手动断字和普通换行。连字符与正文共同试排，单词两侧至少各留两个 UTF-16 单元。
按字素强制换行时不做自动断字。含注音、断字标记或制表符的行保留自然间距。

绘制正文后遍历 `line.supplements`，在 `line.origin + supplement.origin` 绘制其独立的
`blob`。注音和新增的连字符不进入原文，命中与选择通过 `supplement.source` 回到正文索引。

HarfBuzz 的粗斜体请求优先选用可用的粗斜体字面或字重轴。同一请求字族有粗体，
而覆盖当前字素的斜体字面的可用字重落在常规或中等范围时，可以按字重差增厚该字面的轮廓。
合成通过独立的不可变字体实例保留原推进量，并给轮廓资源分配独立身份。显式字面和显式
`wght` 轴仍由调用方控制。地区回退在请求字族缺字时生效。日文地区字面可覆盖
长音符和共用标点。`und-Jpan` 指向日文地区回退。未标语言或标为 `und` 的片段含假名时，
可用假名确定日文回退。地区候选同时识别 Noto CJK 字族名与独立发布的地区短字族名。
[HarfBuzz 选面与轮廓实现](Sources/GraphicsCoreHB/HBFonts.swift)

SVGHBText 通过共享目录或指定的本地文件集提供字体。
共享作用域中的实例 ID 独立分配，字体资源仍由实际塑形后端持有。
受限塑形入口只接受首选字族，并在覆盖不足或输出缺字时返回空结果，让调用方保留原有回退链。

GraphicsCoreHB 根据 `FontRequest` 将字重、字宽、斜体和倾斜角映射到字面支持的
`wght`、`wdth`、`ital`、`slnt`。`FontDescriptor.face` 可以指定命名实例的
PostScript 名称，或按请求的字体族顺序查找实例的子族名称。命名实例提供初始坐标，
显式轴值可覆盖这些坐标。按各轴范围截断坐标，缺失的轴不影响回退字体。已定位的字形、
度量、轮廓和位图通过同一份不可变字体租约供系统绘制与 Metal 重放。

| 包 | 依赖 | 入口 |
| --- | --- | --- |
| GraphicsCore | 无 | 颜色、几何、绘制样式、字体与已定位文字 |
| [CSS](../CSS/DESIGN.md) | GraphicsCore | CSS 语法、值、层叠 |
| [SVG](../SVG/DESIGN.md) | GraphicsCore、CSS | 静态场景、HarfBuzz 塑形、图像资源解码 |
| [MVG](../MVG/DESIGN.md) | GraphicsCore、SVG、PDF | SVGRenderer 依赖 SVG，PDFRenderer 依赖 PDFCore，PDFViewer 提供阅读界面。核心只依赖 GraphicsCore 和 GraphicsCoreHB |
| [SwiftMath](../SwiftMath/DESIGN.md) | GraphicsCore、可选 MVG | 数学语法、布局与绘制 |
| [SwiftMarkdown](../SwiftMarkdown/DESIGN.md) | GraphicsCore、SwiftMath、可选 MVG | 源码编辑与预览 |
| [PDF](../PDF/DESIGN.md) | GraphicsCore | 固定页、原生交互和独立 Metal 呈现 |
| [EBook](../EBook/DESIGN.md) | GraphicsCore、CSS、SVG、SwiftMath、可选 MVG | 书内环境、排版与后端选择 |
| [SwiftText](../SwiftText/DESIGN.md) | GraphicsCore、PDF、EBook、SwiftMarkdown | 纯文本核心独立，格式适配器单向消费投影 |

SwiftPM 以包为单位检查环。SVG 到 MVG 的转换随 MVG 分发，禁止 SVG 反向引用它。可选指 Target 链接关系，启用本地包依赖后 SwiftPM 仍可能解析清单。系统客户端可独立使用 PDF 文档、交互与其他格式的系统后端。PDF 呈现单独链接 PDFMetalRenderer，无需 MVG。

## 数据流与所有权

格式包按来源解析数值和单位，布局或场景构建层解算参考盒，GraphicsCore 保存可跨任务传递的几何、画刷和文本值。平台桥只在输入和输出边界转换。设备、窗口、文件访问、异步调度及最终页面缓存属于调用方。一个文档关闭后，仍被显示列表或页面快照引用的资源必须存活到最后一次读取结束。

| 值 | 形成时机 | 失效条件 |
| --- | --- | --- |
| 路径与测量结果 | 确定局部坐标与精度要求后 | 路径内容或测量容差改变 |
| 画刷与描边 | 样式层给出颜色、坐标及描边参数后 | 资源修订、参考空间或样式改变 |
| 字体选择与字形 | 确定文本域、字体注册作用域和排版请求后 | 输入范围、方向、特性、字体实例或回退序列改变 |
| 平台对象 | 进入 CG 或 CT 桥后 | 平台对象所属作用域、颜色转换或资源租约失效 |

## 几何和颜色的数值约束

共享枚举 `GraphicsCore.ColorSpace` 描述颜色值、图像和渐变插值使用的色彩空间。内建空间为 sRGB、线性 sRGB 和 Display P3，ICC 以配置文件字节表示。平台桥接层负责转换为 `CGColorSpace`。

[包清单](Package.swift) 的 GraphicsCore 已实现双精度几何、路径测量、SRGBA、ColorValue、画刷、描边和 Paint。ImageID 与 Pattern 只传递标识、步长及变换。不同颜色空间之间的转换和渐变采样由后端执行。

- [曲线测量](Sources/GraphicsCore/Geometry/PathMeasure.swift) 用导数根计算边界，长度、单位切向和填充命中按给定误差细分后的折线计算。最大深度 32，路径元素和细分节点合计上限 1,048,576。空路径边界为零矩形，不能采样。
- [ICC 校验](Sources/GraphicsCore/Color/RGBProfile.swift) 支持 RGB 到 XYZ 的 v2/v4 矩阵与曲线子集，配置最大 4 MiB，标签最多 4096 个。要求白点、非奇异矩阵与三个色调曲线。只做结构和参数检查，实际输出前由后端验证目标转换。未支持的配置不得回退到 sRGB。
- [画刷](Sources/GraphicsCore/Paint/Paint.swift) 的枚举值在构造 Paint 时统一检查。空虚线表示实线，相位归零。画刷不能持有设备、平台对象或纹理。

曲线边界要包含曲线内部极值。命中与绘制使用相同的路径和填充规则，描边还要考虑端帽、连接和斜接限制。逆变换失败时终止该次反向定位。局部坐标一直保留双精度，到设备端才选择局部原点和可表示精度。插值色域、目标输出色域与透明度分别处理，透明像素不能通过反除零恢复颜色。

## 资源与平台转换

[RGBColor](Sources/GraphicsCore/Color/RGBColor.swift) 保存非预乘的浮点颜色和色彩空间。可选构造器要求分量有限且 Alpha 在 0…1，允许 RGB 超出显示范围。转换保留 Alpha，显式调用 boundedSRGBA() 时才将转到 sRGB 的颜色截断到单位区间。RGBColor.Space 区分线性 P3 和扩展 sRGB，画刷与渲染目标沿用 ColorSpace。

[RasterPixels](Sources/GraphicsCore/Image/RasterPixels.swift) 按从上到下的行序保存预乘 RGBA8 或单通道覆盖率。行步长可含填充，必须容纳整行，Data 必须容纳全部行。[ImageDecoder](Sources/GraphicsCore/Image/ImageDecoder.swift) 省略 maxSize 时仅读元数据，传入正值时解码指定帧。ImageInput.size 表示原图尺寸，缩小后的尺寸取自 pixels。ImageAnimationDecoder 在锁内推进单个游标，每帧独立持有像素。入口已取消、解码失败或到达尾部时 next() 返回 nil，重新播放需新建游标。

JPEG 2000 静态图通过内置 OpenJPEG 读取 JP2 容器（`image/jp2`）和 J2K 裸码流（`image/j2k`）。解码前检查 SIZ 中的尺寸、分量数（1–4）和瓦片数（最多 4096），调色板扩展也限制为最多 4 个分量。仅查询尺寸时不解码像素。JP2 支持灰度、RGB、sYCC、CMYK 和末通道透明度，复用 ICC 转换及预乘缩略图流程。无色彩信息的裸码流按灰度、灰度加 Alpha、RGB 或 RGBA 解释。此接口输出显示像素，不提供 PDF 原始分量。

- [图片](Sources/GraphicsCore/Image/ImageResource.swift) 接受已解码字节。[资源表](Sources/GraphicsCore/Resource/ResourceTable.swift) 对每个 ImageID 只计费一次，计入行填充和 ICC。相同键的不同修订可同时持有。查不到指定修订时区分跨域、过期和缺失。
- [共享高斯核](Sources/GraphicsCore/Image/GaussianKernel.swift) 作为 Rendering SPI 提供设备像素下的直接卷积权重和有采样上限的宽核计划。系统和 Metal 渲染器各自负责前缀和计算、表面保留及资源计费。
- [字体](Sources/GraphicsCore/Font/Font.swift) 校验请求、度量和字形位图，单个字形上限为 64 MiB。[文本绘制对象](Sources/GraphicsCore/Text/GlyphRun.swift) 持有实际字体租约。
- [文本索引](Sources/GraphicsCore/TextMapping/TextIndexMap.swift) 每段一次建立标量和字素边界表，按二分查找转换偏移。[字形映射](Sources/GraphicsCore/TextMapping/TextMapping.swift) 支持视觉顺序、跨 run 的来源和空锚点。[投影](Sources/GraphicsCore/TextMapping/TextProjection.swift) 在两份文本之间转换选区和光标。实际行命中由布局器实现 [TextGeometry](Sources/GraphicsCore/TextGeometry/TextGeometry.swift)。
- [GraphicsCoreCG](Sources/GraphicsCoreCG/GraphicsCG.swift) 单独发布。闭合后可从子路径起点继续画线。连续 move 或连续 close 不能无损往返，转换时报告 unsupported。颜色先转扩展 sRGB 再检查通道范围。

## 文字处理链

先按原文和修订建立索引映射，按字素边界选择回退字体，再按方向、脚本及字体实例塑形。字形簇可覆盖多个字素，一个字素也可能产生多个字形。平台范围只在桥内转换。保存逻辑顺序、视觉顺序和原文覆盖关系，调用方才能从视觉命中回到正确的原文边界。轮廓缓存按实际字体实例与字形区分，颜色字形不能当成空白轮廓。

例如一段含连字、组合重音和阿拉伯文的文本，选区先检验文本域和单位，再扩展到可选边界。视觉矩形可以不连续。重绘只读字形和映射，不能通过排序字形编号来还原原文。

[GraphicsCoreCT](Sources/GraphicsCoreCT/CoreTextFonts.swift) 单独发布。宿主每个文档调用一次 CoreTextFonts.makeRegistry()，按任务创建提取器，关闭文档时停止派发新任务并释放注册表。

- [注册与选择](Sources/GraphicsCoreCT/Registry.swift) 从数据描述符加载书内字体，不做进程级注册。按家族顺序查找，每个家族优先书内面，按样式、宽度、字重选取候选，其余家族加入 Core Text 的级联列表。显式轴按首选面的轴范围校验。实际 CTFont 和字体数据保留在本会话内。
- [塑形和提取](Sources/GraphicsCoreCT/Extractor.swift) 对独立片段建立 CTLine，已有行直接读取。match 只读实际字体、字形和逻辑范围，按完整字素合并相邻同面片段。跨面的字素取首个逻辑标量的面作为候选，最终绘制以各 run 的真实面为准。脚本由 Core Text 依据内容判断，未指定语言时使用脚本生成语言提示。隐藏控制字符的 0xFFFF 占位保留逻辑边界，不发布绘制字形。缺字和 LastResort 报 missingGlyph。
- `FontProvider.freeze(_:)` 返回只读的 `FontResources`。排版和渲染通过稳定的 `FontID` 查询字体度量、字形轮廓与位图。[Core Text 实现](Sources/GraphicsCoreCT/FrozenFonts.swift) 仅保留所选字体。每面最多缓存 4096 个路径和 65536 个路径元素，超过后继续按需提取。位图按需生成，单边及每 em 像素数上限 16384，单图上限 64 MiB。单色返回 alpha8，彩色返回预乘 sRGBA8。
- Core Text 和 HarfBuzz 从实际字体面读取 `BASE` 1.0 或 1.1，共用越界检查和有符号设计单位解析，并在字体租约内保留解析结果。按横轴或竖轴查找脚本记录，缺少对应脚本时查找 `DFLT`，缺表、缺轴或无效记录时由排版端合成基线。BaseCoord 1、2、3 读取名义坐标，轮廓提示、Device 和 VariationIndex 的修正量暂不应用。度量经包间 SPI 共享，`FontFace` 的公开初始化接口保持原样。[共享解析器](Sources/GraphicsCore/Font/OpenTypeBaselines.swift) · [OpenType BASE](https://learn.microsoft.com/en-us/typography/opentype/spec/base)

## 冻结接口

```swift
// Module: GraphicsCore
import Foundation

public struct RGBColor: Hashable, Sendable {
    public enum Space: Sendable {
        case sRGB, extendedSRGB, linearSRGB, displayP3, linearP3
    }
    public let space: Space
    public let channels: SIMD4<Double>
    public var alpha: Double { channels.w }
    public init?(_ channels: SIMD4<Double>, in space: Space) { fatalError() }
    public init(red: Double, green: Double, blue: Double, alpha: Double) { fatalError() }
    public init(gray: Double, alpha: Double) { fatalError() }
    public func withAlpha(_ opacity: Double) -> Self? { fatalError() }
    public func converted(to target: Space) -> Self? { fatalError() }
    public func boundedSRGBA() throws -> SRGBA { fatalError() }
}

public final class RasterPixels: Sendable {
    public let width, height, bytesPerRow: Int
    public let space: RGBColor.Space
    public let bytes: Data
    public let isMask: Bool
    public init?(width: Int, height: Int, bytesPerRow: Int, space: RGBColor.Space = .sRGB,
                 bytes: Data, isMask: Bool = false) { fatalError() }
}
public struct ImageInput: Sendable {
    public let size: Size2D
    public let pixels: RasterPixels?
    public let frameCount: Int
    public let durationMilliseconds: Int
    public let animationPlays: Int?
    public init(size: Size2D, pixels: RasterPixels?, frameCount: Int = 1,
                durationMilliseconds: Int = 0, animationPlays: Int? = nil) { fatalError() }
}
public enum ImageDecoder {
    public static func decode(_ bytes: Data, mimeType: String? = nil, maxSize: Int? = nil,
                              frameIndex: Int = 0) -> ImageInput? { fatalError() }
}
public final class ImageAnimationDecoder: @unchecked Sendable {
    public init?(_ data: Data, maxSize: Int) { fatalError() }
    public func next() -> ImageInput? { fatalError() }
}

public struct Point2D: Sendable, Hashable {
    public let x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct Size2D: Sendable, Hashable {
    public let width, height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}
public struct Rect2D: Sendable, Hashable {
    public let origin: Point2D
    public let size: Size2D
    public init(origin: Point2D, size: Size2D) { self.origin = origin; self.size = size }
}
public struct Affine2D: Sendable, Hashable {
    public let a, b, c, d, tx, ty: Double
    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}
public enum PathElement2D: Sendable, Hashable {
    case move(Point2D), line(Point2D), quad(Point2D, Point2D)
    case cubic(Point2D, Point2D, Point2D), close
}

public enum GraphicsValueError: Error { case nonFinite, outOfRange, singular }
public struct SRGBA: Hashable, Sendable {
    public let components: SIMD4<Double>
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) throws { fatalError() }
    public func interpolated(to other: SRGBA, fraction: Double) throws -> SRGBA { fatalError() }
}
public enum Geometry64 {
    public static func compose(_ outer: Affine2D, _ inner: Affine2D)
        throws -> Affine2D { fatalError() }
    public static func inverse(_ transform: Affine2D) throws -> Affine2D { fatalError() }
    public static func fittedRadii(in size: Size2D, topLeft: Size2D, topRight: Size2D,
        bottomRight: Size2D, bottomLeft: Size2D) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) { fatalError() }
}
```

- SRGBA 表示编码后的 sRGB 直通道，分量及插值参数范围为 0…1。非有限值和越界分别报错。CSS 在调用前按属性规则裁切。插值先预乘，插值后解除预乘，零透明度输出透明黑。透明红到不透明蓝的中点为 (0,0,1,0.5)。线性光、广色域或感知色空间插值保留原空间与算法，禁止先压到 sRGB 再插值。后端按目标格式做最终量化与预乘。
- 点按 x′ = ax + cy + tx、y′ = bx + dy + ty 映射。曲线控制点在前、终点在后，路径保持 Double 精度至后端局部化。列向量 compose(A,B) 先 B 后 A。检查输入和结果有限性，求逆遇奇异矩阵抛 singular。布局的零尺寸可表示，负尺寸或负半径报 outOfRange。
- 圆角按左上、右上、右下、左下传入。统一系数取 1 和四条边长除以各自相邻半径分量之和的最小值，忽略零分母。百分比和逻辑边方向由上层先解算。100×60 的盒子四角均为 (80,20) 时得到 (50,12.5)。
- 本层不解释 currentColor、CSS 单位、viewBox、路径语法或像素倍率。格式特有的色标补全与重复周期、段落排版、布尔路径、GPU 缓冲布局留在调用方。新增共享算法需有两个相同语义的调用点及独立测试。

### Paint · 路径与文字共用的绘制值

Paint 与 Font、Text 并列。几何和定位结果可独立复用，绘制命令组合形状、填充与描边。`Brush.gradient` 只携带一个不可变的 `GraphicsCore.Gradient`。`Gradient.Geometry` 描述几何，色标、插值空间、延展模式与用户空间变换随渐变一起传递。构造 Paint 时对填充和描边执行相同校验。

```swift
// Module: GraphicsCore
public enum FillRule: Sendable { case nonZero, evenOdd }
public enum LineCap: Sendable { case butt, round, square }
public enum LineJoin: Sendable { case miter, round, bevel }
public struct StrokeStyle: Sendable {
    public let width, miterLimit, phase: Double
    public let join: LineJoin
    public let startCap, endCap: LineCap
    public let dash: [Double]
    public init(width: Double, join: LineJoin = .miter, startCap: LineCap = .butt,
        endCap: LineCap = .butt, miterLimit: Double = 4, dash: [Double] = [],
        phase: Double = 0) throws { fatalError() }
}
public enum SpreadMode: Sendable { case pad, repeatPattern, reflect }
public struct ColorStop: Sendable {
    public let offset: Double
    public let color: ColorValue
    public init(offset: Double, color: ColorValue) throws { fatalError() }
}
public struct Gradient: Sendable {
    public enum Geometry: Sendable {
        case linear(start: Point2D, end: Point2D)
        case radial(center: Point2D, radius: Double, focus: Point2D, focalRadius: Double)
        case sweep(center: Point2D, startRadians: Double, endRadians: Double)
    }

    public let geometry: Geometry
    public let stops: [ColorStop]
    public let interpolation: ColorSpace
    public let spread: SpreadMode
    public let toUser: Affine2D

    public init(geometry: Geometry, stops: [ColorStop], interpolation: ColorSpace,
                spread: SpreadMode, toUser: Affine2D) { fatalError() }
}
public enum Brush: Sendable {
    case solid(SRGBA)
    case color(ColorValue), image(ImageID, toUser: Affine2D), pattern(Pattern)
    case gradient(Gradient)
}
public struct Paint: Sendable {
    public let fill: Brush?
    public let rule: FillRule
    public let stroke: Brush?
    public let style: StrokeStyle?
    public init(fill: Brush?, rule: FillRule = .nonZero, stroke: Brush? = nil,
        style: StrokeStyle? = nil) throws { fatalError() }
}
```

- Paint 校验至少有一种绘制，stroke 与 style 同时存在或同时缺省。默认先填充后描边，其他顺序由上层拆成有序操作。无绘制的节点仍可参与布局和命中。宽度为正的用户单位，零宽由上层省略，斜接限制至少 1。虚线段非负、非空时总长为正，奇数段重复一遍，phase 按周期取正余数。所有值及派生量必须有限。
- 色标至少两个，位置在 0…1 内非递减，等位置保留输入次序形成硬边。按指定空间预乘插值。线性端点不同，径向外半径为正、焦半径非负，扫角跨度非零。画刷到用户空间变换须可逆。CSS 与 SVG 各自处理继承、百分比、退化值、重复周期和对象包围盒。未支持的插值空间须明确报错。
- Paint 仅引用共享 ImageID，不拥有纹理或图集。画刷变化仅使绘制缓存失效，描边变化还需更新墨迹边界、空间索引和命中区域。若宿主布局依赖这些边界，按依赖重新布局。逐项验证透明硬边、不同端点、斜接、负相位和文本描边，后端不能等价表达时必须报告。

### Font 与 Text · GraphicsCore 的两个分区

Font 负责文档内的字体身份、匹配请求、度量和字体资源。Text 负责已定位字形及其来源。两个分区与几何同属纯 Swift Target，不引入 UUID、Data、CTFont、CSS 类型或后端画刷。下列声明与几何和资源声明一起组成该 Target 的接口。

```swift
// Module: GraphicsCore
public enum FontError: Error {
    case invalidResource, wrongScope, missingGlyph, invalidRun, unsupported, limitExceeded
}
public struct FontID: Hashable, Sendable {
    public let scope: SIMD2<UInt64>
    public let instance: SIMD2<UInt64>
    public init(scope: SIMD2<UInt64>, instance: SIMD2<UInt64>) {
        self.scope = scope; self.instance = instance
    }
}
public struct FontDescriptor: Sendable {
    public let families: [String]
    public let face: String?
    public let weight, width: Double
    public let variations: [String: Double]
    public init(families: [String], face: String? = nil, weight: Double = 400,
        width: Double = 1, variations: [String: Double] = [:]) throws { fatalError() }
}
public struct FontMetrics: Sendable {
    public let unitsPerEm: Int
    public let ascent, descent, leading: Double
    public let capHeight, xHeight: Double?
    public init(unitsPerEm: Int, ascent: Double, descent: Double, leading: Double,
        capHeight: Double?, xHeight: Double?) throws { fatalError() }
}
public struct FontFace: Sendable {
    public let id: FontID
    public let metrics: FontMetrics
    public init(id: FontID, metrics: FontMetrics) { self.id = id; self.metrics = metrics }
}
public enum GlyphImageFormat: Sendable { case alpha8, premultipliedSRGBA8 }
public struct GlyphImage: Sendable {
    public let format: GlyphImageFormat
    public let width, height: Int
    public let bytes: [UInt8]
    public let emBounds: Rect2D
    public init(format: GlyphImageFormat, width: Int, height: Int,
        bytes: [UInt8], emBounds: Rect2D) throws { fatalError() }
}
public protocol FontResources: Sendable {
    var fonts: Set<FontID> { get }
    func face(_ id: FontID) throws -> FontFace
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]?
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage
}
public protocol FontProvider: FontFallback {
    var scope: SIMD2<UInt64> { get }
    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID
    func resolve(_ request: FontRequest) throws -> FontFace
    func freeze(_ ids: Set<FontID>) throws -> any FontResources
}
public struct GlyphID: Hashable, Sendable {
    public let value: UInt32
    public init(_ value: UInt32) { self.value = value }
}
public enum WritingOrientation: Sendable { case horizontal, verticalRightToLeft, verticalLeftToRight }
public enum TextIndexUnit: Hashable, Sendable { case utf8, utf16, unicodeScalar }
public enum TextIndexError: Error {
    case wrongSource, outOfBounds, splitScalar, splitGrapheme, invalidMapping, unavailable
}
public enum TextAffinity: Sendable { case upstream, downstream }
public struct TextRange: Hashable, Sendable {
    public let source: TextIndexMap
    public let unit: TextIndexUnit
    public let bounds: Range<Int>
    fileprivate init(source: TextIndexMap, unit: TextIndexUnit, bounds: Range<Int>) { fatalError() }
}
public final class TextIndexMap: Hashable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public static func == (lhs: TextIndexMap, rhs: TextIndexMap) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    public func range(_ bounds: Range<Int>, in unit: TextIndexUnit) throws -> TextRange { fatalError() }
    public func convert(_ range: TextRange, to unit: TextIndexUnit) throws -> TextRange { fatalError() }
    public func graphemes(overlapping range: TextRange) throws -> [TextRange] { fatalError() }
    public func caret(at point: TextRange, affinity: TextAffinity) throws -> TextRange { fatalError() }
}
public struct GlyphCluster: Sendable {
    public let source: TextRange
    public let runIndex: Int
    public let glyphRange: Range<Int>
    public init(source: TextRange, runIndex: Int, glyphRange: Range<Int>) { fatalError() }
}
public struct TextCaret: Sendable {
    public let point: TextRange
    public let affinity: TextAffinity
    public let position: Point2D
    public init(point: TextRange, affinity: TextAffinity, position: Point2D) { fatalError() }
}
public struct TextMapping: Sendable {
    public let runs: [GlyphRun]
    public let coverage: TextRange
    public let clusters: [GlyphCluster]
    public let carets: [TextCaret]
    public init(runs: [GlyphRun], coverage: TextRange, clusters: [GlyphCluster], carets: [TextCaret]) throws { fatalError() }
    public func clusters(overlapping range: TextRange) throws -> [GlyphCluster] { fatalError() }
    public func sources(runIndex: Int, glyphIndex: Int) throws -> [TextRange] { fatalError() }
}
public struct PositionedGlyph: Sendable {
    public let id: GlyphID
    public let position, advance: Point2D
    public let transform: Affine2D?
    public init(id: GlyphID, position: Point2D, advance: Point2D,
        transform: Affine2D? = nil) { fatalError() }
}
public struct GlyphRun: Sendable {
    public let font: FontID
    public let fontSize: Double
    public let glyphs: [PositionedGlyph]
    public let orientation: WritingOrientation
    public let runToUser: Affine2D
    public init(font: FontID, fontSize: Double, glyphs: [PositionedGlyph],
        orientation: WritingOrientation, runToUser: Affine2D) throws { fatalError() }
}
public struct TextBlob: Sendable {
    public let runs: [GlyphRun]
    public let fonts: any FontResources
    public let mapping: TextMapping?
    public init(mapping: TextMapping, fonts: any FontResources) throws { fatalError() }
    public init(drawingOnly runs: [GlyphRun], fonts: any FontResources) throws { fatalError() }
}
```

#### 身份、坐标与所有权

1. 每个文档会话分配独立 128 位 scope。实例键包括实际字体数据修订（系统字体用可验证的系统版本与面身份）、面索引、有效轴、光学尺寸、合成样式和影响轮廓的字体矩阵。同一作用域内按完整键去重，instance 为不复用的 128 位令牌。相同请求可能因字符回退生成多个实际面。禁止只凭家族名、URL 或令牌重建字体。外部构造的 ID 仍须查注册表，跨域报 wrongScope，未知实例报 invalidResource。不得将 ID 持久化为书签或跨启动缓存键。
2. 匹配按有序家族、具体面和可用特征进行。weight 为 1…1000，width 为正比例，FontStyle.oblique 使用倾角度数，轴标签为四字节 OpenType 标记。缺失面、非法索引、未知显式轴与非有限值均拒绝。字号为正的用户单位，参与光学尺寸选择。度量除正整数 unitsPerEm 外均按 em，升部与降部取非负距离。书内字体仅在本会话可见。
3. 每个 run 对应一个实际字体实例。按视觉顺序保存字形，字形号仅在对应面内有效。PositionedGlyph 只保存绘制几何，来源、字素与插入点通过 TextBlob 的独立映射关联。
4. 轮廓以基线为原点、1 em、Y 向下。先按字号缩放，再做可选字形变换、position 平移、runToUser 和宿主变换。position 与 advance 已是 run 用户单位，后者不再累加到位置。orientation 不触发二次旋转。构造时校验数值、变换和区间。路径空数组表示合法无墨迹，nil 表示需位图，缺字报 missingGlyph。彩色字形必须保留颜色。位图按行紧排，检查尺寸乘法溢出、字节数和预算，按 emBounds 定位。
5. 布局完成后按实际引用集合一次 freeze。TextBlob 校验所有 run 引用均存在且属于同一作用域。TextBlob 强持有不可变字体数据或等价的原生面租约，允许线程安全的惰性轮廓与位图缓存。关闭文档拒绝新任务，已发布的 TextBlob 可继续重放，最后一份在途引用释放后回收。取消、缺失或超限不发布半成品。字体修订变化使匹配、排版和绘制失效，纯缩放只更新设备资源。

#### 文本索引、字素簇与字形簇

**命名**　客户端同时导入存在同名类型的平台模块时，使用 GraphicsCore.TextRange、GraphicsCore.GlyphID、GraphicsCore.ImageResource 全名。

**坐标域**　TextIndexMap 绑定一份不可变、已解码的逻辑字符串。UTF-8 按字节、UTF-16 按码元、unicodeScalar 按 Unicode 标量计数，均以该字符串开头为零。宿主为每份新修订或不同起点创建新映射，同一段的行与样式片段共用它。相同内容、规范等价的字符串和子串都不能凭值相等互换映射。TextRange 强持有映射，结构相等要求同源、同单位和同边界。跨单位比较先显式转换。对象身份仅限进程内，持久化交给宿主。

**精确转换**　range 和 convert 校验两个端点，长度末端及空串的 0 均合法。负值、越界或偏移加法溢出报 outOfBounds，跨源报 wrongSource，UTF-8 多字节内部及 UTF-16 代理对中间报 splitScalar。端点可以在组合序列内。换算只使用同一标量序列的累计偏移，不做正规化、截断或字素吸附。不得用只能在 Character 边界切片的操作实现任意标量位置转换。原始文件字节、替换字符、实体解码和折叠空白的对应由格式层另存。优先按段共享边界索引，避免每个字形从头扫描；内存预算和释放跟随 TextBlob。

**字素簇**　以完整逻辑上下文中的 Swift Character（扩展字素簇）划分用户可选单元，跨样式、字体或节点边界不得重新分段。graphemes 返回与非空查询相交的完整字素范围，保持逻辑序和查询单位，空查询返回空数组。非空拖选取首末字素的外边界。caret 只接受空范围，合法边界原样返回，簇内标量边界按 upstream 向逻辑起点、downstream 向终点移动。无效码元不能借此修补。写入 TextCaret 的点必须已是空的字素边界，否则报 invalidMapping 或 splitGrapheme。分段规则版本变化后重建派生索引。

**字形簇**　TextMapping 是唯一的来源映射。coverage 标识该片段在输入中的逻辑范围及输出单位。所有记录必须同源同单位并落在 coverage 内。GlyphCluster 的 runIndex 指向当前 TextBlob 的 runs，glyphRange 是该 run 内非空的局部字形半开区间。允许多个记录共享源区间或字形区间，跨字体或不连续片段分别记录。连字、重排和组合标记均无需强制一一对应。合成断字符用逻辑锚点处的空源范围，隐藏文字可无字形，附件由宿主定位。仅有绘制数据时 mapping 为 nil，不能提供准确命中。重排、拆分或合并 run 必须同步重建索引，禁止沿用旧下标。

**查询与校验**　TextMapping 持有构造时校验过的不可变 runs，逐项核对 run 和字形上下界、坐标及来源。带映射的 TextBlob 只从 mapping.runs 取得绘制序列并校验字体租约，防止将映射误配给字形数相同但顺序不同的另一组 runs。drawingOnly 入口只校验绘制数据与字体租约，mapping 固定为 nil。clusters 查询先精确换算到 coverage 单位，返回与非空逻辑选区相交的全部记录，按 run 和字形绘制次序排列，空锚点不参与重叠。sources 反查返回去重后的逻辑有序区间，保留不连续段和合成锚点。越出片段或 run 报 outOfBounds。选区使用逻辑顺序，插入点以最终用户坐标保存，双向边界允许同一索引按亲和性对应两个位置。命中取实际可用插入点，缺少连字内部位置时使用已知边界或报告 unavailable，禁止按字形宽度均分。仅有字形范围不能推导精确插入点。

| 验收输入 | 必须成立 |
| --- | --- |
| 空串、甲🙂乙 | 空串仅允许 0。🙂 对应 UTF-8 3..<7、UTF-16 1..<3、标量 1..<2。UTF-16 偏移 2 和 UTF-8 偏移 4 均拒绝 |
| e + U+0301、预组 é | 前者标量偏移 1 可精确转换，光标按亲和性落在标量 0 或 2。后者是独立域 |
| 𠀀、👨‍👩‍👧‍👦、🇨🇳、跨样式组合符 | 各为一个字素，家庭序列为 25 字节、11 个 UTF-16 单元、7 个标量。选择不切开序列 |
| ffi 连字、阿拉伯文与数字混排、字体回退 | 用合成映射验证三字素共一字形、一字素跨 run、逆序、双位置和空锚点，不假定某字体必然产生连字 |
| 同文不同修订、非零起点、长段落 | 拒绝错源和溢出。每个标量边界在三种单位间往返相同，比较按段建表和重复查询的时间及峰值内存 |

### 资源、路径和色彩

```swift
// Module: GraphicsCore
public enum ColorSpace: Hashable, Sendable {
    case sRGB, linearSRGB, displayP3, icc(profile: [UInt8])
}
public struct ColorValue: Hashable, Sendable {
    public let space: ColorSpace
    public let channels: SIMD4<Double>
    public init(_ channels: SIMD4<Double>, in space: ColorSpace) throws { fatalError() }
}
public enum PixelFormat: Sendable { case alpha8, rgba8, premultipliedRGBA8, premultipliedRGBA16Float }
public enum ImageOrientation: Sendable { case up, down, left, right, upMirrored, downMirrored, leftMirrored, rightMirrored }
public struct ImageID: Hashable, Sendable {
    public let scope: SIMD2<UInt64>
    public let key: String
    public let revision: UInt64
    public init(scope: SIMD2<UInt64>, key: String, revision: UInt64) throws { fatalError() }
}
public struct ImageResource: Sendable {
    public let id: ImageID
    public let width, height, rowBytes: Int
    public let format: PixelFormat
    public let space: ColorSpace
    public let orientation: ImageOrientation
    public let bytes: [UInt8]
    public init(id: ImageID, width: Int, height: Int, rowBytes: Int, format: PixelFormat,
        space: ColorSpace, orientation: ImageOrientation, bytes: [UInt8]) throws { fatalError() }
}
public struct Pattern: Sendable {
    public let tile: ImageID
    public let step: Size2D
    public let toUser: Affine2D
    public init(tile: ImageID, step: Size2D, toUser: Affine2D) throws { fatalError() }
}
public enum ResourceError: Error { case missing, wrongScope, stale, invalid, limitExceeded, unsupported }
public struct ResourceTable: Sendable {
    public let scope: SIMD2<UInt64>
    public let images: [ImageID: ImageResource]
    public let fonts: (any FontResources)?
    public let imageBytes: Int
    public init(scope: SIMD2<UInt64>, images: [ImageResource], fonts: (any FontResources)?,
        maxImageBytes: Int) throws { fatalError() }
    public func image(_ id: ImageID) throws -> ImageResource { fatalError() }
}
public struct PathMeasure: Sendable {
    public let bounds: Rect2D
    public let length: Double
    public init(_ path: [PathElement2D], tolerance: Double) throws { fatalError() }
    public func sample(distance: Double) throws -> (point: Point2D, tangent: Point2D) { fatalError() }
    public func contains(_ point: Point2D, rule: FillRule) -> Bool { fatalError() }
    public func strokeBounds(_ style: StrokeStyle) throws -> Rect2D { fatalError() }
}
```

- ColorValue 使用直通道 RGBA。只接受 RGB ICC 配置，验证类型、尺寸、预算和可转换性。扩展 RGB 允许有限超域值，alpha 属于 0…1。后端在指定插值空间预乘、插值、解预乘，再转换到输出色域；零透明度输出透明黑。最终写像素时才裁切至目标范围。禁止把无法解析的配置当成 sRGB。
- 解码器负责图片方向到用户空间的一次映射。行从上到下，RGBA16Float 用小端半精度。宽高为正，最小行宽按每像素 1、4、4、8 字节计算，字节数必须等于行跨度乘高度。所有乘加先查溢出。Pattern 按正步长平铺图片，原点为局部零点。矢量图案留在 SVG 子场景至目标倍率已知。
- 注册表按文档分配 scope。相同 ID 必须具有相同不可变内容和元数据，冲突即失败。修订改变产生新 ID，缓存键还包括解码参数、目标色域和倍率。资源表对重复 ID 只计费一次，图片预算含行填充和配置数据。资源表与 TextBlob 共享字体租约，所有引用的实际 FontID 都须在资源集合内。封存前校验传递依赖。缓存按最近使用次序淘汰未在途条目，关闭禁止新任务，已有租约保持到最后一次 GPU 完成。拒绝隐式重新打开书包。
- 路径长度按子路径求和，忽略移动，包含显式闭合边。bounds 包含曲线极值，描边边界保守覆盖端点和斜接。正误差按用户单位控制自适应细分，达到深度或工作预算时失败。采样范围为 0…length，返回单位切向量，接缝取后段、终点取前段，零长无切向时失败。填充命中隐式闭合，边界计入。

### 字体请求与交互几何

```swift
// Module: GraphicsCore
public struct FontFeatures: Sendable {
    public let values: [String: Int]
    public init(_ values: [String: Int]) throws { fatalError() }
}
public enum FontStyle: Sendable { case normal, italic, oblique(degrees: Double) }
public struct FontRequest: Sendable {
    public let descriptor: FontDescriptor
    public let size: Double
    public let style: FontStyle
    public let language, script: String?
    public let features: FontFeatures
    public let orientation: WritingOrientation
    public init(descriptor: FontDescriptor, size: Double, style: FontStyle, language: String?,
        script: String?, features: FontFeatures, orientation: WritingOrientation) throws { fatalError() }
}
public struct FontMatch: Sendable {
    public let range: TextRange
    public let face: FontFace
    public init(range: TextRange, face: FontFace) { self.range = range; self.face = face }
}
public protocol FontFallback: Sendable {
    func match(_ input: TextRange, request: FontRequest) throws -> [FontMatch]
}
public struct ProjectionSegment: Sendable {
    public let source, target: TextRange
    public init(source: TextRange, target: TextRange) throws { fatalError() }
}
public struct TextProjection: Sendable {
    public let segments: [ProjectionSegment]
    public init(_ segments: [ProjectionSegment]) throws { fatalError() }
    public func forward(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] { fatalError() }
    public func reverse(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] { fatalError() }
}
public struct TextHit: Sendable {
    public let caret: TextCaret
    public let sources: [TextRange]
    public let inside: Bool
    public init(caret: TextCaret, sources: [TextRange], inside: Bool) throws { fatalError() }
}
public struct TextSelectionGeometry: Sendable {
    public let range: TextRange
    public let contours: [[Point2D]]
    public init(range: TextRange, contours: [[Point2D]]) throws { fatalError() }
}
public protocol TextGeometry: Sendable {
    var mapping: TextMapping { get }
    func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit?
    func carets(at point: TextRange) throws -> [TextCaret]
    func selection(_ range: TextRange) throws -> [TextSelectionGeometry]
}
```

- 匹配请求包含有序家族、字重、宽度、样式、轴、正字号、语言、脚本、书写方向和四字节 OpenType 特性。按书内候选再系统回退，结合实际文本覆盖与塑形结果判断，保留变体选择符及 ZWJ。match 返回同域逻辑有序的完整覆盖，不擅自分割组合序列，无法覆盖报 missingGlyph。返回候选不替代最终实际字体。请求全部字段、文本修订与字体集合版本参与缓存。
- TextProjection 表示两份解码文本间的有序关系，所有源属于一个域，所有目标属于另一个域，各侧统一单位。每段是不可再分的对应关系，精确可分处须切段。允许一对多、多对一、重排和单侧空锚点。禁止两侧皆空。查询转换到对应单位，非空取全部重叠段并按输出逻辑序去重，保留不连续结果。空点按亲和性取对应侧邻段，内部不可分位置向上游取起点、下游取终点。无映射返回空数组。往返要求覆盖原范围，不要求有损变换一一可逆。跨章节用多份投影。
- TextGeometry 由布局器实现，持有同一 mapping 和实际行几何。命中、插入点与轮廓均为应用 runToUser 后的用户坐标。精确模式在墨迹或排版命中区外返回 nil，最近模式保留 inside=false。双向边界返回两种亲和性，不能凭宽度估计连字插入点。选区按字素边界扩展后与本片段相交，空选区交由 carets。轮廓由至少三个有限顶点隐式闭合，按视觉片段分离，保留旋转与竖排。无法提供几何时报 unavailable。

### GraphicsCoreCT · Core Text 适配

独立同名产品和 Target，直接依赖 GraphicsCore、GraphicsCoreCG、CoreText 和 CoreGraphics。注册表按文档共享，提取器在布局任务内使用。公开的 CT 类型仅出现在平台模块。以下接口用同一注册表支持新文本塑形和已有行提取。

```swift
// Module: GraphicsCoreCT
import CoreText
import GraphicsCore

public protocol CoreTextFontRegistry: FontProvider {
    func identify(_ actualFont: CTFont) throws -> FontID
    func makeExtractor() -> any CoreTextGlyphExtractor
}
public protocol CoreTextGlyphExtractor {
    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
        unit: TextIndexUnit) throws -> TextBlob
    func shape(_ input: TextRange, request: FontRequest) throws -> TextBlob
}
public enum CoreTextFonts {
    public static func makeRegistry() -> any CoreTextFontRegistry { fatalError() }
}
```

- shape 处理独立的单一样式文本片段，返回基线原点处的 runs。使用书内匹配及系统回退，按实际 CTRun 字体切分。复杂段落、显式双向控制、富文本、断行和分页由宿主先排好再 extract。shape 用 input.source 和 input.unit，在独立片段中塑形后先加回片段的 UTF-16 起点，再转换到请求单位。extract 要求 source 精确对应 CTLine 所在的完整属性字符串，行范围已含原始偏移，禁止重复加行首。调用方保证输入来源，桥接检查范围和溢出。两者均返回带映射的 TextBlob。已有 CTFrame 由宿主逐行传入，行原点只计入 lineToUser 一次。提取不再次匹配或塑形。
- 原生 UTF-16 索引只在 CT 适配器内解释。先检查 CFRange、无效索引及代理对边界，再按行覆盖范围、逻辑簇边界和实际字形顺序建立映射。禁止将视觉相邻索引相减作为簇长度。缺少可信映射时报告 TextIndexError.unavailable，不能伪造来源。
- identify 在原生对象所属任务内同步读取字体，结果和 freeze 使用同一注册表。CTLine、CTRun、CTFrame、CTFont 不随共享值传出，提取器不要求 Sendable。平台实现负责同步原生访问、提取轮廓与彩色位图，路径转换复用 GraphicsCoreCG。系统后端可通过同一平台实现访问已封存的实际面，无法原生还原时使用 FontResources 提供的轮廓或位图，禁止按名称重匹配。
- 文字模型不持有段落样式、SVG 锚点、画刷、字形图集或 GPU 资源。无 Apple 依赖的客户端可以自行实现 FontProvider 和 FontResources，直接提交已定位文字。

[描边连接几何](Sources/GraphicsCore/Geometry/StrokeJoin.swift) 通过 Rendering SPI 共享端点切向、
带符号曲率和单位半径下的连接轮廓。圆弧连接、裁切尖角和补绘端帽输出相对连接点的
`PathElement2D` 序列。GraphicsCoreCG 将轮廓加入原生描边路径，SVG 直接在裁剪参考系
计算圆弧连接的路径边界。两处使用同一套外缘交点、限值裁切和圆弧三次曲线分段规则。

### GraphicsCoreCG · 平台边界

```swift
// Module: GraphicsCoreCG
import CoreGraphics
import GraphicsCore

public enum GraphicsCG {
    public static func point(_ value: CGPoint) throws -> Point2D { fatalError() }
    public static func point(_ value: Point2D) throws -> CGPoint { fatalError() }
    public static func size(_ value: CGSize) throws -> Size2D { fatalError() }
    public static func size(_ value: Size2D) throws -> CGSize { fatalError() }
    public static func rect(_ value: CGRect) throws -> Rect2D { fatalError() }
    public static func rect(_ value: Rect2D) throws -> CGRect { fatalError() }
    public static func transform(_ value: CGAffineTransform) throws -> Affine2D { fatalError() }
    public static func transform(_ value: Affine2D) throws -> CGAffineTransform { fatalError() }
    public static func path(_ value: CGPath) throws -> [PathElement2D] { fatalError() }
    public static func path(_ value: [PathElement2D]) throws -> CGPath { fatalError() }
    public static func color(_ value: CGColor) throws -> SRGBA { fatalError() }
    public static func color(_ value: SRGBA) throws -> CGColor { fatalError() }
}
```

- 所有通用转换在此实现。拒绝非有限数、负尺寸、null 和 infinite 矩形。逐段复制不可变路径，保留闭合和子路径顺序。颜色按显式 sRGB 空间转换，无法转换或超出目标范围时报错。坐标翻转、单位和缩放由宿主提供，桥接保持数值。
- CSS 和 SVG 核心不得导入 CoreGraphics 或 GraphicsCoreCG，也不能通过 Foundation 在公开声明中泄漏 CG 类型。独立构建纯 Swift 目标并检查导出接口。禁止通过重新导出 CoreGraphics 或将 CGPoint 换个名字隐藏依赖。
- 共享模型使用 Rect2D、Affine2D 和 Point2D。系统绘制、Core Text 字形提取、图像解码及平台适配层可直接调用平台 API，统一使用本模块转换。绘制策略和 CGContext 生命周期留在后端。平台类型仅在平台模块公开。
- 双端验证点、矩形、仿射、曲线路径往返及透明色、灰度、色域外输入。无损几何逐值比较，颜色按目标通道精度比较。

## 验收条件

在两平台独立编译纯值模块与两套平台模块。核对异源拒绝、字体覆盖、组合字符、RTL、空映射、关闭后重放和资源峰值。色彩和几何使用明确的输入与预期值，真实渲染要求另行验收。详见[统一验证](../GraphicsContracts.md)。

在本包目录运行 `swift test`，再用 `xcodebuild -scheme GraphicsCore-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test` 运行相同测试。模拟器型号可替换。

## 实施进展

几何、颜色、画刷与描边已进入纯值产品。图片、字体、文本映射和 GraphicsCoreCG 完成第二阶段接入。GraphicsCoreCT 已提供注册、回退、塑形和轮廓提取。各消费包的接入范围由各自的实施进展说明。

- [平台测试](Tests/GraphicsCoreCTTests/FontsTests.swift) 包含系统字体及两份自制的最小 TrueType 样本。样本的家族名、面名和字形编号相同，A 是宽度分别为 400 和 800 单位的三角形，每 em 1000 单位，用于检验文档隔离、数据修订、并发注册和快照持有。测试不依赖外部书库。

### Apple 已安装字体验证

macOS 27.3（M4 Max）与 iPadOS 27.3（M5 真机）使用独立测试包，iPad 签名仅申请字体使用权限。Heiti 简繁各两个字重分别按家族与字重、完整名称和 PostScript 名请求。两端各 12 组均匹配预期字面，每组 14 个简繁汉字均有轮廓和 Metal 像素。iPad 重启测试包后复测一致。[回归测试](Tests/GraphicsCoreHBTests/SystemFontsTests.swift) 还注入首次和连续替换，检查重试次数与错误字面拒绝。

两端分别以苹方、手札体、翩翩体、楷体和隶变共 14 个简体字面验证 GB 2312 的 6,763 个汉字。另以四个繁体手写字面逐字检查 GB 18030-2022 含第 1 号修改单的 97,680 个汉字，每个首选字面覆盖 19,904 字，同族简体补齐 9,314 字。计入其他可用字体后，Mac 覆盖 97,680 字，iPad 覆盖 34,366 字。另测扩展 J 区，Mac 覆盖 4,298 字，iPad 缺全部 4,298 字。已匹配字形均有轮廓和可见像素。结果只代表测试设备的字体集合，不代表字形规范符合性认证。

### SVG 竖排字形的缺表回退

GraphicsCoreHB 的 FontTables SPI 提供 `shapeWithVerticalEmFallback`。SVGHBText 可显式请求缺少 vmtx 时的 em 字格，普通 shape、段落排版和断行预测保持原行为。按实际回退字面检查 vmtx，避免将首选字体的度量套到后续字面。仅对单字形且竖向自然推进量 h 为正的簇，将推进改为字号 s，字形纵向偏移增加 (s − h) / 2。原始轮廓、横向偏移和字形簇范围保持不变。

### PNG 的色彩配置、gAMA 与预乘顺序

在首个 IDAT 前收集色彩块，检查长度、CRC 和字段有效性后统一决定转换路径，避免依赖块的先后顺序。灰度、真彩色及索引色（含 tRNS）都先展开为直通 RGBA8，低位深与 16 位输入沿用已有的 8 位展开路径。颜色转换在缩放、预乘之前完成，Alpha 不参与传递函数。

1. 全范围 RGB 的 cICP 原色 1 支持传递函数 13（sRGB）和 8（线性），优先于 iCCP。其他符合结构检查的 cICP 保留原有行为，可使用 iCCP，否则抑制额外的 gAMA 校正。此处未实现 HDR 色调映射。
2. iCCP 在解压上限内由 Little CMS 转到 sRGB，成功后不再套用指数。无法解压或建立变换时继续检查备用描述。显式 sRGB 保持原样。
3. 对有效 gAMA 指数 G，逐通道求 (sample / 255)^(100000 / G)，再经分段 sRGB 编码，舍入到 8 位。彩色 PNG 同时提供有效 cHRM 时按其白点和原色构造 RGB 配置。其余使用每图 256 项查找表。45455 沿用 sRGB 兼容传递函数，保留 cHRM 的原色变换。缺少有效指数时不会单凭 cHRM 推断传递函数。

### 线性 PNG 的滤镜输入

普通 ImageDecoder.decode 继续返回预乘 sRGB8。渲染 SPI 的 isLinearPNG 与 linearPNG 复用同一套 PNG 元数据扫描和 CRC 检查，仅在静态 8 位 RGB 或 RGBA、gAMA 为 100000 且没有有效 sRGB、cICP、iCCP、cHRM 声明时保留原始直通通道。其余图片走已有色彩管理。此处沿用缺少原色声明时的 sRGB 原色假设。读取像素前检查编码长度、图像尺寸和调用方像素上限。输出 ImageResource 使用 rgba8、linearSRGB、正向布局，保留原始 Alpha，不缩放、不预乘。

### 16 位线性 PNG 的显示解码

静态灰度、灰度加 Alpha、RGB 和 RGBA PNG 若有 CRC 有效的 gAMA=100000，且无优先色彩配置或原色声明，显示解码直接读取 16 位通道。对颜色分量除以 65535 后应用 sRGB 传递函数，Alpha 单独归一化。以双精度累加预乘颜色和 Alpha，在输出像素覆盖的源区域平均后才量化为八位。截取高字节会让 255/65535 的线性红色变为零，正确的不透明输出为 13。动画、其他配置和滤镜专用八位直通通道接口沿用原路径。

### 八位线性 PNG 的透明度与缩小采样

静态 gAMA=100000 且未指定 sRGB、iCCP、cICP 或 cHRM 的八位灰度加 Alpha、RGBA 与索引色 PNG，共用十六位解码的预乘与区域平均步骤。八位输入用 256 项双精度表转换直通颜色，Alpha 保持字节尺度。每个输出像素只在累加预乘值并求平均后舍入一次。白色端点取精确的 1，避免 Alpha 为 1 和 32 的两个白点缩为一像素时把 16.5 舍入为 16。灰度 180、Alpha 74 应得到预乘灰度 63，蓝色 6、Alpha 106 应得到 18。动画和位移图原始通道接口不变。

### PDF 双值图像

`ImageDecoder.faxSamples` 和 `ImageDecoder.jbig2Samples` 通过 PDFRendering SPI 输出一位样本。两者直接读取数据流，不依赖 TIFF 容器、ImageIO 或 JavaScript。CCITT 码表取自仓库内 CImageCodec/tiff/t4.h，许可保留在 Fax.swift。JBIG2 由 Swift 解析嵌入段、维护每张图独立的字典并合成位图。算术解码、Huffman 表、模板与区域合成参考并改编自 [Mozilla PDF.js v4.10.38](https://github.com/mozilla/pdf.js/tree/v4.10.38/src/core) 的 arithmetic_decoder.js 和 jbig2.js，见 [Apache 2.0 许可](PDFjs-LICENSE.txt)。测试覆盖合成位流和参考样本。

CCITT 只在 EndOfLine 为真、K 非负且 DamagedRowsBeforeError 仍有余额时重同步。找到下一个真实行尾后，单个坏行复制前一个有效行，首行或连续损坏的后续行填白。无行尾或超出预算时报告解码失败。

传真解码器在允许恢复时搜索下一条 EOL，用前一行替代坏行，首行失败时使用白行。无法定位下一行或超额时抛出错误。纯二维 MMR 不启用此路径。

JBIG2 按段号解析全局和页面资源，支持 T.88 附录 B 的 15 张标准表、自定义表、集合位图、符号聚合与细化、图案字典和灰码半色调。未知长度段按 MMR 或算术终止标记和行数确定边界。当前接口接收 PDF 内嵌顺序段，按 SDCTXRETAINED 保存通用位图与细化位图的概率状态。SDCTXUSED 从最后引用的符号字典取回状态，独立初始化整数、符号编号和算术寄存器。未保留状态或模板不匹配时拒绝解码。测试包括损坏数据、缺失引用和合成样本。附录 H 的三页样本另行拆为全局段和页段后与 jbig2dec 比较。
