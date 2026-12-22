import BookCompression
@_spi(Reader) import SwiftEBook

// Compatibility names used by the app while higher-level parsing remains in Reader.
typealias EPUBArchive = SwiftEBook.Archive
typealias EPUBError = SwiftEBook.ArchiveError
typealias EBookMarkup = SwiftEBook.Markup
typealias EBookLanguage = SwiftEBook.Language
typealias EBookPoint = SwiftEBook.SourcePoint
typealias ReaderDeflate = BookDeflate
