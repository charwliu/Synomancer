import Foundation
import CoreGraphics

public enum EBookError: Error, Sendable {
    case unsupportedFormat, invalidArchive, invalidPackage, damagedKindleBook
    case protectedBook, resourceLimit
    case missingResource, invalidIndex, invalidConfiguration, invalidLocator
    case staleRevision, closed, unsupportedFeature, unsupportedVersion
    case anchorNotFound, ambiguousAnchor
}

public enum EBookContainerKind: String, Codable, Sendable {
    case ocf, kindle, hybridKindle
}

public enum EBookRendition: String, Codable, Sendable {
    case epub, kf8, mobi6
}

public enum EBookLayoutMode: Sendable { case reflowable, fixed }
public enum EBookDirection: Sendable { case leftToRight, rightToLeft, automatic }

public struct EBookSpineItem: Sendable {
    public let id: String
    public let linear: Bool
    public let layout: EBookLayoutMode
    public let intrinsicSize: CGSize?
    public init(id: String, linear: Bool, layout: EBookLayoutMode,
                intrinsicSize: CGSize? = nil) {
        self.id = id
        self.linear = linear
        self.layout = layout
        self.intrinsicSize = intrinsicSize
    }
}

public enum EBookSourcePoint: Codable, Hashable, Sendable {
    case epub(cfi: String?, fragment: String?)
    case kf8(originalByte: Int, fragmentID: Int?, byteInPart: Int)
    case mobi6(filepos: Int)
}

public enum EBookAffinity: Sendable { case upstream, downstream }

public enum EBookLocation: Sendable {
    case text(spine: Int, utf16: Int, affinity: EBookAffinity)
    case fixed(spine: Int, normalized: CGPoint)
}

public struct EBookSpan: Sendable {
    public let spine: Int
    public let utf16: Range<Int>
    public init(spine: Int, utf16: Range<Int>) {
        self.spine = spine
        self.utf16 = utf16
    }
}

public struct EBookLocator: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let revision: String
    public let rendition: EBookRendition
    public let spineID: String
    public let spine: Int
    public let source: EBookSourcePoint?
    public let utf16: Int?
    public let downstream: Bool?
    public let normalized: CGPoint?

    public init(revision: String, rendition: EBookRendition, spineID: String,
                location: EBookLocation, source: EBookSourcePoint? = nil) throws {
        guard !revision.isEmpty, !spineID.isEmpty else { throw EBookError.invalidLocator }
        switch source {
        case nil: break
        case let .epub(cfi, fragment):
            guard rendition == .epub, cfi?.isEmpty == false || fragment?.isEmpty == false
            else { throw EBookError.invalidLocator }
        case let .kf8(byte, fragment, offset):
            guard rendition == .kf8, byte >= 0, (fragment ?? 0) >= 0, offset >= 0
            else { throw EBookError.invalidLocator }
        case let .mobi6(filepos):
            guard rendition == .mobi6, filepos >= 0 else { throw EBookError.invalidLocator }
        }
        self.schemaVersion = 1
        self.revision = revision
        self.rendition = rendition
        self.spineID = spineID
        self.source = source
        switch location {
        case let .text(index, offset, affinity):
            guard index >= 0, offset >= 0 else { throw EBookError.invalidLocator }
            spine = index
            utf16 = offset
            downstream = affinity == .downstream
            normalized = nil
        case let .fixed(index, point):
            guard index >= 0, (0...1).contains(point.x), (0...1).contains(point.y)
            else { throw EBookError.invalidLocator }
            spine = index
            utf16 = nil
            downstream = nil
            normalized = point
        }
    }
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, revision, rendition, spineID, spine, source
        case utf16, downstream, normalized
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .schemaVersion) == 1 else {
            throw EBookError.unsupportedVersion
        }
        let index = try c.decode(Int.self, forKey: .spine)
        let location: EBookLocation
        if let point = try c.decodeIfPresent(CGPoint.self, forKey: .normalized) {
            guard !c.contains(.utf16), !c.contains(.downstream) else {
                throw EBookError.invalidLocator
            }
            location = .fixed(spine: index, normalized: point)
        } else {
            guard !c.contains(.normalized) else { throw EBookError.invalidLocator }
            let offset = try c.decode(Int.self, forKey: .utf16)
            let downstream = try c.decode(Bool.self, forKey: .downstream)
            location = .text(spine: index, utf16: offset,
                             affinity: downstream ? .downstream : .upstream)
        }
        try self.init(revision: c.decode(String.self, forKey: .revision),
                      rendition: c.decode(EBookRendition.self, forKey: .rendition),
                      spineID: c.decode(String.self, forKey: .spineID),
                      location: location,
                      source: c.decodeIfPresent(EBookSourcePoint.self, forKey: .source))
    }
}

