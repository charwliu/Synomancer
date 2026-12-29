import Foundation
import PDFObjectStore

extension PDFObjectStore {
    /// Give edited fonts local maps and glyph names without changing
    /// the font programs or resource dictionaries shared by other pages.
    func editedFontResources(_ page: Int, runs: [CorrectionIndex.Run]) throws -> [String: Data] {
        let selected = runs.filter {
            $0.font.inheritedUnicode || $0.font.cidEncoding?.inherited == true || $0.font.simpleCFF2 != nil
        }
        guard !selected.isEmpty else { return [:] }
        var ancestor = try require(object(pages[page - 1]).dictionary)
        var depth = 0
        while ancestor["Resources"] == nil, let parent = ancestor["Parent"] {
            depth += 1
            guard depth < 64 else { throw PDFUnsupported("font resource depth") }
            ancestor = try dictionary(parent)
        }
        let resources = try dictionary(require(ancestor["Resources"]))
        // A Tf resource and a gs resource may have the same name. Patch
        // each namespace independently, copying only the selected bindings.
        var updates = [String: Data]()
        for (kind, group) in Dictionary(grouping: selected, by: { $0.resource.kind }) {
            let entries = try dictionary(require(resources[kind.rawValue]))
            var replacements = [String: Data]()
            var localFonts = [PDFObjectReference: Data]()
            var visited = Set<String>()
            for run in group where visited.insert(run.resource.name).inserted {
                let key = run.resource.name
                let resource = try require(entries[key])
                if kind == .font, let original = resource.reference, localFonts[original] != nil { continue }
                let entry = try dictionary(resource)
                let fields: PDFDictionary
                var size: Data?
                if kind == .graphicsState {
                    let pair = try require(resolve(require(entry["Font"])).array)
                    guard pair.count == 2 else { throw PDFUnsupported("graphics state font") }
                    fields = try dictionary(pair[0])
                    size = pair[1].raw
                } else {
                    fields = entry
                }
                var patch = [String: Data]()
                if run.font.cidEncoding?.inherited == true {
                    patch["Encoding"] = try standaloneMap(run.font, unicode: false)
                }
                if run.font.inheritedUnicode {
                    patch["ToUnicode"] = try standaloneMap(run.font, unicode: true)
                }
                if let bytes = try run.font.namedCFF2() {
                    let descriptor = try dictionary(require(fields["FontDescriptor"]))
                    let file = try allocate()
                    var body = Data("<< /Subtype /OpenType /Length \(bytes.count) >>\nstream\n".utf8)
                    body.append(bytes)
                    body.append(Data("\nendstream".utf8))
                    try replace(file, with: body)
                    patch["FontDescriptor"] = try Self.encode(descriptor, replacing: ["FontFile3": Data(file.token.utf8)])
                }
                guard !patch.isEmpty else { continue }
                let ref = try allocate()
                try replace(ref, with: Self.encode(fields, replacing: patch))
                if let size {
                    let pair = Data("[\(ref.token) ".utf8) + size + Data("]".utf8)
                    replacements[key] = try Self.encode(entry, replacing: ["Font": pair])
                } else if let original = resource.reference {
                    localFonts[original] = Data(ref.token.utf8)
                } else {
                    replacements[key] = Data(ref.token.utf8)
                }
            }
            // Readers may load the entire Font dictionary, including unused
            // aliases. Keep each indirect font shared on this page only.
            // An ExtGState is a separate binding with its own graphics state.
            if !localFonts.isEmpty {
                for (key, value) in entries {
                    if let original = value.reference, let updated = localFonts[original] {
                        replacements[key] = updated
                    }
                }
            }
            if !replacements.isEmpty { updates[kind.rawValue] = try Self.encode(entries, replacing: replacements) }
        }
        guard !updates.isEmpty else { return [:] }
        return ["Resources": try Self.encode(resources, replacing: updates)]
    }

