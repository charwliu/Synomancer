import Foundation
@_spi(Parsing) import CSS

/// Conditional processing uses the same host preferences throughout one scene.
struct SVGConditions {
    private static let legacyFeatures: Set<Substring> = [
        "http://www.w3.org/TR/SVG11/feature#BasicStructure",
        "http://www.w3.org/TR/SVG11/feature#Structure",
        "http://www.w3.org/TR/SVG11/feature#ConditionalProcessing",
        "http://www.w3.org/TR/SVG11/feature#Shape"
    ]

    private let languages: [[Substring]]

    private let basicText: Bool

    init(languages: [String], basicText: Bool) {
        self.basicText = basicText
        self.languages = languages.compactMap {
            let identifier = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
            return CSSLanguage.subtags(identifier, asRange: false)
        }
    }

    func matches(_ element: Element) -> Bool {
        let attributes = element.attributes
        // The static SVG engine does not advertise extension namespaces.
        guard attributes["requiredExtensions"] == nil else { return false }
        if let value = attributes["requiredFeatures"] {
            let features = value.split(whereSeparator: \.isWhitespace)
            guard !features.isEmpty, features.allSatisfy({ feature in
                Self.legacyFeatures.contains(feature) ||
                    (basicText && feature == "http://www.w3.org/TR/SVG11/feature#BasicText")
            }) else { return false }
        }
        guard let value = attributes["systemLanguage"] else { return true }
        return value.split(separator: ",").contains { token in
            let identifier = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let tag = CSSLanguage.subtags(identifier, asRange: false) else { return false }
            return languages.contains { tag.starts(with: $0) }
        }
    }
}
