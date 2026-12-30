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
        guard count >= 0, count <= bytes.count else { throw BilevelError.malformed }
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

struct JBIGSymbol {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

private struct JBIGPage {
    let width: Int
    let height: Int
    var output = Data()
    var flags = 0
    var dictionaries = [Int: [JBIGSymbol]]()
    struct Retained {
        let templates: Int
        let contexts: JBIGArithmetic.BitmapContexts
    }
    var retained = [Int: Retained]()
    var patterns = [Int: [JBIGSymbol]]()
    var intermediates = [Int: JBIGSymbol]()
    var tables = [Int: JBIGHuffman]()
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
            var symbols = [JBIGSymbol]()
            var custom = [JBIGHuffman]()
            var pattern: [JBIGSymbol]?
            var lastDictionary: Int?
            var reference: JBIGSymbol?
            for _ in 0..<count {
                let ref = try stream.number(id <= 256 ? 1 : id <= 65536 ? 2 : 4)
                if let table = tables[ref] { custom.append(table) }
                else if let palette = patterns[ref], pattern == nil { pattern = palette }
                else if let bitmap = intermediates[ref], reference == nil { reference = bitmap }
                else if let entries = dictionaries[ref], symbols.count + entries.count <= 65536 {
                    try charge(32 * entries.count + 1)
                    lastDictionary = ref
                    symbols += entries
                } else { throw BilevelError.malformed }
            }
            let association = try stream.number(header & 64 == 0 ? 1 : 4)
            guard !shared || association == 0 else { throw BilevelError.malformed }
            let size = try stream.number(4)
            var body = try stream.segment(kind: kind, size: size)
            switch kind {
            case 0:
                dictionaries[id] = try dictionary(&body, symbols, custom, id: id, previous: lastDictionary)
            case 53:
                try charge(body.bytes.count * 16)
                tables[id] = try JBIGHuffman(custom: body.bytes)
            case 16:
                patterns[id] = try palette(&body)
            case 48:
                guard !shared, output.isEmpty, try body.number(4) == width else { throw BilevelError.malformed }
                let rows = try body.number(4)
                guard rows == height || rows == 0xffffffff else { throw BilevelError.malformed }
                _ = try body.take(8)
                flags = try body.number()
                _ = try body.take(2)
                output = Data(repeating: flags & 4 == 0 ? 255 : 0, count: ((width + 7) / 8) * height)
            case 4, 6, 7, 20, 22, 23, 36, 38, 39, 40, 42, 43:
                guard !output.isEmpty else { throw BilevelError.malformed }
                try region(&body, symbols, id: id, kind: kind, pattern: pattern, reference: reference, custom: custom)
            case 49, 50, 51, 52: break
            case 62:
                guard try body.number(4) < 0x80000000 else { throw BilevelError.unsupported }
            default: throw BilevelError.unsupported
            }
        }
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

