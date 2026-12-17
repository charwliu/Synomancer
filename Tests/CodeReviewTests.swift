import Foundation

private final class Loopback: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: CodeCheckProtocol.self)
        connection.exportedObject = CodeVerifier()
        connection.resume()
        return true
    }
}

@main
enum CodeReviewTests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "core.hooksPath=/dev/null"] + args
            p.environment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            p.currentDirectoryURL = root
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0)
        }
        try git(["init", "-q"])
        let file = root.appending(path: "test.swift")
        let original = "let 变量 = 0\n\n// fixture\n"
        try Data(original.utf8).write(to: file)
        try git(["add", "--", "test.swift"])
        try git(["commit", "-qm", "fixture"])
        try Data("dirty".utf8).write(to: file)
        let baseline = try CodeBaseline.load(root)
        let saved = try baseline.read("test.swift")
        precondition(saved == original)
        for bad in ["../test.swift", ".git/config", "a/../x.py", "key.pem", "/a.swift", "-x.swift"] {
            precondition(!CodeReview.Plan.allowed(bad))
        }
        let plan = CodeReview.Plan(run: UUID(), base: baseline.commit, path: "test.swift", goal: "set value",
            evidence: "fixture", checks: ["+变量 = 1", "-变量 = 0"], environment: CodeBaseline.environment, original: saved)
        let request = CodeReview.Request(plan: plan, candidate: "let 变量 = 1\n\n// fixture\n", approval: UUID(), attempt: 1)
        let edit = CodeReview.Edit(find: "变量 = 0", replacement: "变量 = 1")
        let updated = try edit.apply(to: original)
        precondition(updated == request.candidate)
        precondition((try? edit.apply(to: original + original)) == nil)
        precondition((try? edit.apply(to: updated)) == nil)
        let service = CodeVerifier()
        let checked = try service.verify(request)
        let listener = NSXPCListener.anonymous()
        let delegate = Loopback()
        listener.delegate = delegate
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: CodeCheckProtocol.self)
        connection.resume()
        defer {
            connection.invalidate()
            listener.invalidate()
            withExtendedLifetime(delegate) {}
        }
        let input = try CodeReview.bytes(request)
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            (proxy as! CodeCheckProtocol).run(input) { continuation.resume(returning: $0) }
        }
        let receipt = try JSONDecoder().decode(CodeReview.self, from: response)
        precondition(receipt.passed && receipt.report.binding == checked.report.binding)
        print("PASS XPC loopback and real frozen text checks")
        precondition(checked.passed)
        try baseline.recheck(plan)
        let dirty = try Data(contentsOf: file)
        precondition(dirty == Data("dirty".utf8))
        let archive = try checked.files()
        let imported = try CodeReview.inspect(archive)
        precondition(imported.passed)
        for key in archive.keys {
            var files = archive
            files[key] = nil
            precondition((try? CodeReview.inspect(files)) == nil)
            files[key] = Data("spoof".utf8)
            precondition((try? CodeReview.inspect(files)) == nil)
        }
        precondition((try? service.verify(request)) == nil)
        let stopped = CodeVerifier()
        stopped.stop()
        precondition((try? stopped.verify(request)) == nil)
        let bad = CodeReview.Request(plan: plan, candidate: "let 变量 = 2\n", approval: UUID(), attempt: 2)
        let failed = try CodeVerifier().verify(bad)
        precondition(!failed.passed)
        let changed = CodeReview(request: bad, report: checked.report, log: checked.log)
        precondition(!changed.passed)
        try Data(original.utf8).write(to: file)
        try Data(request.patch.utf8).write(to: root.appending(path: "changes.patch"))
        try git(["apply", "--check", "changes.patch"])
        try git(["apply", "changes.patch"])
        let revised = try Data(contentsOf: file)
        precondition(revised == Data(request.candidate.utf8))
        try git(["commit", "-qam", "new baseline"])
        precondition((try? baseline.recheck(plan)) == nil)
        print("PASS clean Git snapshot, dirty worktree isolation, frozen grep checks, cancellation, archive tampering, patch application and stale HEAD")
    }
}
