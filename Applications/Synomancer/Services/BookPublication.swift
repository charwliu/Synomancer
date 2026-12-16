import Foundation
import Darwin

/// A provider must compare the version and commit the complete package in one operation.
/// A directory URL, local modification date or coordinated write alone cannot promise this.
protocol BookVersionProvider: Sendable {
    func preview(_ target: URL, kind: BookPublication.Kind) async throws -> BookPublication.Version?
    func replace(_ target: URL, ifCurrent version: BookPublication.Version,
                 package: BookPublication) async throws -> Bool
}

struct BookPublication: Sendable, Equatable {
    enum Kind: Equatable, Sendable {
        case project(UUID)
        case pdf(sourceSHA256: String)
    }

    struct Version: Sendable {
        let token: Data
        let summary: String
    }

    enum Failure: LocalizedError {
        case conflict, incomplete, unavailable
        var errorDescription: String? {
            switch self {
            case .conflict: "目标版本已变化，未覆盖原件。请另存新版本。"
            case .incomplete: "发布目录或文件未通过完整性检查。"
            case .unavailable: "目录不支持独占发布或无法创建新版本，请另选目录。"
            }
        }
    }

    struct Preview: Sendable {
        let target: URL
        let kind: Kind
        let version: Version
        fileprivate let provider: any BookVersionProvider

        static func load(_ target: URL, kind: Kind, provider: (any BookVersionProvider)?) async throws -> Self? {
            guard let provider, let version = try await provider.preview(target, kind: kind),
                  !version.token.isEmpty, !version.summary.isEmpty else { return nil }
            return Self(target: target, kind: kind, version: version, provider: provider)
        }

        func confirmReplacement() -> Approval { Approval(preview: self) }
    }

    struct Approval: Sendable {
        fileprivate let preview: Preview
    }

    let kind: Kind
    let files: [String: Data]

    private func verify(_ stage: URL, root: Int32, assets: Int32) throws {
        let fm = FileManager.default
        func directory(_ path: URL, names: Set<String>) throws {
            guard try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeDirectory,
                  try Set(fm.contentsOfDirectory(atPath: path.path)) == names else { throw Failure.incomplete }
        }
        var names = Set(files.keys.filter { !$0.hasPrefix("assets/") })
        if case .project = kind { names.insert("assets") }
        try directory(stage, names: names)
        if case .project = kind {
            let images = files.keys.filter { $0.hasPrefix("assets/") }.map { String($0.dropFirst(7)) }
            try directory(stage.appending(path: "assets"), names: Set(images))
        }
        for (name, bytes) in files {
            try Task.checkCancellation()
            let file = try openFile(name, root: root, assets: assets, flags: O_RDONLY)
            defer { try? file.close() }
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_size == bytes.count,
                  try (file.read(upToCount: bytes.count + 1) ?? Data()) == bytes else { throw Failure.incomplete }
        }
    }

    private func openFile(_ name: String, root: Int32, assets: Int32, flags: Int32) throws -> FileHandle {
        let image = name.hasPrefix("assets/")
        let leaf = image ? String(name.dropFirst(7)) : name
        let fd = openat(image ? assets : root, leaf, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.incomplete }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func validate() throws {
        switch kind {
        case .project:
            guard files["main.tex"]?.isEmpty == false, files["unit-1.tex"] != nil,
                  ["README.txt", "review.txt", "coverage.txt", "glossary.txt"].allSatisfy({ files[$0] != nil })
            else { throw Failure.incomplete }
        case .pdf:
            guard files["main.pdf"]?.isEmpty == false, files["receipt.json"] != nil, files["compiler.log"] != nil
            else { throw Failure.incomplete }
        }
        guard files.keys.allSatisfy({ $0.wholeMatch(of: /(?:assets\/)?[a-zA-Z0-9_-]+\.[a-z]+/) != nil })
        else { throw Failure.incomplete }
        try Task.checkCancellation()
    }

    func replace(in parent: URL, approval: Approval, check: @Sendable () throws -> Void = {}) async throws -> URL {
        try validate()
        let preview = approval.preview
        let destination = preview.target
        let leaf = destination.lastPathComponent
        guard preview.kind == kind, !leaf.isEmpty, leaf != ".", leaf != "..",
              !leaf.contains("/"), destination.query == nil, destination.fragment == nil,
              destination.absoluteURL == parent.appendingPathComponent(leaf, isDirectory: destination.hasDirectoryPath).absoluteURL
        else { throw Failure.conflict }
        try check()
        try Task.checkCancellation()
        guard try await preview.provider.replace(preview.target, ifCurrent: preview.version, package: self)
        else { throw Failure.conflict }
        return preview.target
    }

    func publish(in parent: URL, id: UUID, check: () throws -> Void = {}) throws -> URL {
        try validate()
        let name: String
        switch kind {
        case .project(let job): name = "Translation-\(job)-\(id)"
        case .pdf: name = "PDF-\(id)"
        }
        let fm = FileManager.default
        let stage = parent.appending(path: ".publish-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Never remove a different directory substituted at the staging path.
        let handle = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw Failure.unavailable }
        defer { close(handle) }
        func sameDirectory() -> Bool {
            var original = stat()
            var current = stat()
            return fstat(handle, &original) == 0 && lstat(stage.path, &current) == 0 &&
                original.st_dev == current.st_dev && original.st_ino == current.st_ino
        }
        var published = false
        defer { if !published && sameDirectory() { try? fm.removeItem(at: stage) } }
        var assets: Int32 = -1
        if case .project = kind {
            guard mkdirat(handle, "assets", 0o700) == 0 else { throw Failure.incomplete }
            assets = openat(handle, "assets", O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard assets >= 0 else { throw Failure.incomplete }
        }
        defer { if assets >= 0 { close(assets) } }
        for (name, bytes) in files {
            try Task.checkCancellation()
            let file = try openFile(name, root: handle, assets: assets, flags: O_WRONLY | O_CREAT | O_EXCL)
            try file.write(contentsOf: bytes)
            try file.close()
        }
        try check()
        if assets >= 0 {
            var original = stat()
            var current = stat()
            guard fstat(assets, &original) == 0, fstatat(handle, "assets", &current, AT_SYMLINK_NOFOLLOW) == 0,
                  original.st_dev == current.st_dev, original.st_ino == current.st_ino else { throw Failure.incomplete }
        }
        try verify(stage, root: handle, assets: assets)
        // No existence check before rename. A competing writer may win at any time.
        for attempt in 0..<8 {
            try Task.checkCancellation()
            guard sameDirectory() else { throw Failure.incomplete }
            let target = parent.appending(path: attempt == 0 ? name : name + "-" + UUID().uuidString)
            if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return target
            }
            let code = errno
            guard code == EEXIST || code == ENOTEMPTY else { throw Failure.unavailable }
        }
        throw Failure.unavailable
    }
}
