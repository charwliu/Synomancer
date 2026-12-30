import Foundation

extension ImageDecoder {
    /// Embedded T.88 segments, MSB first, zero for black as required by PDF.
    @_spi(PDFRendering) public static func jbig2Samples(_ input: Data, globals: Data,
                                                       width: Int, height: Int) throws -> Data {
        guard (1...65535).contains(width), (1...65535).contains(height),
              width * height <= 64 << 20, input.count <= 64 << 20,
              globals.count <= 16 << 20 else { throw BilevelError.limit }
        var page = JBIGPage(width: width, height: height)
        try page.read(globals, shared: true)
        try page.read(input, shared: false)
        guard !page.output.isEmpty else { throw BilevelError.malformed }
        return page.output
    }
}

private struct SegmentReader {
    var bytes: ArraySlice<UInt8>
    mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count <= bytes.count else { throw BilevelError.malformed }
        defer { bytes.removeFirst(count) }
        return bytes.prefix(count)
    }

    mutating func number(_ count: Int = 1) throws -> Int {
        try take(count).reduce(0) { ($0 << 8) | Int($1) }
    }

    mutating func adaptive(_ template: Int) throws -> [(Int, Int)] {
        try (0..<(template == 0 ? 4 : 1)).map { _ in
            let dx = Int(Int8(truncatingIfNeeded: try number()))
            let dy = Int(Int8(truncatingIfNeeded: try number()))
            guard dy < 0 || (dy == 0 && dx < 0) else { throw BilevelError.malformed }
            return (dx, dy)
        }
    }
}

private struct Symbol {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

private struct JBIGPage {
    let width: Int
    let height: Int
    var output = Data()
    var flags = 0
    var dictionaries = [Int: [Symbol]]()
    var seen = Set<Int>()
    var budget = 128 << 20

    mutating func charge(_ amount: Int) throws {
        guard amount >= 0, amount <= budget else { throw BilevelError.limit }
        budget -= amount
    }

    mutating func read(_ data: Data, shared: Bool) throws {
        var stream = SegmentReader(bytes: Array(data)[...])
        while !stream.bytes.isEmpty {
            try Task.checkCancellation()
            let id = try stream.number(4)
            guard seen.count < 65536, seen.insert(id).inserted else { throw BilevelError.malformed }
            let header = try stream.number()
            let kind = header & 63
            let short = try stream.number()
            var count = short >> 5
            if count == 7 {
                count = try ((short & 31) << 24) | stream.number(3)
                _ = try stream.take((count + 8) / 8)
            } else if count > 4 { throw BilevelError.malformed }
            guard count <= 65536 else { throw BilevelError.limit }
            var symbols = [Symbol]()
            for _ in 0..<count {
                let ref = try stream.number(id <= 256 ? 1 : id <= 65536 ? 2 : 4)
                guard let entries = dictionaries[ref], symbols.count + entries.count <= 65536 else {
                    throw BilevelError.unsupported
                }
                try charge(32 * entries.count + 1)
                symbols += entries
            }
            let association = try stream.number(header & 64 == 0 ? 1 : 4)
            guard !shared || association == 0 else { throw BilevelError.malformed }
            let size = try stream.number(4)
            var body = SegmentReader(bytes: try stream.take(size))
            switch kind {
            case 0:
                dictionaries[id] = try dictionary(&body, symbols)
            case 48:
                guard !shared, output.isEmpty, try body.number(4) == width else { throw BilevelError.malformed }
                let rows = try body.number(4)
                guard rows == height || rows == 0xffffffff else { throw BilevelError.malformed }
                _ = try body.take(8)
                flags = try body.number()
                _ = try body.take(2)
                output = Data(repeating: flags & 4 == 0 ? 255 : 0, count: ((width + 7) / 8) * height)
            case 6, 7, 38, 39:
                guard !output.isEmpty else { throw BilevelError.malformed }
                try region(&body, symbols, text: kind < 8)
            case 49, 50, 51, 52: break
            case 62:
                guard try body.number(4) < 0x80000000 else { throw BilevelError.unsupported }
            default: throw BilevelError.unsupported
            }
        }
    }

    mutating func dictionary(_ body: inout SegmentReader, _ imported: [Symbol]) throws -> [Symbol] {
        let options = try body.number(2)
        guard options & ~0x300 == 0 else { throw BilevelError.unsupported }
        let template = options >> 8
        let adaptive = try body.adaptive(template)
        let exported = try body.number(4), total = try body.number(4) + imported.count
        guard total <= 65536, exported <= total else { throw BilevelError.limit }
        try charge(total * 64)
        let coder = try JBIGArithmetic(body.bytes)
        var symbols = imported
        var h = 0
        while symbols.count < total {
            try Task.checkCancellation()
            h += try coder.required(.dh)
            let start = symbols.count
            var w = 0
            while let delta = coder.integer(.dw) {
                w += delta
                guard symbols.count < total, (1...65535).contains(w), (1...65535).contains(h) else {
                    throw BilevelError.malformed
                }
                try charge(w * h)
                let bits = try coder.bitmap(w, h, template: template, adaptive: adaptive, prediction: false)
                symbols.append(Symbol(width: w, height: h, pixels: bits))
            }
            guard symbols.count > start else { throw BilevelError.malformed }
        }
        var result = [Symbol]()
        var index = 0, runs = 0
        while index < total {
            let n = try coder.required(.ex)
            guard n >= 0, index + n <= total, runs <= total * 2 else { throw BilevelError.malformed }
            if runs & 1 != 0 { result += symbols[index..<(index+n)] }
            index += n
            runs += 1
        }
        guard result.count == exported else { throw BilevelError.malformed }
        return result
    }

