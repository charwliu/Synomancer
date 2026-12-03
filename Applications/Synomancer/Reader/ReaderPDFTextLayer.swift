import CoreGraphics
import Foundation

enum ReaderPDFExportData {
    static func normalized(_ source: Data) -> Data {
        guard source.count <= 256 * 1024 * 1024, var document = try? IncrementalPDF(source: source) else {
            return source
        }
        document.normalizePDFKitAnnotations()
        return (try? document.finish()) ?? source
    }
}

enum ReaderPDFTextLayer {
    static func write(into source: Data, lines: [Int: [ReaderPDFRecognizedLine]]) throws -> Data {
        guard !lines.isEmpty, source.count <= 256 * 1024 * 1024 else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var document = try IncrementalPDF(source: source)
        let pages = try document.pages()
        let characters = Set(lines.values.joined().flatMap { $0.text.unicodeScalars }).sorted()
        guard !characters.isEmpty, characters.count < Int(UInt16.max) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let codes = Dictionary(uniqueKeysWithValues: characters.enumerated().map { ($0.element, $0.offset + 1) })
        let font = document.appendFont(characters)
        var attached = false
        for index in lines.keys.sorted() {
            guard pages.indices.contains(index), let recognized = lines[index] else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let page = pages[index]
            let name = "SynomancerOCR\(font.number)"
            let text = contents(recognized, font: name, codes: codes)
            guard !text.isEmpty else { continue }
            try document.attach(text, font: font, named: name, to: page)
            attached = true
        }
        guard attached else { throw ReaderFailure.unsupportedPDFEdit }
        return try document.finish()
    }

    private static func contents(_ lines: [ReaderPDFRecognizedLine], font: String,
                                 codes: [UnicodeScalar: Int]) -> String {
        let instructions = lines.compactMap { line -> String? in
            let box = line.bounds
            let start = line.baseline?.start ?? CGPoint(x: box.minX, y: box.minY + box.height * 0.15)
            let end = line.baseline?.end ?? CGPoint(x: box.maxX, y: start.y)
            let height = line.baseline?.height ?? box.height
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            let encoded = line.text.unicodeScalars.compactMap { codes[$0] }
            guard !encoded.isEmpty, height > 0, length > 0,
                  [start.x, start.y, height, length].allSatisfy({ $0.isFinite && abs($0) < 10_000_000 })
            else { return nil }
            let fontSize = max(height * 0.85, 0.01)
            let scale = length / (CGFloat(encoded.count) * fontSize)
            let cosine = dx / length
            let sine = dy / length
            let transform = [scale * cosine, scale * sine, -sine, cosine, start.x, start.y]
                .map(number).joined(separator: " ")
            let value = encoded.map { String(format: "%04X", $0) }.joined()
            return "/\(font) \(number(fontSize)) Tf\n\(transform) Tm\n<\(value)> Tj"
        }
        guard !instructions.isEmpty else { return "" }
        return "q\nBT\n3 Tr\n" + instructions.joined(separator: "\n") + "\nET\nQ\n"
    }

    private static func number(_ value: CGFloat) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
    }
}

private struct PDFObjectReference: Hashable {
    let number: Int
    let generation: Int
    var token: String { "\(number) \(generation) R" }
}

private struct PDFValue {
    indirect enum Kind {
        case integer(Int)
        case reference(PDFObjectReference)
        case name(String)
        case dictionary([String: PDFValue])
        case array([PDFValue])
        case scalar
    }

    let range: Range<Int>
    let kind: Kind
}

private struct PDFScanner {
    let bytes: Data
    var cursor: Int

