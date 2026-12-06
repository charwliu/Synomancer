import AVFoundation
import Foundation

enum SpeechReadingVoice {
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
