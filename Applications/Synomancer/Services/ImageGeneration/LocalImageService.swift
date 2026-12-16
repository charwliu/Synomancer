import Foundation

struct LocalImageRequest: Sendable {
    var modelID: String
    var prompt: String
    var reference: Data?
    var width = 768
    var height = 768
    var steps = 40
    var seed: UInt64 = 42
    var negativePrompt = ""
    var trueCFGScale: Float = 2

    var activeNegativePrompt: String? {
        let text = negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func validateNegativePrompt(for family: LocalImageFamily) throws {
        guard activeNegativePrompt != nil else { return }
        guard family.supportsNegativePrompt else {
            throw LocalImageError.invalid("\(family.rawValue) 当前不支持负面提示词；请清空负面提示词或切换模型。")
        }
        guard trueCFGScale.isFinite, trueCFGScale > 1, trueCFGScale <= 10 else {
            throw LocalImageError.invalid("负面提示词的 CFG 强度必须大于 1 且不超过 10。")
        }
    }
}

struct LocalImageResult: Sendable {
    let png: Data
    let seed: UInt64
    let seconds: Double
    let modelID: String
}

actor LocalImageService {
    static let shared = LocalImageService()
    func models(cache: SpeechCacheAccess.Configuration) throws -> [LocalImageModel] {
        let root = try cache.resolve()
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        return try LocalImageModelCache.scan(root)
    }

    func generate(_ request: LocalImageRequest, cache: SpeechCacheAccess.Configuration,
                  progress: @escaping @Sendable (String, Double) -> Void) async throws -> LocalImageResult {
        guard !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              [request.width, request.height].allSatisfy({ $0 >= 256 && $0 <= 2048 && $0 % 32 == 0 }),
              (2...60).contains(request.steps) else {
            throw LocalImageError.invalid("请输入提示词；图片尺寸需在 256–2048 之间且为 32 的倍数，步数需在 2–60 之间。")
        }
        try Task.checkCancellation()
        progress("KernStride · 准备图像模型", 0)
        return try await LocalChatService.shared.withUnloadedChat {
            let start = Date()
            let root = try cache.resolve()
            let access = root.startAccessingSecurityScopedResource()
            defer { if access { root.stopAccessingSecurityScopedResource() } }
            guard let model = try LocalImageModelCache.scan(root).first(where: { $0.id == request.modelID }) else {
                throw LocalImageError.unavailable
            }
            try request.validateNegativePrompt(for: model.family)
            let folder = try KernStride.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            let output = folder.appendingPathComponent("result")
            var args = ["image", request.reference == nil ? "generate" : "edit", model.directory.path,
                "--prompt", request.prompt, "--width", String(request.width), "--height", String(request.height),
                "--steps", String(request.steps), "--seed", String(request.seed), "--output", output.path]
            if let reference = request.reference {
                let file = folder.appendingPathComponent("reference.png")
                try reference.write(to: file)
                args += ["--image", file.path]
            }
            if let negative = request.activeNegativePrompt {
                args += ["--negative-prompt", negative, "--guidance", String(request.trueCFGScale)]
            }
            progress("KernStride · Qwen-Image 2.1", 0.1)
            _ = try KernStride.media(args, in: folder)
            let png = try Data(contentsOf: output.appendingPathComponent("image.png"))
            progress("完成", 1)
            return LocalImageResult(png: png, seed: request.seed, seconds: Date().timeIntervalSince(start), modelID: model.id)
        }
    }
}
