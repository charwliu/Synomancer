/*
 * Copyright (c) 1988-1997 Sam Leffler
 * Copyright (c) 1991-1997 Silicon Graphics, Inc.
 *
 * Permission to use, copy, modify, distribute, and sell this software and
 * its documentation for any purpose is hereby granted without fee, provided
 * that (i) the above copyright notices and this permission notice appear in
 * all copies of the software and related documentation, and (ii) the names of
 * Sam Leffler and Silicon Graphics may not be used in any advertising or
 * publicity relating to the software without the specific, prior written
 * permission of Sam Leffler and Silicon Graphics.
 *
 * THE SOFTWARE IS PROVIDED "AS-IS" AND WITHOUT WARRANTY OF ANY KIND,
 * EXPRESS, IMPLIED OR OTHERWISE, INCLUDING WITHOUT LIMITATION, ANY
 * WARRANTY OF MERCHANTABILITY OR FITNESS FOR A PARTICULAR PURPOSE.
 *
 * IN NO EVENT SHALL SAM LEFFLER OR SILICON GRAPHICS BE LIABLE FOR
 * ANY SPECIAL, INCIDENTAL, INDIRECT OR CONSEQUENTIAL DAMAGES OF ANY KIND,
 * OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
 * WHETHER OR NOT ADVISED OF THE POSSIBILITY OF DAMAGE, AND ON ANY THEORY OF
 * LIABILITY, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE
 * OF THIS SOFTWARE.
 */
// T.4 codewords adapted from CImageCodec/tiff/t4.h, indexed by run length.
import Foundation

enum BilevelError: Error { case malformed, unsupported, limit }

extension ImageDecoder {
    @_spi(PDFRendering) public static func faxSamples(_ input: Data, width: Int, height: Int,
        k: Int, endOfLine: Bool, byteAlign: Bool, blackIsOne: Bool, damagedRowsBeforeError: Int = 0) throws -> Data {
        guard damagedRowsBeforeError >= 0, input.count <= 64 << 20 else { throw BilevelError.limit }
        var decoder = FaxReader(data: Array(input))
        return try decoder.decode(width, height, k, endOfLine, byteAlign, blackIsOne, damagedRowsBeforeError)
    }
}

struct FaxReader {
    let data: [UInt8]
    var position = 0

    // Prefix the codeword with a sentinel bit so leading zeros are significant.
    static func lookup(_ codes: [Int]) -> [Int] {
        var result = [Int](repeating: -1, count: 16384)
        for (i, code) in codes.enumerated() { result[code] = i < 64 ? i : (i - 63) * 64 }
        return result
    }
    static let white = lookup([
        309, 71, 23, 24, 27, 28, 30, 31, 51, 52,
        39, 40, 72, 67, 116, 117, 106, 107, 167, 140,
        136, 151, 131, 132, 168, 171, 147, 164, 152, 258,
        259, 282, 283, 274, 275, 276, 277, 278, 279, 296,
        297, 298, 299, 300, 301, 260, 261, 266, 267, 338,
        339, 340, 341, 292, 293, 344, 345, 346, 347, 330,
        331, 306, 307, 308, 59, 50, 87, 183, 310, 311,
        356, 357, 360, 359, 716, 717, 722, 723, 724, 725,
        726, 727, 728, 729, 730, 731, 664, 665, 666, 88,
        667, 2056, 2060, 2061, 4114, 4115, 4116, 4117, 4118, 4119,
        4124, 4125, 4126, 4127,
    ])
    static let black = lookup([
        1079, 10, 7, 6, 11, 19, 18, 35, 69, 68,
        132, 133, 135, 260, 263, 536, 1047, 1048, 1032, 2151,
        2152, 2156, 2103, 2088, 2071, 2072, 4298, 4299, 4300, 4301,
        4200, 4201, 4202, 4203, 4306, 4307, 4308, 4309, 4310, 4311,
        4204, 4205, 4314, 4315, 4180, 4181, 4182, 4183, 4196, 4197,
        4178, 4179, 4132, 4151, 4152, 4135, 4136, 4184, 4185, 4139,
        4140, 4186, 4198, 4199, 1039, 4296, 4297, 4187, 4147, 4148,
        4149, 8300, 8301, 8266, 8267, 8268, 8269, 8306, 8307, 8308,
        8309, 8310, 8311, 8274, 8275, 8276, 8277, 8282, 8283, 8292,
        8293, 2056, 2060, 2061, 4114, 4115, 4116, 4117, 4118, 4119,
        4124, 4125, 4126, 4127,
    ])

