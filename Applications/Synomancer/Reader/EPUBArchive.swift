import BookCompression
@_spi(Reader) import SwiftEBook

// Compatibility names used by the app while higher-level parsing remains in Reader.
typealias EPUBArchive = SwiftEBook.Archive
typealias EPUBError = SwiftEBook.ArchiveError
typealias EBookMarkup = SwiftEBook.Markup
typealias EBookLanguage = SwiftEBook.Language
typealias EBookPoint = SwiftEBook.SourcePoint
typealias ReaderDeflate = BookDeflate
typealias EBookChapter = SwiftEBook.ParsedChapter
typealias EBookChapterBuilder = SwiftEBook.EBookChapterBuilder
typealias EBookParsedChapters = SwiftEBook.EBookParsedChapters
typealias EBookChapterLoader = SwiftEBook.EBookChapterLoader
typealias EBookCSS = SwiftEBook.EBookCSS
typealias EBookCSSMeasurement = SwiftEBook.EBookCSSMeasurement
typealias EBookText = SwiftEBook.EBookText
typealias EBookTextBuilder = SwiftEBook.EBookTextBuilder
typealias EBookAffinity = SwiftEBook.TextAffinity
typealias EBookReference = SwiftEBook.EBookReference
typealias EBookInlineImageCache = SwiftEBook.EBookInlineImageCache
typealias EBookMathExpression = SwiftEBook.EBookMathExpression
typealias EBookFormula = SwiftEBook.EBookFormula
typealias EPUBCFI = SwiftEBook.EPUBCFI
typealias EBookPanelLocator = SwiftEBook.EBookPanelLocator
typealias KF8SourcePoint = SwiftEBook.KF8SourcePoint
typealias KF8SourceRange = SwiftEBook.KF8SourceRange
typealias ChapterModel = SwiftEBook.ChapterModel
typealias ChapterResources = SwiftEBook.ChapterResources
typealias ChapterStyleSupport = SwiftEBook.ChapterStyleSupport
typealias KF8Publication = SwiftEBook.KF8Publication
typealias KF8ReflowPublication = SwiftEBook.KF8ReflowPublication
typealias KF8TextSource = SwiftEBook.KF8TextSource
typealias MOBI6Publication = SwiftEBook.MOBI6Publication