    mutating func token() throws -> String {
        skipWhitespace()
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) { cursor += 1 }
        guard cursor > start else { throw ReaderFailure.unsupportedPDFEdit }
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    mutating func value(depth: Int = 0) throws -> PDFValue {
        skipWhitespace()
        guard depth < 64, cursor < bytes.count else { throw ReaderFailure.unsupportedPDFEdit }
        let start = cursor
        let kind: PDFValue.Kind
        if consume([60, 60]) {
            var values: [String: PDFValue] = [:]
            while true {
                skipWhitespace()
                if consume([62, 62]) { break }
                let key = try name()
                values[key] = try value(depth: depth + 1)
            }
            kind = .dictionary(values)
        } else if consume([91]) {
            var values: [PDFValue] = []
            while true {
                skipWhitespace()
                if consume([93]) { break }
                values.append(try value(depth: depth + 1))
            }
            kind = .array(values)
        } else if bytes[cursor] == 47 {
            kind = .name(try name())
        } else if consume([40]) {
            var level = 1
            while level > 0, cursor < bytes.count {
                let byte = bytes[cursor]
                cursor += 1
                switch byte {
                case 40: level += 1
                case 41: level -= 1
                case 92: cursor = min(cursor + 1, bytes.count)
                default: break
                }
            }
            guard level == 0 else { throw ReaderFailure.unsupportedPDFEdit }
            kind = .scalar
        } else if consume([60]) {
            while cursor < bytes.count && bytes[cursor] != 62 { cursor += 1 }
            guard consume([62]) else { throw ReaderFailure.unsupportedPDFEdit }
            kind = .scalar
        } else {
            let first = try token()
            if let number = Int(first) {
                let saved = cursor
                if number > 0, let next = try? token(), let generation = Int(next),
                   (0...65_535).contains(generation), (try? token()) == "R" {
                    kind = .reference(PDFObjectReference(number: number, generation: generation))
                } else {
                    cursor = saved
                    kind = .integer(number)
                }
            } else { kind = .scalar }
        }
        return PDFValue(range: start..<cursor, kind: kind)
    }

    private mutating func name() throws -> String {
        guard consume([47]) else { throw ReaderFailure.unsupportedPDFEdit }
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) { cursor += 1 }
        guard cursor > start, cursor - start <= 1024 else { throw ReaderFailure.unsupportedPDFEdit }
        // Keep PDF name escapes in their serialized form.
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    private mutating func skipWhitespace() {
        while cursor < bytes.count {
            if Self.whitespace(bytes[cursor]) {
                cursor += 1
            } else if bytes[cursor] == 37 {
                while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
            } else { break }
        }
    }

    private mutating func consume(_ token: [UInt8]) -> Bool {
        guard cursor + token.count <= bytes.count, bytes[cursor..<(cursor + token.count)].elementsEqual(token)
        else { return false }
        cursor += token.count
        return true
    }

    private static func whitespace(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
    }

    private static func delimiter(_ byte: UInt8) -> Bool {
        whitespace(byte) || [37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(byte)
    }
}

private struct IncrementalPDF {
    struct Page {
        let reference: PDFObjectReference
        let entries: [String: PDFValue]
        let resources: PDFValue?
    }

    private let source: Data
    private let startXref: Int
    private let objects: [PDFObjectReference: Int]
    private let unwrittenObjects: Set<PDFObjectReference>
    private let trailer: [String: PDFValue]
    private var nextObject: Int
    private var appended: [PDFObjectReference: Data] = [:]

