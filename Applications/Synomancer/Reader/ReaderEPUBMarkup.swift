import Foundation
import libxml2

final class ReaderEPUBMarkup: NSObject, XMLParserDelegate {
    static let svgNamespace = "http://www.w3.org/2000/svg"
    static let svgTextRoots: Set<String> = ["text", "flowroot"]
    static let svgFlowBlocks: Set<String> = ["flowdiv", "flowpara", "flowregionbreak"]
    static let svgFlowSpans: Set<String> = ["flowspan", "flowline"]
    static let svgFlowRegions: Set<String> = ["flowregion", "flowregionexclude"]

    struct StylesheetLink {
        let href: String
        let media: String?
    }

    final class Node {
        enum Content {
            case text(String)
            case element(Node)
        }

        let name: String
        let namespace: String?
        let attributes: [String: String]
        var content: [Content] = []
        fileprivate(set) var prologStylesheets: [StylesheetLink] = []

        init(_ name: String, namespace: String?, attributes: [String: String]) {
            self.name = name
            self.namespace = namespace
            self.attributes = attributes
        }

        var children: [Node] {
            content.compactMap { if case let .element(node) = $0 { node } else { nil } }
        }

        func appendText(_ value: String) {
            if case .text = content.last, case .text(var text) = content.removeLast() {
                text += value
                content.append(.text(text))
            } else {
                content.append(.text(value))
            }
        }

        var label: String? {
            let normalized = rawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        var rawText: String {
            var raw = ""
            appendText(to: &raw)
            return raw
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
    private var stylesheetInstructions: [String] = []
    private var stack: [Node] = []
    private var namespaces: [String: [String]] = [:]
    private var count = 0
    private var exceededLimit = false
    private var htmlParser: htmlParserCtxtPtr?

    static func read(_ data: Data) throws -> Node {
        let parser = XMLParser(data: data)
        let delegate = ReaderEPUBMarkup()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.externalEntityResolvingPolicy = .never
        let success = parser.parse()
        try Task.checkCancellation()
        if delegate.exceededLimit { throw ReaderEPUBError.resourceLimit }
        guard success, let root = delegate.root else { throw ReaderEPUBError.invalidPackage }
        if root.name == "svg", root.namespace == nil || root.namespace == svgNamespace {
            // XMLParser cannot parse a second document from within a delegate callback.
            root.prologStylesheets = delegate.stylesheetInstructions.compactMap(stylesheetLink)
        }
        return root
    }

    static func readChapter(_ data: Data, mediaType: String) throws -> Node {
        if mediaType != "text/html" {
            do { return try read(data) }
            catch ReaderEPUBError.invalidPackage where mediaType == "application/xhtml+xml" {
                // Older EPUBs can label HTML with unclosed tags or HTML entities as XHTML.
            }
        }
        return try readHTML(data)
    }

    private static func readHTML(_ data: Data) throws -> Node {
        let delegate = ReaderEPUBMarkup()
        var callbacks = htmlSAXHandler()
        callbacks.startElement = { context, name, values in
            guard let context, let name else { return }
            let builder = Unmanaged<ReaderEPUBMarkup>.fromOpaque(context).takeUnretainedValue()
            var attributes: [String: String] = [:]
            if let values {
                var index = 0
                while let key = values[index] {
                    let attribute = String(cString: key)
                    attributes[attribute] = values[index + 1].map { String(cString: $0) } ?? ""
                    index += 2
                }
            }
            if !builder.start(String(cString: name), namespace: nil, attributes: attributes), let parser = builder.htmlParser {
                xmlStopParser(parser)
            }
        }
        callbacks.endElement = { context, _ in
            guard let context else { return }
            _ = Unmanaged<ReaderEPUBMarkup>.fromOpaque(context).takeUnretainedValue().stack.popLast()
        }
        callbacks.characters = { context, bytes, count in
            guard let context, let bytes, count > 0 else { return }
            let value = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(count)), as: UTF8.self)
            Unmanaged<ReaderEPUBMarkup>.fromOpaque(context).takeUnretainedValue().stack.last?.appendText(value)
        }
        callbacks.cdataBlock = callbacks.characters
        let context = Unmanaged.passUnretained(delegate).toOpaque()
        let encoding = String(data: data, encoding: .utf8) == nil ? XML_CHAR_ENCODING_NONE : XML_CHAR_ENCODING_UTF8
        guard let parser = htmlCreatePushParserCtxt(&callbacks, context, nil, 0, nil, encoding) else {
            throw ReaderEPUBError.invalidPackage
        }
        delegate.htmlParser = parser
        defer {
            delegate.htmlParser = nil
            htmlFreeParserCtxt(parser)
        }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        _ = htmlCtxtUseOptions(parser, Int32(options))
        try data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: CChar.self)
            for offset in stride(from: 0, to: bytes.count, by: 32 * 1024) {
                try Task.checkCancellation()
                let size = min(32 * 1024, bytes.count - offset)
                _ = htmlParseChunk(parser, bytes.baseAddress?.advanced(by: offset), Int32(size), 0)
                if delegate.exceededLimit { throw ReaderEPUBError.resourceLimit }
            }
        }
        _ = htmlParseChunk(parser, nil, 0, 1)
        try Task.checkCancellation()
        if delegate.exceededLimit { throw ReaderEPUBError.resourceLimit }
        guard let root = delegate.root else { throw ReaderEPUBError.invalidPackage }
        // An HTML DOM has a head even when the source omits it. Keep the old reader's body step.
        if root.name == "html", root.child("body") != nil, root.child("head") == nil {
            root.content.insert(.element(Node("head", namespace: nil, attributes: [:])), at: 0)
        }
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
        var attributes = attributeDict
        for (key, value) in attributeDict {
            let parts = key.split(separator: ":", maxSplits: 1)
            if parts.count == 2, let namespace = namespaces[String(parts[0])]?.last ?? Self.predefinedNamespaces[String(parts[0])] {
                attributes["{\(namespace)}\(parts[1])"] = value
            }
        }
        if !start(elementName, namespace: namespaceURI, attributes: attributes) { parser.abortParsing() }
    }

    private static let predefinedNamespaces = ["xml": "http://www.w3.org/XML/1998/namespace"]

    private func start(_ name: String, namespace: String?, attributes: [String: String]) -> Bool {
        count += 1
        exceededLimit = exceededLimit || count > 100_000 || stack.count >= 128
        guard !exceededLimit, !Task.isCancelled else { return false }
        let node = Node(name, namespace: namespace, attributes: attributes)
        if let parent = stack.last { parent.content.append(.element(node)) } else { root = node }
        stack.append(node)
        return true
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        guard target == "xml-stylesheet", root == nil, stylesheetInstructions.count < 128,
              let data, data.utf8.count <= 8192, !Task.isCancelled else { return }
        stylesheetInstructions.append(data)
    }

    private static func stylesheetLink(_ data: String) -> StylesheetLink? {
        // XML attribute grammar also resolves predefined entities and numeric references.
        guard !data.contains("<"), let instruction = try? read(Data("<stylesheet \(data)/>".utf8)),
              let href = instruction.attributes["href"], !href.isEmpty,
              instruction.attributes["alternate"] == nil || instruction.attributes["alternate"] == "no"
        else { return nil }
        if let type = instruction.attributes["type"] {
            let mime = type.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespacesAndNewlines)
            guard mime.lowercased() == "text/css" else { return nil }
        }
        return StylesheetLink(href: href, media: instruction.attributes["media"])
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.appendText(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { stack.last?.appendText(text) }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }
}
