/**
 * @file SwiftEBook.swift
 * @brief SwiftEBook 伞形模块的公共文档模型重导出及阅读器过渡性 SPI 类型别名声明。
 *
 * 将核心出版物模型集中暴露在 `SwiftEBook` 命名空间下，保证 EPUB、KF8、MOBI6 等
 * 格式实现与上层调用方共享同一套基础类型身份；同时通过 `@_spi(Reader)` 为既有阅读器
 * 提供底层解析与样式类型的过渡访问入口。
 */

import KindleMOBI
import KindleKF8
import EBookStyles
import PublicationCore
import EPUBCore
import KindleCore

/// @name 公共文档模型类型别名
/// @brief 统一重导出自 `PublicationCore` 的跨格式电子书基础模型，各格式实现共享这些类型身份。
/// @{

/// @brief 电子书读取、解析、定位与渲染过程中的统一错误类型。
public typealias EBookError = PublicationCore.EBookError
/// @brief 电子书容器格式分类（如 OCF、单一 Kindle 或混合 Kindle 容器）。
public typealias EBookContainerKind = PublicationCore.EBookContainerKind
/// @brief 电子书正文呈现分支类型（EPUB、KF8 或 MOBI6）。
public typealias EBookRendition = PublicationCore.EBookRendition
/// @brief 电子书版式模式（流式重排或固定版式）。
public typealias EBookLayoutMode = PublicationCore.EBookLayoutMode
/// @brief 电子书翻页与阅读方向（从左到右、从右到左或自动）。
public typealias EBookDirection = PublicationCore.EBookDirection
/// @brief 书脊（Spine）中单个阅读条目的元数据与版式描述。
public typealias EBookSpineItem = PublicationCore.EBookSpineItem
/// @brief 依赖具体电子书格式的原始定位点（EPUB CFI/片段、KF8 字节偏移或 MOBI6 filepos）。
public typealias EBookSourcePoint = PublicationCore.EBookSourcePoint
/// @brief 文本光标在行尾或边界处的亲和方向（上游或下游）。
public typealias EBookAffinity = PublicationCore.EBookAffinity
/// @brief 页面内的逻辑位置（流式文本偏移或固定版式归一化坐标）。
public typealias EBookLocation = PublicationCore.EBookLocation
/// @brief 书脊条目内的连续 UTF-16 文本范围。
public typealias EBookSpan = PublicationCore.EBookSpan
/// @brief 可持久化、跨设备同步的稳定书籍位置定位器。
public typealias EBookLocator = PublicationCore.EBookLocator
/// @brief 由起止定位器界定的可持久化书籍文本范围。
public typealias EBookRange = PublicationCore.EBookRange
/// @brief 附带前后上下文的摘录引文快照，用于跨版校对与重新定位。
public typealias EBookQuote = PublicationCore.EBookQuote
/// @brief 书内或外部链接跳转目标描述。
public typealias EBookTarget = PublicationCore.EBookTarget
/// @brief 目录或原书页码表中的单条导航项。
public typealias EBookNavigationEntry = PublicationCore.EBookNavigationEntry
/// @brief 出版物的完整导航结构（含目录层级与原书页码列表）。
public typealias PublicationNavigation = PublicationCore.PublicationNavigation
/// @brief 出版物支持的功能能力标记集合。
public typealias PublicationCapability = PublicationCore.PublicationCapability
/// @brief 出版物内部资源的类别（文档、样式表、图像、字体等）。
public typealias ResourceKind = PublicationCore.ResourceKind
/// @brief 出版物内部资源的稳定唯一标识。
public typealias PublicationResourceID = PublicationCore.PublicationResourceID
/// @brief 出版物内部单个资源的元数据与访问描述。
public typealias PublicationResource = PublicationCore.PublicationResource
/// @brief 出版物书目元数据（书名、作者、语言、标识符等）。
public typealias PublicationMetadata = PublicationCore.PublicationMetadata
/// @brief 出版物只读数据源协议，提供元信息、书脊、导航与受控资源读取能力。
public typealias PublicationSource = PublicationCore.PublicationSource

/// @}

/// @name 阅读器过渡性 SPI 类型别名
/// @brief 在高层打开入口完全迁入本包之前，供现有阅读器使用的过渡性 `@_spi(Reader)` 导出。
/// @{

