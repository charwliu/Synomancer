import CoreGraphics
import Foundation
import PDFObjectStore

extension PDFObjectStore {
    /// Give edited fonts local maps, names and procedures without changing
    /// the font programs or resource dictionaries shared by other pages.
    func editedFontResources(_ page: Int, repairCFF: Bool, runs: [CorrectionIndex.Run]) throws -> [String: Data] {
        let selected = runs.filter {
            $0.font.inheritedUnicode || $0.font.cidEncoding?.inherited == true || $0.font.simpleCFF2 != nil
                || $0.font.type3?.translated == true || (repairCFF && $0.font.indexedSimpleCFF)
                || $0.font.repairIndexedDescendant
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
        var procedureBytes = 32 << 20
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
                if let font = run.font.type3, font.translated {
                    patch = try translatedProcedures(font, fields: fields, remaining: &procedureBytes)
                }
                if repairCFF, run.font.canBindAsType1() {
                    patch["Subtype"] = Data("/Type1".utf8)
                }
                if run.font.repairIndexedDescendant {
                    try repairDescendant(run.font, fields: fields, patch: &patch)
                }
                if run.font.cidEncoding?.inherited == true {
                    patch["Encoding"] = try standaloneMap(run.font, unicode: false)
                }
                if run.font.inheritedUnicode {
                    patch["ToUnicode"] = try standaloneMap(run.font, unicode: true)
                }
                if let (named, aliases, labels) = try run.font.namedCFF2() {
                    if !aliases.isEmpty {
                        patch["Encoding"] = try aliasedEncoding(fields, aliases)
                    }
                    let bytes = try staticInstance(run.font, fields: fields, bytes: named,
                                                   count: labels.count + 1, labels: labels) ?? named
                    patch["FontDescriptor"] = try embeddedDescriptor(fields, bytes: bytes)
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

    private func staticInstance(_ font: PageFont, fields: PDFDictionary, bytes: Data,
                                count: Int, labels: [String]? = nil) throws -> Data? {
        guard let source = font.source, let name = fields["BaseFont"]?.name else { return nil }
        do {
            return try StaticCFF.instance(bytes, name: name, count: count,
                                          fonts: source.fonts, face: source.face, labels: labels)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func embeddedDescriptor(_ fields: PDFDictionary, bytes: Data) throws -> Data {
        let descriptor = try dictionary(require(fields["FontDescriptor"]))
        let file = try allocate()
        var body = Data("<< /Subtype /OpenType /Length \(bytes.count) >>\nstream\n".utf8)
        body.append(bytes)
        body.append(Data("\nendstream".utf8))
        try replace(file, with: body)
        return try Self.encode(descriptor, replacing: ["FontFile3": Data(file.token.utf8)])
    }

    // Quartz ignores CIDToGIDMap on CIDFontType0. For an Identity-H source,
    // move the mapping into the encoding and key widths by the resulting GID.
    // Source codes and ToUnicode remain unchanged, including unused entries.
    private func repairDescendant(_ font: PageFont, fields: PDFDictionary, patch: inout [String: Data]) throws {
        guard let count = font.indexedCount, let value = fields["DescendantFonts"],
              let descendants = try resolve(value).array, descendants.count == 1 else { return }
        var child = try dictionary(descendants[0])
        var changes = ["Subtype": Data("/CIDFontType0".utf8)]
        var mapping: [(key: Int, value: Int)]?
        if let map = font.cidMap {
            guard let unicode = font.unicode, unicode.keys.allSatisfy({ $0 < map.count / 2 }),
                  child["W2"] == nil, child["DW2"] == nil, map.count >= 2,
                  font.widths.keys.allSatisfy({ $0 < map.count / 2 }) else { return }
            var entries = [(key: Int, value: Int)]()
            var widths = [Int: Double]()
            for code in 0..<(map.count / 2) {
                if code % 1024 == 0 { try Task.checkCancellation() }
                let gid = Int(map[2 * code]) * 256 + Int(map[2 * code + 1])
                let width = font.widths[code] ?? font.defaultWidth
                guard gid < count, widths[gid] == nil || widths[gid] == width else { return }
                widths[gid] = width
                entries.append((code, gid))
            }
            if child["W"] != nil {
                var widthsArray = "["
                for (gid, width) in widths.sorted(by: { $0.key < $1.key }) where width != font.defaultWidth {
                    guard let integer = Int(exactly: width) else { return }
                    widthsArray += "\(gid) [\(integer)] "
                }
                changes["W"] = Data((widthsArray + "]").utf8)
            }
            mapping = entries
        }
        if let variable = font.compositeCFF2 {
            guard let instance = try staticInstance(font, fields: child, bytes: variable, count: count) else { return }
            changes["FontDescriptor"] = try embeddedDescriptor(child, bytes: instance)
        }
        if let mapping {
            patch["Encoding"] = try standaloneMap(font, unicode: false, glyphs: mapping)
        }
        child.removeValue(forKey: "CIDToGIDMap")
        patch["DescendantFonts"] = Data("[".utf8) + (try Self.encode(child, replacing: changes)) + Data("]".utf8)
    }

    // Some readers discard the translation of a Type 3 FontMatrix. Move
    // it through the inverse linear part into glyph space, after d0/d1.
    // Stage every body before allocating objects so an unused unsupported
    // procedure leaves the original binding intact.
    private func translatedProcedures(_ font: Type3Font, fields: PDFDictionary,
                                      remaining: inout Int) throws -> [String: Data] {
        let delta = Type3Font.offset(font.transform)
        guard abs(delta.x) < 1e7, abs(delta.y) < 1e7, font.glyphBounds == .zero || !font.glyphBounds.isEmpty,
              let procs = try? dictionary(require(fields["CharProcs"])), (1...256).contains(procs.count),
              let matrix = try? resolve(require(fields["FontMatrix"])).array, matrix.count == 6,
              let box = try? resolve(require(fields["FontBBox"])).array, box.count == 4 else { return [:] }
        func token(_ values: [PDFValue]) -> String {
            values.map { String(decoding: $0.raw, as: UTF8.self) }.joined(separator: " ")
        }
        func number(_ value: Double) -> String { String(format: "%.12f", value) }
        func shifted(_ values: [Double]) -> String? {
            let moved = values.enumerated().map { $0.element + ($0.offset.isMultiple(of: 2) ? delta.x : delta.y) }
            guard moved.allSatisfy({ abs($0) < 1e7 }) else { return nil }
            return moved.map(number).joined(separator: " ")
        }
        let bounds = font.glyphBounds
        guard let moved = shifted([bounds.minX, bounds.minY, bounds.maxX, bounds.maxY]) else { return [:] }
        var bodies = [String: Data]()
        for key in procs.keys.sorted() {
            try Task.checkCancellation()
            guard let source = stream(font.procedures, key),
                  let proc = try? Type3Font.Body(font.native?["CharProcs"]?[key]?.decodedResource() ?? decoded(source)) else { return [:] }
            var header = "\(number(proc.width)) 0 "
            if proc.stencil {
                guard let rect = shifted(Array(proc.metrics.dropFirst(2))) else { return [:] }
                header += "\(rect) d1"
            } else { header += "d0" }
            header += "\n1 0 0 1 \(number(delta.x)) \(number(delta.y)) cm\n"
            remaining -= header.utf8.count + proc.content.count
            guard remaining >= 0, header.utf8.count + proc.content.count <= 4 << 20 else { return [:] }
            bodies[key] = Data(header.utf8) + proc.content
        }
        var references = [String: Data]()
        for key in bodies.keys.sorted() {
            let bytes = try require(bodies[key])
            let ref = try allocate()
            try replace(ref, with: Data("<< /Length \(bytes.count) >>\nstream\n".utf8) + bytes + Data("\nendstream".utf8))
            references[key] = Data(ref.token.utf8)
        }
        var result = [
            "FontMatrix": Data("[\(token(Array(matrix.prefix(4)))) 0 0]".utf8),
            "FontBBox": bounds == .zero ? Data("[0 0 0 0]".utf8) : Data("[\(moved)]".utf8),
            "CharProcs": try Self.encode(procs, replacing: references)
        ]
        if bounds != .zero {
            result["SynomancerType3Cell"] = Data("[\(token(Array(matrix.suffix(2)))) \(token(box))]".utf8)
        }
        return result
    }

    // Replace only the aliased names. Keep the base encoding, code
    // resets, unrelated escaped names and any private dictionary entries.
    private func aliasedEncoding(_ fields: PDFDictionary, _ aliases: [Int: String]) throws -> Data {
        let encoding = try dictionary(require(fields["Encoding"]))
        let entries = try require(resolve(require(encoding["Differences"])).array)
        var updated = Data("[".utf8)
        var code = -1
        var pending = aliases
        for entry in entries {
            let value = try resolve(entry)
            if let start = value.integer {
                guard (0...255).contains(start) else { throw PDFUnsupported("encoding code") }
                code = start
                updated.append(entry.raw)
            } else {
                guard value.name != nil, (0...255).contains(code) else { throw PDFUnsupported("encoding name") }
                if let label = pending.removeValue(forKey: code) {
                    // Generated AGL or uni names contain no PDF delimiters.
                    updated.append(contentsOf: "/\(label)".utf8)
                } else {
                    updated.append(entry.raw)
                }
                code += 1
            }
            updated.append(32)
        }
        guard pending.isEmpty else { throw PDFUnsupported("unresolved CFF2 alias") }
        updated.append(93)
        return try Self.encode(encoding, replacing: ["Differences": updated])
    }

    private func standaloneMap(_ font: PageFont, unicode: Bool,
                               glyphs: [(key: Int, value: Int)]? = nil) throws -> Data {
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
        } else if let glyphs {
            try mappings("cid", glyphs, follows: { $0 + 1 == $1 }, destination: { String($0) })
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
