import CoreGraphics
import Foundation
@_spi(PDFFormEditing) import PDFCatalogCore

/// Value-only input for a host script. Passwords and hidden controls never
/// cross the script boundary. Page numbers are one-based, annotation IDs zero-based.
public struct PDFFormSnapshot: Sendable {
    typealias Address = PDFFormCalculation.Address
    public private(set) var values = [String: String]()
    public private(set) var writable = Set<String>()
    public private(set) var rotations = [Int]()
    public var canRotate: Bool { calculation == nil }
    let calculation: PDFFormCalculation?
    private var addresses = [String: Address]()

    init(_ document: CGPDFDocument, calculation: PDFFormCalculation?) throws {
        self.calculation = calculation
        let outputs = Set(calculation?.steps.map(\.field) ?? [])
        var bytes = 16 << 20
        var recorded = 0
        for page in 1...document.numberOfPages {
            try Task.checkCancellation()
            let native = try require(document.page(at: page))
            rotations.append((Int(native.rotationAngle) % 360 + 360) % 360)
            guard let items = list(try require(native.dictionary), "Annots") else { continue }
            for index in 0..<CGPDFArrayGetCount(items) {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                var entry: Dict?
                guard CGPDFArrayGetDictionary(items, index, &entry), let entry,
                      name(entry, "Subtype") == "Widget" else { continue }
                let info = try WidgetInfo(entry)
                let field = info.field
                let flags = try has(entry, "F") ? integer(entry, "F") : 0
                guard field.type == "Tx", !field.password, !field.name.isEmpty, flags & 0x23 == 0 else { continue }
                let value = field.value ?? ""
                bytes -= field.name.utf8.count + value.utf8.count
                guard bytes >= 0 else { throw PDFUnsupported("form size") }
                let address = Address(page: page, index: index)
                if let calculation {
                    guard calculation.widgetNames[address] == field.name else { throw PDFUnsupported("field identity") }
                    recorded += 1
                    if let first = values[field.name] {
                        guard first == value else { throw PDFUnsupported("inconsistent shared field") }
                        continue
                    }
                }
                if values[field.name] != nil {
                    writable.remove(field.name)
                    continue
                }
                values[field.name] = value
                addresses[field.name] = address
                let numeric = calculation?.numericInputs.contains(field.name) == true
                if !outputs.contains(field.name), flags & 0x2e3 == 0, info.flags & 1 == 0,
                   !field.readOnly || numeric { writable.insert(field.name) }
            }
        }
        if let calculation, addresses != calculation.fields || recorded != calculation.widgetNames.count {
            throw PDFUnsupported("missing form field")
        }
    }

    public func edits(_ changes: [String: String]) throws -> [PDFEdit] {
        try changes.keys.sorted().map { key in
            guard writable.contains(key), let address = addresses[key], let text = changes[key],
                  calculation?.accepts(text, for: key) != false else { throw PDFUnsupported("invalid field input") }
            return PDFEdit(page: address.page, action: .setText(index: address.index, value: text))
        }
    }

    func expanded(_ commands: [PDFEdit]) throws -> (commands: [PDFEdit], values: [String: String]) {
        let plan = try require(calculation)
        var edited = Set<String>()
        var next = values
        for edit in commands {
            guard case .setText(let index, let text) = edit.action,
                  let key = plan.widgetNames[Address(page: edit.page, index: index)], writable.contains(key),
                  edited.insert(key).inserted,
                  plan.accepts(text, for: key) else { throw PDFUnsupported("calculated form input") }
            next[key] = text
        }
        let results = try require(plan.results(for: next))
        var expanded = commands
        for step in plan.steps {
            let address = try require(addresses[step.field])
            let text = try require(results[step.field])
            if next[step.field] != text {
                expanded.append(.init(page: address.page, action: .setText(index: address.index, value: text)))
                next[step.field] = text
            }
        }
        return (expanded, next)
    }
}

extension PDFEditingDocument {
    public func formSnapshot() throws -> PDFFormSnapshot {
        try PDFFormSnapshot(Self.open(data), calculation: calculation)
    }
}
