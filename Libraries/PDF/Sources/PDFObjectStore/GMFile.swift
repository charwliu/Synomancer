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
    private static func scratch() throws -> FileHandle {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gm-XXXXXX")
        var path = Array(url.path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return file
    }

    private static func publish(_ url: URL, _ produce: ((Data) throws -> Void) throws -> Void) throws {
        guard url.isFileURL, !url.hasDirectoryPath, !url.path.utf8.contains(0) else { throw PDFObjectError.invalid }
        let sibling = url.deletingLastPathComponent().appendingPathComponent(".gm-XXXXXX")
        var path = Array(sibling.path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var committed = false
        defer { if !committed { unlink(path) } }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try produce { try file.write(contentsOf: $0) }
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
            let copy = try scratch()
            try source.chunks { try copy.write(contentsOf: $0) }
            source = try GMStream(copy)
        }
        try publish(destination) { write in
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
            if let destination { try publish(destination) { try payload.chunks($0) } }
        }
    }

    package static func process(_ url: URL, with credential: PDFRecipient? = nil, cipher: Cipher = .sm4GCM,
                                policy: Policy?, detached: URL? = nil) throws -> FileResult {
        let source = try input(url)
        let spool = try scratch()
        var body: GMStream
        if let credential {
            guard let tail = try decrypt(source, with: credential, cipher: cipher, signed: policy != nil,
                                         write: { try spool.write(contentsOf: $0) })
            else { throw PDFObjectError.protectedDocument }
            body = tail
        } else {
            guard policy != nil else { throw PDFObjectError.invalid }
            let (content, tail) = try signedPayload(source, detached: detached.map(input))
            try content.chunks { try spool.write(contentsOf: $0) }
            body = tail
        }
        let plain = try GMStream(spool)
        let signers = try policy.map { try checkSignature(&body, data: plain, policy: $0, allowAttributes: credential == nil) }
        return FileResult(payload: plain, signers: signers ?? [])
    }
}
