import CoreGraphics
import Foundation
import PDFObjectStore
import zlib

/// A document-level XMP packet. Keep unrelated RDF descriptions and localized
/// alternatives in their original namespaces, even when prefixes are nonstandard.
final class DocumentXMP: NSObject, XMLParserDelegate {
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let dc = "http://purl.org/dc/elements/1.1/"
    private static let pdf = "http://ns.adobe.com/pdf/1.3/"
    private static let xmp = "http://ns.adobe.com/xap/1.0/"
    private static let fields = [
        "Title": (dc, "title"), "Subject": (dc, "description"), "Author": (dc, "creator"),
        "Keywords": (dc, "subject"), "Creator": (xmp, "CreatorTool"), "Producer": (pdf, "Producer"),
        "CreationDate": (xmp, "CreateDate"), "ModDate": (xmp, "ModifyDate")
    ]

    private final class Node {
        let name: String
        var attributes: [String: String]
        let namespaces: [String: String]
        var children = [Node]()
        var text = ""
        init(_ name: String, _ attributes: [String: String] = [:], parent: Node? = nil) {
            self.name = name
            self.attributes = attributes
            var scope = parent?.namespaces ?? [:]
            for (key, value) in attributes {
                if key == "xmlns" { scope[""] = value }
                if key.hasPrefix("xmlns:") { scope[String(key.dropFirst(6))] = value }
            }
            namespaces = scope
        }

        func matches(_ field: (String, String), attribute: String? = nil) -> Bool {
            let parts = (attribute ?? name).split(separator: ":", maxSplits: 1)
            guard parts.last.map(String.init) == field.1 else { return false }
            if parts.count == 1 && attribute != nil { return false }
            return namespaces[parts.count == 2 ? String(parts[0]) : ""] == field.0
        }

        func attribute(_ field: (String, String)) -> String? {
            attributes.keys.first { matches(field, attribute: $0) }
        }

        func append(to xml: inout String) {
            guard !name.isEmpty else { xml += DocumentXMP.escape(text); return }
            xml += "<" + name
            for key in attributes.keys.sorted() {
                xml += " " + key + "=\"" + DocumentXMP.escape(attributes[key]!) + "\""
            }
            xml += ">"
            for child in children { child.append(to: &xml) }
            xml += "</" + name + ">"
        }
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\r", with: "&#13;").replacingOccurrences(of: "\n", with: "&#10;")
            .replacingOccurrences(of: "\t", with: "&#9;")
    }

    private var stack = [Node]()
    private var roots = [Node]()
    private var count = 0
    private var packetStart = ""
    private var packetEnd = ""
    private var rdf: Node!
    private var descriptions = [Node]()

    static func load(_ document: CGPDFDocument?, source: Data, store: PDFObjectStore? = nil) throws -> DocumentXMP? {
        guard let document, let catalog = document.catalog, has(catalog, "Metadata") else { return nil }
        defer { withExtendedLifetime(document) {} }
        guard let metadata = stream(catalog, "Metadata") else { throw PDFUnsupported("metadata stream") }
        guard let fields = CGPDFStreamGetDictionary(metadata), name(fields, "Filter") == "FlateDecode",
              !has(fields, "DecodeParms"), !document.isEncrypted else { return try DocumentXMP(decoded(metadata)) }
        // Some files advertise one Flate filter but store plaintext or two
        // layers. Inspect only the catalog metadata stream, never page content.
        let objects = try store ?? PDFObjectStore(source)
        let root = try require(objects.catalogReference)
        let ref = try require(objects.object(root).dictionary?["Metadata"]?.reference)
        let value = try objects.object(ref)
        var bytes = try require(objects.encodedStream(ref, value: value))
        for _ in 0..<2 {
            guard bytes.count > 1, bytes[0] & 15 == 8,
                  (Int(bytes[0]) * 256 + Int(bytes[1])).isMultiple(of: 31) else { break }
            var result = Data(count: 4 << 20)
            var length = uLongf(result.count)
            var consumed = uLong(bytes.count)
            let status = result.withUnsafeMutableBytes { out in
                bytes.withUnsafeBytes { input in
                    uncompress2(out.bindMemory(to: UInt8.self).baseAddress, &length,
                                input.bindMemory(to: UInt8.self).baseAddress, &consumed)
                }
            }
            guard status == Z_OK, consumed == bytes.count else { throw PDFUnsupported("XMP compression") }
            result.count = Int(length)
            bytes = result
        }
        return try DocumentXMP(bytes)
    }

