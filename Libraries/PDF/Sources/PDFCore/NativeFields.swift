import CoreGraphics
import Foundation
import PDFObjectStore
import PDFCatalogCore

// Both sources use the same field inheritance, masking and choice validation.
enum FieldNode {
    case native(PDFObjectRef)
    case borrowed(Dict)

    init(_ item: ResourceDict) {
        switch item {
        case .stored(let node): self = .native(node)
        case .borrowed(let raw): self = .borrowed(raw)
        }
    }

    func contains(_ key: String) -> Bool {
        switch self {
        case .native(let node): node.value.dictionary?[key] != nil
        case .borrowed(let node): has(node, key)
        }
    }

    func token(_ key: String) -> String? {
        switch self {
        case .native(let node): node[key]?.name
        case .borrowed(let node): name(node, key)
        }
    }

    func text(_ key: String, limit: Int = 1 << 20) -> String? {
        switch self {
        case .native(let node): node[key]?.text(limit: limit)
        case .borrowed(let node): string(node, key, limit: limit)
        }
    }

    func unsigned(_ key: String, limit: Int = 1_000_000) throws -> Int {
        let value: Int
        switch self {
        case .native(let node): value = try require(node[key]?.integer, key)
        case .borrowed(let node):
            var bits = 0
            guard CGPDFDictionaryGetInteger(node, key, &bits) else { throw PDFUnsupported(key) }
            value = bits
        }
        guard (0...limit).contains(value) else { throw PDFUnsupported(key) }
        return value
    }

    func array(_ key: String) -> FieldList? {
        switch self {
        case .native(let node):
            guard let child = node[key], let count = child.value.array?.count else { return nil }
            return .native(child, count)
        case .borrowed(let node): return list(node, key).map(FieldList.borrowed)
        }
    }

    var safeButton: Bool {
        let action: PDFLinkAction?
        switch self {
        case .native(let node):
            guard let entry = node["A"], entry.value.dictionary?["Next"] == nil else { return false }
            action = PDFLinkAction.read(node, base: nil)
        case .borrowed(let node):
            guard let entry = dict(node, "A"), !has(entry, "Next") else { return false }
            action = try? PDFLinkAction.read(node, base: nil)
        }
        return (try? action?.encodedAction()) != nil
    }
}

enum FieldList {
    case native(PDFObjectRef, Int)
    case borrowed(List)

    var count: Int {
        switch self {
        case .native(_, let count): count
        case .borrowed(let items): CGPDFArrayGetCount(items)
        }
    }

    func array(_ index: Int) -> Self? {
        switch self {
        case .native(let items, _):
            guard let child = items[index], let count = child.value.array?.count else { return nil }
            return .native(child, count)
        case .borrowed(let items):
            var pair: List?
            guard CGPDFArrayGetArray(items, index, &pair), let pair else { return nil }
            return .borrowed(pair)
        }
    }

    func index(_ i: Int) -> Int? {
        switch self {
        case .native(let items, _): return items[i]?.integer
        case .borrowed(let items):
            var index = 0
            return CGPDFArrayGetInteger(items, i, &index) ? index : nil
        }
    }

    func text(_ i: Int, budget: inout Int) throws -> String {
        let limit = min(budget, 8192)
        switch self {
        case .native(let items, _):
            let data = try require(items[i]?.stringBytes(limit: limit * 4 + 2))
            guard data.count <= limit else { throw PDFUnsupported("choice string") }
            budget -= data.count
            return try PageSpan.decodePDFString(data)
        case .borrowed(let items):
            var value: CGPDFStringRef?
            guard CGPDFArrayGetString(items, i, &value), let value, CGPDFStringGetLength(value) <= limit,
                  let decoded = CGPDFStringCopyTextString(value) else { throw PDFUnsupported("choice string") }
            budget -= CGPDFStringGetLength(value)
            return decoded as String
        }
    }
}

extension PDFObjectRef {
    func text(limit: Int) -> String? {
        guard let bytes = try? stringBytes(limit: limit * 4 + 2), bytes.count <= limit else { return nil }
        return try? PageSpan.decodePDFString(bytes)
    }

    func field() throws -> PDFReadingField { try widgetInfo().field }

    func widgetInfo() throws -> WidgetInfo {
        var node = self
        var chain = [FieldNode]()
        var visited = Set<PDFObjectReference>()
        while true {
            guard let fields = node.value.dictionary, chain.count < 64,
                  node.reference.map({ visited.insert($0).inserted }) ?? true else {
                throw PDFUnsupported("field hierarchy")
            }
            chain.append(.native(node))
            guard fields["Parent"] != nil else { break }
            node = try require(node["Parent"], "field parent")
        }
        return try WidgetInfo(chain: chain)
    }
}

private struct StoredField: CalculationNode {
    let node: PDFObjectRef
    var id: PDFObjectReference? { node.reference }
    var parent: PDFObjectReference? { node["Parent"]?.reference }
    func contains(_ key: String) -> Bool { node.value.dictionary?[key] != nil }
    func token(_ key: String) -> String? { node[key]?.name }
    func integer(_ key: String) -> Int? { node[key]?.integer }
    func title() -> String? { node["T"]?.text(limit: 1024) }
    func count(_ key: String) -> Int? { node[key]?.value.array?.count }
    func child(_ key: String, _ index: Int) -> Self? { node[key]?[index].map(Self.init) }