    init(source: Data) throws {
        self.source = source
        guard source.starts(with: Data("%PDF-".utf8)),
              let start = source.range(of: Data("startxref".utf8), options: .backwards,
                                       in: max(0, source.count - 32_768)..<source.count)?.upperBound else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var end = PDFScanner(bytes: source, cursor: start)
        guard let xref = Int(try end.token()), xref > 0, xref < source.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        startXref = xref
        var locations: [PDFObjectReference: Int] = [:]
        var unwritten = Set<PDFObjectReference>()
        var visited = Set<Int>()
        var knownNumbers = Set<Int>()
        var trailer: [String: PDFValue] = [:]
        var offset: Int? = xref
        while let current = offset {
            guard current > 0, current < source.count, visited.insert(current).inserted, visited.count <= 128 else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            var scanner = PDFScanner(bytes: source, cursor: current)
            guard try scanner.token() == "xref" else { throw ReaderFailure.unsupportedPDFEdit }
            while true {
                let header = try scanner.token()
                if header == "trailer" { break }
                guard let first = Int(header), (0...10_000_000).contains(first),
                      let count = Int(try scanner.token()), (0...1_000_000).contains(count) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                for number in first..<(first + count) {
                    guard let address = Int(try scanner.token()), let generation = Int(try scanner.token()),
                          (0...65_535).contains(generation) else { throw ReaderFailure.unsupportedPDFEdit }
                    let flag = try scanner.token()
                    if knownNumbers.insert(number).inserted, flag == "n", number > 0 {
                        let reference = PDFObjectReference(number: number, generation: generation)
                        if address > 0, address < source.count { locations[reference] = address }
                        if address == 0 { unwritten.insert(reference) }
                    }
                }
            }
            guard case .dictionary(let entries) = try scanner.value().kind, entries["XRefStm"] == nil,
                  entries["Encrypt"] == nil else { throw ReaderFailure.unsupportedPDFEdit }
            for (key, value) in entries where trailer[key] == nil { trailer[key] = value }
            if let previous = entries["Prev"], case .integer(let index) = previous.kind { offset = index }
            else { offset = nil }
        }
        guard let declared = trailer["Size"], case .integer(let size) = declared.kind,
              (1...10_000_000).contains(size) else { throw ReaderFailure.unsupportedPDFEdit }
        self.trailer = trailer
        nextObject = max(size, (knownNumbers.max() ?? 0) + 1)
        objects = locations
        unwrittenObjects = unwritten
    }

    func pages() throws -> [Page] {
        guard let root = trailer["Root"], let tree = try dictionary(root)["Pages"] else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var pages: [Page] = []
        var visited = Set<PDFObjectReference>()
        func visit(_ entry: PDFValue, inherited: PDFValue?, depth: Int) throws {
            guard depth < 64, case .reference(let reference) = entry.kind, visited.insert(reference).inserted else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let values = try dictionary(entry)
            let resources = values["Resources"] ?? inherited
            if let kids = values["Kids"], case .array(let children) = try resolved(kids).kind {
                for child in children { try visit(child, inherited: resources, depth: depth + 1) }
            } else if let type = values["Type"], case .name("Page") = type.kind {
                pages.append(Page(reference: reference, entries: values, resources: resources))
            } else { throw ReaderFailure.unsupportedPDFEdit }
        }
        try visit(tree, inherited: nil, depth: 0)
        return pages
    }

    mutating func appendFont(_ characters: [UnicodeScalar]) -> PDFObjectReference {
        var mapping = "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        mapping += "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        mapping += "/CMapName /SynomancerOCR def\n/CMapType 2 def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n"
        for lower in stride(from: 0, to: characters.count, by: 100) {
            let upper = min(lower + 100, characters.count)
            mapping += "\(upper - lower) beginbfchar\n"
            for index in lower..<upper {
                let target = String(characters[index]).utf16.map { String(format: "%04X", $0) }.joined()
                mapping += "<\(String(format: "%04X", index + 1))> <\(target)>\n"
            }
            mapping += "endbfchar\n"
        }
        mapping += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        let unicode = append(stream(mapping))
        let descriptor = append(Data("""
            << /Type /FontDescriptor /FontName /Helvetica /Flags 4 /FontBBox [0 -200 1000 900]
            /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>
            """.utf8))
        let descendant = append(Data("""
            << /Type /Font /Subtype /CIDFontType2 /BaseFont /Helvetica
            /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
            /FontDescriptor \(descriptor.token) /CIDToGIDMap /Identity /DW 1000 >>
            """.utf8))
        return append(Data("""
            << /Type /Font /Subtype /Type0 /BaseFont /Helvetica /Encoding /Identity-H
            /DescendantFonts [\(descendant.token)] /ToUnicode \(unicode.token) >>
            """.utf8))
    }

