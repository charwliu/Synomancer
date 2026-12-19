import Foundation
import CryptoKit
#if os(macOS)
import Security

@objc(BookTeXProtocol)
protocol BookTeXProtocol {
    func register(_ executable: String, reply: @escaping @Sendable (Data) -> Void)
    func compile(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    func progress(_ id: String, reply: @escaping (Int) -> Void)
    func cancel(_ id: String)
}

#endif

struct TeXFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum BookTeX {
    static let appID = "com.synomancer.notebook"
    static let serviceID = appID + ".BookTeXService"
    static let maxBytes = 32 * 1024 * 1024
    static let maxPDF = 64 * 1024 * 1024

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    #if os(macOS)
    static func requirePeer(_ connection: NSXPCConnection, identifier: String) throws {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil else {
            throw TeXFailure("编译服务需要同一开发团队签名的应用。")
        }
        connection.setCodeSigningRequirement("anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\"")
    }

    struct Compiler: Codable, Sendable, Equatable {
        let executable: String
        let engineHash: String
        let driverHash: String
    }

    #endif

    struct Input: Codable, Sendable {
        let files: [String: Data]
        let digest: String

        init(files: [String: Data]) throws {
            self.files = files
            self.digest = try Self.hash(files)
        }

        func verify() throws {
            guard digest == (try Self.hash(files)) else { throw TeXFailure("编译输入摘要不符。") }
        }

        static func allowed(_ name: String) -> Bool {
            name == "main.tex" || name.wholeMatch(of: /unit-[1-9][0-9]{0,7}\.tex/) != nil
        }

        static func asset(_ name: String) -> Bool {
            name.wholeMatch(of: /assets\/figure-[1-9][0-9]{0,7}\.png/) != nil
        }

        // Check the PNG signature and IHDR without invoking a decoder in the XPC host.
        private static func boundedPNG(_ data: Data) -> Bool {
            guard data.count >= 45, data.starts(with: [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]),
                  data.suffix(12).elementsEqual([0,0,0,0,73,69,78,68,174,66,96,130]) else { return false }
            return [16, 20].allSatisfy { start in
                let dimension = data.dropFirst(start).prefix(4).reduce(0) { $0 * 256 + Int($1) }
                return (1...2048).contains(dimension)
            }
        }

        private static func hash(_ files: [String: Data]) throws -> String {
            guard let main = files["main.tex"], !main.isEmpty, files.count <= 10513,
                  files.keys.filter(allowed).count <= 10001, files.keys.filter(asset).count <= 512 else {
                throw TeXFailure("请选择含 main.tex 的译书工程，最多支持 10,000 个单元。")
            }
            var count = 0
            var ledger = Data()
            for name in files.keys.sorted() {
                let data = files[name]!
                guard data.count <= maxBytes - count,
                      (allowed(name) && String(data: data, encoding: .utf8) != nil) ||
                      (asset(name) && boundedPNG(data)) else {
                    throw TeXFailure("仅允许 UTF-8 译书源文件和受限 PNG，总大小最多 32 MiB。")
                }
                count += data.count
                ledger.append(Data("\(name) \(BookTeX.digest(data))\n".utf8))
            }
            return BookTeX.digest(ledger)
        }

        static func load(_ directory: URL) throws -> Self {
            guard directory.isFileURL else { throw TeXFailure("请选择本地可读的工程目录。") }
            let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw TeXFailure("无法打开工程目录。") }
            defer { close(root) }
            var names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter(allowed)
            guard names.count <= 10001 else { throw TeXFailure("工程单元过多。") }
            // Never resolve an intermediate assets symlink, including during revalidation.
            let assets = openat(root, "assets", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard assets >= 0 || errno == ENOENT else { throw TeXFailure("无法安全打开 assets 目录。") }
            defer { if assets >= 0 { close(assets) } }
            if assets >= 0 {
                let children = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "assets").path)
                let images = children.map { "assets/" + $0 }.filter(asset)
                guard images.count <= 512 else { throw TeXFailure("插图最多 512 张。") }
                names += images
            }
            var files: [String: Data] = [:]
            var remaining = maxBytes
            for name in names {
                try Task.checkCancellation()
                let parent = asset(name) ? assets : root
                let leaf = asset(name) ? String(name.dropFirst("assets/".count)) : name
                let fd = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw TeXFailure("无法读取 \(name)，不支持符号链接。") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_size <= remaining else { throw TeXFailure("文件无效或工程过大。") }
                let bytes = try handle.read(upToCount: remaining + 1) ?? Data()
                guard bytes.count == info.st_size else { throw TeXFailure("取文时文件已变化。") }
                remaining -= bytes.count
                files[name] = bytes
            }
            return try Self(files: files)
        }
    }

    #if os(macOS)
    struct Request: Codable, Sendable {
        let id: UUID
        let compiler: Compiler
        let input: Input
    }

    struct Response: Codable, Sendable {
        var error: String?
        var compiler: Compiler?
        var id: UUID?
        var digest: String?
        var pdf: Data?
        var log = ""
    }
    #endif
}
