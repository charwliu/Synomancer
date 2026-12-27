import struct GraphicsCore.Rect2D
import struct GraphicsCore.Size2D
#if HB_RENDER_PROBE
import CoreGraphics
@_spi(Reader) import EBook
@_spi(Reader) import EBookSystemRenderer
#endif
import EBookLayout
import EBookStyles
import EPUBCore
import Foundation
import PublicationCore

private enum Styles: LayoutStyleSupport {
    static let formulaLabel = "Formula"
}

private struct Book: LayoutPublication {
    let archive: EPUBArchive?
    let path: String
    let language: String?
    var fixed: Size2D? = nil
    var directory: URL? = nil
    let readingDirection: String? = nil
    let spine = [ChapterModel.SpineItem.kindle(index: 0, id: "sample", mediaType: "application/xhtml+xml", isLinear: true)]
    var chapterStyles: any ChapterStyleSupport.Type { Styles.self }

    func chapter(at index: Int) throws -> EBookChapter {
        let reference = EBookReference(path: path)
        let bytes: Data
        if archive != nil || directory != nil {
            guard let data = try data(for: reference, limit: LayoutResourceLimit.bytes) else {
                throw CocoaError(.fileNoSuchFile)
            }
            bytes = data
        } else if fixed != nil {
            bytes = Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="640" height="800">
              <text x="320" y="100" font-size="28" text-anchor="middle">Book</text>
              <text x="40" y="200" rotate="-10 0 10">日本語</text>
              <text font-family="Helvetica" font-size="26"><textPath path="M30 450 Q270 290 550 450"
                method="stretch" startOffset="30%">River</textPath></text>
            </svg>
            """.utf8)
        } else {
            let html = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <p>Latin 中文 <ruby>東京<rt>とうきょう</rt></ruby> 한글 العربية</p>
            <p>لا سلام لَا السَّلَامُ عَلَيْكُمْ</p>
            <p><math xmlns="http://www.w3.org/1998/Math/MathML"><mi>x</mi><mo>+</mo><mn>1</mn></math></p>
            </body></html>
            """
            bytes = Data(html.utf8)
        }
        var builder = EBookChapterBuilder(support: Styles.self, reference: reference)
        try builder.read(EBookMarkup.read(bytes), publicationLanguage: language, fixedMarkup: fixed != nil,
                         stylesheetPublication: self, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                              fixedMarkup: fixed != nil, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
    }

    func isSVGImage(_ reference: EBookReference) -> Bool { reference.path.hasSuffix(".svg") }
    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        if let archive { return try archive.data(for: reference.path, limit: limit) }
        guard let directory else { return nil }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(reference.path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { throw CocoaError(.fileReadNoPermission) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: min(limit, LayoutResourceLimit.bytes) + 1) ?? Data()
        guard bytes.count <= min(limit, LayoutResourceLimit.bytes) else { throw PublicationReadError.resourceLimit }
        return bytes
    }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? { try data(for: reference, limit: limit) }
    func styleResource(_ href: String, from source: String) -> EBookReference? { .init(href: href, from: source) }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try data(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }
}

@MainActor private func check(_ book: Book) async throws {
    let size = Size2D(width: 640, height: 800)
    let chapter = try book.chapter(at: 0)
    let layout = try EBookLayout(package: book, chapter: chapter,
        configuration: .init(viewport: .init(width: size.width, height: size.height), appearance: .init(columns: .single)))
    let lines = layout.pages.flatMap(\.columns).flatMap(\.lines)
    guard layout.textBackend == .harfBuzz, !lines.isEmpty, lines.allSatisfy({ $0.textBackend == .harfBuzz })
    else { throw PublicationReadError.resourceLimit }
    if book.fixed != nil {
        let rect = layout.selectionRects(for: 0..<4, onPage: 0).reduce(Rect2D.null) { $0.union($1) }
        guard !rect.isEmpty, abs(rect.midX - 320) < 2,
              let hit = layout.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0),
              (0..<4).contains(hit.logicalOffset) else { throw CocoaError(.fileReadCorruptFile) }
    }
    #if HB_RENDER_PROBE
    guard let canvas = CGContext(data: nil, width: 640, height: 800, bitsPerComponent: 8, bytesPerRow: 2560,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw PublicationReadError.resourceLimit }
    for (index, page) in layout.pages.enumerated() where !page.columns.isEmpty {
        canvas.clear(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        SystemPageRenderer().draw(EBookNativePage(layout: layout, index: index, fillsPaper: false), in: canvas)
        guard let pixels = canvas.data,
              UnsafeRawBufferPointer(start: pixels, count: canvas.bytesPerRow * canvas.height).contains(where: { $0 != 0 })
        else { throw CocoaError(.fileReadCorruptFile) }
    }
    try await checkRendering(layout, name: book.path, fixed: book.fixed != nil)
    #endif
    print("\(book.path) HB pages=\(layout.pages.count) lines=\(lines.count)")
}

try await check(Book(archive: nil, path: "sample.xhtml", language: "en"))
try await check(Book(archive: nil, path: "fixed.svg", language: "ja", fixed: Size2D(width: 640, height: 800)))
if let root = ProcessInfo.processInfo.environment["EBOOK_REAL_PROFILE_DIR"] {
    for (name, path, language) in [("English", "text/part0002.html", "en"), ("Chinese", "OEBPS/Text/part0011.xhtml", "zh")] {
        let url = URL(fileURLWithPath: root).appendingPathComponent(name + ".epub")
        try await check(Book(archive: EPUBArchive(file: url), path: path, language: language))
    }
}
if let root = ProcessInfo.processInfo.environment["EBOOK_WHERE_MONEY_IS_FIXTURE"] {
    try await check(Book(archive: nil, path: "e9781982185169/xhtml/index.xhtml", language: "en",
                   directory: URL(fileURLWithPath: root, isDirectory: true)))
}
