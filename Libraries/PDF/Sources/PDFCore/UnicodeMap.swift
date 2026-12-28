import CoreGraphics
import Foundation

// Width zero denotes a length-tagged embedded encoding. ToUnicode maps source codes, not CIDs.
struct UnicodeMap {
    var values = [Int: String]()

    init(_ data: Data, width: Int) throws {
        guard data.count <= 4 << 20, (0...2).contains(width) else { throw PDFUnsupported("CMap size") }
        try data.withUnsafeBytes { raw in
            var lexer = Lexer(data: raw)
            func code() throws -> Int {
                guard case .bytes(let bytes) = try lexer.next(), (width == 0 ? (1...2).contains(bytes.count) : bytes.count == width) else {
                    throw PDFUnsupported("CMap code width")
                }
                let value = bytes.reduce(0) { $0 * 256 + Int($1) }
                return width == 0 && bytes.count == 1 ? CIDEncoding.single + value : value
            }
            var budget = 4 << 20
            func insert(_ key: Int, _ bytes: [UInt8]) throws {
                budget -= bytes.count
                guard budget >= 0, !bytes.isEmpty, bytes.count <= 512, bytes.count.isMultiple(of: 2),
                    let value = String(bytes: bytes, encoding: .utf16BigEndian),
                    values.updateValue(value, forKey: key) == nil
                else { throw PDFUnsupported("CMap mapping") }
            }
            var count: Int?
            while let token = try lexer.next() {
                try Task.checkCancellation()
                if case .value(let n) = token {
                    count = Int(exactly: n)
                    continue
                }
                defer { count = nil }
                guard case .op(let op) = token else { continue }
                if op == "usecmap" { throw PDFUnsupported("inherited CMap") }
                guard op == "beginbfchar" || op == "beginbfrange" else { continue }
                guard let count, (0...65536).contains(count) else { throw PDFUnsupported("CMap count") }
                for _ in 0..<count {
                    let low = try code()
                    let high = op == "beginbfchar" ? low : try code()
                    guard high >= low, high >> 16 == low >> 16 else { throw PDFUnsupported("reversed CMap range") }
                    switch try lexer.next() {
                    case .bytes(var bytes):
                        for key in low...high {
                            try insert(key, bytes)
                            if key != high {
                                guard let last = bytes.last, last < 255 else { throw PDFUnsupported("CMap overflow") }
                                bytes[bytes.count - 1] = last + 1
                            }
                        }
                    case .array(let items) where op == "beginbfrange" && items.count == high - low + 1:
                        for (offset, item) in items.enumerated() {
                            guard case .bytes(let bytes) = item else { throw PDFUnsupported("CMap array") }
                            try insert(low + offset, bytes)
                        }
                    default: throw PDFUnsupported("CMap destination")
                    }
                }
                guard case .op(let end) = try lexer.next(), end == "end" + op.dropFirst(5) else {
                    throw PDFUnsupported("CMap terminator")
                }
            }
        }
    }
}

extension PageFont {
    func loadUnicode(_ root: Dict) throws {
        guard unicode == nil else { return }
        if has(root, "ToUnicode") {
            let s = try require(stream(root, "ToUnicode"))
            guard let d = CGPDFStreamGetDictionary(s), !has(d, "UseCMap") else { throw PDFUnsupported("UseCMap") }
            unicode = try UnicodeMap(decoded(s), width: simple ? 1 : cidEncoding == nil ? 2 : 0).values
        } else {
            unicode = [:]
        }
    }

    func text(_ code: Int) -> String? {
        if let value = unicode?[code] { return value }
        return simple ? decodedCharacter(code) : nil
    }
}