    mutating func attach(_ text: String, font: PDFObjectReference, named name: String, to page: Page) throws {
        var resources = try page.resources.map { try dictionary($0) }?.mapValues(raw) ?? [:]
        var fonts: [String: Data] = [:]
        if let parent = page.resources, let value = try dictionary(parent)["Font"] {
            fonts = try dictionary(value).mapValues(raw)
        }
        guard fonts[name] == nil else { throw ReaderFailure.unsupportedPDFEdit }
        fonts[name] = Data(font.token.utf8)
        resources["Font"] = serialize(fonts)
        var entries = page.entries.mapValues(raw)
        entries["Resources"] = serialize(resources)
        var sequence = Data("[".utf8)
        var overlayText = text
        if let existing = page.entries["Contents"] {
            let save = append(stream("q\n"))
            sequence.append(Data("\(save.token) ".utf8))
            overlayText = "Q\n" + overlayText
            if case .array(let streams) = try resolved(existing).kind {
                for stream in streams {
                    sequence.append(raw(stream))
                    sequence.append(32)
                }
            } else {
                guard case .reference = existing.kind else { throw ReaderFailure.unsupportedPDFEdit }
                sequence.append(raw(existing))
                sequence.append(32)
            }
        }
        let overlay = append(stream(overlayText))
        sequence.append(Data("\(overlay.token)]".utf8))
        entries["Contents"] = sequence
        appended[page.reference] = serialize(entries)
    }

    func finish() throws -> Data {
        guard let root = trailer["Root"], !appended.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
        var output = source
        output.append(10)
        var offsets: [(PDFObjectReference, Int)] = []
        for reference in appended.keys.sorted(by: { $0.number < $1.number }) {
            offsets.append((reference, output.count))
            output.append(Data("\(reference.number) \(reference.generation) obj\n".utf8))
            output.append(appended[reference]!)
            output.append(Data("\nendobj\n".utf8))
        }
        let newXref = output.count
        output.append(Data("xref\n".utf8))
        for (entry, position) in offsets {
            output.append(Data("\(entry.number) 1\n".utf8))
            output.append(Data(String(format: "%010d %05d n \n", position, entry.generation).utf8))
        }
        var newTrailer: [String: Data] = [
            "Root": raw(root), "Size": Data(String(nextObject).utf8), "Prev": Data(String(startXref).utf8),
        ]
        for key in ["Info", "ID"] {
            if let value = trailer[key] { newTrailer[key] = raw(value) }
        }
        output.append(Data("trailer\n".utf8))
        output.append(serialize(newTrailer))
        output.append(Data("\nstartxref\n\(newXref)\n%%EOF\n".utf8))
        return output
    }

    mutating func normalizePDFKitAnnotations() {
        // A missing object has the value null. Give PDFKit's unwritten entries an actual definition.
        for reference in unwrittenObjects { appended[reference] = Data("null".utf8) }
        for reference in objects.keys {
            guard let value = try? object(reference), case .dictionary(let entries) = value.kind else { continue }
            if let subtype = entries["Subtype"], case .name("FreeText") = subtype.kind,
               let appearance = entries["DA"], case .name(let name) = appearance.kind,
               let repaired = appearanceString(name) {
                var annotation = entries.mapValues(raw)
                annotation["DA"] = repaired
                appended[reference] = serialize(annotation)
            } else if entries["Length"] == nil, entries["Filter"] == nil,
                      let data = uncompressedFont(after: value, entries: entries) {
                var dictionary = entries.mapValues(raw)
                dictionary["Length"] = Data(String(data.count).utf8)
                var stream = serialize(dictionary)
                stream.append(Data("\nstream\n".utf8))
                stream.append(data)
                stream.append(Data("\nendstream".utf8))
                appended[reference] = stream
            }
        }
    }

