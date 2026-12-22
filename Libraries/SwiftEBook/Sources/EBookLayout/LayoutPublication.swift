import PublicationCore
import EBookStyles
import Foundation

public enum LayoutResourceLimit {
    public static let bytes = 48 * 1024 * 1024
}

/// A single publication supplies the same resource policy for layout and chapter parsing.
public protocol LayoutPublication: ChapterResources {
    var spine: [ChapterModel.SpineItem] { get }
    var language: String? { get }
    var readingDirection: String? { get }
    func isSVGImage(_ reference: EBookReference) -> Bool
    func data(for reference: EBookReference, limit: Int) throws -> Data?
    func fontData(for reference: EBookReference, limit: Int) throws -> Data?
    func chapter(at index: Int) throws -> EBookChapter
    var chapterStyles: any ChapterStyleSupport.Type { get }
    func legacyPageImage(in chapter: EBookChapter, css: EBookCSS) -> [Int]?
}

public extension LayoutPublication {
    func legacyPageImage(in chapter: EBookChapter, css: EBookCSS) -> [Int]? { nil }

    func imageData(for reference: EBookReference, limit: Int = LayoutResourceLimit.bytes) throws -> Data? {
        guard let image = reference.inlineImage else { return try data(for: reference, limit: limit) }
        guard image.bytes.count <= limit else { throw PublicationReadError.resourceLimit }
        return image.bytes
    }
}

/// Only publications that support cross-chapter composition provide these per-open caches.
public protocol ChapterFlowPublication: LayoutPublication {
    var chapterOpenings: EBookChapterOpenings { get }
    var decodedImages: EBookDecodedImages { get }
}
