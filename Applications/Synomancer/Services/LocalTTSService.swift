import AVFoundation
import Foundation

struct AudioChunk: Sendable {
    let samples: [Float]
    let sampleRate: Int
}

actor LocalTTSService {
    static let shared = LocalTTSService()

    private func snapshot(_ root: URL) -> URL? {
        let repo = "models--Qwen--Qwen3-TTS-12Hz-1.7B-CustomVoice"
        var candidates = [root]
        for hub in [root, root.appendingPathComponent("hub")] {
            let directory = hub.appendingPathComponent(repo + "/snapshots")
            candidates += (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }
        return candidates.first { url in
            ["model.safetensors", "speech_tokenizer/model.safetensors", "config.json"].allSatisfy {
                FileManager.default.isReadableFile(atPath: url.appendingPathComponent($0).path)
            }
        }
    }

    func stream(text: String, language: String, speaker: String, cache: SpeechCacheAccess.Configuration,
                progress: @escaping @Sendable (Double) -> Void,
                consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        let root = try cache.resolve()
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        guard let model = snapshot(root) else { throw TTSError.cacheMissing(root.path) }
        let folder = try KernStride.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("speech.wav")
        let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
        let locales = ["chinese":"zh-CN", "english":"en-US", "japanese":"ja-JP", "korean":"ko-KR",
                       "french":"fr-FR", "german":"de-DE", "spanish":"es-ES", "italian":"it-IT",
                       "russian":"ru-RU", "portuguese":"pt-PT"]
        progress(0.1)
        _ = try KernStride.media(["speech", "synthesize", "--model", model.path, "--voice", voice,
            "--locale", locales[language] ?? language, "--text", text, "--output", file.path], in: folder)
        let audio = try AVAudioFile(forReading: file)
        guard audio.processingFormat.sampleRate == 24000, audio.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192) else {
            throw TTSError.invalidAudio
        }
        progress(1)
        while audio.framePosition < audio.length {
            try Task.checkCancellation()
            try audio.read(into: buffer)
            guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { throw TTSError.invalidAudio }
            let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            guard samples.allSatisfy(\.isFinite) else { throw TTSError.invalidAudio }
            try await consume(AudioChunk(samples: samples, sampleRate: 24000))
        }
    }

    enum TTSError: LocalizedError {
        case cacheMissing(String), invalidAudio
        var errorDescription: String? {
            switch self {
            case .cacheMissing(let path): return "No complete Qwen3-TTS 1.7B CustomVoice model and speech tokenizer found in HF_HOME: \(path). Choose the huggingface/hub root in Settings."
            case .invalidAudio: return "The local TTS model did not produce valid audio."
            }
        }
    }
}