    private func appearanceString(_ name: String) -> Data? {
        // PDFKit can serialize /DA as a Name and escape already-escaped text a second time.
        var decoded = decodeName(Array(name.utf8))
        if !String(decoding: decoded, as: UTF8.self).contains(" Tf") { decoded = decodeName(decoded) }
        guard String(decoding: decoded, as: UTF8.self).contains(" Tf") else { return nil }
        if decoded.first != 47 { decoded.insert(47, at: 0) }
        let hex = decoded.map { String(format: "%02X", $0) }.joined()
        return Data("<\(hex)>".utf8)
    }

    private func decodeName(_ escaped: [UInt8]) -> [UInt8] {
        var decoded: [UInt8] = []
        var index = 0
        while index < escaped.count {
            if escaped[index] == 35, index + 2 < escaped.count,
               let byte = UInt8(String(decoding: escaped[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                decoded.append(byte)
                index += 3
            } else {
                decoded.append(escaped[index])
                index += 1
            }
        }
        return decoded
    }

    private func uncompressedFont(after value: PDFValue, entries: [String: PDFValue]) -> Data? {
        guard let first = entries["Length1"], case .integer(let length1) = first.kind,
              (12...source.count).contains(length1) else { return nil }
        let isType1 = entries["Length2"] != nil || entries["Length3"] != nil
        let length: Int
        if isType1 {
            guard let second = entries["Length2"], case .integer(let length2) = second.kind,
                  let third = entries["Length3"], case .integer(let length3) = third.kind,
                  (0...source.count).contains(length2), (0...source.count).contains(length3) else { return nil }
            length = length1 + length2 + length3
        } else {
            length = length1
        }
        var scanner = PDFScanner(bytes: source, cursor: value.range.upperBound)
        guard (try? scanner.token()) == "stream", scanner.cursor < source.count else { return nil }
        var start = scanner.cursor
        if source[start] == 13 { start += 1 }
        if start < source.count, source[start] == 10 { start += 1 }
        guard start > scanner.cursor, length <= source.count - start else { return nil }
        // Quartz can omit /Length while retaining the lengths of the uncompressed font sections.
        let header = Array(source[start..<(start + 4)])
        let isSFNT = header == [0, 1, 0, 0] || header == Array("true".utf8) || header == Array("OTTO".utf8)
        guard isType1 ? header.starts(with: [37, 33]) : isSFNT else { return nil }
        let end = start + length
        scanner.cursor = end
        guard (try? scanner.token()) == "endstream" else { return nil }
        return source.subdata(in: start..<end)
    }

    private mutating func append(_ value: Data) -> PDFObjectReference {
        let reference = PDFObjectReference(number: nextObject, generation: 0)
        nextObject += 1
        appended[reference] = value
        return reference
    }

    private func stream(_ content: String) -> Data {
        Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8)
    }

    private func dictionary(_ value: PDFValue) throws -> [String: PDFValue] {
        guard case .dictionary(let items) = try resolved(value).kind else { throw ReaderFailure.unsupportedPDFEdit }
        return items
    }

    private func resolved(_ value: PDFValue) throws -> PDFValue {
        guard case .reference(let reference) = value.kind else { return value }
        return try object(reference)
    }

    private func object(_ reference: PDFObjectReference) throws -> PDFValue {
        guard let offset = objects[reference] else { throw ReaderFailure.unsupportedPDFEdit }
        var scanner = PDFScanner(bytes: source, cursor: offset)
        guard Int(try scanner.token()) == reference.number, Int(try scanner.token()) == reference.generation,
              try scanner.token() == "obj" else { throw ReaderFailure.unsupportedPDFEdit }
        return try scanner.value()
    }

    private func raw(_ value: PDFValue) -> Data { source.subdata(in: value.range) }

    private func serialize(_ fields: [String: Data]) -> Data {
        var bytes = Data("<<".utf8)
        for key in fields.keys.sorted() {
            bytes.append(Data(" /\(key) ".utf8))
            if let value = fields[key] { bytes.append(value) }
        }
        bytes.append(Data(" >>".utf8))
        return bytes
    }
}
