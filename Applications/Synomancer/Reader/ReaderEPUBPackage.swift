import CoreGraphics
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The original resource path and fragment are shared by the spine, navigation and future locators.
struct ReaderEPUBReference: Hashable, Sendable {
    struct InlineImage: Sendable {
        enum Format: String, Sendable {
            case png = "image/png", jpeg = "image/jpeg", gif = "image/gif", webP = "image/webp"
            case bmp = "image/bmp", tiff = "image/tiff", svg = "image/svg+xml"

            var imageType: UTType {
                switch self {
                case .png: .png
                case .jpeg: .jpeg
                case .gif: .gif
                case .webP: .webP
                case .bmp: .bmp
                case .tiff: .tiff
                case .svg: .svg
                }
            }

            var byteLimit: Int { (self == .svg ? 4 : 16) * 1024 * 1024 }
        }

        let format: Format
        let bytes: Data

        init?(url: String) {
            guard ReaderEPUBReference.isDataURL(url), let comma = url.firstIndex(of: ",") else { return nil }
            let header = url[url.index(url.startIndex, offsetBy: 5)..<comma]
            guard header.utf8.count <= 1024 else { return nil }
            let parameters = header.lowercased().split(separator: ";", omittingEmptySubsequences: false)
            guard let mediaType = parameters.first else { return nil }
            let type = mediaType == "image/jpg" ? "image/jpeg" : String(mediaType)
            guard let format = Format(rawValue: type) else { return nil }
            let base64 = parameters.last == "base64"
            let mediaParameters = parameters.dropFirst().dropLast(base64 ? 1 : 0)
            guard mediaParameters.allSatisfy({ $0.contains("=") }) else { return nil }
            let payload = url[url.index(after: comma)...]
            guard !payload.contains("#"),
                  let bytes = Self.decode(payload, base64: base64, limit: format.byteLimit),
                  !bytes.isEmpty else { return nil }
            self.format = format
            self.bytes = bytes
        }

        private static func decode(_ payload: Substring, base64: Bool, limit: Int) -> Data? {
            let maximum = base64 ? (limit + 2) / 3 * 4 : limit
            guard payload.utf8.count <= maximum * 3 else { return nil }
            var output = Data()
            output.reserveCapacity(min(payload.utf8.count, maximum))
            var iterator = payload.utf8.makeIterator()
            while let byte = iterator.next() {
                let decoded: UInt8
                if byte == 0x25 {
                    guard let high = iterator.next().flatMap(hex), let low = iterator.next().flatMap(hex) else { return nil }
                    decoded = high << 4 | low
                } else {
                    decoded = byte
                }
                if base64 && (decoded == 0x20 || (0x09...0x0D).contains(decoded)) { continue }
                guard output.count < maximum else { return nil }
                output.append(decoded)
            }
            guard base64 else { return output }
            if output.last != 0x3D, output.count % 4 != 0 {
                guard output.count % 4 != 1 else { return nil }
                output.append(contentsOf: repeatElement(0x3D, count: 4 - output.count % 4))
            }
            guard let data = Data(base64Encoded: output), data.count <= limit else { return nil }
            return data
        }

        private static func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
    }

    private static let inlineImagePrefix = "/data-image/"
    let path: String
    let fragment: String?
    let sourceByte: Int?
    let inlineImage: InlineImage?

    init(path: String, fragment: String? = nil, sourceByte: Int? = nil) {
        self.path = path
        self.fragment = fragment
        self.sourceByte = sourceByte
        inlineImage = nil
    }

    init?(inlineImageURL: String) {
        let url = inlineImageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let image = InlineImage(url: url) else { return nil }
        let digest = SHA256.hash(data: image.bytes).map { String(format: "%02x", $0) }.joined()
        // A leading slash distinguishes this key from paths in the publication archive.
        path = Self.inlineImagePrefix + digest + "/" + image.format.rawValue
        fragment = nil
        sourceByte = nil
        inlineImage = image
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.fragment == rhs.fragment && lhs.sourceByte == rhs.sourceByte
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(path)
        hasher.combine(fragment)
        hasher.combine(sourceByte)
    }

