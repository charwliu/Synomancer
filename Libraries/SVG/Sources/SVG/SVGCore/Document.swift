import Foundation
import GraphicsCore
@_spi(Parsing) import CSS

public struct SVGDocument: Sendable {
    let nodes: [Element]
    let ids: [String: Int]
    let source: String
    let limits: SVGLimits
    let styles: [(media: String?, sheet: CSSSheet)]
    private let links: [SVGReference]
    private let intrinsic: Size2D?
    public var references: [SVGReference] { links }
    public var intrinsicSize: Size2D? { intrinsic }

    public init(data: Data, source: String, limits: SVGLimits) throws {
        let reader = XMLReader(limits)
        try reader.read(data)
        self.source = source
        self.limits = limits
        nodes = reader.nodes
        ids = reader.ids
        var links: [SVGReference] = [], styles: [(media: String?, sheet: CSSSheet)] = []
        var seen: Set<String> = []
        func collect(_ raw: String) throws {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.hasPrefix("#"), seen.insert(value).inserted else { return }
            guard !value.hasPrefix("/"), !value.contains("\\"), !value.contains(":"),
                  value.unicodeScalars.allSatisfy({ $0.value >= 32 }) else { throw SVGError.forbiddenResource }
            guard links.count < limits.visits else { throw SVGError.limitExceeded }
            links.append(.init(base: source, reference: value))
        }
        // Discover author URLs for host prefetch only. Quoted strings and comments
        // are not references, and local fragments stay inside this document.
        func collectCSS(_ css: String) throws {
            let text = CSSSyntax.withoutComments(css)
            var rest = text[...]
            while let first = rest.first {
                if first == "'" || first == "\"" {
                    rest = rest.dropFirst()
                    while let ch = rest.first {
                        rest = rest.dropFirst()
                        if ch == "\\" { rest = rest.dropFirst() }
                        else if ch == first { break }
                    }
                } else if (first == "u" || first == "U"), let ref = CSSSyntax.address(rest, quoted: false) {
                    try collect(ref.url)
                    rest = ref.rest
                } else { rest = rest.dropFirst() }
            }
        }
        for node in reader.nodes {
            try Task.checkCancellation()
            if node.name != "a", let href = node.href {
                if node.name == "image", href.prefix(5).lowercased() == "data:" {
                    guard embeddedType(href) != nil else { throw SVGError.forbiddenResource }
                } else { try collect(href) }
            }
            if let inline = node.attributes["style"] { try collectCSS(inline) }
            if node.name == "style" {
                guard styles.count < 256 else { throw SVGError.limitExceeded }
                let sheet = try CSSSheet(node.text, source: source)
                for entry in sheet.imports { try collect(entry.reference) }
                try collectCSS(node.text)
                styles.append((node.attributes["media"], sheet))
            }
            for key in ["fill", "stroke", "clip-path", "mask", "filter", "marker", "marker-start", "marker-mid", "marker-end"] {
                if let value = node.attributes[key], let ref = CSSSyntax.address(value[...], quoted: false) {
                    try collect(ref.url)
                }
            }
        }
        self.styles = styles
        self.links = links
        let a = reader.nodes[0].attributes
        let box = try svgViewBox(a["viewBox"])
        let base = box?.size ?? Size2D(width: 300, height: 150)
        func absolute(_ value: String?, _ basis: Double) throws -> Double? {
            guard let value, !value.contains("%"), value != "auto" else { return nil }
            return try svgLength(value, basis: basis, viewport: base)
        }
        let w = try absolute(a["width"], base.width), h = try absolute(a["height"], base.height)
        if w == nil, h == nil, box == nil {
            intrinsic = nil
        } else {
            let width = w ?? (box == nil ? base.width : (h ?? base.height) * (base.width / base.height))
            let height = h ?? (box == nil ? base.height : (w ?? base.width) * (base.height / base.width))
            intrinsic = try Size2D(width: width, height: height).checked()
        }
    }

    public func scene(viewport: Size2D? = nil, sheets: [CSSSheet] = [],
        inherited: CSSComputedStyle? = nil, resources: [String: SVGResource] = [:],
        text: (any SVGTextProvider)? = nil) throws -> SVGScene {
        try Task.checkCancellation()
        let size = try (viewport ?? intrinsic ?? Size2D(width: 300, height: 150)).checked()
        guard sheets.count <= 256 - styles.count else { throw SVGError.limitExceeded }
        let media = CSSSyntax.Media(viewport: size)
        let active = styles.filter { media.matches($0.media) }.map(\.sheet)
        do {
            let resolved = try resolvedSheets(sheets + active, resources: resources)
            let cascade = try CSSCascade(sheets: resolved, profile: .svg, viewport: size)
            let builder = SceneBuilder(document: self, cascade: cascade, viewport: size, inherited: inherited, text: text, resources: resources)
            return try builder.build()
        } catch CSSError.limitExceeded { throw SVGError.limitExceeded }
        catch ResourceError.limitExceeded { throw SVGError.limitExceeded }
        catch is GraphicsValueError { throw SVGError.invalidGeometry }
    }
}
