import AVFoundation
import Foundation
import NaturalLanguage

enum SpeechReadingVoice {
    struct Run {
        let text: String
        let voice: AVSpeechSynthesisVoice?
    }

    private static let identifierPattern = #"(?<![\p{Latin}0-9])(?=[A-Za-z0-9]*[0-9])(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]+(?![\p{Latin}0-9])"#
    private static let identifier = try! NSRegularExpression(pattern: identifierPattern)
    private static let identifierParts = try! NSRegularExpression(pattern: #"[A-Za-z]+|[0-9]+"#)
    private static let standaloneLetter = try! NSRegularExpression(pattern: #"(?<![\p{Latin}\p{N}])[A-Za-z](?![\p{Latin}\p{N}])"#)
    private static let englishPhrase = try! NSRegularExpression(pattern: #"\p{Latin}+(?:[ \t]+\p{Latin}+)+"#)
    private static let bulletPrefix = try! NSRegularExpression(pattern: #"(?m)^\h*[•‣◦▪▫●○∙]\h*"#)
    private static let ellipsis = try! NSRegularExpression(pattern: #"\h*(?:[.．](?:\h*[.．]){2,}|[…⋯]+)\h*"#)
    private static let hanLatinSpacing = try! NSRegularExpression(
        pattern: #"(?<=\p{Han})\h+(?=\p{Latin})|(?<=\p{Latin})\h+(?=\p{Han})"#)
    private static let fractionQuantityPattern = #"([0-9]+)\h*[/⁄／]\h*([0-9]+)\h*(英寸|英尺|毫米|厘米|公分|分米|千米|公里|公尺|米|千克|公斤|毫克|克|毫升|公升|升|毫秒|分钟|小時|小时|秒)"#
    private static let fractionQuantity = try! NSRegularExpression(pattern: fractionQuantityPattern)
    private static let fractionSum = {
        let added = #"[+＋]\h*\#(fractionQuantityPattern)"#
        return try! NSRegularExpression(pattern: #"(?<![\p{Latin}\p{N}/⁄／.−-])(?:\#(added)(?:\h*\#(added))*|\#(fractionQuantityPattern)(?:\h*\#(added))+)"#)
    }()
    private static let letterNames = [
        "ay", "bee", "see", "dee", "ee", "eff", "gee", "aitch", "eye", "jay", "kay", "ell", "em",
        "en", "oh", "pee", "cue", "ar", "ess", "tee", "you", "vee", "double you", "ex", "why", "zee"
    ]
    private static let mandarinLetterNames = [
        "诶", "比", "西", "迪", "伊", "艾弗", "吉", "艾尺", "艾", "杰", "凯", "艾勒", "艾姆",
        "恩", "欧", "皮", "丘", "阿尔", "艾斯", "提", "优", "维", "达不溜", "艾克斯", "歪", "贼德"
    ]
    private static let mandarinDigits = Array("零一二三四五六七八九")
    private static let kanaOrHangul = try! NSRegularExpression(pattern: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#)

    static func preferred(_ preferred: AVSpeechSynthesisVoice?, for resolved: AVSpeechSynthesisVoice?) -> AVSpeechSynthesisVoice? {
        guard let preferred else { return resolved }
        guard let resolved else { return preferred }
        let selected = Locale.Language(identifier: preferred.language)
        let requested = Locale.Language(identifier: resolved.language)
        return selected.languageCode == requested.languageCode && selected.script == requested.script ? preferred : resolved
    }

    static func runs(text: String, language: String?, available: [AVSpeechSynthesisVoice]) -> [Run] {
        let code = language.flatMap { Locale.Language(identifier: $0).languageCode?.identifier }
        let voice: AVSpeechSynthesisVoice?
        if let context = chineseContextLanguage(for: text, preferredLanguage: language) {
            voice = resolve(context, available: available)
        } else if code == nil || code == "und" {
            let containsHan = text.unicodeScalars.contains { $0.properties.isIdeographic }
            let looksEnglish = NLLanguageRecognizer.dominantLanguage(for: text) == .english
                || identifier.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            voice = !containsHan && looksEnglish
                ? resolve("en-US", available: available) : resolve(text: text, language: language, available: available)
        } else {
            voice = resolve(text: text, language: language, available: available)
        }
        return [.init(text: text, voice: voice)]
    }

    static func chineseContextLanguage(for text: String, preferredLanguage: String?) -> String? {
        let code = preferredLanguage.flatMap { Locale.Language(identifier: $0).languageCode?.identifier }
        guard code == nil || code == "und" || code == "zh" || code == "en",
              text.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              kanaOrHangul.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil else { return nil }
        return code == "zh" ? preferredLanguage : detectedChineseLanguage(for: text)
    }

    /// Normalize synthesis input while keeping cursor positions and highlights on the original text.
    static func spokenText(_ run: Run, usesQwen: Bool) -> String {
        let code = run.voice.flatMap { Locale.Language(identifier: $0.language).languageCode?.identifier }
        let cleaned = replacing(bulletPrefix, in: readableText(run.text)) { _, _ in "" }
        let paused = ellipsisPauses(in: cleaned, chinese: code == "zh")
        let text = code == "zh" ? chineseFractionSums(in: paused) : paused
        guard code == "en" || (code == "zh" && usesQwen) else { return text }
        let mandarin = code == "zh"
        let input = mandarin ? replacing(hanLatinSpacing, in: text) { _, _ in "" } : englishLetterNames(in: text, run: run)
        return replacing(identifier, in: input) { token, _ in
            let source = token as NSString
            let parts = identifierParts.matches(in: token, range: NSRange(location: 0, length: source.length))
                .map { source.substring(with: $0.range) }
            if mandarin, parts.count == 2, parts[0].count == 1, parts[0].first?.isLetter == true {
                return parts.joined(separator: " ")
            }
            func isSpelled(_ part: String) -> Bool {
                part.utf8.allSatisfy { (65...90).contains($0) }
                    || (part.utf8.count == 1 && part.utf8.allSatisfy { (97...122).contains($0) })
            }
            guard parts.contains(where: isSpelled) else { return token }
            if mandarin, let prefix = parts.first, prefix.first?.isNumber == true {
                let digits = String(prefix.utf8.map { mandarinDigits[Int($0 - 48)] })
                return digits + " " + token.dropFirst(prefix.count)
            }
            let separator = mandarin ? "" : " "
            return parts.map { part in
                if isSpelled(part) {
                    return part.utf8.map { letterName($0, in: run, mandarin: mandarin) }.joined(separator: separator)
                }
                if mandarin, part.utf8.allSatisfy({ (48...57).contains($0) }) {
                    return String(part.utf8.map { mandarinDigits[Int($0 - 48)] })
                }
                return part
            }.joined(separator: separator)
        }
    }

    private static func ellipsisPauses(in text: String, chinese: Bool) -> String {
        if text.allSatisfy({ $0.isWhitespace || ".．…⋯".contains($0) }) { return "" }
        let existingPauses = "，。；、：！？,.!?;:"
        return replacing(ellipsis, in: text) { match, range in
            guard let span = Range(range, in: text) else { return match }
            // The utterance boundary or neighboring punctuation already supplies a pause.
            guard let before = text[..<span.lowerBound].last,
                  let after = text[span.upperBound...].first,
                  !before.isWhitespace, !after.isWhitespace,
                  !existingPauses.contains(before), !existingPauses.contains(after),
                  !"“‘「『《〈（(".contains(before), !"”’」』》〉）)".contains(after) else { return "" }
            if before.isNumber, after.isNumber, match == "..." { return match }
            return chinese ? "，" : ", "
        }
    }

    private static func chineseFractionSums(in text: String) -> String {
        guard text.contains("+") || text.contains("＋") else { return text }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh-CN")
        formatter.numberStyle = .spellOut
        return replacing(fractionSum, in: text) { expression, _ in
            let source = expression as NSString
            let matches = fractionQuantity.matches(in: expression, range: NSRange(expression.startIndex..., in: expression))
            var terms: [String] = []
            for match in matches {
                guard let numerator = Int64(source.substring(with: match.range(at: 1))),
                      let denominator = Int64(source.substring(with: match.range(at: 2))), denominator > 0,
                      let top = formatter.string(from: NSNumber(value: numerator)),
                      let bottom = formatter.string(from: NSNumber(value: denominator)) else { return expression }
                terms.append(bottom + "分之" + top + source.substring(with: match.range(at: 3)))
            }
            // A leading plus carries through from the preceding item, even when pagination splits the sum.
            let prefix = expression.hasPrefix("+") || expression.hasPrefix("＋") ? "加" : ""
            return (prefix + terms.joined(separator: "，加")).replacingOccurrences(of: "〇", with: "零")
        }
    }

    private static func readableText(_ text: String) -> String {
        var result = ""
        var needsSeparator = false
        for character in text {
            // Keycap emoji still represent a digit or punctuation mark.
            let value = character.unicodeScalars.last?.value == 0x20E3
                ? character.unicodeScalars.first.map(Character.init) ?? character : character
            if value.isLetter || value.isNumber || value.isPunctuation || value.isWhitespace
                || value.isMathSymbol || value.isCurrencySymbol || "°℃℉".contains(value) {
                if needsSeparator, value.isLetter || value.isNumber { result.append(" ") }
                result.append(value)
                needsSeparator = false
            } else if let last = result.last, last.isLetter || last.isNumber {
                // A removed graphic must not fuse adjacent words. Invisible controls can occur within one word.
                needsSeparator = needsSeparator || value.unicodeScalars.contains {
                    switch $0.properties.generalCategory {
                    case .control, .format, .nonspacingMark, .enclosingMark: false
                    default: true
                    }
                }
            }
        }
        return result
    }

    private static func englishLetterNames(in text: String, run: Run) -> String {
        let source = text as NSString
        let phrases = englishPhrase.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .filter { source.substring(with: $0.range).split(whereSeparator: \.isWhitespace).contains { $0.count > 1 } }
        return replacing(standaloneLetter, in: text) { letter, range in
            // Keep articles and pronouns inside ordinary English phrases.
            if ["a", "i"].contains(letter.lowercased()), phrases.contains(where: {
                NSLocationInRange(range.location, $0.range)
            }) { return letter }
            return letterName(letter.utf8[letter.utf8.startIndex], in: run, mandarin: false)
        }
    }

    private static func replacing(_ pattern: NSRegularExpression, in text: String, transform: (String, NSRange) -> String) -> String {
        let source = text as NSString
        let matches = pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        let output = NSMutableString(string: text)
        for match in matches.reversed() {
            output.replaceCharacters(in: match.range, with: transform(source.substring(with: match.range), match.range))
        }
        return output as String
    }

    private static func letterName(_ ascii: UInt8, in run: Run, mandarin: Bool) -> String {
        let lowercased = ascii | 0x20
        if mandarin { return mandarinLetterNames[Int(lowercased - 97)] }
        if lowercased == 122, Locale.Language(identifier: run.voice?.language ?? "").region?.identifier == "GB" {
            return "zed"
        }
        return letterNames[Int(lowercased - 97)]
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

        let preferred = detectedChineseLanguage(for: text)
        let alternative: NLLanguage = preferred == NLLanguage.traditionalChinese.rawValue
            ? .simplifiedChinese : .traditionalChinese
        return resolve(preferred, available: available) ?? resolve(alternative.rawValue, available: available)
    }

    private static func detectedChineseLanguage(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese]
        recognizer.processString(text)
        return (recognizer.dominantLanguage == .traditionalChinese
                ? NLLanguage.traditionalChinese : .simplifiedChinese).rawValue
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
