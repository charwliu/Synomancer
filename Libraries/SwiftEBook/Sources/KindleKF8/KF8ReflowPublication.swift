import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/// Presents reconstructed KF8 content through the same layout and text model as EPUB.
public struct KF8ReflowPublication: ChapterResources {
    private let support: any ChapterStyleSupport.Type
    private let book: KF8Publication
    private let fixedLayout: Bool
    private let originalResolution: CGSize?
    public let spine: [ChapterModel.SpineItem]
    public var language: String? { book.language }
    public var readingDirection: String? { book.readingDirection }
    public var layout: String? { fixedLayout ? "pre-paginated" : nil }
    public var supportsFixedSpreads: Bool { fixedLayout }

    public init(file source: KindleFile, support: any ChapterStyleSupport.Type) throws {
        self.support = support
        let book = try KF8Publication(file: source)
        self.book = book
        fixedLayout = source.isFixedLayout
        originalResolution = source.isFixedLayout ? source.originalResolution : nil
        let properties = source.isFixedLayout ? Self.spreadProperties(from: source, sectionCount: book.sections.count) : [:]
        try Task.checkCancellation()
        let hasLinearSections = book.sections.contains(where: \.isLinear)
        spine = book.sections.enumerated().map { index, section in
            .kindle(index: index, id: book.spineID(of: section),
                    mediaType: "application/xhtml+xml", isLinear: section.isLinear || !hasLinearSections,
                    properties: properties[index] ?? [])
        }
    }

    public func contentResource(for item: ChapterModel.SpineItem) -> ChapterModel.Resource? { item.resource }

    public func resourceData(for reference: EBookReference, limit: Int) throws -> Data? {
        try book.resource(for: reference.path, limit: limit)
    }

    public func resourceFontData(for reference: EBookReference, limit: Int) throws -> Data? {
        try book.fontData(for: reference.path, limit: limit)
    }

    public func styleResource(_ href: String, from source: String) -> EBookReference? {
        KF8Publication.styleResource(href)
    }

    public func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try book.stylesheet(for: reference.path, limit: limit)
    }

    public func parsedChapter(at index: Int) throws -> EBookChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw KindleFailure.damagedKindleBook
        }
        let raw = try book.chapter(at: index)
        var builder = EBookChapterBuilder(support: support, reference: reference) { href in
            if let location = book.location(for: href) { return Self.reference(to: location) }
            if let resource = KF8Publication.styleResource(href) { return resource }
            return EBookReference(href: href, from: reference.path)
        }
        let markup = try raw.markup()
        let textSource = try KF8TextSource.read(bodyIn: markup, bytes: raw.bytes, encoding: raw.encoding)
        try builder.read(markup, publicationLanguage: language, fixedMarkup: fixedLayout, stylesheetPublication: self)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                              fixedMarkup: fixedLayout, fixedPageSize: originalResolution,
                              kindle: raw, kindleText: textSource)
    }

    public func parsedNavigation() throws -> ChapterModel.Navigation {
        typealias Item = ChapterModel.NavigationItem
        let ids = Set(book.outline.map(\.id))
        let grouped = Dictionary(grouping: book.outline) { item in item.parent.flatMap { ids.contains($0) ? $0 : nil } }
        func children(of parent: Int?, depth: Int) throws -> [Item] {
            try Task.checkCancellation()
            guard let entries = grouped[parent] else { return [] }
            guard depth < 96 else { throw KindleFailure.publicationResourceLimit }
            return try entries.map { entry in
                Item(title: entry.title, target: entry.location.map(Self.reference(to:)),
                     children: try children(of: entry.id, depth: depth + 1))
            }
        }
        return try .init(contents: children(of: nil, depth: 0))
    }

    private static func reference(to location: KF8Publication.Location) -> EBookReference {
        EBookReference(path: String(location.section), sourceByte: location.byte)
    }

    private static func spreadProperties(from file: KindleFile, sectionCount: Int) -> [Int: Set<String>] {
        guard let record = try? file.fixedLayoutSpineRecord() else { return [:] }
        var xml = file.encoding.decode(Data(record.dropFirst(16))).replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // RESC usually holds the package contents without the outer package tag.
        if xml.hasPrefix("<?xml"), let declaration = xml.range(of: "?>") {
            xml = xml[declaration.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !xml.hasPrefix("<package") {
            xml = "<package>" + xml + (xml.hasSuffix("</package>") ? "" : "</package>")
        }
        guard let package = try? EBookMarkup.read(Data(xml.utf8)),
              let spine = package.firstDescendant(where: { $0.name == "spine" }) else { return [:] }
        var result: [Int: Set<String>] = [:]
        for item in spine.children where item.name == "itemref" {
            guard let identifier = item.attributes["skelid"], let index = Int(identifier),
                  (0..<sectionCount).contains(index), result[index] == nil else { continue }
            result[index] = Set(item.attributes["properties"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? [])
        }
        return result
    }
}
