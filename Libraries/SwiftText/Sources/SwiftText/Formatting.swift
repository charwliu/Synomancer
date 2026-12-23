import Foundation

/// Styles are additive. Inner language and link values replace enclosing values.
public struct TextStyleRun: Sendable {
    public let utf16: Range<Int>
    public let bold, italic, code: Bool
    public let language: String?
    public let link: URL?

    public init(utf16: Range<Int>, bold: Bool = false, italic: Bool = false, code: Bool = false,
                language: String? = nil, link: URL? = nil) {
        self.utf16 = utf16
        self.bold = bold
        self.italic = italic
        self.code = code
        self.language = language
        self.link = link
    }

    func range(in text: String) throws -> Range<String.Index> {
        guard utf16.lowerBound >= 0, utf16.upperBound <= text.utf16.count,
              let span = Range(NSRange(utf16), in: text),
              span.lowerBound.samePosition(in: text) != nil,
              span.upperBound.samePosition(in: text) != nil else { throw TextExtractionError.invalidRange }
        return span
    }
}

extension TextUnit {
    private func styledSource(languageOnly: Bool = false) throws -> AttributedString {
        var output = AttributedString(text)
        output.languageIdentifier = language
        for run in styles {
            if languageOnly && run.language == nil { continue }
            let range = try run.range(in: text)
            guard let start = AttributedString.Index(range.lowerBound, within: output),
                  let end = AttributedString.Index(range.upperBound, within: output)
            else { throw TextExtractionError.invalidRange }
            let part = start..<end
            if let tag = run.language { output[part].languageIdentifier = tag }
            if languageOnly { continue }
            if let url = run.link, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                output[part].link = url
            }
            var intent: InlinePresentationIntent = []
            if run.bold { intent.insert(.stronglyEmphasized) }
            if run.italic { intent.insert(.emphasized) }
            if run.code { intent.insert(.code) }
            if !intent.isEmpty {
                // A partially overlapping range can contain several different existing styles.
                for (existing, subrange) in output[part].runs[\.inlinePresentationIntent] {
                    output[subrange].inlinePresentationIntent = (existing ?? []).union(intent)
                }
            }
        }
        return output
    }

    func speechLanguages() throws -> [String.Index: String] {
        guard styles.contains(where: { $0.language != nil }) else { return [:] }
        let styled = try styledSource(languageOnly: true)
        var result: [String.Index: String] = [:]
        for run in styled.runs {
            guard let start = String.Index(run.range.lowerBound, within: text) else {
                throw TextExtractionError.invalidRange
            }
            result[start] = run.languageIdentifier ?? ""
        }
        return result
    }

    func styled(_ range: Range<String.Index>? = nil) throws -> AttributedString {
        let raw = try styledSource()
        var output = AttributedString()
        let selected = range.map { [(range: $0, separator: "")] } ?? spans
        for (span, separator) in selected where !span.isEmpty {
            guard let start = AttributedString.Index(span.lowerBound, within: raw),
                  let end = AttributedString.Index(span.upperBound, within: raw)
            else { throw TextExtractionError.invalidRange }
            if !output.characters.isEmpty { output.append(AttributedString(separator)) }
            output.append(AttributedString(raw[start..<end]))
        }
        return output
    }

    public var attributedContent: AttributedString {
        get throws { try styled() }
    }
}

extension DocumentText {
    public func attributedText(for anchor: TextAnchor) async throws -> AttributedString {
        let unit = try await checkedUnit(anchor)
        return try unit.styled(unit.validated(anchor))
    }
}
