import CoreGraphics
import Foundation
import PDFKit

enum ReaderPDFEditing {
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

    enum Direction: String, Codable, Sendable { case earlier, later }

    enum OutlineEdit: Codable, Sendable {
        enum Movement: String, Codable, Sendable { case up, down, indent, outdent }

        case add(label: String, pageID: String, after: [Int]? = nil)
        case rename(path: [Int], expected: String?, label: String)
        case delete(path: [Int], expected: String?)
        case retarget(path: [Int], expected: String?, pageID: String, point: CGPoint? = nil)
        case relocate(OutlineMove)
        case move(path: [Int], expected: String?, direction: Movement)
    }

    // Both paths and the insertion slot refer to the tree before removal.
    struct OutlineMove: Codable, Sendable {
        let path: [Int]
        let expected: String?
        let parent: [Int]
        let index: Int

        // Keep expanded branches attached to their original entries across both index shifts.
        func updatedPath(_ old: [Int]) -> [Int] {
            guard let resultPath else { return old }
            if old.starts(with: path) { return resultPath + old.dropFirst(path.count) }
            var updated = old
            for (prefix, delta) in [(path, -1), (resultPath, 1)] {
                let depth = prefix.count - 1
                if updated.count > depth, updated.starts(with: prefix.dropLast()), updated[depth] >= prefix[depth] {
                    updated[depth] += delta
                }
            }
            return updated
        }

        var resultPath: [Int]? {
            guard let source = path.last, !parent.starts(with: path), parent.count < 256 else { return nil }
            var result = parent + [index]
            let depth = path.count - 1
            if result.count > depth, result.starts(with: path.dropLast()), result[depth] > source {
                result[depth] -= 1
            }
            return result == path ? nil : result
        }
    }

    struct OutlineTarget {
        let item: PDFOutline
        let pageIndex: Int
        let parameters: String
    }

    struct OutlineEntry: Equatable {
        let path: [Int]
        let label: String?
        let page: Int?
    }

    static func outlineEntries(in document: PDFDocument) -> [OutlineEntry] {
        var entries: [OutlineEntry] = []
        walkOutline(of: document) { item, path in
            let page = item.destination?.page.flatMap { $0.document === document ? document.index(for: $0) : nil }
            entries.append(.init(path: path, label: item.label, page: page))
        }
        return entries
    }

    static func outlineTargets(in document: PDFDocument, before edit: OutlineEdit) -> [ObjectIdentifier: OutlineTarget] {
        let authored = ReaderPDFAuthoredDestinations(document)
        let replaced: [Int]? = if case .retarget(let path, _, _, _) = edit { path } else { nil }
        var result: [ObjectIdentifier: OutlineTarget] = [:]
        walkOutline(of: document) { item, path in
            guard path != replaced, let page = item.destination?.page,
                  page.document === document, let view = authored.view(for: item, to: page) else { return }
            let index = document.index(for: page)
            guard (0..<document.pageCount).contains(index) else { return }
            result[ObjectIdentifier(item)] = OutlineTarget(item: item, pageIndex: index, parameters: view.parameters)
        }
        return result
    }

    static func recordOutlineTargets(_ targets: [ObjectIdentifier: OutlineTarget], in document: PDFDocument,
                                     into output: inout ReaderPDFInsertedPages) {
        guard !targets.isEmpty else { return }
        walkOutline(of: document) { item, path in
            guard let target = targets[ObjectIdentifier(item)], target.item === item else { return }
            output.recordOutline(at: IndexPath(indexes: path), target: target.pageIndex, view: target.parameters)
        }
    }

    private static func walkOutline(of document: PDFDocument, visit: (PDFOutline, [Int]) -> Void) {
        guard let root = document.outlineRoot else { return }
        var stack: [(PDFOutline, [Int])] = [(root, [])]
        var visited = Set<ObjectIdentifier>()
        while let (item, path) = stack.popLast(), visited.count < 20_000 {
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            if !path.isEmpty { visit(item, path) }
            guard path.count < 256 else { continue }
            for index in (0..<min(item.numberOfChildren, 20_000 - visited.count)).reversed() {
                if let child = item.child(at: index) { stack.append((child, path + [index])) }
            }
        }
    }

