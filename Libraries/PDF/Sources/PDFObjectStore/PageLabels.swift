import Foundation

extension PDFObjectStore {
    /// Carry the author's numbering with each source page. Split a range
    /// whenever the next source index is discontinuous. Keep raw prefix strings.
    package func reorderLabels(_ order: [PDFObjectReference], duplicateOf: Int?) throws {
        guard let root = trailer["Root"], let id = root.reference else { throw PDFObjectError.invalid }
        let catalog = try dictionary(root)
        guard let tree = try labelTree(catalog, order: order, duplicateOf: duplicateOf) else { return }
        try replace(id, with: Self.encode(catalog, replacing: ["PageLabels": tree]))
    }

    func labelTree(_ catalog: PDFDictionary, order: [Ref], duplicateOf: Int?) throws -> Data? {
        guard let labels = catalog["PageLabels"] else { return nil }
        var ranges = [Int: PDFDictionary]()
        var seen = Set<Ref>()
        var remaining = 100_000
        func visit(_ value: PDFValue, depth: Int) throws {
            try Task.checkCancellation()
            remaining -= 1
            guard depth < 64, remaining >= 0 else { throw PDFObjectError.limit }
            if let ref = value.reference, !seen.insert(ref).inserted { throw PDFObjectError.invalid }
            let fields = try dictionary(value)
            if let kids = fields["Kids"] {
                guard fields["Nums"] == nil, let nodes = try resolve(kids).array else { throw PDFObjectError.invalid }
                for child in nodes { try visit(child, depth: depth + 1) }
                return
            }
            guard let nums = fields["Nums"], let list = try resolve(nums).array, list.count % 2 == 0 else {
                throw PDFObjectError.invalid
            }
            for i in stride(from: 0, to: list.count, by: 2) {
                guard let index = list[i].integer, pages.indices.contains(index), ranges[index] == nil else {
                    throw PDFObjectError.invalid
                }
                let rule = try dictionary(list[i+1])
                if let style = rule["S"] {
                    guard let tag = style.name, ["D","R","r","A","a"].contains(tag),
                        rule["St"] == nil || (rule["St"]?.integer ?? 0) > 0 else { throw PDFObjectError.unsupported }
                }
                ranges[index] = rule
            }
        }
        try visit(labels, depth: 0)
        guard ranges[0] != nil else { throw PDFObjectError.invalid }
        var start = 0
        let starts = pages.indices.map { index in
            if ranges[index] != nil { start = index }
            return start
        }
        let source = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($0.element, $0.offset) })
        var entries = [(Int, Data)]()
        var previous: Int?
        var budget = 16 << 20
        for (destination, ref) in order.enumerated() {
            let index = source[ref] ?? duplicateOf
            defer { previous = index }
            let bytes: Data
            if let index {
                if let previous, index == previous + 1, ranges[index] == nil { continue }
                let first = starts[index]
                guard let rule = ranges[first] else { throw PDFObjectError.invalid }
                var patch = [String: Data]()
                if rule["S"] != nil {
                    let (n, overflow) = (rule["St"]?.integer ?? 1).addingReportingOverflow(index - first)
                    guard !overflow else { throw PDFObjectError.limit }
                    patch["St"] = Data(String(n).utf8)
                }
                bytes = try Self.encode(rule, replacing: patch)
            } else {
                bytes = Data("<< /S /D /St \(destination + 1) >>".utf8)
            }
            budget -= bytes.count
            guard budget >= 0 else { throw PDFObjectError.limit }
            entries.append((destination, bytes))
        }
        return try encodeLabels(entries)
    }

    func encodeLabels(_ entries: [(Int, Data)]) throws -> Data {
        // Each number-tree leaf has at most 64 key/value pairs.
        var children = [String]()
        for i in stride(from: 0, to: entries.count, by: 64) {
            let end = min(i + 64, entries.count)
            let leaf = try allocate()
            var data = Data("<< /Limits [\(entries[i].0) \(entries[end-1].0)] /Nums [".utf8)
            for (key, bytes) in entries[i..<end] {
                data.append(Data(" \(key) ".utf8))
                data.append(bytes)
            }
            data.append(Data(" ] >>".utf8))
            try replace(leaf, with: data)
            children.append(leaf.token)
        }
        let tree = "<< /Kids [\(children.joined(separator: " "))] >>"
        return Data(tree.utf8)
    }
}
