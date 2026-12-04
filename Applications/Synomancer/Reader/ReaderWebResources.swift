import Foundation
import WebKit

@MainActor
final class ReaderWebResources: NSObject, WKURLSchemeHandler {
    static let page = URL(string: "synoreader://reader/index.html")!

    static func configuration(file: URL, size: Int64, readingLease: ReaderReadingLease? = nil)
        -> WKWebViewConfiguration? {
        guard let runtime = Bundle.main.url(forResource: "ReaderRuntime", withExtension: "bundle") else { return nil }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(ReaderWebResources(file: file, size: size, runtime: runtime, readingLease: readingLease),
                                          forURLScheme: "synoreader")
        return configuration
    }

    private let file: URL
    private let size: Int64
    private let runtime: URL
    private let readingLease: ReaderReadingLease?
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    private init(file: URL, size: Int64, runtime: URL, readingLease: ReaderReadingLease?) {
        self.file = file
        self.size = size
        self.runtime = runtime
        self.readingLease = readingLease
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, url.scheme == "synoreader", url.host == "reader",
              urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let path = url.path
        let range = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        let file = self.file
        let runtime = self.runtime
        let size = self.size
        let readingLease = self.readingLease
        tasks[id] = Task {
            do {
                let value = try await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime(readingLease) {} }
                    return try Self.resource(path: path, range: range, file: file, size: size, runtime: runtime)
                }.value
                guard !Task.isCancelled, tasks[id] != nil else { return }
                guard let response = HTTPURLResponse(
                    url: url, statusCode: value.status, httpVersion: "HTTP/1.1", headerFields: value.headers
                ) else { throw URLError(.badServerResponse) }
                urlSchemeTask.didReceive(response)
                guard tasks[id] != nil else { return }
                urlSchemeTask.didReceive(value.data)
                guard tasks.removeValue(forKey: id) != nil else { return }
                urlSchemeTask.didFinish()
            } catch {
                guard !Task.isCancelled else { return }
                tasks[id] = nil
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    private struct Resource: Sendable {
        let data: Data
        let status: Int
        let headers: [String: String]
    }

    private nonisolated static func resource(path: String, range: String?, file: URL, size: Int64, runtime: URL)
        throws -> Resource {
        var headers = ["Access-Control-Allow-Origin": "*", "Cache-Control": "no-store",
                       "X-Content-Type-Options": "nosniff"]
        if path == "/book" {
            let components = range?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard range?.hasPrefix("bytes=") == true, let components, components.count == 2,
                  let start = Int64(components[0]), let end = Int64(components[1]),
                  start >= 0, start <= end, end < size, end - start < 48 * 1024 * 1024
            else { throw URLError(.badServerResponse) }
            let length = Int(end - start + 1)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            let data = try handle.read(upToCount: length) ?? Data()
            guard data.count == length else { throw URLError(.cannotDecodeRawData) }
            headers["Content-Type"] = "application/octet-stream"
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
            headers["Accept-Ranges"] = "bytes"
            headers["Content-Length"] = String(length)
            return Resource(data: data, status: 206, headers: headers)
        }
        let files = [
            "/index.html", "/synomancer-reader.js", "/epub.js", "/epubcfi.js", "/fixed-layout.js", "/mobi.js",
            "/overlayer.js", "/paginator.js", "/progress.js", "/reader-anchors.js", "/reader-search-text.js", "/search.js",
            "/text-walker.js", "/view.js",
            "/vendor/fflate.js", "/vendor/zip.js",
        ]
        guard files.contains(path) else { throw URLError(.fileDoesNotExist) }
        let data = try Data(contentsOf: runtime.appending(path: String(path.dropFirst())))
        headers["Content-Type"] = path == "/index.html" ? "text/html; charset=utf-8" : "text/javascript; charset=utf-8"
        headers["Content-Length"] = String(data.count)
        return Resource(data: data, status: 200, headers: headers)
    }
}
