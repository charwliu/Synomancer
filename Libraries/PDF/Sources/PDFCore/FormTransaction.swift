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

    init(_ document: PDFDocumentRef, calculation: PDFFormCalculation?) throws {
        self.calculation = calculation
        let outputs = Set(calculation?.steps.map(\.field) ?? [])
        var bytes = 16 << 20
        var recorded = 0
        for page in 1...document.numberOfPages {
            try Task.checkCancellation()
            let native = try require(document.page(at: page))
            rotations.append((Int(native.rotationAngle) % 360 + 360) % 360)
            guard native.dictionary.value.dictionary?["Annots"] != nil else { continue }
            let items = try require(native.dictionary["Annots"])
            let count = try require(items.value.array?.count)
            for index in 0..<count {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                let entry = try require(items[index])
                guard entry["Subtype"]?.name == "Widget" else { continue }
                let info = try entry.widgetInfo()
                let field = info.field
                let flags = try entry.value.dictionary?["F"] == nil ? 0 : require(entry["F"]?.integer)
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
        try PDFFormSnapshot(PDFDocumentRef(data: data), calculation: calculation)
    }
}

/// Resolve all defaults before committing any changes. An owner shared by
/// several pages gets one field edit, but every visible widget needs redraw.
struct FormReset {
    private(set) var edits = [PDFEdit]()
    private(set) var drafts = [(PDFAnnotation, WidgetDraft)]()
    private(set) var pages = IndexSet()

    private struct Slot {
        let page: Int
        let index: Int
        let item: ResourceDict
    }

    init(_ action: PDFActionResetForm, document: PDFDocumentRef, live: [PDFPage]) throws {
        _ = try action.linkAction().encodedAction()
        let names = action.fields.map { Set($0) }
        func included(_ field: String) -> Bool {
            guard let names else { return true }
            if names.isEmpty { return !action.fieldsIncludedAreCleared }
            var key = field[...]
            // Field hierarchy parsing is limited to 64 nodes.
            for _ in 0..<64 {
                if names.contains(String(key)) { return action.fieldsIncludedAreCleared }
                guard let dot = key.lastIndex(of: ".") else { return !action.fieldsIncludedAreCleared }
                key = key[..<dot]
            }
            return !action.fieldsIncludedAreCleared
        }
        let loaded = Dictionary(uniqueKeysWithValues: live.map { ($0.index, $0) })
        var groups = [ResourceDict: [Slot]]()
        var blocked = Set<ResourceDict>()
        var budget = 65536
        for page in 0..<document.numberOfPages {
            try Task.checkCancellation()
            let native = try require(document.page(at: page + 1)?.dictionary)
            guard let items = list(.stored(native), "Annots") else { continue }
            let excluded = loaded[page]?.protectedResetIndices ?? []
            for index in 0..<resourceCount(items) {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                var value: ResourceDict?
                guard resourceDictionary(items, index, &value), let item = value,
                      name(item, "Subtype") == "Widget" else { continue }
                budget -= 1
                guard budget >= 0 else { throw PDFUnsupported("reset widget count") }
                let info = try WidgetInfo(item)
                let field = info.field
                guard field.type != "Btn" || field.isRadioButton || field.isCheckbox,
                      !field.password, included(field.name) else { continue }
                let owner = dict(item, "Parent") ?? item
                if field.readOnly || excluded.contains(index) { blocked.insert(owner) }
                groups[owner, default: []].append(Slot(page: page, index: index, item: item))
            }
        }
        for (owner, slots) in groups where !blocked.contains(owner) {
            try Task.checkCancellation()
            if let kids = list(owner, "Kids"), resourceCount(kids) != slots.count {
                throw PDFUnsupported("incomplete widget group")
            }
            if let edit = try Self.reset(slots) {
                guard edits.count < 4096 else { throw PDFUnsupported("reset field count") }
                edits.append(edit)
                for slot in slots { pages.insert(slot.page) }
            }
        }

        let pending = live.flatMap { $0.marks ?? [] }.filter { $0.isNewWidget && included($0.fieldName ?? "") }
        for (_, marks) in Dictionary(grouping: pending, by: { $0.fieldName }) {
            guard !marks.contains(where: { $0.isReadOnly || $0.isPasswordField }) else { continue }
            let buttons = marks.map(\.draft).filter { $0.type == .button && $0.control != .pushButtonControl }
            let selected = try WidgetDraft.buttonDefault(buttons)
            var found = false
            for mark in marks {
                var draft = mark.draft
                switch draft.type {
                case .text:
                    let text = draft.defaultValue ?? ""
                    guard draft.value != text else { continue }
                    guard (draft.limit == 0 || text.utf16.count <= draft.limit), !text.contains("\0"),
                          draft.multiline || !text.contains(where: \.isNewline) else { throw PDFUnsupported("reset text") }
                    draft.value = text
                case .choice:
                    let label = try draft.defaultChoice()
                    guard draft.value != label else { continue }
                    draft.value = label
                case .button where draft.control != .pushButtonControl:
                    let on = selected == draft.on && (!found || draft.unison)
                    found = found || on
                    let state: PDFWidgetCellState = on ? .onState : .offState
                    guard draft.state != state else { continue }
                    draft.state = state
                default: continue
                }
                drafts.append((mark, draft))
                pages.insert(try require(mark.attachedPage).index)
            }
        }
    }

    private static func reset(_ slots: [Slot]) throws -> PDFEdit? {
        var target = try require(slots.first)
        let info = try WidgetInfo(target.item)
        let field = info.field
        let source = info.source("DV", defaults: nil)
        let change: PDFPageEdit
        if field.type == "Tx" {
            let text = try source.map { try require(string($0, "DV", limit: 131074)) } ?? ""
            guard (field.value ?? "") != text else { return nil }
            change = .setText(index: target.index, value: text)
        } else if field.type == "Ch" {
            let choice = try require(field.choice)
            let defaults = try PDFChoiceField(flags: info.flags, valueKey: "DV", field: {
                info.source($0, defaults: nil).map(FieldNode.init)
            })
            guard choice.indices != defaults.indices || choice.customText != defaults.customText else { return nil }
            if let text = defaults.customText { change = .setText(index: target.index, value: text) }
            else { change = .setChoice(index: target.index, indices: defaults.indices) }
        } else if field.isRadioButton || field.isCheckbox {
            let state = try source.map { try require(name($0, "DV") ?? string($0, "DV", limit: 256)) } ?? "Off"
            guard (1...127).contains(state.utf8.count), !state.contains("\0") else {
                throw PDFUnsupported("invalid default button state")
            }
            let selected = state != "Off"
            if selected {
                target = try require(slots.first { slot in
                    if let ap = dict(slot.item, "AP"), let states = dict(ap, "N") { return has(states, state) }
                    return field.isCheckbox && state == (field.value.flatMap { $0 == "Off" ? nil : $0 } ?? "Yes")
                }, "unknown default button state")
            } else if let active = slots.first(where: { (name($0.item, "AS") ?? "Off") != "Off" }) {
                target = active
            }
            guard (field.value ?? "Off") != state || slots.contains(where: {
                let current = name($0.item, "AS") ?? "Off"
                return current != "Off" && current != state
            }) || (selected && name(target.item, "AS") != state) else { return nil }
            change = .setChecked(index: target.index, value: selected)
        } else { return nil }
        var edit = PDFEdit(page: target.page + 1, action: change)
        edit.resettingField = true
        return edit
    }
}
