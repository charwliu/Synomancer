import Foundation

extension MOBI6Publication: ReaderReflowPublication {
    init(file: KindleFile) throws {
        self = try readKindle { try Self(file: file.source, support: ReaderChapterStyles.self) }
    }

    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        try readKindle { try resourceData(for: reference, limit: limit) }
    }

    func navigation() throws -> EPUBPackage.Navigation {
        try readKindle { try parsedNavigation() }
    }

    func chapter(at index: Int) throws -> EBookChapter {
        var chapter = try readKindle { try parsedChapter(at: index) }
        if chapter.isFixedPage, EBookFixedPage.dimensions(chapter, viewport: CGSize(width: 1024, height: 768)) == nil,
           let reference = Self.singlePageImage(in: chapter)?.image {
            chapter.fixedPageSize = try? EBookLayout.imageSize(reference, in: self)
        }
        return chapter
    }

    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: EBookSpread] {
        kindleFixedSpreads(viewport: viewport, columns: columns)
    }

    private static func singlePageImage(in chapter: EBookChapter) -> EBookChapter.Element? {
        guard chapter.text.length == 0, chapter.formulas.isEmpty,
              !chapter.elements.contains(where: { $0.name == "svg" || $0.name == "table" }) else { return nil }
        let images = chapter.elements.filter { $0.image != nil }
        guard images.count == 1, let image = images.first, image.name == "img" else { return nil }
        return image
    }

    static func unpositionedPageImage(in chapter: EBookChapter, css: EBookCSS) -> [Int]? {
        guard let image = singlePageImage(in: chapter) else { return nil }
        let geometry = ["position", "left", "right", "top", "bottom", "width", "height", "min-width", "max-width",
                        "min-height", "max-height", "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
                        "margin", "margin-left", "margin-right", "margin-top", "margin-bottom", "transform", "float", "overflow"]
        for node in chapter.elements where image.path.starts(with: node.path) {
            let style = css.declarations(for: node)
            guard style["display"] != "none", style["visibility"] != "hidden",
                  !geometry.contains(where: { key in
                      guard let value = style[key], !["auto", "none", "static", "visible"].contains(value) else { return false }
                      if key.hasPrefix("margin") || key.hasPrefix("padding") {
                          return !value.split(whereSeparator: \.isWhitespace)
                              .allSatisfy { EBookFixedPage.length(String($0), relative: 100) == 0 }
                      }
                      return true
                  }),
                  node.attributes["width"] == nil, node.attributes["height"] == nil else { return nil }
        }
        return image.path
    }
}