    private func standaloneMap(_ font: PageFont, unicode: Bool) throws -> Data {
        let ref = try allocate()
        let name = "SynomancerMap" + ref.token.prefix { $0.isNumber }
        let info = unicode ? "<< /Registry (Adobe) /Ordering (UCS) /Supplement 0 >>" : font.systemInfo
        let mode = font.verticalMetrics == nil ? 0 : 1
        var body = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo \(info) def
        /CMapName /\(name) def
        /CMapType \(unicode ? 2 : 1) def
        /WMode \(mode) def

        """
        func emit<T>(_ op: String, _ entries: [T], line: (T) -> String) throws {
            for start in stride(from: 0, to: entries.count, by: 100) {
                try Task.checkCancellation()
                let block = entries[start...].prefix(100)
                body += "\(block.count) begin\(op)\n"
                for item in block { body += line(item) + "\n" }
                body += "end\(op)\n"
                guard body.utf8.count <= 4 << 20 else { throw PDFUnsupported("flattened CMap size") }
            }
        }
        // Expanding short inherited ranges into individual lines can exceed
        // the stream budget. Keep each run within a source-byte block.
        func mappings<Value>(_ prefix: String, _ entries: [(key: Int, value: Value)],
                             follows: (Value, Value) -> Bool, destination: (Value) -> String) throws {
            var singles = [Int]()
            var ranges = [ClosedRange<Int>]()
            var i = 0
            while i < entries.count {
                try Task.checkCancellation()
                let start = i
                while i + 1 < entries.count, entries[i].key & 255 != 255,
                      entries[i + 1].key == entries[i].key + 1,
                      follows(entries[i].value, entries[i + 1].value) {
                    i += 1
                }
                if start == i { singles.append(i) } else { ranges.append(start...i) }
                i += 1
            }
            try emit(prefix + "range", ranges) { run in
                let first = entries[run.lowerBound], last = entries[run.upperBound]
                return "<\(font.encodedHex(first.key))> <\(font.encodedHex(last.key))> \(destination(first.value))"
            }
            try emit(prefix + "char", singles) { index in
                let entry = entries[index]
                return "<\(font.encodedHex(entry.key))> \(destination(entry.value))"
            }
        }
        let spaces = font.cidEncoding?.spaces ?? [0...(font.simple ? 255 : 65535)]
        try emit("codespacerange", spaces) {
            "<\(font.encodedHex($0.lowerBound))> <\(font.encodedHex($0.upperBound))>"
        }
        if unicode {
            var values = try require(font.unicode)
            // Flattening the encoding drops its Unicode base. Preserve even
            // unused source codes for subsequent edits and hidden layers.
            if let encoding = font.cidEncoding, encoding.inherited, let source = encoding.sourceEncoding {
                for (code, cid) in encoding.cids where cid != 0 && values[code] == nil {
                    guard let text = source.text(code) else { continue }
                    guard values.count < 262_144 else { throw PDFUnsupported("ToUnicode entry limit") }
                    values[code] = text
                }
            }
            try mappings("bf", values.sorted { $0.key < $1.key }, follows: { a, b in
                // Leave ligatures and surrogate pairs explicit. Avoid relying
                // on readers carrying increments into the preceding byte.
                guard a.utf16.count == 1, b.utf16.count == 1,
                      let x = a.utf16.first, let y = b.utf16.first else { return false }
                return x & 255 != 255 && x + 1 == y
            }) { value in
                let hex = value.utf16.map { String(format: "%04X", $0) }.joined()
                return "<\(hex)>"
            }
        } else {
            let encoding = try require(font.cidEncoding)
            try emit("notdefrange", encoding.notDef) { entry in
                let lo = font.encodedHex(entry.range.lowerBound)
                let hi = font.encodedHex(entry.range.upperBound)
                return "<\(lo)> <\(hi)> \(entry.cid)"
            }
            let overrides = encoding.cids.sorted { $0.key < $1.key }
            if encoding.identity {
                // Split the implicit identity range around the explicit overrides.
                var gaps = [ClosedRange<Int>]()
                var next = 0
                for (code, _) in overrides {
                    if next < code { gaps.append(next...(code - 1)) }
                    next = code + 1
                }
                if next <= 65535 { gaps.append(next...65535) }
                try emit("cidrange", gaps) {
                    "<\(font.encodedHex($0.lowerBound))> <\(font.encodedHex($0.upperBound))> \($0.lowerBound)"
                }
            }
            try mappings("cid", overrides, follows: { $0 + 1 == $1 }, destination: { String($0) })
        }
        body += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        guard body.utf8.count <= 4 << 20 else { throw PDFUnsupported("flattened CMap size") }
        let fields = unicode ? "" : "/Type /CMap /CMapName /\(name) /CIDSystemInfo \(info) /WMode \(mode)"
        let stream = "<< \(fields) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        try replace(ref, with: Data(stream.utf8))
        return Data(ref.token.utf8)
    }
}