    func script(_ key: String) -> String? {
        guard let actions = node["AA"], actions.value.dictionary?.count == 1,
              let action = actions[key], action["S"]?.name == "JavaScript",
              action.value.dictionary?["Next"] == nil, let js = action["JS"] else { return nil }
        if js.value.dictionary == nil { return js.text(limit: 4096)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let data = try? js.decodedResource(limit: 4096) else { return nil }
        let unicode = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
        return String(data: data, encoding: unicode ? .utf16 : .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension PDFDocumentRef {
    /// A calculation plan authorizes only its validated field transactions.
    /// Validate other action chains as data without executing them.
    func inspectFields(calculation: inout PDFFormCalculation?) throws -> Bool? {
        var scan: CalculationScan<StoredField>?
        var budget = 100_000, entries = 1_000_000
        var visited = Set<PDFObjectReference>()
        func action(_ node: PDFObjectRef, depth: Int = 0) throws -> Bool {
            if budget.isMultiple(of: 256) { try Task.checkCancellation() }
            budget -= 1
            guard budget >= 0, depth < 64, let kind = node["S"]?.name,
                  !["JavaScript", "SubmitForm", "ImportData", "ResetForm"].contains(kind) else { return false }
            guard node.value.dictionary?["Next"] != nil else { return true }
            guard let next = node["Next"] else { return false }
            if next.value.dictionary != nil { return try action(next, depth: depth + 1) }
            guard let count = next.value.array?.count, count <= budget else { return false }
            for i in 0..<count {
                guard let child = next[i], try action(child, depth: depth + 1) else { return false }
            }
            return true
        }
        func additional(_ node: PDFObjectRef) throws -> Bool {
            guard node.value.dictionary?["AA"] != nil else { return true }
            guard let actions = node["AA"], let keys = actions.value.dictionary?.keys, keys.count <= 128 else { return false }
            for key in keys {
                guard let item = actions[key], try action(item) else { return false }
            }
            return true
        }
        func valid(_ field: PDFObjectRef) throws -> Bool? {
            if budget.isMultiple(of: 256) { try Task.checkCancellation() }
            budget -= 1
            guard budget >= 0, let keys = field.value.dictionary else { return false }
            if keys["FT"] != nil {
                guard let type = field["FT"]?.name, type != "Sig" else { return false }
            }
            if keys["V"] != nil {
                guard let value = field["V"], value["Type"]?.name != "Sig",
                      value.value.dictionary?["ByteRange"] == nil else { return false }
            }
            if let scan {
                guard keys["A"] == nil else { return false }
                return keys["AA"] == nil || field.reference.map(scan.approved.contains) == true
            }
            if keys["A"] != nil {
                guard let item = field["A"] else { return false }
                if item["S"]?.name == "ResetForm" {
                    guard field["Subtype"]?.name == "Widget", field["FT"]?.name == "Btn",
                          let flags = field["Ff"]?.integer, flags & 65536 != 0,
                          FieldNode.native(field).safeButton else { return false }
                } else if try !action(item) { return false }
            }
            return try additional(field)
        }
        func walk(_ nodes: PDFObjectRef, depth: Int) throws -> Bool? {
            guard depth < 64, let count = nodes.value.array?.count, count <= budget else { return false }
            for i in 0..<count {
                guard let field = nodes[i], field.reference.map({ visited.insert($0).inserted }) ?? true else { return false }
                let check = try valid(field)
                guard check == true else { return check }
                if field.value.dictionary?["Kids"] != nil {
                    guard let kids = field["Kids"] else { return false }
                    let accepted = try walk(kids, depth: depth + 1)
                    guard accepted == true else { return accepted }
                }
            }
            return true
        }
        guard let keys = catalog.value.dictionary, keys["Perms"] == nil else { return false }
        guard try additional(catalog) else { return false }
        if keys["OpenAction"] != nil {
            guard let opening = catalog["OpenAction"] else { return false }
            if opening.value.dictionary != nil, try !action(opening) { return false }
        }
        if keys["Names"] != nil {
            guard let names = catalog["Names"]?.value.dictionary, names["JavaScript"] == nil else { return false }
        }
        if keys["AcroForm"] != nil {
            guard let form = catalog["AcroForm"], let fields = form.value.dictionary,
                  fields["XFA"] == nil, fields["SigFlags"] == nil || form["SigFlags"]?.integer == 0 else { return false }
            if fields["CO"] != nil {
                guard let count = form["CO"]?.value.array?.count else { return false }
                if count > 0 {
                    guard let plan = try CalculationScan(StoredField(node: form)) else { return false }
                    scan = plan
                }
            }
            if fields["Fields"] != nil {
                guard let roots = form["Fields"] else { return false }
                let accepted = try walk(roots, depth: 0)
                guard accepted == true else { return accepted }
            }
        }
        for number in 1...numberOfPages {
            try Task.checkCancellation()
            guard let page = page(at: number)?.dictionary, let fields = page.value.dictionary else { return false }
            guard try additional(page) else { return false }
            guard fields["Annots"] != nil else { continue }
            guard let items = page["Annots"], let count = items.value.array?.count, count <= entries else { return false }
            entries -= count
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                guard var field = items[i], let kind = field["Subtype"]?.name else { return false }
                guard kind == "Widget" else { continue }
                if scan != nil {
                    guard let id = field.reference, scan?.record(id, page: number, index: i) == true else { return false }
                }
                var chain = Set<PDFObjectReference>()
                for level in 0..<64 {
                    guard field.reference.map({ chain.insert($0).inserted }) ?? true else { return false }
                    let check = try valid(field)
                    guard check == true else { return check }
                    if field.value.dictionary?["Parent"] == nil { break }
                    guard level < 63, let parent = field["Parent"] else { return false }
                    field = parent
                }
            }
        }
        calculation = scan?.completed
        return scan == nil
    }
}
