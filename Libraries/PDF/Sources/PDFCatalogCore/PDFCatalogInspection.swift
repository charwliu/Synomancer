import CoreGraphics
import Foundation

/// A value-only decision. No borrowed Core Graphics object escapes the scan.
/// A form may depend on another field or carry a hidden signature without any
/// widget on a page. Conversely, a widget may be missing from /Fields.
public struct PDFCatalogInspection: Sendable {
    // Direct reset buttons can be round-tripped without executing the action.
    // Indirect field objects and chained actions remain protected.
    package static func resetFields(_ a: CGPDFDictionaryRef) -> (fields: [String]?, included: Bool)? {
        var flags = 0
        if present(a, "Flags"), !CGPDFDictionaryGetInteger(a, "Flags", &flags) { return nil }
        guard flags == 0 || flags == 1 else { return nil }
        guard present(a, "Fields") else { return (nil, flags == 0) }
        guard let items = array(a, "Fields"), CGPDFArrayGetCount(items) <= 4096 else { return nil }
        var fields = [String]()
        var remaining = 65536
        for i in 0..<CGPDFArrayGetCount(items) {
            var value: CGPDFStringRef?
            guard CGPDFArrayGetString(items, i, &value), let value, CGPDFStringGetLength(value) <= 8194,
                  let text = CGPDFStringCopyTextString(value) as String? else { return nil }
            remaining -= text.utf8.count
            guard remaining >= 0, !text.isEmpty, text.utf8.count <= 4096, !text.contains("\0") else { return nil }
            fields.append(text)
        }
        return (fields, flags == 0)
    }

    public private(set) var allowsEditing = false
    public private(set) var hasLibraryAnnotations = false
    public private(set) var linksOnly = false
    public private(set) var calculation: PDFFormCalculation?

    public init(_ document: CGPDFDocument) throws {
        try Task.checkCancellation()
        guard document.isUnlocked, !document.isEncrypted, let catalog = document.catalog,
              (1...100_000).contains(document.numberOfPages), !present(catalog, "Perms") else { return }
        var scan = FormScan()
        guard try scan.checkActions(catalog) else { return }
        if let opening = dictionary(catalog, "OpenAction"), try !scan.action(opening) { return }
        if let names = dictionary(catalog, "Names"), present(names, "JavaScript") { return }
        var forms = present(catalog, "AcroForm")
        if forms {
            guard let form = dictionary(catalog, "AcroForm"), !present(form, "XFA") else { return }
            var flags = 0
            if present(form, "SigFlags") {
                guard CGPDFDictionaryGetInteger(form, "SigFlags", &flags), flags == 0 else { return }
            }
            if present(form, "CO") {
                guard let order = array(form, "CO") else { return }
                if CGPDFArrayGetCount(order) > 0 {
                    guard let plan = try CalculationScan(BorrowedField(form)) else { return }
                    scan.calculation = plan
                }
            }
            if present(form, "Fields") {
                guard let fields = array(form, "Fields"), try scan.fields(fields, depth: 0) else { return }
            }
        }
        var remaining = 1_000_000
        for index in 1...document.numberOfPages {
            try Task.checkCancellation()
            guard let page = document.page(at: index)?.dictionary, try scan.checkActions(page) else { return }
            guard present(page, "Annots") else { continue }
            guard let entries = array(page, "Annots") else { return }
            let count = CGPDFArrayGetCount(entries)
            guard count <= remaining else { return }
            remaining -= count
            for i in 0..<count {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                var item: Dict?
                guard CGPDFArrayGetDictionary(entries, i, &item), let item,
                      let type = name(item, "Subtype") else { return }
                switch type {
                case "Link": break
                case "Widget":
                    forms = true
                    guard try scan.widget(item, page: index, index: i) else { return }
                default: hasLibraryAnnotations = true
                }
            }
        }
        if let plan = scan.calculation {
            // Calculated documents permit only validated field transactions.
            calculation = plan.completed
            return
        }
        allowsEditing = true
        linksOnly = !forms && !hasLibraryAnnotations
    }
}

