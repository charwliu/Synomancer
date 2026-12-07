import Foundation

struct ReaderMOBI6Publication: ReaderReflowPublication {
    private struct Section: Sendable {
        let start: Int
        let content: Range<Int>
        var anchors: [ReaderMOBI6Markup.Anchor] = []
    }

    private struct DocumentStyle: Sendable {
        var body: [String: String] = [:]
        var stylesheets: [ReaderEPUBChapter.Stylesheet] = []
        var viewport: String?
    }

    private let file: ReaderKindleFile
    private let bytes: Data
    private let sections: [Section]
    private let targets: [String: ReaderEPUBReference]
    private let contents: ReaderEPUBReference?
    private let documentStyle: DocumentStyle?
    let spine: [ReaderEPUBPackage.SpineItem]
    let fixedPageSections: Range<Int>
    var language: String? { file.language }
    var readingDirection: String? { file.readingDirection }
    var layout: String? { file.isFixedLayout ? "pre-paginated" : nil }
    var supportsFixedSpreads: Bool { file.isFixedLayout }

    init(file: ReaderKindleFile) throws {
        guard !file.usesKF8 else { throw ReaderFailure.damagedKindleBook }
        self.file = file
        // The Kindle container already limits standalone MOBI text to 48 MiB.
        // Keep the decompressed bytes to resolve document-wide filepos addresses.
        var bytes = Data()
        try file.readTextRecords { _, record in bytes.append(record) }
        self.bytes = bytes
        let index = try ReaderMOBI6Markup.index(bytes, encoding: file.encoding, fixed: file.isFixedLayout)
        var sections: [Section] = []
        var start = 0
        var body = 0
        for delimiter in index.breaks {
            sections.append(Section(start: start, content: body..<delimiter.lowerBound))
            start = delimiter.lowerBound
            body = delimiter.upperBound
        }
        sections.append(Section(start: start, content: body..<bytes.count))
        var targets: [String: ReaderEPUBReference] = [:]
        var section = 0
        for anchor in index.anchors {
            while section + 1 < sections.count, sections[section + 1].start <= anchor.byte { section += 1 }
            sections[section].anchors.append(anchor)
            targets[anchor.filepos] = ReaderEPUBReference(path: String(section), fragment: anchor.id)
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
                var builder = ReaderEPUBChapterBuilder(reference: .init(path: "0"))
                try builder.read(head, publicationLanguage: file.language)
                let parsed = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil)
                style.stylesheets = parsed.stylesheets
                style.viewport = parsed.viewport
            }
            documentStyle = style
        } else { documentStyle = nil }
    }

    func contentResource(for item: ReaderEPUBPackage.SpineItem) -> ReaderEPUBPackage.Resource? { item.resource }

    func data(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        guard reference.path.hasPrefix("recindex:"),
              let number = ReaderMOBI6Markup.decimal(String(reference.path.dropFirst("recindex:".count))), number > 0 else {
            return nil
        }
        return try file.resource(at: number - 1, limit: limit)
    }

    func styleResource(_ href: String, from source: String) -> ReaderEPUBReference? {
        if href.hasPrefix("recindex:"),
           let number = ReaderMOBI6Markup.decimal(String(href.dropFirst("recindex:".count))), number > 0 {
            return ReaderEPUBReference(path: href)
        }
        return ReaderEPUBReference(href: href, from: source)
    }

    func chapter(at index: Int) throws -> ReaderEPUBChapter {
        guard spine.indices.contains(index), let reference = spine[index].resource.reference else {
            throw ReaderFailure.damagedKindleBook
        }
        var builder = ReaderEPUBChapterBuilder(reference: reference, usesMobipocketAttributes: true) { href in
            if href.lowercased().hasPrefix("filepos:") { return targets[String(href.dropFirst("filepos:".count))] }
            if href.hasPrefix("recindex:") { return ReaderEPUBReference(path: href) }
            return ReaderEPUBReference(href: href, from: reference.path)
        }
        let inherited = index == 0 ? nil : documentStyle
        let root = try markup(at: index)
        try builder.read(inherited.map { Self.inheritingBody($0.body, in: root) } ?? root, publicationLanguage: language,
                         fixedMarkup: file.isFixedLayout, stylesheetPublication: self, sharedStyles: inherited?.stylesheets ?? [])
        var chapter = builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                                     fixedMarkup: file.isFixedLayout, fixedPageSize: file.originalResolution,
                                     sharedStyles: inherited?.stylesheets ?? [], sharedViewport: inherited?.viewport)
        if chapter.isFixedPage, ReaderEPUBFixedPage.dimensions(chapter, viewport: CGSize(width: 1024, height: 768)) == nil,
           let reference = Self.singlePageImage(in: chapter)?.image {
            chapter.fixedPageSize = try? ReaderEPUBLayout.imageSize(reference, in: self)
        }
        return chapter
    }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] {
        kindleFixedSpreads(viewport: viewport, columns: columns)
    }

    private static func singlePageImage(in chapter: ReaderEPUBChapter) -> ReaderEPUBChapter.Element? {
        guard chapter.text.length == 0, chapter.formulas.isEmpty,
              !chapter.elements.contains(where: { $0.name == "svg" || $0.name == "table" }) else { return nil }
        let images = chapter.elements.filter { $0.image != nil }
        guard images.count == 1, let image = images.first, image.name == "img" else { return nil }
        return image
    }

    static func unpositionedPageImage(in chapter: ReaderEPUBChapter, css: ReaderEPUBCSS) -> [Int]? {
        guard let image = singlePageImage(in: chapter) else { return nil }
        let geometry = ["position", "left", "right", "top", "bottom", "width", "height", "min-width", "max-width",
                        "min-height", "max-height", "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
                        "margin", "margin-left", "margin-right", "margin-top", "margin-bottom", "transform", "float", "overflow"]
        for node in chapter.elements where image.path.starts(with: node.path) {
            let style = css.declarations(for: node)
            guard style["display"] != "none", style["visibility"] != "hidden",
                  !geometry.contains(where: { key in
                      guard let value = style[key], !["auto", "none", "static", "visible"].contains(value) else { return false }
                      if key.hasPrefix("margin") || key.hasPrefix("padding") {
                          return !value.split(whereSeparator: \.isWhitespace)
                              .allSatisfy { ReaderEPUBFixedPage.length(String($0), relative: 100) == 0 }
                      }
                      return true
                  }),
                  node.attributes["width"] == nil, node.attributes["height"] == nil else { return nil }
        }
        return image.path
    }

    private static func bodyStyle(_ attributes: [String: String]) -> [String: String] {
        attributes.filter { ["style", "class", "dir", "lang", "xml:lang", "align"].contains($0.key) }
    }

    private static func inheritingBody(_ inherited: [String: String], in root: ReaderEPUBMarkup.Node) -> ReaderEPUBMarkup.Node {
        guard !inherited.isEmpty, root.name == "html", let body = root.child("body") else { return root }
        var attributes = inherited.merging(body.attributes) { _, local in local }
        if let globalStyle = inherited["style"], let localStyle = body.attributes["style"] {
            attributes["style"] = globalStyle + ";" + localStyle
        }
        if let globalClasses = inherited["class"], let localClasses = body.attributes["class"] {
            attributes["class"] = globalClasses + " " + localClasses
        }
        let replacement = ReaderEPUBMarkup.Node(body.name, namespace: body.namespace, attributes: attributes)
        replacement.content = body.content
        let page = ReaderEPUBMarkup.Node(root.name, namespace: root.namespace, attributes: root.attributes)
        page.content = root.content.map { item in
            if case .element(let node) = item, node === body { return .element(replacement) }
            return item
        }
        return page
    }

    func navigation() throws -> ReaderEPUBPackage.Navigation {
        guard let contents, let section = Int(contents.path), let anchor = contents.fragment else { return .init() }
        let root = try markup(at: section)
        var entries: [ReaderEPUBPackage.NavigationItem] = []
        var parents: [Int?] = []
        var stack: [(indent: Int, index: Int)] = []
        var reachedContents = false
        func collect(_ node: ReaderEPUBMarkup.Node, indent: Int) throws {
            try Task.checkCancellation()
            if node.attributes["id"] == anchor { reachedContents = true }
            if reachedContents, node.name == "a", let title = node.label, let id = ReaderMOBI6Markup.filepos(node.attributes),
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
        func items(parent: Int?) -> [ReaderEPUBPackage.NavigationItem] {
            (children[parent] ?? []).map { index in
                let entry = entries[index]
                return .init(title: entry.title, target: entry.target, children: items(parent: index))
            }
        }
        return .init(contents: items(parent: nil))
    }

    private func markup(at index: Int) throws -> ReaderEPUBMarkup.Node {
        try Self.readMarkup(bytes, section: sections[index], encoding: file.encoding)
    }

    private static func readMarkup(_ bytes: Data, section: Section, encoding: ReaderKindleFile.Encoding) throws -> ReaderEPUBMarkup.Node {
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
        guard raw.count <= 48 * 1024 * 1024 else { throw ReaderFailure.publicationResourceLimit }
        let decoded = encoding.decode(raw)
        do {
            return try ReaderEPUBMarkup.readChapter(Data(decoded.utf8), mediaType: "text/html")
        } catch ReaderEPUBError.invalidPackage {
            // A leading or trailing page delimiter can leave a section with no body.
            return ReaderEPUBMarkup.Node("html", namespace: nil, attributes: [:])
        } catch ReaderEPUBError.resourceLimit {
            throw ReaderFailure.publicationResourceLimit
        }
    }
}
