import Foundation
import EBookStyles
import PublicationCore

extension EPUBArchive {
    public func parseChapter(at index: Int, resource: ChapterModel.Resource, steps: [EPUBCFI.Step],
                             language: String?, fixed: Bool, fixedPageSize: CGSize?,
                             publication: any ChapterResources, support: any ChapterStyleSupport.Type,
                             cache: EBookParsedChapters? = nil) throws -> EBookChapter {
        try Task.checkCancellation()
        guard let reference = resource.reference, let data = try data(for: reference.path) else {
            throw PublicationReadError.invalidPackage
        }
        var builder = EBookChapterBuilder(support: support, reference: reference)
        let mediaType = resource.mediaType
        if mediaType.hasPrefix("image/"), mediaType != "image/svg+xml" {
            return builder.finish(spineIndex: index, packageSteps: steps, imagePage: reference)
        }
        let root = try EBookMarkup.readChapter(data, mediaType: mediaType)
        if mediaType == "image/svg+xml",
           root.name != "svg" || (root.namespace != nil && root.namespace != EBookMarkup.svgNamespace) {
            throw PublicationReadError.invalidPackage
        }
        try builder.read(root, publicationLanguage: language, fixedMarkup: fixed,
                         stylesheetPublication: publication, fixedPageSize: fixedPageSize)
        // Capture only the archive so the cache never retains its owning publication.
        let source = EPUBCFI.SourceText.Loader {
            guard let bytes = try self.data(for: reference.path) else { throw PublicationReadError.invalidPackage }
            return try EPUBCFI.SourceText(EBookMarkup.readChapter(bytes, mediaType: mediaType))
        }
        let chapter = builder.finish(spineIndex: index, packageSteps: steps, imagePage: nil,
                                     fixedMarkup: fixed, fixedPageSize: fixedPageSize, cfiSource: source)
        try Task.checkCancellation()
        cache?.insert(chapter, sourceBytes: data.count)
        return chapter
    }
}
