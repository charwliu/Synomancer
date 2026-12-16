import Foundation

final class TeXRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var step = 0
    var progress: Int { lock.withLock { step } }
    func cancel() { lock.withLock { cancelled = true } }

    // Only system-wide TeX Live installations are supported. Resolve the xelatex symlink
    // before checking ownership, including all parent directories.
    static func register(_ path: String) throws -> BookTeX.Compiler {
        let invalid = TeXFailure("请选择系统安装的 TeX Live 的 xelatex。请检查安装路径、所有者和权限。")
        guard path == "/Library/TeX/texbin/xelatex" || path == "/Library/TeX/texbin/xetex" ||
              path.wholeMatch(of: /\/usr\/local\/texlive\/[0-9]{4}\/bin\/[a-z0-9_-]+\/(?:xelatex|xetex)/) != nil else { throw invalid }
        let engine = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard engine.path.wholeMatch(of: /\/usr\/local\/texlive\/[0-9]{4}\/bin\/[a-z0-9_-]+\/xetex/) != nil else { throw invalid }
        func hash(_ file: URL) throws -> String {
            var component = file
            while component.path != "/" {
                var info = stat()
                guard lstat(component.path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                      info.st_mode & S_IFMT == (component == file ? S_IFREG : S_IFDIR) else { throw invalid }
                component.deleteLastPathComponent()
            }
            guard FileManager.default.isExecutableFile(atPath: file.path) else { throw invalid }
            return BookTeX.digest(try Data(contentsOf: file, options: .mappedIfSafe))
        }
        return try .init(executable: engine.path, engineHash: hash(engine),
                         driverHash: hash(engine.deletingLastPathComponent().appending(path: "xdvipdfmx")))
    }

    private static let profile = #"""
    (version 1)
    (deny default)
    (allow process-exec (literal (param "TOOL")))
    (allow sysctl-read)
    (import "dyld-support.sb")
    (allow file-read-metadata (path-ancestors (param "WORK") (param "TEX") "/Library/Fonts" "/usr/lib" "/System/Library"))
    (allow file-read* file-map-executable
        (subpath "/System/Library") (subpath "/usr/lib")
        (subpath "/Library/Fonts") (subpath (param "TEX"))
        (literal "/dev/null") (literal "/dev/urandom")
        (literal "/private/etc/localtime") (subpath "/usr/share/zoneinfo"))
    (allow file-read* file-write* (subpath (param "WORK")))
    (allow file-write-data (literal "/dev/null"))
    (allow mach-lookup (global-name "com.apple.FontObjectsServer")
                       (global-name "com.apple.fonts") (global-name "com.apple.fontd"))
    """#

    func compile(_ request: BookTeX.Request) throws -> BookTeX.Response {
        try request.input.verify()
        let compiler = request.compiler
        guard compiler == (try Self.register(compiler.executable)) else { throw TeXFailure("编译器已变化，请重新登记。") }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: "booktex-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        guard let resolved = realpath(work.path, nil) else { throw TeXFailure("无法验证工作目录。") }
        let workspace = String(cString: resolved)
        free(resolved)
        let assets = work.appending(path: "assets")
        try fm.createDirectory(at: assets, withIntermediateDirectories: false)
        for (name, data) in request.input.files {
            try data.write(to: work.appending(path: name), options: .withoutOverwriting)
        }
        let bin = URL(fileURLWithPath: compiler.executable).deletingLastPathComponent()
        let tex = bin.deletingLastPathComponent().deletingLastPathComponent()
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let log = work.appending(path: "compiler-output.txt")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        func tail() throws -> String {
            let handle = try FileHandle(forReadingFrom: log)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: end > 16384 ? end - 16384 : 0)
            return String(decoding: try handle.read(upToCount: 16384) ?? Data(), as: UTF8.self)
                .replacingOccurrences(of: workspace, with: "<project>")
        }
        for pass in 1...3 {
            guard !lock.withLock({ cancelled }) else { throw CancellationError() }
            lock.withLock { step = pass }
            let tool = pass < 3 ? compiler.executable : bin.appending(path: "xdvipdfmx").path
            let args = pass < 3 ? ["-fmt=xelatex", "-progname=xelatex", "-no-shell-escape", "-no-pdf",
                                    "-interaction=nonstopmode", "-halt-on-error", "-file-line-error", "main.tex"]
                                : ["-q", "-o", "main.pdf", "main.xdv"]
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-D", "WORK=" + workspace, "-D", "TEX=" + tex.path, "-D", "TOOL=" + tool,
                                 "-p", Self.profile, tool] + args
            process.environment = [
                "PATH": bin.path, "HOME": work.path, "TMPDIR": work.path, "LC_ALL": "en_US.UTF-8",
                "TEXMFHOME": work.path, "TEXMFVAR": work.path, "TEXMFCONFIG": work.path,
                "openin_any": "p", "openout_any": "p", "shell_escape": "f", "MKTEXFMT": "0",
                "MKTEXPK": "0", "MKTEXTFM": "0"
            ]
            process.currentDirectoryURL = work
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output
            try process.run()
            while process.isRunning {
                let stop = lock.withLock { cancelled }
                if stop || ContinuousClock.now >= deadline || Self.oversized(work) {
                    process.terminate()
                    Thread.sleep(forTimeInterval: 0.1)
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    process.waitUntilExit()
                    if stop { throw CancellationError() }
                    throw TeXFailure("编译超时或工作目录超过限额。")
                }
                Thread.sleep(forTimeInterval: 0.12)
            }
            process.waitUntilExit()
            guard process.terminationReason == .exit && process.terminationStatus == 0 else {
                return try .init(error: "编译第 \(pass) 步失败，退出码 \(process.terminationStatus)。", log: tail())
            }
        }
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        let pdf = work.appending(path: "main.pdf")
        var info = stat()
        guard lstat(pdf.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= BookTeX.maxPDF else { throw TeXFailure("PDF 缺失或超过 64 MiB。") }
        return try .init(id: request.id, digest: request.input.digest, pdf: Data(contentsOf: pdf), log: tail())
    }

    private static func oversized(_ work: URL) -> Bool {
        do {
            var entries = try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: [.fileSizeKey])
            entries += try FileManager.default.contentsOfDirectory(at: work.appending(path: "assets"),
                                                                   includingPropertiesForKeys: [.fileSizeKey])
            guard entries.count <= 12000 else { return true }
            var total = 0
            for url in entries {
                total += try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                if total > 256 * 1024 * 1024 { return true }
            }
            return false
        } catch { return true }
    }
}