private typealias Dict = CGPDFDictionaryRef

private func present(_ d: Dict, _ key: String) -> Bool {
    var raw: CGPDFObjectRef?
    return CGPDFDictionaryGetObject(d, key, &raw) && raw.map(CGPDFObjectGetType) != .null
}

private func dictionary(_ d: Dict, _ key: String) -> Dict? {
    var value: Dict?
    return CGPDFDictionaryGetDictionary(d, key, &value) ? value : nil
}

private func array(_ d: Dict, _ key: String) -> CGPDFArrayRef? {
    var value: CGPDFArrayRef?
    return CGPDFDictionaryGetArray(d, key, &value) ? value : nil
}

private func name(_ d: Dict, _ key: String) -> String? {
    var value: UnsafePointer<CChar>?
    guard CGPDFDictionaryGetName(d, key, &value), let value else { return nil }
    return String(cString: value)
}

private struct FormScan {
    var calculation: CalculationScan<BorrowedField>?
    var remaining = 100_000
    var visited = Set<Dict>()

    mutating func consume() throws -> Bool {
        if remaining.isMultiple(of: 256) { try Task.checkCancellation() }
        remaining -= 1
        return remaining >= 0
    }

    mutating func fields(_ entries: CGPDFArrayRef, depth: Int) throws -> Bool {
        guard depth < 64 else { return false }
        for i in 0..<CGPDFArrayGetCount(entries) {
            var field: Dict?
            guard try consume(), CGPDFArrayGetDictionary(entries, i, &field), let field,
                  visited.insert(field).inserted, try checkField(field) else { return false }
            if present(field, "Kids") {
                guard let kids = array(field, "Kids"), try fields(kids, depth: depth + 1) else { return false }
            }
        }
        return true
    }

    mutating func widget(_ item: Dict, page: Int, index: Int) throws -> Bool {
        if calculation != nil, calculation?.record(item, page: page, index: index) != true { return false }
        var field = item
        var chain = Set<Dict>()
        while chain.count < 64 {
            guard try consume(), chain.insert(field).inserted else { return false }
            if !visited.contains(field), try !checkField(field) { return false }
            guard present(field, "Parent") else { return true }
            guard let parent = dictionary(field, "Parent") else { return false }
            field = parent
        }
        return false
    }

    mutating func checkField(_ field: Dict) throws -> Bool {
        if present(field, "FT") {
            guard let type = name(field, "FT"), type != "Sig" else { return false }
        }
        if let value = dictionary(field, "V"), name(value, "Type") == "Sig" || present(value, "ByteRange") {
            return false
        }
        if present(field, "A") {
            guard let direct = dictionary(field, "A") else { return false }
            if name(direct, "S") == "ResetForm" {
                var bits = 0
                guard calculation == nil, name(field, "Subtype") == "Widget", name(field, "FT") == "Btn",
                      CGPDFDictionaryGetInteger(field, "Ff", &bits), bits & 65536 != 0,
                      !present(direct, "Next"), PDFCatalogInspection.resetFields(direct) != nil else { return false }
            } else if try !action(direct) { return false }
        }
        if calculation?.approved.contains(field) == true { return true }
        return try checkActions(field)
    }

    mutating func checkActions(_ entry: Dict) throws -> Bool {
        guard present(entry, "AA") else { return true }
        guard let additional = dictionary(entry, "AA"), CGPDFDictionaryGetCount(additional) <= 128 else { return false }
        var actions = [Dict]()
        CGPDFDictionaryApplyBlock(additional, { _, raw, _ in
            var item: Dict?
            guard CGPDFObjectGetValue(raw, .dictionary, &item), let item else { return false }
            actions.append(item)
            return true
        }, nil)
        guard actions.count == CGPDFDictionaryGetCount(additional) else { return false }
        for item in actions where try !action(item) { return false }
        return true
    }