    private init(_ data: Data) throws {
        super.init()
        guard data.count <= 4 << 20, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"), !xml.utf8.contains(0)
        else { throw PDFUnsupported("XMP encoding or declarations") }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), parser.parserError == nil, stack.isEmpty, roots.count == 1,
              let root = roots.first else { throw PDFUnsupported("XMP XML") }
        let matches = ([root] + root.children).filter { $0.matches((Self.rdf, "RDF")) }
        guard matches.count == 1 else { throw PDFUnsupported("XMP RDF") }
        rdf = matches[0]
        descriptions = rdf.children.filter { node in
            guard node.matches((Self.rdf, "Description")) else { return false }
            return node.attribute((Self.rdf, "about")).map { node.attributes[$0] == "" } ?? true
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        count += 1
        guard count <= 32768, stack.count < 64, attributes.count <= 256 else { parser.abortParsing(); return }
        let node = Node(elementName, attributes, parent: stack.last)
        guard node.namespaces.count <= 128 else { parser.abortParsing(); return }
        if let parent = stack.last { parent.children.append(node) } else { roots.append(node) }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        guard target == "xpacket", stack.isEmpty, let data else { return }
        if roots.isEmpty { packetStart = "<?xpacket \(data)?>\n" }
        else { packetEnd = "\n<?xpacket \(data)?>" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let parent = stack.last else { return }
        if parent.children.last?.name != "" { parent.children.append(Node("")) }
        parent.children.last?.text.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    private func values(_ field: (String, String)) -> [String] {
        for node in descriptions {
            if let key = node.attribute(field), let value = node.attributes[key] { return [value] }
            guard let property = node.children.first(where: { $0.matches(field) }) else { continue }
            if let group = property.children.first(where: { !$0.name.isEmpty }) {
                return group.children.filter {
                    $0.matches((Self.rdf, "li")) && (!group.matches((Self.rdf, "Alt")) || $0.attributes["xml:lang"] == "x-default")
                }.map { $0.children.map(\.text).joined() }
            }
            return [property.children.map(\.text).joined()]
        }
        return []
    }

    func supplement(_ result: inout [AnyHashable: Any]) {
        for (key, field) in Self.fields where result[key] == nil {
            let items = values(field)
            if key == "Keywords" {
                if !items.isEmpty { result[key] = items }
                else if let text = values((Self.pdf, "Keywords")).first {
                    result[key] = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            } else if let first = items.first {
                if key == "CreationDate" || key == "ModDate" {
                    let formatter = ISO8601DateFormatter()
                    let date = formatter.date(from: first)
                    formatter.formatOptions.insert(.withFractionalSeconds)
                    result[key] = date ?? formatter.date(from: first)
                } else { result[key] = key == "Author" ? items.joined(separator: "; ") : first }
            }
        }
    }

    private func update(_ field: (String, String), items: [String], group: String? = nil, in destination: Node) throws {
        if values(field) == items && !items.isEmpty { return }
        var localized: Node?
        for node in descriptions {
            if let key = node.attribute(field) { node.attributes.removeValue(forKey: key) }
            for property in node.children where property.matches(field) {
                if group == "Alt", !items.isEmpty,
                   let alt = property.children.first(where: { $0.matches((Self.rdf, "Alt")) }) {
                    guard localized == nil else { throw PDFUnsupported("duplicate XMP language alternatives") }
                    localized = alt
                }
            }
            node.children.removeAll { property in
                property.matches(field) && !property.children.contains(where: { $0 === localized })
            }
        }
        guard !items.isEmpty else { return }
        let prefix = field.0 == Self.dc ? "dc" : field.0 == Self.pdf ? "pdf" : "xmp"
        let property = Node(prefix + ":" + field.1, ["xmlns:" + prefix: field.0], parent: destination)
        if localized == nil { destination.children.append(property) }
        if let group {
            let container = localized ?? Node("rdf:" + group, parent: property)
            if localized == nil { property.children.append(container) }
            if group == "Alt" { container.children.removeAll { $0.attributes["xml:lang"] == "x-default" } }
            for (i, value) in items.enumerated() {
                var attrs = ["xmlns:rdf": Self.rdf]
                if group == "Alt" { attrs["xml:lang"] = "x-default" }
                let entry = Node("rdf:li", attrs, parent: container)
                entry.children = [Node("")]
                entry.children[0].text = value
                container.children.insert(entry, at: i)
            }
        } else {
            property.children = [Node("")]
            property.children[0].text = items[0]
        }
    }

    func write(_ attributes: [AnyHashable: Any], to store: PDFObjectStore) throws {
        let destination = Node("rdf:Description", ["xmlns:rdf": Self.rdf, "rdf:about": ""], parent: rdf)
        for key in Self.fields.keys.sorted() {
            let field = Self.fields[key]!
            let value = attributes[key]
            let text = (value as? String).map { [$0] } ?? []
            switch key {
            case "Title", "Subject":
                try update(field, items: text, group: "Alt", in: destination)
            case "Author":
                let existing = values(field)
                if existing.isEmpty || existing.joined(separator: "; ") != text.first {
                    try update(field, items: text, group: "Seq", in: destination)
                }
            case "Keywords":
                let words = value as? [String] ?? []
                try update(field, items: words, group: "Bag", in: destination)
                try update((Self.pdf, "Keywords"), items: words.isEmpty ? [] : [words.joined(separator: ", ")], in: destination)
            case "CreationDate", "ModDate":
                let dates = (value as? Date).map { [ISO8601DateFormatter().string(from: $0)] } ?? []
                try update(field, items: dates, in: destination)
            default:
                try update(field, items: text, in: destination)
            }
        }
        // Avoid accumulating empty descriptions on successive edits.
        rdf.children.removeAll { node in
            node.matches((Self.rdf, "Description")) && node.children.isEmpty &&
                node.attributes.allSatisfy { key, value in
                    key.hasPrefix("xmlns:") || (node.matches((Self.rdf, "about"), attribute: key) && value.isEmpty)
                }
        }
        if !destination.children.isEmpty || !rdf.children.contains(where: { $0.matches((Self.rdf, "Description")) }) {
            rdf.children.append(destination)
        }
        var xml = packetStart
        roots[0].append(to: &xml)
        xml += packetEnd
        let bytes = Data(xml.utf8)
        _ = try DocumentXMP(bytes)
        let catalog = try require(store.catalogReference)
        let fields = try require(store.object(catalog).dictionary)
        var metadata = try store.dictionary(require(fields["Metadata"]))
        guard metadata["F"] == nil else { throw PDFUnsupported("external XMP") }
        for key in ["Filter", "DecodeParms", "DL"] { metadata.removeValue(forKey: key) }
        var body = try PDFObjectStore.encode(metadata, replacing: ["Length": Data(String(bytes.count).utf8)])
        body.append(Data("\nstream\n".utf8))
        body.append(bytes)
        body.append(Data("\nendstream".utf8))
        let ref = try store.allocate()
        try store.replace(ref, with: body)
        try store.replace(catalog, with: PDFObjectStore.encode(fields, replacing: ["Metadata": Data(ref.token.utf8)]))
    }
}
