@_spi(Values) import CSS
import Foundation

/// Keep the reader's existing scalar and viewport API while CSS owns the expression.
public struct EBookCSSMeasurement {
    public enum Dimension { case length, angle, number, percentage }
    private let expression: CSSNumeric

    public init?(_ source: String, dimension: Dimension = .length, nonnegative: Bool = false,
                 allowsViewportUnits: Bool = false) {
        let kind: CSSNumeric.Dimension = switch dimension {
        case .length: .length
        case .angle: .angle
        case .number: .number
        case .percentage: .percentage
        }
        guard let expression = CSSNumeric(source, dimension: kind, nonnegative: nonnegative,
                                          allowsViewportUnits: allowsViewportUnits, allowsFontMetrics: false)
        else { return nil }
        self.expression = expression
    }

    public static func numberOrPercentage(_ source: String, nonnegative: Bool = false) -> CGFloat? {
        CSSNumeric.numberOrPercentage(source, nonnegative: nonnegative).map { CGFloat($0) }
    }

    public func resolve(relative: CGFloat, em: CGFloat, rem: CGFloat = 16, viewport: CGSize? = nil) -> CGFloat {
        expression.resolve(relative: relative, em: em, rem: rem,
                           viewport: viewport.map { .init(width: $0.width, height: $0.height) })
    }
}
