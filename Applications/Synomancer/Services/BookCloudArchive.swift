import Foundation
import Darwin
import CryptoKit
import zlib

struct BookCloudArchive: Sendable {
    enum Failure: LocalizedError {
        case target, tooLarge, lookup, uncertain, changed
        var errorDescription: String? {
            switch self {
            case .target: "文件名限 1–120 个英文字母、数字、短横线或下划线，加 .zip 后缀。"
            case .tooLarge: "ZIP 超过 128 MiB 或文件过多，请另存工程目录。"
            case .lookup: "无法核验 iCloud 版本或文件内容，请检查账户和网络。"
            case .uncertain: "提交结果未确认，请重新查询 iCloud 版本。不会自动重试。"
            case .changed: "输入或授权已变化，请重新预览。"
            }
        }
    }

    let name: String
    let package: BookPublication
    let archive: Data
    let hash: String

    @concurrent static func prepare(name: String, package: BookPublication) async throws -> Self {
        guard name.wholeMatch(of: /[a-zA-Z0-9_-]{1,120}\.zip/) != nil else { throw Failure.target }
        try package.validate()
        let bytes = try zip(package)
        return Self(name: name, package: package, archive: bytes, hash: digest(bytes))
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A security-scoped sync directory does not carry a server-side compare-and-swap token.
    @concurrent static func save(_ bytes: Data, name: String, in folder: URL) async throws -> URL {
        guard name.wholeMatch(of: /[a-zA-Z0-9_-]{1,120}\.zip/) != nil else { throw Failure.target }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        var coordinationError: NSError?
        var outcome: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError) { root in
            outcome = Result {
                try Task.checkCancellation()
                let stage = root.appending(path: ".publish-\(UUID()).tmp")
                let fd = open(stage.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw BookPublication.Failure.unavailable }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var moved = false
                func sameFile() -> Bool {
                    var opened = stat()
                    var named = stat()
                    return fstat(fd, &opened) == 0 && lstat(stage.path, &named) == 0 &&
                        opened.st_nlink == 1 && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
                }
                defer {
                    if !moved && sameFile() { _ = unlink(stage.path) }
                    try? file.close()
                }
                try file.write(contentsOf: bytes)
                try file.seek(toOffset: 0)
                guard try file.read(upToCount: bytes.count + 1) == bytes else { throw BookPublication.Failure.incomplete }
                for attempt in 0..<8 {
                    try Task.checkCancellation()
                    let leaf = attempt == 0 ? name : "\(name.dropLast(4).prefix(83))-\(UUID()).zip"
                    let target = root.appending(path: leaf)
                    guard sameFile() else { throw BookPublication.Failure.incomplete }
                    if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                        moved = true
                        return target
                    }
                    guard errno == EEXIST || errno == ENOTEMPTY else { throw BookPublication.Failure.unavailable }
                }
                throw BookPublication.Failure.unavailable
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw BookPublication.Failure.unavailable }
        return try outcome.get()
    }

    // Stored ZIP entries avoid another compression pass over PNG and PDF data.
    private static func zip(_ package: BookPublication) throws -> Data {
        var data = Data(), central = Data()
        func number<T: FixedWidthInteger>(_ n: T, _ output: inout Data) {
            withUnsafeBytes(of: n.littleEndian) { output.append(contentsOf: $0) }
        }
        var files = package.files
        if case .project = package.kind { files["assets/"] = Data() }
        let limit = 128 * 1024 * 1024
        guard files.count < 65535 else { throw Failure.tooLarge }
        for key in files.keys.sorted() {
            try Task.checkCancellation()
            let bytes = files[key]!, name = Data(key.utf8)
            guard name.count < 65535, bytes.count <= limit - data.count - central.count - 98 - 2 * name.count
            else { throw Failure.tooLarge }
            let offset = UInt32(data.count)
            let crc = bytes.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count)) }
            var common = Data()
            for n: UInt16 in [20, 0, 0, 0, 33] { number(n, &common) }
            for n in [UInt32(crc), UInt32(bytes.count), UInt32(bytes.count)] { number(n, &common) }
            number(UInt16(name.count), &common)
            number(UInt16(0), &common)
            number(UInt32(0x04034b50), &data)
            data += common
            data += name
            data += bytes
            number(UInt32(0x02014b50), &central)
            number(UInt16(20), &central)
            central += common
            central += Data(count: 6)
            number(UInt32(key.hasSuffix("/") ? 16 : 0), &central)
            number(offset, &central)
            central += name
        }
        let start = UInt32(data.count)
        data += central
        number(UInt32(0x06054b50), &data)
        number(UInt32(0), &data)
        number(UInt16(files.count), &data)
        number(UInt16(files.count), &data)
        number(UInt32(central.count), &data)
        number(start, &data)
        number(UInt16(0), &data)
        return data
    }

}
