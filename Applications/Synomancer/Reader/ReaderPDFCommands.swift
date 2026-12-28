import CoreGraphics
import CoreText
import Foundation
import PDFCore

// These payloads are persisted in the library edit queue. Keep their Codable
// representation independent of the document and view used to create them.
enum ReaderPDFEditing {
    enum Direction: String, Codable, Sendable { case earlier, later }

    enum OutlineEdit: Codable, Sendable {
        enum Movement: String, Codable, Sendable { case up, down, indent, outdent }

        case add(label: String, pageID: String, after: [Int]? = nil)
        case rename(path: [Int], expected: String?, label: String)
        case delete(path: [Int], expected: String?)
        case retarget(path: [Int], expected: String?, pageID: String, point: CGPoint? = nil)
        case relocate(OutlineMove)
        case move(path: [Int], expected: String?, direction: Movement)
    }

    // Both paths and the insertion slot refer to the tree before removal.
    struct OutlineMove: Codable, Sendable {
        let path: [Int]
        let expected: String?
        let parent: [Int]
        let index: Int

        // Keep expanded branches attached to their original entries across both index shifts.
        func updatedPath(_ old: [Int]) -> [Int] {
            guard let resultPath else { return old }
            if old.starts(with: path) { return resultPath + old.dropFirst(path.count) }
            var updated = old
            for (prefix, delta) in [(path, -1), (resultPath, 1)] {
                let depth = prefix.count - 1
                if updated.count > depth, updated.starts(with: prefix.dropLast()), updated[depth] >= prefix[depth] {
                    updated[depth] += delta
                }
            }
            return updated
        }

        var resultPath: [Int]? {
            guard let source = path.last, !parent.starts(with: path), parent.count < 256 else { return nil }
            var result = parent + [index]
            let depth = path.count - 1
            if result.count > depth, result.starts(with: path.dropLast()), result[depth] > source {
                result[depth] -= 1
            }
            return result == path ? nil : result
        }
    }

    enum PageExport: Sendable {
        case extract(Set<String>)
        case split(before: String)
    }

    enum ExportedPages: Sendable {
        case extracted(Data)
        case split(at: Int, earlier: Data, later: Data)
    }

    enum Command: Codable, Sendable {
        case saveForm
        case resize(Set<String>, CGSize)
        case rotate(Set<String>, Int)
        case delete(Set<String>)
        case move(Set<String>, Direction)
        case reorder([String])
        case blank(after: String)
        case insert(after: String)
        case retain(Set<String>)
        // Retain decoding and replay for edits queued by earlier versions.
        case translate(ReaderPDFPageContent.Translation)
        case bodyText(ReaderPDFBodyText.Edit)
        case image(ReaderPDFPageContent.Image)
        case link(ReaderPDFPageContent.Link)
        case outline(OutlineEdit)

        var hasPreparedPageContent: Bool {
            switch self {
            case .resize, .translate, .bodyText, .image: true
            default: false
            }
        }

        var hasPreparedSnapshot: Bool {
            if case .saveForm = self { return true }
            return hasPreparedPageContent
        }

        var needsInsertedDocument: Bool {
            if case .insert = self { return true }
            return false
        }

        var preservesViewport: Bool {
            switch self {
            case .translate, .bodyText, .image, .link, .outline: true
            default: false
            }
        }
    }

    static func orderAfterDrop(in pages: [String], dragged: String, selected: Set<String>,
                               onto target: String) -> [String]? {
        let moving: Set<String> = selected.contains(dragged) ? selected : [dragged]
        guard !moving.contains(target), moving.isSubset(of: Set(pages)),
              let sourceIndex = pages.firstIndex(of: dragged),
              let targetIndex = pages.firstIndex(of: target) else { return nil }
        let group = pages.filter(moving.contains)
        var order = pages.filter { !moving.contains($0) }
        guard let targetInOrder = order.firstIndex(of: target) else { return nil }
        order.insert(contentsOf: group, at: sourceIndex < targetIndex ? targetInOrder + 1 : targetInOrder)
        return order == pages ? nil : order
    }

    @concurrent
    static func exportPages(_ request: PageExport, source: Data, pageIDs: [String]) async throws -> ExportedPages {
        try Task.checkCancellation()
        let allPages = Set(pageIDs)
        guard allPages.count == pageIDs.count, let provider = CGDataProvider(data: source as CFData),
              let raw = CGPDFDocument(provider), raw.numberOfPages == pageIDs.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let editor = try PDFEditingDocument(data: source)
        let revision = await editor.revision
        switch request {
        case .extract(let ids):
            guard !ids.isEmpty, ids.isSubset(of: allPages) else { throw ReaderFailure.unsupportedPDFEdit }
            let numbers = Set(pageIDs.indices.filter { ids.contains(pageIDs[$0]) }.map { $0 + 1 })
            return try await .extracted(editor.exportPages(numbers, expected: revision))
        case .split(let page):
            guard let index = pageIDs.firstIndex(of: page), index > 0 else { throw ReaderFailure.unsupportedPDFEdit }
            let parts = try await editor.split(before: index + 1, expected: revision)
            return .split(at: index, earlier: parts.earlier, later: parts.later)
        }
    }

    static func movedPages(_ pages: [String], selected ids: Set<String>, direction: Direction) throws -> [String] {
        guard !ids.isEmpty, ids.isSubset(of: Set(pages)) else { throw ReaderFailure.unsupportedPDFEdit }
        var updated = pages
        switch direction {
        case .earlier:
            for index in updated.indices.dropFirst() where
                ids.contains(updated[index]) && !ids.contains(updated[index - 1]) {
                updated.swapAt(index, index - 1)
            }
        case .later:
            for index in updated.indices.dropLast().reversed() where
                ids.contains(updated[index]) && !ids.contains(updated[index + 1]) {
                updated.swapAt(index, index + 1)
            }
        }
        return updated
    }

