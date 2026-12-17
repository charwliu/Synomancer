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

    // Fixed diagnostic only. No paths, user input or approvals from the command line.
    static func smokeTest() async throws {
        let plan = CodeReview.Plan(run: UUID(), base: String(repeating: "0", count: 40),
            path: "src/test.js", goal: "service smoke test", evidence: "", checks: ["+x*x"],
            environment: CodeBaseline.environment, original: "function f(x) { return x; }\n",
            companions: ["readme.txt": "fixture\n"], pinned: true, vectors: [.init(input: 3, expected: 9)])
        let request = CodeReview.Request(plan: plan, candidate: "function f(x) { return x*x; }\n",
            approval: UUID(), attempt: 1, edits: plan.companions)
        let receipt = try await CodeCheckClient().verify(request)
        guard receipt.passed, receipt.report.baseline == [1] else { throw CodeReview.Failure("服务自检失败。") }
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
    static let environment = CodeReview.verifierEnvironment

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

    static func load(_ root: URL, revision: String = "HEAD") throws -> Self {
        guard revision == "HEAD" || revision.wholeMatch(of: /[a-f0-9]{40}/) != nil else {
            throw CodeReview.Failure("请输入完整的 40 位提交 ID 或 HEAD。")
        }
        let commit = String(decoding: try git(["rev-parse", "--verify", revision + "^{commit}"], in: root, limit: 128), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard revision == "HEAD" || revision == commit, commit.wholeMatch(of: /[a-f0-9]{40}/) != nil else { throw CodeReview.Failure("需要 SHA-1 提交。") }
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
        let current = try Self.load(root, revision: plan.pinned == true ? plan.base : "HEAD")
        guard plan.environment == Self.environment, current.commit == plan.base,
              try plan.sources.allSatisfy({ try current.read($0.key).utf8.elementsEqual($0.value.utf8) }) else {
            throw CodeReview.Failure("基线或环境已变更，请重新选择并冻结。")
        }
    }
}

// Local, partition-scoped journal. A lost reply consumes the attempt, never the next approval.
@MainActor
struct CodeJournal {
    struct Entry: Codable {
        var revision = 0
        let plan: CodeReview.Plan
        let research: String
        var files: [String: String]
        var repairs = 0
        var approvals = [CodeReview.Request]()
        var receipts = [CodeReview]()
        var history = [String]()
        var closed = false
        var manifest: Data?

        mutating func commitDelivery(_ review: CodeReview) throws {
            guard !closed, review.passed, let current,
                  try CodeReview.bytes(current) == CodeReview.bytes(review),
                  let data = try review.files()["manifest.json"]
            else { throw CodeReview.Failure("不能交付未通过或过期的回执。") }
            manifest = data
            closed = true
            history.append("交付清单 " + CodeReview.digest(data))
        }
        var invalidated: UUID?

        mutating func reserve(_ request: CodeReview.Request) throws {
            try request.validate()
            guard !closed, try CodeReview.bytes(plan) == CodeReview.bytes(request.plan),
                  try CodeReview.bytes(files) == CodeReview.bytes(request.files),
                  request.attempt == approvals.count + 1,
                  !approvals.contains(where: { $0.approval == request.approval })
            else { throw CodeReview.Failure("审批已使用或候选已变更。") }
            approvals.append(request)
            history.append("第 \(request.attempt) 次 · 已消费审批，未收到结果前状态未知")
        }

        mutating func accept(_ review: CodeReview) throws {
            try review.validate()
            guard !closed, let latest = approvals.last, latest.approval != invalidated, review.report.partial != true,
                  try CodeReview.bytes(review.request) == CodeReview.bytes(latest),
                  try CodeReview.bytes(files) == CodeReview.bytes(latest.files),
                  !receipts.contains(where: { $0.request.approval == latest.approval })
            else { throw CodeReview.Failure("回执已过期或重复。") }
            receipts.append(review)
            history.append("第 \(latest.attempt) 次 · \(review.report.binding.prefix(12)) · \(review.report.codes) · \(review.report.elapsedMS) ms")
        }

        var current: CodeReview? {
            guard let last = receipts.last, last.request.approval != invalidated,
                  let latest = approvals.last, let request = try? CodeReview.bytes(latest),
                  request == (try? CodeReview.bytes(last.request)),
                  (try? CodeReview.bytes(plan)) == (try? CodeReview.bytes(latest.plan)),
                  let snapshot = try? CodeReview.bytes(files), snapshot == (try? CodeReview.bytes(last.request.files)),
                  (try? last.validate()) != nil else { return nil }
            return last
        }
    }

    let directory: URL

    func recent() throws -> [UUID] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let key = URLResourceKey.contentModificationDateKey
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key])
        return urls.compactMap { url -> (UUID, Date)? in
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let date = try? url.resourceValues(forKeys: [key]).contentModificationDate else { return nil }
            return (id, date)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func url(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

    func load(_ id: UUID) throws -> Entry {
        let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: url(id)))
        try entry.plan.validate()
        guard entry.plan.run == id, entry.files.keys == entry.plan.sources.keys,
              entry.approvals.count <= 3, (0...2).contains(entry.repairs)
        else { throw CodeReview.Failure("本地任务记录不完整。") }
        if let manifest = entry.manifest {
            guard entry.closed, let review = entry.current, review.passed,
                  try review.files()["manifest.json"] == manifest else {
                throw CodeReview.Failure("交付清单与已保存的回执不一致。")
            }
        }
        return entry
    }

    func save(_ entry: Entry) throws -> Entry {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = url(entry.plan.run)
        if fm.fileExists(atPath: file.path) {
            let old = try load(entry.plan.run)
            guard !old.closed, old.revision == entry.revision,
                  try CodeReview.bytes(old.plan) == CodeReview.bytes(entry.plan),
                  old.research.utf8.elementsEqual(entry.research.utf8),
                  entry.approvals.starts(with: old.approvals, by: { (try? CodeReview.bytes($0)) == (try? CodeReview.bytes($1)) })
            else { throw CodeReview.Failure("任务已在其他窗口更新或结束。") }
        } else if entry.revision != 0 { throw CodeReview.Failure("任务已删除。") }
        var next = entry
        next.revision += 1
        try CodeReview.bytes(next).write(to: file, options: .atomic)
        return next
    }

    func remove(_ id: UUID) throws { try FileManager.default.removeItem(at: url(id)) }
}
#endif
