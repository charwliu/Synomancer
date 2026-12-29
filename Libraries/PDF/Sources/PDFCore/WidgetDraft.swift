import CoreGraphics
import Foundation
import PDFObjectStore

/// Unattached widgets remain editable until the document builds its export graph.
struct WidgetDraft {
    var type = PDFAnnotationWidgetSubtype.text
    var control = PDFWidgetControlType.checkBoxControl
    var state = PDFWidgetCellState.offState
    var name, value, defaultValue: String?
    var choices, values: [String]?
    var limit = 0
    var password = false, comb = false
    var readOnly = false, multiline = false, list = false, toggle = true, unison = false
    var on = "Yes"

    init() {}

    private var originalChoice: PDFChoiceField?

    init(copying item: PDFAnnotation, choice: PDFChoiceField?) {
        type = item.widgetFieldType
        name = item.fieldName
        readOnly = item.isReadOnly
        switch type {
        case .text:
            password = item.isPasswordField
            comb = item.hasComb
            multiline = item.isMultiline
            limit = item.maximumLength
        case .choice:
            originalChoice = choice
            list = item.isListChoice
            choices = item.choices
            values = item.values
        case .button:
            control = item.widgetControlType
            toggle = item.allowsToggleToOff
            unison = item.radiosInUnison
            on = item.buttonWidgetStateString
            state = item.buttonWidgetState
        default: break
        }
        if !password {
            value = item.widgetStringValue
            defaultValue = item.widgetDefaultStringValue
        }
    }

    static func buttonDefault(_ group: [WidgetDraft]) throws -> String? {
        let names = Set(group.compactMap(\.defaultValue))
        guard let state = names.first else { return nil }
        guard names.count == 1 else { throw PDFUnsupported("inconsistent button defaults") }
        guard state == "Off" || group.contains(where: { $0.on == state }) else {
            throw PDFUnsupported("unknown default state")
        }
        return state
    }

    func defaultChoice() throws -> String? {
        guard let text = defaultValue else { return nil }
        guard let choices else { throw PDFUnsupported("missing choice options") }
        let exports = originalChoice?.options.map(\.value) ?? values ?? choices
        guard let index = choices.firstIndex(of: text) ?? exports.firstIndex(of: text),
              choices.indices.contains(index) else { throw PDFUnsupported("invalid choice default") }
        return choices[index]
    }

    private var radio: Bool { type == .button && control == .radioButtonControl }
    private var flags: Int {
        var n = readOnly ? 1 : 0
        if type == .text && multiline { n |= 4096 }
        if type == .text && password { n |= 8192 }
        if type == .text && comb { n |= 16777216 }
        if type == .choice && !list { n |= 131072 }
        if type == .choice && !list && originalChoice?.isEditable == true { n |= 262144 }
        if type == .choice && list && originalChoice?.allowsMultiple == true { n |= 2097152 }
        if type == .button && control == .pushButtonControl { n |= 65536 }
        if radio {
            n |= 32768
            if !toggle { n |= 16384 }
            if unison { n |= 33554432 }
        }
        return n
    }

