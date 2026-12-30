import Foundation

extension PDFObjectStore {
    /// Fresh documents have no source object graph or incremental history.
    /// Stream objects immediately, keeping only offsets and page references.
    package final class Writer {
        private var file: FileHandle?
        private var bytes = Data()
        private var offsets = [0, 0, 0]
        private var pages = [String]()
        private var finished = false
        package private(set) var byteCount = 0

        package init(url: URL? = nil) throws {
            if let url {
                try Data().write(to: url, options: .withoutOverwriting)
                file = try FileHandle(forWritingTo: url)
            }
            try write(Data("%PDF-1.7\n%".utf8) + Data([226, 227, 207, 211, 10]))
        }

        deinit { try? file?.close() }

        private func write(_ data: Data) throws {
            guard !finished, data.count < 10_000_000_000 - byteCount else { throw CocoaError(.fileWriteUnknown) }
            if let file { try file.write(contentsOf: data) }
            else { bytes.append(data) }
            byteCount += data.count
        }

        private func emit(_ id: Int, _ data: Data) throws {
            offsets[id] = byteCount
            try write(Data("\(id) 0 obj\n".utf8))
            try write(data)
            try write(Data("\nendobj\n".utf8))
        }

        package func append(_ data: Data) throws -> String {
            let id = offsets.count
            offsets.append(0)
            try emit(id, data)
            return "\(id) 0 R"
        }

        package func stream(_ data: Data, fields: String = "") throws -> String {
            var object = Data("<< \(fields) /Length \(data.count) >>\nstream\n".utf8)
            object.append(data)
            object.append(Data("\nendstream".utf8))
            return try append(object)
        }

        package func page(box: String, resources: String, commands: Data) throws {
            let content = try stream(commands)
            pages.append(try append(Data("""
                << /Type /Page /Parent 2 0 R /MediaBox [\(box)]
                /Resources \(resources) /Contents \(content) >>
                """.utf8)))
        }

        package func finish() throws -> Data {
            guard !pages.isEmpty, !finished else { throw CocoaError(.fileWriteUnknown) }
            try emit(1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
            try emit(2, Data("<< /Type /Pages /Count \(pages.count) /Kids [\(pages.joined(separator: " "))] >>".utf8))
            let start = byteCount
            var table = "xref\n0 \(offsets.count)\n0000000000 65535 f \n"
            for offset in offsets.dropFirst() { table += String(format: "%010lld 00000 n \n", offset) }
            table += "trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
            try write(Data(table.utf8))
            finished = true
            try file?.close()
            file = nil
            return bytes
        }
    }
}
