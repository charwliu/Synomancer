import EBookSystemRenderer
import EBookLayout
import CoreGraphics
import Foundation

enum EPUBImport {
    @concurrent
    static func read(file: URL) async throws -> ReaderPublicationMetadata {
        do {
            let package = try EPUBPackage(file: file)
            // Validate each spine reference, then parse the first linear chapter with the shared reader.
            // Later chapters and optional resources can be read on demand.
            for item in package.spine {
                try Task.checkCancellation()
                guard package.contentResource(for: item) != nil else { throw EPUBError.invalidPackage }
            }
            _ = try package.chapter(at: package.spine.firstIndex(where: \.isLinear) ?? 0)
            let cover = await coverPreview(in: package)
            try Task.checkCancellation()
            return ReaderPublicationMetadata(title: package.title, author: package.authors.joined(separator: ", "),
                                             language: package.language, coverPreview: cover)
        } catch EPUBError.invalidArchive, EPUBError.invalidPackage {
            throw ReaderFailure.invalidFormat
        } catch EPUBError.protectedBook {
            throw ReaderFailure.protectedBook
        } catch EPUBError.resourceLimit {
            throw ReaderFailure.publicationResourceLimit
        }
    }

    @concurrent
    static func coverPreview(in package: EPUBPackage) async -> Data? {
        readCoverPreview(in: package)
    }

    // Folder thumbnails must finish reading resources inside the coordinated file access.
    static func readCoverPreview(in package: EPUBPackage, tier: ReaderCoverTier = .preview) -> Data? {
        for reference in package.coverReferences {
            guard !Task.isCancelled else { return nil }
            if let cover = preview(reference, in: package, tier: tier) { return cover }
        }
        return nil
    }

    private static func preview(_ reference: EBookReference, in package: EPUBPackage, tier: ReaderCoverTier) -> Data? {
        if package.isSVGImage(reference) {
            let pixels = EBookSVGImages(publication: package).preview(reference,
                fitting: tier.bounds.bookSize, background: .init(gray: 1, alpha: 1))
            return pixels?.systemImage.flatMap { ReaderPublicationMetadata.encodeCoverPreview($0, tier: tier) }
        }
        if let document = package.resources.values.first(where: {
            $0.reference?.path == reference.path && ["application/xhtml+xml", "text/html"].contains($0.mediaType)
        }) {
            return try? documentPreview(reference, mediaType: document.mediaType, in: package, tier: tier)
        }
        return (try? package.data(for: reference, limit: 8 * 1024 * 1024))
            .flatMap { ReaderPublicationMetadata.makeCoverPreview($0, tier: tier) }
    }

    private static func documentPreview(_ reference: EBookReference, mediaType: String,
                                        in package: EPUBPackage, tier: ReaderCoverTier) throws -> Data? {
        guard let data = try package.data(for: reference, limit: 4 * 1024 * 1024) else { return nil }
        let root = try EBookMarkup.readChapter(data, mediaType: mediaType)
        guard root.name == "html" else { return nil }
        var builder = EBookChapterBuilder(reference: reference)
        try builder.read(root, publicationLanguage: package.language, fixedMarkup: true, stylesheetPublication: package)
        let item = package.spine.first { $0.resource.reference?.path == reference.path }
        var chapter = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil, fixedMarkup: true,
                                     fixedPageSize: item.flatMap { package.fixedViewportFallback(for: $0) }.map { .init(width: $0.width, height: $0.height) })
        if let fragment = reference.fragment, chapter.element(withFragment: fragment) == nil { return nil }

        let viewport = ReaderPublicationMetadata.maximumCoverSize
        if EBookFixedPage.dimensions(chapter, viewport: viewport.bookSize) == nil {
            // A legacy wrapper often supplies its paper size through the illustration itself.
            chapter.fixedPageSize = chapter.elements.lazy.compactMap { element -> CGSize? in
                if element.namespace == EBookMarkup.svgNamespace, element.name == "svg",
                   let box = EBookFixedPage.viewBox(element), !box.isEmpty { return box.size.platformSize }
                guard let image = element.image else { return nil }
                return try? EBookLayout.imageSize(image, in: package)?.platformSize
            }.first.map { .init(width: $0.width, height: $0.height) }
        }
        guard let size = EBookFixedPage.dimensions(chapter, viewport: viewport.bookSize),
              EBookLayout.supportsFixedMarkup(chapter, in: package) else { return nil }
        let settings = EBookLayout.Configuration(viewport: size, appearance: .init(fixedZoom: .actualSize))
        let layout = try EBookLayout(package: package, chapter: chapter, configuration: settings)
        let thumbnail = ReaderPublicationMetadata.fittedCoverSize(size.platformSize, tier: tier)
        guard let canvas = CGContext(data: nil, width: Int(thumbnail.width), height: Int(thumbnail.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(origin: .zero, size: thumbnail))
        canvas.translateBy(x: 0, y: thumbnail.height)
        canvas.scaleBy(x: thumbnail.width / size.width, y: -thumbnail.height / size.height)
        layout.draw(page: 0, in: canvas, fillsPaper: false)
        guard !Task.isCancelled, let image = canvas.makeImage() else { return nil }
        return ReaderPublicationMetadata.encodeCoverPreview(image, tier: tier)
    }
}
