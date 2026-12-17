import Foundation
import Network
import Security
#if os(macOS)
import ResearchHTTP
#endif

enum ResearchWeb {
    struct Page: Sendable {
        let url: URL
        let fetched: Date
        let text: String
    }

    static func publicURL(_ raw: String) throws -> URL {
        do { return try ReaderWebSnapshot.publicURL(raw) }
        catch { throw ResearchFailure(error.localizedDescription) }
    }

    static func sensitive(_ value: String) -> Bool { ReaderWebSnapshot.sensitive(value) }

    static func searchURL(_ query: String) throws -> URL {
        guard ResearchRun.valid(query, 256), !sensitive(query) else { throw ResearchFailure("请检查检索词，最多 256 字节。") }
        var components = URLComponents(string: "https://zh.wikipedia.org/w/api.php")!
        components.queryItems = [URLQueryItem(name: "action", value: "opensearch"),
                                 URLQueryItem(name: "search", value: query),
                                 URLQueryItem(name: "limit", value: "8"), URLQueryItem(name: "format", value: "json")]
        return try publicURL(components.string ?? "")
    }

    static func fetch(_ approved: URL, search: Bool) async throws -> Page {
        let url = try publicURL(approved.absoluteString)
        guard approved == url else { throw ResearchFailure("地址已变化，请重新确认。") }
        try Task.checkCancellation()
        #if os(macOS)
        var bytes = [UInt8](repeating: 0, count: 2 * 1024 * 1024)
        let (status, length) = bytes.withUnsafeMutableBufferPointer { buffer in
            var request = ResearchTransfer(output: buffer.baseAddress, capacity: buffer.count, length: 0,
                                           blocked: 0, cancelled: { Task.isCancelled ? 1 : 0 })
            return (research_fetch(url.absoluteString, &request, search ? 1 : 0), request.length)
        }
        try Task.checkCancellation()
        switch status {
        case 200, 1000: break
        case 300...399: throw ResearchFailure("网页要求重定向，未跟随。请核对最终地址并重新授权。")
        case -2: throw ResearchFailure("已阻止非公开网络地址。")
        case -3: throw ResearchFailure("不支持此响应类型。")
        default: throw ResearchFailure("无法读取资料，网络错误、超过 2 MiB 或 HTTP 状态异常（\(status)）。")
        }
        guard let raw = String(bytes: bytes.prefix(length), encoding: .utf8) else { throw ResearchFailure("仅支持 UTF-8 正文。") }
        let text = search || status == 1000 ? raw : staticText(raw)
        #else
        guard !search else { throw ResearchFailure("此设备仅支持获取指定网页。") }
        let text = try await SnapshotHTTP.fetch(url)
        #endif
        guard !text.isEmpty else { throw ResearchFailure("没有可读的静态正文。") }
        return Page(url: url, fetched: Date(), text: text)
    }

    static func searchResults(_ response: String) throws -> [URL] {
        guard let rows = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [Any],
              rows.count == 4, let urls = rows[3] as? [String] else { throw ResearchFailure("检索响应无效。") }
        return urls.prefix(8).compactMap { try? publicURL($0) }
    }

    // One explicit approval covers one query and at most two same-site article reads.
    static func supplement(_ query: String,
                           load: @Sendable (URL, Bool) async throws -> Page = { try await fetch($0, search: $1) }) async throws -> [ResearchRun.Source] {
        let results = try await load(searchURL(query), true)
        var visited = Set<URL>()
        var items = [ResearchRun.Source]()
        for url in try searchResults(results.text) {
            guard url.host == "zh.wikipedia.org", url.path.hasPrefix("/wiki/"),
                  url.query == nil, url.fragment == nil, visited.insert(url).inserted else { continue }
            try Task.checkCancellation()
            guard visited.count <= 2 else { break }
            let page = try await load(url, false)
            guard page.url == url, !sensitive(page.text) else { continue }
            let match = page.text.range(of: query, options: .caseInsensitive)?.lowerBound ?? page.text.startIndex
            let start = page.text.index(match, offsetBy: -600, limitedBy: page.text.startIndex) ?? page.text.startIndex
            let snippet = String(page.text[start...].prefix(4000))
            let origin = ResearchRun.WebOrigin(url: url, fetched: page.fetched,
                pageDigest: ResearchRun.digest(Data(page.text.utf8)), offset: page.text[..<start].utf8.count)
            items.append(.init(title: "中文维基百科 · " + url.lastPathComponent, text: snippet, web: origin))
        }
        return items
    }