/// @brief EPUB（ZIP/OCF）归档容器读取器。
@_spi(Reader) public typealias Archive = EPUBCore.EPUBArchive
/// @brief 出版物底层容器与资源读取错误类型。
@_spi(Reader) public typealias ArchiveError = PublicationCore.PublicationReadError
/// @brief HTML/XHTML/XML 标记解析辅助类型。
@_spi(Reader) public typealias Markup = PublicationCore.EBookMarkup
/// @brief 电子书语言标识与文字方向/语种判定工具。
@_spi(Reader) public typealias Language = PublicationCore.EBookLanguage
/// @brief 底层源文档定位点辅助类型。
@_spi(Reader) public typealias SourcePoint = PublicationCore.EBookPoint
/// @brief Kindle（PDB/PalmDOC/MOBI/KF8）容器文件解析器。
@_spi(Reader) public typealias KindleContainer = KindleCore.KindleFile
/// @brief Kindle 容器校验与解析失败错误类型。
@_spi(Reader) public typealias KindleFailure = KindleCore.KindleFailure
/// @brief 已解析的电子书章节结构模型（含文本、DOM 元素、公式、注音与样式表引用）。
@_spi(Reader) public typealias ParsedChapter = EBookStyles.EBookChapter
/// @brief 从标记流构建 `ParsedChapter` 的章节构建器。
@_spi(Reader) public typealias EBookChapterBuilder = EBookStyles.EBookChapterBuilder
/// @brief 线程安全的已解析章节缓存容器。
@_spi(Reader) public typealias EBookParsedChapters = EBookStyles.EBookParsedChapters
/// @brief 按书脊条目加载并解析章节的加载器。
@_spi(Reader) public typealias EBookChapterLoader = EBookStyles.EBookChapterLoader
/// @brief 章节级 CSS 规则解析与编译结果。
@_spi(Reader) public typealias EBookCSS = EBookStyles.EBookCSS
/// @brief CSS 长度与比例单位解析及换算工具。
@_spi(Reader) public typealias EBookCSSMeasurement = EBookStyles.EBookCSSMeasurement
/// @brief 章节规范化正文文本及其段落、空白折叠与源码路径映射。
@_spi(Reader) public typealias EBookText = EBookStyles.EBookText
/// @brief 增量组装 `EBookText` 的正文文本构建器。
@_spi(Reader) public typealias EBookTextBuilder = EBookStyles.EBookTextBuilder
/// @brief 章节文本偏移的上下游亲和方向类型。
@_spi(Reader) public typealias TextAffinity = EBookStyles.TextAffinity
/// @brief 书内外部文件或内联图像资源的统一引用标识。
@_spi(Reader) public typealias EBookReference = EBookStyles.EBookReference
/// @brief 内联图像资源引用解析缓存。
@_spi(Reader) public typealias EBookInlineImageCache = EBookStyles.EBookInlineImageCache
/// @brief 解析后的 MathML 数学表达式抽象语法树。
@_spi(Reader) public typealias EBookMathExpression = EBookStyles.EBookMathExpression
/// @brief 嵌入章节正文中的数学公式条目（含原文范围、表达式树与回退图像）。
@_spi(Reader) public typealias EBookFormula = EBookStyles.EBookFormula
/// @brief EPUB Canonical Fragment Identifier（CFI）解析与定位工具。
@_spi(Reader) public typealias EPUBCFI = EBookStyles.EPUBCFI
/// @brief 基于文档路径与节点索引序列的局部面板/元素定位器。
@_spi(Reader) public typealias EBookPanelLocator = EBookStyles.EBookPanelLocator
/// @brief KF8 格式的源字节级定位点。
@_spi(Reader) public typealias KF8SourcePoint = EBookStyles.KF8SourcePoint
/// @brief KF8 格式的源字节级文本范围。
@_spi(Reader) public typealias KF8SourceRange = EBookStyles.KF8SourceRange
/// @brief 章节加载与样式编译共用的中间数据模型命名空间。
@_spi(Reader) public typealias ChapterModel = EBookStyles.ChapterModel
/// @brief 章节解析期间用于解析外部样式表与缓存资源的协议。
@_spi(Reader) public typealias ChapterResources = EBookStyles.ChapterResources
/// @brief 按格式定制章节解析与样式兼容行为的支持协议。
@_spi(Reader) public typealias ChapterStyleSupport = EBookStyles.ChapterStyleSupport
/// @brief Kindle KF8（AZW3）出版物解析入口。
@_spi(Reader) public typealias KF8Publication = KindleKF8.KF8Publication
/// @brief 支持流式重排的 Kindle KF8 出版物模型。
@_spi(Reader) public typealias KF8ReflowPublication = KindleKF8.KF8ReflowPublication
/// @brief Kindle KF8 章节正文文本提取与源码位置映射器。
@_spi(Reader) public typealias KF8TextSource = KindleKF8.KF8TextSource
/// @brief 传统 Kindle MOBI6 出版物解析入口。
@_spi(Reader) public typealias MOBI6Publication = KindleMOBI.MOBI6Publication

/// @}
