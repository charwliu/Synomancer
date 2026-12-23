import BookCompression
@_spi(Reader) import EBook

// Compatibility names used by the app while higher-level parsing remains in Reader.
typealias EPUBArchive = EBook.Archive
typealias EPUBError = EBook.ArchiveError
typealias EBookMarkup = EBook.Markup
typealias EBookLanguage = EBook.Language
typealias EBookPoint = EBook.SourcePoint
typealias ReaderDeflate = BookDeflate
typealias EBookChapter = EBook.ParsedChapter
typealias EBookChapterBuilder = EBook.EBookChapterBuilder
typealias EBookParsedChapters = EBook.EBookParsedChapters
typealias EBookChapterLoader = EBook.EBookChapterLoader
typealias EBookCSS = EBook.EBookCSS
typealias EBookCSSMeasurement = EBook.EBookCSSMeasurement
typealias EBookText = EBook.EBookText
typealias EBookTextBuilder = EBook.EBookTextBuilder
typealias EBookAffinity = EBook.TextAffinity
typealias EBookReference = EBook.EBookReference
typealias EBookInlineImageCache = EBook.EBookInlineImageCache
typealias EBookMathExpression = EBook.EBookMathExpression
typealias EBookFormula = EBook.EBookFormula
typealias EPUBCFI = EBook.EPUBCFI
typealias EBookPanelLocator = EBook.EBookPanelLocator
typealias KF8SourcePoint = EBook.KF8SourcePoint
typealias KF8SourceRange = EBook.KF8SourceRange
typealias ChapterModel = EBook.ChapterModel
typealias ChapterResources = EBook.ChapterResources
typealias ChapterStyleSupport = EBook.ChapterStyleSupport
typealias KF8Publication = EBook.KF8Publication
typealias KF8Source = EBook.KF8ReflowPublication
typealias KF8TextSource = EBook.KF8TextSource
typealias MOBI6Source = EBook.MOBI6Publication