    mutating func region(_ body: inout SegmentReader, _ symbols: [JBIGSymbol], id: Int, kind: Int,
                         pattern: [JBIGSymbol]?, reference: JBIGSymbol?, custom: [JBIGHuffman]) throws {
        let w = try body.number(4), h = try body.number(4)
        let left = try body.number(4), top = try body.number(4)
        let regionFlags = try body.number()
        let op = flags & 64 != 0 ? regionFlags & 7 : (flags >> 3) & 3
        guard (1...65535).contains(w), (1...65535).contains(h), op <= 4,
              regionFlags & 8 == 0 else { throw BilevelError.unsupported }
        try charge(w * h)
        let bits: [UInt8]
        if kind < 8 {
            let options = try body.number(2)
            let selectors = options & 1 != 0 ? try body.number(2) : 0
            let at = try body.refinementPoints(options & 0x8002 == 2)
            let count = try body.number(4)
            let decoder = try SymbolDecoder(body.bytes, huffman: options & 1 != 0, custom: custom)
            try decoder.textTables(selectors, count: symbols.count, refine: options & 2 != 0)
            bits = try textPixels(decoder, symbols, w, h, options: options, at: at, count: count)
        } else if kind < 24 {
            guard let pattern else { throw BilevelError.malformed }
            bits = try halftone(&body, pattern, w, h)
        } else if kind >= 40 {
            let options = try body.number()
            guard options <= 3 else { throw BilevelError.malformed }
            let at = try body.refinementPoints(options & 1 == 0)
            let base: JBIGSymbol
            if let reference { base = reference }
            else {
                try charge(w*h)
                var source = [UInt8](repeating: 0, count: w*h)
                for y in 0..<min(h, max(0, height-top)) {
                    for x in 0..<min(w, max(0, width-left)) {
                        let byte = output[(top+y)*((width+7)/8)+(left+x)/8]
                        source[y*w+x] = 1 ^ ((byte >> (7-((left+x)&7))) & 1)
                    }
                }
                base = JBIGSymbol(width: w, height: h, pixels: source)
            }
            bits = try JBIGArithmetic(body.bytes).refine(base, width: w, height: h, dx: 0, dy: 0,
                                                        adaptive: at, prediction: options & 2 != 0)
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
        if kind & 3 == 0 {
            intermediates[id] = JBIGSymbol(width: w, height: h, pixels: bits)
            return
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

    mutating func textPixels(_ coder: SymbolDecoder, _ symbols: [JBIGSymbol],
                             _ w: Int, _ h: Int, options: Int, at: [(Int,Int)], count: Int,
                             codeCount: Int? = nil) throws -> [UInt8] {
        guard !symbols.isEmpty else { throw BilevelError.malformed }
        let strip = 1 << ((options >> 2) & 3)
        let top = options & 16 != 0, right = options & 32 != 0, transpose = options & 64 != 0
        let offset = Int(Int16(truncatingIfNeeded: options << 1) >> 11)
        try charge(count * 16)
        var bits = [UInt8](repeating: UInt8((options >> 9) & 1), count: w*h)
        var t = try -coder.required(.dt), first = 0, placed = 0
        while placed < count {
            t += try coder.required(.dt)
            first += try coder.required(.fs)
            var s = first
            repeat {
                try Task.checkCancellation()
                let line = t * strip + (strip > 1 ? try coder.stripOffset(strip) : 0)
                let id = try coder.identifier(count: codeCount ?? symbols.count)
                guard id < symbols.count, placed < count else { throw BilevelError.malformed }
                var symbol = symbols[id]
                if options & 2 != 0, try coder.refineFlag() {
                    let dw = try coder.required(.rdw), dh = try coder.required(.rdh)
                    let dx = try coder.required(.rdx) + (dw >> 1), dy = try coder.required(.rdy) + (dh >> 1)
                    let sw = symbol.width + dw, sh = symbol.height + dh
                    guard (1...65535).contains(sw), (1...65535).contains(sh) else { throw BilevelError.limit }
                    try charge(sw*sh)
                    symbol = try coder.refine(symbol, sw, sh, dx, dy, at)
                }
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
                guard let delta = try coder.integer(.ds) else { break }
                s += (before ? 0 : advance) + delta + offset
            } while true
        }
        return bits
    }
}

private extension SegmentReader {
    mutating func refinementPoints(_ enabled: Bool) throws -> [(Int,Int)] {
        guard enabled else { return [] }
        var points = try adaptive(1)
        points.append((Int(Int8(truncatingIfNeeded: try number())), Int(Int8(truncatingIfNeeded: try number()))))
        return points
    }

    // Unknown-length immediate generic regions end with a coding-specific
    // marker and an explicit row count, not the beginning of the next segment.
    mutating func segment(kind: Int, size: Int) throws -> Self {
        if size != 0xffffffff { return Self(bytes: try take(size)) }
        guard kind == 38, bytes.count >= 24 else { throw BilevelError.malformed }
        let start = bytes.startIndex
        let options = bytes[start+17]
        let mmr = options & 1 != 0
        let header = mmr ? 18 : (options & 6 == 0 ? 26 : 20)
        let h = bytes.dropFirst(4).prefix(4).reduce(0) { $0 * 256 + Int($1) }
        var index = start + header
        while index <= bytes.endIndex - 6 {
            if index & 65535 == 0 { try Task.checkCancellation() }
            if bytes[index] == (mmr ? 0 : 255), bytes[index+1] == (mmr ? 0 : 172) {
                let rows = bytes[(index+2)..<(index+6)].reduce(0) { $0 * 256 + Int($1) }
                if rows == h || (h == 0xffffffff && (1...65535).contains(rows)) {
                    var body = try take(index-start+2)
                    let count = try take(4)
                    if rows != h { body.replaceSubrange((start+4)..<(start+8), with: count) }
                    return Self(bytes: body)
                }
            }
            index += 1
        }
        throw BilevelError.malformed
    }
}

private final class SymbolDecoder {
    typealias Procedure = JBIGArithmetic.Procedure
    let bits: JBIGBits?
    let arithmetic: JBIGArithmetic?
    var tables = [Procedure: JBIGHuffman]()
    var refinementContexts: JBIGArithmetic.BitmapContexts?
    var ids: JBIGHuffman?
    var size: JBIGHuffman?
    var custom: ArraySlice<JBIGHuffman>

    init(_ bytes: ArraySlice<UInt8>, huffman: Bool, custom: [JBIGHuffman]) throws {
        self.custom = custom[...]
        bits = huffman ? JBIGBits(bytes) : nil
        arithmetic = huffman ? nil : try JBIGArithmetic(bytes)
    }

    func select(_ first: Int, _ selector: Int, max: Int = 1) throws -> JBIGHuffman {
        if selector == 3, let table = custom.popFirst() { return table }
        guard selector <= max else { throw BilevelError.malformed }
        return try JBIGHuffman.standard(first + selector)
    }

    func textTables(_ flags: Int, count: Int, refine: Bool) throws {
        guard let bits else { return }
        ids = try bits.symbolTable(count)
        tables[.fs] = try select(6, flags & 3)
        tables[.ds] = try select(8, (flags >> 2) & 3, max: 2)
        tables[.dt] = try select(11, (flags >> 4) & 3, max: 2)
        if refine {
            for (i, key) in [Procedure.rdw, .rdh, .rdx, .rdy].enumerated() {
                tables[key] = try select(14, (flags >> (6 + i * 2)) & 3)
            }
            size = try select(1, flags & 0x4000 == 0 ? 0 : 3)
        }
    }

    func integer(_ key: Procedure) throws -> Int? {
        if let arithmetic { return arithmetic.integer(key) }
        guard let bits, let table = tables[key] else { throw BilevelError.malformed }
        return try table.value(bits)
    }

    func required(_ key: Procedure) throws -> Int {
        guard let value = try integer(key), Int32(exactly: value) != nil else { throw BilevelError.malformed }
        return value
    }

    func identifier(count: Int) throws -> Int {
        if let bits {
            if let ids { return try ids.required(bits) }
            return try bits.read(max(1, Int.bitWidth - (count - 1).leadingZeroBitCount))
        }
        guard let arithmetic else { throw BilevelError.malformed }
        return arithmetic.identifier(count: count)
    }

    func stripOffset(_ strip: Int) throws -> Int {
        if let bits { return try bits.read(strip.trailingZeroBitCount) }
        return try required(.it)
    }

    func refineFlag() throws -> Bool {
        if let bits { return try bits.read(1) == 1 }
        return try required(.ri) != 0
    }

    func refine(_ symbol: JBIGSymbol, _ w: Int, _ h: Int, _ dx: Int, _ dy: Int,
                _ at: [(Int,Int)]) throws -> JBIGSymbol {
        let coder: JBIGArithmetic
        if let arithmetic { coder = arithmetic }
        else if let bits, let size { coder = try JBIGArithmetic(bits.bytes(size.required(bits))) }
        else { throw BilevelError.malformed }
        if let refinementContexts { coder.bitmapContexts = refinementContexts }
        let pixels = try coder.refine(symbol, width: w, height: h, dx: dx, dy: dy, adaptive: at)
        if arithmetic == nil { refinementContexts = coder.bitmapContexts }
        return JBIGSymbol(width: w, height: h, pixels: pixels)
    }
}

private extension JBIGPage {
    mutating func dictionary(_ body: inout SegmentReader, _ imported: [JBIGSymbol],
                             _ custom: [JBIGHuffman], id: Int, previous: Int?) throws -> [JBIGSymbol] {
        let options = try body.number(2)
        guard options & 0xe000 == 0 else { throw BilevelError.unsupported }
        let huffman = options & 1 != 0, aggregate = options & 2 != 0
        let template = (options >> 10) & 3
        let adaptive = huffman ? [] : try body.adaptive(template)
        let at = try body.refinementPoints(aggregate && options & 4096 == 0)
        let exported = try body.number(4), total = try body.number(4) + imported.count
        guard total <= 65536, exported <= total else { throw BilevelError.limit }
        try charge(total * 64)
        let coder = try SymbolDecoder(body.bytes, huffman: huffman, custom: custom)
        let templates = options & 0x1c00
        guard !huffman || aggregate || options & 0x300 == 0 else { throw BilevelError.malformed }
        if options & 0x100 != 0 {
            guard let previous, let saved = retained[previous], saved.templates == templates else {
                throw BilevelError.malformed
            }
            if let arithmetic = coder.arithmetic { arithmetic.bitmapContexts = saved.contexts }
            else { coder.refinementContexts = saved.contexts }
        }
        if huffman {
            coder.tables[.dh] = try coder.select(4, (options >> 2) & 3)
            coder.tables[.dw] = try coder.select(2, (options >> 4) & 3)
            coder.tables[.ex] = try JBIGHuffman.standard(1)
            coder.size = try coder.select(1, options & 64 == 0 ? 0 : 3)
            coder.tables[.ai] = try coder.select(1, options & 128 == 0 ? 0 : 3)
            if aggregate {
                coder.size = try JBIGHuffman.standard(1)
                coder.tables[.fs] = try JBIGHuffman.standard(6)
                coder.tables[.ds] = try JBIGHuffman.standard(8)
                coder.tables[.dt] = try JBIGHuffman.standard(11)
                for key in [SymbolDecoder.Procedure.rdw, .rdh, .rdx, .rdy] {
                    coder.tables[key] = try JBIGHuffman.standard(15)
                }
            }
        }
        var symbols = imported
        var h = 0
        while symbols.count < total {
            try Task.checkCancellation()
            h += try coder.required(.dh)
            var widths = [Int](), w = 0
            let start = symbols.count
            while let delta = try coder.integer(.dw) {
                w += delta
                guard start + widths.count < total, (1...65535).contains(w), (1...65535).contains(h)
                else { throw BilevelError.malformed }
                widths.append(w)
                try charge(w*h)
                if aggregate {
                    let n = try coder.required(.ai)
                    guard n > 0 else { throw BilevelError.malformed }
                    if n == 1 {
                        let index = try coder.identifier(count: total)
                        guard symbols.indices.contains(index) else { throw BilevelError.malformed }
                        let dx = try coder.required(.rdx), dy = try coder.required(.rdy)
                        let symbol = try coder.refine(symbols[index], w, h, dx, dy, at)
                        symbols.append(symbol)
                    } else {
                        let bits = try textPixels(coder, symbols, w, h, options: 18, at: at, count: n, codeCount: total)
                        symbols.append(JBIGSymbol(width: w, height: h, pixels: bits))
                    }
                } else if let arithmetic = coder.arithmetic {
                    let bits = try arithmetic.bitmap(w, h, template: template, adaptive: adaptive, prediction: false)
                    symbols.append(JBIGSymbol(width: w, height: h, pixels: bits))
                }
            }
            guard !widths.isEmpty else { throw BilevelError.malformed }
            if !aggregate, let bits = coder.bits, let size = coder.size {
                let length = try size.required(bits)
                let width = widths.reduce(0, +)
                let raw = try bits.bytes(length == 0 ? ((width+7)/8)*h : length)
                let packed = length == 0 ? Data(raw) : try ImageDecoder.faxSamples(Data(raw), width: width, height: h,
                    k: -1, endOfLine: false, byteAlign: false, blackIsOne: true)
                let pixels = try unpack(packed, width, h)
                try charge(width*h)
                symbols += try split(pixels, widths, h)
            }
        }
        var result = [JBIGSymbol]()
        var index = 0, runs = 0
        while index < total {
            let n = try coder.required(.ex)
            guard n >= 0, index + n <= total, runs <= total * 2 else { throw BilevelError.malformed }
            if runs & 1 != 0 { result += symbols[index..<(index+n)] }
            index += n
            runs += 1
        }
        guard result.count == exported else { throw BilevelError.malformed }
        if options & 0x200 != 0 {
            try charge(65536 + 8192)
            let contexts = coder.arithmetic?.bitmapContexts ?? coder.refinementContexts ?? .init()
            retained[id] = Retained(templates: templates, contexts: contexts)
        }
        return result
    }

    func unpack(_ packed: Data, _ w: Int, _ h: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: w*h)
        for row in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w {
                pixels[row*w+x] = (packed[row*((w+7)/8)+x/8] >> (7-(x&7))) & 1
            }
        }
        return pixels
    }

    func split(_ pixels: [UInt8], _ widths: [Int], _ h: Int) throws -> [JBIGSymbol] {
        let stride = widths.reduce(0, +)
        var x = 0
        return try widths.map { w in
            try Task.checkCancellation()
            var slice = [UInt8]()
            slice.reserveCapacity(w*h)
            for y in 0..<h {
                let start = y*stride + x
                slice += pixels[start..<(start+w)]
            }
            x += w
            return JBIGSymbol(width: w, height: h, pixels: slice)
        }
    }
}

private extension JBIGPage {
    func offsets(_ template: Int, first: (Int, Int)) -> [(Int, Int)] {
        template == 0 ? [first, (-3,-1), (2,-2), (-2,-2)] : [first]
    }