    // Text only. No WebView, scripts, XML entities, images or linked resources.
    static func staticText(_ html: String) -> String {
        var output = "", hidden: String?
        var remaining = html[...]
        while let start = remaining.firstIndex(of: "<") {
            if hidden == nil { output += remaining[..<start] }
            remaining = remaining[remaining.index(after: start)...]
            guard let end = remaining.firstIndex(of: ">") else { break }
            let name = remaining[..<end].prefix(32).prefix { !$0.isWhitespace }.lowercased()
            remaining = remaining[remaining.index(after: end)...]
            if let current = hidden {
                if name == "/" + current || (current == "head" && name == "body") { hidden = nil }
            } else if ["script","style","head","noscript","svg","template"].contains(name) {
                hidden = name
            } else if ["p","/p","br","br/","div","li","h1","h2","h3","tr"].contains(name) { output += "\n" }
        }
        if hidden == nil { output += remaining }
        for (entity, text) in [("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            output = output.replacingOccurrences(of: entity, with: text)
        }
        return output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
// iPad has no system libcurl. Pin the checked address, keeping the DNS name for TLS and Host.
enum SnapshotHTTP {
    static let limit = 2 * 1024 * 1024
    static let malformed = ResearchFailure("网页响应不完整、格式不支持或超过 2 MiB。")

    static func allowed(_ ip: UInt32) -> Bool {
        let first = ip >> 24, pair = ip >> 16
        return first != 0 && first != 10 && first != 127 && first < 224 &&
            ip >> 22 != 0x191 && pair != 0xa9fe && ip >> 20 != 0xac1 &&
            ![0xc00000, 0xc00002, 0xc05863, 0xc63364, 0xcb0071].contains(ip >> 8) &&
            ![0xc0a8, 0xc612, 0xc613].contains(pair)
    }

    static func decode(_ bytes: Data) throws -> String {
        guard let separator = bytes.range(of: Data("\r\n\r\n".utf8)), separator.lowerBound <= 32768,
              let header = String(data: bytes[..<separator.lowerBound], encoding: .utf8) else { throw malformed }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        guard status.count >= 2, ["HTTP/1.0","HTTP/1.1"].contains(status[0]), let code = Int(status[1]) else { throw malformed }
        guard code == 200 else { throw ResearchFailure("HTTP \(code)，未跟随重定向。请核对网址。") }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let split = line.firstIndex(of: ":") else { throw malformed }
            let key = line[..<split].lowercased()
            guard ["content-type","content-length","transfer-encoding","content-encoding"].contains(key) else { continue }
            guard fields[key] == nil else { throw malformed }
            fields[key] = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces).lowercased()
        }
        // Request HTTP/1.0 with identity encoding. Never accept an ambiguous or partial body.
        let body = bytes[separator.upperBound...]
        guard fields["transfer-encoding"] == nil, (fields["content-encoding"] ?? "identity") == "identity",
              fields["content-length"].map({ Int($0) == body.count }) ?? true,
              body.count <= limit, let raw = String(data: body, encoding: .utf8) else { throw malformed }
        switch fields["content-type"]?.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) {
        case "text/plain": return raw
        case "text/html": return ResearchWeb.staticText(raw)
        default: throw ResearchFailure("仅支持 UTF-8 静态 HTML 和纯文本。")
        }
    }

    private static func resolve(_ host: String) throws -> IPv4Address {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else {
            throw ResearchFailure("无法解析公开网页地址。")
        }
        defer { freeaddrinfo(first) }
        var cursor = list
        while let item = cursor?.pointee {
            if item.ai_family == AF_INET, let addr = item.ai_addr {
                var ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if allowed(UInt32(bigEndian: ip)), let address = withUnsafeBytes(of: &ip, { IPv4Address(Data($0)) }) {
                    return address
                }
            }
            cursor = item.ai_next
        }
        throw ResearchFailure("已阻止非公开地址或没有可用的公开 IPv4 地址。")
    }

    static func fetch(_ url: URL) async throws -> String {
        guard try ReaderWebSnapshot.publicURL(url.absoluteString) == url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host else { throw malformed }
        let path = (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath) +
            (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        let request = Data("GET \(path) HTTP/1.0\r\nHost: \(host)\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n".utf8)
        let (stream, sink) = AsyncThrowingStream<Data, Error>.makeStream()
        let deadline = Task {
            try await Task.sleep(for: .seconds(20))
            sink.finish(throwing: ResearchFailure("网页获取超时，请重试。"))
        }
        let worker = Task.detached {
            do {
                let address = try resolve(host)
                try Task.checkCancellation()
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
                let tcp = NWProtocolTCP.Options()
                tcp.connectionTimeout = 8
                let connection = NWConnection(host: .ipv4(address), port: .https, using: .init(tls: tls, tcp: tcp))
                defer { connection.cancel() }
                try await withTaskCancellationHandler {
                    connection.start(queue: .global(qos: .utility))
                    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                        connection.send(content: request, completion: .contentProcessed { error in
                            if let error { done.resume(throwing: error) } else { done.resume() }
                        })
                    }
                    var response = Data()
                    while true {
                        try Task.checkCancellation()
                        let (data, end): (Data, Bool) = try await withCheckedThrowingContinuation { done in
                            connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, end, error in
                                if let error { done.resume(throwing: error) }
                                else { done.resume(returning: (data ?? Data(), end)) }
                            }
                        }
                        response.append(data)
                        guard response.count <= limit + 32772 else { throw malformed }
                        if end { break }
                    }
                    sink.yield(response)
                    sink.finish()
                } onCancel: { connection.cancel() }
            } catch { sink.finish(throwing: error) }
        }
        defer { deadline.cancel(); worker.cancel() }
        for try await response in stream {
            try Task.checkCancellation()
            return try decode(response)
        }
        throw CancellationError()
    }
}
