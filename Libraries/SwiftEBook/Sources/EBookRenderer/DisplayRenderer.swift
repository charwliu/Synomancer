import CoreGraphics
@_spi(Reader) import SwiftEBook

@_spi(Reader) public struct EBookRenderSheet {
    public let page: EBookNativePage
    public let origin: CGPoint
    public let clip: CGRect?

    public init(page: EBookNativePage, origin: CGPoint = .zero, clip: CGRect? = nil) {
        self.page = page
        self.origin = origin
        self.clip = clip
    }

    fileprivate var isValid: Bool {
        guard page.isValid, origin.x.isFinite, origin.y.isFinite else { return false }
        guard let clip else { return true }
        return !clip.isEmpty && !clip.isInfinite &&
            [clip.minX, clip.minY, clip.maxX, clip.maxY].allSatisfy { $0.isFinite }
    }
}

/// Synchronous counterpart of the async coordinator for borrowed view contexts.
@_spi(Reader) public struct EBookDisplayRenderer: Sendable {
    private let system: any EBookNativeDrawing

    public init(system: any EBookNativeDrawing) { self.system = system }

    @discardableResult
    public func draw(_ sheet: EBookRenderSheet, in context: CGContext) -> Bool {
        guard sheet.isValid else { return false }
        paint(sheet, in: context)
        return true
    }

    @discardableResult
    public func draw(_ sheets: [EBookRenderSheet], in context: CGContext) -> Bool {
        guard !sheets.isEmpty, sheets.allSatisfy(\.isValid) else { return false }
        for sheet in sheets { paint(sheet, in: context) }
        return true
    }

    private func paint(_ sheet: EBookRenderSheet, in context: CGContext) {
        let matrix = context.textMatrix
        context.saveGState()
        context.translateBy(x: sheet.origin.x, y: sheet.origin.y)
        if let clip = sheet.clip { context.clip(to: clip) }
        system.draw(sheet.page, in: context)
        context.restoreGState()
        context.textMatrix = matrix
    }
}
