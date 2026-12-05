import Foundation
import JavaScriptCore
#if os(macOS)
import AppKit
typealias ReaderCodeColor = NSColor
#else
import UIKit
typealias ReaderCodeColor = UIColor
#endif

extension ReaderCodeToken.Kind {
    @MainActor
    var foreground: ReaderCodeColor {
        switch self {
        case .keyword: .systemPurple
        case .string, .deletion: .systemRed
        case .number: .systemOrange
        case .comment:
            #if os(macOS)
            .secondaryLabelColor
            #else
            .secondaryLabel
            #endif
        case .type: .systemTeal
        case .name: .systemBlue
        case .meta: .systemIndigo
        case .addition: .systemGreen
        }
    }
}

/// Keeps JavaScriptCore and its grammar cache off the text views' main actor.
actor ReaderCodeHighlighter {
    struct SourceColors: Sendable {
        let codeRanges: [Range<Int>]
        let tokens: [ReaderCodeToken]
    }

    static let shared = ReaderCodeHighlighter()

    private final class CachedTokens: NSObject {
        let tokens: [ReaderCodeToken]

        init(_ tokens: [ReaderCodeToken]) { self.tokens = tokens }
    }

    private let resources: URL?
    private let cache = NSCache<NSString, CachedTokens>()
    private lazy var tokenizer = loadTokenizer()

    init(resources: URL? = Bundle.main.url(forResource: "ReaderCodeSyntax", withExtension: "bundle")) {
        self.resources = resources
        cache.totalCostLimit = 2 * 1024 * 1024
    }

    func colors(for snippets: [ReaderCodeSnippet]) -> [ReaderCodeSnippet: [ReaderCodeToken]] {
        var result: [ReaderCodeSnippet: [ReaderCodeToken]] = [:]
        for snippet in snippets where result[snippet] == nil {
            guard !Task.isCancelled else { break }
            result[snippet] = tokens(for: snippet)
        }
        return result
    }

    func colors(inMarkdown source: String) -> SourceColors {
        let document = ReaderMarkdownDocument(source)
        var codeRanges: [Range<Int>] = []
        var styled: [ReaderCodeToken] = []
        for code in document.blocks.compactMap(\.code) {
            guard !Task.isCancelled else { break }
            codeRanges.append(contentsOf: code.lines.map(\.source))
            if let snippet = code.snippet { styled.append(contentsOf: code.sourceTokens(for: tokens(for: snippet))) }
        }
        return SourceColors(codeRanges: codeRanges, tokens: styled)
    }

    private func loadTokenizer() -> JSValue? {
        guard let resources, let context = JSContext() else { return nil }
        for name in ["highlight.js", "tokens.js"] {
            let url = resources.appending(path: name)
            guard let script = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            context.evaluateScript(script, withSourceURL: url)
            guard context.exception == nil else { return nil }
        }
        return context.objectForKeyedSubscript("readerCodeTokens")
    }

    private func tokens(for snippet: ReaderCodeSnippet) -> [ReaderCodeToken] {
        let key = "\(snippet.language):\(snippet.source.base64EncodedString())" as NSString
        if let cached = cache.object(forKey: key) { return cached.tokens }
        let text = String(decoding: snippet.source, as: UTF8.self)
        let length = text.utf16.count
        guard let tokenizer else { return [] }
        tokenizer.context.exception = nil
        let ranges = tokenizer.call(withArguments: [text, snippet.language])?.toArray() as? [[Int]] ?? []
        let tokens = ranges.compactMap { range -> ReaderCodeToken? in
            guard range.count == 3, range[0] >= 0, range[0] < length,
                  range[1] > 0, range[1] <= length - range[0],
                  let kind = ReaderCodeToken.Kind(rawValue: range[2]) else { return nil }
            return ReaderCodeToken(range: range[0]..<(range[0] + range[1]), kind: kind)
        }
        cache.setObject(CachedTokens(tokens), forKey: key, cost: key.length * 2 + tokens.count * 24)
        return tokens
    }
}
