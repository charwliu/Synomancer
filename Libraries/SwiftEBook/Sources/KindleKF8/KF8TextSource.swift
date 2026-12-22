import EBookStyles
import PublicationCore
import KindleCore
import Foundation
import libxml2

/// Maps DOM text-node UTF-16 boundaries to the bytes of a reconstructed KF8 chapter.
/// The map is accepted only when the body read from the original bytes agrees with the parsed DOM.
public struct KF8TextSource: ByteSource {
    private struct Run: Sendable {
        let path: [Int]
        let textStart: Int
        let byteStart: Int
        let textStride: Int
        let byteStride: Int
        var count: Int = 1

        var textEnd: Int { textStart + textStride * count }
        var byteEnd: Int { byteStart + byteStride * count }
    }

    private struct Part {
        let bytes: Range<Int>
        let entities: Bool
    }

    private let runs: [Run]
    private let paths: [[Int]: Range<Int>]

    public static func read(bodyIn root: EBookMarkup.Node, bytes data: Data,
                     encoding: KindleFile.Encoding) throws -> Self? {
        guard root.name == "html", let bodyIndex = root.children.firstIndex(where: { $0.name == "body" }) else { return nil }
        let body = root.children[bodyIndex]
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let parts = try bodyParts(in: bytes) else { return nil }
            var source = Cursor(bytes: bytes, parts: parts, encoding: encoding)
            var runs: [Run] = []
            var paths: [[Int]: Range<Int>] = [:]

            func visit(_ node: EBookMarkup.Node, path: [Int]) throws -> Bool {
                try Task.checkCancellation()
                var child = 0
                var textOffset = 0
                for content in node.content {
                    switch content {
                    case .element(let element):
                        child += 1
                        guard try visit(element, path: path + [2 * child]) else { return false }
                        textOffset = 0
                    case .text(let text):
                        let textPath = path + [2 * child + 1]
                        let firstRun = paths[textPath]?.lowerBound ?? runs.count
                        for scalar in text.unicodeScalars {
                            guard let token = try source.next(), token.scalar == scalar else { return false }
                            let textStride = scalar.value > 0xFFFF ? 2 : 1
                            let byteStride = token.bytes.count
                            if let previous = runs.last, previous.path == textPath, previous.textEnd == textOffset,
                               previous.byteEnd == token.bytes.lowerBound, previous.byteStride == byteStride,
                               previous.textStride == textStride {
                                runs[runs.count - 1].count += 1
                            } else {
                                guard runs.count < 400_000 else { return false }
                                runs.append(Run(path: textPath, textStart: textOffset, byteStart: token.bytes.lowerBound,
                                                textStride: textStride, byteStride: byteStride))
                            }
                            textOffset += textStride
                        }
                        paths[textPath] = firstRun..<runs.count
                    }
                }
                return true
            }

            guard try visit(body, path: [2 * (bodyIndex + 1)]), !runs.isEmpty, try source.next() == nil else { return nil }
            return Self(runs: runs, paths: paths)
        }
    }

    public func byte(at point: EBookPoint, affinity: TextAffinity) -> Int? {
        guard let indices = paths[point.path], !indices.isEmpty else { return nil }
        let next = first(in: indices) {
            runs[$0].textEnd > point.offset || (affinity == .before && runs[$0].textEnd == point.offset)
        }
        let run = runs[min(next, indices.upperBound - 1)]
        let offset = point.offset - run.textStart
        guard (0...(run.count * run.textStride)).contains(offset), offset.isMultiple(of: run.textStride) else { return nil }
        return run.byteStart + offset / run.textStride * run.byteStride
    }

    public func point(at byte: Int, affinity: TextAffinity) -> EBookPoint? {
        guard !runs.isEmpty else { return nil }
        let next = first(in: runs.indices) {
            runs[$0].byteEnd > byte || (affinity == .before && runs[$0].byteEnd == byte)
        }
        let index = min(next, runs.count - 1)
        // At the far side of a markup gap the boundary still belongs to the preceding character.
        let run = byte < runs[index].byteStart && index > 0 ? runs[index - 1] : runs[index]
        let offset = byte - run.byteStart
        guard (0...(run.count * run.byteStride)).contains(offset), offset.isMultiple(of: run.byteStride) else { return nil }
        return EBookPoint(path: run.path, offset: run.textStart + offset / run.byteStride * run.textStride)
    }

    private func first(in range: Range<Int>, where matches: (Int) -> Bool) -> Int {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if matches(middle) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    private static func bodyParts(in bytes: UnsafeBufferPointer<UInt8>) throws -> [Part]? {
        var scanner = MarkupScanner(bytes: bytes, links: false)
        var start: Int?
        var parts: [Part] = []
        while let tag = try scanner.next() {
            if let previous = start {
                if previous < tag.range.lowerBound {
                    parts.append(Part(bytes: previous..<tag.range.lowerBound, entities: true))
                }
                if tag.closing, tag.name == "body" || tag.name == "html" { return parts }
                if let range = tag.verbatimText, !range.isEmpty {
                    parts.append(Part(bytes: range, entities: tag.name == "title" || tag.name == "textarea"))
                }
                guard parts.count <= 200_000 else { return nil }
                start = tag.range.upperBound
            } else if tag.name == "body", !tag.closing {
                start = tag.range.upperBound
            }
        }
        guard let start else { return nil }
        if start < bytes.count { parts.append(Part(bytes: start..<bytes.count, entities: true)) }
        return parts
    }

    private struct Cursor {
        private let bytes: UnsafeBufferPointer<UInt8>
        private let parts: [Part]
        private let encoding: KindleFile.Encoding
        private var index = 0
        private var byte: Int
        private var nextCheck = 0

        init(bytes: UnsafeBufferPointer<UInt8>, parts: [Part], encoding: KindleFile.Encoding) {
            self.bytes = bytes
            self.parts = parts
            self.encoding = encoding
            byte = parts.first?.bytes.lowerBound ?? 0
        }

        mutating func next() throws -> (scalar: Unicode.Scalar, bytes: Range<Int>)? {
            while index < parts.count, byte >= parts[index].bytes.upperBound {
                index += 1
                if index < parts.count { byte = parts[index].bytes.lowerBound }
            }
            guard index < parts.count else { return nil }
            if byte >= nextCheck {
                try Task.checkCancellation()
                nextCheck = byte + 16 * 1024
            }
            let start = byte
            let limit = parts[index].bytes.upperBound
            let first = bytes[byte]
            byte += 1
            let scalar: Unicode.Scalar
            if first == 38, parts[index].entities, let (entity, end) = entity(endingBefore: limit) {
                scalar = entity
                byte = end
            } else if first == 13 {
                scalar = "\n"
                if byte < limit, bytes[byte] == 10 { byte += 1 }
            } else if first < 0x80 {
                scalar = Unicode.Scalar(first)
            } else if encoding == .windows1252 {
                scalar = KindleFile.Encoding.windowsScalar(first)
            } else {
                let count: Int
                let minimum: UInt32
                var value: UInt32
                switch first {
                case 0xC2...0xDF: count = 1; minimum = 0x80; value = UInt32(first & 0x1F)
                case 0xE0...0xEF: count = 2; minimum = 0x800; value = UInt32(first & 0x0F)
                case 0xF0...0xF4: count = 3; minimum = 0x10000; value = UInt32(first & 7)
                default: return ("\u{fffd}", start..<byte)
                }
                guard byte + count <= limit else { return ("\u{fffd}", start..<byte) }
                for continuation in bytes[byte..<(byte + count)] {
                    guard continuation & 0xC0 == 0x80 else { return ("\u{fffd}", start..<byte) }
                    value = (value << 6) | UInt32(continuation & 0x3F)
                }
                guard value >= minimum, let decoded = Unicode.Scalar(value) else { return ("\u{fffd}", start..<byte) }
                byte += count
                scalar = decoded
            }
            return (scalar, start..<byte)
        }

        private func entity(endingBefore limit: Int) -> (Unicode.Scalar, Int)? {
            let upper = min(limit, byte + 33)
            var end = byte
            while end < upper {
                let value = bytes[end]
                if value == 59 { break }
                guard value == 35 || (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) else {
                    return nil
                }
                end += 1
            }
            guard end < upper, end > byte else { return nil }
            let name = String(decoding: bytes[byte..<end], as: UTF8.self)
            let value: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                value = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                value = UInt32(name.dropFirst())
            } else if name == "apos" {
                value = 39
            } else {
                value = name.utf8CString.withUnsafeBufferPointer { string in
                    string.baseAddress?.withMemoryRebound(to: xmlChar.self, capacity: string.count) {
                        htmlEntityLookup($0)?.pointee.value
                    }
                }
            }
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return (scalar, end + 1)
        }
    }
}
