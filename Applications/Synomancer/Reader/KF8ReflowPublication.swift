import Foundation

struct KF8ReflowPublication: KindleLayoutPublication {
    let source: KF8Source

    init(file: URL) throws { try self.init(file: KindleFile(file: file)) }

    init(file: KindleFile) throws {
        source = try readKindle { try KF8Source(file: file.source, support: ReaderChapterStyles.self) }
    }

    func fontData(for reference: EBookReference, limit: Int) throws -> Data? {
        try readKindle { try source.resourceFontData(for: reference, limit: limit) }
    }

    func chapter(at index: Int) throws -> EBookChapter {
        try readKindle { try source.parsedChapter(at: index) }
    }
}
