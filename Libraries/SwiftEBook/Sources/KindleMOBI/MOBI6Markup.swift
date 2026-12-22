import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/// Indexes Mobipocket markup before decoding. Page delimiters and filepos point
/// into the assembled, decompressed byte stream, not into its Unicode text.
enum MOBI6Markup {
    struct Anchor: Sendable {
        let filepos: String
        let byte: Int

        var id: String { "filepos" + filepos }
    }

    struct Index {
        var breaks: [Range<Int>] = []
        var readableSections: [Bool] = []
        var anchors: [Anchor] = []
        var contents: String?
    }

    static func index(_ data: Data, encoding: KindleFile.Encoding, fixed: Bool = false) throws -> Index {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = MarkupScanner(bytes: bytes, links: true)
            var index = Index()
            var seen: Set<String> = []
            var requested: [(filepos: String, byte: Int)] = []
            var previousEnd = 0
            var insideHead = false
            var hasVisibleContent = false
            while let tag = try scanner.next() {
                if !insideHead, !hasVisibleContent {
                    hasVisibleContent = bytes[previousEnd..<tag.range.lowerBound].contains { $0 > 32 }
                }
                previousEnd = tag.range.upperBound
                if tag.name == "head" { insideHead = !tag.closing }
                guard !tag.closing, !tag.opaque else { continue }
                if tag.name == "mbp:pagebreak" || tag.name == "pagebreak" {
                    guard index.breaks.count < 20_000 else { throw KindleFailure.publicationResourceLimit }
                    index.breaks.append(tag.range)
                    index.readableSections.append(hasVisibleContent)
                    hasVisibleContent = false
                }
                if !insideHead, tag.name == "img" || tag.name == "image" || (fixed && tag.name == "svg") {
                    hasVisibleContent = true
                }
                guard let filepos = filepos(tag.attributes), let byte = decimal(filepos), byte < bytes.count else { continue }
                if tag.name == "reference", index.contents == nil,
                   tag.attributes["type"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("toc") == true {
                    index.contents = filepos
                }
                if seen.insert(filepos).inserted {
                    guard requested.count < 100_000 else { throw KindleFailure.publicationResourceLimit }
                    requested.append((filepos, byte))
                }
            }
            if !insideHead, !hasVisibleContent {
                hasVisibleContent = bytes[previousEnd..<bytes.count].contains { $0 > 32 }
            }
            index.readableSections.append(hasVisibleContent)
            guard !requested.isEmpty else { return index }

            // An author can reference a tag boundary, text, or an offset inside
            // an opening tag. Move the latter to the start of the same tag.
            scanner = MarkupScanner(bytes: bytes, links: false)
            var tag = try scanner.next()
            for (filepos, byte) in requested.sorted(by: { $0.byte < $1.byte }) {
                try Task.checkCancellation()
                while let current = tag, current.range.upperBound <= byte { tag = try scanner.next() }
                let position: Int
                if let tag, tag.range.contains(byte) {
                    guard !tag.opaque else { continue }
                    position = tag.closing ? tag.range.upperBound : tag.range.lowerBound
                } else {
                    position = entityEnd(containing: byte, in: bytes) ?? byte
                }
                guard position < bytes.count, encoding != .utf8 || bytes[position] & 0xC0 != 0x80 else { continue }
                index.anchors.append(Anchor(filepos: filepos, byte: position))
            }
            index.anchors.sort { $0.byte < $1.byte }
            return index
        }
    }

    static func filepos(_ attributes: [String: String]) -> String? {
        if let direct = attributes["filepos"] { return direct }
        guard let href = attributes["href"], href.lowercased().hasPrefix("filepos:") else { return nil }
        return String(href.dropFirst("filepos:".count))
    }

    static func decimal(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 12, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private static func entityEnd(containing byte: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        func entityCharacter(_ value: UInt8) -> Bool {
            (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 35
        }
        var start = byte
        while start > max(0, byte - 33), entityCharacter(bytes[start - 1]) { start -= 1 }
        guard start > 0, bytes[start - 1] == 38 else { return nil }
        var end = byte
        while end < min(bytes.count, start + 33), entityCharacter(bytes[end]) { end += 1 }
        return end < bytes.count && end > start && bytes[end] == 59 ? end + 1 : nil
    }
}
