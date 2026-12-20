import CoreGraphics
import Foundation

enum ReaderEPUBImport {
    @concurrent
    static func read(file: URL) async throws -> ReaderPublicationMetadata {
        do {
            let package = try ReaderEPUBPackage(file: file)
            // Validate each spine reference, then parse the first linear chapter with the shared reader.
            // Later chapters and optional resources can be read on demand.
            for item in package.spine {
                try Task.checkCancellation()
                guard package.contentResource(for: item) != nil else { throw ReaderEPUBError.invalidPackage }
            }
            _ = try package.chapter(at: package.spine.firstIndex(where: \.isLinear) ?? 0)
            let cover = await coverPreview(in: package)
            try Task.checkCancellation()
            return ReaderPublicationMetadata(title: package.title, author: package.authors.joined(separator: ", "),
                                             language: package.language, coverPreview: cover)
        } catch ReaderEPUBError.invalidArchive, ReaderEPUBError.invalidPackage {
            throw ReaderFailure.invalidFormat
        } catch ReaderEPUBError.protectedBook {
            throw ReaderFailure.protectedBook
        } catch ReaderEPUBError.resourceLimit {
            throw ReaderFailure.publicationResourceLimit
        }
    }

    @concurrent
    static func coverPreview(in package: ReaderEPUBPackage) async -> Data? {
        readCoverPreview(in: package)
    }

    // Folder thumbnails must finish reading resources inside the coordinated file access.
    static func readCoverPreview(in package: ReaderEPUBPackage) -> Data? {
        for reference in package.coverReferences {
            guard !Task.isCancelled else { return nil }
            if let cover = preview(reference, in: package) { return cover }
        }
        return nil
    }

    private static func preview(_ reference: ReaderEPUBReference, in package: ReaderEPUBPackage) -> Data? {
        if package.isSVGImage(reference) {
            return ReaderEPUBSVGImages(publication: package).preview(reference,
                fitting: ReaderPublicationMetadata.maximumCoverSize, background: CGColor(gray: 1, alpha: 1))
                .flatMap(ReaderPublicationMetadata.encodeCoverPreview)
        }
        if let document = package.resources.values.first(where: {
            $0.reference?.path == reference.path && ["application/xhtml+xml", "text/html"].contains($0.mediaType)
        }) {
            return try? documentPreview(reference, mediaType: document.mediaType, in: package)
        }
        return (try? package.data(for: reference, limit: 8 * 1024 * 1024))
            .flatMap(ReaderPublicationMetadata.makeCoverPreview)
    }

    private static func documentPreview(_ reference: ReaderEPUBReference, mediaType: String,
                                        in package: ReaderEPUBPackage) throws -> Data? {
        guard let data = try package.data(for: reference, limit: 4 * 1024 * 1024) else { return nil }
        let root = try ReaderEPUBMarkup.readChapter(data, mediaType: mediaType)
        guard root.name == "html" else { return nil }
        var builder = ReaderEPUBChapterBuilder(reference: reference)
        try builder.read(root, publicationLanguage: package.language, fixedMarkup: true, stylesheetPublication: package)
        let item = package.spine.first { $0.resource.reference?.path == reference.path }
        var chapter = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil, fixedMarkup: true,
                                     fixedPageSize: item.flatMap { package.fixedViewportFallback(for: $0) })
        if let fragment = reference.fragment, chapter.element(withFragment: fragment) == nil { return nil }

        let viewport = ReaderPublicationMetadata.maximumCoverSize
        if ReaderEPUBFixedPage.dimensions(chapter, viewport: viewport) == nil {
            // A legacy wrapper often supplies its paper size through the illustration itself.
            chapter.fixedPageSize = chapter.elements.lazy.compactMap { element -> CGSize? in
                if element.namespace == ReaderEPUBMarkup.svgNamespace, element.name == "svg",
                   let box = ReaderEPUBFixedPage.viewBox(element), !box.isEmpty { return box.size }
                guard let image = element.image else { return nil }
                return try? ReaderEPUBLayout.imageSize(image, in: package)
            }.first
        }
        guard let size = ReaderEPUBFixedPage.dimensions(chapter, viewport: viewport),
              ReaderEPUBLayout.supportsFixedMarkup(chapter, in: package) else { return nil }
        let settings = ReaderEPUBLayout.Configuration(viewport: size, appearance: .init(fixedZoom: .actualSize))
        let layout = try ReaderEPUBLayout(package: package, chapter: chapter, configuration: settings)
        let thumbnail = ReaderPublicationMetadata.fittedCoverSize(size)
        guard let canvas = CGContext(data: nil, width: Int(thumbnail.width), height: Int(thumbnail.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(origin: .zero, size: thumbnail))
        canvas.translateBy(x: 0, y: thumbnail.height)
        canvas.scaleBy(x: thumbnail.width / size.width, y: -thumbnail.height / size.height)
        layout.draw(page: 0, in: canvas, fillsPaper: false)
        guard !Task.isCancelled, let image = canvas.makeImage() else { return nil }
        return ReaderPublicationMetadata.encodeCoverPreview(image)
    }
}
