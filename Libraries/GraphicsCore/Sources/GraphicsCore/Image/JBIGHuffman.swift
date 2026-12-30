/* Copyright 2012 Mozilla Foundation
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
// Swift adaptation of PDF.js v4.10.38 jbig2.js. T.88 Annex B.
import Foundation

final class JBIGBits {
    private let data: ArraySlice<UInt8>
    private var offset = 0

    init(_ data: ArraySlice<UInt8>) { self.data = data }

    func read(_ count: Int) throws -> Int {
        guard count >= 0, count <= 32, offset + count <= data.count * 8 else { throw BilevelError.malformed }
        var value = 0
        for _ in 0..<count {
            value = 2 * value + Int(data[data.startIndex + offset / 8] >> (7 - offset % 8) & 1)
            offset += 1
        }
        return value
    }

    func align() { offset = (offset + 7) & ~7 }

    func bytes(_ count: Int) throws -> ArraySlice<UInt8> {
        align()
        guard count >= 0, count <= data.count - offset / 8 else { throw BilevelError.malformed }
        defer { offset += count * 8 }
        return data.dropFirst(offset / 8).prefix(count)
    }

    func symbolTable(_ count: Int) throws -> JBIGHuffman {
        let run = try JBIGHuffman((0..<35).map { ($0, try read(4), 0) })
        var lengths = [Int]()
        while lengths.count < count {
            let value = try run.required(self)
            if value < 32 { lengths.append(value); continue }
            guard value != 32 || !lengths.isEmpty else { throw BilevelError.malformed }
            let n = try read([2,3,7][value-32]) + (value == 34 ? 11 : 3)
            guard n <= count - lengths.count else { throw BilevelError.malformed }
            lengths += repeatElement(value == 32 ? lengths.last ?? 0 : 0, count: n)
        }
        align()
        return try JBIGHuffman(lengths.enumerated().map { ($0.offset, $0.element, 0) })
    }
}

struct JBIGHuffman {
    // Prefix code (with a leading sentinel) -> base and signed extra bit count.
    private var codes = [Int: (Int?, Int)]()
    private var depth = 0

    init(_ rows: [(Int?, Int, Int)]) throws {
        var next = 1
        for (base, length, extra) in rows.filter({ $0.1 > 0 }).sorted(by: { $0.1 < $1.1 }) {
            guard length <= 32, abs(extra) <= 32 else { throw BilevelError.malformed }
            next <<= length - depth
            guard next < (2 << length) else { throw BilevelError.malformed }
            codes[next] = (base, extra)
            next += 1
            depth = length
        }
    }

    init(custom bytes: ArraySlice<UInt8>) throws {
        let bits = JBIGBits(bytes)
        let flags = try bits.read(8)
        let low = Int(Int32(truncatingIfNeeded: try bits.read(32)))
        let high = Int(Int32(truncatingIfNeeded: try bits.read(32)))
        guard low < high, flags < 128 else { throw BilevelError.malformed }
        let prefix = ((flags >> 1) & 7) + 1
        var rows = [(Int?, Int, Int)]()
        var start = low
        while start < high {
            let length = try bits.read(prefix), extra = try bits.read((flags >> 4) + 1)
            guard extra <= 32, rows.count < 65536 else { throw BilevelError.limit }
            rows.append((start, length, extra))
            start += 1 << extra
        }
        rows.append((low - 1, try bits.read(prefix), -32))
        rows.append((high, try bits.read(prefix), 32))
        if flags & 1 != 0 { rows.append((nil, try bits.read(prefix), 0)) }
        try self.init(rows)
    }

    func value(_ input: JBIGBits) throws -> Int? {
        var key = 1
        for _ in 0..<depth {
            key = key * 2 + (try input.read(1))
            if let (base, extra) = codes[key] {
                guard let base else { return nil }
                let delta = try input.read(abs(extra))
                let n = base + (extra < 0 ? -delta : delta)
                guard Int32(exactly: n) != nil else { throw BilevelError.malformed }
                return n
            }
        }
        throw BilevelError.malformed
    }

    func required(_ input: JBIGBits) throws -> Int {
        guard let n = try value(input) else { throw BilevelError.malformed }
        return n
    }

    static func standard(_ number: Int) throws -> Self {
        switch number {
        case 1: return try Self([
            (0, 1, 4), (16, 2, 8), (272, 3, 16), (65808, 3, 32),
        ])
        case 2: return try Self([
            (0, 1, 0), (1, 2, 0), (2, 3, 0), (3, 4, 3),
            (11, 5, 6), (75, 6, 32), (nil, 6, 0),
        ])
        case 3: return try Self([
            (-256, 8, 8), (0, 1, 0), (1, 2, 0), (2, 3, 0),
            (3, 4, 3), (11, 5, 6), (-257, 8, -32), (75, 7, 32),
            (nil, 6, 0),
        ])
        case 4: return try Self([
            (1, 1, 0), (2, 2, 0), (3, 3, 0), (4, 4, 3),
            (12, 5, 6), (76, 5, 32),
        ])
        case 5: return try Self([
            (-255, 7, 8), (1, 1, 0), (2, 2, 0), (3, 3, 0),
            (4, 4, 3), (12, 5, 6), (-256, 7, -32), (76, 6, 32),
        ])
        case 6: return try Self([
            (-2048, 5, 10), (-1024, 4, 9), (-512, 4, 8), (-256, 4, 7),
            (-128, 5, 6), (-64, 5, 5), (-32, 4, 5), (0, 2, 7),
            (128, 3, 7), (256, 3, 8), (512, 4, 9), (1024, 4, 10),
            (-2049, 6, -32), (2048, 6, 32),
        ])
        case 7: return try Self([
            (-1024, 4, 9), (-512, 3, 8), (-256, 4, 7), (-128, 5, 6),
            (-64, 5, 5), (-32, 4, 5), (0, 4, 5), (32, 5, 5),
            (64, 5, 6), (128, 4, 7), (256, 3, 8), (512, 3, 9),
            (1024, 3, 10), (-1025, 5, -32), (2048, 5, 32),
        ])
        case 8: return try Self([
            (-15, 8, 3), (-7, 9, 1), (-5, 8, 1), (-3, 9, 0),
            (-2, 7, 0), (-1, 4, 0), (0, 2, 1), (2, 5, 0),
            (3, 6, 0), (4, 3, 4), (20, 6, 1), (22, 4, 4),
            (38, 4, 5), (70, 5, 6), (134, 5, 7), (262, 6, 7),
            (390, 7, 8), (646, 6, 10), (-16, 9, -32), (1670, 9, 32),
            (nil, 2, 0),
        ])
        case 9: return try Self([
            (-31, 8, 4), (-15, 9, 2), (-11, 8, 2), (-7, 9, 1),
            (-5, 7, 1), (-3, 4, 1), (-1, 3, 1), (1, 3, 1),
            (3, 5, 1), (5, 6, 1), (7, 3, 5), (39, 6, 2),
            (43, 4, 5), (75, 4, 6), (139, 5, 7), (267, 5, 8),
            (523, 6, 8), (779, 7, 9), (1291, 6, 11), (-32, 9, -32),
            (3339, 9, 32), (nil, 2, 0),
        ])
        case 10: return try Self([
            (-21, 7, 4), (-5, 8, 0), (-4, 7, 0), (-3, 5, 0),
            (-2, 2, 2), (2, 5, 0), (3, 6, 0), (4, 7, 0),
            (5, 8, 0), (6, 2, 6), (70, 5, 5), (102, 6, 5),
            (134, 6, 6), (198, 6, 7), (326, 6, 8), (582, 6, 9),
            (1094, 6, 10), (2118, 7, 11), (-22, 8, -32), (4166, 8, 32),
            (nil, 2, 0),
        ])
        case 11: return try Self([
            (1, 1, 0), (2, 2, 1), (4, 4, 0), (5, 4, 1),
            (7, 5, 1), (9, 5, 2), (13, 6, 2), (17, 7, 2),
            (21, 7, 3), (29, 7, 4), (45, 7, 5), (77, 7, 6),
            (141, 7, 32),
        ])
        case 12: return try Self([
            (1, 1, 0), (2, 2, 0), (3, 3, 1), (5, 5, 0),
            (6, 5, 1), (8, 6, 1), (10, 7, 0), (11, 7, 1),
            (13, 7, 2), (17, 7, 3), (25, 7, 4), (41, 8, 5),
            (73, 8, 32),
        ])
        case 13: return try Self([
            (1, 1, 0), (2, 3, 0), (3, 4, 0), (4, 5, 0),
            (5, 4, 1), (7, 3, 3), (15, 6, 1), (17, 6, 2),
            (21, 6, 3), (29, 6, 4), (45, 6, 5), (77, 7, 6),
            (141, 7, 32),
        ])
        case 14: return try Self([
            (-2, 3, 0), (-1, 3, 0), (0, 1, 0), (1, 3, 0),
            (2, 3, 0),
        ])
        case 15: return try Self([
            (-24, 7, 4), (-8, 6, 2), (-4, 5, 1), (-2, 4, 0),
            (-1, 3, 0), (0, 1, 0), (1, 3, 0), (2, 4, 0),
            (3, 5, 1), (5, 6, 2), (9, 7, 4), (-25, 7, -32),
            (25, 7, 32),
        ])
        default: throw BilevelError.unsupported
        }
    }
}
