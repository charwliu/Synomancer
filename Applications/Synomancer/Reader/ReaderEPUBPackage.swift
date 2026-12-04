import Foundation

/// The original resource path and fragment are shared by the spine, navigation and future locators.
struct ReaderEPUBReference: Equatable, Sendable {
    let path: String
    let fragment: String?

    init?(href: String, from source: String) {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = link.first else { return nil }
        let address = first.prefix(while: { $0 != "?" })
        guard !address.hasPrefix("/"), !address.prefix(while: { $0 != "/" }).contains(":"),
              !address.contains("\\") else { return nil }
        var parts = source.split(separator: "/").map(String.init)
        if !address.isEmpty {
            _ = parts.popLast()
            for encoded in address.split(separator: "/", omittingEmptySubsequences: false) {
                guard let part = encoded.removingPercentEncoding, !part.isEmpty, !part.contains("/"),
                      !part.contains("\\"), !part.contains("\0") else { return nil }
                switch part {
                case ".": continue
                case "..": guard parts.popLast() != nil else { return nil }
                default: parts.append(part)
                }
            }
        }
        guard !parts.isEmpty else { return nil }
        path = parts.joined(separator: "/").precomposedStringWithCanonicalMapping
        if link.count == 2, !link[1].isEmpty {
            guard let decoded = link[1].removingPercentEncoding else { return nil }
            fragment = decoded
        } else {
            fragment = nil
        }
    }
}

struct ReaderEPUBPackage: Sendable {
    struct Resource: Sendable {
        let id: String
        let reference: ReaderEPUBReference?
        let mediaType: String
        let properties: Set<String>
        let fallbackID: String?
    }

    struct SpineItem: Sendable {
        let resource: Resource
        let elementID: String?
        let isLinear: Bool
        let properties: Set<String>
    }

    struct NavigationItem: Equatable, Sendable {
        let title: String
        let target: ReaderEPUBReference?
        let children: [NavigationItem]
    }

    let title: String?
    let authors: [String]
    let language: String?
    let version: String?
    let path: String
    let resources: [String: Resource]
    let spine: [SpineItem]
    let readingDirection: String?
    let layout: String?
    let cover: ReaderEPUBReference?

    private let archive: ReaderEPUBArchive
    private let spineContent: [String: Resource]
    private let navigationPath: String?
    private let ncxPath: String?

    init(file: URL) throws {
        let archive = try ReaderEPUBArchive(file: file)
        let mediaType = Data("application/epub+zip".utf8)
        guard try archive.data(for: "mimetype", limit: mediaType.count) == mediaType else {
            throw ReaderEPUBError.invalidPackage
        }
        if let data = try archive.data(for: "META-INF/encryption.xml") {
            try Self.checkEncryption(data)
        }
        guard let container = try Self.xml("META-INF/container.xml", in: archive), container.name == "container",
              let rootfile = container.child("rootfiles")?.children.first(where: {
                  $0.name == "rootfile" && $0.attributes["media-type"] == "application/oebps-package+xml"
              }), let fullPath = rootfile.attributes["full-path"],
              let path = ReaderEPUBReference(href: fullPath, from: "").map(\.path),
              let package = try Self.xml(path, in: archive), package.name == "package",
              let manifest = package.child("manifest"), let spine = package.child("spine") else {
            throw ReaderEPUBError.invalidPackage
        }
        self.archive = archive
        self.path = path.precomposedStringWithCanonicalMapping
        self.version = package.attributes["version"]

        let metadata = package.child("metadata")
        let titles = metadata?.children.filter { $0.name == "title" && $0.namespace == Self.dublinCore } ?? []
        let primaryTitles = Set(metadata?.children.compactMap { child -> String? in
            guard child.name == "meta", child.attributes["property"] == "title-type", child.label == "main",
                  let target = child.attributes["refines"], target.hasPrefix("#") else { return nil }
            return String(target.dropFirst())
        } ?? [])
        self.title = titles.first { primaryTitles.contains($0.attributes["id"] ?? "") }?.label
            ?? titles.compactMap(\.label).first
        self.authors = metadata?.children.filter { $0.name == "creator" && $0.namespace == Self.dublinCore }
            .compactMap(\.label) ?? []
        self.language = metadata?.child("language", namespace: Self.dublinCore)?.label
        self.layout = metadata?.children.first { $0.name == "meta" && $0.attributes["property"] == "rendition:layout" }?.label

        var resources: [String: Resource] = [:]
        var nav: String?
        var ncx: String?
        var cover: ReaderEPUBReference?
        let legacyCoverID = metadata?.children.first { $0.name == "meta" && $0.attributes["name"] == "cover" }?
            .attributes["content"]
        for item in manifest.children where item.name == "item" {
            guard let id = item.attributes["id"], !id.isEmpty, resources[id] == nil,
                  let href = item.attributes["href"], !href.isEmpty,
                  let mediaType = item.attributes["media-type"], !mediaType.isEmpty else {
                throw ReaderEPUBError.invalidPackage
            }
            let target = ReaderEPUBReference(href: href, from: path)
            let properties = Self.tokens(item.attributes["properties"])
            if properties.contains("nav"), nav == nil { nav = target?.path }
            if mediaType == "application/x-dtbncx+xml", ncx == nil { ncx = target?.path }
            if properties.contains("cover-image"), cover == nil { cover = target }
            resources[id] = Resource(id: id, reference: target, mediaType: mediaType,
                                     properties: properties, fallbackID: item.attributes["fallback"])
        }
        self.resources = resources
        self.navigationPath = nav
        self.ncxPath = spine.attributes["toc"].flatMap { resources[$0]?.reference?.path } ?? ncx
        self.cover = cover ?? legacyCoverID.flatMap { resources[$0]?.reference }
        self.readingDirection = spine.attributes["page-progression-direction"]
        self.spine = try spine.children.filter { $0.name == "itemref" }.map { item in
            guard let id = item.attributes["idref"], let resource = resources[id] else {
                throw ReaderEPUBError.invalidPackage
            }
            return SpineItem(resource: resource, elementID: item.attributes["id"], isLinear: item.attributes["linear"] != "no",
                             properties: Self.tokens(item.attributes["properties"]))
        }
        guard !self.spine.isEmpty else { throw ReaderEPUBError.invalidPackage }
        self.spineContent = try Self.resolveSpineContent(self.spine, resources: resources, in: archive)
    }

