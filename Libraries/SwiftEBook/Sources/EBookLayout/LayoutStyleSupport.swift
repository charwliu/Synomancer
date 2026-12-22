import EBookStyles
import Foundation

extension EBookCSS {
    func backgrounds(for element: EBookChapter.Element) -> EBookCSSBackground {
        backgrounds(for: element) { style, resolve in
            EBookCSSBackground(style: style, resolve: resolve)
        }
    }
}

public protocol LayoutStyleSupport: ChapterStyleSupport {}

private let layoutProperties = EBookFlexLayout.properties.union(EBookGridLayout.properties)
    .union(EBookBoxBorder.properties).union(EBookBoxCorners.properties)

public extension LayoutStyleSupport {
    static var additionalProperties: Set<String> { layoutProperties }

    static func viewport(_ chapter: EBookChapter, embeddedSVG: Bool) -> CGSize? {
        EBookFixedPage.dimensions(chapter, viewport: .init(width: 1024, height: 768), embeddedSVG: embeddedSVG)
    }

    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)? {
        guard let book = publication as? any LayoutPublication else { return nil }
        return EBookSVGResources(publication: book).supportsObjectImage
    }

    static func supportsPathSize(_ value: String) -> Bool { EBookFixedPage.supportsPathDataSize(value) }
    static func supportsPath(_ value: String) -> Bool { EBookFixedPage.path(value) != nil }
    static func supportsPaintOrder(_ value: String) -> Bool { EBookFixedPage.Vector.PaintOperation.order(value) != nil }
    static func supportsPointerEvents(_ value: String) -> Bool { EBookFixedPage.SVGPointerEvents(rawValue: value) != nil }
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool {
        if property == "object-fit" { return EBookFixedPage.ObjectFit(rawValue: value.lowercased()) != nil }
        return EBookMaskImage.Position.parse(value, forBasicShape: true) != nil
    }
    static func supportsShadow(_ value: String) -> Bool { EBookBoxShadow.supports(value) }
    static func supportsBackground(_ property: String, _ value: String) -> Bool { EBookCSSBackground.supports(property, value) }
    static func supportsSampling(_ value: String) -> Bool { EBookImageSampling.accepts(value) }
    static func clipValue(_ value: String) -> String? { EBookSVGClips.declarationValue(value) }
    static func isFlexProperty(_ property: String) -> Bool { EBookFlexLayout.properties.contains(property) }
    static func isShorthand(_ property: String) -> Bool {
        EBookBoxBorder.isShorthand(property) || EBookFlexLayout.shorthands.contains(property)
            || EBookGridLayout.shorthands.contains(property)
    }

    static func expand(_ property: String, value: String, pending: Bool) -> [String: String] {
        if EBookFlexLayout.shorthands.contains(property) {
            return EBookFlexLayout.abbreviation(property, value: value, pending: pending)
        }
        if EBookGridLayout.shorthands.contains(property) {
            return EBookGridLayout.abbreviation(property, value: value, pending: pending)
        }
        switch property {
        case "inset", "margin":
            let sides = EBookBoxBorder.Side.allCases.map { property == "margin" ? "margin-\($0.rawValue)" : $0.rawValue }
            if pending { return Dictionary(uniqueKeysWithValues: sides.map { ($0, value) }) }
            let insets = EBookCSS.words(in: value[...]).map { $0.lowercased() }
            if insets.count == 1, ["inherit", "initial", "unset", "revert", "revert-layer"].contains(insets[0]) {
                return Dictionary(uniqueKeysWithValues: sides.map { ($0, insets[0]) })
            }
            guard (1...4).contains(insets.count),
                  insets.allSatisfy({ $0 == "auto" || EBookCSSMeasurement($0, allowsViewportUnits: true) != nil }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: zip(sides, EBookBoxCorners.expand(insets)))
        case "mask":
            return EBookSVGMasks.shorthand(value)
                ?? ["mask-image": value, "mask-mode": "match-source", "mask-composite": "add", "mask-position": "0% 0%",
                    "mask-size": "auto", "mask-repeat": "repeat", "mask-origin": "border-box", "mask-clip": "border-box"]
        case "marker":
            return Dictionary(uniqueKeysWithValues: EBookSVGMarkers.properties.map { ($0, value) })
        case "border-radius":
            return EBookBoxCorners.declarations(value)
        case "background":
            return EBookCSSBackground.declarations(value)
        default:
            return EBookBoxBorder.expand(property, value: value) ?? [property: value]
        }
    }
}
