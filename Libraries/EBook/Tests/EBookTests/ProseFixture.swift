import Foundation
@_spi(Reader) import EBook
@testable import EBookLayout
import EBookStyles

enum TestStyles: LayoutStyleSupport {
    static let formulaLabel = "Formula"
}

struct FileLayoutBook: ChapterFlowPublication {
    enum Source {
        case archive(Archive)
        case directory(URL)
    }
    let source: Source
    let paths: [String]
    var fixed: CGSize? = nil
    var readingDirection: String? = nil
    let chapterOpenings = EBookChapterOpenings()
    let decodedImages = EBookDecodedImages()
    let language: String? = "en"
    var chapterStyles: any ChapterStyleSupport.Type { TestStyles.self }
    var spine: [ChapterModel.SpineItem] {
        paths.enumerated().map { .kindle(index: $0.offset, id: $0.element,
                                        mediaType: "application/xhtml+xml", isLinear: true) }
    }

    func chapter(at index: Int) throws -> ParsedChapter {
        try chapter(at: index, transform: { $0 })
    }

    func chapter(at index: Int, transform: (Data) -> Data) throws -> ParsedChapter {
        let path = paths[index]
        guard let bytes = try data(for: .init(path: path), limit: LayoutResourceLimit.bytes) else { throw CocoaError(.fileReadNoSuchFile) }
        var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: path))
        try builder.read(Markup.read(transform(bytes)), publicationLanguage: language, fixedMarkup: fixed != nil,
                         stylesheetPublication: self, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil,
                              fixedMarkup: fixed != nil, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
    }

    func isSVGImage(_ reference: EBookReference) -> Bool { reference.path.hasSuffix(".svg") }
    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        switch source {
        case .archive(let archive): return try archive.data(for: reference.path, limit: limit)
        case .directory(let directory):
            let bytes = try Data(contentsOf: directory.appendingPathComponent(reference.path))
            guard bytes.count <= limit else { throw ArchiveError.resourceLimit }
            return bytes
        }
    }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? { try data(for: reference, limit: limit) }
    func styleResource(_ href: String, from source: String) -> EBookReference? { .init(href: href, from: source) }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try data(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }
}

// Shared by the Release measurement and the live viewer. Only local samples are used.
extension FileLayoutBook {
    static let matchedBooks = [("English", "text/part0002.html"), ("Chinese", "OEBPS/Text/part0011.xhtml")]

    static func matched(root: URL, name: String) throws -> (FileLayoutBook, ParsedChapter) {
        guard let path = matchedBooks.first(where: { $0.0 == name })?.1 else { throw CocoaError(.fileReadNoSuchFile) }
        let archive = try Archive(file: root.appendingPathComponent(name + ".epub"))
        let original = FileLayoutBook(source: .archive(archive), paths: [path])
        let prose = try original.chapter(at: 0).text.string.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ").replacingOccurrences(of: "\u{fffc}", with: "")
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let html = """
        <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
        @font-face { font-family: Bench; src: url('Bench.otf'); }
        body, p { font-family: Bench; font-size: 18pt; line-height: 28pt; margin: 0; padding: 0;
                  text-indent: 0; text-align: justify; }
        </style></head><body><p>\(prose)</p></body></html>
        """
        let book = FileLayoutBook(source: .directory(root), paths: ["Bench.xhtml"])
        var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: book.paths[0]))
        try builder.read(Markup.read(Data(html.utf8)), publicationLanguage: book.language, fixedMarkup: false,
                         stylesheetPublication: book)
        let chapter = builder.finish(spineIndex: 0, packageSteps: book.spine[0].cfiSteps, imagePage: nil, fixedMarkup: false)
        return (book, chapter)
    }
}
