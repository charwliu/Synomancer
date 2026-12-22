import EBookStyles
import CoreGraphics
import Foundation

struct EBookBoxShadow {
    private struct Declaration {
        let offsetX: EBookCSSMeasurement
        let offsetY: EBookCSSMeasurement
        let blur: EBookCSSMeasurement?
        let spread: EBookCSSMeasurement?
        let color: CGColor?
        let inset: Bool

        init?(_ source: Substring) {
            var lengths: [String] = []
            var color: CGColor?
            var hasColor = false
            var inset = false
            var finishedLengths = false
            for word in EBookCSS.words(in: source) {
                let token = String(word).lowercased()
                if token == "inset", !inset {
                    inset = true
                } else if !hasColor, token == "currentcolor" || EBookCSSColor.resolve(token) != nil {
                    color = token == "currentcolor" ? nil : EBookCSSColor.resolve(token)
                    hasColor = true
                } else {
                    guard !finishedLengths, !token.contains("%"), lengths.count < 4 else { return nil }
                    lengths.append(token)
                    continue
                }
                finishedLengths = !lengths.isEmpty
            }
            guard lengths.count >= 2,
                  let x = EBookCSSMeasurement(lengths[0], allowsViewportUnits: true),
                  let y = EBookCSSMeasurement(lengths[1], allowsViewportUnits: true) else { return nil }
            let blur = lengths.count > 2
                ? EBookCSSMeasurement(lengths[2], nonnegative: true, allowsViewportUnits: true) : nil
            let spread = lengths.count > 3
                ? EBookCSSMeasurement(lengths[3], allowsViewportUnits: true) : nil
            guard lengths.count <= 2 || blur != nil, lengths.count <= 3 || spread != nil else { return nil }
            self.offsetX = x
            self.offsetY = y
            self.blur = blur
            self.spread = spread
            self.color = color
            self.inset = inset
        }
    }

    private static func declarations(_ source: String) -> [Declaration]? {
        guard source.utf8.count <= 16_384 else { return nil }
        if ["none", "initial", "inherit", "unset", "revert", "revert-layer"].contains(source.lowercased()) { return [] }
        let values = EBookCSS.components(source[...], separatedBy: ",")
        guard (1...32).contains(values.count) else { return nil }
        let valid = values.compactMap(Declaration.init)
        return valid.count == values.count ? valid : nil
    }

    static func supports(_ value: String) -> Bool { declarations(value) != nil }

    let inset: Bool
    let bounds: CGRect
    private let shape: CGPath
    private let clip: CGPath
    private let color: CGColor
    private let deviation: CGFloat

    static func resolve(_ value: String?, border: CGRect, insets: EBookBoxInsets, corners: EBookBoxCorners,
                        em: CGFloat, viewport: CGSize, currentColor: CGColor?) -> [Self] {
        guard let value, !border.isEmpty, let declarations = declarations(value) else { return [] }
        let padding = corners.insetGeometry(insets, in: border)
        let defaultColor = currentColor ?? CGColor(gray: 0, alpha: 1)
        func resolve(_ length: EBookCSSMeasurement?) -> CGFloat {
            let value = length?.resolve(relative: 0, em: em, viewport: viewport) ?? 0
            return min(32_768, max(-32_768, value))
        }
        return declarations.reversed().compactMap { declaration in
            let color = declaration.color ?? defaultColor
            guard color.alpha > 0 else { return nil }
            let offset = CGSize(width: resolve(declaration.offsetX), height: resolve(declaration.offsetY))
            let spread = resolve(declaration.spread)
            let sigma = resolve(declaration.blur) / 2
            let halo = ceil(4 * sigma)
            let shape: CGPath
            let clip: CGPath
            if declaration.inset {
                guard !padding.rect.isEmpty else { return nil }
                let hole = padding.corners.spreadPath(by: -spread, in: padding.rect, offset: offset)
                let source = CGPath(rect: padding.rect.insetBy(dx: -halo, dy: -halo), transform: nil)
                shape = source.subtracting(hole)
                clip = padding.corners.path(in: padding.rect)
            } else {
                shape = corners.spreadPath(by: spread, in: border, offset: offset)
                guard !shape.isEmpty else { return nil }
                let extent = shape.boundingBoxOfPath.insetBy(dx: -halo, dy: -halo)
                clip = CGPath(rect: extent, transform: nil).subtracting(corners.path(in: border))
            }
            guard !shape.isEmpty, !clip.isEmpty else { return nil }
            return Self(inset: declaration.inset, bounds: clip.boundingBoxOfPath, shape: shape, clip: clip, color: color, deviation: sigma)
        }
    }

    func draw(in context: CGContext, limit: Int?) {
        let visible = bounds.intersection(context.boundingBoxOfClipPath)
        guard !visible.isEmpty, !visible.isInfinite else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(clip)
        context.clip()
        if deviation == 0 {
            context.setFillColor(color)
            context.addPath(shape)
            context.fillPath()
        } else {
            let halo = ceil(4 * deviation)
            let region = visible.insetBy(dx: -halo, dy: -halo)
            EBookSVGFilters.drawBlurredShape(shape, color: color, deviation: deviation,
                                                 in: context, region: region, limit: limit)
        }
    }
}
