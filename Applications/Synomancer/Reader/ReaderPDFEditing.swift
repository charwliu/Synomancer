import CoreGraphics
import Foundation
@_spi(PDFRendering) import PDFCore

// ReaderPDFPrinting supplies PDFDocument's shared ReaderPrintSource conformance.
extension ReaderPDFEditing {
    enum Change {
        case resize(Set<String>, CGSize)
        case rotate(Set<String>, Int)
        case delete(Set<String>)
        case move(Set<String>, Direction)
        case reorder([String])
        case blank(after: String)
        case insert(PDFDocument, after: String)
        case retain(Set<String>)
        case bodyText(ReaderPDFBodyText.Edit)
        case image(ReaderPDFPageContent.Image)
        case link(ReaderPDFPageContent.Link)
        case outline(OutlineEdit)
    }

    enum Protection: Equatable {
        case encrypted, signature, dynamicForm, scriptedForm, calculatedForm

        var message: LocalizedStringResource {
            switch self {
            case .encrypted: "Editing is unavailable for this encrypted PDF."
            case .signature: "Editing is unavailable for PDFs with certificate signatures or signature fields."
            case .dynamicForm: "Editing is unavailable for dynamic XFA forms."
            case .scriptedForm: "Editing is unavailable for forms that use scripts or online form actions."
            case .calculatedForm: "You can fill in and save this calculated form."
            }
        }
    }

    static func command(for change: Change?) -> (operation: Command, inserted: PDFDocument?) {
        switch change {
        case nil: (.saveForm, nil)
        case .resize(let pages, let size): (.resize(pages, size), nil)
        case .rotate(let pages, let degrees): (.rotate(pages, degrees), nil)
        case .delete(let pages): (.delete(pages), nil)
        case .move(let pages, let direction): (.move(pages, direction), nil)
        case .reorder(let pages): (.reorder(pages), nil)
        case .blank(let page): (.blank(after: page), nil)
        case .insert(let document, let page): (.insert(after: page), document)
        case .retain(let pages): (.retain(pages), nil)
        case .bodyText(let edit): (.bodyText(edit), nil)
        case .image(let edit): (.image(edit), nil)
        case .link(let edit): (.link(edit), nil)
        case .outline(let edit): (.outline(edit), nil)
        }
    }