    func data(for reference: ReaderEPUBReference, limit: Int = ReaderEPUBArchive.resourceLimit) throws -> Data? {
        try archive.data(for: reference.path, limit: limit)
    }

    func contentResource(for item: SpineItem) -> Resource? {
        spineContent[item.resource.id]
    }

    struct Navigation: Sendable {
        var contents: [NavigationItem] = []
        var pages: [NavigationItem] = []
    }

    func navigation() throws -> Navigation {
        var result = Navigation()
        if let navigationPath, let document = try Self.xml(navigationPath, in: archive) {
            result.contents = Self.htmlNavigation("toc", in: document, from: navigationPath)
            result.pages = Self.htmlNavigation("page-list", in: document, from: navigationPath)
        }
        if result.contents.isEmpty || result.pages.isEmpty,
           let ncxPath, let document = try Self.xml(ncxPath, in: archive) {
            if result.contents.isEmpty, let map = document.child("navMap") {
                result.contents = Self.ncxItems(map, childName: "navPoint", from: ncxPath)
            }
            if result.pages.isEmpty, let pages = document.child("pageList") {
                result.pages = Self.ncxItems(pages, childName: "pageTarget", from: ncxPath)
            }
        }
        return result
    }

    private static let dublinCore = "http://purl.org/dc/elements/1.1/"
    private static let contentTypes: Set<String> = ["application/xhtml+xml", "text/html"]

    private static func resolveSpineContent(_ spine: [SpineItem], resources: [String: Resource], in archive: ReaderEPUBArchive)
        throws -> [String: Resource]
    {
        var matches: [String: Resource] = [:]
        var visited: Set<String> = []
        for item in spine where !visited.contains(item.resource.id) {
            var candidate: Resource? = item.resource
            var chain: [String] = []
            var match: Resource?
            while let resource = candidate {
                try Task.checkCancellation()
                // A previously visited resource has either been resolved or is part of this chain.
                guard visited.insert(resource.id).inserted else {
                    match = matches[resource.id]
                    break
                }
                chain.append(resource.id)
                if let reference = resource.reference, archive.hasContent(reference.path),
                   contentTypes.contains(resource.mediaType) || resource.mediaType.hasPrefix("image/") {
                    match = resource
                    break
                }
                candidate = resource.fallbackID.flatMap { resources[$0] }
            }
            if let match { for id in chain { matches[id] = match } }
        }
        return matches
    }

    private static func xml(_ path: String, in archive: ReaderEPUBArchive) throws -> EPUBXML.Node? {
        guard let data = try archive.data(for: path) else { return nil }
        return try EPUBXML.read(data)
    }

