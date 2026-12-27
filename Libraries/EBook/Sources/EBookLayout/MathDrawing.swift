import Foundation
import GraphicsCoreHB
import CoreGraphics
import EBookStyles
import GraphicsCore
import GraphicsCoreCG

extension EBookMathLayout {
    public init(_ expression: EBookMathExpression, family: String, size: CGFloat, color: CGColor, display: Bool,
                bold: Bool = false, italic: Bool = false, fontFiles: [URL] = [], tokenFont: TokenFont? = nil) {
        self.init(expression, family: family, size: size, ink: Self.mathInk(color), display: display, bold: bold,
                  italic: italic, fontFiles: fontFiles, tokenFont: tokenFont)
    }

    private static func mathInk(_ color: CGColor) -> SRGBA {
        (try? EBookPageArtwork.Builder.ink(color)) ?? (try! SRGBA(0, 0, 0, 0))
    }

    init(_ expression: EBookMathExpression, resolvedFont: EBookFont, color: CGColor, display: Bool,
         tokenFont: TokenFont? = nil, embedded: [HBFonts] = []) {
        self.init(expression, resolvedFont: resolvedFont, ink: Self.mathInk(color), display: display,
                  tokenFont: tokenFont, embedded: embedded)
    }

    /**
     * @brief 在指定基线原点与缩放倍率下将公式绘制到图形上下文中。
     *
     * @param context 目标 Core Graphics 绘制上下文（需使用 Y 轴向下的坐标系）。
     * @param baseline 公式基线左端点的绘制原点。
     * @param scale 整体缩放因子，默认为 `1`。
     */
    public func draw(in context: CGContext, baseline: CGPoint, scale: CGFloat = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: baseline.x, y: baseline.y)
        context.scaleBy(x: scale, y: scale)
        guard let color = try? GraphicsCG.color(color) else { return }
        context.setFillColor(color)
        context.setStrokeColor(color)
        for item in drawing { draw(item, in: context) }
    }

    /**
     * @brief 递归执行单条内部绘制图元。
     *
     * @param item 待绘制的图元。
     * @param context 当前图形上下文。
     */
    private func draw(_ item: Drawing, in context: CGContext) {
        switch item {
        case let .shaped(line, baseline): EBookHBText.draw(line, at: CGPoint(x: baseline.x, y: baseline.y), in: context)
        case .rule(let rect):
            if let box = try? GraphicsCG.rect(rect) { context.fill(box) }
        case let .stroke(points, thickness):
            guard let first = points.first else { return }
            context.beginPath()
            context.move(to: CGPoint(x: first.x, y: first.y))
            for point in points.dropFirst() { context.addLine(to: CGPoint(x: point.x, y: point.y)) }
            context.setLineWidth(thickness)
            context.setLineJoin(.round)
            context.strokePath()
        case let .group(items, offset):
            context.saveGState()
            context.translateBy(x: offset.x, y: offset.y)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        case let .transform(items, transform):
            guard let map = try? GraphicsCG.transform(transform) else { return }
            context.saveGState()
            context.concatenate(map)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        }
    }
}
