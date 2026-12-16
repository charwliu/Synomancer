import Foundation

struct LocalChatModel: Sendable, Equatable, Identifiable {
    let id: String
    let directory: URL
    let modelType: String
    let isVisionModel: Bool
    let supportsImages: Bool
    let weightBytes: UInt64
}

/// Reads complete HF snapshots and exported model directories without downloads.
enum LocalChatModelCache {
    static func scan(in root: URL, allSnapshots: Bool = false) throws -> [LocalChatModel] {
        var models: [String: LocalChatModel] = [:]
        func add(_ directory: URL, id: String) {
            let key = allSnapshots ? directory.standardizedFileURL.path : id
            if models[key] == nil, let model = inspect(directory, id: id) {
                models[key] = model
            }
        }
        let repository = root.deletingLastPathComponent().deletingLastPathComponent()
        let directID = root.deletingLastPathComponent().lastPathComponent == "snapshots" && repository.lastPathComponent.hasPrefix("models--")
            ? String(repository.lastPathComponent.dropFirst(8)).replacingOccurrences(of: "--", with: "/")
            : root.lastPathComponent
        add(root, id: directID)
        for hub in [root, root.appendingPathComponent("hub")] {
            let repositories: [URL]
            if hub.lastPathComponent.hasPrefix("models--") { repositories = [hub] }
            else { repositories = (try? FileManager.default.contentsOfDirectory(at: hub, includingPropertiesForKeys: nil)) ?? [] }
            for repository in repositories where repository.lastPathComponent.hasPrefix("models--") {
                let id = String(repository.lastPathComponent.dropFirst(8)).replacingOccurrences(of: "--", with: "/")
                let snapshots = repository.appendingPathComponent("snapshots")
                var candidates: [URL] = []
                if let revision = try? String(contentsOf: repository.appendingPathComponent("refs/main"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                   !revision.isEmpty, revision.allSatisfy(\.isHexDigit) {
                    candidates.append(snapshots.appendingPathComponent(revision))
                }
                let others = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                candidates += others.sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a == b ? $0.lastPathComponent < $1.lastPathComponent : a > b
                }
                for candidate in candidates { add(candidate, id: id) }
            }
        }
        // Prefer smaller cached models for low latency, without loading weights.
        return models.values.sorted { $0.weightBytes == $1.weightBytes ? $0.id < $1.id : $0.weightBytes < $1.weightBytes }
    }

    private static func inspect(_ directory: URL, id: String) -> LocalChatModel? {
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "gguf" {
                guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? handle.close() }
                // GGUF v3 stores strings with UInt64 lengths and type 8 for string values.
                let architecture = Data("general.architecture".utf8)
                    + Data([8, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0]) + Data("qwen4exp".utf8)
                guard let header = try? handle.read(upToCount: 65536),
                      header.starts(with: [71, 71, 85, 70, 3, 0, 0, 0]),
                      header.range(of: architecture) != nil,
                      let bytes = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
                return LocalChatModel(id: id, directory: file, modelType: "qwen4_gguf",
                    isVisionModel: false, supportsImages: false, weightBytes: UInt64(bytes))
            }
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = config["model_type"] as? String,
              type == "qwen4_moe",
              readableFile(directory.appendingPathComponent("tiktoken.model")) || readableFile(directory.appendingPathComponent("tokenizer.json")),
              readableFile(directory.appendingPathComponent("tokenizer_config.json")) else { return nil }
        let hasProcessor = readableFile(directory.appendingPathComponent("preprocessor_config.json"))
            || readableFile(directory.appendingPathComponent("processor_config.json"))
        let hasVisionAssets = config["vision_config"] as? [String: Any] != nil
            && config["language_model_only"] as? Bool != true
            && hasProcessor
        let images = hasVisionAssets
        let index = directory.appendingPathComponent("model.safetensors.index.json")
        guard let data = try? Data(contentsOf: index),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let map = json["weight_map"] as? [String: String], !map.isEmpty,
              map.values.allSatisfy(validWeightPath) else { return nil }
        let weights = Set(map.values).map { directory.appendingPathComponent($0) }
        guard !weights.isEmpty, weights.allSatisfy(readableFile) else { return nil }
        let size = weights.reduce(UInt64(0)) { total, url in
            total + ((try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.size] as? NSNumber)?.uint64Value ?? 0)
        }
        return LocalChatModel(id: id, directory: directory, modelType: type, isVisionModel: images, supportsImages: images, weightBytes: size)
    }

    private static func validWeightPath(_ path: String) -> Bool {
        // KernStride accepts only shard filenames directly inside the snapshot.
        return path.hasSuffix(".safetensors") && !path.contains("/") && !path.contains("\\") && !path.contains("\0")
    }

    private static func readableFile(_ url: URL) -> Bool {
        let target = url.resolvingSymlinksInPath()
        return FileManager.default.isReadableFile(atPath: target.path)
            && ((try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])).map { $0.isRegularFile == true && ($0.fileSize ?? 0) > 0 } ?? false)
    }
}
