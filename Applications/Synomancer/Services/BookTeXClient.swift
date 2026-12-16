#if os(macOS)
import Foundation
import PDFKit

final class BookTeXClient: @unchecked Sendable {
    static let key = "BookTeXCompiler.v1"
    private let connection: NSXPCConnection

    init() throws {
        let connection = NSXPCConnection(serviceName: BookTeX.serviceID)
        try BookTeX.requirePeer(connection, identifier: BookTeX.serviceID)
        connection.remoteObjectInterface = NSXPCInterface(with: BookTeXProtocol.self)
        connection.resume()
        self.connection = connection
    }

    deinit { connection.invalidate() }

    func register(_ path: String) async throws -> Data {
        let response = try await call { $0.register(path, reply: $1) }
        guard let compiler = response.compiler else { throw TeXFailure(response.error ?? "登记失败。") }
        return try PropertyListEncoder().encode(compiler)
    }

    func compile(_ job: BookTeX.Request) async throws -> BookTeX.Response {
        let payload = try PropertyListEncoder().encode(job)
        try Task.checkCancellation()
        return try await call { $0.compile(payload, reply: $1) }
    }

    private func call(_ send: (BookTeXProtocol, @escaping @Sendable (Data) -> Void) -> Void) async throws -> BookTeX.Response {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume(throwing: TeXFailure("编译服务不可用，请检查安装和签名。"))
            }
            guard let service = proxy as? BookTeXProtocol else {
                continuation.resume(throwing: TeXFailure("编译服务不可用。"))
                return
            }
            send(service) { continuation.resume(returning: $0) }
        }
        return try PropertyListDecoder().decode(BookTeX.Response.self, from: data)
    }

    func progress(_ id: UUID) async -> Int {
        await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: 0) }
            guard let service = proxy as? BookTeXProtocol else { continuation.resume(returning: 0); return }
            service.progress(id.uuidString) { continuation.resume(returning: $0) }
        }
    }

    func cancel(_ id: UUID) {
        (connection.remoteObjectProxy as? BookTeXProtocol)?.cancel(id.uuidString)
    }
}

enum BookTeXPublication {
    static func validate(_ result: BookTeX.Response, job: BookTeX.Request) throws -> Data {
        if let error = result.error { throw TeXFailure(error) }
        guard result.id == job.id, result.digest == job.input.digest,
              let pdf = result.pdf, pdf.count <= BookTeX.maxPDF,
              pdf.starts(with: Data("%PDF-".utf8)), let document = PDFDocument(data: pdf),
              !document.isEncrypted, document.pageCount > 0 else { throw TeXFailure("编译回执或 PDF 无效。") }
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index), page.rotation == 0,
                  [PDFDisplayBox.mediaBox, .cropBox].allSatisfy({ box in
                      let size = page.bounds(for: box).size
                      return abs(size.width - 595.28) < 1 && abs(size.height - 841.89) < 1
                  }) else { throw TeXFailure("第 \(index + 1) 页不是纵向 A4。") }
        }
        return pdf
    }

    static func publish(_ result: BookTeX.Response, job: BookTeX.Request, directory: URL,
                        authorized: () throws -> Bool) throws -> URL {
        func checkAccess() throws {
            try Task.checkCancellation()
            guard try authorized(), try BookTeX.Input.load(directory).digest == job.input.digest else {
                throw TeXFailure("源文件或编译授权已变化，请重新选择工程。")
            }
        }
        let pdf = try validate(result, job: job)
        // Staging can already be visible to a file provider.
        try checkAccess()
        let fm = FileManager.default
        let staging = directory.appending(path: ".publish-" + UUID().uuidString)
        let destination = directory.appending(path: "PDF-" + job.id.uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let receipt = ["job": job.id.uuidString, "sourceSHA256": job.input.digest,
                       "pdfSHA256": BookTeX.digest(pdf), "engineSHA256": job.compiler.engineHash,
                       "driverSHA256": job.compiler.driverHash]
        let files = ["main.pdf": pdf, "compiler.log": Data(result.log.utf8),
                     "receipt.json": try JSONEncoder().encode(receipt)]
        for (name, bytes) in files {
            let url = staging.appending(path: name)
            try bytes.write(to: url, options: .withoutOverwriting)
            guard try Data(contentsOf: url) == bytes else { throw TeXFailure("写入核验失败。") }
        }
        try checkAccess()
        try Task.checkCancellation()
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw TeXFailure("目标冲突或目录不支持独占发布，请另存到本地后重试。")
        }
        return destination.appending(path: "main.pdf")
    }
}
#endif
