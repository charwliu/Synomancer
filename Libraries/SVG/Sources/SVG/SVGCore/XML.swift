import Foundation
import GraphicsCore
import CSS

struct Element: Sendable {
    let name: String
    let namespace: String?
    let attributes: [String: String]
    let qualified: [String: [String: String]]
    let parent: Int?
    let key: String
    var arcInteriors = Set<Int>()
    var geometry: [PathElement2D]?
    var children: [Int] = []
    // The offsets partition direct text before, between and after child elements.
    var childOffsets: [Int] = []
    var text = ""

    var href: String? { attributes["href"] ?? qualified["http://www.w3.org/1999/xlink"]?["href"] }
}

struct Tree: CSSElementTree {
    let nodes: [Element]
    let root: Int
    func name(_ id: Int) -> (namespace: String?, local: String) { (nodes[id].namespace, nodes[id].name) }
    func parent(_ id: Int) -> Int? { id == root ? nil : nodes[id].parent }
    func children(_ id: Int) -> [Int] { nodes[id].children }
    func attribute(_ local: String, namespace: String?, of id: Int) -> String? {
        guard let namespace else { return nodes[id].attributes[local] }
        if namespace == "*" {
            return nodes[id].qualified.keys.sorted().lazy.compactMap { nodes[id].qualified[$0]?[local] }.first
        }
        return nodes[id].qualified[namespace]?[local]
    }
    func presentation(_ id: Int) -> [String: String] {
        nodes[id].attributes.filter { Self.properties.contains($0.key) }
    }

    private static let properties: Set<String> = [
        "display", "visibility", "pointer-events", "color", "opacity", "fill", "fill-opacity", "fill-rule",
        "stroke", "stroke-width", "stroke-opacity", "stroke-linejoin", "stroke-linecap", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "vector-effect", "transform", "font-size", "font-family",
        "white-space", "writing-mode", "font-weight", "font-style", "text-anchor",
        "text-decoration", "text-decoration-line", "text-decoration-style", "text-decoration-color",
        "text-decoration-thickness", "text-underline-offset", "mask", "filter", "clip-path", "marker-start", "marker-mid",
        "marker", "clip-rule", "mask-type", "overflow", "stop-color", "stop-opacity", "offset", "color-interpolation",
        "marker-end", "paint-order", "x", "y", "width", "height", "rx", "ry", "r", "cx", "cy"
    ]
}

final class XMLReader: NSObject, XMLParserDelegate {
    private let limits: SVGLimits
    private var segments = 500_000
    private var stack: [Int] = []
    private var bindings: [String: [String]] = ["xml": ["http://www.w3.org/XML/1998/namespace"]]
    private var failure: Error?
    private(set) var nodes: [Element] = []
    private(set) var ids: [String: Int] = [:]

    init(_ limits: SVGLimits) { self.limits = limits }

    func read(_ data: Data) throws {
        try Task.checkCancellation()
        guard data.count <= limits.inputBytes else { throw SVGError.limitExceeded }
        guard let xml = String(data: data, encoding: .utf8), !data.contains(0),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw SVGError.invalidDocument }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        let success = parser.parse()
        if let failure { throw failure }
        guard success, parser.parserError == nil, stack.isEmpty, nodes.first?.name == "svg"
        else { throw SVGError.invalidDocument }
    }

    private func stop(_ parser: XMLParser, _ error: Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
        bindings[prefix, default: []].append(uri)
    }
    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        _ = bindings[prefix]?.popLast()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if Task.isCancelled { return stop(parser, CancellationError()) }
        guard stack.count < limits.depth, nodes.count < limits.visits, attributes.count <= 4096
        else { return stop(parser, SVGError.limitExceeded) }
        let namespace = namespaceURI == "" ? nil : namespaceURI
        guard namespace == nil || namespace == "http://www.w3.org/2000/svg" else {
            return stop(parser, SVGError.unsupported(namespace ?? name))
        }
        guard !["script", "foreignobject", "animate", "animatemotion", "animatecolor", "animatetransform",
                "set", "discard"].contains(name.lowercased()) else { return stop(parser, SVGError.forbiddenResource) }
        var plain: [String: String] = [:], qualified: [String: [String: String]] = [:]
        for (key, value) in attributes {
            let parts = key.split(separator: ":", maxSplits: 1)
            guard let local = parts.last, !local.lowercased().hasPrefix("on") else {
                return stop(parser, SVGError.forbiddenResource)
            }
            if parts.count == 2 {
                guard let uri = parts[0] == "xml" ? "http://www.w3.org/XML/1998/namespace" : bindings[String(parts[0])]?.last else { return stop(parser, SVGError.invalidDocument) }
                qualified[uri, default: [:]][String(local)] = value
            } else { plain[key] = value }
        }
        let index = nodes.count
        if let id = plain["id"] {
            guard !id.isEmpty, !id.hasPrefix("/"), ids.updateValue(index, forKey: id) == nil else { return stop(parser, SVGError.invalidDocument) }
        }
        let path = stack.last.map { nodes[$0].key + "/" + String(nodes[$0].children.count) } ?? "/0"
        var node = Element(name: name, namespace: namespace, attributes: plain, qualified: qualified,
                           parent: stack.last, key: path)
        do {
            node.geometry = try node.fixedPath(limit: segments)
            segments -= node.geometry?.count ?? 0
            guard segments >= 0 else { throw SVGError.limitExceeded }
        } catch { return stop(parser, error) }
        if let parent = stack.last {
            let offset = nodes[parent].text.utf8.count
            nodes[parent].childOffsets.append(offset)
            nodes[parent].children.append(index)
        }
        nodes.append(node)
        stack.append(index)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let id = stack.last { nodes[id].text += string }
    }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }
    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        stop(parser, SVGError.forbiddenResource)
    }
}
