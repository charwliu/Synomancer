import Foundation

@main
struct KernStrideMediaSmoke {
    static func main() async throws {
        let cache = SpeechCacheAccess.Configuration(path: CommandLine.arguments[1], bookmark: nil)
        let directory = URL(fileURLWithPath: CommandLine.arguments[2])
        let image = try Data(contentsOf: directory.appendingPathComponent("input.png"))
        let request = LocalImageRequest(modelID: "Synomancer/Qwen-Image-2.1-KS-Q4",
            prompt: "把橘猫换成灰猫，保持水彩画风和背景", reference: image,
            width: 512, height: 512, steps: 15, seed: 42)
        let edited = try await LocalImageService.shared.generate(request, cache: cache) { status, _ in print(status) }
        try edited.png.write(to: directory.appendingPathComponent("edited.png"), options: .withoutOverwriting)
        let phrase = "你好，欢迎使用本地语音。"
        try await LocalTTSService.shared.stream(text: phrase, language: "chinese", speaker: "auto",
            cache: cache, progress: { _ in }) { chunk in
            precondition(!chunk.samples.isEmpty && chunk.sampleRate == 24000)
        }
        let wav = directory.appendingPathComponent("system.wav")
        _ = try KernStride.media(["speech", "synthesize", "--locale", "zh-CN",
                                  "--text", phrase, "--output", wav.path], in: directory)
        let transcript = try KernStride.media(["speech", "transcribe", "--locale", "zh-CN",
                                               "--input", wav.path], in: directory)
        let output = String(decoding: transcript, as: UTF8.self)
        print(output)
        guard output.contains("speech.completed") && output.contains("你好") else {
            throw KernStrideError("Unexpected offline transcription")
        }
    }
}