    // Archive paths cannot include NUL. Keep a decoded # in a filename distinct from a view fragment.
    var imageCacheKey: String { path + "\u{0}" + (fragment ?? "") }

    static func isDataURL(_ href: String) -> Bool {
        href.prefix(5).lowercased() == "data:"
    }

    static func isInlineImagePath(_ path: String) -> Bool {
        path.hasPrefix(inlineImagePrefix)
    }

    init?(href: String, from source: String) {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = link.first else { return nil }
        let address = first.prefix(while: { $0 != "?" })
        var fragment: String?
        if link.count == 2, !link[1].isEmpty {
            guard let decoded = link[1].removingPercentEncoding else { return nil }
            fragment = decoded
        }
        if Self.isInlineImagePath(source) {
            // Data URLs have no relative resource base. Only local SVG fragment references resolve.
            guard first.isEmpty, fragment != nil else { return nil }
            self.init(path: source, fragment: fragment)
            return
        }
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
        self.init(path: parts.joined(separator: "/").precomposedStringWithCanonicalMapping, fragment: fragment)
    }
}

/// A page-relative spatial media fragment from a book link.
struct ReaderEPUBPageRegion {
    private enum Shape {
        case rectangle(CGRect)
        case circle(center: CGPoint, radius: CGFloat)
        case polygon([CGPoint])
    }

    private let shape: Shape
    private let percentage: Bool

    init?(_ fragment: String) {
        guard let delimiter = fragment.firstIndex(of: "=") else { return nil }
        let selector = fragment[..<delimiter]
        guard ["xywh", "xyr", "xyn"].contains(selector) else { return nil }
        var values = fragment[fragment.index(after: delimiter)...]
        percentage = values.hasPrefix("percent:")
        if percentage { values = values.dropFirst(8) }
        else if values.hasPrefix("pixel:") { values = values.dropFirst(6) }
        let fields = values.split(separator: ",", omittingEmptySubsequences: false)
        switch selector {
        case "xywh": guard fields.count == 4 else { return nil }
        case "xyr": guard fields.count == 3 else { return nil }
        default: guard fields.count >= 6, fields.count.isMultiple(of: 2) else { return nil }
        }
        let numbers = fields.compactMap { [percentage] field -> Double? in
            let parts = percentage ? field.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false) : [field]
            guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            if percentage { return Double(field).flatMap { $0.isFinite ? $0 : nil } }
            return Int(field).map(Double.init)
        }
        // Some region indexes, including Haruko, write fractional percentages near the page edge.
        guard numbers.count == fields.count, !percentage || numbers.allSatisfy({ $0 <= 100 + 1e-9 }) else { return nil }
        switch selector {
        case "xywh":
            guard numbers[2] > 0, numbers[3] > 0 else { return nil }
            let rect = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            guard !percentage || (rect.maxX <= 100 + 1e-9 && rect.maxY <= 100 + 1e-9) else { return nil }
            shape = .rectangle(rect)
        case "xyr":
            guard numbers[2] > 0 else { return nil }
            shape = .circle(center: CGPoint(x: numbers[0], y: numbers[1]), radius: numbers[2])
        default:
            shape = .polygon(stride(from: 0, to: numbers.count, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) })
        }
    }

    static func svgElementID(_ fragment: String) -> String? {
        guard fragment.hasPrefix("id="), fragment.count > 3 else { return nil }
        return String(fragment.dropFirst(3))
    }

    static func isSelector(_ fragment: String) -> Bool {
        ["xywh=", "xyr=", "xyn=", "id="].contains { fragment.hasPrefix($0) }
    }

    func normalized(in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let extent = percentage ? CGSize(width: 100, height: 100) : size
        let page = CGRect(origin: .zero, size: extent)
        let region: CGRect
        switch shape {
        case .rectangle(let rect):
            region = rect
        case .circle(let center, let radius):
            // The percentage radius uses the page width, while the center's y uses the page height.
            let radiusY = percentage ? radius * size.width / size.height : radius
            let dx = max(0, (center.x - page.maxX) / radius)
            let dy = max(0, (center.y - page.maxY) / radiusY)
            guard dx * dx + dy * dy < 1 else { return nil }
            let reachX = radius * sqrt(1 - dy * dy)
            let reachY = radiusY * sqrt(1 - dx * dx)
            region = CGRect(x: center.x - reachX, y: center.y - reachY, width: 2 * reachX, height: 2 * reachY)
        case .polygon(let points):
            let polygon = CGMutablePath()
            polygon.addLines(between: points)
            polygon.closeSubpath()
            region = polygon.intersection(CGPath(rect: page, transform: nil)).boundingBoxOfPath
        }
        return Self.normalized(region, in: extent)
    }

    static func normalized(_ bounds: CGRect, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let rect = bounds.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty, !rect.isInfinite else { return nil }
        return CGRect(x: rect.minX / size.width, y: rect.minY / size.height, width: rect.width / size.width, height: rect.height / size.height)
    }

    static func center(of region: CGRect) -> ReaderPagePoint {
        ReaderPagePoint(x: region.midX, y: region.midY)
    }
}

