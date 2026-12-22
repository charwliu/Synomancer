import KindleMOBI
import KindleKF8
import EBookStyles
import PublicationCore
import EPUBCore
import KindleCore

// Keep the document model in one module. Format implementations share these identities.
public typealias EBookError = PublicationCore.EBookError
public typealias EBookContainerKind = PublicationCore.EBookContainerKind
public typealias EBookRendition = PublicationCore.EBookRendition
public typealias EBookLayoutMode = PublicationCore.EBookLayoutMode
public typealias EBookDirection = PublicationCore.EBookDirection
public typealias EBookSpineItem = PublicationCore.EBookSpineItem
public typealias EBookSourcePoint = PublicationCore.EBookSourcePoint
public typealias EBookAffinity = PublicationCore.EBookAffinity
public typealias EBookLocation = PublicationCore.EBookLocation
public typealias EBookSpan = PublicationCore.EBookSpan
public typealias EBookLocator = PublicationCore.EBookLocator
public typealias EBookRange = PublicationCore.EBookRange
public typealias EBookQuote = PublicationCore.EBookQuote
public typealias EBookTarget = PublicationCore.EBookTarget
public typealias EBookNavigationEntry = PublicationCore.EBookNavigationEntry
public typealias PublicationNavigation = PublicationCore.PublicationNavigation
public typealias PublicationCapability = PublicationCore.PublicationCapability
public typealias ResourceKind = PublicationCore.ResourceKind
public typealias PublicationResourceID = PublicationCore.PublicationResourceID
public typealias PublicationResource = PublicationCore.PublicationResource
public typealias PublicationMetadata = PublicationCore.PublicationMetadata
public typealias PublicationSource = PublicationCore.PublicationSource

// Transitional access for the existing reader until high-level opening moves into this package.
@_spi(Reader) public typealias Archive = EPUBCore.EPUBArchive
@_spi(Reader) public typealias ArchiveError = PublicationCore.PublicationReadError
@_spi(Reader) public typealias Markup = PublicationCore.EBookMarkup
@_spi(Reader) public typealias Language = PublicationCore.EBookLanguage
@_spi(Reader) public typealias SourcePoint = PublicationCore.EBookPoint
@_spi(Reader) public typealias KindleContainer = KindleCore.KindleFile
@_spi(Reader) public typealias KindleFailure = KindleCore.KindleFailure
@_spi(Reader) public typealias ParsedChapter = EBookStyles.EBookChapter
@_spi(Reader) public typealias EBookChapterBuilder = EBookStyles.EBookChapterBuilder
@_spi(Reader) public typealias EBookParsedChapters = EBookStyles.EBookParsedChapters
@_spi(Reader) public typealias EBookChapterLoader = EBookStyles.EBookChapterLoader
@_spi(Reader) public typealias EBookCSS = EBookStyles.EBookCSS
@_spi(Reader) public typealias EBookCSSMeasurement = EBookStyles.EBookCSSMeasurement
@_spi(Reader) public typealias EBookText = EBookStyles.EBookText
@_spi(Reader) public typealias EBookTextBuilder = EBookStyles.EBookTextBuilder
@_spi(Reader) public typealias TextAffinity = EBookStyles.TextAffinity
@_spi(Reader) public typealias EBookReference = EBookStyles.EBookReference
@_spi(Reader) public typealias EBookInlineImageCache = EBookStyles.EBookInlineImageCache
@_spi(Reader) public typealias EBookMathExpression = EBookStyles.EBookMathExpression
@_spi(Reader) public typealias EBookFormula = EBookStyles.EBookFormula
@_spi(Reader) public typealias EPUBCFI = EBookStyles.EPUBCFI
@_spi(Reader) public typealias EBookPanelLocator = EBookStyles.EBookPanelLocator
@_spi(Reader) public typealias KF8SourcePoint = EBookStyles.KF8SourcePoint
@_spi(Reader) public typealias KF8SourceRange = EBookStyles.KF8SourceRange
@_spi(Reader) public typealias ChapterModel = EBookStyles.ChapterModel
@_spi(Reader) public typealias ChapterResources = EBookStyles.ChapterResources
@_spi(Reader) public typealias ChapterStyleSupport = EBookStyles.ChapterStyleSupport
@_spi(Reader) public typealias KF8Publication = KindleKF8.KF8Publication
@_spi(Reader) public typealias KF8ReflowPublication = KindleKF8.KF8ReflowPublication
@_spi(Reader) public typealias KF8TextSource = KindleKF8.KF8TextSource
@_spi(Reader) public typealias MOBI6Publication = KindleMOBI.MOBI6Publication
