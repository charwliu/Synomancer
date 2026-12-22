import EBookStyles
import PublicationCore
import KindleCore
import Foundation

public struct MOBI6Publication: ChapterResources {
    private let support: any ChapterStyleSupport.Type
    private struct Section: Sendable {
        let start: Int
        let content: Range<Int>
        var anchors: [MOBI6Markup.Anchor] = []
    }

    private struct DocumentStyle: Sendable {
        var body: [String: String] = [:]
        var stylesheets: [EBookChapter.Stylesheet] = []
        var viewport: String?
    }

    private let file: KindleFile
    private let bytes: Data
    private let sections: [Section]
    private let targets: [String: EBookReference]
    private let contents: EBookReference?
    private let documentStyle: DocumentStyle?
    public let spine: [ChapterModel.SpineItem]
    public let fixedPageSections: Range<Int>
    public var language: String? { file.language }
    public var readingDirection: String? { file.readingDirection }
    public var layout: String? { file.isFixedLayout ? "pre-paginated" : nil }
    public var supportsFixedSpreads: Bool { file.isFixedLayout }

    public init(file: KindleFile, support: any ChapterStyleSupport.Type) throws {
        self.support = support
        guard !file.usesKF8 else { throw KindleFailure.damagedKindleBook }
        self.file = file
        // The Kindle container already limits standalone MOBI text to 48 MiB.
        // Keep the decompressed bytes to resolve document-wide filepos addresses.
        var bytes = Data()
        try file.readTextRecords { _, record in bytes.append(record) }
        self.bytes = bytes
        let index = try MOBI6Markup.index(bytes, encoding: file.encoding, fixed: file.isFixedLayout)
        var sections: [Section] = []
        var start = 0
        var body = 0
        for delimiter in index.breaks {
            sections.append(Section(start: start, content: body..<delimiter.lowerBound))
            start = delimiter.lowerBound
            body = delimiter.upperBound
        }
        sections.append(Section(start: start, content: body..<bytes.count))
        var targets: [String: EBookReference] = [:]
        var section = 0
        for anchor in index.anchors {
            while section + 1 < sections.count, sections[section + 1].start <= anchor.byte { section += 1 }
            sections[section].anchors.append(anchor)
            targets[anchor.filepos] = EBookReference(path: String(section), fragment: anchor.id)
        }
        self.sections = sections
        self.targets = targets
        contents = index.contents.flatMap { targets[$0] }
        let firstPage = index.readableSections.firstIndex(of: true)
        let lastPage = index.readableSections.lastIndex(of: true)
        let fixedPages: Range<Int>
        if file.isFixedLayout, let firstPage, let lastPage {
            fixedPages = firstPage..<(lastPage + 1)
        } else {
            fixedPages = sections.indices
        }
        fixedPageSections = fixedPages
        spine = sections.enumerated().map { position, section in
            // Match the spine IDs saved by existing MOBI6 readers.
            .kindle(index: position, id: "mobi6:1:\(section.start)", mediaType: "text/html",
                    isLinear: file.isFixedLayout ? fixedPages.contains(position) : index.readableSections[position])
        }
        if file.isFixedLayout {
            let first = Section(start: sections[0].start, content: sections[0].content)
            let root = try Self.readMarkup(bytes, section: first, encoding: file.encoding)
            var style = DocumentStyle(body: Self.bodyStyle(root.child("body")?.attributes ?? [:]))
            if let head = root.child("head") {
                var builder = EBookChapterBuilder(support: support, reference: .init(path: "0"))
                try builder.read(head, publicationLanguage: file.language)
                let parsed = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil)
                style.stylesheets = parsed.stylesheets
                style.viewport = parsed.viewport
            }
            documentStyle = style
        } else { documentStyle = nil }
    }

    public func contentResource(for item: ChapterModel.SpineItem) -> ChapterModel.Resource? { item.resource }

    public func resourceData(for reference: EBookReference, limit: Int) throws -> Data? {
        guard reference.path.hasPrefix("recindex:"),
              let number = MOBI6Markup.decimal(String(reference.path.dropFirst("recindex:".count))), number > 0 else {
            return nil
        }
        return try file.resource(at: number - 1, limit: limit)
    }

    public func styleResource(_ href: String, from source: String) -> EBookReference? {
        if href.hasPrefix("recindex:"),
           let number = MOBI6Markup.decimal(String(href.dropFirst("recindex:".count))), number > 0 {
            return EBookReference(path: href)
        }
        return EBookReference(href: href, from: source)
    }

    public func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try resourceData(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }

    public func parsedChapter(at index: Int) throws -> EBookChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw KindleFailure.damagedKindleBook
        }
        var builder = EBookChapterBuilder(support: support, reference: reference, usesMobipocketAttributes: true) { href in
            if href.lowercased().hasPrefix("filepos:") { return targets[String(href.dropFirst("filepos:".count))] }
            if href.hasPrefix("recindex:") { return EBookReference(path: href) }
            return EBookReference(href: href, from: reference.path)
        }
        let inherited = index == 0 ? nil : documentStyle
        let root = try markup(at: index)
        try builder.read(inherited.map { Self.inheritingBody($0.body, in: root) } ?? root, publicationLanguage: language,
                         fixedMarkup: file.isFixedLayout, stylesheetPublication: self, sharedStyles: inherited?.stylesheets ?? [])
        let chapter = builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                                     fixedMarkup: file.isFixedLayout, fixedPageSize: file.originalResolution,
                                     sharedStyles: inherited?.stylesheets ?? [], sharedViewport: inherited?.viewport)
        return chapter
    }

    private static func bodyStyle(_ attributes: [String: String]) -> [String: String] {
        attributes.filter { ["style", "class", "dir", "lang", "xml:lang", "align"].contains($0.key) }
    }

    private static func inheritingBody(_ inherited: [String: String], in root: EBookMarkup.Node) -> EBookMarkup.Node {
        guard !inherited.isEmpty, root.name == "html", let body = root.child("body") else { return root }
        var attributes = inherited.merging(body.attributes) { _, local in local }
        if let globalStyle = inherited["style"], let localStyle = body.attributes["style"] {
            attributes["style"] = globalStyle + ";" + localStyle
        }
        if let globalClasses = inherited["class"], let localClasses = body.attributes["class"] {
            attributes["class"] = globalClasses + " " + localClasses
        }
        let replacement = EBookMarkup.Node(body.name, namespace: body.namespace, attributes: attributes)
        replacement.content = body.content
        let page = EBookMarkup.Node(root.name, namespace: root.namespace, attributes: root.attributes)
        page.content = root.content.map { item in
            if case .element(let node) = item, node === body { return .element(replacement) }
            return item
        }
        return page
    }

    public func parsedNavigation() throws -> ChapterModel.Navigation {
        guard let contents, let section = Int(contents.path), let anchor = contents.fragment else { return .init() }
        let root = try markup(at: section)
        var entries: [ChapterModel.NavigationItem] = []
        var parents: [Int?] = []
        var stack: [(indent: Int, index: Int)] = []
        var reachedContents = false
        func collect(_ node: EBookMarkup.Node, indent: Int) throws {
            try Task.checkCancellation()
            if node.attributes["id"] == anchor { reachedContents = true }
            if reachedContents, node.name == "a", let title = node.label, let id = MOBI6Markup.filepos(node.attributes),
               let target = targets[id] {
                while let last = stack.last, last.indent >= indent { stack.removeLast() }
                parents.append(stack.last?.index)
                stack.append((indent, entries.count))
                entries.append(.init(title: title, target: target, children: []))
            }
            let nextIndent = indent + (node.name == "blockquote" ? 2 : ["ol", "ul", "p"].contains(node.name) ? 1 : 0)
            for child in node.children { try collect(child, indent: nextIndent) }
        }
        try collect(root, indent: 0)
        let children = Dictionary(grouping: entries.indices, by: { parents[$0] })
        func items(parent: Int?) -> [ChapterModel.NavigationItem] {
            (children[parent] ?? []).map { index in
                let entry = entries[index]
                return .init(title: entry.title, target: entry.target, children: items(parent: index))
            }
        }
        return .init(contents: items(parent: nil))
    }

    private func markup(at index: Int) throws -> EBookMarkup.Node {
        try Self.readMarkup(bytes, section: sections[index], encoding: file.encoding)
    }

    private static func readMarkup(_ bytes: Data, section: Section, encoding: KindleFile.Encoding) throws -> EBookMarkup.Node {
        try Task.checkCancellation()
        var raw = Data()
        var start = section.content.lowerBound
        for anchor in section.anchors {
            let byte = max(start, anchor.byte)
            raw.append(bytes[start..<byte])
            raw.append(contentsOf: "<a id=\"\(anchor.id)\"></a>".utf8)
            start = byte
        }
        raw.append(bytes[start..<section.content.upperBound])
        guard raw.count <= 48 * 1024 * 1024 else { throw KindleFailure.publicationResourceLimit }
        let decoded = encoding.decode(raw)
        do {
            return try EBookMarkup.readChapter(Data(decoded.utf8), mediaType: "text/html")
        } catch PublicationReadError.invalidPackage {
            // A leading or trailing page delimiter can leave a section with no body.
            return EBookMarkup.Node("html", namespace: nil, attributes: [:])
        } catch PublicationReadError.resourceLimit {
            throw KindleFailure.publicationResourceLimit
        }
    }
}
