import CoreGraphics
import Foundation

/// Read binary PDF FontFile subsets without evaluating PostScript. Only accept
/// fixed, filled, thousand-em fonts with an explicit byte-to-name table.
struct ClassicType1 {
    let bytes: Data
    let glyphs: [Int: UInt32]

    init(_ file: Stream, native: PDFObjectRef? = nil) throws {
        let fields = try require(CGPDFStreamGetDictionary(file))
        let clear = try integer(fields, "Length1"), body = try integer(fields, "Length2")
        let data = try native?.decodedResource() ?? decoded(file)
        guard (1...65536).contains(clear), (5...4194304).contains(body), clear + body <= data.count else {
            throw PDFUnsupported("Type 1 lengths")
        }
        let words = String(decoding: data.prefix(clear), as: UTF8.self).split {
            $0.isWhitespace || "[]{}".contains($0)
        }
        func values(_ key: Substring, _ count: Int) throws -> [Substring] {
            let start = try require(words.firstIndex(of: key), "Type 1 header") + 1
            guard start + count <= words.count else { throw PDFUnsupported("Type 1 header") }
            return Array(words[start..<(start + count)])
        }
        guard try values("/FontType", 1) == ["1"], try values("/PaintType", 1) == ["0"],
              try values("/FontMatrix", 6).compactMap({ Double($0) }) == [0.001,0,0,0.001,0,0],
              try values("/Encoding", 2) == ["256", "array"] else { throw PDFUnsupported("Type 1 format") }
        var bounds = Data()
        for value in try values("/FontBBox", 4) {
            let n = try require(Int16(value), "Type 1 bounds")
            bounds += withUnsafeBytes(of: n.bigEndian) { Data($0) }
        }
        var names = [Int: String]()
        for i in words.indices where words[i] == "dup" && i + 3 < words.count && words[i + 3] == "put" {
            guard let code = UInt8(words[i + 1]), words[i + 2].first == "/" else {
                throw PDFUnsupported("Type 1 encoding")
            }
            names[Int(code)] = String(words[i + 2].dropFirst())
        }
        var input = Reader(bytes: Self.unpack(data[clear..<(clear + body)], seed: 55665, skip: 4))
        var padding = 4
        while true {
            let token = try input.word()
            if token == "/CharStrings" { break }
            if token == "/lenIV" {
                padding = try require(Int(input.word()))
                guard (-1...32).contains(padding) else { throw PDFUnsupported("Type 1 lenIV") }
            }
            if token == "RD" || token == "-|" {
                throw PDFUnsupported("unexpected Type 1 binary")
            }
            if token == "/Subrs" {
                let count = try require(Int(input.word()))
                guard (0...4096).contains(count), try input.word() == "array" else { throw PDFUnsupported("Type 1 Subrs") }
                for _ in 0..<count {
                    guard try input.word() == "dup", Int(try input.word()) != nil else { throw PDFUnsupported("Type 1 Subr") }
                    _ = try input.payload()
                    _ = try input.word()
                }
            }
        }
        let count = try require(Int(input.word()))
        guard (1...512).contains(count), try input.word() == "dict" else { throw PDFUnsupported("Type 1 glyph count") }
        while try input.word() != "begin" {}
        var programs = [Data](), labels = [String](), ids = [String: UInt32]()
        for _ in 0..<count {
            let label = try input.word()
            guard label.first == "/", label.count > 1, ids[label] == nil,
                  (label == "/.notdef") == programs.isEmpty else { throw PDFUnsupported("Type 1 glyph name") }
            ids[label] = UInt32(programs.count)
            if !programs.isEmpty { labels.append(String(label.dropFirst())) }
            let raw = try input.payload()
            guard padding < raw.count else { throw PDFUnsupported("Type 1 glyph length") }
            let code = padding < 0 ? Array(raw) : Self.unpack(raw, seed: 4330, skip: padding)
            programs.append(try Self.convert(code))
            guard ["ND","|-","def"].contains(try input.word()) else { throw PDFUnsupported("Type 1 glyph terminator") }
        }
        glyphs = names.compactMapValues { ids["/" + $0] }
        var font = CIDFont(data: StaticCFF.cff(programs, name: "PDFSubset", bounds: bounds, labels: labels))
        bytes = try font.unpack(simple: true).0
    }

