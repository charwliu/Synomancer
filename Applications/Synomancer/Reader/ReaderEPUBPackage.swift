import CryptoKit
import Foundation

/// The original resource path and fragment are shared by the spine, navigation and future locators.
struct ReaderEPUBReference: Hashable, Sendable {
    let path: String
    let fragment: String?
    let sourceByte: Int?

    init(path: String, fragment: String? = nil, sourceByte: Int? = nil) {
        self.path = path
        self.fragment = fragment
        self.sourceByte = sourceByte
    }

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
        sourceByte = nil
    }
}

protocol ReaderReflowPublication: Sendable {
    var spine: [ReaderEPUBPackage.SpineItem] { get }
    var language: String? { get }
    var readingDirection: String? { get }
    var layout: String? { get }
    var supportsFixedSpreads: Bool { get }

    func contentResource(for item: ReaderEPUBPackage.SpineItem) -> ReaderEPUBPackage.Resource?
    func isSVGImage(_ reference: ReaderEPUBReference) -> Bool
    func data(for reference: ReaderEPUBReference, limit: Int) throws -> Data?
    func fontData(for reference: ReaderEPUBReference, limit: Int) throws -> Data?
    func styleResource(_ href: String, from source: String) -> ReaderEPUBReference?
    func stylesheet(for reference: ReaderEPUBReference, limit: Int) throws -> String?
    func chapter(at index: Int) throws -> ReaderEPUBChapter
    func navigation() throws -> ReaderEPUBPackage.Navigation
    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread]
}

extension ReaderReflowPublication {
    func isSVGImage(_ reference: ReaderEPUBReference) -> Bool {
        reference.path.lowercased().hasSuffix(".svg")
    }
    var supportsFixedSpreads: Bool { false }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] { [:] }

    func data(for reference: ReaderEPUBReference) throws -> Data? {
        try data(for: reference, limit: ReaderEPUBArchive.resourceLimit)
    }

    func fontData(for reference: ReaderEPUBReference, limit: Int) throws -> Data? { nil }

    func styleResource(_ href: String, from source: String) -> ReaderEPUBReference? {
        ReaderEPUBReference(href: href, from: source)
    }

    func stylesheet(for reference: ReaderEPUBReference, limit: Int) throws -> String? {
        try data(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }
}

struct ReaderEPUBPackage: ReaderReflowPublication {
    static func openReflow(file: URL, format: ReaderFormat) throws -> any ReaderReflowPublication {
        switch format {
        case .epub: return try ReaderEPUBPackage(file: file)
        case .mobi, .azw3:
            return try openKindle(ReaderKindleFile(file: file))
        case .pdf: throw ReaderFailure.invalidFormat
        }
    }

    static func openKindle(_ book: ReaderKindleFile) throws -> any ReaderReflowPublication {
        if book.usesKF8 { return try ReaderKF8ReflowPublication(file: book) }
        return try ReaderMOBI6Publication(file: book)
    }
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
        let cfiSteps: [ReaderEPUBCFI.Step]
        let isLinear: Bool
        let properties: Set<String>

        var fixedLocationID: String { "epub-spine:" + cfiSteps.map { String($0.index) }.joined(separator: "/") }

        static func kindle(index: Int, id: String, mediaType: String, isLinear: Bool, properties: Set<String> = []) -> SpineItem {
            let resource = Resource(id: id, reference: ReaderEPUBReference(path: String(index)),
                                    mediaType: mediaType, properties: [], fallbackID: nil)
            // Old Kindle readers also used the section number in these virtual CFI steps.
            let steps = [ReaderEPUBCFI.Step(index: 6, id: nil), ReaderEPUBCFI.Step(index: (index + 1) * 2, id: nil)]
            return SpineItem(resource: resource, elementID: nil, cfiSteps: steps, isLinear: isLinear, properties: properties)
        }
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
    var supportsFixedSpreads: Bool { true }
    let spread: String?
    let cover: ReaderEPUBReference?

    private let archive: ReaderEPUBArchive
    private let svgImagePaths: Set<String>
    private let spineContent: [String: Resource]
    private let navigationPath: String?
    private let ncxPath: String?
    private let legacyFixedLayout: Bool
    private let fontPaths: Set<String>
    private let obfuscatedFonts: [String: FontObfuscation]
    private let fontKeys: [FontObfuscation: [UInt8]]