    /// Traverse chained actions as data only, including array-valued /Next.
    mutating func action(_ item: Dict, depth: Int = 0) throws -> Bool {
        guard depth < 64, try consume(), let kind = name(item, "S"),
              !["JavaScript", "SubmitForm", "ImportData", "ResetForm"].contains(kind) else { return false }
        guard present(item, "Next") else { return true }
        if let next = dictionary(item, "Next") { return try action(next, depth: depth + 1) }
        guard let list = array(item, "Next") else { return false }
        for i in 0..<CGPDFArrayGetCount(list) {
            var next: Dict?
            guard CGPDFArrayGetDictionary(list, i, &next), let next,
                  try action(next, depth: depth + 1) else { return false }
        }
        return true
    }
}

/// Only data survives the scan. Field addresses are checked again on reopen.
public struct PDFFormCalculation: Equatable, Sendable {
    public struct Address: Hashable, Sendable {
        public let page: Int
        public let index: Int
        public init(page: Int, index: Int) {
            self.page = page
            self.index = index
        }
    }
    public struct Step: Equatable, Sendable {
        public let field: String
        public let formula: PDFFormula
    }
    /// First widget in page order, used when a caller edits by field name.
    public let fields: [String: Address]
    @_spi(PDFFormEditing) public let widgetNames: [Address: String]
    public let steps: [Step]
    public let numericInputs: Set<String>

    public func accepts(_ value: String, for field: String) -> Bool {
        if !numericInputs.contains(field) || value.isEmpty { return true }
        let decimal = #/[+-]?(?:[0-9]+(?:\.[0-9]{0,2})?|\.[0-9]{1,2})/#
        return value.utf8.count <= 30 && value.wholeMatch(of: decimal) != nil
    }

    public func results(for input: [String: String]) -> [String: String]? {
        guard let evaluator = PDFFormula.evaluator() else { return nil }
        var values = input
        var results = [String: String]()
        for step in steps {
            let value = step.formula.value(fields: values, current: values[step.field] ?? "", evaluator: evaluator)
            // Undefined results clear the visible field but must not feed zero to another step.
            values[step.field] = value
            results[step.field] = value ?? ""
        }
        return results
    }
}

// Field identity belongs to the source revision. Share all validation and
// dependency checks between the native reader and borrowed document clients.
package protocol CalculationNode {
    associatedtype ID: Hashable
    var id: ID? { get }
    func contains(_ key: String) -> Bool
    func token(_ key: String) -> String?
    func integer(_ key: String) -> Int?
    func title() -> String?
    func count(_ key: String) -> Int?
    func child(_ key: String, _ index: Int) -> Self?
    var parent: ID? { get }
    func script(_ key: String) -> String?
}

