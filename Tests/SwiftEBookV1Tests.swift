// External consumer of the declarations in Libraries/SwiftEBook/DESIGN.md.
import CoreGraphics
import Foundation
import SwiftEBook

#if CHECK_SYSTEM
import EBookSystemRenderer

func checkSystem(_ snapshot: any EBookRenderSnapshot, in context: CGContext,
                 system: any EBookPageDrawing) throws {
    try system.draw(snapshot, in: context)
}
#endif

#if CHECK_MVG
import EBookMVGRenderer
import SwiftMVG

func checkMVG(_ snapshot: any EBookRenderSnapshot, adapter: any EBookPageRecording,
              renderer: any MVGRendering) async throws {
    _ = try await compilePage(snapshot, adapter: adapter, renderer: renderer)
}
#endif

func checkReader<Opening: EBookOpening>(_ reader: Opening.Type, file: URL,
                                        anchor: EBookLocator) async throws {
    let book = try await reader.open(file)
    if let cover = book.metadata.cover {
        _ = try await book.data(for: cover.id, limit: 1 << 20)
    }
    _ = try await book.navigation(.landmarks)
    let chapter = try await book.chapter(at: anchor.spine)
    let location = try await book.resolve(anchor)
    var config = EBookLayoutConfiguration(size: CGSize(width: 1024, height: 768))
    config.columns = .double
    let local = try await chapter.paginate(config)
    if let index = local.pageIndex(containing: location) {
        let leaf = try local.page(at: index)
        let revision = EBookRevision(content: book.revision, layout: leaf.layoutID, appearance: 0, overlay: 0)
        let options = EBookRenderOptions(viewport: .init(crop: leaf.bounds))
        _ = try await local.prepare(EBookRenderRequest(page: leaf, revision: revision, options: options))
    }
    let session = try await book.pagination(config)
    let page = try await session.page(containing: location)
    if let next = try await session.nextPage(after: page.id) {
        _ = try await session.previousPage(before: next.id)
    }
    if let caret = page.interaction.caret(at: .zero) {
        let selection = try await session.select(at: caret.location, unit: .paragraph)
        for span in try await selection.spans(on: page.id) {
            _ = page.interaction.selectionRects(for: span)
        }
    }
    let revision = EBookRevision(content: book.revision, layout: page.layoutID, appearance: 0, overlay: 0)
    let options = EBookRenderOptions(viewport: .init(crop: page.bounds))
    let request = try EBookRenderRequest(page: page, revision: revision, options: options)
    _ = try await session.prepare(request)
    _ = try await session.reflow(config, preserving: anchor)
    await book.cache.trim(.warning)
    await session.close()
    await book.close()
}

private struct Page: EBookPage, EBookInteractionMap {
    let id = UUID()
    let sessionID = UUID()
    let layoutID = UUID()
    let contentRevision = "r"
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
    let spans = [EBookSpan(spine: 0, utf16: 10..<20), EBookSpan(spine: 1, utf16: 0..<4)]
    var interaction: any EBookInteractionMap { self }
    var clusters: [any EBookTextCluster] { [] }
    var accessibility: [any EBookAccessibilityElement] { [] }
    var leaves: [any EBookBookmarkLeaf] { [] }
    func hits(at point: CGPoint) -> [EBookHitResult] { [] }
    func caret(at point: CGPoint) -> EBookCaret? { nil }
    func selectionRects(for span: EBookSpan) -> [CGRect] { [] }
}

@main
enum ContractChecks {
    static func reject(_ expected: EBookError, _ action: () throws -> Void) {
        do {
            try action()
            fatalError("Expected invalid input to fail")
        } catch let error as EBookError {
            precondition(error == expected, "Expected \(expected), got \(error)")
        } catch {
            fatalError("Expected \(expected), got \(error)")
        }
    }

