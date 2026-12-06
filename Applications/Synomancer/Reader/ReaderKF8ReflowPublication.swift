import Foundation

/// Presents reconstructed KF8 content through the same layout and text model as EPUB.
struct ReaderKF8ReflowPublication: ReaderReflowPublication {
    private let book: ReaderKF8Publication
    private let fixedLayout: Bool
    private let originalResolution: CGSize?
    let spine: [ReaderEPUBPackage.SpineItem]
    var language: String? { book.language }
    var readingDirection: String? { book.readingDirection }
    var layout: String? { fixedLayout ? "pre-paginated" : nil }
    var supportsFixedSpreads: Bool { fixedLayout }

    init(file: URL) throws { try self.init(file: ReaderKindleFile(file: file)) }

    init(file source: ReaderKindleFile) throws {
        let book = try ReaderKF8Publication(file: source)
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

    func contentResource(for item: ReaderEPUBPackage.SpineItem) -> ReaderEPUBPackage.Resource? { item.resource }

    func data(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        try book.resource(for: reference.path, limit: limit)
    }

    func fontData(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        try book.fontData(for: reference.path, limit: limit)
    }

    func styleResource(_ href: String, from source: String) -> ReaderEPUBReference? {
        ReaderKF8Publication.styleResource(href)
    }

    func stylesheet(for reference: ReaderEPUBReference, limit: Int) throws -> String? {
        try book.stylesheet(for: reference.path, limit: limit)
    }

    func chapter(at index: Int) throws -> ReaderEPUBChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw ReaderFailure.damagedKindleBook
        }
        let raw = try book.chapter(at: index)
        var builder = ReaderEPUBChapterBuilder(reference: reference) { href in
            if let location = book.location(for: href) { return Self.reference(to: location) }
            if let resource = ReaderKF8Publication.styleResource(href) { return resource }
            return ReaderEPUBReference(href: href, from: reference.path)
        }
        let markup = try raw.markup()
        let textSource = try ReaderKF8TextSource.read(bodyIn: markup, bytes: raw.bytes, encoding: raw.encoding)
        try builder.read(markup, publicationLanguage: language)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                              fixedMarkup: fixedLayout, fixedPageSize: originalResolution,
                              kindle: raw, kindleText: textSource)
    }

    func navigation() throws -> ReaderEPUBPackage.Navigation {
        typealias Item = ReaderEPUBPackage.NavigationItem
        let ids = Set(book.outline.map(\.id))
        let grouped = Dictionary(grouping: book.outline) { item in item.parent.flatMap { ids.contains($0) ? $0 : nil } }
        func children(of parent: Int?, depth: Int) throws -> [Item] {
            try Task.checkCancellation()
            guard let entries = grouped[parent] else { return [] }
            guard depth < 96 else { throw ReaderFailure.publicationResourceLimit }
            return try entries.map { entry in
                Item(title: entry.title, target: entry.location.map(Self.reference(to:)),
                     children: try children(of: entry.id, depth: depth + 1))
            }
        }
        return try .init(contents: children(of: nil, depth: 0))
    }

    private static func reference(to location: ReaderKF8Publication.Location) -> ReaderEPUBReference {
        ReaderEPUBReference(path: String(location.section), sourceByte: location.byte)
    }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] {
        guard fixedLayout, columns == .double || (columns == .automatic && viewport.width >= 680 && viewport.width > viewport.height)
            else { return [:] }
        let linear = spine.indices.filter { spine[$0].isLinear }
        return ReaderEPUBSpread.plan(linear.map { index in
            let side = ReaderEPUBSpread.side(for: spine[index].properties)
            return .init(section: index, side: side, cover: index == linear.first && side == nil)
        }, rightToLeft: readingDirection == "rtl")
    }

    private static func spreadProperties(from file: ReaderKindleFile, sectionCount: Int) -> [Int: Set<String>] {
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
        guard let package = try? ReaderEPUBMarkup.read(Data(xml.utf8)),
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
