import Darwin
import Foundation
import Security

extension GMEnvelope {
    private static func input(_ url: URL) throws -> GMStream {
        guard url.isFileURL else { throw PDFObjectError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG
        else { throw PDFObjectError.invalid }
        return try GMStream(handle)
    }

    // Anonymous, owner-only scratch storage. The descriptor is the only
    // reference, including while awaiting online certificate status.
    static func scratch() throws -> FileHandle {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gm-XXXXXX")
        var path = Array(url.path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return file
    }

    // Keep small replayable values in memory and spill larger ones once.
    private final class Buffer {
        private var memory = Data()
        private var file: FileHandle?

        func append(_ bytes: Data) throws {
            if let file {
                try file.write(contentsOf: bytes)
            } else if bytes.count <= (1 << 20) - memory.count {
                memory.append(bytes)
            } else {
                let handle = try scratch()
                try handle.write(contentsOf: memory)
                memory = Data()
                try handle.write(contentsOf: bytes)
                file = handle
            }
        }

        func stream() throws -> GMStream {
            if let file { return try GMStream(file) }
            return GMStream(memory)
        }
    }

    static func snapshot(_ source: GMStream) throws -> GMStream {
        let buffer = Buffer()
        try source.chunks(buffer.append)
        return try buffer.stream()
    }

    private static func publish(_ url: URL, _ produce: (FileHandle) throws -> Void) throws {
        guard url.isFileURL, !url.hasDirectoryPath, !url.path.utf8.contains(0) else { throw PDFObjectError.invalid }
        let sibling = url.deletingLastPathComponent().appendingPathComponent(".gm-XXXXXX")
        var path = Array(sibling.path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var committed = false
        defer { if !committed { unlink(path) } }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try produce(file)
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        guard rename(path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        committed = true
    }

    package static func write(_ url: URL, to destination: URL, recipients: [SecCertificate]? = nil,
                              cipher: Cipher = .sm4GCM, signing: Signing?, detached: Bool = false) throws {
        var source = try input(url)
        if signing != nil && !detached {
            // DER includes the variable-length SM2 signatures in its outer
            // length. Sign and emit the exact same snapshot in both passes.
            source = try snapshot(source)
        }
        try publish(destination) { file in
            func write(_ data: Data) throws { try file.write(contentsOf: data) }
            if let recipients {
                try seal(source, for: recipients, cipher: cipher, signing: signing, write: write)
            } else if let signing {
                try sign(source, using: signing, detached: detached, write: write)
            } else { throw PDFObjectError.invalid }
        }
    }

    package struct FileResult {
        fileprivate let payload: GMStream
        package let signers: [SignerInfo]

        package func write(to destination: URL?) throws {
            if let destination { try publish(destination) { try payload.drain(to: $0) } }
        }

        package func write(to destination: OutputStream?) throws {
            if let destination { try output(destination) { try payload.chunks($0) } }
        }
    }

    package static func process(_ url: URL, with credential: PDFRecipient? = nil, cipher: Cipher = .sm4GCM,
                                policy: Policy?, detached: URL? = nil,
                                export: Bool = true) throws -> FileResult {
        try process(input(url), with: credential, cipher: cipher, policy: policy, detached: detached.map(input), export: export)
    }

    static func process(_ source: GMStream, with credential: PDFRecipient?, cipher: Cipher,
                        policy: Policy?, detached: GMStream?, export: Bool) throws -> FileResult {
        guard export || policy != nil else { throw PDFObjectError.invalid }
        let spool = Buffer()
        let verification = try export ? nil : policy.map(Verification.init)
        func consume(_ bytes: Data) throws {
            if let verification { try verification.update(bytes) }
            else { try spool.append(bytes) }
        }
        var body: GMStream
        if let credential {
            guard let tail = try decrypt(source, with: credential, cipher: cipher, signed: policy != nil,
                                         write: consume)
            else { throw PDFObjectError.protectedDocument }
            body = tail
        } else {
            guard policy != nil else { throw PDFObjectError.invalid }
            let (content, tail) = try signedPayload(source, detached: detached)
            try content.chunks(consume)
            body = tail
        }
        let plain = try spool.stream()
        let signers = try policy.map {
            try checkSignature(&body, data: export ? plain : nil, policy: $0,
                               allowAttributes: credential == nil, verification: verification)
        }
        return FileResult(payload: plain, signers: signers ?? [])
    }
}
