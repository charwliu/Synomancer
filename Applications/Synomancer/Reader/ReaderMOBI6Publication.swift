import Foundation

struct ReaderMOBI6Publication: ReaderReflowPublication {
    private struct Section: Sendable {
        let start: Int
        let content: Range<Int>
        var anchors: [ReaderMOBI6Markup.Anchor] = []
    }

    private let file: ReaderKindleFile
    private let bytes: Data
    private let sections: [Section]
    private let targets: [String: ReaderEPUBReference]
    private let contents: ReaderEPUBReference?
    let spine: [ReaderEPUBPackage.SpineItem]
    var language: String? { file.language }
    var readingDirection: String? { file.readingDirection }
    var layout: String? { nil }

    init(file: ReaderKindleFile) throws {
        guard !file.usesKF8 else { throw ReaderFailure.damagedKindleBook }
        self.file = file
        // The Kindle container already limits standalone MOBI text to 48 MiB.
        // Keep the decompressed bytes to resolve document-wide filepos addresses.
        var bytes = Data()
        try file.readTextRecords { _, record in bytes.append(record) }
        self.bytes = bytes
        let index = try ReaderMOBI6Markup.index(bytes, encoding: file.encoding)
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
        spine = sections.enumerated().map { position, section in
            // Match the spine IDs saved by existing MOBI6 readers.
            .kindle(index: position, id: "mobi6:1:\(section.start)", mediaType: "text/html",
                    isLinear: index.readableSections[position])
        }
    }

    func contentResource(for item: ReaderEPUBPackage.SpineItem) -> ReaderEPUBPackage.Resource? { item.resource }

    func data(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        guard reference.path.hasPrefix("recindex:"),
              let number = ReaderMOBI6Markup.decimal(String(reference.path.dropFirst("recindex:".count))), number > 0 else {
            return nil
        }
        return try file.resource(at: number - 1, limit: limit)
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
        try builder.read(markup(at: index), publicationLanguage: language)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil)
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
        try Task.checkCancellation()
        let section = sections[index]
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
        let decoded = file.encoding.decode(raw)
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
