import AVFoundation
import Foundation
import NaturalLanguage

enum SpeechReadingVoice {
    struct Run {
        let text: String
        let voice: AVSpeechSynthesisVoice?
    }

    private static let chineseOrLatin = try! NSRegularExpression(pattern: #"(\p{Han}+)|\p{Latin}+"#)
    private static let kanaOrHangul = try! NSRegularExpression(pattern: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#)

    static func preferred(_ preferred: AVSpeechSynthesisVoice?, for resolved: AVSpeechSynthesisVoice?) -> AVSpeechSynthesisVoice? {
        guard let preferred else { return resolved }
        guard let resolved else { return preferred }
        let selected = Locale.Language(identifier: preferred.language)
        let requested = Locale.Language(identifier: resolved.language)
        return selected.languageCode == requested.languageCode && selected.script == requested.script ? preferred : resolved
    }

    static func runs(text: String, language: String?, available: [AVSpeechSynthesisVoice],
                     keepInlineSymbolsInContext: Bool = false) -> [Run] {
        func singleRun() -> [Run] {
            [.init(text: text, voice: resolve(text: text, language: language, available: available))]
        }

        let languageCode = language.flatMap { Locale.Language(identifier: $0).languageCode?.identifier }
        guard languageCode == nil || languageCode == "und" || languageCode == "zh" || languageCode == "en" else {
            return singleRun()
        }
        let source = text as NSString
        let bounds = NSRange(location: 0, length: source.length)
        guard kanaOrHangul.firstMatch(in: text, range: bounds) == nil else { return singleRun() }
        let matches = chineseOrLatin.matches(in: text, range: bounds)
        guard !matches.isEmpty else { return singleRun() }

        func isChinese(_ match: NSTextCheckingResult) -> Bool { match.range(at: 1).location != NSNotFound }
        guard matches.contains(where: isChinese) else {
            if languageCode == "zh" || languageCode != "en" && NLLanguageRecognizer.dominantLanguage(for: text) == .english {
                return [.init(text: text, voice: resolve("en-US", available: available))]
            }
            return singleRun()
        }

        let chinese = resolve(text: text, language: languageCode == "zh" ? language : nil, available: available)
        var readsAsChinese = matches.map(isChinese)
        if keepInlineSymbolsInContext {
            // Keep variables and initialisms with the surrounding Chinese words for Qwen.
            func keepSymbols(in group: Range<Int>) {
                guard matches[group].allSatisfy({ match in
                    let bytes = source.substring(with: match.range).utf8
                    return bytes.count == 1 || (bytes.count <= 3 && bytes.allSatisfy { (65...90).contains($0) })
                }) else { return }
                for index in group { readsAsChinese[index] = true }
            }
            var groupStart = matches.startIndex
            for index in matches.indices where isChinese(matches[index]) {
                keepSymbols(in: groupStart..<index)
                groupStart = index + 1
            }
            keepSymbols(in: groupStart..<matches.endIndex)
        }
        let english = resolve(languageCode == "en" ? language ?? "en-US" : "en-US", available: available)
        var runs: [Run] = []
        var start = 0
        var readsChinese = readsAsChinese[0]
        for index in matches.indices.dropFirst() {
            let nextReadsChinese = readsAsChinese[index]
            guard nextReadsChinese != readsChinese else { continue }
            // Keep punctuation, numbers and whitespace in their original order.
            let end = matches[index].range.location
            runs.append(.init(text: source.substring(with: NSRange(location: start, length: end - start)),
                              voice: readsChinese ? chinese : english))
            start = end
            readsChinese = nextReadsChinese
        }
        runs.append(.init(text: source.substring(from: start), voice: readsChinese ? chinese : english))
        return runs
    }

    static func resolve(text: String, language: String?, available: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
        if let language, let voice = resolve(language, available: available) { return voice }
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return nil }

        // Inline language metadata wins. For untagged Han text, keep Japanese and Korean
        // when the passage also contains kana or hangul.
        if kanaOrHangul.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
           let detected = NLLanguageRecognizer.dominantLanguage(for: text), detected == .japanese || detected == .korean {
            return resolve(detected.rawValue, available: available)
        }

        // Latin abbreviations in Chinese PDFs and notes can dominate unconstrained recognition.
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese]
        recognizer.processString(text)
        let traditional = recognizer.dominantLanguage == .traditionalChinese
        let preferred: NLLanguage = traditional ? .traditionalChinese : .simplifiedChinese
        let alternative: NLLanguage = traditional ? .simplifiedChinese : .traditionalChinese
        return resolve(preferred.rawValue, available: available) ?? resolve(alternative.rawValue, available: available)
    }

    static func resolve(_ identifier: String, available: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
        let requested = Locale.Language(identifier: identifier)
        func matches(_ voice: AVSpeechSynthesisVoice) -> Bool {
            let language = Locale.Language(identifier: voice.language)
            return requested.languageCode == language.languageCode && requested.script == language.script
        }

        if let voice = AVSpeechSynthesisVoice(language: identifier), matches(voice) { return voice }

        // The synthesizer can resolve a script-only tag to a voice in a different script.
        let preferred = Locale.Language.Components(identifier: requested.maximalIdentifier)
        if let code = preferred.languageCode, let region = preferred.region,
           let voice = AVSpeechSynthesisVoice(language: "\(code.identifier)-\(region.identifier)"), matches(voice) {
            return voice
        }
        return available.first(where: matches)
    }
}
