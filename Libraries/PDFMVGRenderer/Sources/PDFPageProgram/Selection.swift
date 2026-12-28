import CoreGraphics
import Foundation

public final class PDFSelection {
    struct Part {
        let page: PDFPage
        let range: NSRange
    }
    private var parts: [Part]
    init(_ parts: [Part]) { self.parts = parts }

    public var pages: [PDFPage] {
        var seen = Set<ObjectIdentifier>()
        return parts.compactMap { seen.insert(ObjectIdentifier($0.page)).inserted ? $0.page : nil }
    }

    public var string: String? {
        var values = [String]()
        for part in parts {
            guard let text = part.page.string else { return nil }
            values.append((text as NSString).substring(with: part.range))
        }
        return values.joined(separator: "\n")
    }

    public func numberOfTextRanges(on page: PDFPage) -> Int {
        parts.filter { $0.page === page }.count
    }

    public func range(at index: Int, on page: PDFPage) -> NSRange {
        let local = parts.filter { $0.page === page }
        guard local.indices.contains(index) else { return NSRange(location: NSNotFound, length: 0) }
        return local[index].range
    }

    public func bounds(for page: PDFPage) -> CGRect {
        var box = CGRect.null
        for part in parts where part.page === page {
            box = box.union(page.box(for: part.range))
        }
        return box.isNull ? .zero : box
    }

    public func selectionsByLine() -> [PDFSelection] {
        var result = [PDFSelection]()
        for part in parts {
            guard let lines = try? part.page.lines() else { continue }
            for line in lines {
                let overlap = NSIntersectionRange(part.range, NSRange(line.range))
                if overlap.length > 0, let selection = part.page.selection(for: overlap) {
                    result.append(selection)
                }
            }
        }
        return result
    }
}

extension PDFPage {
    func lines() throws -> [PDFReadingLine] {
        try readingPage().lines(geometry: reader.geometry(index + 1))
    }

    private func forEachCluster(_ visit: (NSRange, CGRect) -> Void) {
        guard let page = try? readingPage(), let geometry = try? reader.geometry(index + 1) else { return }
        let inverse = geometry.userToPage.inverted()
        let bytes = Array(page.text.utf8)
        var position = 0
        var cursor = 0
        for cluster in page.clusters {
            position += String(decoding: bytes[cursor..<cluster.utf8.lowerBound], as: UTF8.self).utf16.count
            let length = String(decoding: bytes[cluster.utf8], as: UTF8.self).utf16.count
            var bounds = CGRect.null
            for quad in cluster.quads {
                for p in quad.points {
                    bounds = bounds.union(CGRect(origin: p.applying(inverse), size: .zero))
                }
            }
            visit(NSRange(location: position, length: length), bounds)
            position += length
            cursor = cluster.utf8.upperBound
        }
    }

    fileprivate func box(for range: NSRange) -> CGRect {
        var result = CGRect.null
        forEachCluster { span, box in
            if NSIntersectionRange(span, range).length > 0 { result = result.union(box) }
        }
        return result
    }

    public func characterBounds(at position: Int) -> CGRect {
        guard position >= 0, position < numberOfCharacters else { return .zero }
        let result = box(for: NSRange(location: position, length: 1))
        return result.isNull ? .zero : result
    }

    public func characterIndex(at point: CGPoint) -> Int {
        var index = NSNotFound
        forEachCluster { range, bounds in
            if index == NSNotFound && bounds.contains(point) { index = range.location }
        }
        return index
    }

    public func selection(for range: NSRange) -> PDFSelection? {
        let count = numberOfCharacters
        guard range.location >= 0, range.location < count, range.length > 0,
              range.length <= count - range.location else { return nil }
        return PDFSelection([.init(page: self, range: range)])
    }

    public func selection(for rect: CGRect) -> PDFSelection? {
        guard !rect.isEmpty else { return nil }
        var parts = [PDFSelection.Part]()
        var pending: NSRange?
        forEachCluster { range, bounds in
            if rect.intersects(bounds) {
                pending = pending.map { NSUnionRange($0, range) } ?? range
            } else if let selected = pending {
                parts.append(.init(page: self, range: selected))
                pending = nil
            }
        }
        if let pending { parts.append(.init(page: self, range: pending)) }
        return parts.isEmpty ? nil : PDFSelection(parts)
    }

    public func selectionForLine(at point: CGPoint) -> PDFSelection? {
        guard let line = try? lines().first(where: { $0.bounds.contains(point) }) else { return nil }
        return selection(for: NSRange(line.range))
    }

    public func selectionForWord(at point: CGPoint) -> PDFSelection? {
        guard let page = try? readingPage(), let map = try? reader.geometry(index + 1).userToPage,
              let position = page.position(at: point.applying(map), tolerance: 0),
              let fragment = try? reader.word(at: position) else { return nil }
        let prefix = String(decoding: page.text.utf8.prefix(fragment.utf8.lowerBound), as: UTF8.self)
        return selection(for: NSRange(location: prefix.utf16.count, length: fragment.text.utf16.count))
    }
}
