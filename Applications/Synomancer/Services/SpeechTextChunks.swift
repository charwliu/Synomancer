import Foundation

/// Builds speech requests from complete paragraphs within the UTF-8 budget.
public enum SpeechTextChunks {
    static let maximumBytes = 8192
    private static let paragraphBreak = try! NSRegularExpression(pattern: #"\n(?:\h*\n)+|\u2029"#)

    public static func split(_ markdown: String) -> [String] {
        let text = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let source = text as NSString
        let breaks = paragraphBreak.matches(in: text, range: NSRange(location: 0, length: source.length))
        var start = 0
        var requests: [String] = []
        for boundary in breaks {
            let paragraph = source.substring(with: NSRange(start..<boundary.range.location))
            requests.append(contentsOf: passages(markdownText(paragraph)))
            start = NSMaxRange(boundary.range)
        }
        requests.append(contentsOf: passages(markdownText(source.substring(from: start))))
        return requests
    }

    private static func markdownText(_ markdown: String) -> String {
        var text = markdown.replacingOccurrences(of: "(?m)^\\s*```[^\\n]*$", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?m)^\\s{0,3}(?:#{1,6}\\s+|>\\s*|[-+*]\\s+)", with: "", options: .regularExpression)
        for marker in ["**", "__", "`"] { text = text.replacingOccurrences(of: marker, with: "") }
        return text
    }

    /// The input is a single document paragraph or already extracted text.
    static func passages(_ text: String) -> [String] {
        let text = text.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        guard text.utf8.count > maximumBytes else { return [text] }

        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var requests: [String] = []
        while start < scalars.endIndex {
            var end = start
            var bytes = 0
            var sentenceEnd: String.Index?
            var wordEnd: String.Index?
            while end < scalars.endIndex {
                let scalar = scalars[end]
                guard bytes + scalar.utf8.count <= maximumBytes else { break }
                bytes += scalar.utf8.count
                scalars.formIndex(after: &end)
                if bytes >= maximumBytes / 2 {
                    if ".!?。！？；;\n".unicodeScalars.contains(scalar) { sentenceEnd = end }
                    else if scalar.properties.isWhitespace { wordEnd = end }
                }
            }
            let boundary = end == scalars.endIndex ? end : (sentenceEnd ?? wordEnd ?? end)
            let request = String(scalars[start..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !request.isEmpty { requests.append(request) }
            start = boundary
        }
        return requests
    }
}