    enum PageExport: Sendable {
        case extract(Set<String>)
        case split(before: String)
    }

    enum ExportedPages: Sendable {
        case extracted(Data)
        case split(at: Int, earlier: Data, later: Data)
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

    private struct CopiedLink {
        let annotation: PDFAnnotation
        let target: PDFPage
        let point: CGPoint
        let zoom: CGFloat

        func bind() {
            let destination = PDFDestination(page: target, at: point)
            destination.zoom = zoom
            annotation.destination = nil
            annotation.action = PDFActionGoTo(destination: destination)
        }
    }

    enum Command: Codable, Sendable {
        case saveForm
        case resize(Set<String>, CGSize)
        case rotate(Set<String>, Int)
        case delete(Set<String>)
        case move(Set<String>, Direction)
        case reorder([String])
        case blank(after: String)
        case insert(after: String)
        case retain(Set<String>)
        // Retain decoding and replay for edits queued by earlier versions.
        case translate(ReaderPDFPageContent.Translation)
        case bodyText(ReaderPDFBodyText.Edit)
        case image(ReaderPDFPageContent.Image)
        case link(ReaderPDFPageContent.Link)
        case outline(OutlineEdit)

        var hasPreparedPageContent: Bool {
            switch self {
            case .resize, .translate, .bodyText, .image: true
            default: false
            }
        }

        var usesIndependentReplay: Bool {
            switch self {
            case .rotate, .move, .reorder, .blank, .delete, .retain, .insert: true
            default: hasPreparedPageContent
            }
        }

        var needsInsertedDocument: Bool {
            if case .insert = self { return true }
            return false
        }

