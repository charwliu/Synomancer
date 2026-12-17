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
        if let vectors = request.plan.vectors {
            reference = try test(request.plan.original, vectors: vectors)
            codes += try test(request.candidate, vectors: vectors)
        }
        try check(request.plan.sources, in: baseline)
        try check(request.files, in: candidate)
        try lock.withLock { if stopped { throw CancellationError() } }
        let result = try CodeReview.record(request, codes: codes,
            elapsed: Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000), baseline: reference)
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
