import Foundation
import CoreGraphics

/// A single, immutable viewport. Create a new document for a percentage reflow.
public struct SVGDocument: MVGDocument, MVGPage {
    public let pageCount = 1
    public var bounds: CGRect { list.bounds }
    private let list: DisplayList

    public init(data: Data, viewport: CGSize? = nil) throws {
        let xml = SVGReader()
        let root = try xml.read(data)
        let a = root.attributes
        let box = try svgViewBox(a["viewBox"])
        let base = box?.size ?? CGSize(width: 300, height: 150)
        var size = try viewport ?? CGSize(width: svgLength(a["width"], base.width, base.width),
                                          height: svgLength(a["height"], base.height, base.height))
        if viewport == nil, box != nil {
            if a["width"] == nil, a["height"] != nil { size.width = size.height * (base.width / base.height) }
            if a["height"] == nil, a["width"] != nil { size.height = size.width * (base.height / base.width) }
        }
        let bounds = CGRect(origin: .zero, size: size)
        guard bounds.validMVGRect else { throw MVGError.invalidGeometry }
        let renderer = try SVGRecording(bounds, user: box?.size ?? size, reader: xml)
        do {
            if let box {
                try renderer.recorder.concat(svgMapping(box, size, a["preserveAspectRatio"]))
            }
            try renderer.draw(root)
            list = try renderer.recorder.finish()
        } catch is VectorError { throw MVGError.invalidGeometry }
    }

    public func page(at index: Int) async throws -> any MVGPage {
        guard index == 0 else { throw MVGError.invalidResource }
        return self
    }

    public func displayList() async throws -> DisplayList { list }
}

func svgViewBox(_ raw: String?) throws -> CGRect? {
    try raw.map { raw -> CGRect in
        let v = try svgNumbers(raw)
        guard v.count == 4 else { throw MVGError.invalidGeometry }
        let rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        guard rect.validMVGRect else { throw MVGError.invalidGeometry }
        return rect
    }
}

func svgMapping(_ box: CGRect, _ size: CGSize, _ raw: String?) throws -> Matrix64 {
    let parts = (raw ?? "xMidYMid meet").split(whereSeparator: { $0.isWhitespace })
    guard let align = parts.first, parts.count <= 2,
          parts.count == 1 || parts[1] == "slice" || parts[1] == "meet" else { throw MVGError.invalidGeometry }
    var x = size.width / box.width, y = size.height / box.height
    var tx = 0.0, ty = 0.0
    if align != "none" {
        let fractions = ["Min": 0.0, "Mid": 0.5, "Max": 1.0]
        guard align.count == 8, align.first == "x", align.dropFirst(4).first == "Y",
              let fx = fractions[String(align.dropFirst().prefix(3))],
              let fy = fractions[String(align.suffix(3))] else { throw MVGError.invalidGeometry }
        x = parts.last == "slice" ? max(x, y) : min(x, y)
        y = x
        tx = (size.width - x * box.width) * fx
        ty = (size.height - y * box.height) * fy
    }
    return Matrix64(a: x, b: 0, c: 0, d: y, tx: tx - x * box.minX, ty: ty - y * box.minY)
}

typealias SVGAttributes = [String: String]

final class SVGNode {
    let name: String
    let attributes: SVGAttributes
    var children = [SVGNode]()
    var text = ""

    init(_ name: String, _ attributes: SVGAttributes) {
        self.name = name
        self.attributes = attributes
    }
}

final class SVGReader: NSObject, XMLParserDelegate {
    private var stack = [SVGNode]()
    private var root: SVGNode?
    private var failure: Error?
    private var count = 0
    var ids = [String: SVGNode]()
    var styles = [String]()

    func read(_ data: Data) throws -> SVGNode {
        try Task.checkCancellation()
        guard data.count <= 16 << 20 else { throw MVGError.capacityExceeded }
        guard let xml = String(data: data, encoding: .utf8), !xml.utf8.contains(0),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw MVGError.invalidResource }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        let success = parser.parse()
        if let failure { throw failure }
        guard success, parser.parserError == nil, stack.isEmpty, let root, root.name == "svg" else {
            throw MVGError.invalidResource
        }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes a: SVGAttributes) {
        count += 1
        guard stack.count < 96, count <= 100_000 else {
            failure = MVGError.capacityExceeded
            parser.abortParsing()
            return
        }
        if Task.isCancelled { failure = CancellationError(); parser.abortParsing(); return }
        guard name != "script", !a.keys.contains(where: { $0.lowercased().hasPrefix("on") }) else {
            failure = MVGError.unsupportedFeature
            parser.abortParsing()
            return
        }
        let node = SVGNode(name, a)
        if let id = a["id"], ids.updateValue(node, forKey: id) != nil {
            failure = MVGError.invalidResource
            parser.abortParsing()
            return
        }
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.text += String(decoding: data, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if let node = stack.popLast(), name == "style" { styles.append(node.text) }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        failure = MVGError.unsupportedFeature
        parser.abortParsing()
    }
}
