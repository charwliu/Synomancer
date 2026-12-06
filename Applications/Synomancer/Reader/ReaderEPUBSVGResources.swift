import Foundation

/// Loads publication SVG in static mode, with a style scope separate from the referring page.
final class ReaderEPUBSVGResources {
    struct Document {
        let chapter: ReaderEPUBChapter
        let stylesheet: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        let hasIntrinsicDimensions: Bool

        var scope: Scope { Scope(chapter: chapter, css: stylesheet, children: children) }
    }

    struct Scope {
        let chapter: ReaderEPUBChapter
        let css: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]

        func properties(of element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
            let declarations = css.svgDeclarations(for: element, instanceRoot: instanceRoot)
            return element.attributes.merging(declarations) { _, value in value }
        }
    }

    private final class Entry {
        let result: Result<Document?, any Error>

        init(_ result: Result<Document?, any Error>) { self.result = result }
    }

    private let publication: any ReaderReflowPublication
    private let documents = NSCache<NSString, Entry>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        documents.countLimit = 32
    }

    func maskImage(_ url: String, from source: String) -> (address: ReaderEPUBReference, isSVG: Bool)? {
        guard let reference = publication.styleResource(url, from: source), reference.fragment == nil else { return nil }
        return (reference, publication.isSVGImage(reference))
    }

    func document(for reference: ReaderEPUBReference) throws -> Document? {
        try Task.checkCancellation()
        guard publication.isSVGImage(reference) else { return nil }
        let key = reference.path as NSString
        if let entry = documents.object(forKey: key) { return try entry.result.get() }
        let result = Result { try read(ReaderEPUBReference(path: reference.path)) }
        if !Task.isCancelled { documents.setObject(Entry(result), forKey: key) }
        return try result.get()
    }

    private func read(_ reference: ReaderEPUBReference) throws -> Document? {
        guard let data = try publication.data(for: reference, limit: 4 * 1024 * 1024) else { return nil }
        let root = try ReaderEPUBMarkup.read(data)
        guard root.name == "svg", root.namespace == nil || root.namespace == ReaderEPUBMarkup.svgNamespace else {
            throw ReaderEPUBError.invalidPackage
        }
        var builder = ReaderEPUBChapterBuilder(reference: reference)
        try builder.read(root, publicationLanguage: publication.language)
        func length(_ key: String) -> CGFloat? {
            guard let value = ReaderEPUBFixedPage.length(root.attributes[key]), value > 0 else { return nil }
            return value
        }
        let width = length("width")
        let height = length("height")
        let fallback = CGSize(width: width ?? 300, height: height ?? 150)
        let chapter = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil,
                                     fixedMarkup: true, fixedPageSize: fallback)
        guard chapter.elements.first != nil else { throw ReaderEPUBError.invalidPackage }
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        return Document(chapter: chapter, stylesheet: ReaderEPUBCSS(embeddedSVG: chapter), children: children,
                        hasIntrinsicDimensions: width != nil && height != nil)
    }
}