private struct BorrowedField: CalculationNode {
    let node: Dict
    init(_ node: Dict) { self.node = node }
    var id: Dict? { node }
    var parent: Dict? { dictionary(node, "Parent") }
    func contains(_ key: String) -> Bool { present(node, key) }
    func token(_ key: String) -> String? { name(node, key) }
    func integer(_ key: String) -> Int? {
        var value = 0
        return CGPDFDictionaryGetInteger(node, key, &value) ? value : nil
    }
    func title() -> String? {
        var key: CGPDFStringRef?
        guard CGPDFDictionaryGetString(node, "T", &key), let key, CGPDFStringGetLength(key) <= 1024 else { return nil }
        return CGPDFStringCopyTextString(key) as String?
    }
    func count(_ key: String) -> Int? { array(node, key).map(CGPDFArrayGetCount) }
    func child(_ key: String, _ index: Int) -> Self? {
        var child: Dict?
        guard let items = array(node, key), CGPDFArrayGetDictionary(items, index, &child) else { return nil }
        return child.map(Self.init)
    }
    func script(_ key: String) -> String? {
        guard let actions = dictionary(node, "AA"), CGPDFDictionaryGetCount(actions) == 1 else { return nil }
        guard let action = dictionary(actions, key), name(action, "S") == "JavaScript",
              !present(action, "Next") else { return nil }
        var text: CGPDFStringRef?
        if CGPDFDictionaryGetString(action, "JS", &text), let text, CGPDFStringGetLength(text) <= 4096 {
            return (CGPDFStringCopyTextString(text) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFDictionaryGetStream(action, "JS", &stream), let stream,
              let data = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw, data.count <= 4096 else { return nil }
        let unicode = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
        return String(data: data, encoding: unicode ? .utf16 : .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

package struct CalculationScan<Node: CalculationNode> {
    package private(set) var approved = Set<Node.ID>()
    var widgets = [Node.ID: String]()
    var addresses = [String: PDFFormCalculation.Address]()
    var widgetNames = [PDFFormCalculation.Address: String]()
    var steps = [PDFFormCalculation.Step]()
    var numeric = Set<String>()

    package init?(_ form: Node) throws {
        guard let order = form.count("CO"), (1...64).contains(order),
              let fields = form.count("Fields"), (1...4096).contains(fields),
              let evaluator = PDFFormula.evaluator() else { return nil }
        var names = Set<String>()
        var outputs = [Node.ID: PDFFormCalculation.Step]()
        for i in 0..<fields {
            try Task.checkCancellation()
            guard let entry = form.child("Fields", i), let id = entry.id,
                  entry.token("FT") == "Tx", !entry.contains("Parent"), !entry.contains("A"),
                  let title = entry.title(), !title.isEmpty, names.insert(title).inserted else { return nil }
            if entry.contains("Ff") {
                guard let flags = entry.integer("Ff"), flags >= 0,
                      flags & (8192 | 1_048_576 | 16_777_216 | 33_554_432) == 0 else { return nil }
            }
            if entry.contains("Kids") {
                guard let count = entry.count("Kids"), (1...4096).contains(count),
                      count <= 100_000 - widgets.count else { return nil }
                for j in 0..<count {
                    if j.isMultiple(of: 256) { try Task.checkCancellation() }
                    guard let child = entry.child("Kids", j), let childID = child.id, child.parent == id,
                          child.token("Subtype") == "Widget",
                          !["T", "FT", "Ff", "V", "A", "AA", "Kids"].contains(where: child.contains),
                          widgets.updateValue(title, forKey: childID) == nil else { return nil }
                    if count > 1, child.contains("F") {
                        guard let flags = child.integer("F"), flags >= 0, flags & 0x2e3 == 0 else { return nil }
                    }
                }
            } else {
                guard entry.token("Subtype") == "Widget", widgets.updateValue(title, forKey: id) == nil else { return nil }
            }
            if entry.contains("AA") {
                if let source = entry.script("C"), outputs.count < 64,
                   let formula = PDFFormula(source, evaluator: evaluator) {
                    outputs[id] = .init(field: title, formula: formula)
                } else if entry.script("K") == #"AFNumber_Keystroke(2, 0, 0, 0, "", true);"# {
                    numeric.insert(title)
                } else { return nil }
                approved.insert(id)
            }
        }
        for i in 0..<order {
            guard let field = form.child("CO", i)?.id,
                  let step = outputs.removeValue(forKey: field), step.formula.dependencies.isSubset(of: names)
            else { return nil }
            steps.append(step)
        }
        guard outputs.isEmpty else { return nil }
    }

    package mutating func record(_ widget: Node.ID, page: Int, index: Int) -> Bool {
        guard let title = widgets.removeValue(forKey: widget) else { return false }
        let address = PDFFormCalculation.Address(page: page, index: index)
        if addresses[title] == nil { addresses[title] = address }
        return widgetNames.updateValue(title, forKey: address) == nil
    }

    package var completed: PDFFormCalculation? {
        guard widgets.isEmpty else { return nil }
        return PDFFormCalculation(fields: addresses, widgetNames: widgetNames, steps: steps, numericInputs: numeric)
    }
}
