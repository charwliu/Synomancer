import CTextBoundary
import GraphicsCore

public enum HBDirection: UInt8, Sendable {
    case natural = 0xfe
    case leftToRight = 0
    case rightToLeft = 1
}

struct VisualOrder {
    let rightToLeft: Bool
    let levels: [UInt8]
    let indices: [Int32]

    // ICU borrows the paragraph buffer. Resolve wrapped lines against that same
    // paragraph so weak characters and isolates retain their surrounding context.
    static func paragraph<T>(_ text: String, direction: HBDirection,
                             _ body: ((Range<Int>) throws -> VisualOrder) throws -> T) throws -> T {
        guard text.utf16.count <= Int32.max else { throw FontError.limitExceeded }
        return try Array(text.utf16).withUnsafeBufferPointer { buffer in
            guard let paragraph = gc_open(buffer.baseAddress, Int32(buffer.count), direction.rawValue)
            else { throw FontError.invalidRun }
            defer { gc_close(paragraph) }
            return try body { range in
                var levels = [UInt8](repeating: 0, count: range.count)
                var indices = [Int32](repeating: 0, count: range.count)
                guard gc_line(paragraph, Int32(range.lowerBound), Int32(range.upperBound),
                              &levels, &indices) != 0 else { throw FontError.invalidRun }
                return VisualOrder(rightToLeft: gc_base_level(paragraph) % 2 == 1, levels: levels, indices: indices)
            }
        }
    }
}

extension TextRange {
    func substring() throws -> String {
        let bytes = source.text.utf8
        let span = try source.convert(self, to: .utf8).bounds
        let start = bytes.index(bytes.startIndex, offsetBy: span.lowerBound)
        return String(decoding: bytes[start...].prefix(span.count), as: UTF8.self)
    }
}
