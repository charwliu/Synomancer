import Foundation
import Synchronization

@main
struct KernStrideSmoke {
    static func main() async throws {
        let cache = SpeechCacheAccess.Configuration(path: CommandLine.arguments[1], bookmark: nil)
        let chat = LocalChatService.shared
        let models = try await chat.models(cache: cache)
        print("chat", models.map(\.id))
        let images = try await LocalImageService.shared.models(cache: cache)
        print("image", images.map(\.id))
        guard models.allSatisfy({ $0.modelType.hasPrefix("qwen4") }),
              let model = models.first(where: { $0.id == CommandLine.arguments[2] }) else {
            throw KernStrideError("Missing Qwen4 model")
        }
        if CommandLine.arguments.count > 3 {
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
            let description = try await chat.generate(modelID: model.id, messages: [
                .init(role: "user", content: "图中是什么动物？只回答动物名称。", image: data)
            ], cache: cache, temperature: 0, maxTokens: 24, useMTP: false) { _, _ in }
            print("vision", description)
            guard !description.text.isEmpty else { throw KernStrideError("No visual reply") }
        }
        for mtp in [false, true] {
            let result = try await chat.generate(modelID: model.id,
                messages: [.init(role: "user", content: "只回答数字，2+3等于几？")], cache: cache,
                temperature: 0, maxTokens: 24, useMTP: mtp) { _, _ in }
            print(mtp, result)
            guard result.text.contains("5"), result.completionTokens > 0 else { throw KernStrideError("Unexpected reply") }
        }
        if FileManager.default.isReadableFile(atPath: model.directory.appendingPathComponent("mtp-bf16.safetensors").path) {
            let states = Mutex<[String]>([])
            let result = try await chat.generate(modelID: model.id, messages: [
                .init(role: "user", content: "从一开始数到一百。")
            ], cache: cache, maxTokens: 64, frameReasoning: true, onMTP: { status in
                states.withLock { $0.append(status) }
            }) { _, _ in }
            let live = states.withLock { $0 }
            print("MTP", live, result.mtpStatus)
            precondition(live.first == "MTP · 等待验证" && live.last == "MTP · 已生效")
            precondition((result.acceptedDraftTokens ?? 0) > 0 && result.mtpStatus.contains("已生效"))
            let short = try await chat.generate(modelID: model.id, messages: [
                .init(role: "user", content: "只回答数字，2+3等于几？")
            ], cache: cache, maxTokens: 1) { _, _ in }
            precondition(short.mtpStatus == "MTP · 未产生草稿")
            precondition(short.finishReason == "length")
            let stopped = try await chat.generate(modelID: model.id, messages: [
                .init(role: "user", content: "只回答数字，2+3等于几？")
            ], cache: cache, maxTokens: 1, stop: ["5"]) { _, _ in }
            precondition(stopped.finishReason == "stop" && stopped.text.isEmpty)
            print("PASS stop at token limit")
            print("PASS default MTP, streaming status, final counts and no stale counters")
        }
        let messages = [LocalChatMessage(role: "user", content: "从一开始数到一百。")]
        let cancelled = Task {
            try await chat.generate(modelID: model.id, messages: messages, cache: cache,
                temperature: 0.6, maxTokens: 100, useMTP: false) { _, count in
                if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await cancelled.value
            throw KernStrideError("Cancellation ignored")
        } catch is CancellationError {}
        let restarted = try await chat.generate(modelID: model.id, messages: messages, cache: cache,
            temperature: 0, maxTokens: 4, useMTP: false) { _, _ in }
        guard restarted.completionTokens == 4 else { throw KernStrideError("Restart failed") }
        print("PASS cancellation, sampling and immediate restart")
        let reasoning = try await chat.generate(modelID: model.id, messages: [
            .init(role: "user", content: "只回答数字，2+3等于几？")
        ], cache: cache, temperature: 0, maxTokens: 512, useMTP: false, frameReasoning: true) { _, _ in }
        let content = AssistantMessageContent(reasoning.text)
        guard !reasoning.text.contains("<think>"), !content.isThinking, content.answer.contains("5") else { throw KernStrideError("Missing final answer") }
        print("PASS reasoning and final answer separation")
    }
}
