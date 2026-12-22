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
@_spi(Reader) public typealias Index = KindleCore.KindleIndex
@_spi(Reader) public typealias Compression = KindleCore.KindleCompression
