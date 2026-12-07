import Foundation

/// Point and same-document text range selectors used by EPUB reading positions.
/// https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html
struct ReaderEPUBCFI: Equatable, Sendable {
    struct Step: Equatable, Sendable {
        let index: Int
        var id: String? = nil
    }

    struct Endpoint: Equatable, Sendable {
        let steps: [Step]
        let offset: Int?
        let affinity: ReaderEPUBAffinity?

        init(steps: [Step], offset: Int? = nil, affinity: ReaderEPUBAffinity? = nil) {
            self.steps = steps
            self.offset = offset
            self.affinity = affinity
        }
    }

    let package: [Step]
    let start: Endpoint
    let end: Endpoint?

    init(package: [Step], start: Endpoint, end: Endpoint? = nil) {
        self.package = package
        self.start = start
        self.end = end
    }

    func matchesPackage(_ steps: [Step]) -> Bool {
        package.count == steps.count && zip(package, steps).allSatisfy { saved, actual in
            saved.index == actual.index && (saved.id == nil || saved.id == actual.id)
        }
    }

    init?(_ selector: String) {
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

    var selector: String {
        let root = Self.serialize(package)
        guard let end else { return "epubcfi(\(root)!\(Self.serialize(start)))" }
        var shared = 0
        // Keep the terminal step on both sides so older readers can decode both offsets.
        while shared + 1 < min(start.steps.count, end.steps.count), start.steps[shared] == end.steps[shared] {
            shared += 1
        }
        let common = Self.serialize(Array(start.steps.prefix(shared)))
        let lower = Endpoint(steps: Array(start.steps.dropFirst(shared)), offset: start.offset, affinity: start.affinity)
        let upper = Endpoint(steps: Array(end.steps.dropFirst(shared)), offset: end.offset, affinity: end.affinity)
        return "epubcfi(\(root)!\(common),\(Self.serialize(lower)),\(Self.serialize(upper)))"
    }

    private static func join(_ prefix: Endpoint, _ tail: Endpoint) -> Endpoint? {
        let steps = prefix.steps + tail.steps
        guard !steps.isEmpty, steps.count <= Scanner.depthLimit,
              tail.offset == nil || steps.last?.index.isMultiple(of: 2) == false else { return nil }
        return Endpoint(steps: steps, offset: tail.offset, affinity: tail.affinity)
    }

    private static func serialize(_ steps: [Step]) -> String {
        steps.map { step in
            let assertion = step.id.map { "[\(escape($0))]" } ?? ""
            return "/\(step.index)\(assertion)"
        }.joined()
    }

    private static func serialize(_ endpoint: Endpoint) -> String {
        let offset = endpoint.offset.map { ":\($0)" } ?? ""
        let side = endpoint.affinity.map { $0 == .before ? "[;s=b]" : "[;s=a]" } ?? ""
        if let last = endpoint.steps.last, let id = last.id, !side.isEmpty, endpoint.offset == nil {
            let prefix = serialize(Array(endpoint.steps.dropLast()))
            return "\(prefix)/\(last.index)[\(escape(id));s=\(endpoint.affinity == .before ? "b" : "a")]"
        }
        return serialize(endpoint.steps) + offset + side
    }

    private static func escape(_ id: String) -> String {
        var result = ""
        for character in id {
            if "^[](),;=".contains(character) { result += "^" }
            result.append(character)
        }
        return result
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
            var affinity: ReaderEPUBAffinity?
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
            if consume(":") {
                guard steps.last?.index.isMultiple(of: 2) != true, let value = integer(), affinity == nil else { return nil }
                offset = value
                if consume("[") {
                    guard let assertion = assertion() else { return nil }
                    affinity = assertion.affinity
                }
            }
            return Endpoint(steps: steps, offset: offset, affinity: affinity)
        }

        private mutating func integer() -> Int? {
            let start = index
            while let byte, (48...57).contains(byte) { index += 1 }
            guard start < index, index - start <= 10 else { return nil }
            return Int(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        private mutating func assertion() -> (values: [String], affinity: ReaderEPUBAffinity?)? {
            var fields: [[UInt8]] = [[]]
            var parameters: [[UInt8]] = []
            while let byte {
                index += 1
                switch byte {
                case UInt8(ascii: "]"):
                    let affinity: ReaderEPUBAffinity?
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