    init(file: URL) throws {
        let archive = try ReaderEPUBArchive(file: file)
        let mediaType = Data("application/epub+zip".utf8)
        guard try archive.data(for: "mimetype", limit: mediaType.count) == mediaType else {
            throw ReaderEPUBError.invalidPackage
        }
        let obfuscatedFonts = try archive.data(for: "META-INF/encryption.xml").map(Self.fontObfuscation) ?? [:]
        guard let container = try Self.xml("META-INF/container.xml", in: archive), container.name == "container",
              let rootfile = container.child("rootfiles")?.children.first(where: {
                  $0.name == "rootfile" && $0.attributes["media-type"] == "application/oebps-package+xml"
              }), let fullPath = rootfile.attributes["full-path"],
              let path = ReaderEPUBReference(href: fullPath, from: "").map(\.path),
              let package = try Self.xml(path, in: archive), package.name == "package",
              let manifest = package.child("manifest"),
              let spineIndex = package.children.firstIndex(where: { $0.name == "spine" }) else {
            throw ReaderEPUBError.invalidPackage
        }
        let spine = package.children[spineIndex]
        let spineStep = ReaderEPUBCFI.Step(index: (spineIndex + 1) * 2, id: spine.attributes["id"])
        self.archive = archive
        self.path = path.precomposedStringWithCanonicalMapping
        self.version = package.attributes["version"]

        let metadata = package.child("metadata")
        let identifiers = metadata?.children.filter { $0.name == "identifier" && $0.namespace == Self.dublinCore } ?? []
        let identifier = package.attributes["unique-identifier"].flatMap { id in
            identifiers.first { $0.attributes["id"] == id }?.rawText
        }
        self.fontKeys = obfuscatedFonts.isEmpty ? [:] : Self.obfuscationKeys(identifier, candidates: identifiers.map(\.rawText))
        self.obfuscatedFonts = obfuscatedFonts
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
        self.spread = metadata?.children.first { $0.name == "meta" && $0.attributes["property"] == "rendition:spread" }?.label
        self.legacyFixedLayout = ["com.apple.ibooks.display-options.xml", "com.kobobooks.display-options.xml"].contains { name in
            guard let options = try? Self.xml("META-INF/\(name)", in: archive) else { return false }
            return options.firstDescendant { node in
                node.name == "option" && node.attributes["name"] == "fixed-layout" && node.label == "true"
            } != nil
        }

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
        self.fontPaths = Set(resources.values.compactMap { resource in
            guard let path = resource.reference?.path else { return nil }
            let mediaType = resource.mediaType.lowercased()
            if Self.fontMediaTypes.contains(mediaType) { return path }
            let suffix = (path as NSString).pathExtension.lowercased()
            return mediaType == "application/octet-stream" && Self.fontExtensions.contains(suffix) ? path : nil
        })
        let protectedPaths = Set(resources.values.compactMap { $0.reference?.path }).subtracting(fontPaths)
        guard protectedPaths.isDisjoint(with: obfuscatedFonts.keys) else { throw ReaderEPUBError.protectedBook }
        self.navigationPath = nav
        self.ncxPath = spine.attributes["toc"].flatMap { resources[$0]?.reference?.path } ?? ncx
        self.cover = cover ?? legacyCoverID.flatMap { resources[$0]?.reference }
        self.readingDirection = spine.attributes["page-progression-direction"]
        self.spine = try spine.children.enumerated().compactMap { index, item in
            guard item.name == "itemref" else { return nil }
            guard let id = item.attributes["idref"], let resource = resources[id] else {
                throw ReaderEPUBError.invalidPackage
            }
            let elementID = item.attributes["id"]
            let step = ReaderEPUBCFI.Step(index: (index + 1) * 2, id: elementID)
            return SpineItem(resource: resource, elementID: elementID, cfiSteps: [spineStep, step],
                             isLinear: item.attributes["linear"] != "no",
                             properties: Self.tokens(item.attributes["properties"]))
        }
        guard !self.spine.isEmpty else { throw ReaderEPUBError.invalidPackage }
        self.spineContent = try Self.resolveSpineContent(self.spine, resources: resources, in: archive)
        svgImagePaths = Set(resources.values.filter { $0.mediaType == "image/svg+xml" }.compactMap { $0.reference?.path })
    }

    func data(for reference: ReaderEPUBReference, limit: Int = ReaderEPUBArchive.resourceLimit) throws -> Data? {
        try archive.data(for: reference.path, limit: limit)
    }

    func isSVGImage(_ reference: ReaderEPUBReference) -> Bool {
        svgImagePaths.contains(reference.path) || reference.path.lowercased().hasSuffix(".svg")
    }

    func fontData(for reference: ReaderEPUBReference, limit: Int) throws -> Data? {
        guard fontPaths.contains(reference.path), var data = try archive.data(for: reference.path, limit: limit) else { return nil }
        guard let scheme = obfuscatedFonts[reference.path] else { return data }
        guard let key = fontKeys[scheme] else { return nil }
        let count = min(data.count, scheme.prefixLength)
        for index in 0..<count { data[index] ^= key[index % key.count] }
        return data
    }

