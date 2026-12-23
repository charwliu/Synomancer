#if os(iOS) && !targetEnvironment(simulator)
import SwiftUI

// Run in an isolated test container with a KernStride INT8 CustomVoice snapshot in Documents/model.
private actor Recording {
    private var samples = Data()
    func append(_ chunk: AudioChunk) throws {
        guard chunk.sampleRate == 24000, !chunk.samples.isEmpty, chunk.samples.allSatisfy(\.isFinite) else {
            throw LocalTTSService.TTSError.invalidAudio
        }
        chunk.samples.withUnsafeBytes { samples.append(contentsOf: $0) }
    }
    func pcm() -> Data { samples }
}

private func testSpeech(bits: Int) async throws {
    UserDefaults.standard.set(bits, forKey: "kernStrideSpeechPrecision")
    let root = URL.documentsDirectory.appending(path: "model")
    let cache = SpeechCacheAccess.Configuration(path: root.path, bookmark: nil)
    let session = try await LocalTTSService.shared.openSession(cache: cache)
    let text = "你好，欢迎使用语音朗读。"
    func record() async throws -> Data {
        let recording = Recording()
        try await session.speak(text: text, language: "chinese", speaker: "auto") {
            try await recording.append($0)
        }
        return await recording.pcm()
    }
    do {
        let first = try await record()
        guard first.count > 48000 else { throw LocalTTSService.TTSError.invalidAudio }
        let interrupted = Task {
            try await session.speak(text: "Testing cancellation while playing audio.", language: "english",
                                    speaker: "auto") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        do {
            try await interrupted.value
            throw KernStrideError("Cancellation ignored")
        } catch is CancellationError {}
        // Hold the first chunk while the producer fills its second slot and waits.
        // A stopped player can reject the chunk before task cancellation arrives.
        do {
            try await session.speak(text: String(repeating: text, count: 4),
                                    language: "chinese", speaker: "auto") { _ in
                try await Task.sleep(for: .seconds(2))
                throw CancellationError()
            }
            throw KernStrideError("Stopped consumer ignored")
        } catch is CancellationError {}
        let replay = try await record()
        guard first == replay else { throw KernStrideError("Audio changed after cancellation") }
        try first.write(to: URL.documentsDirectory.appending(path: "app-\(bits).f32"))
        print("PASS \(bits)-bit, \(first.count / 4) samples, cancel, identical restart")
        await session.close()
    } catch {
        await session.close()
        throw error
    }
}

@main
struct OnDeviceSpeechTests: App {
    var body: some Scene {
        WindowGroup {
            Text("Synomancer · KernStride").task {
                do {
                    try await testSpeech(bits: 8)
                    if !CommandLine.arguments.contains("--int8-only") {
                        try await testSpeech(bits: 16)
                    }
                    fflush(nil)
                    exit(0)
                } catch {
                    print("FAIL \(error)")
                    fflush(nil)
                    exit(1)
                }
            }
        }
    }
}
#endif