    static func combine(_ a: UInt8, _ b: UInt8, _ op: Int) -> UInt8 {
        switch op {
        case 0: a | b
        case 1: a & b
        case 2: a ^ b
        case 3: a ^ b ^ 1
        default: b
        }
    }

    mutating func region(_ body: inout SegmentReader, _ symbols: [Symbol], text: Bool) throws {
        let w = try body.number(4), h = try body.number(4)
        let left = try body.number(4), top = try body.number(4)
        let regionFlags = try body.number()
        let op = flags & 64 != 0 ? regionFlags & 7 : (flags >> 3) & 3
        guard (1...65535).contains(w), (1...65535).contains(h), op <= 4,
              regionFlags & 8 == 0 else { throw BilevelError.unsupported }
        try charge(w * h)
        let bits: [UInt8]
        if text {
            bits = try textPixels(&body, symbols, w, h)
        } else {
            let options = try body.number()
            guard options < 16 else { throw BilevelError.unsupported }
            if options & 1 != 0 {
                let packed = try ImageDecoder.faxSamples(Data(body.bytes), width: w, height: h,
                    k: -1, endOfLine: false, byteAlign: false, blackIsOne: true)
                bits = (0..<(w*h)).map { (packed[($0 / w) * ((w+7)/8) + ($0 % w)/8] >> (7 - ($0 % w & 7))) & 1 }
            } else {
                let template = (options >> 1) & 3
                let adaptive = try body.adaptive(template)
                bits = try JBIGArithmetic(body.bytes).bitmap(w, h, template: template,
                    adaptive: adaptive, prediction: options & 8 != 0)
            }
        }
        guard left < width, top < height else { return }
        for y in 0..<min(h, height-top) {
            try Task.checkCancellation()
            for x in 0..<min(w, width-left) {
                let i = (top+y) * ((width+7)/8) + (left+x)/8
                let mask: UInt8 = 128 >> ((left+x) & 7)
                let old: UInt8 = output[i] & mask == 0 ? 1 : 0
                if Self.combine(old, bits[y*w+x], op) != old { output[i] ^= mask }
            }
        }
    }

    mutating func textPixels(_ body: inout SegmentReader, _ symbols: [Symbol],
                             _ w: Int, _ h: Int) throws -> [UInt8] {
        let options = try body.number(2)
        guard options & 3 == 0, !symbols.isEmpty else { throw BilevelError.unsupported }
        let strip = 1 << ((options >> 2) & 3)
        let top = options & 16 != 0, right = options & 32 != 0, transpose = options & 64 != 0
        let offset = Int(Int16(truncatingIfNeeded: options << 1) >> 11)
        let count = try body.number(4)
        try charge(count * 16)
        var bits = [UInt8](repeating: UInt8((options >> 9) & 1), count: w*h)
        let coder = try JBIGArithmetic(body.bytes)
        var t = try -coder.required(.dt), first = 0, placed = 0
        while placed < count {
            t += try coder.required(.dt)
            first += try coder.required(.fs)
            var s = first
            repeat {
                try Task.checkCancellation()
                let line = t * strip + (strip > 1 ? try coder.required(.it) : 0)
                let id = coder.identifier(count: symbols.count)
                guard id < symbols.count, placed < count else { throw BilevelError.malformed }
                let symbol = symbols[id]
                try charge(symbol.pixels.count)
                let advance = (transpose ? symbol.height : symbol.width) - 1
                let before = transpose ? !top : right
                if before { s += advance }
                let left = (transpose ? line : s) - (right ? symbol.width - 1 : 0)
                let row = (transpose ? s : line) - (top ? 0 : symbol.height - 1)
                for y in 0..<symbol.height where (0..<h).contains(row+y) {
                    for x in 0..<symbol.width where (0..<w).contains(left+x) {
                        let i = (row+y)*w+left+x
                        bits[i] = Self.combine(bits[i], symbol.pixels[y*symbol.width+x], (options >> 7) & 3)
                    }
                }
                placed += 1
                guard let delta = coder.integer(.ds) else { break }
                s += (before ? 0 : advance) + delta + offset
            } while true
        }
        return bits
    }
}