    // Adobe Type 1 format, chapter 7. PDF supplies the binary eexec section.
    private static func unpack(_ input: Data, seed: UInt16, skip: Int) -> [UInt8] {
        var state = seed, result = [UInt8]()
        result.reserveCapacity(input.count - skip)
        for (i, byte) in input.enumerated() {
            if i >= skip { result.append(byte ^ UInt8(state >> 8)) }
            state = (state &+ UInt16(byte)) &* 52845 &+ 22719
        }
        return result
    }

    private struct Reader {
        let bytes: [UInt8]
        var i = 0
        mutating func word() throws -> String {
            while i < bytes.count {
                if bytes[i] == 37 {
                    while i < bytes.count && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                } else if bytes[i] <= 32 || [123,125,91,93].contains(bytes[i]) { i += 1 }
                else { break }
            }
            let start = i
            while i < bytes.count && bytes[i] > 32 && ![123,125,91,93].contains(bytes[i]) { i += 1 }
            guard i > start, i - start <= 128 else { throw PDFUnsupported("Type 1 token") }
            return String(decoding: bytes[start..<i], as: UTF8.self)
        }
        mutating func payload() throws -> Data {
            let length = try require(Int(word()))
            guard (1...65535).contains(length), ["RD","-|"].contains(try word()), i + length < bytes.count,
                  bytes[i] <= 32 else { throw PDFUnsupported("Type 1 binary length") }
            i += 1
            defer { i += length }
            return Data(bytes[i..<(i + length)])
        }
    }

    // Type 2 closes contours implicitly. Both formats keep the last relative
    // point across closepath. Fold the Type 1 side bearing into the first move.
    private static func convert(_ code: [UInt8]) throws -> Data {
        var i = 0, stack = [Int](), result = Data()
        var bearing: Int?, moved = false
        func next() throws -> Int {
            guard i < code.count else { throw PDFUnsupported("Type 1 charstring") }
            defer { i += 1 }
            return Int(code[i])
        }
        func emit(_ n: Int) throws {
            guard let value = Int16(exactly: n) else { throw PDFUnsupported("Type 1 coordinate") }
            result.append(28)
            result += withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        while i < code.count {
            let op = try next()
            if op >= 32 {
                guard stack.count < 24 else { throw PDFUnsupported("Type 1 operand stack") }
                switch op {
                case 32...246: stack.append(op - 139)
                case 247...250: stack.append(try (op - 247) * 256 + next() + 108)
                case 251...254: stack.append(try -(op - 251) * 256 - next() - 108)
                default:
                    var n: Int32 = 0
                    for _ in 0..<4 { n = try (n << 8) | Int32(next()) }
                    stack.append(Int(n))
                }
                continue
            }
            switch (op, stack.count) {
            case (13, 2) where bearing == nil:
                bearing = stack[0]
                try emit(stack[1])
            case (1, 2), (3, 2), (9, 0): break
            case (12, 6):
                guard [1, 2].contains(try next()) else { throw PDFUnsupported("Type 1 hint") }
            case (4, 1), (21, 2), (22, 1):
                let dx = op == 4 ? 0 : stack[0]
                try emit(dx + (moved ? 0 : try require(bearing)))
                try emit(op == 22 ? 0 : stack[stack.count - 1])
                result.append(21)
                moved = true
            case (5, 2), (6, 1), (7, 1), (8, 6), (30, 4), (31, 4):
                guard moved else { throw PDFUnsupported("Type 1 missing move") }
                for value in stack { try emit(value) }
                result.append(UInt8(op))
            case (14, 0) where bearing != nil && i == code.count:
                result.append(14)
                return result
            default: throw PDFUnsupported("Type 1 charstring operator")
            }
            guard result.count < 65535 else { throw PDFUnsupported("Type 1 outline size") }
            stack.removeAll(keepingCapacity: true)
        }
        throw PDFUnsupported("Type 1 missing endchar")
    }
}
