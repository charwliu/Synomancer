import Foundation

/// Presents reconstructed KF8 content through the same layout and text model as EPUB.
struct ReaderKF8ReflowPublication: ReaderReflowPublication {
    private let book: ReaderKF8Publication
    let spine: [ReaderEPUBPackage.SpineItem]
    var language: String? { book.language }
    var readingDirection: String? { book.readingDirection }
    var layout: String? { nil }

    init(file: URL) throws {
        let source = try ReaderKindleFile(file: file)
        let book = try ReaderKF8Publication(file: source)
        self.book = book
        let hasLinearSections = book.sections.contains(where: \.isLinear)
        spine = book.sections.enumerated().map { index, section in
            let reference = ReaderEPUBReference(path: String(index))
            let id = "kf8:1:\(book.headerRecord):\(section.id)"
            let resource = ReaderEPUBPackage.Resource(id: id, reference: reference, mediaType: "application/xhtml+xml",
                                                      properties: [], fallbackID: nil)
            // Legacy Kindle readers use these virtual package CFI steps for section numbers.
            let steps = [ReaderEPUBCFI.Step(index: 6, id: nil), ReaderEPUBCFI.Step(index: (index + 1) * 2, id: nil)]
            return ReaderEPUBPackage.SpineItem(resource: resource, elementID: nil, cfiSteps: steps,
                                              isLinear: section.isLinear || !hasLinearSections, properties: [])
        }
    }

    func contentResource(for item: ReaderEPUBPackage.SpineItem) -> ReaderEPUBPackage.Resource? { item.resource }

    func data(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        try book.resource(for: reference.path, limit: limit)
    }

    func chapter(at index: Int) throws -> ReaderEPUBChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw ReaderFailure.damagedKindleBook
        }
        let raw = try book.chapter(at: index)
        var builder = ReaderEPUBChapterBuilder(reference: reference) { href in
            if let location = book.location(for: href) { return Self.reference(to: location) }
            if href.hasPrefix("kindle:embed:") || href.hasPrefix("kindle:flow:") {
                return ReaderEPUBReference(path: href)
            }
            return ReaderEPUBReference(href: href, from: reference.path)
        }
        try builder.read(raw.markup(), publicationLanguage: language)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil, kindle: raw)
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
}
