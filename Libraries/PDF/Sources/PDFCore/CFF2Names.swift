import Foundation
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

extension PageFont {
    /// Some PDF readers resolve Type1 Differences only by glyph name, even
    /// when the embedded OpenType face uses CFF2 and has a Unicode cmap.
    /// Give the edited page its own named instance without changing outlines.
    func namedCFF2() throws -> (bytes: Data, aliases: [Int: String], labels: [String])? {
        guard let bytes = simpleCFF2, let source else { return nil }
        var file = CIDFont(data: bytes)
        file.offset = 4
        let count = try file.read(2)
        var tables = [Int: (record: Int, range: Range<Int>)]()
        let directory = 12 + 16 * count
        for i in 0..<count {
            let record = 12 + 16 * i
            file.offset = record
            let tag = try file.read(4)
            file.offset += 4
            let offset = try file.read(4), length = try file.read(4)
            guard tag != 0x44534947, tables[tag] == nil, offset >= directory,
                  offset <= bytes.count - length else { return nil }
            tables[tag] = (record, offset..<(offset + length))
        }
        guard let post = tables[0x706f7374], post.range.count >= 32,
              let head = tables[0x68656164]?.range, head.count >= 54,
              let maxp = tables[0x6d617870]?.range, maxp.count >= 6 else { return nil }
        let adjustment = (head.lowerBound + 8)..<(head.lowerBound + 12)
        for (tag, table) in tables where tag != 0x68656164 && table.range.overlaps(adjustment) { return nil }
        file.offset = post.range.lowerBound
        guard try file.read(4) == 0x00030000 else { return nil }
        file.offset = maxp.lowerBound + 4
        let total = try file.read(2)
        guard (2...32511).contains(total) else { return nil }
        var slots = [Int: [(code: Int, label: String, scalar: Unicode.Scalar)]]()
        let differences = simpleNames?.differences ?? [:]
        for code in Set(widths.keys).union(differences.keys).sorted() {
            guard let text = decodedCharacter(code), text.unicodeScalars.count == 1,
                  let scalar = text.unicodeScalars.first,
                  let label = simpleNames?[code] ?? SimpleGlyphNames.glyph(text),
                  label.utf8.count <= 63, label.utf8.allSatisfy({ (33...126).contains($0) }),
                  let glyph = try? source.fonts.embeddedGlyph(source.face, scalar: scalar, index: 0)
            else { continue }
            let id = Int(glyph.value)
            guard id > 0, id < total else { continue }
            slots[id, default: []].append((code, label, scalar))
        }
        var names = [Int: String]()
        var aliases = [Int: String]()
        for (id, entries) in slots {
            guard let first = entries.first else { continue }
            if entries.allSatisfy({ $0.label == first.label }) {
                names[id] = first.label
                continue
            }
            // A post slot has exactly one name. Only merge codes whose
            // encoding (independent of ToUnicode) resolves to the same scalar.
            guard entries.allSatisfy({ $0.scalar == first.scalar }) else { return nil }
            let scalar = first.scalar
            let label = SimpleGlyphNames.glyph(String(scalar))
                ?? String(format: scalar.value <= 0xffff ? "uni%04X" : "u%05X", scalar.value)
            guard SimpleGlyphNames.text(label)?.unicodeScalars.elementsEqual([scalar]) == true else { return nil }
            for entry in entries where entry.label != label {
                guard differences[entry.code] != nil else { return nil }
                aliases[entry.code] = label
            }
            names[id] = label
        }
        guard !names.isEmpty, Set(names.values).count == names.count else { return nil }
        // post format 2 allows indices 258...32767 for custom names.
        // Reserve index zero for .notdef and keep other indices distinct.
        var table = Data([0, 2, 0, 0])
        table += bytes[(post.range.lowerBound + 4)..<(post.range.lowerBound + 32)]
        func word(_ n: Int) -> [UInt8] { [UInt8(n >> 8), UInt8(truncatingIfNeeded: n)] }
        table += word(total)
        table += [0, 0]
        let reserved = Set(names.values).union(simpleNames?.differences.values.map { $0 } ?? [])
        var strings = Data()
        var labels = [String]()
        for id in 1..<total {
            if id.isMultiple(of: 1024) { try Task.checkCancellation() }
            let name = names[id] ?? "gid\(id)"
            guard names[id] != nil || !reserved.contains(name) else { return nil }
            table += word(257 + id)
            labels.append(name)
            strings.append(UInt8(name.utf8.count))
            strings.append(contentsOf: name.utf8)
        }
        table += strings
        let length = table.count
        while table.count % 4 != 0 { table.append(0) }
        var result = bytes
        while result.count % 4 != 0 { result.append(0) }
        func checksum(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { raw in
                var sum: UInt32 = 0
                for i in stride(from: 0, to: raw.count, by: 4) {
                    sum &+= UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                }
                return sum
            }
        }
        func put(_ position: Int, _ value: UInt32) {
            withUnsafeBytes(of: value.bigEndian) { result.replaceSubrange(position..<(position + 4), with: $0) }
        }
        guard result.count + table.count <= 32 << 20 else { return nil }
        put(post.record + 4, checksum(table))
        put(post.record + 8, UInt32(result.count))
        put(post.record + 12, UInt32(length))
        result += table
        put(adjustment.lowerBound, 0)
        put(adjustment.lowerBound, 0xb1b0afba &- checksum(result))
        return (result, aliases, labels)
    }
}
