import PublicationCore
import Foundation
import os

/// Point and same-document text range selectors used by EPUB reading positions.
/// https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html
public struct EPUBCFI: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public init(index: Int, id: String? = nil) {
            self.index = index
            self.id = id
        }

        public let index: Int
        public var id: String? = nil
    }

    public struct TextAssertion: Equatable, Sendable {
        public init(preceding: String, following: String?) {
            self.preceding = preceding
            self.following = following
        }

        public let preceding: String
        public let following: String?
    }

    public struct Endpoint: Equatable, Sendable {
        public let steps: [Step]
        public let offset: Int?
        public let affinity: TextAffinity?
        public let textAssertion: TextAssertion?

        public init(steps: [Step], offset: Int? = nil, affinity: TextAffinity? = nil, textAssertion: TextAssertion? = nil) {
            self.steps = steps
            self.offset = offset
            self.affinity = affinity
            self.textAssertion = textAssertion
        }
    }

    public let package: [Step]
    public let start: Endpoint
    public let end: Endpoint?

    public init(package: [Step], start: Endpoint, end: Endpoint? = nil) {
        self.package = package
        self.start = start
        self.end = end
    }

    public func matchesPackage(_ steps: [Step]) -> Bool {
        package.count == steps.count && zip(package, steps).allSatisfy { saved, actual in
            saved.index == actual.index && (saved.id == nil || saved.id == actual.id)
        }
    }

    public init?(_ selector: String) {
        guard selector.utf8.count <= 8192, selector.hasPrefix("epubcfi("), selector.hasSuffix(")") else { return nil }
        var scanner = Scanner(bytes: Array(selector.dropFirst(8).dropLast().utf8))
        guard let package = scanner.path(), !package.steps.isEmpty, package.offset == nil,
              scanner.consume("!"), let common = scanner.path() else { return nil }
        self.package = package.steps
        if scanner.atEnd {
            guard !common.steps.isEmpty else { return nil }
            start = common
            end = nil
            return
        }
        guard common.offset == nil, common.affinity == nil, scanner.consume(","), let lower = scanner.path(),
              scanner.consume(","), let upper = scanner.path(), scanner.atEnd else { return nil }
        guard let start = Self.join(common, lower), let end = Self.join(common, upper) else { return nil }
        self.start = start
        self.end = end
    }

    public var selector: String {
        let root = Self.serialize(package)
        guard let end else { return "epubcfi(\(root)!\(Self.serialize(start)))" }
        var shared = 0
        // Keep the terminal step on both sides so older readers can decode both offsets.
        while shared + 1 < min(start.steps.count, end.steps.count), start.steps[shared] == end.steps[shared] {
            shared += 1
        }
        let common = Self.serialize(Array(start.steps.prefix(shared)))
        let lower = Endpoint(steps: Array(start.steps.dropFirst(shared)), offset: start.offset, affinity: start.affinity,
                             textAssertion: start.textAssertion)
        let upper = Endpoint(steps: Array(end.steps.dropFirst(shared)), offset: end.offset, affinity: end.affinity,
                             textAssertion: end.textAssertion)
        return "epubcfi(\(root)!\(common),\(Self.serialize(lower)),\(Self.serialize(upper)))"
    }

    private static func join(_ prefix: Endpoint, _ tail: Endpoint) -> Endpoint? {
        let steps = prefix.steps + tail.steps
        guard !steps.isEmpty, steps.count <= Scanner.depthLimit,
              tail.offset == nil || steps.last?.index.isMultiple(of: 2) == false else { return nil }
        return Endpoint(steps: steps, offset: tail.offset, affinity: tail.affinity, textAssertion: tail.textAssertion)
    }

    private static func serialize(_ steps: [Step]) -> String {
        steps.map { step in
            let assertion = step.id.map { "[\(escape($0))]" } ?? ""
            return "/\(step.index)\(assertion)"
        }.joined()
    }

    private static func serialize(_ endpoint: Endpoint) -> String {
        let offset = endpoint.offset.map { ":\($0)" } ?? ""
        let side = endpoint.affinity.map { $0 == .before ? ";s=b" : ";s=a" } ?? ""
        if let last = endpoint.steps.last, let id = last.id, !side.isEmpty, endpoint.offset == nil {
            let prefix = serialize(Array(endpoint.steps.dropLast()))
            return "\(prefix)/\(last.index)[\(escape(id))\(side)]"
        }
        let assertion = endpoint.textAssertion.map { escape($0.preceding) + ($0.following.map { "," + escape($0) } ?? "") } ?? ""
        let brackets = assertion.isEmpty && side.isEmpty ? "" : "[\(assertion)\(side)]"
        return serialize(endpoint.steps) + offset + brackets
    }

    private static func escape(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            if "^[](),;=".unicodeScalars.contains(scalar) { result.append("^") }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// XML character data in document order, before rendered block breaks or alternative text are inserted.
    public struct SourceText: Sendable {
        public final class Loader: Sendable {
            private let cached = OSAllocatedUnfairLock(initialState: Optional<SourceText>.none)
            private let read: @Sendable () throws -> SourceText

            public init(read: @escaping @Sendable () throws -> SourceText) { self.read = read }

            public func source() throws -> SourceText {
                try cached.withLock { source in
                    if let source { return source }
                    let loaded = try read()
                    source = loaded
                    return loaded
                }
            }
        }

        private struct Chunk: Sendable {
            let path: [Int]
            let raw: Range<Int>
        }

        private struct Collapsed: Sendable {
            struct Space: Sendable {
                let raw: Range<Int>
                let index: Int
            }

            let string: String
            let spaces: [Space]

            init(_ value: String) throws {
                var units: [UInt16] = []
                var runs: [Space] = []
                var firstSpace: Int?
                var length = 0
                for (index, unit) in value.utf16.enumerated() {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    length += 1
                    switch unit {
                    case 9, 10, 13, 32:
                        if firstSpace == nil {
                            firstSpace = index
                            units.append(32)
                        }
                    default:
                        if let start = firstSpace, index - start > 1 {
                            runs.append(.init(raw: start..<index, index: units.count - 1))
                        }
                        firstSpace = nil
                        units.append(unit)
                    }
                }
                if let start = firstSpace, length - start > 1 {
                    runs.append(.init(raw: start..<length, index: units.count - 1))
                }
                string = String(decoding: units, as: UTF16.self)
                spaces = runs
            }

            /// At a point inside a whitespace run, both sides include the collapsed space.
            func bounds(at raw: Int) -> (prefixEnd: Int, suffixStart: Int) {
                let index = SourceText.firstIndex(spaces.count) { spaces[$0].raw.lowerBound >= raw }
                guard index > 0 else { return (raw, raw) }
                let run = spaces[index - 1]
                if raw < run.raw.upperBound { return (run.index + 1, run.index) }
                let offset = run.index + 1 + raw - run.raw.upperBound
                return (offset, offset)
            }

            func rawOffset(at index: Int, sharedSpace: Bool, affinity: TextAffinity) -> Int? {
                let next = SourceText.firstIndex(spaces.count) { spaces[$0].index >= index }
                if sharedSpace {
                    guard next < spaces.count, spaces[next].index == index else { return nil }
                    let run = spaces[next].raw
                    return affinity == .before ? run.upperBound - 1 : run.lowerBound + 1
                }
                guard next > 0 else { return index }
                let run = spaces[next - 1]
                return run.raw.upperBound + index - run.index - 1
            }
        }

        private let chunks: [Chunk]
        private let emptyChunks: [[Int]: Int]
        private let text: Collapsed

        public init(_ root: EBookMarkup.Node) throws {
            var chunks: [Chunk] = []
            var emptyChunks: [[Int]: Int] = [:]
            var pieces: [String] = []
            var offset = 0
            func walk(_ node: EBookMarkup.Node, path: [Int]) throws {
                try Task.checkCancellation()
                var step = 1
                var chunkStart = offset
                for content in node.content {
                    switch content {
                    case .element(let child):
                        if chunkStart == offset { emptyChunks[path + [step]] = offset }
                        try walk(child, path: path + [step + 1])
                        step += 2
                        chunkStart = offset
                    case .text(let value) where !value.isEmpty:
                        let end = offset + value.utf16.count
                        chunks.append(.init(path: path + [step], raw: offset..<end))
                        pieces.append(value)
                        offset = end
                    case .text:
                        break
                    }
                }
                if chunkStart == offset { emptyChunks[path + [step]] = offset }
            }
            try walk(root, path: [])
            self.chunks = chunks
            self.emptyChunks = emptyChunks
            text = try Collapsed(pieces.joined())
        }

        public func resolve(_ assertion: TextAssertion, at point: EBookPoint?, affinity: TextAffinity,
                     logicalOffset: (EBookPoint) -> Int?) -> Int? {
            guard let before = try? Collapsed(assertion.preceding).string,
                  let after = try? Collapsed(assertion.following ?? "").string else { return nil }
            let source = text.string as NSString
            if let point, let slot = rawOffset(of: point) {
                let bounds = text.bounds(at: slot.offset)
                if Self.matches(before, in: source, at: bounds.prefixEnd - before.utf16.count),
                   Self.matches(after, in: source, at: bounds.suffixStart) {
                    if slot.isEmpty { return translated(slot.offset, affinity: affinity, logicalOffset: logicalOffset) }
                    return logicalOffset(point)
                }
            }
            // The two assertions can share a collapsed space when the stored point was inside a whitespace run.
            let sharedSpace = before.utf16.last == 32 && after.utf16.first == 32
            let split = before.utf16.count - (sharedSpace ? 1 : 0)
            let needle = before + (sharedSpace ? (after as NSString).substring(from: 1) : after)
            guard !needle.isEmpty else { return nil }
            var start = 0
            var result: Int?
            while start < source.length {
                guard !Task.isCancelled else { return nil }
                let match = source.range(of: needle, options: .literal, range: NSRange(start..<source.length))
                guard match.location != NSNotFound else { break }
                if let raw = text.rawOffset(at: match.location + split, sharedSpace: sharedSpace, affinity: affinity) {
                    guard result == nil else { return nil }
                    result = raw
                }
                start = match.location + 1
            }
            return result.flatMap { translated($0, affinity: affinity, logicalOffset: logicalOffset) }
        }

        private static func matches(_ value: String, in source: NSString, at start: Int) -> Bool {
            let length = value.utf16.count
            guard start >= 0, length <= source.length - start else { return false }
            return length == 0 || source.compare(value, options: .literal,
                range: NSRange(location: start, length: length)) == .orderedSame
        }

        private func rawOffset(of point: EBookPoint) -> (offset: Int, isEmpty: Bool)? {
            if point.offset == 0, let empty = emptyChunks[point.path] { return (empty, true) }
            let index = Self.firstIndex(chunks.count) { !chunks[$0].path.lexicographicallyPrecedes(point.path) }
            guard index < chunks.count, chunks[index].path == point.path,
                  (0...chunks[index].raw.count).contains(point.offset) else { return nil }
            return (chunks[index].raw.lowerBound + point.offset, false)
        }

        private func translated(_ raw: Int, affinity: TextAffinity, logicalOffset: (EBookPoint) -> Int?) -> Int? {
            let index = Self.firstIndex(chunks.count) { chunks[$0].raw.upperBound >= raw }
            guard index < chunks.count else { return nil }
            let left = chunks[index]
            let point = EBookPoint(path: left.path, offset: raw - left.raw.lowerBound)
            guard raw == left.raw.upperBound, index + 1 < chunks.count else { return logicalOffset(point) }
            let next = EBookPoint(path: chunks[index + 1].path, offset: 0)
            return affinity == .before ? logicalOffset(point) ?? logicalOffset(next) : logicalOffset(next) ?? logicalOffset(point)
        }

        private static func firstIndex(_ count: Int, where predicate: (Int) -> Bool) -> Int {
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if predicate(middle) { upper = middle } else { lower = middle + 1 }
            }
            return lower
        }
    }

    private struct Scanner {
        static let depthLimit = 128
        let bytes: [UInt8]
        private var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { index == bytes.count }

        private var byte: UInt8? { atEnd ? nil : bytes[index] }

        mutating func consume(_ target: Unicode.Scalar) -> Bool {
            guard byte == UInt8(exactly: target.value) else { return false }
            index += 1
            return true
        }

        mutating func path() -> Endpoint? {
            var steps: [Step] = []
            var affinity: TextAffinity?
            while consume("/") {
                guard affinity == nil, steps.count < Self.depthLimit, let number = integer() else { return nil }
                var step = Step(index: number)
                if consume("[") {
                    guard let assertion = assertion(), assertion.values.count == 1 else { return nil }
                    step.id = assertion.values.first.flatMap { $0.isEmpty ? nil : $0 }
                    affinity = assertion.affinity
                }
                steps.append(step)
            }
            var offset: Int?
            var textAssertion: TextAssertion?
            if consume(":") {
                guard steps.last?.index.isMultiple(of: 2) != true, let value = integer(), affinity == nil else { return nil }
                offset = value
                if consume("[") {
                    guard let assertion = assertion() else { return nil }
                    affinity = assertion.affinity
                    let preceding = assertion.values[0]
                    let following = assertion.values.dropFirst().first
                    if !preceding.isEmpty || following?.isEmpty == false {
                        textAssertion = TextAssertion(preceding: preceding, following: following)
                    }
                }
            }
            return Endpoint(steps: steps, offset: offset, affinity: affinity, textAssertion: textAssertion)
        }

        private mutating func integer() -> Int? {
            let start = index
            while let byte, (48...57).contains(byte) { index += 1 }
            guard start < index, index - start <= 10 else { return nil }
            return Int(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        private mutating func assertion() -> (values: [String], affinity: TextAffinity?)? {
            var fields: [[UInt8]] = [[]]
            var parameters: [[UInt8]] = []
            while let byte {
                index += 1
                switch byte {
                case UInt8(ascii: "]"):
                    let affinity: TextAffinity?
                    switch parameters.lazy.map({ String(decoding: $0, as: UTF8.self) }).first(where: { $0.hasPrefix("s=") }) {
                    case "s=b": affinity = .before
                    case "s=a": affinity = .after
                    default: affinity = nil
                    }
                    return (fields.map { String(decoding: $0, as: UTF8.self) }, affinity)
                case UInt8(ascii: ";"):
                    parameters.append([])
                case UInt8(ascii: ",") where parameters.isEmpty:
                    guard fields.count == 1 else { return nil }
                    fields.append([])
                case UInt8(ascii: "^"):
                    guard let escaped = self.byte, Self.escapable.contains(escaped) else { return nil }
                    index += 1
                    if parameters.isEmpty { fields[fields.count - 1].append(escaped) }
                    else { parameters[parameters.count - 1].append(escaped) }
                default:
                    if parameters.isEmpty { fields[fields.count - 1].append(byte) }
                    else { parameters[parameters.count - 1].append(byte) }
                }
            }
            return nil
        }

        private static let escapable = Set("^[](),;=".utf8)
    }
}
