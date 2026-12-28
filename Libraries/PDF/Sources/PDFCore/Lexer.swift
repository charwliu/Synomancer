import Foundation

enum Operand {
    case value(Double)
    case name(String)
    case bytes([UInt8])
    case array([Operand])
    case properties([String: Operand])
    case op(String)
    func scalar() throws -> Double {
        guard case .value(let x) = self else { throw PDFUnsupported("number") }
        return x
    }
    func key() throws -> String {
        guard case .name(let s) = self else { throw PDFUnsupported("resource name") }
        return s
    }
}

/// Account for every operator, including ones a CGPDFScanner callback table would skip.
struct Lexer {
    // Only used synchronously inside the content stream’s withUnsafeBytes scope.
    let data: UnsafeRawBufferPointer
    var i = 0
    var byte: UInt8? { i < data.count ? data[i] : nil }
    mutating func take() throws -> UInt8 {
        defer { i += 1 }
        return try require(byte, "truncated content")
    }
    func space(_ c: UInt8) -> Bool { [0, 9, 10, 12, 13, 32].contains(c) }
    func hex(_ c: UInt8) throws -> UInt8 {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: throw PDFUnsupported("hex digit")
        }
    }
    mutating func next(decodeParms: Bool = false) throws -> Operand? {
        var remaining = 4096
        return try next(inArray: false, inDictionary: false, decodeParms: decodeParms, depth: 0, remaining: &remaining)
    }

    // Only property lists allow nested direct objects. Keep TJ and inline
    // filter arrays flat, and never interpret a property value as an operator.
    private mutating func next(inArray: Bool, inDictionary: Bool, decodeParms: Bool,
                               depth: Int, remaining: inout Int) throws -> Operand? {
        while let c = byte {
            if space(c) { i += 1 } else if c == 37 { while let b = byte, b != 10 && b != 13 { i += 1 } } else { break }
        }
        guard let c = byte else {
            if inArray || inDictionary { throw PDFUnsupported("unterminated array") }
            return nil
        }
        if c == 62 && inDictionary && i + 1 < data.count && data[i + 1] == 62 {
            i += 2
            return nil
        }
        if c == 93 && inArray {
            i += 1
            return nil
        }
        if depth > 0 {
            guard depth <= 16, remaining > 0 else { throw PDFUnsupported("property object budget") }
            remaining -= 1
        }
        if c == 60 && (!inArray || decodeParms || depth > 0) && i + 1 < data.count && data[i + 1] == 60 {
            i += 2
            var pairs = [String: Operand]()
            while let item = try next(inArray: false, inDictionary: true, decodeParms: false,
                                      depth: depth + 1, remaining: &remaining) {
                let key = try item.key()
                guard pairs.count < 64, pairs[key] == nil,
                      let value = try next(inArray: false, inDictionary: true, decodeParms: false,
                                           depth: depth + 1, remaining: &remaining) else {
                    throw PDFUnsupported("marked properties")
                }
                pairs[key] = value
            }
            return .properties(pairs)
        }
        if c == 91 && (!inArray || depth > 0) {
            i += 1
            var items = [Operand]()
            while let t = try next(inArray: true, inDictionary: false, decodeParms: decodeParms,
                                   depth: depth == 0 ? 0 : depth + 1, remaining: &remaining) {
                guard items.count < (decodeParms ? 8 : 65536) else { throw PDFUnsupported("array budget") }
                items.append(t)
            }
            return .array(items)
        }
        var bytes = [UInt8]()
        if c == 60 {
            i += 1
            var high: UInt8?
            while true {
                let b = try take()
                if b == 62 { break }
                if space(b) { continue }
                if let h = high {
                    bytes.append(try h << 4 | hex(b))
                    high = nil
                } else {
                    high = try hex(b)
                }
            }
            if let high { bytes.append(high << 4) }
            return .bytes(bytes)
        }
        if c == 40 {
            i += 1
            var depth = 1
            while depth > 0 {
                var b = try take()
                if b == 40 { depth += 1 }
                if b == 41 {
                    depth -= 1
                    if depth == 0 { break }
                }
                if b == 92 {
                    b = try take()
                    if b == 10 || b == 13 {
                        if b == 13 && byte == 10 { i += 1 }
                        continue
                    }
                    if (48...55).contains(b) {
                        b -= 48
                        for _ in 0..<2 {
                            guard let x = byte, (48...55).contains(x) else { break }
                            b = b << 3 | (x - 48)
                            i += 1
                        }
                    } else {
                        b = [110: 10, 114: 13, 116: 9, 98: 8, 102: 12][b] ?? b
                    }
                } else if b == 13 {
                    if byte == 10 { i += 1 }
                    b = 10
                }
                bytes.append(b)
            }
            return .bytes(bytes)
        }
        // Numeric operands and operators dominate text streams. Read them
        // directly from the bounded stream, copying only escaped PDF names.
        if c == 47 { i += 1 }
        let start = i
        var escaped = false
        while let b = byte, !space(b), ![40, 41, 60, 62, 91, 93, 123, 125, 47, 37].contains(b) {
            guard (escaped ? bytes.count : i - start) < 256 else { throw PDFUnsupported("token length") }
            if c == 47 && b == 35 {
                if !escaped {
                    bytes.append(contentsOf: data[start..<i])
                    escaped = true
                }
                i += 1
                let h = try take()
                let l = try take()
                bytes.append(try hex(h) << 4 | hex(l))
            } else {
                if escaped { bytes.append(b) }
                i += 1
            }
        }
        if escaped {
            guard !bytes.contains(0), let name = String(bytes: bytes, encoding: .utf8) else {
                throw PDFUnsupported("delimiter")
            }
            return .name(name)
        }
        let token = UnsafeRawBufferPointer(rebasing: data[start..<i])
        guard !token.isEmpty, let s = String(bytes: token, encoding: .utf8) else {
            throw PDFUnsupported("delimiter")
        }
        if c == 47 { return .name(s) }
        if (48...57).contains(c) || c == 43 || c == 45 || c == 46,
           token.allSatisfy({ (48...57).contains($0) || [43, 45, 46].contains($0) }),
           let n = Double(s), abs(n) < 1e8 {
            return .value(n)
        }
        if depth > 0 && s != "true" && s != "false" && s != "null" {
            throw PDFUnsupported("marked value")
        }
        return .op(s)
    }
}
