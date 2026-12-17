import Foundation
import JavaScriptCore

// This service receives bytes only. No repository paths, bookmarks, shell or user executables.
final class CodeVerifier: NSObject, CodeCheckProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var active: Process?
    private var stopped = false
    private var used = false

    // Compile only a bounded arithmetic expression, never a repository script.
    // No identifiers other than x, object access, calls to user functions or loops.
    private func test(_ source: String, vectors: [CodeReview.Vector]) throws -> [Int32] {
        let invalid = Array(repeating: Int32(2), count: vectors.count)
        guard source.utf8.count <= 1024,
              let match = source.wholeMatch(of: /\s*function\s+f\s*\(\s*x\s*\)\s*\{\s*return[ \t]+([x0-9 +*\/%()\-]{1,256});\s*\}\s*/),
              !["//", "/*", "++", "--", "**"].contains(where: { match.1.contains($0) })
        else { return invalid }
        guard let context = JSContext() else { throw CodeReview.Failure("缺少 JS 环境。") }
        guard let function = context.evaluateScript("(\(source))"),
              context.exception == nil else { return invalid }
        return try vectors.map { vector in
            try lock.withLock { if stopped { throw CancellationError() } }
            guard let value = function.call(withArguments: [NSNumber(value: vector.input)]),
                  context.exception == nil, value.isNumber else { return 2 }
            return value.toDouble() == Double(vector.expected) ? 0 : 1
        }
    }

    private struct BuildInput: Encodable {
        let files: [String: String]
        let units: [CodeReview.PythonSuite.Unit]
    }

    private struct BuildOutput: Decodable {
        let codes: [Int32]
        let trace: CodeReview.BuildTrace
    }

    private func build(_ suite: CodeReview.PythonSuite, sources: [String: String], root: URL) throws -> ([Int32], CodeReview.BuildTrace?) {
        let input = BuildInput(files: Dictionary(uniqueKeysWithValues: sources.keys.map {
            (CodeReview.PythonSuite.module($0), $0)
        }), units: suite.units)
        let spec = root.deletingLastPathComponent().appending(path: root.lastPathComponent + ".json")
        try CodeReview.bytes(input).write(to: spec, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: spec.path)
        let handle = try FileHandle(forReadingFrom: spec)
        defer { try? handle.close() }
        let process = Process()
        let output = Pipe()
        guard suite.tool.fingerprint == suite.identity else {
            return ([7] + Array(repeating: 6, count: suite.units.count), nil)
        }
        process.executableURL = URL(fileURLWithPath: suite.tool.executable)
        process.arguments = ["-I", "-S", "-B", "-c", CodeReview.PythonSuite.driver]
        process.currentDirectoryURL = root
        process.environment = ["LC_ALL": "C"]
        process.standardInput = handle
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let skipped = Array(repeating: Int32(6), count: suite.units.count)
        do {
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                try process.run()
                active = process
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return ([7] + skipped, nil) }
        process.waitUntilExit()
        try lock.withLock {
            active = nil
            guard !stopped else { throw CancellationError() }
        }
        if process.terminationReason == .uncaughtSignal {
            return ([process.terminationStatus == SIGXCPU ? 8 : 7] + skipped, nil)
        }
        guard let data = try output.fileHandleForReading.readToEnd(), data.count <= 1024,
              let result = try? JSONDecoder().decode(BuildOutput.self, from: data),
              result.codes.count == suite.units.count + 1, CodeReview.PythonSuite.validResults(result.codes),
              process.terminationStatus == 0 || result.codes.first == 2 else { return ([7] + skipped, nil) }
        return (result.codes, result.trace)
    }

    func stop() {
        lock.withLock {
            stopped = true
            if let process = active, process.isRunning {
                let pid = process.processIdentifier
                if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
            }
        }
    }

    func run(_ input: Data, reply: @escaping @Sendable (Data) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                guard input.count <= 4 * 1024 * 1024 else { throw CodeReview.Failure("输入过大") }
                let request = try JSONDecoder().decode(CodeReview.Request.self, from: input)
                reply(try CodeReview.bytes(self.verify(request)))
            } catch { reply(Data()) }
        }
    }

    func verify(_ request: CodeReview.Request) throws -> CodeReview {
        try request.validate()
        guard request.plan.environment == CodeReview.verifierEnvironment
        else { throw CodeReview.Failure("验证环境不一致。") }
        try lock.withLock {
            guard !used, !stopped else { throw CancellationError() }
            used = true
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: request.plan.run.uuidString + "-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let baseline = directory.appending(path: "baseline")
        let candidate = directory.appending(path: "candidate")
        func materialize(_ files: [String: String], in root: URL) throws {
            for (path, text) in files {
                let file = root.appending(path: path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            }
        }
        func check(_ files: [String: String], in root: URL) throws {
            for (path, text) in files {
                guard try Data(contentsOf: root.appending(path: path)) == Data(text.utf8) else {
                    throw CodeReview.Failure("检查输入发生变化。")
                }
            }
        }
        try materialize(request.plan.sources, in: baseline)
        try materialize(request.files, in: candidate)
        let timer = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        defer { timer.cancel() }
        var codes = [Int32]()
        for (i, check) in request.plan.checks.enumerated() {
            let name = "check-\(i)"
            try Data((String(check.dropFirst()) + "\n").utf8).write(to: directory.appending(path: name), options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: directory.appending(path: name).path)
            let process = Process()
            process.currentDirectoryURL = directory
            process.environment = ["LC_ALL": "C"]
            process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            process.arguments = ["-F", "-q", "-f", name, "candidate/" + request.plan.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                try process.run()
                active = process
            }
            process.waitUntilExit()
            try lock.withLock {
                active = nil
                guard !stopped, process.terminationReason == .exit, [0, 1].contains(process.terminationStatus) else {
                    throw CancellationError()
                }
            }
            codes.append(process.terminationStatus)
        }
        var reference: [Int32]?
        var builds: [CodeReview.BuildTrace?]?
        if let suite = request.plan.python {
            guard suite.runner == CodeReview.PythonSuite.runnerDigest else {
                throw CodeReview.Failure("冻结验证器已更换。")
            }
            let before = try build(suite, sources: request.plan.sources, root: baseline)
            let after = try build(suite, sources: request.files, root: candidate)
            reference = before.0
            codes += after.0
            builds = [before.1, after.1]
        } else if let vectors = request.plan.vectors {
            reference = try test(request.plan.original, vectors: vectors)
            codes += try test(request.candidate, vectors: vectors)
        }
        try check(request.plan.sources, in: baseline)
        try check(request.files, in: candidate)
        try lock.withLock { if stopped { throw CancellationError() } }
        let result = try CodeReview.record(request, codes: codes,
            elapsed: Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000), baseline: reference, builds: builds)
        try result.validate()
        return result
    }
}

#if !CODE_CHECK_TEST
@main
final class Listener: NSObject, NSXPCListenerDelegate {
    static func main() {
        let listener = NSXPCListener.service()
        let delegate = Listener()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        do { try BookTeX.requirePeer(connection, identifier: BookTeX.appID) }
        catch { return false }
        let service = CodeVerifier()
        connection.exportedInterface = NSXPCInterface(with: CodeCheckProtocol.self)
        connection.exportedObject = service
        connection.invalidationHandler = { service.stop() }
        connection.resume()
        return true
    }
}
#endif
