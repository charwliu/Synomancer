import CoreGraphics
import Foundation

struct ReaderEPUBImageIntrinsicSize {
    let width: CGFloat?
    let height: CGFloat?
    let ratio: CGFloat?
}

/// Loads publication SVG in static mode, with a style scope separate from the referring page.
final class ReaderEPUBSVGResources {
    final class View {
        private(set) var bounds: CGRect?
        private(set) var aspectRatio: String?
        private(set) var transform = CGAffineTransform.identity

        init?(fragment: String, in chapter: ReaderEPUBChapter) {
            guard fragment.utf8.count <= 16_384 else { return nil }
            if fragment.hasPrefix("svgView(") {
                guard let specification = ReaderEPUBCSS.filterFunction(in: fragment[...]),
                      specification.rest.isEmpty else { return nil }
                let entries = ReaderEPUBCSS.components(specification.arguments, separatedBy: ";")
                var names: Set<String> = []
                for entry in entries {
                    let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let function = ReaderEPUBCSS.filterFunction(in: value[...]), function.rest.isEmpty,
                          names.insert(function.name).inserted else { return nil }
                    switch function.name {
                    case "viewbox":
                        guard let box = ReaderEPUBFixedPage.viewBox(String(function.arguments)) else { return nil }
                        bounds = box
                    case "preserveaspectratio":
                        guard let ratio = Self.parseAspectRatio(function.arguments) else { return nil }
                        aspectRatio = ratio
                    case "transform":
                        guard !function.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              let matrix = ReaderEPUBFixedPage.affine(String(function.arguments)) else { return nil }
                        transform = matrix
                    case "zoomandpan", "viewtarget":
                        // These SVG 1.1 attributes do not affect a static image.
                        continue
                    default: return nil
                    }
                }
                guard !names.isEmpty else { return nil }
            } else {
                guard let element = chapter.element(withFragment: fragment), element.name == "view",
                      element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
                bounds = ReaderEPUBFixedPage.viewBox(element)
                aspectRatio = (element.attributes["preserveAspectRatio"] ?? element.attributes["preserveaspectratio"])
                    .flatMap { Self.parseAspectRatio($0[...]) }
            }
        }

        private static func parseAspectRatio(_ value: Substring) -> String? {
            let tokens = value.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "defer" })
            guard let first = tokens.first, tokens.count <= 2,
                  tokens.dropFirst().allSatisfy({ $0 == "meet" || $0 == "slice" }) else { return nil }
            let alignments: Set<Substring> = ["none", "xMinYMin", "xMidYMin", "xMaxYMin",
                                              "xMinYMid", "xMidYMid", "xMaxYMid", "xMinYMax", "xMidYMax", "xMaxYMax"]
            return alignments.contains(first) ? tokens.joined(separator: " ") : nil
        }
    }

    struct Document {
        let chapter: ReaderEPUBChapter
        let stylesheet: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        var intrinsicSize: ReaderEPUBImageIntrinsicSize
        var hasAspectRatio: Bool
        var view: View?

        mutating func select(_ view: View, naturalSize: CGSize) -> CGSize {
            self.view = view
            guard let box = view.bounds, !box.isEmpty else { return naturalSize }
            let ratio = box.width / box.height
            guard ratio.isFinite, ratio > 0 else { return naturalSize }
            hasAspectRatio = true
            let width = intrinsicSize.width
            let height = intrinsicSize.height
            if let width, let height, width > 0, height > 0 { return naturalSize }
            intrinsicSize = .init(width: width, height: height, ratio: ratio)
            let natural = if let width, width > 0 { CGSize(width: width, height: width / ratio) }
                else if let height, height > 0 { CGSize(width: height * ratio, height: height) }
                else { box.size }
            // Keep derived ratios usable even for unusually narrow authored view boxes.
            return (natural.width > 0 && natural.width <= 32_768 && natural.height > 0 && natural.height <= 32_768)
                ? natural : naturalSize
        }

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
                        instanceVariables: ReaderEPUBCSS.Variables = [:], instancePathData: String? = nil) -> [String: String] {
            let declarations = css.svgDeclarations(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                                   instancePathData: instancePathData)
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
    private let objectRasters = NSCache<NSString, NSNumber>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        documents.countLimit = 32
        images.countLimit = 32
        objectRasters.countLimit = 256
    }

    func supportsObjectImage(_ reference: ReaderEPUBReference) -> Bool {
        if publication.isSVGImage(reference) {
            if case .document = image(for: reference) { return true }
            return false
        }
        guard !Task.isCancelled else { return false }
        let key = reference.imageCacheKey as NSString
        if let cached = objectRasters.object(forKey: key) { return cached.boolValue }
        let available = ReaderEPUBLayout.isDecodableRasterImage(reference, in: publication)
        if !Task.isCancelled { objectRasters.setObject(NSNumber(value: available), forKey: key) }
        return available
    }

    func imageReference(_ url: String, from source: String) -> ReaderEPUBReference? {
        if ReaderEPUBReference.isDataURL(url) { return inlineImages.reference(for: url) }
        if ReaderEPUBReference.isInlineImagePath(source) { return ReaderEPUBReference(href: url, from: source) }
        return publication.styleResource(url, from: source)
    }

    func isImageView(_ reference: ReaderEPUBReference) -> Bool {
        guard let fragment = reference.fragment, let document = try? document(for: reference) else { return false }
        return View(fragment: fragment, in: document.chapter) != nil
    }

    func maskImage(_ url: String, from source: String) -> (address: ReaderEPUBReference, isSVG: Bool)? {
        guard let reference = imageReference(url, from: source) else { return nil }
        if reference.fragment != nil {
            // A selected image view renders the SVG root, which cannot mask itself.
            guard reference.path != source, isImageView(reference) else { return nil }
        }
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
        let key = reference.imageCacheKey as NSString
        if let entry = images.object(forKey: key) { return entry.image }
        let image: Image
        if let fragment = reference.fragment {
            let base = self.image(for: ReaderEPUBReference(path: reference.path))
            if case .document(var document, let size) = base, let view = View(fragment: fragment, in: document.chapter) {
                let selectedSize = document.select(view, naturalSize: size)
                image = .document(document, size: selectedSize)
            } else {
                image = base
            }
        } else {
            image = validateImage(reference)
        }
        // Invalid inline artwork falls back at the host element without invalidating the book.
        let result: Image = reference.inlineImage != nil && !image.supported ? .missing : image
        if !Task.isCancelled { images.setObject(ImageEntry(result), forKey: key) }
        return result
    }

    private func validateImage(_ reference: ReaderEPUBReference) -> Image {
        do {
            guard let document = try document(for: reference) else { return .missing }
            guard let fallback = document.chapter.fixedPageSize,
                  let size = ReaderEPUBFixedPage.dimensions(document.chapter, viewport: fallback, embeddedSVG: true),
                  ReaderEPUBFixedPage.supports(document.chapter, css: document.stylesheet, embeddedSVGSize: size) else { return .unsupported }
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