    static func organize(_ command: Command, pages: [String], editID: UUID, data: Data) throws
        -> (pages: [String], data: Data) {
        let order = ReaderPDFPageOrder(pages)
        guard !pages.isEmpty, order.indices.count == pages.count,
              pages.count <= ReaderPDFAnchor.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
        let updated: [String]
        func page(_ id: String) throws -> Int {
            guard let index = order.indices[id] else { throw ReaderFailure.unsupportedPDFEdit }
            return index + 1
        }
        switch command {
        case .outline(let outline):
            let operation: PDFOutlineEdit
            switch outline {
            case .add(let title, let id, let after):
                operation = .add(title: title, page: try page(id), after: after)
            case .rename(let path, let expected, let title):
                operation = .rename(path: path, expected: expected, title: title)
            case .delete(let path, let expected):
                operation = .delete(path: path, expected: expected)
            case .retarget(let path, let expected, let id, let point):
                operation = .retarget(path: path, expected: expected, page: try page(id), point: point)
            case .relocate(let move):
                operation = .relocate(path: move.path, expected: move.expected, parent: move.parent, index: move.index)
            case .move(let path, let expected, let direction):
                let step: PDFOutlineEdit.Direction = switch direction {
                case .up: .up
                case .down: .down
                case .indent: .indent
                case .outdent: .outdent
                }
                operation = .move(path: path, expected: expected, direction: step)
            }
            return (pages, try PDFEditingDocument.editingOutline(data, edit: operation))
        case .link(let link):
            guard link.regions.count <= 512 else { throw ReaderFailure.unsupportedPDFEdit }
            let regions = try link.regions.map { (page: try page($0.pageID), bounds: $0.bounds) }
            let previous = try link.replacing.map { (page: try page($0.pageID), bounds: $0.bounds, occurrence: $0.occurrence) }
            let target: PDFReadingLink?
            switch link.destination {
            case .web(let url):
                guard url.absoluteString.utf8.count <= 4096 else { throw ReaderFailure.unsupportedPDFEdit }
                target = .web(url)
            case .page(let id): target = .page(try page(id))
            case nil: target = nil
            }
            return (pages, try PDFEditingDocument.editingLinks(data, regions: regions, target: target,
                replacing: previous, preserveDestination: link.preservesDestination == true))
        case .rotate(let selected, let degrees):
            guard degrees == 90 || degrees == -90, !selected.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            let numbers = pages.indices.compactMap { selected.contains(pages[$0]) ? $0 + 1 : nil }
            guard numbers.count == selected.count else { throw ReaderFailure.unsupportedPDFEdit }
            return (pages, try PDFEditingDocument.rotating(data, pages: numbers, quarterTurns: degrees / 90))
        case .delete(let selection), .retain(let selection):
            guard !selection.isEmpty, selection.isSubset(of: Set(pages)) else { throw ReaderFailure.unsupportedPDFEdit }
            let retain: Bool
            if case .retain = command { retain = true } else { retain = false }
            let kept = pages.indices.filter { selection.contains(pages[$0]) == retain }
            guard !kept.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            return (kept.map { pages[$0] }, try PDFEditingDocument.retaining(data, pages: kept.map { $0 + 1 }))
        case .blank(let following):
            guard let index = order.indices[following], order.indices[editID.uuidString] == nil,
                  pages.count < ReaderPDFAnchor.maximumPages else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            var inserted = pages
            inserted.insert(editID.uuidString, at: index + 1)
            return (inserted, try PDFEditingDocument.insertingBlank(data, after: index + 1))
        case .move(let selected, let direction):
            updated = try movedPages(pages, selected: selected, direction: direction)
        case .reorder(let requested):
            updated = requested
        default: throw ReaderFailure.unsupportedPDFEdit
        }
        guard updated.count == pages.count, Set(updated) == Set(pages) else { throw ReaderFailure.unsupportedPDFEdit }
        let numbers = updated.compactMap { order.indices[$0].map { $0 + 1 } }
        return (updated, try PDFEditingDocument.reordering(data, pages: numbers))
    }
}

enum ReaderPDFBodyText {
    enum Alignment: String, CaseIterable, Codable, Sendable {
        case left, center, right, justified

        var coreTextValue: CTTextAlignment {
            switch self {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justified: .justified
            }
        }
    }

    struct Line: Codable, Sendable {
        let point: CGPoint
        let string: String
        var paragraphRanges: [Range<Int>]? = nil
    }

    struct Edit: Codable, Sendable {
        let pageID: String
        let original: Line?
        let text: String
        let frame: CGRect
        let style: ReaderPDFTextStyle
        let alignment: Alignment

        var isValid: Bool {
            text.utf8.count <= 65_536 && (original?.string.utf8.count ?? 0) <= 65_536
                && (original?.paragraphRanges.map { !$0.isEmpty && $0.count <= 1024
                    && $0.allSatisfy { $0.lowerBound >= 0 && !$0.isEmpty } } ?? true)
                && style.isValid && style.rotation == 0 && style.background == nil
                && [frame.minX, frame.minY, frame.width, frame.height,
                    original?.point.x ?? 0, original?.point.y ?? 0].allSatisfy { $0.isFinite && abs($0) <= 1e7 }
                && !frame.isEmpty
        }
    }
}
