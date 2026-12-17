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
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--reserve-and-stop",
           let id = UUID(uuidString: CommandLine.arguments[3]) {
            let journal = CodeJournal(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
            var entry = try journal.load(id)
            let request = try JSONDecoder().decode(CodeReview.Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
            try entry.reserve(request)
            _ = try journal.save(entry)
            _exit(42) // No reply, no cleanup, no in-memory state shared with the reader.
        }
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
        let fixture = try CodeCheckClient.projectFixture()
        let built = try CodeVerifier().verify(fixture)
        print(built.log)
        precondition(built.passed && built.report.baseline == [0, 1, 1] && built.report.codes == [0, 0, 0, 0])
        guard let traces = built.report.builds, let before = traces.first ?? nil, let after = traces.last ?? nil else {
            fatalError("missing build identities")
        }
        precondition(before.runtime == after.runtime && before.artifact != after.artifact)
        let noTrace = try CodeReview.record(fixture, codes: built.report.codes, elapsed: 1, baseline: [0, 1, 1])
        precondition(!noTrace.passed)
        let blocked = try CodeReview.record(fixture, codes: [0, 0, 0, 0], elapsed: 1,
            baseline: [7,6,6], builds: [nil, after])
        try blocked.validate()
        precondition(blocked.blocked && !blocked.passed)
        let draftProject = try CodeReview.record(fixture, codes: [], elapsed: 0, partial: true)
        try draftProject.validate()
        precondition(!draftProject.passed)
        let mismatch = CodeReview.BuildTrace(runtime: "3.0.0", module: "", line: 0, artifact: after.artifact)
        let drift = try CodeReview.record(fixture, codes: built.report.codes, elapsed: 1, baseline: [0,1,1],
            builds: [before, mismatch])
        precondition((try? drift.validate()) == nil)
        let recovered = try CodeReview.inspect(built.files())
        precondition(recovered.passed)
        for (body, expected): (String, [Int32]) in [
            ("def square(x:\n    return x\n", [2, 6, 6]),
            ("import os\ndef square(x):\n    return x\n", [3, 6, 6]),
            ("def square(x):\n    return x.__class__\n", [3, 6, 6]),
            ("def square(x):\n    return eval(x)\n", [4, 6, 6]),
            ("from main import solve\ndef square(x):\n    return x*x\n", [4, 6, 6]),
            ("def other(x):\n    return x\n", [4, 6, 6]),
            ("def square(x):\n    return x//0\n", [0, 5, 5]),
            ("def square(x):\n    return 9\n", [0, 0, 1]),
            ("def square(x):\n    while x:\n        x = x+1\n    return x\n", [8, 6, 6])
        ] {
            var failing = fixture
            failing.edits = ["src/ops.py": body]
            let review = try CodeVerifier().verify(failing)
            precondition(!review.passed && review.report.codes == [0] + expected, review.log)
        }
        for text in ["", "main.solve(-3)=9\nmain.solve(-3)=4", "unknown.test(1)=2", "main.f(2147483648)=1",
                     "main.f(1,2,3,4,5,6,7,8,9)=0", "main.f(1)=3;import os"] {
            var plan = fixture.plan
            do {
                plan.python = try .parse(text, runner: CodeReview.PythonSuite.runnerDigest)
                try plan.validate()
                fatalError("accepted invalid suite: \(text)")
            } catch {}
        }
        var replaced = fixture.plan
        replaced.python = try .parse("main.solve(2)=4", runner: String(repeating: "0", count: 64))
        let swapped = CodeReview.Request(plan: replaced, candidate: fixture.candidate,
            approval: UUID(), attempt: 1, edits: fixture.edits)
        precondition((try? CodeVerifier().verify(swapped)) == nil)
        var changedTool = fixture.plan
        let originalSuite = fixture.plan.python!
        changedTool.python = .init(tool: originalSuite.tool, identity: String(repeating: "0", count: 64),
                                   units: originalSuite.units, runner: originalSuite.runner)
        let toolRequest = CodeReview.Request(plan: changedTool, candidate: fixture.candidate,
            approval: UUID(), attempt: 1, edits: fixture.edits)
        let blockedTool = try CodeVerifier().verify(toolRequest)
        precondition(blockedTool.blocked && !blockedTool.passed && blockedTool.report.codes == [0,7,6,6])
        let blockedImport = try CodeReview.inspect(blockedTool.files())
        precondition(blockedImport.blocked && !blockedImport.passed)
        print("PASS toolchain mismatch, missing traces, runtime drift, changed verifier and skipped tests")
        let falsePass = try CodeReview.record(fixture, codes: [0, 2, 0, 0], elapsed: 1, baseline: [0,1,1])
        precondition(!falsePass.passed && (try? falsePass.files()) == nil)
        print("PASS full Python project, isolated unittest, import and AST policy, failure classes and CPU limit")
        try git(["init", "-q"])
        let file = root.appending(path: "test.swift")
        let original = "let 变量 = 0\n\n// fixture\n"
        try Data(original.utf8).write(to: file)
        let script = root.appending(path: "src/math.js")
        try fm.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: false)
        let javascript = "function f(x) { return x; }\n"
        try Data(javascript.utf8).write(to: script)
        let project = root.appending(path: "src")
        for (path, body) in fixture.plan.sources {
            try Data(body.utf8).write(to: root.appending(path: path))
        }
        let extra = project.appending(path: "unused.py")
        try Data("def identity(n):\n    return n\n".utf8).write(to: extra)
        try git(["add", "--", "test.swift", "src"])
        try git(["commit", "-qm", "fixture"])
        try Data("dirty".utf8).write(to: file)
        let baseline = try CodeBaseline.load(root)
        try Data("uncommitted".utf8).write(to: extra)
        let paths = try baseline.projectPaths("src/main.py")
        precondition(paths == ["src/main.py", "src/ops.py", "src/unused.py"])
        func projectPlan(_ paths: [String]) throws -> CodeReview.Plan {
            let companions = try Dictionary(uniqueKeysWithValues: paths.filter { $0 != "src/main.py" }.map {
                ($0, try baseline.read($0))
            })
            return CodeReview.Plan(run: UUID(), base: baseline.commit, path: "src/main.py", goal: "all modules",
                evidence: "", checks: ["+square"], environment: CodeBaseline.environment,
                original: try baseline.read("src/main.py"), companions: companions, pinned: true, python: fixture.plan.python)
        }
        let missing = try projectPlan(Array(paths.dropLast()))
        precondition((try? baseline.recheck(missing)) == nil)
        let complete = try projectPlan(paths)
        try baseline.recheck(complete)
        var allFiles = complete.companions!
        allFiles["src/ops.py"] = fixture.edits?["src/ops.py"]
        let whole = CodeReview.Request(plan: complete, candidate: complete.original, approval: UUID(), attempt: 1, edits: allFiles)
        var changedSuite = complete
        changedSuite.python = changedTool.python
        precondition((try? baseline.recheck(changedSuite)) == nil)
        let clean = try CodeVerifier().verify(whole)
        precondition(clean.passed)
        var broken = whole
        broken.edits?["src/unused.py"] = "def broken(:\n"
        let unusedFailure = try CodeVerifier().verify(broken)
        precondition(!unusedFailure.passed && unusedFailure.report.codes == [0, 2, 6, 6])
        precondition(unusedFailure.log.contains("unused.py:1"))
        let untouched = try String(contentsOf: extra, encoding: .utf8)
        precondition(untouched == "uncommitted")
        print("PASS Git project completeness, dirty checkout isolation and compilation of unreferenced modules")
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
        var multi = CodeReview.Plan(run: UUID(), base: baseline.commit, path: "src/math.js", goal: "square",
            evidence: "v2", checks: ["+return", "-TODO"], environment: CodeBaseline.environment, original: javascript,
            companions: ["test.swift": original], pinned: true, vectors: try CodeReview.Vector.parse("3=9\n-2=4"))
        let candidate = "function f(x) { return x*x; }\n"
        func snapshot(_ body: String, _ attempt: Int = 1) -> CodeReview.Request {
            .init(plan: multi, candidate: body, approval: UUID(), attempt: attempt, edits: ["test.swift": updated])
        }
        let job = snapshot(candidate)
        let actual = try CodeVerifier().verify(job)
        precondition(actual.passed && actual.report.baseline == [1, 1] && actual.report.codes == [0, 1, 0, 0])
        precondition(multi.matches("return").first?.hasPrefix("src/math.js:1 ") == true)
        precondition(job.changed == ["src/math.js", "test.swift"])
        var duplicate = multi
        duplicate.vectors = try CodeReview.Vector.parse("3=9\n3=8")
        precondition((try? duplicate.validate()) == nil)
        precondition((try? CodeReview.Vector.parse("1=1=2")) == nil)
        let staleEnv = CodeReview.Plan(run: multi.run, base: multi.base, path: multi.path, goal: multi.goal,
            evidence: multi.evidence, checks: multi.checks, environment: "different", original: multi.original,
            companions: multi.companions, pinned: true, vectors: multi.vectors)
        let outdated = CodeReview.Request(plan: staleEnv, candidate: candidate, approval: UUID(), attempt: 1, edits: job.edits)
        precondition((try? CodeVerifier().verify(outdated)) == nil && (try? baseline.recheck(staleEnv)) == nil)
        let wrong = try CodeVerifier().verify(snapshot("function f(x) { return x+x; }\n"))
        precondition(!wrong.passed && wrong.report.codes == [0, 1, 1, 1])
        for body in ["while(true) {}", "x.constructor", "x//x", "x+(", "1; return 9"] {
            let rejected = try CodeVerifier().verify(snapshot("function f(x) { return \(body); }\n"))
            precondition(!rejected.passed && rejected.report.codes.suffix(2) == [2, 2])
        }
        let incomplete = try CodeReview.record(job, codes: [0,1], elapsed: 1)
        precondition(!incomplete.passed && (try? incomplete.files()) == nil)
        let partial = try CodeReview.record(job, codes: [], elapsed: 0, partial: true)
        let draft = try CodeReview.inspect(partial.files())
        let final = try CodeReview.inspect(actual.files()).replacing(draft)
        precondition(!draft.passed && final.passed && (try? draft.replacing(final)) == nil)
        precondition((try? wrong.replacing(draft)) == nil)
        var mixed = try final.files()
        mixed["manifest.json"] = try draft.files()["manifest.json"]
        precondition((try? CodeReview.inspect(mixed)) == nil)
        var escape = job
        escape.edits = ["../test.swift": original]
        precondition((try? escape.validate()) == nil)
        multi.companions = ["SRC/math.js": original]
        precondition((try? multi.validate()) == nil)
        multi.companions = ["src/math.js/child.js": original]
        precondition((try? multi.validate()) == nil)
        multi = job.plan
        print("PASS multi-file search, workspace boundaries, frozen JS vectors, baseline failures, malformed code and draft pairing")

        let store = CodeJournal(directory: root.appending(path: "runs"))
        var state = try store.save(.init(plan: multi, research: "", files: job.files))
        let stale = state
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--reserve-and-stop", store.directory.path, multi.run.uuidString]
        let pipe = Pipe()
        child.standardInput = pipe
        try child.run()
        try pipe.fileHandleForWriting.write(contentsOf: CodeReview.bytes(job))
        try pipe.fileHandleForWriting.close()
        child.waitUntilExit()
        precondition(child.terminationStatus == 42)
        precondition((try? store.save(stale)) == nil)
        let reopened = CodeJournal(directory: store.directory)
        state = try reopened.load(multi.run)
        precondition(state.current == nil && state.approvals.count == 1)
        precondition((try? state.reserve(job)) == nil && (try? state.accept(wrong)) == nil)
        try state.accept(actual)
        precondition((try? state.accept(actual)) == nil)
        state = try reopened.save(state)
        let restored = try store.load(multi.run)
        precondition(restored.current?.passed == true)
        var delivered = restored
        precondition((try? delivered.commitDelivery(partial)) == nil)
        precondition((try? delivered.commitDelivery(wrong)) == nil)
        try delivered.commitDelivery(actual)
        let projection = try actual.files()
        precondition(delivered.manifest == projection["manifest.json"] && delivered.closed)
        let recovery = CodeJournal(directory: root.appending(path: "recovery"))
        delivered.revision = 0
        delivered = try recovery.save(delivered)
        let committed = try recovery.load(multi.run)
        let rebuilt = try committed.current?.files()
        precondition(rebuilt == projection && (try? recovery.save(committed)) == nil)
        print("PASS committed manifest, terminal state and reconstruction after lost export")
        var altered = restored
        altered.files["test.swift"] = "tampered\n"
        precondition(altered.current == nil && (try? altered.commitDelivery(actual)) == nil)
        let second = snapshot(candidate, 2)
        let nextDraft = try CodeReview.record(second, codes: [], elapsed: 0, partial: true)
        precondition((try? nextDraft.replacing(actual)) == nil)
        try state.reserve(second)
        precondition(state.current == nil && (try? state.accept(actual)) == nil)
        state.closed = true
        state = try store.save(state)
        precondition((try? store.save(state)) == nil)
        try store.remove(multi.run)
        precondition((try? store.save(state)) == nil)
        print("PASS abrupt subprocess exit, approval recovery, stale writes, duplicate and late receipts, terminal and deleted runs")

        try Data(original.utf8).write(to: file)
        try Data(job.patch.utf8).write(to: root.appending(path: "multi.patch"))
        try git(["apply", "--check", "multi.patch"])
        try git(["apply", "multi.patch"])
        let applied = try String(contentsOf: script, encoding: .utf8)
        precondition(applied == candidate)
        try Data(original.utf8).write(to: file)
        try Data(request.patch.utf8).write(to: root.appending(path: "changes.patch"))
        try git(["apply", "--check", "changes.patch"])
        try git(["apply", "changes.patch"])
        let revised = try Data(contentsOf: file)
        precondition(revised == Data(request.candidate.utf8))
        try git(["commit", "-qam", "new baseline"])
        precondition((try? baseline.recheck(plan)) == nil)
        try baseline.recheck(multi)
        precondition((try? CodeBaseline.load(root, revision: "--help")) == nil)
        try fm.createSymbolicLink(atPath: project.appending(path: "linked.py").path, withDestinationPath: "ops.py")
        try git(["add", "--", "src/linked.py"])
        try git(["commit", "-qm", "linked source"])
        let linked = try CodeBaseline.load(root)
        precondition((try? linked.projectPaths("src/main.py")) == nil)
        try linked.recheck(complete)
        print("PASS refusing linked project source and rechecking immutable commit")
        print("PASS pinned old commit after HEAD advanced and real multi-file git apply")
        print("PASS clean Git snapshot, dirty worktree isolation, frozen grep checks, cancellation, archive tampering, patch application and stale HEAD")
    }
}
