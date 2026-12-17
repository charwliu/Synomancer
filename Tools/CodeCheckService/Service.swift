import Foundation

// This service receives bytes only. No repository paths, bookmarks, shell or user executables.
final class CodeVerifier: NSObject, CodeCheckProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var active: Process?
    private var stopped = false
    private var used = false

    func stop() {
        lock.withLock {
            stopped = true
            if let process = active, process.isRunning { kill(process.processIdentifier, SIGKILL) }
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
        guard request.plan.environment == ProcessInfo.processInfo.operatingSystemVersionString + " · grep -F v1 · LC_ALL=C"
        else { throw CodeReview.Failure("验证环境不一致。") }
        try lock.withLock {
            guard !used, !stopped else { throw CancellationError() }
            used = true
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let baseline = directory.appending(path: "baseline")
        let candidate = directory.appending(path: "candidate")
        try Data(request.plan.original.utf8).write(to: baseline, options: .withoutOverwriting)
        try Data(request.candidate.utf8).write(to: candidate, options: .withoutOverwriting)
        let timer = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        defer { timer.cancel() }
        var codes = [Int32]()
        for (i, check) in request.plan.checks.enumerated() {
            let name = "check-\(i)"
            try Data((String(check.dropFirst()) + "\n").utf8).write(to: directory.appending(path: name), options: .withoutOverwriting)
            let process = Process()
            process.currentDirectoryURL = directory
            process.environment = ["LC_ALL": "C"]
            process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            process.arguments = ["-F", "-q", "-f", name, "candidate"]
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
        guard try Data(contentsOf: baseline) == Data(request.plan.original.utf8),
              try Data(contentsOf: candidate) == Data(request.candidate.utf8) else { throw CancellationError() }
        let result = try CodeReview.record(request, codes: codes,
            elapsed: Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000))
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