    private func attributes(_ store: PDFObjectStore, title: String, group: [WidgetDraft], font: String) throws -> String {
        var body = try "/T \(stringToken(title)) /Ff \(flags)"
        switch type {
        case .text:
            guard !password || (value == nil && defaultValue == nil),
                  !comb || (limit > 0 && !multiline && !password) else { throw PDFUnsupported("field flags") }
            guard limit >= 0, limit <= 65536 else { throw PDFUnsupported("field length") }
            body += "/FT /Tx /DA (/\(font) 0 Tf 0 g)"
            if limit > 0 { body += " /MaxLen \(limit)" }
            for (key, text) in [("V", value), ("DV", defaultValue)] {
                guard let text else { continue }
                guard limit == 0 || text.utf16.count <= limit, multiline || !text.contains(where: \.isNewline),
                      !text.contains("\u{0}") else { throw PDFUnsupported("field text") }
                body += try " /\(key) \(stringToken(text))"
            }
        case .choice:
            // PDFKit exposes only explicit export values. Preserve each
            // pair's position when /Opt also contains plain labels.
            let prior = originalChoice.flatMap { field in
                choices == field.options.map(\.label) &&
                    values == field.options.filter(\.explicitExport).map(\.value) ? field : nil
            }
            guard let choices, (1...4096).contains(choices.count),
                  prior != nil || values == nil || values?.count == choices.count
            else { throw PDFUnsupported("field choices") }
            let exports = prior?.options.map(\.value) ?? values ?? choices
            body += "/FT /Ch /DA (/\(font) 0 Tf 0 g) /Opt ["
            for (i, label) in choices.enumerated() {
                let text = try stringToken(label)
                let explicit = prior?.options[i].explicitExport ?? (values != nil)
                body += try explicit ? "[\(stringToken(exports[i])) \(text)]" : text
                guard body.utf8.count <= 2 << 20 else { throw PDFUnsupported("field option budget") }
            }
            body += "]"
            for (key, text) in [("V", value), ("DV", defaultValue)] {
                guard let text else { continue }
                if key == "V", let prior, prior.isCombo == !list,
                   text == (prior.labels.count == 1 ? prior.labels[0] : "") {
                    if let custom = prior.customText {
                        body += try " /V \(stringToken(custom))"
                    } else if !prior.indices.isEmpty {
                        let tokens = try prior.values.map { try stringToken($0) }
                        body += " /V " + (tokens.count == 1 ? tokens[0] : "[\(tokens.joined(separator: " "))]")
                        body += " /I [\(prior.indices.map(String.init).joined(separator: " "))]"
                    }
                    if list { body += " /TI \(prior.top)" }
                    continue
                }
                if key == "V", !list, originalChoice?.isEditable == true,
                   !choices.contains(text), !exports.contains(text) {
                    body += try " /V \(stringToken(text))"
                    continue
                }
                let index = try require(choices.firstIndex(of: text) ?? exports.firstIndex(of: text), "field choice")
                body += try " /\(key) \(stringToken(exports[index]))"
                if key == "V" { body += " /I [\(index)]" + (list ? " /TI \(index)" : "") }
            }
        case .button:
            if control == .pushButtonControl {
                body += "/FT /Btn /DA (/\(font) 0 Tf 0 g)"
                break
            }
            guard radio || control == .checkBoxControl,
                  group.allSatisfy({ $0.control == control && $0.flags == flags && $0.state != .mixedState &&
                      (1...127).contains($0.on.utf8.count) && $0.on != "Off" && !$0.on.contains("\u{0}") })
            else { throw PDFUnsupported("button configuration") }
            let selected = group.filter { $0.state == .onState }
            guard selected.count <= 1 || (unison && Set(selected.map(\.on)).count == 1) else {
                throw PDFUnsupported("multiple radio selections")
            }
            body += "/FT /Btn /V " + store.buttonName(selected.first?.on ?? "Off")
            if let state = try Self.buttonDefault(group) { body += " /DV " + store.buttonName(state) }
        default: throw PDFUnsupported("new widget type")
        }
        return body
    }

