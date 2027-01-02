import Foundation
import GraphicsCoreHB
import EBookStyles
import GraphicsCore

extension EBookMathLayout {
    private static func mathInk(_ color: RGBColor) -> SRGBA {
        (try? EBookPageArtwork.Builder.ink(color)) ?? (try! SRGBA(0, 0, 0, 0))
    }

    init(_ expression: EBookMathExpression, resolvedFont: EBookFont, color: RGBColor, display: Bool,
         tokenFont: TokenFont? = nil, embedded: [HBFonts] = [], usesBundledMathFonts: Bool = false) {
        self.init(expression, resolvedFont: resolvedFont, ink: Self.mathInk(color), display: display,
                  tokenFont: tokenFont, embedded: embedded, usesBundledMathFonts: usesBundledMathFonts)
    }

    /**
     * @brief 在指定基线原点与缩放倍率下将公式绘制到图形上下文中。
     *
     * @param context 目标 `BookCanvas` 绘制上下文（需使用 Y 轴向下的坐标系）。
     * @param baseline 公式基线左端点的绘制原点。
     * @param scale 整体缩放因子，默认为 `1`。
     */
    package func draw(in context: any BookCanvas, baseline: Point2D, scale: Double = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: baseline.x, y: baseline.y)
        context.scaleBy(x: scale, y: scale)
        let color = RGBColor(color)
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
    private func draw(_ item: Drawing, in context: any BookCanvas) {
        switch item {
        case let .shaped(line, baseline): EBookHBText.draw(line, at: baseline, in: context)
        case .rule(let rect):
            context.fill(rect)
        case let .stroke(points, thickness):
            guard let first = points.first else { return }
            context.beginPath()
            context.move(to: Point2D(x: first.x, y: first.y))
            for point in points.dropFirst() { context.addLine(to: Point2D(x: point.x, y: point.y)) }
            context.setLineWidth(thickness)
            context.roundJoins()
            context.strokePath()
        case let .group(items, offset):
            context.saveGState()
            context.translateBy(x: offset.x, y: offset.y)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        case let .transform(items, transform):
            let map = transform
            context.saveGState()
            context.concatenate(map)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        }
    }
}