    private static func checkEncryption(_ data: Data) throws {
        let fonts: Set<String> = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
        let root = try EPUBXML.read(data)
        if root.firstDescendant(where: { node in
            node.name == "EncryptionMethod" && !fonts.contains(node.attributes["Algorithm"] ?? "")
        }) != nil {
            throw ReaderEPUBError.protectedBook
        }
    }

    private static func tokens(_ value: String?) -> Set<String> {
        Set((value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func htmlNavigation(_ type: String, in document: EPUBXML.Node, from path: String) -> [NavigationItem] {
        let navigation = document.firstDescendant { node in
            node.name == "nav" && tokens(node.attributes["{http://www.idpf.org/2007/ops}type"]).contains(type)
        }
        guard let list = navigation?.child("ol") else { return [] }
        return navItems(list, from: path)
    }

    private static func navItems(_ list: EPUBXML.Node, from path: String) -> [NavigationItem] {
        list.children.filter { $0.name == "li" }.compactMap { item in
            let link = item.children.first { $0.name == "a" || $0.name == "span" }
            let children = item.child("ol").map { navItems($0, from: path) } ?? []
            guard let title = link?.label else { return children.isEmpty ? nil : .init(title: "", target: nil, children: children) }
            let target = link?.attributes["href"].flatMap { ReaderEPUBReference(href: $0, from: path) }
            return .init(title: title, target: target, children: children)
        }
    }

    private static func ncxItems(_ list: EPUBXML.Node, childName: String, from path: String) -> [NavigationItem] {
        list.children.filter { $0.name == childName }.compactMap { item in
            let children = ncxItems(item, childName: childName, from: path)
            let target = item.child("content")?.attributes["src"].flatMap { ReaderEPUBReference(href: $0, from: path) }
            let title = item.child("navLabel")?.child("text")?.label ?? ""
            guard !title.isEmpty || target != nil || !children.isEmpty else { return nil }
            return .init(title: title, target: target, children: children)
        }
    }
}

private final class EPUBXML: NSObject, XMLParserDelegate {
    final class Node {
        enum Content {
            case text(String)
            case element(Node)
        }

        let name: String
        let namespace: String?
        let attributes: [String: String]
        var content: [Content] = []

        init(_ name: String, namespace: String?, attributes: [String: String]) {
            self.name = name
            self.namespace = namespace
            self.attributes = attributes
        }

        var children: [Node] {
            content.compactMap { if case let .element(node) = $0 { node } else { nil } }
        }

        var label: String? {
            var raw = ""
            appendText(to: &raw)
            let normalized = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        private func appendText(to text: inout String) {
            if name == "img", let alternative = attributes["alt"] {
                text += alternative
                return
            }
            for item in content {
                switch item {
                case .text(let value): text += value
                case .element(let node): node.appendText(to: &text)
                }
            }
        }

        func child(_ name: String, namespace: String? = nil) -> Node? {
            children.first { $0.name == name && (namespace == nil || $0.namespace == namespace) }
        }

        func firstDescendant(where predicate: (Node) -> Bool) -> Node? {
            if predicate(self) { return self }
            for child in children {
                if let match = child.firstDescendant(where: predicate) { return match }
            }
            return nil
        }
    }

    private var root: Node?
    private var stack: [Node] = []
    private var namespaces: [String: [String]] = [:]
    private var count = 0
    private var exceededLimit = false

    static func read(_ data: Data) throws -> Node {
        let parser = XMLParser(data: data)
        let delegate = EPUBXML()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.externalEntityResolvingPolicy = .never
        let success = parser.parse()
        try Task.checkCancellation()
        if delegate.exceededLimit { throw ReaderEPUBError.resourceLimit }
        guard success, let root = delegate.root else { throw ReaderEPUBError.invalidPackage }
        return root
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        namespaces[prefix, default: []].append(namespaceURI)
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        _ = namespaces[prefix]?.popLast()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        count += 1
        exceededLimit = exceededLimit || count > 100_000 || stack.count >= 128
        guard !exceededLimit, !Task.isCancelled else { parser.abortParsing(); return }
        var attributes = attributeDict
        for (key, value) in attributeDict {
            let parts = key.split(separator: ":", maxSplits: 1)
            if parts.count == 2, let namespace = namespaces[String(parts[0])]?.last {
                attributes["{\(namespace)}\(parts[1])"] = value
            }
        }
        let node = Node(elementName, namespace: namespaceURI, attributes: attributes)
        if let parent = stack.last { parent.content.append(.element(node)) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.content.append(.text(string))
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { stack.last?.content.append(.text(text)) }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }
}
