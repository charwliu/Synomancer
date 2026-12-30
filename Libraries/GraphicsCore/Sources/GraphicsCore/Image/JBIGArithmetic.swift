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
// Swift adaptation of PDF.js v4.10.38 arithmetic_decoder.js and jbig2.js.
// T.88 Annexes A and E. Each procedure owns separate probability contexts.
import Foundation

final class JBIGArithmetic {
    static let states: [(Int, UInt8, UInt8, UInt8)] = [
        (0x5601, 1, 1, 1),
        (0x3401, 2, 6, 0),
        (0x1801, 3, 9, 0),
        (0x0ac1, 4, 12, 0),
        (0x0521, 5, 29, 0),
        (0x0221, 38, 33, 0),
        (0x5601, 7, 6, 1),
        (0x5401, 8, 14, 0),
        (0x4801, 9, 14, 0),
        (0x3801, 10, 14, 0),
        (0x3001, 11, 17, 0),
        (0x2401, 12, 18, 0),
        (0x1c01, 13, 20, 0),
        (0x1601, 29, 21, 0),
        (0x5601, 15, 14, 1),
        (0x5401, 16, 14, 0),
        (0x5101, 17, 15, 0),
        (0x4801, 18, 16, 0),
        (0x3801, 19, 17, 0),
        (0x3401, 20, 18, 0),
        (0x3001, 21, 19, 0),
        (0x2801, 22, 19, 0),
        (0x2401, 23, 20, 0),
        (0x2201, 24, 21, 0),
        (0x1c01, 25, 22, 0),
        (0x1801, 26, 23, 0),
        (0x1601, 27, 24, 0),
        (0x1401, 28, 25, 0),
        (0x1201, 29, 26, 0),
        (0x1101, 30, 27, 0),
        (0x0ac1, 31, 28, 0),
        (0x09c1, 32, 29, 0),
        (0x08a1, 33, 30, 0),
        (0x0521, 34, 31, 0),
        (0x0441, 35, 32, 0),
        (0x02a1, 36, 33, 0),
        (0x0221, 37, 34, 0),
        (0x0141, 38, 35, 0),
        (0x0111, 39, 36, 0),
        (0x0085, 40, 37, 0),
        (0x0049, 41, 38, 0),
        (0x0025, 42, 39, 0),
        (0x0015, 43, 40, 0),
        (0x0009, 44, 41, 0),
        (0x0005, 45, 42, 0),
        (0x0001, 45, 43, 0),
        (0x5601, 46, 46, 0),
    ]
    private let bytes: ArraySlice<UInt8>
    private var offset: Int
    private var interval = 0x8000
    private var code: Int
    private var remaining = 0
    // Only bitmap statistics cross dictionary boundaries. Integer, IAID
    // and arithmetic registers always start afresh for a new segment.
    struct BitmapContexts {
        var generic = [UInt8](repeating: 0, count: 65536)
        var refinement = [UInt8](repeating: 0, count: 8192)
    }
    var bitmapContexts = BitmapContexts()
    private var identifiers = [UInt8](repeating: 0, count: 65536)
    private var contexts = [[UInt8]](repeating: [UInt8](repeating: 0, count: 512), count: 13)

    init(_ bytes: ArraySlice<UInt8>) throws {
        guard bytes.count >= 2, bytes.suffix(2).elementsEqual([0xff, 0xac]) else { throw BilevelError.malformed }
        self.bytes = bytes
        offset = bytes.startIndex
        code = Int(bytes[offset]) << 16
        refill()
        code = (code << 7) & 0xffffffff
        remaining -= 7
    }

    private func refill() {
        let escape = bytes[offset] == 255
        if offset + 1 == bytes.endIndex || (escape && bytes[offset + 1] > 0x8f) {
            code += 0xff00
            remaining = 8
        } else {
            offset += 1
            remaining = escape ? 7 : 8
            code += Int(bytes[offset]) << (16 - remaining)
        }
    }

    private func decision(_ state: inout UInt8) -> Int {
        let (qe, mps, lps, toggle) = Self.states[Int(state >> 1)]
        let most = state & 1
        interval -= qe
        let lower = code >> 16 < qe
        if !lower {
            code -= qe << 16
            if interval >= 32768 { return Int(most) }
        }
        let least = lower != (interval < qe)
        state = least ? (lps << 1) | (most ^ toggle) : (mps << 1) | most
        if lower { interval = qe }
        repeat {
            if remaining == 0 { refill() }
            interval <<= 1
            code = (code << 1) & 0xffffffff
            remaining -= 1
        } while interval < 32768
        return Int(most) ^ (least ? 1 : 0)
    }

