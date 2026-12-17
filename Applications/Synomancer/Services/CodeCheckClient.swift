#if os(macOS)
import Foundation

final class CodeCheckClient: @unchecked Sendable {
    private let connection: NSXPCConnection
    init() throws {
        let id = BookTeX.appID + ".CodeCheckService"
        connection = NSXPCConnection(serviceName: id)
        try BookTeX.requirePeer(connection, identifier: id)
        connection.remoteObjectInterface = NSXPCInterface(with: CodeCheckProtocol.self)
        connection.resume()
    }

    deinit { connection.invalidate() }

    func verify(_ request: CodeReview.Request) async throws -> CodeReview {
        let input = try CodeReview.bytes(request)
        let failure = CodeReview.Failure("伴随服务没有返回有效回执。检查签名、授权或超时。")
        let data: Data = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(throwing: failure) }
                guard let service = proxy as? CodeCheckProtocol else { continuation.resume(throwing: failure); return }
                service.run(input) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            (self.connection.remoteObjectProxy as? CodeCheckProtocol)?.stop()
        }
        try Task.checkCancellation()
        guard let review = try? JSONDecoder().decode(CodeReview.self, from: data),
              try CodeReview.bytes(review.request) == input else { throw failure }
        try review.validate()
        return review
    }
}

// Read immutable objects, never a checkout. Avoid hooks, filters, index refresh and lazy fetch.
struct CodeBaseline: Sendable {
    let commit: String
    let paths: [String: String]
    let root: URL
    static let environment = ProcessInfo.processInfo.operatingSystemVersionString + " · grep -F v1 · LC_ALL=C"

    private static func git(_ args: [String], in root: URL, limit: Int) throws -> Data {
        try Task.checkCancellation()
        let dir = root.appending(path: ".git")
        let info = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw CodeReview.Failure("请选择普通 Git 仓库根目录。") }
        let process = Process()
        process.currentDirectoryURL = root
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
            "GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_REPLACE_OBJECTS": "1"]
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--git-dir=" + dir.path, "--no-pager", "-c", "core.fsmonitor=false",
                             "-c", "core.hooksPath=/dev/null"] + args
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        var data = Data()
        while let part = try pipe.fileHandleForReading.read(upToCount: 65536), !part.isEmpty {
            try Task.checkCancellation()
            guard part.count <= limit - data.count else { throw CodeReview.Failure("基线超出读取限制。") }
            data.append(part)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CodeReview.Failure("未能读取本机 Git 提交。") }
        return data
    }

    static func load(_ root: URL) throws -> Self {
        let commit = String(decoding: try git(["rev-parse", "--verify", "HEAD^{commit}"], in: root, limit: 128), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard commit.wholeMatch(of: /[a-f0-9]{40}/) != nil else { throw CodeReview.Failure("需要 SHA-1 提交。") }
        let tree = try git(["ls-tree", "-r", "-z", commit], in: root, limit: 8 * 1024 * 1024)
        var paths = [String: String]()
        for row in tree.split(separator: 0) {
            guard let line = String(data: row, encoding: .utf8) else { continue }
            let pair = line.split(separator: "\t", maxSplits: 1)
            guard pair.count == 2, pair[0].wholeMatch(of: /100(644|755) blob [0-9a-f]{40}/) != nil else { continue }
            let path = String(pair[1])
            guard CodeReview.Plan.allowed(path) else { continue }
            paths[path] = String(pair[0].suffix(40))
        }
        return Self(commit: commit, paths: paths, root: root)
    }

    func read(_ path: String) throws -> String {
        guard let blob = paths[path], CodeReview.Plan.allowed(path),
              let text = String(data: try Self.git(["cat-file", "blob", blob], in: root, limit: 256 * 1024), encoding: .utf8),
              CodeReview.Plan.validSource(text) else { throw CodeReview.Failure("请选择 UTF-8、LF 结尾的小型源码文件。") }
        return text
    }

    func recheck(_ plan: CodeReview.Plan) throws {
        let current = try Self.load(root)
        guard plan.environment == Self.environment, current.commit == plan.base,
              try current.read(plan.path).utf8.elementsEqual(plan.original.utf8) else {
            throw CodeReview.Failure("基线或环境已变更，请重新选择并冻结。")
        }
    }
}
#endif
