import Foundation

struct ReaderEPUBImageIntrinsicSize {
    let width: CGFloat?
    let height: CGFloat?
    let ratio: CGFloat?
}

/// Loads publication SVG in static mode, with a style scope separate from the referring page.
final class ReaderEPUBSVGResources {
    struct Document {
        let chapter: ReaderEPUBChapter
        let stylesheet: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        let intrinsicSize: ReaderEPUBImageIntrinsicSize
        let hasAspectRatio: Bool

        var scope: Scope { Scope(chapter: chapter, css: stylesheet, children: children) }
    }

    enum Image {
        case missing
        case unsupported
        case document(Document, size: CGSize)

        var supported: Bool {
            if case .unsupported = self { return false }
            return true
        }
    }

    struct Scope {
        let chapter: ReaderEPUBChapter
        let css: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]

        func properties(of element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil,
                        instanceVariables: ReaderEPUBCSS.Variables = [:]) -> [String: String] {
            let declarations = css.svgDeclarations(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
            return ReaderEPUBSVGMarkers.presentationAttributes(element.attributes).merging(declarations) { _, value in value }
        }
    }

    private final class Entry {
        let result: Result<Document?, any Error>

        init(_ result: Result<Document?, any Error>) { self.result = result }
    }

    private final class ImageEntry {
        let image: Image

        init(_ image: Image) { self.image = image }
    }

    private let publication: any ReaderReflowPublication
    private let inlineImages = ReaderEPUBInlineImageCache()
    private let documents = NSCache<NSString, Entry>()
    private let images = NSCache<NSString, ImageEntry>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        documents.countLimit = 32
        images.countLimit = 32
    }

    func imageReference(_ url: String, from source: String) -> ReaderEPUBReference? {
        if ReaderEPUBReference.isDataURL(url) { return inlineImages.reference(for: url) }
        if ReaderEPUBReference.isInlineImagePath(source) { return ReaderEPUBReference(href: url, from: source) }
        return publication.styleResource(url, from: source)
    }

    func maskImage(_ url: String, from source: String) -> (address: ReaderEPUBReference, isSVG: Bool)? {
        guard let reference = imageReference(url, from: source), reference.fragment == nil else { return nil }
        return (reference, publication.isSVGImage(reference))
    }

    func document(for reference: ReaderEPUBReference) throws -> Document? {
        try Task.checkCancellation()
        guard publication.isSVGImage(reference) else { return nil }
        let key = reference.path as NSString
        if let entry = documents.object(forKey: key) { return try entry.result.get() }
        let result = Result { try read(reference.fragment == nil ? reference : ReaderEPUBReference(path: reference.path)) }
        if !Task.isCancelled { documents.setObject(Entry(result), forKey: key) }
        return try result.get()
    }

    func image(for reference: ReaderEPUBReference) -> Image {
        guard reference.fragment == nil else { return .unsupported }
        let key = reference.path as NSString
        if let entry = images.object(forKey: key) { return entry.image }
        let image = validateImage(reference)
        // Invalid inline artwork falls back at the host element without invalidating the book.
        let result: Image = reference.inlineImage != nil && !image.supported ? .missing : image
        if !Task.isCancelled { images.setObject(ImageEntry(result), forKey: key) }
        return result
    }

    private func validateImage(_ reference: ReaderEPUBReference) -> Image {
        do {
            guard let document = try document(for: reference) else { return .missing }
            guard let fallback = document.chapter.fixedPageSize,
                  let size = ReaderEPUBFixedPage.dimensions(document.chapter, viewport: fallback),
                  ReaderEPUBFixedPage.supports(document.chapter, css: document.stylesheet) else { return .unsupported }
            return .document(document, size: size)
        } catch ReaderEPUBError.invalidPackage {
            return .unsupported
        } catch ReaderEPUBError.resourceLimit {
            return .unsupported
        } catch {
            return .missing
        }
    }

    private func read(_ reference: ReaderEPUBReference) throws -> Document? {
        guard let data = try publication.imageData(for: reference, limit: 4 * 1024 * 1024) else { return nil }
        let root = try ReaderEPUBMarkup.read(data)
        guard root.name == "svg", root.namespace == nil || root.namespace == ReaderEPUBMarkup.svgNamespace else {
            throw ReaderEPUBError.invalidPackage
        }
        var builder = ReaderEPUBChapterBuilder(reference: reference)
        try builder.read(root, publicationLanguage: publication.language, fixedMarkup: true)
        func length(_ key: String) -> CGFloat? {
            guard let value = ReaderEPUBFixedPage.length(root.attributes[key]), value > 0 else { return nil }
            return value
        }
        let width = length("width")
        let height = length("height")
        let fallback = CGSize(width: width ?? 300, height: height ?? 150)
        let chapter = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil,
                                     fixedMarkup: true, fixedPageSize: fallback)
        guard let element = chapter.elements.first else { throw ReaderEPUBError.invalidPackage }
        let stylesheet = ReaderEPUBCSS(embeddedSVG: chapter)
        let style = stylesheet.declarations(for: element)
        func intrinsicLength(_ key: String) -> CGFloat? {
            guard let value = style[key] ?? root.attributes[key],
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("%"),
                  let length = ReaderEPUBFixedPage.length(value), length >= 0 else { return nil }
            return length
        }
        let intrinsicWidth = intrinsicLength("width")
        let intrinsicHeight = intrinsicLength("height")
        let ratio: CGFloat?
        if let intrinsicWidth, intrinsicWidth > 0, let intrinsicHeight, intrinsicHeight > 0 {
            ratio = intrinsicWidth / intrinsicHeight
        } else if let box = ReaderEPUBFixedPage.viewBox(element), !box.isEmpty {
            ratio = box.width / box.height
        } else { ratio = nil }
        let intrinsicSize = ReaderEPUBImageIntrinsicSize(width: intrinsicWidth, height: intrinsicHeight,
                                                        ratio: ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let hasAspectRatio = ReaderEPUBFixedPage.viewBox(element).map { !$0.isEmpty } == true || (width != nil && height != nil)
        return Document(chapter: chapter, stylesheet: stylesheet, children: children,
                        intrinsicSize: intrinsicSize, hasAspectRatio: hasAspectRatio)
    }
}