    enum Procedure: Int { case dh, dw, ex, dt, fs, ds, it, ai, ri, rdw, rdh, rdx, rdy }
    func integer(_ procedure: Procedure) -> Int? {
        var index = 1
        func bits(_ count: Int) -> Int {
            var result = 0
            for _ in 0..<count {
                let bit = decision(&contexts[procedure.rawValue][index])
                index = (index * 2 + bit) & 511 | (index & 256)
                result = result * 2 + bit
            }
            return result
        }
        let sign = bits(1)
        var group = 0
        while group < 5 && bits(1) == 1 { group += 1 }
        let value = bits([2,4,6,8,12,32][group]) + [0,4,20,84,340,4436][group]
        return sign == 0 ? value : value == 0 ? nil : -value
    }

    func required(_ procedure: Procedure) throws -> Int {
        guard let value = integer(procedure), Int32(exactly: value) != nil else { throw BilevelError.malformed }
        return value
    }

    func identifier(count: Int) -> Int {
        var index = 1
        let length = Int.bitWidth - (count - 1).leadingZeroBitCount
        for _ in 0..<length { index = index * 2 + decision(&identifiers[index]) }
        return index - (1 << length)
    }

    func bitmap(_ w: Int, _ h: Int, template: Int, adaptive: [(Int, Int)], prediction: Bool, skip: [Bool] = []) throws -> [UInt8] {
        var points = adaptive
        let ranges = [[-4 ... -1, -2 ... 2, -1 ... 1], [-3 ... -1, -2 ... 2, -1 ... 2],
                      [-2 ... -1, -2 ... 1, -1 ... 1], [-4 ... -1, -3 ... 1]][template]
        for (dy, range) in ranges.enumerated() {
            for dx in range { points.append((dx, -dy)) }
        }
        points.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var output = [UInt8](repeating: 0, count: w * h)
        var duplicate = 0
        for y in 0..<h {
            try Task.checkCancellation()
            if prediction { duplicate ^= decision(&bitmapContexts.generic[[0x9b25,0x795,0xe5,0x195][template]]) }
            for x in 0..<w {
                if !skip.isEmpty && skip[y*w+x] { continue }
                if duplicate != 0 {
                    if y > 0 { output[y*w+x] = output[(y-1)*w+x] }
                    continue
                }
                var index = 0
                for (dx, dy) in points {
                    index <<= 1
                    if x+dx >= 0 && x+dx < w && y+dy >= 0 && y+dy < h {
                        index |= Int(output[(y+dy)*w+x+dx])
                    }
                }
                output[y*w+x] = UInt8(decision(&bitmapContexts.generic[index]))
            }
        }
        return output
    }
    // T.88 6.3. Reference coordinates may extend outside the source bitmap.
    func refine(_ source: JBIGSymbol, width: Int, height: Int, dx: Int, dy: Int,
                adaptive: [(Int, Int)], prediction: Bool = false) throws -> [UInt8] {
        let fixed = adaptive.isEmpty
        let coding = fixed ? [(-1,-1),(0,-1),(1,-1),(-1,0)] : [(0,-1),(1,-1),(-1,0),adaptive[0]]
        let reference = fixed ? [(0,-1),(-1,0),(0,0),(1,0),(0,1),(1,1)] :
            [(0,-1),(1,-1),(-1,0),(0,0),(1,0),(-1,1),(0,1),(1,1),adaptive[1]]
        func pixel(_ x: Int, _ y: Int) -> UInt8 {
            guard x >= 0, y >= 0, x < source.width, y < source.height else { return 0 }
            return source.pixels[y * source.width + x]
        }
        var bits = [UInt8](repeating: 0, count: width * height)
        var typical = 0
        for y in 0..<height {
            try Task.checkCancellation()
            if prediction { typical ^= decision(&bitmapContexts.refinement[fixed ? 8 : 32]) }
            for x in 0..<width {
                let u = x - dx, v = y - dy
                if typical != 0 {
                    let center = pixel(u, v)
                    if (-1...1).allSatisfy({ row in (-1...1).allSatisfy { pixel(u+$0,v+row) == center } }) {
                        bits[y*width+x] = center
                        continue
                    }
                }
                var index = 0
                for (a,b) in coding {
                    index <<= 1
                    if x+a >= 0 && x+a < width && y+b >= 0 && y+b < height {
                        index |= Int(bits[(y+b)*width+x+a])
                    }
                }
                for (a,b) in reference { index = index * 2 + Int(pixel(u+a, v+b)) }
                bits[y*width+x] = UInt8(decision(&bitmapContexts.refinement[index]))
            }
        }
        return bits
    }
}