    mutating func bit() throws -> Int {
        guard position < data.count * 8 else { throw BilevelError.malformed }
        defer { position += 1 }
        return Int(data[position >> 3] >> (7 - (position & 7))) & 1
    }

    mutating func run(_ black: Bool, _ remaining: Int) throws -> Int {
        let table = black ? Self.black : Self.white
        var sum = 0
        while true {
            var code = 1
            repeat {
                guard code < 8192 else { throw BilevelError.malformed }
                code = code * 2 + (try bit())
            } while table[code] < 0
            let length = table[code]
            sum += length
            guard sum <= remaining else { throw BilevelError.malformed }
            if length < 64 { return sum }
        }
    }

    mutating func eol() throws -> Bool {
        let start = position
        while try bit() == 0 {
            if position & 65535 == 0 { try Task.checkCancellation() }
        }
        if position - start >= 12 { return true }
        position = start
        return false
    }

    mutating func decode(_ width: Int, _ height: Int, _ k: Int, _ needsEOL: Bool,
                         _ aligned: Bool, _ blackIsOne: Bool, _ recovery: Int = 0) throws -> Data {
        guard (1...65535).contains(width), (1...65535).contains(height),
              width * height <= 64 << 20 else { throw BilevelError.limit }
        let stride = (width + 7) / 8
        var pixels = Data(repeating: blackIsOne ? 0 : 255, count: height * stride)
        var synchronized = false
        var previousDamaged = false
        var damaged = 0
        var reference = [width, width, width]
        for y in 0..<height {
            try Task.checkCancellation()
            if aligned && !synchronized { position = (position + 7) & ~7 }
            synchronized = false
            var start = position
            let changes: [Int]
            do {
                if k >= 0 {
                    let marker = try eol()
                    guard marker || !needsEOL else { throw BilevelError.malformed }
                    start = position
                }
                changes = try line(width, k: k, reference: reference)
                previousDamaged = false
            } catch is BilevelError where needsEOL && k >= 0 && damaged < recovery {
                // A failed run may already have consumed the following EOL.
                // Recover only when a real row boundary can be established.
                position = start
                try synchronize()
                synchronized = true
                damaged += 1
                changes = previousDamaged ? [width, width, width] : reference
                previousDamaged = true
            }
            for pair in Swift.stride(from: 0, to: changes.count - 2, by: 2) {
                for column in changes[pair]..<changes[pair + 1] {
                    pixels[y * stride + column / 8] ^= 128 >> (column & 7)
                }
            }
            reference = changes
        }
        return pixels
    }

    mutating func synchronize() throws {
        var zeros = 0
        while true {
            if position & 65535 == 0 { try Task.checkCancellation() }
            if try bit() == 0 { zeros += 1 }
            else if zeros >= 11 { position -= 12; return }
            else { zeros = 0 }
        }
    }

    private mutating func line(_ width: Int, k: Int, reference: [Int]) throws -> [Int] {
        let oneDimensional = k > 0 ? try bit() == 1 : k == 0
        var changes = [Int]()
        var x = 0, index = 0, steps = 0
        while x < width {
            steps += 1
            guard steps <= width * 2 + 2 else { throw BilevelError.malformed }
            let black = changes.count & 1 != 0
            if oneDimensional {
                x += try run(black, width - x)
                changes.append(x)
                continue
            }
            // b1 is the first opposite-colour transition strictly to the right of a0.
            while index > 0 && reference[index - 1] > x { index -= 1 }
            if steps > 1 {
                while reference[index] <= x { index += 1 }
            }
            let b1 = index + ((index ^ changes.count) & 1)
            var zeros = 0
            while try bit() == 0 {
                zeros += 1
                guard zeros <= 5 else { throw BilevelError.unsupported }
            }
            switch zeros {
            case 2:
                x += try run(black, width - x)
                changes.append(x)
                x += try run(!black, width - x)
                changes.append(x)
            case 3:
                x = reference[b1 + 1]
            default:
                let magnitude = zeros <= 1 ? zeros : zeros - 2
                let delta = zeros == 0 ? 0 : (try bit() == 1 ? magnitude : -magnitude)
                let next = reference[b1] + delta
                guard next >= x, next <= width else { throw BilevelError.malformed }
                x = next
                changes.append(x)
            }
        }
        changes += [width, width, width]
        return changes
    }
}
