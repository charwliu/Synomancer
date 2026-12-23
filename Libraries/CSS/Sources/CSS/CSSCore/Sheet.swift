import Foundation
import GraphicsCore

public enum CSSProfile: Sendable { case xhtml, svg }
public enum CSSOrigin: Sendable { case userAgent, user, author }

public protocol CSSElementTree: Sendable {
    associatedtype ID: Hashable & Sendable
    func name(_ id: ID) -> (namespace: String?, local: String)
    func attribute(_ local: String, namespace: String?, of id: ID) -> String?
    func parent(_ id: ID) -> ID?
    func children(_ id: ID) -> [ID]
    func presentation(_ id: ID) -> [String: String]
}

public enum CSSFontSource: Sendable {
    case local(String)
    case url(reference: String, base: String, format: String?)
}

public struct CSSFontFaceRule: Sendable {
    public let family: String
    public let sources: [CSSFontSource]
    public let descriptors: [String: String]

    init?(_ declarations: [CSSSyntax.Declaration], source: String) {
        var fields: [String: String] = [:]
        for item in declarations where !item.important { fields[item.name] = item.value }
        guard let name = fields["font-family"], let src = fields["src"] else { return nil }
        family = Self.unquote(name[...])
        descriptors = fields
        sources = CSSSyntax.components(src[...], separatedBy: ",").compactMap { item -> CSSFontSource? in
            let part = item.drop(while: CSSSyntax.isCSSWhitespace)
            if part.prefix(6).lowercased() == "local(", let body = Self.argument(part.dropFirst(6)) {
                return .local(body)
            }
            guard let address = CSSSyntax.address(part, quoted: false) else { return nil }
            var format: String?
            if !address.rest.isEmpty {
                guard address.rest.prefix(7).lowercased() == "format(",
                      let value = Self.argument(address.rest.dropFirst(7)) else { return nil }
                format = value
            }
            return .url(reference: address.url, base: source, format: format)
        }
        guard !family.isEmpty, !sources.isEmpty else { return nil }
    }

    private static func argument(_ text: Substring) -> String? {
        guard let end = CSSSyntax.endOfFunction(text),
              text[text.index(after: end)...].allSatisfy(CSSSyntax.isCSSWhitespace) else { return nil }
        let value = unquote(text[..<end])
        return value.isEmpty ? nil : value
    }

    private static func unquote(_ text: Substring) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let (value, rest) = CSSSyntax.quotedCSSString(clean[...]), rest.isEmpty { return value }
        return clean
    }
}

public struct CSSSheet: Sendable {
    struct Rule: Sendable {
        let source: String
        let selectors: [CSSSyntax.Selector]
        let declarations: [CSSSyntax.Declaration]
        let face: CSSFontFaceRule?
        let media: [String]
    }

    private enum Entry: Sendable {
        case include(String, String, Int)
        case rule(Rule)
    }

    private let source: String
    let origin: CSSOrigin
    private var entries: [Entry] = []
    private var messages: [String] = []
    private var byteCount: Int
    private var count = 0
    public var diagnostics: [String] { messages }
    public var imports: [(reference: String, media: String, byteOffset: Int)] {
        entries.compactMap {
            if case let .include(url, query, offset) = $0 { return (url, query, offset) }
            return nil
        }
    }

    public init(_ text: String, source: String, origin: CSSOrigin = .author) throws {
        try Task.checkCancellation()
        self.source = source
        self.origin = origin
        byteCount = text.utf8.count
        guard byteCount <= 2_097_152, source.utf8.count <= 4096 else { throw CSSError.limitExceeded }
        let clean = CSSSyntax.withoutComments(text)
        try Self.checkDepth(clean)
        try read(clean[...], media: [], namespaces: [:])
        try Task.checkCancellation()
    }

    static func checkDepth(_ text: String) throws {
        var quote: Character?
        var depth = 0
        var escaped = false
        for (i, ch) in text.enumerated() {
            if i.isMultiple(of: 4096) { try Task.checkCancellation() }
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if let active = quote {
                if ch == active { quote = nil }
            } else if ch == "'" || ch == "\"" { quote = ch }
            else if "({[".contains(ch) {
                depth += 1
                if depth > 64 { throw CSSError.limitExceeded }
            } else if ")}]".contains(ch) { depth = max(0, depth - 1) }
        }
    }

    private mutating func diagnose(_ offset: Int, _ reason: String) {
        if messages.count < 256 { messages.append("\(source):\(offset): \(reason)") }
    }