public struct EBookRange: Codable, Hashable, Sendable {
    public let start: EBookLocator
    public let end: EBookLocator
    public init(start: EBookLocator, end: EBookLocator) throws {
        guard start.revision == end.revision, start.rendition == end.rendition,
              let a = start.utf16, let b = end.utf16,
              (start.spine < end.spine && start.spineID != end.spineID) ||
              (start.spine == end.spine && start.spineID == end.spineID && a <= b)
        else { throw EBookError.invalidLocator }
        self.start = start
        self.end = end
    }
    private enum CodingKeys: String, CodingKey { case start, end }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(start: c.decode(EBookLocator.self, forKey: .start),
                      end: c.decode(EBookLocator.self, forKey: .end))
    }
}

public struct EBookQuote: Codable, Hashable, Sendable {
    public let exact: String
    public let prefix: String
    public let suffix: String
    public init(exact: String, prefix: String = "", suffix: String = "") {
        self.exact = exact
        self.prefix = prefix
        self.suffix = suffix
    }
}

public enum EBookTarget: Sendable {
    case internalLocation(EBookLocator)
    case externalURL(URL)
}

public struct EBookNavigationEntry: Sendable {
    public let title: String
    public let target: EBookTarget?
    public let children: [EBookNavigationEntry]
    public init(title: String, target: EBookTarget?, children: [EBookNavigationEntry] = []) {
        self.title = title
        self.target = target
        self.children = children
    }
}

public enum PublicationNavigation: Sendable { case contents, landmarks, pageList }
public enum PublicationCapability: Hashable, Sendable {
    case fixedSpreads, reflow, sourceMapping, embeddedFonts, footnotes, endnotes
}
public enum ResourceKind: Sendable { case image, font, stylesheet, markup, other }

public struct PublicationResourceID: Hashable, Sendable {
    public let scope: UUID
    public let key: String
    public init(scope: UUID, key: String) { self.scope = scope; self.key = key }
}

public struct PublicationResource: Sendable {
    public let id: PublicationResourceID
    public let kind: ResourceKind
    public let mediaType: String
    public init(id: PublicationResourceID, kind: ResourceKind, mediaType: String) {
        self.id = id
        self.kind = kind
        self.mediaType = mediaType
    }
}

public struct PublicationMetadata: Sendable {
    public var title: String?
    public var authors: [String] = []
    public var publisher: String?
    public var isbn: String?
    public var publicationDate: String?
    public var language: String?
    public var cover: PublicationResource?
    public init() {}
}

public protocol PublicationSource: Sendable {
    var scope: UUID { get }
    var revision: String { get }
    var container: EBookContainerKind { get }
    var rendition: EBookRendition { get }
    var metadata: PublicationMetadata { get }
    var capabilities: Set<PublicationCapability> { get }
    var direction: EBookDirection { get }
    var spine: [EBookSpineItem] { get }
    func navigation(_ kind: PublicationNavigation) async throws -> [EBookNavigationEntry]
    func target(for href: String, from spine: Int) async throws -> EBookTarget
    func resource(for href: String, relativeTo base: PublicationResourceID)
        async throws -> PublicationResource
    func content(at spine: Int) async throws -> PublicationResource
    func data(for id: PublicationResourceID, limit: Int) async throws -> Data
    func locator(for location: EBookLocation) async throws -> EBookLocator
    func resolve(_ locator: EBookLocator) async throws -> EBookLocation
    func close() async
}
