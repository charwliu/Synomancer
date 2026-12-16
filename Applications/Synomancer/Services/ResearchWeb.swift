#if os(macOS)
import Foundation
import ResearchHTTP

enum ResearchWeb {
    struct Page: Sendable {
        let url: URL
        let fetched: Date
        let text: String
    }

    static func publicURL(_ raw: String) throws -> URL {
        let bad = ResearchFailure("仅允许公开 HTTPS 域名、默认端口和不含凭据的地址。")
        guard raw.utf8.count <= 2048, !raw.contains("\\"), !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              let host = c.host?.lowercased(), host.utf8.count <= 253,
              host.contains("."), host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              let suffix = host.split(separator: ".").last, suffix.allSatisfy(\.isLetter),
              !["localhost","local","internal","home","lan","invalid","test","onion"].contains(String(suffix)),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  (1...63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
              }) else { throw bad }
        c.scheme = "https"
        c.host = host
        c.port = nil
        c.fragment = nil
        guard let url = c.url, url.absoluteString.hasPrefix("https://" + host),
              let decoded = url.absoluteString.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !sensitive(decoded),
              !(c.queryItems ?? []).contains(where: { ["token","key","access_token","api_key","password","signature","auth"].contains($0.name.lowercased()) })
        else { throw bad }
        return url
    }

    static func sensitive(_ value: String) -> Bool {
        value.range(of: #"(?i)(?:sk-[a-z0-9_-]{12,}|-----BEGIN [^-]*PRIVATE KEY|bearer\s+\S+|(?:api[_-]?key|password|secret|access_token|authorization)["']?\s*[:=]\s*\S+|(?:^|[/"'\s])\.env\b)"#,
                    options: .regularExpression) != nil
    }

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
        guard !text.isEmpty else { throw ResearchFailure("没有可读的静态正文。") }
        return Page(url: url, fetched: Date(), text: text)
    }

    static func searchResults(_ response: String) throws -> [URL] {
        guard let rows = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [Any],
              rows.count == 4, let urls = rows[3] as? [String] else { throw ResearchFailure("检索响应无效。") }
        return urls.prefix(8).compactMap { try? publicURL($0) }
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
#endif