/// Shares decoded CSS image URLs across elements using the same style rule.
final class ReaderEPUBInlineImageCache {
    private final class Entry {
        let reference: ReaderEPUBReference?

        init(_ reference: ReaderEPUBReference?) { self.reference = reference }
    }

    private let entries = NSCache<NSString, Entry>()

    init() {
        entries.countLimit = 64
        entries.totalCostLimit = 24 * 1024 * 1024
    }

    func reference(for url: String) -> ReaderEPUBReference? {
        let key = url as NSString
        if let cached = entries.object(forKey: key) { return cached.reference }
        let reference = ReaderEPUBReference(inlineImageURL: url)
        let cost = url.utf8.count + (reference?.inlineImage?.bytes.count ?? 0)
        entries.setObject(Entry(reference), forKey: key, cost: cost)
        return reference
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
        if let inlineImage = reference.inlineImage { return inlineImage.format == .svg }
        return reference.path.lowercased().hasSuffix(".svg")
    }
    var supportsFixedSpreads: Bool { false }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] { [:] }

    func data(for reference: ReaderEPUBReference) throws -> Data? {
        try data(for: reference, limit: ReaderEPUBArchive.resourceLimit)
    }

    func imageData(for reference: ReaderEPUBReference, limit: Int = ReaderEPUBArchive.resourceLimit) throws -> Data? {
        guard let image = reference.inlineImage else { return try data(for: reference, limit: limit) }
        guard image.bytes.count <= limit else { throw ReaderEPUBError.resourceLimit }
        return image.bytes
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
    let chapterOpenings = ReaderEPUBChapterOpenings()
    let parsedChapters = ReaderEPUBParsedChapters()
    let stylesheetCache = ReaderEPUBCSS.RuleCache()
    let decodedImages = ReaderEPUBDecodedImages()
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
        var companionTarget: ReaderEPUBReference?
        var panelLocator: ReaderEPUBPanelLocator?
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
    private let guideCover: ReaderEPUBReference?

    var coverReferences: [ReaderEPUBReference] {
        [cover, guideCover == cover ? nil : guideCover].compactMap { $0 }
    }

    private let archive: ReaderEPUBArchive
    private let svgImagePaths: Set<String>
    private let fallbackIDsByPath: [String: [String]]
    private let fallbackParents: [String: [String]]
    private var spineContent: [Int: Resource] = [:]
    private let navigationPath: String?
    private let dataNavigationPath: String?
    private let ncxPath: String?
    private let legacyFixedLayout: Bool
    private let renditionViewport: CGSize?
    private let spineViewports: [String: CGSize]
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
        var renditionViewport: CGSize?
        var spineViewports: [String: CGSize] = [:]
        for child in metadata?.children ?? [] where child.name == "meta" && child.attributes["property"] == "rendition:viewport" {
            guard let label = child.label, let size = ReaderEPUBFixedPage.viewportDimensions(label) else { continue }
            if let target = child.attributes["refines"] {
                guard let reference = ReaderEPUBReference(href: target, from: path), reference.path == path,
                      let id = reference.fragment else { continue }
                if spineViewports[id] == nil { spineViewports[id] = size }
            } else if renditionViewport == nil {
                renditionViewport = size
            }
        }
        self.renditionViewport = renditionViewport
        self.spineViewports = spineViewports
        self.legacyFixedLayout = ["com.apple.ibooks.display-options.xml", "com.kobobooks.display-options.xml"].contains { name in
            guard let options = try? Self.xml("META-INF/\(name)", in: archive) else { return false }
            return options.firstDescendant { node in
                node.name == "option" && node.attributes["name"] == "fixed-layout" && node.label == "true"
            } != nil
        }

        var resources: [String: Resource] = [:]
        var nav: String?
        var dataNav: String?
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
            if properties.contains("data-nav"), dataNav == nil { dataNav = target?.path }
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
        self.dataNavigationPath = dataNav
        self.ncxPath = spine.attributes["toc"].flatMap { resources[$0]?.reference?.path } ?? ncx
        self.cover = cover ?? legacyCoverID.flatMap { resources[$0]?.reference }
        self.guideCover = package.child("guide")?.children.lazy.compactMap { entry -> ReaderEPUBReference? in
            guard entry.name == "reference", entry.attributes["type"]?.lowercased() == "cover",
                  let href = entry.attributes["href"], let reference = ReaderEPUBReference(href: href, from: path),
                  resources.values.contains(where: { $0.reference?.path == reference.path }) else { return nil }
            return reference
        }.first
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
        svgImagePaths = Set(resources.values.filter { $0.mediaType == "image/svg+xml" }.compactMap { $0.reference?.path })
        var parents: [String: [String]] = [:]
        for resource in resources.values {
            if let fallback = resource.fallbackID, resources[fallback] != nil {
                parents[fallback, default: []].append(resource.id)
            }
        }
        fallbackParents = parents
        var targets: [String: [String]] = [:]
        for id in parents.keys {
            if let path = resources[id]?.reference?.path { targets[path, default: []].append(id) }
        }
        fallbackIDsByPath = targets
        spineContent = try resolveSpineContent()
    }

    // A cached chapter must not retain the package and its own cache through the lazy CFI loader.
    func sourceTextLoader(for reference: ReaderEPUBReference, mediaType: String) -> ReaderEPUBCFI.SourceText.Loader {
        .init { [archive] in
            guard let data = try archive.data(for: reference.path) else { throw ReaderEPUBError.invalidPackage }
            return try ReaderEPUBCFI.SourceText(ReaderEPUBMarkup.readChapter(data, mediaType: mediaType))
        }
    }

    func data(for reference: ReaderEPUBReference, limit: Int = ReaderEPUBArchive.resourceLimit) throws -> Data? {
        try archive.data(for: reference.path, limit: limit)
    }

    func isSVGImage(_ reference: ReaderEPUBReference) -> Bool {
        if let inlineImage = reference.inlineImage { return inlineImage.format == .svg }
        return svgImagePaths.contains(reference.path) || reference.path.lowercased().hasSuffix(".svg")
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
        item.cfiSteps.last.flatMap { spineContent[$0.index] }
    }

    func fallbackSourceIDs(for path: String) -> Set<String> {
        guard var pending = fallbackIDsByPath[path] else { return [] }
        var visited = Set(pending)
        while let target = pending.popLast() {
            for parent in fallbackParents[target] ?? [] where visited.insert(parent).inserted {
                pending.append(parent)
            }
        }
        return visited
    }

    func isFixedLayout(_ item: SpineItem) -> Bool {
        isFixedLayout(item, using: contentResource(for: item))
    }

    func isFixedLayout(_ item: SpineItem, using resource: Resource?) -> Bool {
        // Standalone SVG spine documents retain their graphics coordinate system.
        resource?.mediaType == "image/svg+xml" || declaredFixedLayout(item)
    }

    private func declaredFixedLayout(_ item: SpineItem) -> Bool {
        if item.properties.contains("rendition:layout-reflowable") { return false }
        if item.properties.contains("rendition:layout-pre-paginated") { return true }
        return layout == "pre-paginated" || (layout == nil && legacyFixedLayout)
    }

    func isFixedPage(_ item: SpineItem) -> Bool {
        if let mime = contentResource(for: item)?.mediaType, mime.hasPrefix("image/"), mime != "image/svg+xml" {
            return true
        }
        return isFixedLayout(item)
    }

    func fixedViewportFallback(for item: SpineItem) -> CGSize? {
        item.elementID.flatMap { spineViewports[$0] } ?? renditionViewport
    }

    struct Navigation: Sendable {
        struct RegionRoute: Sendable {
            let title: String?
            let items: [NavigationItem]
        }

        var contents: [NavigationItem] = []
        var pages: [NavigationItem] = []
        var regionRoutes: [RegionRoute] = []
    }

    func navigation() throws -> Navigation {
        try Task.checkCancellation()
        var result = Navigation()
        if let navigationPath, let document = try optionalNavigationDocument(at: navigationPath) {
            result.contents = Self.htmlNavigation("toc", in: document, from: navigationPath)
            result.pages = Self.htmlNavigation("page-list", in: document, from: navigationPath)
            result.regionRoutes = Self.regionRoutes(in: document, from: navigationPath)
        }
        if let dataNavigationPath, dataNavigationPath != navigationPath,
           let document = try optionalNavigationDocument(at: dataNavigationPath) {
            let routes = Self.regionRoutes(in: document, from: dataNavigationPath)
            if !routes.isEmpty { result.regionRoutes = routes }
        }
        if result.contents.isEmpty || result.pages.isEmpty,
           let ncxPath, let document = try optionalNavigationDocument(at: ncxPath) {
            if result.contents.isEmpty, let map = document.child("navMap") {
                result.contents = Self.ncxItems(map, childName: "navPoint", from: ncxPath)
            }
            if result.pages.isEmpty, let pages = document.child("pageList") {
                result.pages = Self.ncxItems(pages, childName: "pageTarget", from: ncxPath)
            }
        }
        return result
    }

    private func optionalNavigationDocument(at path: String) throws -> ReaderEPUBMarkup.Node? {
        do {
            return try Self.xml(path, in: archive)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A damaged optional index must not discard the lists supplied by the other index.
            try Task.checkCancellation()
            return nil
        }
    }

    private static let dublinCore = "http://purl.org/dc/elements/1.1/"
    private static let contentTypes: Set<String> = ["application/xhtml+xml", "text/html"]

    private struct SpineCandidate: Hashable {
        let id: String
        let fixed: Bool
        let width: CGFloat?
        let height: CGFloat?
    }

    private func resolveSpineContent() throws -> [Int: Resource] {
        var results: [Int: Resource] = [:]
        var matches: [SpineCandidate: Resource] = [:]
        var visited: Set<SpineCandidate> = []
        for (index, item) in spine.enumerated() {
            var candidate: Resource? = item.resource
            var chain: [SpineCandidate] = []
            var match: Resource?
            let viewport = fixedViewportFallback(for: item)
            let declaredFixed = declaredFixedLayout(item)
            while let resource = candidate {
                try Task.checkCancellation()
                let key = SpineCandidate(id: resource.id, fixed: declaredFixed, width: viewport?.width, height: viewport?.height)
                // A previously visited resource has either been resolved or is part of this chain.
                guard visited.insert(key).inserted else {
                    match = matches[key]
                    break
                }
                chain.append(key)
                let fallback = resource.fallbackID.flatMap { resources[$0] }
                if let reference = resource.reference, archive.hasContent(reference.path),
                   Self.contentTypes.contains(resource.mediaType) || resource.mediaType.hasPrefix("image/"),
                   fallback == nil || canRender(resource, at: index, reference: reference) {
                    match = resource
                    break
                }
                candidate = fallback
            }
            if let match, let position = item.cfiSteps.last?.index {
                for key in chain { matches[key] = match }
                results[position] = match
            }
        }
        try Task.checkCancellation()
        return results
    }

    private func canRender(_ resource: Resource, at index: Int, reference: ReaderEPUBReference) -> Bool {
        if resource.mediaType.hasPrefix("image/"), resource.mediaType != "image/svg+xml" {
            return ReaderEPUBLayout.isDecodableRasterImage(reference, in: self)
        }
        guard let chapter = try? chapter(at: index, using: resource) else { return false }
        return !chapter.fixedMarkup || ReaderEPUBLayout.supportsFixedMarkup(chapter, in: self)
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

    private static func isNavigation(_ node: ReaderEPUBMarkup.Node, type: String) -> Bool {
        node.name == "nav" && tokens(node.attributes["{http://www.idpf.org/2007/ops}type"]).contains(type)
    }

    private static func htmlNavigation(_ type: String, in document: ReaderEPUBMarkup.Node, from path: String) -> [NavigationItem] {
        guard let list = document.firstDescendant(where: { isNavigation($0, type: type) })?.child("ol") else { return [] }
        return navItems(list, from: path)
    }

    private static func regionRoutes(in document: ReaderEPUBMarkup.Node, from path: String) -> [Navigation.RegionRoute] {
        func reference(for link: ReaderEPUBMarkup.Node) -> ReaderEPUBReference? {
            guard let href = link.attributes["href"], let target = ReaderEPUBReference(href: href, from: path) else { return nil }
            if let fragment = target.fragment, ReaderEPUBPageRegion(fragment) == nil, ReaderEPUBPageRegion.svgElementID(fragment) == nil {
                return nil
            }
            return target
        }
        func items(in list: ReaderEPUBMarkup.Node, parent: [Int]) -> [NavigationItem] {
            list.children.filter { $0.name == "li" }.enumerated().compactMap { index, item in
                let indices = parent + [index]
                let link = item.child("a")
                let group = item.child("span")
                var target = link.flatMap(reference(for:))
                var companion: ReaderEPUBReference?
                if link == nil, let parts = group?.children.filter({ $0.name == "a" }), parts.count == 2,
                   let first = reference(for: parts[0]), let second = reference(for: parts[1]) {
                    target = first
                    companion = second
                }
                let children = item.child("ol").map { items(in: $0, parent: indices) } ?? []
                guard target != nil || !children.isEmpty else { return nil }
                let title = link?.label ?? link?.attributes["title"] ?? group?.label ?? item.attributes["title"]
                let ordinal = indices.dropFirst().map { String($0 + 1) }.joined(separator: ".")
                return NavigationItem(title: title ?? (parent.count == 1 ? String(appLocalized: "Panel \(index + 1)")
                    : String(appLocalized: "Region \(ordinal)")), target: target, children: children, companionTarget: companion,
                    panelLocator: ReaderEPUBPanelLocator(document: path, path: indices))
            }
        }
        var routes: [Navigation.RegionRoute] = []
        var routeIndex = 0
        func collect(_ node: ReaderEPUBMarkup.Node) {
            if isNavigation(node, type: "region-based") {
                let index = routeIndex
                routeIndex += 1
                guard let list = node.child("ol") else { return }
                let regions = items(in: list, parent: [index])
                guard !regions.isEmpty else { return }
                let title = node.attributes["title"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                routes.append(Navigation.RegionRoute(title: title?.isEmpty == false ? title : nil, items: regions))
                return
            }
            for child in node.children { collect(child) }
        }
        collect(document)
        return routes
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