    mutating func palette(_ body: inout SegmentReader) throws -> [JBIGSymbol] {
        let flags = try body.number(), w = try body.number(), h = try body.number()
        let count = try body.number(4) + 1
        guard flags < 8, w > 0, h > 0, count <= 65536 else { throw BilevelError.malformed }
        let width = w * count, template = flags >> 1
        try charge(width*h*2 + count*64)
        let pixels: [UInt8]
        if flags & 1 != 0 {
            let data = try ImageDecoder.faxSamples(Data(body.bytes), width: width, height: h, k: -1,
                                                   endOfLine: false, byteAlign: false, blackIsOne: true)
            pixels = try unpack(data, width, h)
        } else {
            pixels = try JBIGArithmetic(body.bytes).bitmap(width, h, template: template,
                adaptive: offsets(template, first: (-w, 0)), prediction: false)
        }
        return try split(pixels, Array(repeating: w, count: count), h)
    }

    mutating func halftone(_ body: inout SegmentReader, _ palette: [JBIGSymbol],
                           _ w: Int, _ h: Int) throws -> [UInt8] {
        let options = try body.number(), template = (options >> 1) & 3
        let op = (options >> 4) & 7, mmr = options & 1 != 0
        let cols = try body.number(4), rows = try body.number(4)
        let x0 = Int(Int32(truncatingIfNeeded: try body.number(4)))
        let y0 = Int(Int32(truncatingIfNeeded: try body.number(4)))
        let vx = try body.number(2), vy = try body.number(2)
        guard op <= 4, (1...65535).contains(cols), (1...65535).contains(rows),
              !mmr || options & 14 == 0, let first = palette.first else { throw BilevelError.malformed }
        let depth = Int.bitWidth - (palette.count - 1).leadingZeroBitCount
        let count = cols * rows
        try charge(count * (depth + 6))
        func point(_ i: Int) -> (Int,Int) {
            let y = i / cols, x = i % cols
            return ((x0 + y*vy + x*vx) >> 8, (y0 + y*vx - x*vy) >> 8)
        }
        var skip = [Bool]()
        if options & 8 != 0 {
            for i in 0..<count {
                let (x,y) = point(i)
                skip.append(x >= w || y >= h || x + first.width <= 0 || y + first.height <= 0)
            }
        }
        var indices = [UInt16](repeating: 0, count: count)
        if depth > 0 {
            var fax = FaxReader(data: mmr ? Array(body.bytes) : [])
            let coder = mmr ? nil : try JBIGArithmetic(body.bytes)
            for _ in 0..<depth {
                let plane: [UInt8]
                if let coder {
                    plane = try coder.bitmap(cols, rows, template: template,
                        adaptive: offsets(template, first: (template < 2 ? 3 : 2, -1)), prediction: false, skip: skip)
                } else {
                    let bits = try fax.decode(cols, rows, -1, false, false, true)
                    try fax.synchronize()
                    for _ in 0..<2 {
                        guard try fax.eol() else { throw BilevelError.malformed }
                    }
                    fax.position = (fax.position + 7) & ~7
                    plane = try unpack(bits, cols, rows)
                }
                for i in 0..<count {
                    let value = indices[i]
                    indices[i] = (value << 1) | ((value & 1) ^ UInt16(plane[i]))
                }
            }
        }
        var result = [UInt8](repeating: UInt8(options >> 7), count: w*h)
        for i in 0..<count {
            if i & 1023 == 0 { try Task.checkCancellation() }
            let (x,y) = point(i)
            guard x < w, y < h, x + first.width > 0, y + first.height > 0 else { continue }
            let index = Int(indices[i])
            guard index < palette.count else { throw BilevelError.malformed }
            let tile = palette[index]
            try charge(tile.pixels.count)
            for row in max(0,-y)..<min(tile.height,h-y) {
                for col in max(0,-x)..<min(tile.width,w-x) {
                    let pos = (row+y)*w+col+x
                    result[pos] = Self.combine(result[pos], tile.pixels[row*tile.width+col], op)
                }
            }
        }
        return result
    }
}
