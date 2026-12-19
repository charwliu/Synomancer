import Foundation

struct MacTaskTransfer: Codable, Sendable {
    enum Kind: String, Codable, Identifiable, Sendable {
        case completion, codeReview, bookTeX, completionResult

        var id: Self { self }

        var title: String {
            switch self {
            case .completion: "文字补全"
            case .codeReview: "代码审阅"
            case .bookTeX: "译书排版"
            case .completionResult: "文字补全结果"
            }
        }
    }

    static let textLimit = 64 * 1024
    private static let fileLimit = 46 * 1024 * 1024
    var format = "synomancer.mac-task.v1"
    let id: UUID
    let kind: Kind
    var text: String?
    var instruction: String?
    var project: BookTeX.Input?

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(self)
        guard data.count <= Self.fileLimit else { throw Failure.invalid }
        return data
    }

    @concurrent static func read(_ url: URL) async throws -> Self {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...fileLimit).contains(Int(info.st_size)),
              let data = try handle.read(upToCount: fileLimit + 1), data.count == info.st_size else {
            throw Failure.invalid
        }
        let packet = try JSONDecoder().decode(Self.self, from: data)
        try packet.validate()
        return packet
    }

    func validate() throws {
        guard format == "synomancer.mac-task.v1" else { throw Failure.invalid }
        switch kind {
        case .completion:
            guard Self.valid(text), Self.valid(instruction), project == nil else { throw Failure.invalid }
        case .codeReview, .completionResult:
            guard Self.valid(text), instruction == nil, project == nil else { throw Failure.invalid }
        case .bookTeX:
            guard text == nil, instruction == nil, let project else { throw Failure.invalid }
            try project.verify()
        }
    }

    static func valid(_ value: String?) -> Bool {
        guard let value, value.utf8.count <= textLimit else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    enum Failure: LocalizedError {
        case invalid, wrongDirection

        var errorDescription: String? {
            switch self {
            case .invalid: "文件不是有效的 Synomancer Mac 接力文件，或大小超限。"
            case .wrongDirection: "请在 Mac 接收任务请求，在 iPad 接收补全结果。"
            }
        }
    }
}