    private mutating func read(_ input: Substring, media: [String], namespaces initial: [String: String]) throws {
        guard media.count <= 16 else { throw CSSError.limitExceeded }
        var namespaces = initial
        var canImport = media.isEmpty
        var canDeclare = media.isEmpty
        var rest = input
        while !rest.isEmpty {
            try Task.checkCancellation()
            rest = rest.drop(while: CSSSyntax.isCSSWhitespace)
            if rest.isEmpty { break }
            count += 1
            guard count <= 4096 else { throw CSSError.limitExceeded }
            let offset = input.base.utf8.distance(from: input.base.startIndex, to: rest.startIndex)
            // An unterminated attribute selector must not consume subsequent rule blocks.
            guard let end = CSSSyntax.boundaries(in: rest, for: [";", "{", "}"])
                .first(where: { _ in true }) else { diagnose(offset, "unfinished rule"); break }
            let header = rest[..<end]
            let delimiter = rest[end]
            rest = rest[rest.index(after: end)...]
            let keyword = header.prefix { CSSSyntax.isIdentifierCharacter($0) || $0 == "@" }.lowercased()
            let argument = header.dropFirst(keyword.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if delimiter != "{" {
                if delimiter == ";", keyword == "@charset", offset == 0 { continue }
                if delimiter == ";", keyword == "@import", canImport,
                   let url = CSSSyntax.address(argument[...]) {
                    entries.append(.include(url.url, String(url.rest), offset))
                    continue
                }
                canImport = false
                if delimiter == ";", keyword == "@namespace", canDeclare {
                    var index = argument.startIndex
                    let prefix = CSSSyntax.identifier(argument[...], at: &index)
                    let address = CSSSyntax.address(argument[...])
                    if let uri = address ?? CSSSyntax.address(argument[index...]), uri.rest.isEmpty {
                        namespaces[address == nil ? prefix ?? "" : ""] = uri.url
                        continue
                    }
                }
                diagnose(offset, "invalid or unsupported statement \(header.prefix(64))")
                continue
            }
            canImport = false
            canDeclare = false
            guard let close = CSSSyntax.endOfBlock(rest) else { diagnose(offset, "unfinished block"); break }
            let block = rest[..<close]
            rest = rest[rest.index(after: close)...]
            if keyword == "@media", !argument.isEmpty {
                try read(block, media: media + [argument], namespaces: namespaces)
                continue
            }
            let font = keyword == "@font-face" && argument.isEmpty
            var selectors: [CSSSyntax.Selector] = []
            if !font {
                guard !header.hasPrefix("@") else { diagnose(offset, "unsupported \(keyword.prefix(64))"); continue }
                guard header.utf8.count <= 16_384 else { throw CSSError.limitExceeded }
                guard let list = CSSSyntax.Selector.list(header, namespaces: namespaces, depth: 0), !list.isEmpty else {
                    diagnose(offset, "invalid selector \(header.prefix(64))")
                    continue
                }
                selectors = list
            }
            let declarations = CSSSyntax.declarations(block, offset: offset + header.utf8.count + 1) {
                diagnose($0, "invalid declaration")
            }
            let face = font ? CSSFontFaceRule(declarations, source: source) : nil
            if font && face == nil { diagnose(offset, "invalid font face"); continue }
            if !declarations.isEmpty {
                entries.append(.rule(Rule(source: source, selectors: selectors, declarations: declarations,
                                          face: face, media: media)))
            }
        }
    }

    public func expandingImports(_ resolve: (String, String) throws -> CSSSheet?) throws -> CSSSheet {
        var result = self
        result.entries = []
        result.messages = []
        result.byteCount = 0
        result.count = 0
        var active = Set<String>()
        var imports = 0
        func visit(_ sheet: CSSSheet, _ conditions: [String]) throws {
            try Task.checkCancellation()
            guard active.insert(sheet.source).inserted else { return }
            defer { active.remove(sheet.source) }
            result.byteCount += sheet.byteCount
            result.count += sheet.count
            guard active.count <= 16, result.byteCount <= 8_388_608, result.count <= 16_384 else {
                throw CSSError.limitExceeded
            }
            result.messages += sheet.messages.prefix(256 - result.messages.count)
            for entry in sheet.entries {
                try Task.checkCancellation()
                switch entry {
                case let .include(url, query, offset):
                    imports += 1
                    guard imports <= 256 else { throw CSSError.limitExceeded }
                    guard let child = try resolve(sheet.source, url), !active.contains(child.source) else {
                        if result.messages.count < 256 {
                            result.messages.append("\(sheet.source):\(offset): missing or cyclic import \(url.prefix(128))")
                        }
                        continue
                    }
                    try visit(child, query.isEmpty ? conditions : conditions + [query])
                case let .rule(rule):
                    result.entries.append(.rule(Rule(source: rule.source, selectors: rule.selectors,
                        declarations: rule.declarations, face: rule.face, media: conditions + rule.media)))
                }
            }
        }
        try visit(self, [])
        return result
    }

    @_spi(Parsing) public func visitRules(viewport: Size2D?,
        _ emit: ([CSSSyntax.Selector], [CSSSyntax.Declaration], CSSFontFaceRule?) -> Void) {
        active(.init(viewport: viewport)) { emit($0.selectors, $0.declarations, $0.face) }
    }

    func active(_ media: CSSSyntax.Media, _ emit: (Rule) throws -> Void) rethrows {
        for case let .rule(rule) in entries where rule.media.allSatisfy({ media.matches($0) }) {
            try emit(rule)
        }
    }
}
