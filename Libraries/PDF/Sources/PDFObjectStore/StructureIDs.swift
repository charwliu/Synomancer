import Foundation

/// Index the reachable elements, not the old name tree. A pruned tree must
/// never pull discarded pages back into a standalone export through /IDTree.
struct StructureIDs {
    typealias Ref = PDFObjectReference
    struct Entry {
        let token: Data
        let element: Ref
    }
    private(set) var entries = [Data: Entry]()
    private var suffix = 0
    private var bytes = 0

    mutating func register(_ id: PDFValue, element: Ref) throws {
        let key = try id.stringBytes()
        guard entries[key] == nil else { throw PDFObjectError.invalid }
        try add(key, token: id.raw, element: element)
    }

    mutating func add(_ key: Data, token: Data, element: Ref) throws {
        bytes += token.count
        guard bytes <= 32 << 20, entries.count < 250_000 else { throw PDFObjectError.limit }
        entries[key] = Entry(token: token, element: element)
    }

    mutating func fresh(for element: Ref, excluding incoming: StructureIDs? = nil) throws -> Data {
        while true {
            let name = "Synomancer-Struct-\(suffix)"
            suffix += 1
            let key = Data(name.utf8)
            guard entries[key] == nil, incoming?.entries[key] == nil else { continue }
            let token = Data("(\(name))".utf8)
            try add(key, token: token, element: element)
            return token
        }
    }

    func write(to store: PDFObjectStore) throws -> Data {
        let sorted = entries.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        var children = Data("<< /Kids [".utf8)
        for start in stride(from: 0, to: sorted.count, by: 128) {
            try Task.checkCancellation()
            let end = min(start + 128, sorted.count)
            let leaf = try store.allocate()
            var data = Data("<< /Names [".utf8)
            for (_, item) in sorted[start..<end] {
                data.append(item.token)
                data.append(Data(" \(item.element.token) ".utf8))
            }
            data.append(93)
            if sorted.count > 128 {
                data.append(Data(" /Limits [".utf8))
                data.append(sorted[start].value.token)
                data.append(32)
                data.append(sorted[end - 1].value.token)
                data.append(93)
            }
            data.append(Data(" >>".utf8))
            try store.replace(leaf, with: data)
            if sorted.count <= 128 { return Data(leaf.token.utf8) }
            children.append(Data("\(leaf.token) ".utf8))
        }
        children.append(Data("] >>".utf8))
        return sorted.isEmpty ? Data("<< /Names [] >>".utf8) : children
    }
}