    static func adding(to data: Data, pages: [PDFPage], only: PDFAnnotation? = nil, before limit: Int? = nil) throws -> Data {
        let pending = pages.sorted { $0.index < $1.index }.flatMap { page in
            (page.marks ?? []).prefix(limit ?? Int.max).filter { $0.isNewWidget && (only == nil || $0 === only) }.map { (page.index, $0) }
        }
        guard !pending.isEmpty else { return data }
        guard pending.count <= 4096 else { throw PDFUnsupported("widget count") }
        let original = try PDFEditingDocument.open(data)
        defer { withExtendedLifetime(original) {} }
        var names = Set<String>()
        if let catalog = original.catalog, let form = dict(catalog, "AcroForm"), let roots = PDFCore.list(form, "Fields") {
            for i in 0..<CGPDFArrayGetCount(roots) {
                var field: Dict?
                guard CGPDFArrayGetDictionary(roots, i, &field), let field else { throw PDFUnsupported("field tree") }
                if let key = string(field, "T") { names.insert(key) }
            }
        }
        var groups = [String: [Int]]()
        for (index, pair) in pending.enumerated() {
            let mark = pair.1
            guard let title = mark.fieldName, !title.isEmpty, title.utf8.count <= 1024,
                  !title.contains("."), !title.contains("\u{0}"), !names.contains(title),
                  mark.bounds.width > 0, mark.bounds.height > 0,
                  mark.bounds.width < 1e6, mark.bounds.height < 1e6 else { throw PDFUnsupported("widget name or bounds") }
            groups[title, default: []].append(index)
        }

        // First build a transient graph to resolve inherited properties using the
        // normal reader. Emit the final graph from the original bytes in one revision.
        func build(_ preview: CGPDFDocument?) throws -> Data {
            let store = try PDFObjectStore(data)
            let root = try require(store.catalogReference)
            let catalog = try require(store.object(root).dictionary)
            let form = try catalog["AcroForm"].map(store.dictionary) ?? [:]
            guard form["XFA"] == nil, form["CO"] == nil else { throw PDFUnsupported("active form") }
            let resources = try form["DR"].map(store.dictionary) ?? [:]
            let fonts = try resources["Font"].map(store.dictionary) ?? [:]
            var font = "Helv"
            var suffix = 0
            while fonts[font] != nil { suffix += 1; font = "Helv" + String(suffix) }
            let helvetica = try store.allocate()
            try store.replace(helvetica, with: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8))
            let bindings = try PDFObjectStore.encode(fonts, replacing: [font: Data(helvetica.token.utf8)])
            let dr = try PDFObjectStore.encode(resources, replacing: ["Font": bindings])
            func append(_ refs: [PDFObjectReference], to old: PDFValue?) throws -> (Data, Int) {
                let items = try old.map { try require(store.resolve($0).array) } ?? []
                guard items.count + refs.count <= 4096 else { throw PDFUnsupported("widget array size") }
                var result = Data("[".utf8)
                for item in items { result.append(item.raw); result.append(32) }
                for ref in refs { result.append(Data((ref.token + " ").utf8)) }
                result.append(93)
                return (result, items.count)
            }
            let refs = try pending.map { _ in try store.allocate() }
            var positions = [Int: Int]()
            for (page, members) in Dictionary(grouping: pending.indices, by: { pending[$0].0 }) {
                let ref = store.pages[page]
                let fields = try require(store.object(ref).dictionary)
                let (array, count) = try append(members.map { refs[$0] }, to: fields["Annots"])
                for (offset, i) in members.enumerated() { positions[i] = count + offset }
                try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: ["Annots": array]))
            }
            var roots = [PDFObjectReference]()
            for title in groups.keys.sorted() {
                try Task.checkCancellation()
                let members = try require(groups[title])
                let drafts = members.map { pending[$0].1.draft }
                let first = try require(drafts.first)
                guard members.count == 1 || drafts.allSatisfy(\.radio) else { throw PDFUnsupported("duplicate field name") }
                let attributes = try first.attributes(store, title: title, group: drafts, font: font)
                let binding: String
                if first.radio {
                    let parent = try store.allocate()
                    let children = members.map { refs[$0].token }.joined(separator: " ")
                    try store.replace(parent, with: Data("<< \(attributes) /Kids [\(children)] >>".utf8))
                    roots.append(parent)
                    binding = "/Parent " + parent.token
                } else {
                    roots.append(refs[members[0]])
                    binding = attributes
                }
                let selected = drafts.first { $0.state == .onState }?.on
                for index in members {
                    let (page, mark) = pending[index]
                    let b = mark.bounds, draft = mark.draft
                    let rect = try "\(pointString(b.origin)) \(pointString(CGPoint(x: b.maxX, y: b.maxY)))"
                    var body = "<< /Type /Annot /Subtype /Widget /F \(mark.annotationFlags) /Rect [\(rect)] /P \(store.pages[page].token) \(binding)"
                    if let mode = mark.highlightingMode {
                        guard PDFAnnotationHighlightingMode.tokens.contains(mode) else { throw PDFUnsupported("widget highlighting") }
                        body += " /H " + mode
                    }
                    if let id = mark.annotationName { body += try " /NM " + stringToken(id) }
                    if let date = try mark.checkedDate() { body += " /M (\(snapshotDate(date)))" }
                    if let action = mark.action {
                        guard draft.type == .button, draft.control == .pushButtonControl else {
                            throw PDFUnsupported("action on non-button widget")
                        }
                        body += try " /A " + action.linkAction().encodedAction()
                    }
                    let appearance = try WidgetAppearance(mark.widgetLook, on: mark)
                    if !appearance.removed {
                        body += " /MK " + String(decoding: try appearance.encoded(), as: UTF8.self)
                    }
                    let toggle = draft.type == .button && draft.control != .pushButtonControl
                    if toggle {
                        let active = draft.state == .onState || (draft.unison && selected == draft.on)
                        body += " /AS " + store.buttonName(active ? draft.on : "Off")
                    }
                    if let preview {
                        var item: Dict?
                        guard let fields = preview.page(at: page + 1)?.dictionary, let list = PDFCore.list(fields, "Annots"),
                              let position = positions[index], CGPDFArrayGetDictionary(list, position, &item), let item
                        else { throw PDFUnsupported("new widget appearance") }
                        let ap = try appearance.appearances(item, defaults: nil, store: store, button: toggle ? draft.on : nil)
                        body += " /AP " + String(decoding: ap, as: UTF8.self)
                    }
                    try store.replace(refs[index], with: Data((body + " >>").utf8))
                }
            }
            let fields = try append(roots, to: form["Fields"]).0
            let updated = try PDFObjectStore.encode(form, replacing: ["Fields": fields, "DR": dr])
            try store.replace(root, with: PDFObjectStore.encode(catalog, replacing: ["AcroForm": updated]))
            return try store.export()
        }
        let preview = try PDFEditingDocument.open(build(nil))
        return try build(preview)
    }
}
