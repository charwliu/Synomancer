import CoreGraphics
import Foundation
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

/// Do not retain the HarfBuzz face (or its font collection) for a Quartz cache entry.
private final class FontCache: @unchecked Sendable {
    static let shared = FontCache()
    private let lock = NSLock()
    private let fonts = NSMapTable<HBFontFile, CGFont>.weakToStrongObjects()

    func resolve(_ file: HBFontFile) -> CGFont? {
        lock.withLock {
            if let existing = fonts.object(forKey: file) { return existing }
            guard let provider = CGDataProvider(data: file.data as CFData),
                  let font = CGFont(provider) else { return nil }
            fonts.setObject(font, forKey: file)
            return font
        }
    }
}

extension HBFonts {
    private func installedFont(_ id: FontID) -> CGFont? {
        guard let name = installedPostScriptName(id), let font = CGFont(name as CFString),
              font.postScriptName as String? == name else { return nil }
        return font
    }

    @_spi(PDFText) public func graphicsFont(_ id: FontID) -> CGFont? {
        fontFile(id).flatMap(FontCache.shared.resolve) ?? installedFont(id)
    }

    @_spi(QuartzText) public func drawingFont(_ id: FontID) -> CGFont? {
        drawingFontFile(id).flatMap(FontCache.shared.resolve) ?? installedFont(id)
    }

    @_spi(PDFText) public static var pdfRightToLeftMark: (font: CGFont, glyph: CGGlyph)? {
        guard let pair = pdfRightToLeftSource, let font = FontCache.shared.resolve(pair.font) else { return nil }
        return (font, pair.glyph)
    }
}