        var preservesViewport: Bool {
            switch self {
            case .translate, .bodyText, .image, .link, .outline: true
            default: false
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

    static func replay(_ command: Command, document: PDFDocument, pageIDs: [String],
                       inserted: PDFDocument?) throws -> [String] {
        let change: Change
        switch command {
        case .saveForm:
            guard allowsFormSaving(protection(for: document)), document.allowsFormFieldEntry, document.pageCount == pageIDs.count
            else { throw ReaderFailure.unsupportedPDFEdit }
            return pageIDs
        case .rotate(let pages, let degrees): change = .rotate(pages, degrees)
        case .delete(let pages): change = .delete(pages)
        case .move(let pages, let direction): change = .move(pages, direction)
        case .reorder(let pages): change = .reorder(pages)
        case .blank(let page): change = .blank(after: page)
        case .insert(let page):
            guard let inserted else { throw ReaderFailure.unsupportedPDFEdit }
            change = .insert(inserted, after: page)
        case .retain(let pages): change = .retain(pages)
        case .link(let edit): change = .link(edit)
        case .outline(let edit): change = .outline(edit)
        case .resize, .translate, .bodyText, .image:
            guard !isProtected(document), document.allowsDocumentChanges, document.pageCount == pageIDs.count
            else { throw ReaderFailure.unsupportedPDFEdit }
            return pageIDs
        }
        return try apply(change, document: document, pageIDs: pageIDs)
    }

    static func orderAfterDrop(in pages: [String], dragged: String, selected: Set<String>,
                               onto target: String) -> [String]? {
        let moving: Set<String> = selected.contains(dragged) ? selected : [dragged]
        guard !moving.contains(target), moving.isSubset(of: Set(pages)),
              let sourceIndex = pages.firstIndex(of: dragged),
              let targetIndex = pages.firstIndex(of: target) else { return nil }
        let group = pages.filter(moving.contains)
        var order = pages.filter { !moving.contains($0) }
        guard let targetInOrder = order.firstIndex(of: target) else { return nil }
        order.insert(contentsOf: group, at: sourceIndex < targetIndex ? targetInOrder + 1 : targetInOrder)
        return order == pages ? nil : order
    }

    @concurrent
    static func exportPages(_ request: PageExport, source: Data, pageIDs: [String]) async throws -> ExportedPages {
        let allPages = Set(pageIDs)
        guard allPages.count == pageIDs.count else { throw ReaderFailure.unsupportedPDFEdit }

        func subset(_ ids: Set<String>) throws -> Data {
            try Task.checkCancellation()
            guard !ids.isEmpty, ids.isSubset(of: allPages), let copy = PDFDocument(data: source)
            else { throw ReaderFailure.unsupportedPDFEdit }
            let retained = try apply(.retain(ids), document: copy, pageIDs: pageIDs)
            let bytes = try ReaderPDFExportData.normalized(ReaderPDFExportData.representation(of: copy))
            guard PDFDocument(data: bytes)?.pageCount == retained.count else { throw ReaderFailure.unsupportedPDFEdit }
            try Task.checkCancellation()
            return bytes
        }

        switch request {
        case .extract(let ids):
            return try .extracted(subset(ids))
        case .split(let page):
            guard let index = pageIDs.firstIndex(of: page), index > 0 else { throw ReaderFailure.unsupportedPDFEdit }
            return try .split(at: index, earlier: subset(Set(pageIDs[..<index])), later: subset(Set(pageIDs[index...])))
        }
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

    private static func formProtection(_ form: CGPDFDictionaryRef, catalog: CGPDFDictionaryRef) -> Protection? {
        var xfa: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(form, "XFA", &xfa), let xfa, CGPDFObjectGetType(xfa) != .null {
            return .dynamicForm
        }
        var calculations: CGPDFArrayRef?
        let calculation = parsedFormCalculation(form)
        if CGPDFDictionaryGetArray(form, "CO", &calculations), let calculations,
           CGPDFArrayGetCount(calculations) > 0, calculation == nil { return .scriptedForm }
        if let names = dictionary(catalog, "Names"), dictionary(names, "JavaScript") != nil { return .scriptedForm }

        var actions = additionalActions(in: catalog)
        if let opening = dictionary(catalog, "OpenAction") { actions.append(opening) }
        var fields = dictionaries(in: form, under: "Fields")
        var visited = Set<CGPDFDictionaryRef>()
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

    private static func additionalActions(in entry: CGPDFDictionaryRef, ignoring supported: [String: String] = [:])
        -> [CGPDFDictionaryRef] {
        guard let additional = dictionary(entry, "AA") else { return [] }
        var actions: [CGPDFDictionaryRef] = []
        CGPDFDictionaryApplyBlock(additional, { key, value, _ in
            var action: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(value, .dictionary, &action), let action,
               !matchesScript(action, supported[String(cString: key)]) {
                actions.append(action)
            }
            return true
        }, nil)
        return actions
    }

    private static func dictionary(_ entry: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var result: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(entry, key, &result) ? result : nil
    }

    private static func dictionaries(in entry: CGPDFDictionaryRef, under key: String) -> [CGPDFDictionaryRef] {
        var values: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(entry, key, &values), let values else { return [] }
        return (0..<CGPDFArrayGetCount(values)).compactMap { index in
            var result: CGPDFDictionaryRef?
            return CGPDFArrayGetDictionary(values, index, &result) ? result : nil
        }
    }

    private static func name(_ entry: CGPDFDictionaryRef, _ key: String) -> String? {
        var result: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(entry, key, &result), let result else { return nil }
        return String(validatingCString: result)
    }

    private static func string(_ entry: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(entry, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    private static func matchesScript(_ action: CGPDFDictionaryRef, _ script: String?) -> Bool {
        guard let script, name(action, "S") == "JavaScript",
              !CGPDFDictionaryGetObject(action, "Next", nil) else { return false }
        return scriptSource(action) == script
    }

    private static func scriptSource(_ action: CGPDFDictionaryRef) -> String? {
        if let text = string(action, "JS") { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(action, "JS", &stream), let stream else { return nil }
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw, data.count <= 4096 else { return nil }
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

    private static func parsedFormCalculation(_ form: CGPDFDictionaryRef)
        -> (calculation: FormCalculation, allowedActions: [CGPDFDictionaryRef: [String: String]])? {
        var order: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(form, "CO", &order), let order, (1...64).contains(CGPDFArrayGetCount(order)),
              let evaluator = PDFFormula.evaluator() else { return nil }
        let ordered = dictionaries(in: form, under: "CO")
        guard ordered.count == CGPDFArrayGetCount(order), Set(ordered).count == ordered.count else { return nil }

        var fields: [String: CGPDFDictionaryRef] = [:]
        var names: [CGPDFDictionaryRef: String] = [:]
        var visited = Set<CGPDFDictionaryRef>()
        func visit(_ field: CGPDFDictionaryRef, prefix: String, inheritedType: String?, depth: Int) -> Bool {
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

        var allowedActions: [CGPDFDictionaryRef: [String: String]] = [:]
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

    static func mergePreparedCopies(_ sources: [(title: String, document: PDFDocument)],
                                    reviews: [Int: [String: ReaderPDFAnnotations.Review]] = [:]) throws -> Data {
        guard sources.count >= 2, let first = sources.first else { throw ReaderFailure.unsupportedPDFEdit }
        var total = 0
        for source in sources {
            try Task.checkCancellation()
            let count = source.document.pageCount
            guard count > 0, count <= ReaderPDFRevision.maximumPages - total, source.document.allowsDocumentAssembly,
                  !isProtected(source.document) else { throw ReaderFailure.unsupportedPDFEdit }
            total += count
        }

        let output = first.document
        let root = PDFOutline()
        var insertedPages = ReaderPDFInsertedPages()
        try appendOutline(of: output, title: first.title, to: root, in: output, startingAt: 0,
                          preservedDestinations: &insertedPages)
        var usedFields = ReaderPDFExportData.formRoots(in: output)
        var retained: [PDFDocument] = []
        for source in sources.dropFirst() {
            try Task.checkCancellation()
            let start = output.pageCount
            let incoming = try ReaderPDFExportData.isolatingForms(in: source.document, avoiding: usedFields)
            usedFields.formUnion(ReaderPDFExportData.formRoots(in: incoming))
            insertedPages.append(document: incoming, startingAt: start)
            retained.append(incoming)
            try insertPageCopies(from: incoming, into: output, at: start)
            try appendOutline(of: source.document, title: source.title, to: root, in: output, startingAt: start,
                              preservedDestinations: &insertedPages)
        }
        output.outlineRoot = root
        try Task.checkCancellation()
        let bytes = try withExtendedLifetime(retained) {
            try ReaderPDFExportData.normalized(ReaderPDFExportData.representation(
                of: output, formSource: output.documentURL, insertedPages: insertedPages, reviews: reviews))
        }
        guard let check = PDFDocument(data: bytes), check.pageCount == total,
              check.outlineRoot?.numberOfChildren == sources.count else { throw ReaderFailure.unsupportedPDFEdit }
        try Task.checkCancellation()
        return bytes
    }

    private static func appendOutline(of source: PDFDocument, title: String, to root: PDFOutline,
                                      in output: PDFDocument, startingAt start: Int,
                                      preservedDestinations: inout ReaderPDFInsertedPages) throws {
        guard let first = output.page(at: start) else { throw ReaderFailure.unsupportedPDFEdit }
        let group = PDFOutline()
        group.label = title
        let unspecified = kPDFDestinationUnspecifiedValue
        group.destination = PDFDestination(page: first, at: CGPoint(x: unspecified, y: unspecified))
        let groupIndex = root.numberOfChildren
        root.insertChild(group, at: groupIndex)
        guard let outline = source.outlineRoot else { return }

        let authored = ReaderPDFAuthoredDestinations(source)
        var work = [(source: outline, copy: group, raw: authored.outlineRoot, path: IndexPath(index: groupIndex))]
        var visited: Set<PDFOutline> = [outline]
        var visitedRaw = Set<CGPDFDictionaryRef>()
        while let parent = work.popLast() {
            try Task.checkCancellation()
            var nextRaw = parent.raw.flatMap { dictionary($0, "First") }
            for index in 0..<parent.source.numberOfChildren {
                guard let item = parent.source.child(at: index), visited.insert(item).inserted else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                let copy = PDFOutline()
                copy.label = item.label
                let path = parent.path.appending(index)
                let raw = nextRaw.flatMap { entry -> CGPDFDictionaryRef? in
                    var label: CGPDFStringRef?
                    guard visitedRaw.insert(entry).inserted, CGPDFDictionaryGetString(entry, "Title", &label),
                          let label, let decoded = CGPDFStringCopyTextString(label), decoded as String == item.label
                    else { return nil }
                    return entry
                }
                nextRaw = raw.flatMap { dictionary($0, "Next") }
                if let destination = item.destination, let page = destination.page, page.document === source {
                    let originalIndex = source.index(for: page)
                    if (0..<source.pageCount).contains(originalIndex), let target = output.page(at: start + originalIndex) {
                        let mapped = PDFDestination(page: target, at: destination.point)
                        mapped.zoom = destination.zoom
                        copy.destination = mapped
                        if let raw, let fit = authored.view(of: raw), fit.target == page.pageRef?.dictionary {
                            preservedDestinations.recordOutline(at: path, target: start + originalIndex, view: fit.parameters)
                        }
                    }
                }
                parent.copy.insertChild(copy, at: parent.copy.numberOfChildren)
                work.append((item, copy, raw, path))
            }
        }
    }

    static func movedPages(_ pages: [String], selected ids: Set<String>, direction: Direction) throws -> [String] {
        guard !ids.isEmpty, ids.isSubset(of: Set(pages)) else { throw ReaderFailure.unsupportedPDFEdit }
        var updated = pages
        switch direction {
        case .earlier:
            for index in updated.indices.dropFirst() where
                ids.contains(updated[index]) && !ids.contains(updated[index - 1]) {
                updated.swapAt(index, index - 1)
            }
        case .later:
            for index in updated.indices.dropLast().reversed() where
                ids.contains(updated[index]) && !ids.contains(updated[index + 1]) {
                updated.swapAt(index, index + 1)
            }
        }
        return updated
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
                page.rotation = (page.rotation + degrees + 360) % 360
            }
        case .delete(let ids):
            let retained = pageIDs.filter { !ids.contains($0) }
            guard !retained.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            let removed = Set(pageIDs.indices.filter { ids.contains(pageIDs[$0]) })
            if !removed.isEmpty { try pruneDestinations(in: document, removing: removed) }
            for index in removed.sorted(by: >) {
                document.removePage(at: index)
            }
            updated = retained
        case .retain(let ids):
            return try apply(.delete(Set(pageIDs).subtracting(ids)), document: document, pageIDs: pageIDs)
        case .resize, .bodyText, .image:
            throw ReaderFailure.unsupportedPDFEdit
        case .link(let edit):
            try ReaderPDFPageContent.addLink(edit, to: document, pageIDs: pageIDs)
        case .outline(let edit):
            try applyOutline(edit, in: document, pageIDs: pageIDs)
        case .move(let ids, let direction):
            let order = try movedPages(pageIDs, selected: ids, direction: direction)
            return try apply(.reorder(order), document: document, pageIDs: pageIDs)
        case .reorder(let order):
            let current = Set(pageIDs)
            guard current.count == pageIDs.count, order.count == pageIDs.count, Set(order) == current else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            var positions = Dictionary(uniqueKeysWithValues: updated.enumerated().map { ($0.element, $0.offset) })
            for (index, id) in order.enumerated() where updated[index] != id {
                try Task.checkCancellation()
                guard let previous = positions[id] else { throw ReaderFailure.unsupportedPDFEdit }
                document.exchangePage(at: index, withPageAt: previous)
                positions[updated[index]] = previous
                positions[id] = index
                updated.swapAt(index, previous)
            }
        case .blank(let following):
            guard let index = pageIDs.firstIndex(of: following), let page = document.page(at: index),
                  pageIDs.count < ReaderPDFRevision.maximumPages else { throw ReaderFailure.unsupportedPDFEdit }
            let blank = try blankPage(in: page.bounds(for: .mediaBox))
            blank.rotation = page.rotation
            document.insert(blank, at: index + 1)
            updated.insert(UUID().uuidString, at: index + 1)
        case .insert(let incoming, let following):
            guard let index = pageIDs.firstIndex(of: following), !isProtected(incoming),
                  incoming.allowsDocumentAssembly, incoming.pageCount > 0,
                  pageIDs.count + incoming.pageCount <= ReaderPDFRevision.maximumPages
            else { throw ReaderFailure.unsupportedPDFEdit }
            try insertPageCopies(from: incoming, into: document, at: index + 1)
            updated.insert(contentsOf: (0..<incoming.pageCount).map { _ in UUID().uuidString }, at: index + 1)
        }
        return updated
    }

    private static func insertPageCopies(from incoming: PDFDocument, into document: PDFDocument, at start: Int) throws {
        let sourcePages = try pages(in: incoming)
        let copies = try sourcePages.map { page in
            try Task.checkCancellation()
            guard let copy = page.copy() as? PDFPage else { throw ReaderFailure.unsupportedPDFEdit }
            return copy
        }
        let links = try copiedLinks(from: incoming, pages: sourcePages, to: copies)
        for (offset, copy) in copies.enumerated() { document.insert(copy, at: start + offset) }
        for link in links { link.bind() }
    }

    private static func pages(in document: PDFDocument) throws -> [PDFPage] {
        try (0..<document.pageCount).map { index in
            guard let page = document.page(at: index) else { throw ReaderFailure.unsupportedPDFEdit }
            return page
        }
    }

    private static func applyOutline(_ edit: OutlineEdit, in document: PDFDocument, pageIDs: [String]) throws {
        guard document.allowsDocumentChanges else { throw ReaderFailure.unsupportedPDFEdit }

        func destination(_ pageID: String, at point: CGPoint? = nil) throws -> PDFDestination {
            guard let index = pageIDs.firstIndex(of: pageID), let page = document.page(at: index)
            else { throw ReaderFailure.unsupportedPDFEdit }
            let box = page.bounds(for: .cropBox)
            if let point {
                guard point.x.isFinite, point.y.isFinite, box.insetBy(dx: -0.01, dy: -0.01).contains(point)
                else { throw ReaderFailure.unsupportedPDFEdit }
                return PDFDestination(page: page, at: point)
            }
            return PDFDestination(page: page, at: CGPoint(x: box.minX, y: box.maxY))
        }

        func title(_ label: String) throws -> String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 1_024,
                  !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ReaderFailure.unsupportedPDFEdit }
            return trimmed
        }

        func node(_ path: [Int]) throws -> PDFOutline {
            guard path.count <= 256,
                  let root = document.outlineRoot else { throw ReaderFailure.unsupportedPDFEdit }
            var item = root
            for index in path {
                guard (0..<item.numberOfChildren).contains(index), let child = item.child(at: index) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                item = child
            }
            return item
        }
        func target(_ path: [Int], matching label: String?) throws -> PDFOutline {
            let item = try node(path)
            guard !path.isEmpty, item.label == label else { throw ReaderFailure.unsupportedPDFEdit }
            return item
        }

        switch edit {
        case .add(let label, let pageID, let after):
            let root = document.outlineRoot ?? PDFOutline()
            let item = PDFOutline()
            item.label = try title(label)
            item.destination = try destination(pageID)
            if let after {
                let previous = try node(after)
                guard !after.isEmpty, let parent = previous.parent else { throw ReaderFailure.unsupportedPDFEdit }
                parent.insertChild(item, at: previous.index + 1)
            } else {
                root.insertChild(item, at: root.numberOfChildren)
                if document.outlineRoot == nil { document.outlineRoot = root }
            }
        case .rename(let path, let expected, let label):
            let item = try target(path, matching: expected)
            item.label = try title(label)
        case .delete(let path, let expected):
            try target(path, matching: expected).removeFromParent()
        case .retarget(let path, let expected, let pageID, let point):
            let item = try target(path, matching: expected)
            item.destination = try destination(pageID, at: point)
        case .relocate(let move):
            let item = try target(move.path, matching: move.expected)
            guard let slot = move.resultPath?.last else { throw ReaderFailure.unsupportedPDFEdit }
            let parent = try node(move.parent)
            guard (0...parent.numberOfChildren).contains(move.index) else { throw ReaderFailure.unsupportedPDFEdit }
            item.removeFromParent()
            parent.insertChild(item, at: slot)
        case .move(let path, let expected, let direction):
            let item = try target(path, matching: expected)
            guard let parent = item.parent else { throw ReaderFailure.unsupportedPDFEdit }
            let index = item.index
            let destination: (PDFOutline, Int)
            switch direction {
            case .up, .down:
                let sibling = index + (direction == .up ? -1 : 1)
                guard (0..<parent.numberOfChildren).contains(sibling) else { throw ReaderFailure.unsupportedPDFEdit }
                destination = (parent, sibling)
            case .indent:
                guard index > 0, path.count < 256, let sibling = parent.child(at: index - 1)
                else { throw ReaderFailure.unsupportedPDFEdit }
                destination = (sibling, sibling.numberOfChildren)
            case .outdent:
                guard let grandparent = parent.parent else { throw ReaderFailure.unsupportedPDFEdit }
                destination = (grandparent, parent.index + 1)
            }
            item.removeFromParent()
            destination.0.insertChild(item, at: destination.1)
        }

        // PDFKit can serialize the original catalog after an outline-only edit.
        // Invalidate its page-tree snapshot without moving any of the original pages.
        let count = document.pageCount
        document.insert(PDFPage(), at: count)
        guard document.pageCount == count + 1 else { throw ReaderFailure.unsupportedPDFEdit }
        document.removePage(at: count)
    }

    private static func pruneDestinations(in document: PDFDocument, removing removed: Set<Int>) throws {
        let pages = try pages(in: document)
        func removes(_ destination: PDFDestination?) -> Bool {
            guard let target = destination?.page, target.document === document else { return false }
            return removed.contains(document.index(for: target))
        }
        for (index, page) in pages.enumerated() where !removed.contains(index) {
            for annotation in linkAnnotations(on: page) {
                if removes(annotation.destination) { page.removeAnnotation(annotation) }
            }
        }
        func pruneChildren(of outline: PDFOutline) {
            for index in (0..<outline.numberOfChildren).reversed() {
                guard let item = outline.child(at: index) else { continue }
                let wasGroup = item.numberOfChildren > 0
                pruneChildren(of: item)
                if item.numberOfChildren == 0 {
                    if removes(item.destination) || (wasGroup && item.destination == nil && item.action == nil) {
                        item.removeFromParent()
                    }
                } else if removes(item.destination) {
                    // Keep the heading and its surviving descendants without a link to the removed page.
                    item.action = nil
                    item.destination = nil
                }
            }
        }
        withExtendedLifetime(pages) {
            if let outline = document.outlineRoot { pruneChildren(of: outline) }
        }
    }

    private static func copiedLinks(from incoming: PDFDocument, pages: [PDFPage], to copies: [PDFPage]) throws
        -> [CopiedLink] {
        // PDFKit may lose the destination's source page when it copies the annotation.
        try zip(pages, copies).flatMap { page, copy -> [CopiedLink] in
            let originals = linkAnnotations(on: page)
            let copied = linkAnnotations(on: copy)
            guard originals.count == copied.count else { throw ReaderFailure.unsupportedPDFEdit }
            return zip(originals, copied).compactMap { source, annotation in
                guard let original = source.destination, let target = original.page, target.document === incoming
                else { return nil }
                let index = incoming.index(for: target)
                guard copies.indices.contains(index) else { return nil }
                return CopiedLink(annotation: annotation, target: copies[index], point: original.point, zoom: original.zoom)
            }
        }
    }

    private static func linkAnnotations(on page: PDFPage) -> [PDFAnnotation] {
        page.annotations.filter { $0.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Link" }
    }

    private static func blankPage(in bounds: CGRect) throws -> PDFPage {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let buffer = NSMutableData()
        var mediaBox = bounds
        guard let consumer = CGDataConsumer(data: buffer),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { throw ReaderFailure.unsupportedPDFEdit }
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        guard let page = PDFDocument(data: buffer as Data)?.page(at: 0)?.copy() as? PDFPage else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return page
    }
}
