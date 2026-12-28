import Foundation

public enum HBHyphenation: Sendable {
    case disabled
    /// Honor discretionary soft hyphens only.
    case manual
    /// Use each word's font language, falling back to the supplied language.
    case automatic(language: String)

    public static func available(for language: String) -> Bool {
        !language.isEmpty && CFStringIsHyphenationAvailableForLocale(Locale(identifier: language) as CFLocale)
    }

    /// UTF-16 insertion offsets. Do not modify the paragraph passed to ICU or the source map.
    func opportunities(_ text: String, start: Int, styles: StyledInput) throws -> [Int: String] {
        if case .disabled = self { return [:] }
        if case .manual = self, !text.contains("\u{ad}") { return [:] }
        let string = text as CFString
        var result: [Int: String] = [:]
        var locales: [String: CFLocale] = [:]
        var unavailable = Set<String>()
        var offset = 0, wordStart = 0
        func finishWord() throws {
            guard case .automatic(let language) = self, offset - wordStart >= 4 else { return }
            let tag = styles.starting(at: start + wordStart).first?.style.font.language ?? language
            if unavailable.contains(tag) { return }
            let locale: CFLocale
            if let cached = locales[tag] {
                locale = cached
            } else {
                locale = Locale(identifier: tag) as CFLocale
                guard !tag.isEmpty, CFStringIsHyphenationAvailableForLocale(locale) else {
                    unavailable.insert(tag)
                    return
                }
                locales[tag] = locale
            }
            let word = CFRange(location: wordStart, length: offset - wordStart)
            var cursor = offset
            while cursor > wordStart + 2 {
                try Task.checkCancellation()
                var scalar: UInt32 = 0
                let split = CFStringGetHyphenationLocationBeforeIndex(string, cursor, word, 0, locale, &scalar)
                guard split >= wordStart + 2, split < cursor else { break }
                if offset - split >= 2 {
                    result[split] = scalar == 0 ? "-" : Unicode.Scalar(scalar).map(String.init) ?? "-"
                }
                cursor = split
            }
        }
        for character in text {
            let next = offset + character.utf16.count
            if !character.isLetter {
                try finishWord()
                if character == "\u{ad}" { result[next] = "-" }
                wordStart = next
            }
            offset = next
        }
        try finishWord()
        return result
    }
}
