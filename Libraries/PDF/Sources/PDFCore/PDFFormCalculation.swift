import Foundation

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
// dependency checks between the reader and the catalog.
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