    func contentResource(for item: SpineItem) -> Resource? {
        spineContent[item.resource.id]
    }

    func isFixedLayout(_ item: SpineItem) -> Bool {
        if item.properties.contains("rendition:layout-reflowable") { return false }
        if item.properties.contains("rendition:layout-pre-paginated") { return true }
        return layout == "pre-paginated" || (layout == nil && legacyFixedLayout)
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

    private static func xml(_ path: String, in archive: ReaderEPUBArchive) throws -> ReaderEPUBMarkup.Node? {
        guard let data = try archive.data(for: path) else { return nil }
        return try ReaderEPUBMarkup.read(data)
    }

    private enum FontObfuscation: String, Sendable {
        case idpf = "http://www.idpf.org/2008/embedding"
        case adobe = "http://ns.adobe.com/pdf/enc#RC"

        var prefixLength: Int { self == .idpf ? 1040 : 1024 }
    }

    private static let fontMediaTypes: Set<String> = ["font/ttf", "font/otf", "font/collection", "font/woff", "font/woff2",
        "application/font-sfnt", "application/font-woff", "application/vnd.ms-opentype", "application/x-font-otf",
        "application/x-font-ttf", "application/x-font-truetype", "application/x-font-opentype", "application/x-font-woff"]
    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc", "otc", "woff", "woff2"]

    private static func fontObfuscation(_ data: Data) throws -> [String: FontObfuscation] {
        let root = try ReaderEPUBMarkup.read(data)
        if root.firstDescendant(where: { $0.name == "EncryptionMethod" && FontObfuscation(rawValue: $0.attributes["Algorithm"] ?? "") == nil }) != nil {
            throw ReaderEPUBError.protectedBook
        }
        var result: [String: FontObfuscation] = [:]
        for entry in root.children where entry.name == "EncryptedData" {
            guard let method = entry.child("EncryptionMethod")?.attributes["Algorithm"],
                  let scheme = FontObfuscation(rawValue: method),
                  let uri = entry.child("CipherData")?.child("CipherReference")?.attributes["URI"],
                  let reference = ReaderEPUBReference(href: uri, from: ""), reference.fragment == nil,
                  result.updateValue(scheme, forKey: reference.path) == nil else { throw ReaderEPUBError.protectedBook }
        }
        return result
    }

    private static func obfuscationKeys(_ identifier: String?, candidates: [String]) -> [FontObfuscation: [UInt8]] {
        var keys: [FontObfuscation: [UInt8]] = [:]
        if let identifier {
            let bytes = identifier.utf8.filter { ![0x09, 0x0a, 0x0d, 0x20].contains($0) }
            if !bytes.isEmpty { keys[.idpf] = Array(Insecure.SHA1.hash(data: Data(bytes))) }
        }
        for candidate in [identifier].compactMap({ $0 }) + candidates {
            let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if let uuid = UUID(uuidString: value.hasPrefix("urn:uuid:") ? String(value.dropFirst(9)) : value) {
                keys[.adobe] = withUnsafeBytes(of: uuid.uuid) { Array($0) }
                break
            }
        }
        return keys
    }

    private static func tokens(_ value: String?) -> Set<String> {
        Set((value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func htmlNavigation(_ type: String, in document: ReaderEPUBMarkup.Node, from path: String) -> [NavigationItem] {
        let navigation = document.firstDescendant { node in
            node.name == "nav" && tokens(node.attributes["{http://www.idpf.org/2007/ops}type"]).contains(type)
        }
        guard let list = navigation?.child("ol") else { return [] }
        return navItems(list, from: path)
    }

    private static func navItems(_ list: ReaderEPUBMarkup.Node, from path: String) -> [NavigationItem] {
        list.children.filter { $0.name == "li" }.compactMap { item in
            let link = item.children.first { $0.name == "a" || $0.name == "span" }
            let children = item.child("ol").map { navItems($0, from: path) } ?? []
            guard let title = link?.label else { return children.isEmpty ? nil : .init(title: "", target: nil, children: children) }
            let target = link?.attributes["href"].flatMap { ReaderEPUBReference(href: $0, from: path) }
            return .init(title: title, target: target, children: children)
        }
    }

    private static func ncxItems(_ list: ReaderEPUBMarkup.Node, childName: String, from path: String) -> [NavigationItem] {
        list.children.filter { $0.name == childName }.compactMap { item in
            let children = ncxItems(item, childName: childName, from: path)
            let target = item.child("content")?.attributes["src"].flatMap { ReaderEPUBReference(href: $0, from: path) }
            let title = item.child("navLabel")?.child("text")?.label ?? ""
            guard !title.isEmpty || target != nil || !children.isEmpty else { return nil }
            return .init(title: title, target: target, children: children)
        }
    }
}
