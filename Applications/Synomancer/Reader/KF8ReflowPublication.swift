import Foundation

extension KF8ReflowPublication: ReaderReflowPublication {
    init(file: URL) throws { try self.init(file: KindleFile(file: file)) }

    init(file: KindleFile) throws {
        self = try readKindle { try Self(file: file.source, support: ReaderChapterStyles.self) }
    }

    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        try readKindle { try resourceData(for: reference, limit: limit) }
    }

    func navigation() throws -> EPUBPackage.Navigation {
        try readKindle { try parsedNavigation() }
    }

    func fontData(for reference: EBookReference, limit: Int) throws -> Data? {
        try readKindle { try resourceFontData(for: reference, limit: limit) }
    }

    func chapter(at index: Int) throws -> EBookChapter {
        try readKindle { try parsedChapter(at: index) }
    }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: EBookSpread] {
        kindleFixedSpreads(viewport: viewport, columns: columns)
    }
}
