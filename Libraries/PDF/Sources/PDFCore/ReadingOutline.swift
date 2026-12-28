import CoreGraphics
import Foundation

public struct PDFOutlineEntry: Identifiable, Sendable, Equatable {
    public let id: Int
    public let level: Int
    public let title: String
    public let link: PDFReadingLink?
    public let destinationPoint: CGPoint?
}

extension PDFReadingSnapshot {
    /// Names in a destination name tree are binary keys, including embedded zeroes.
    private func keyBytes(_ value: CGPDFStringRef) -> Data? {
        let length = CGPDFStringGetLength(value)
        guard length <= 4096, let bytes = CGPDFStringGetBytePtr(value) else { return nil }
        return Data(bytes: bytes, count: length)
    }

    private func nameTree(_ root: Dict) -> [Data: List] {
        var stack = [root]
        var seen = Set<Dict>()
        var result = [Data: List]()
        var budget = 100_000
        var bytes = 8 << 20
        while let node = stack.popLast() {
            guard !Task.isCancelled, seen.insert(node).inserted else { return [:] }
            if let children = list(node, "Kids") {
                let count = CGPDFArrayGetCount(children)
                guard count <= budget else { return [:] }
                budget -= count
                for i in 0..<count {
                    var child: Dict?
                    guard CGPDFArrayGetDictionary(children, i, &child), let child else { return [:] }
                    stack.append(child)
                }
            }
            if let pairs = list(node, "Names") {
                let count = CGPDFArrayGetCount(pairs)
                guard count % 2 == 0, count / 2 <= budget else { return [:] }
                budget -= count / 2
                for i in stride(from: 0, to: count, by: 2) {
                    var key: CGPDFStringRef?
                    guard CGPDFArrayGetString(pairs, i, &key), let key, let data = keyBytes(key) else { return [:] }
                    bytes -= data.count
                    guard bytes >= 0, result[data] == nil else { return [:] }
                    var array: List?
                    var wrapper: Dict?
                    if CGPDFArrayGetArray(pairs, i + 1, &array) {
                        result[data] = array
                    } else if CGPDFArrayGetDictionary(pairs, i + 1, &wrapper), let wrapper {
                        result[data] = list(wrapper, "D")
                    }
                }
            }
        }
        return result
    }

    func destination(_ source: Dict, _ key: String) -> List? {
        if let direct = list(source, key) { return direct }
        guard let catalog = document.catalog else { return nil }
        if let name = name(source, key), let dests = dict(catalog, "Dests") {
            if let wrapped = dict(dests, name) { return list(wrapped, "D") }
            return list(dests, name)
        }
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(source, key, &string), let string, let data = keyBytes(string),
            let names = dict(catalog, "Names"), let root = dict(names, "Dests") else { return nil }
        if namedTargets == nil { namedTargets = nameTree(root) }
        return namedTargets?[data]
    }

    func outline(visit: ((Dict, Int, ResolvedTarget?) throws -> Void)? = nil) throws -> [PDFOutlineEntry] {
        guard let catalog = document.catalog, let tree = dict(catalog, "Outlines"),
            let first = dict(tree, "First") else { return [] }
        var result = [PDFOutlineEntry]()
        var pending = [(first, 0)]
        var visited = Set<Dict>()
        var budget = 8 << 20
        while let (node, level) = pending.popLast() {
            try Task.checkCancellation()
            guard level < 128, visited.count < 50_000, visited.insert(node).inserted,
                let title = string(node, "Title", limit: 16_384) else { throw PDFUnsupported("outline tree") }
            budget -= title.utf8.count
            guard budget >= 0 else { throw PDFUnsupported("outline titles") }
            let destination = target(node)
            try visit?(node, level, destination)
            result.append(.init(id: result.count, level: level, title: title, link: destination?.link,
                                destinationPoint: destination?.point))
            if let next = dict(node, "Next") { pending.append((next, level)) }
            if let child = dict(node, "First") { pending.append((child, level + 1)) }
        }
        try Task.checkCancellation()
        return result
    }
}

extension PDFReadingDocument {
    public func outline() throws -> [PDFOutlineEntry] { try snapshot.outline() }
}