    static func main() throws {
        let samples: [(EBookRendition, EBookSourcePoint?)] = [
            (.epub, .epub(cfi: "epubcfi(/6/4!/4/2:8)", fragment: "intro")),
            (.kf8, .kf8(originalByte: 203, fragmentID: nil, byteInPart: 1)),
            (.kf8, .kf8(originalByte: 891, fragmentID: 12, byteInPart: 23)),
            (.mobi6, .mobi6(filepos: 127)), (.mobi6, nil)
        ]
        let text = EBookLocation.text(spine: 0, utf16: 8, affinity: .downstream)
        let fixed = EBookLocation.fixed(spine: 0, normalized: .init(x: 0.25, y: 0.6))
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var locators: [EBookLocator] = []
        for (edition, point) in samples {
            let item = try EBookLocator(revision: "r", rendition: edition, spineID: "a",
                                        location: point == nil ? fixed : text, source: point)
            let copy = try decoder.decode(EBookLocator.self, from: encoder.encode(item))
            precondition(copy == item)
            locators.append(copy)
        }
        let first = locators[0]
        let fixture = Data(#"""
        {"schemaVersion":1,"revision":"r","rendition":"epub","spineID":"a","spine":0,
         "source":{"epub":{"cfi":"epubcfi(/6/4!/4/2:8)","fragment":"intro"}},"utf16":8,"downstream":true}
        """#.utf8)
        let persisted = try decoder.decode(EBookLocator.self, from: fixture)
        precondition(persisted == first)
        let invalid: [(EBookLocation, EBookSourcePoint?)] = [
            (text, .mobi6(filepos: 8)), (text, .epub(cfi: nil, fragment: nil)),
            (.fixed(spine: 0, normalized: .init(x: 1.2, y: 0)), nil),
            (.text(spine: 0, utf16: -1, affinity: .upstream), nil)
        ]
        for (loc, source) in invalid {
            reject(.invalidLocator) { _ = try EBookLocator(revision: "r", rendition: .epub, spineID: "a",
                                          location: loc, source: source) }
        }
        let raw = try JSONSerialization.jsonObject(with: encoder.encode(first)) as! [String: Any]
        let badFields: [String: Any] = ["spine": -1, "schemaVersion": 99, "rendition": "mobi6",
                                       "normalized": [0.2, 0.3], "revision": "", "utf16": -1]
        for (key, value) in badFields {
            var changed = raw
            changed[key] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            reject(key == "schemaVersion" ? .unsupportedVersion : .invalidLocator) {
                _ = try decoder.decode(EBookLocator.self, from: data)
            }
        }
        let last = try EBookLocator(revision: "r", rendition: .epub, spineID: "b",
                                    location: .text(spine: 1, utf16: 0, affinity: .upstream))
        let range = try EBookRange(start: first, end: last)
        let copy = try decoder.decode(EBookRange.self, from: encoder.encode(range))
        precondition(range == copy)
        reject(.invalidLocator) { _ = try EBookRange(start: last, end: first) }
        reject(.invalidLocator) { _ = try EBookRange(start: first, end: locators[1]) }
        let duplicate = try EBookLocator(revision: "r", rendition: .epub, spineID: "a",
                                         location: .text(spine: 1, utf16: 0, affinity: .upstream))
        reject(.invalidLocator) { _ = try EBookRange(start: first, end: duplicate) }
        let reversed = try encoder.encode(["start": last, "end": first])
        reject(.invalidLocator) { _ = try decoder.decode(EBookRange.self, from: reversed) }
        reject(.invalidConfiguration) { _ = try EBookBudget(bytes: 0, maxInFlight: 1) }
        let page = Page()
        let rev = EBookRevision(content: "r", layout: page.layoutID, appearance: 1, overlay: 2)
        var options = EBookRenderOptions(viewport: .init(crop: page.bounds))
        let marks = page.spans.map { EBookOverlay(id: UUID(), kind: .speech, geometry: .text($0), rgba: 0xFFDD0080) }
        let request = try EBookRenderRequest(page: page, revision: rev, options: options, overlays: marks)
        precondition(request.overlays.count == 2)
        reject(.staleRevision) { _ = try EBookRenderRequest(page: Page(), revision: rev, options: options) }
        options.viewport.crop.size.width = .infinity
        reject(.invalidConfiguration) { _ = try EBookRenderRequest(page: page, revision: rev, options: options) }
        options.viewport.crop = page.bounds
        options.viewport.zoom = 0
        reject(.invalidConfiguration) { _ = try EBookRenderRequest(page: page, revision: rev, options: options) }
        print("Locator, range, budget and render request checks passed")
    }
}
