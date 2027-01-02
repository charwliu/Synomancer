import Foundation

struct KernStrideError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum KernStride {
    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    // Only media operations use the packaged command. Direct execution avoids
    // shell interpolation and keeps model paths and prompts as separate values.
    static func media(_ arguments: [String], in folder: URL) throws -> Data {
        #if os(macOS)
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kernstride")
        process.arguments = arguments
        let output = folder.appendingPathComponent("stdout")
        let errors = folder.appendingPathComponent("stderr")
        for file in [output, errors] { try Data().write(to: file) }
        let stdout = try FileHandle(forWritingTo: output)
        let stderr = try FileHandle(forWritingTo: errors)
        defer { try? stdout.close(); try? stderr.close() }
        process.standardOutput = stdout
        process.standardError = stderr
        try Task.checkCancellation()
        try process.run()
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: try Data(contentsOf: errors).suffix(2048), as: UTF8.self)
            throw KernStrideError("KernStride (\(process.terminationStatus)) \(message)")
        }
        return try Data(contentsOf: output)
        #else
        throw KernStrideError("KernStride requires Apple Silicon macOS 27.2+")
        #endif
    }
}

// Owned exclusively by LocalChatService. The C ABI never retains a callback.
final class KernStrideChat {
    typealias Event = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int, Int64) -> Int32
    typealias Run = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafePointer<CChar>?,
        UnsafeMutableRawPointer?, Event?, UnsafeMutablePointer<Int64>?, UnsafeMutablePointer<CChar>?, Int) -> Int32
    private let run: Run
    private var session: UnsafeMutableRawPointer?

    private static let entry: Result<Run, KernStrideError> = {
        guard let path = Bundle.main.privateFrameworksURL?.appendingPathComponent("libks_chat.dylib").path,
              let library = dlopen(path, RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(library, "ks_chat_run_v1") else {
            return .failure(KernStrideError(dlerror().map { String(cString: $0) } ?? "KernStride requires Apple Silicon macOS 27.2+"))
        }
        return .success(unsafeBitCast(symbol, to: Run.self))
    }()

    init() throws { run = try Self.entry.get() }

    deinit { _ = run(&session, nil, nil, nil, nil, nil, 0) }

    private final class Stream {
        // ks_chat_run_v1 filters reasoning and its delimiters before emitting visible bytes.
        var text = ""
        var first: Date?
        var matchedStop = false
        // Borrowed only during the synchronous ks_chat_run_v1 call.
        var stats: UnsafePointer<Int64>?
        var fallback: String?
        var onMTP: (@Sendable (String) -> Void)?
        var lastStatus: String?
        let stop: [String]
        let update: @Sendable (String, Int) -> Void
        init(_ stop: [String], _ update: @escaping @Sendable (String, Int) -> Void) {
            self.stop = stop.filter { !$0.isEmpty }
            self.update = update
        }

        func receive(_ bytes: UnsafePointer<CChar>?, _ size: Int, _ count: Int64) -> Int32 {
            if Task.isCancelled { return 1 }
            guard count > 0 else { return 0 }
            if first == nil { first = Date() }
            if let stats, let onMTP {
                let status = LocalMTP.status(fallback: fallback, proposed: Int(stats[3]),
                                             accepted: Int(stats[4]), final: false)
                if status != lastStatus {
                    lastStatus = status
                    onMTP(status)
                }
            }
            if let bytes, size > 0 {
                text += String(decoding: UnsafeRawBufferPointer(start: bytes, count: size), as: UTF8.self)
            }
            if let end = stop.compactMap({ text.range(of: $0)?.lowerBound }).min() {
                matchedStop = true
                text = String(text[..<end])
                update(text, Int(count))
                return 2
            }
            update(LocalChatService.visibleText(text, stop: stop), Int(count))
            return 0
        }
    }

    func generate(model: LocalChatModel, messages: [LocalChatMessage], temperature: Float, topP: Float,
                  maxTokens: Int, stop: [String], mtp: Bool, reasoning: Bool, reuse: Bool, contextCapacity: Int?,
                  bookTurn: LocalBookTurn?,
                  onMTP: @escaping @Sendable (String) -> Void,
                  update: @escaping @Sendable (String, Int) -> Void) throws -> LocalChatResult {
        let folder = try KernStride.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = try messages.enumerated().map { index, message in
            var entry = ["role": message.role, "content": message.content]
            if let data = message.image {
                let file = folder.appendingPathComponent("image-\(index)")
                try data.write(to: file)
                entry["image"] = file.path
            }
            return entry
        }
        let fallback = LocalMTP.fallback(enabled: mtp, temperature: temperature,
            hasWeights: FileManager.default.isReadableFile(
                atPath: model.directory.appendingPathComponent("mtp-bf16.safetensors").path))
        let draft = fallback == nil
        var body: [String: Any] = ["path": model.directory.path, "messages": history, "limit": maxTokens,
            "temperature": temperature, "topP": topP, "mtp": draft, "reasoning": reasoning, "reuse": reuse]
        if let contextCapacity { body["contextCapacity"] = contextCapacity }
        if let bookTurn {
            body["saveBookTurn"] = bookTurn.output.path
            if let previous = bookTurn.previous { body["resumeBookTurn"] = previous.path }
            if let prefix = bookTurn.prefixOutput { body["saveBookPrefix"] = prefix.path }
            if let prefix = bookTurn.resumePrefix { body["resumeBookPrefix"] = prefix.path }
            if let legacy = bookTurn.legacyTurn { body["legacyBookTurn"] = legacy.path }
            if let limit = bookTurn.tokenLimit { body["bookTokenLimit"] = limit }
        }
        let input = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        var stats = [Int64](repeating: 0, count: 6)
        var error = [CChar](repeating: 0, count: 2048)
        let stream = Stream(stop, update)
        stream.fallback = fallback
        stream.onMTP = onMTP
        let start = Date()
        let status = stats.withUnsafeMutableBufferPointer { buffer in
            stream.stats = UnsafePointer(buffer.baseAddress!)
            defer { stream.stats = nil }
            return run(&session, input, Unmanaged.passUnretained(stream).toOpaque(), { context, bytes, size, count in
                Unmanaged<Stream>.fromOpaque(context!).takeUnretainedValue().receive(bytes, size, count)
            }, buffer.baseAddress, &error, 2048)
        }
        try Task.checkCancellation()
        if status == 2, bookTurn?.tokenLimit != nil {
            throw LocalBookCompactionRequired(promptTokens: Int(stats[0]))
        }
        guard status == 0 else { throw KernStrideError(error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }) }
        let first = stream.first ?? Date()
        let seconds = Date().timeIntervalSince(first)
        return LocalChatResult(text: stream.text, tokensPerSecond: Double(max(0, stats[2]-1)) / max(0.001, seconds),
            promptTokens: Int(stats[0]), completionTokens: Int(stats[2]),
            finishReason: stats[5] == 1 || stream.matchedStop ? "stop" : "length",
            proposedDraftTokens: draft ? Int(stats[3]) : nil, acceptedDraftTokens: draft ? Int(stats[4]) : nil,
            mtpFallbackReason: fallback, promptSeconds: first.timeIntervalSince(start), generationSeconds: seconds, cachedPromptTokens: Int(stats[1]))
    }
}
