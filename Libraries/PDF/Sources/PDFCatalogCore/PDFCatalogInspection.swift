import CoreGraphics
import Foundation

/// A value-only decision. No borrowed Core Graphics object escapes the scan.
/// A form may depend on another field or carry a hidden signature without any
/// widget on a page. Conversely, a widget may be missing from /Fields.
public struct PDFCatalogInspection: Sendable {
    public private(set) var allowsEditing = false
    public private(set) var hasLibraryAnnotations = false
    public private(set) var linksOnly = false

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
                guard let order = array(form, "CO"), CGPDFArrayGetCount(order) == 0 else { return }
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
                    guard try scan.widget(item) else { return }
                default: hasLibraryAnnotations = true
                }
            }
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

    mutating func widget(_ item: Dict) throws -> Bool {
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
            guard let direct = dictionary(field, "A"), try action(direct) else { return false }
        }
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