    static func textFormValues(in document: PDFDocument) -> [String: String]? {
        var values = [String: String]()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { return nil }
            for widget in page.annotations where widget.type == "Widget" {
                guard widget.widgetFieldType == .text, let name = widget.fieldName, !name.isEmpty,
                      values[name] == nil else { return nil }
                values[name] = widget.widgetStringValue ?? ""
            }
        }
        return values.isEmpty ? nil : values
    }

    static func isProtected(_ document: PDFDocument) -> Bool {
        protection(for: document) != nil
    }

    static func allowsFormSaving(_ protection: Protection?) -> Bool {
        protection == nil || protection == .calculatedForm
    }

    static func protection(for document: PDFDocument) -> Protection? {
        if document.isLocked || document.isEncrypted { return .encrypted }
        if let catalog = document.documentRef?.catalog {
            if dictionary(catalog, "Perms") != nil { return .signature }
            if let form = dictionary(catalog, "AcroForm"), let protection = formProtection(form, catalog: catalog) {
                return protection
            }
        }
        let hasSignatureWidget = (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { $0.widgetFieldType == .signature } ?? false
        }
        return hasSignatureWidget ? .signature : nil
    }

    private static func formProtection(_ form: PDFObjectRef, catalog: PDFObjectRef) -> Protection? {
        if let xfa = form["XFA"], xfa.kind != .null {
            return .dynamicForm
        }
        let calculation = parsedFormCalculation(form)
        if let calculations = form["CO"]?.matching(.array),
           (calculations.count ?? 0) > 0, calculation == nil { return .scriptedForm }
        if let names = dictionary(catalog, "Names"), dictionary(names, "JavaScript") != nil { return .scriptedForm }

        var actions = additionalActions(in: catalog)
        if let opening = dictionary(catalog, "OpenAction") { actions.append(opening) }
        var fields = dictionaries(in: form, under: "Fields")
        var visited = Set<PDFObjectRef>()
        while let field = fields.popLast() {
            guard visited.insert(field).inserted else { continue }
            if name(field, "FT") == "Sig" { return .signature }
            if let action = dictionary(field, "A") { actions.append(action) }
            actions.append(contentsOf: additionalActions(in: field, ignoring: calculation?.allowedActions[field] ?? [:]))
            fields.append(contentsOf: dictionaries(in: field, under: "Kids"))
        }

        visited.removeAll()
        while let action = actions.popLast() {
            guard visited.insert(action).inserted else { continue }
            switch name(action, "S") {
            case "JavaScript", "SubmitForm", "ImportData": return .scriptedForm
            default: break
            }
            if let next = dictionary(action, "Next") { actions.append(next) }
            actions.append(contentsOf: dictionaries(in: action, under: "Next"))
        }
        return calculation == nil ? nil : .calculatedForm
    }

    private static func additionalActions(in entry: PDFObjectRef, ignoring supported: [String: String] = [:])
        -> [PDFObjectRef] {
        guard let additional = dictionary(entry, "AA") else { return [] }
        var actions: [PDFObjectRef] = []
        additional.visitFields { key, value in
            if let action = value.matching(.dictionary),
               !matchesScript(action, supported[key]) {
                actions.append(action)
            }
            return true
        }
        return actions
    }

    private static func dictionary(_ entry: PDFObjectRef, _ key: String) -> PDFObjectRef? {
        entry[key]?.matching(.dictionary)
    }

    private static func dictionaries(in entry: PDFObjectRef, under key: String) -> [PDFObjectRef] {
        guard let values = entry[key]?.matching(.array) else { return [] }
        return (0..<(values.count ?? 0)).compactMap { index in
            values[index]?.matching(.dictionary)
        }
    }

    private static func name(_ entry: PDFObjectRef, _ key: String) -> String? {
        entry[key]?.name
    }

    private static func string(_ entry: PDFObjectRef, _ key: String) -> String? {
        entry[key]?.text
    }

    private static func matchesScript(_ action: PDFObjectRef, _ script: String?) -> Bool {
        guard let script, name(action, "S") == "JavaScript",
              action["Next"] == nil else { return false }
        return scriptSource(action) == script
    }

    private static func scriptSource(_ action: PDFObjectRef) -> String? {
        if let text = string(action, "JS") { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let stream = action["JS"]?.matching(.stream) else { return nil }
        var format = ImagePayloadFormat.raw
        guard let data = try? stream.streamData(format: &format), format == .raw, data.count <= 4096 else { return nil }
        let text = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
            ? String(data: data, encoding: .utf16) : String(data: data, encoding: .utf8)
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct FormCalculation: Equatable, Sendable {
        static let numericScript = #"AFNumber_Keystroke(2, 0, 0, 0, "", true);"#

        struct Step: Equatable, Sendable {
            let field: String
            let formula: PDFFormula
        }

        let steps: [Step]
        let numericInputs: Set<String>

        func decimal(_ value: String) -> Decimal? {
            if value.isEmpty { return 0 }
            let pattern = #/[+-]?(?:[0-9]+(?:\.[0-9]{0,2})?|\.[0-9]{1,2})/#
            guard value.utf8.count <= 30, value.wholeMatch(of: pattern) != nil else { return nil }
            return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
        }

        func widgets(in document: PDFDocument) -> [String: PDFAnnotation] {
            let names = steps.reduce(into: numericInputs) { names, step in
                names.insert(step.field)
                names.formUnion(step.formula.dependencies)
            }
            var fields: [String: PDFAnnotation] = [:]
            for index in 0..<document.pageCount {
                for field in document.page(at: index)?.annotations ?? [] where field.widgetFieldType == .text {
                    if let name = field.fieldName, names.contains(name) {
                        guard fields.updateValue(field, forKey: name) == nil else { return [:] }
                    }
                }
            }
            return fields.count == names.count ? fields : [:]
        }

        func update(_ fields: [String: PDFAnnotation], previous: inout [String: String]) -> Set<PDFPage> {
            guard !fields.isEmpty, let evaluator = PDFFormula.evaluator() else { return [] }
            var changed = Set<PDFPage>()
            var values = fields.mapValues { $0.widgetStringValue ?? "" }
            for input in numericInputs {
                guard let field = fields[input], let current = values[input] else { continue }
                if decimal(current) != nil {
                    previous[input] = current
                } else {
                    let restored = previous[input] ?? ""
                    field.widgetStringValue = restored
                    values[input] = restored
                    if let page = field.page { changed.insert(page) }
                }
            }
            for step in steps {
                guard let field = fields[step.field], let current = values[step.field] else { continue }
                // An undefined result must not become a numeric input for a dependent calculation.
                let value = step.formula.value(fields: values, current: current, evaluator: evaluator)
                let next = value ?? ""
                values[step.field] = value
                if field.widgetStringValue != next {
                    field.widgetStringValue = next
                    if let page = field.page { changed.insert(page) }
                }
            }
            return changed
        }
    }

    static func formCalculation(in document: PDFDocument) -> FormCalculation? {
        guard let catalog = document.documentRef?.catalog, let form = dictionary(catalog, "AcroForm") else { return nil }
        return parsedFormCalculation(form)?.calculation
    }

    private static func parsedFormCalculation(_ form: PDFObjectRef)
        -> (calculation: FormCalculation, allowedActions: [PDFObjectRef: [String: String]])? {
        guard let order = form["CO"]?.matching(.array), (1...64).contains((order.count ?? 0)),
              let evaluator = PDFFormula.evaluator() else { return nil }
        let ordered = dictionaries(in: form, under: "CO")
        guard ordered.count == (order.count ?? 0), Set(ordered).count == ordered.count else { return nil }

        var fields: [String: PDFObjectRef] = [:]
        var names: [PDFObjectRef: String] = [:]
        var visited = Set<PDFObjectRef>()
        func visit(_ field: PDFObjectRef, prefix: String, inheritedType: String?, depth: Int) -> Bool {
            guard depth < 32, visited.insert(field).inserted else { return false }
            let children = dictionaries(in: field, under: "Kids")
            guard let title = string(field, "T"), !title.isEmpty else { return children.isEmpty }
            let fullName = prefix.isEmpty ? title : prefix + "." + title
            let type = name(field, "FT") ?? inheritedType
            if type == "Tx", name(field, "Subtype") == "Widget" || (!children.isEmpty && children.allSatisfy({
                string($0, "T") == nil && name($0, "Subtype") == "Widget"
            })) {
                guard fields.updateValue(field, forKey: fullName) == nil else { return false }
                names[field] = fullName
            }
            return children.allSatisfy { visit($0, prefix: fullName, inheritedType: type, depth: depth + 1) }
        }
        guard dictionaries(in: form, under: "Fields").allSatisfy({ visit($0, prefix: "", inheritedType: nil, depth: 0) })
        else { return nil }

        var allowedActions: [PDFObjectRef: [String: String]] = [:]
        var steps: [FormCalculation.Step] = []
        for field in ordered {
            guard let name = names[field], let additional = dictionary(field, "AA"), let action = dictionary(additional, "C"),
                  let source = scriptSource(action),
                  matchesScript(action, source), let formula = PDFFormula(source, evaluator: evaluator),
                  formula.dependencies.allSatisfy({ fields[$0] != nil }) else { return nil }
            steps.append(.init(field: name, formula: formula))
            allowedActions[field] = ["C": source]
        }
        var numericInputs = Set<String>()
        for (name, field) in fields {
            guard let actions = dictionary(field, "AA"), let key = dictionary(actions, "K"),
                  matchesScript(key, FormCalculation.numericScript) else { continue }
            numericInputs.insert(name)
            allowedActions[field, default: [:]]["K"] = FormCalculation.numericScript
        }
        return (FormCalculation(steps: steps, numericInputs: numericInputs), allowedActions)
    }

    static func configureFormWidgets(in document: PDFDocument, readOnly: Bool) -> Bool {
        if readOnly {
            for index in 0..<document.pageCount {
                for widget in document.page(at: index)?.annotations ?? [] where widget.type == "Widget" {
                    widget.isReadOnly = true
                }
            }
            return false
        }
        return (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { widget in
                guard !widget.isReadOnly else { return false }
                switch widget.widgetFieldType {
                case .text, .choice: return true
                case .button: return widget.widgetControlType == .radioButtonControl
                    || widget.widgetControlType == .checkBoxControl
                default: return false
                }
            } ?? false
        }
    }

    static func apply(_ change: Change, document: PDFDocument, pageIDs: [String]) throws -> [String] {
        guard !isProtected(document), document.allowsDocumentAssembly, pageIDs.count == document.pageCount,
              pageIDs.count <= ReaderPDFRevision.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
        var updated = pageIDs
        switch change {
        case .rotate(let ids, let degrees):
            guard degrees == -90 || degrees == 90 else { throw ReaderFailure.unsupportedPDFEdit }
            for (index, id) in pageIDs.enumerated() where ids.contains(id) {
                guard let page = document.page(at: index) else { throw ReaderFailure.unsupportedPDFEdit }
                try page.setRotation((page.rotation + degrees + 360) % 360)
            }
        case .delete(let ids):
            let retained = pageIDs.filter { !ids.contains($0) }
            guard !retained.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            try document.applyPageOrder(pageIDs.indices.filter { !ids.contains(pageIDs[$0]) })
            updated = retained
        case .retain(let ids):
            return try apply(.delete(Set(pageIDs).subtracting(ids)), document: document, pageIDs: pageIDs)
        case .resize, .bodyText, .image:
            throw ReaderFailure.unsupportedPDFEdit
        case .link(let edit):
            try ReaderPDFPageContent.addLink(edit, to: document, pageIDs: pageIDs)
        case .outline:
            // Outlines are edited on the original PDF objects by the revision journal.
            throw ReaderFailure.unsupportedPDFEdit
        case .move(let ids, let direction):
            let order = try movedPages(pageIDs, selected: ids, direction: direction)
            return try apply(.reorder(order), document: document, pageIDs: pageIDs)
        case .reorder(let order):
            let current = Set(pageIDs)
            guard current.count == pageIDs.count, order.count == pageIDs.count, Set(order) == current else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let positions = Dictionary(uniqueKeysWithValues: pageIDs.enumerated().map { ($0.element, $0.offset) })
            try document.applyPageOrder(try order.map { id in
                guard let index = positions[id] else { throw ReaderFailure.unsupportedPDFEdit }
                return index
            })
            updated = order
        case .blank(let following):
            guard let index = pageIDs.firstIndex(of: following), let page = document.page(at: index),
                  pageIDs.count < ReaderPDFRevision.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
            let blank = try blankPage(in: page.bounds(for: .mediaBox))
            try blank.setRotation(page.rotation)
            try document.insertPage(blank, at: index + 1)
            updated.insert(UUID().uuidString, at: index + 1)
        case .insert(let incoming, let following):
            guard let index = pageIDs.firstIndex(of: following), !isProtected(incoming),
                  incoming.allowsDocumentAssembly, incoming.pageCount > 0,
                  pageIDs.count + incoming.pageCount <= ReaderPDFRevision.maximumPages
            else { throw ReaderFailure.unsupportedPDFEdit }
            try document.insertPages(from: incoming, at: index + 1)
            updated.insert(contentsOf: (0..<incoming.pageCount).map { _ in UUID().uuidString }, at: index + 1)
        }
        return updated
    }

    private static func blankPage(in bounds: CGRect) throws -> PDFPage {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let page = PDFPage()
        page.setBounds(bounds, for: .mediaBox)
        guard page.bounds(for: .mediaBox) == bounds else { throw ReaderFailure.unsupportedPDFEdit }
        return page
    }
}
