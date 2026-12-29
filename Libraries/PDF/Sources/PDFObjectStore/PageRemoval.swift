import Foundation

extension PDFObjectStore {
    package func removeWidgets(_ widgets: Set<PDFObjectReference>) throws {
        guard !widgets.isEmpty else { return }
        guard let root = trailer["Root"], let id = root.reference else { throw PDFObjectError.invalid }
        var catalog = try dictionary(root)
        let pruning = Removal(store: self, removed: [])
        // The original page lists must contain each removed widget exactly once.
        var pending = widgets
        for page in pages {
            try pruning.step(0)
            guard let list = try object(page).dictionary?["Annots"] else { continue }
            for item in try pruning.array(list) {
                try pruning.step(0)
                if let ref = item.reference, widgets.contains(ref), pending.remove(ref) == nil {
                    throw PDFObjectError.unsupported
                }
            }
        }
        pruning.discardedWidgets = widgets
        var patch = [String: Data]()
        try pruning.pruneForm(&catalog, patch: &patch)
        guard pending.isEmpty, widgets.isSubset(of: pruning.fieldNodes) else { throw PDFObjectError.unsupported }
        if !patch.isEmpty || catalog["AcroForm"] == nil {
            try replace(id, with: Self.encode(catalog, replacing: patch))
        }
    }

    /// Unlike a single interactive delete, the book journal also prunes
    /// navigation to the discarded pages. Keep all surviving page identities.
    package func retainPages(_ kept: Set<PDFObjectReference>, exporting: Bool) throws
        -> (pages: [PDFObjectReference], deletedLinks: [PDFObjectReference: IndexSet]) {
        let removed = Set(pages).subtracting(kept)
        guard !kept.isEmpty, kept.count + removed.count == pages.count,
              let root = trailer["Root"], let id = root.reference else { throw PDFObjectError.invalid }
        if removed.isEmpty { return (pages, [:]) }
        var catalog = try dictionary(root)
        guard let tree = catalog["Pages"] else { throw PDFObjectError.unsupported }
        let order = pages.filter(kept.contains)
        let pruning = Removal(store: self, removed: removed)
        pruning.exporting = exporting
        var patch = [String: Data]()
        try pruning.destinations(&catalog, patch: &patch)
        if let action = catalog["OpenAction"], try pruning.targetsRemoved(action) {
            catalog.removeValue(forKey: "OpenAction")
        }
        if let outlines = catalog["Outlines"] {
            guard let ref = outlines.reference else { throw PDFObjectError.unsupported }
            if try pruning.outlines(ref, depth: 0) == 0 { catalog.removeValue(forKey: "Outlines") }
        }
        guard try pruning.pages(tree, depth: 0) == order.count else { throw PDFObjectError.invalid }
        if let structure = catalog["StructTreeRoot"] {
            try pruning.retainStructure(structure)
        }
        try pruning.pruneForm(&catalog, patch: &patch)
        patch["PageLabels"] = try labelTree(catalog, order: order, duplicateOf: nil)
        try replace(id, with: Self.encode(catalog, replacing: patch))
        return (order, pruning.deletedLinks)
    }
}

private final class Removal {
    typealias Ref = PDFObjectReference
    let store: PDFObjectStore
    let removed: Set<Ref>
    var names = Set<Data>()
    var legacy = Set<String>()
    var visited = Set<Ref>()
    var exporting = false
    var retainedAnnotations = Set<Ref>()
    var deletedLinks = [Ref: IndexSet]()
    var discardedWidgets = Set<Ref>()
    var fieldNodes = Set<Ref>()
    var needsTextAppearance = false
    var remaining = 1_000_000

    init(store: PDFObjectStore, removed: Set<Ref>) {
        self.store = store
        self.removed = removed
    }

    func step(_ depth: Int) throws {
        try Task.checkCancellation()
        remaining -= 1
        guard remaining >= 0, depth < 64 else { throw PDFObjectError.limit }
    }

    func array(_ value: PDFValue) throws -> [PDFValue] {
        guard let items = try store.resolve(value).array else { throw PDFObjectError.invalid }
        return items
    }

    func token(_ values: [Data]) throws -> Data {
        var bytes = Data([91])
        for value in values {
            guard value.count < (32 << 20) - bytes.count else { throw PDFObjectError.limit }
            bytes.append(value)
            bytes.append(32)
        }
        bytes.append(93)
        return bytes
    }

    func pages(_ value: PDFValue, depth: Int) throws -> Int {
        try step(depth)
        guard let ref = value.reference else { throw PDFObjectError.invalid }
        let fields = try store.dictionary(value)
        if fields["Type"]?.name == "Page" {
            let discarded = removed.contains(ref)
            if discarded && (fields["B"] != nil || fields["AA"] != nil) { throw PDFObjectError.unsupported }
            if let annots = fields["Annots"] {
                let items = try array(annots)
                var kept = [Data]()
                var changed = false
                for (index, item) in items.enumerated() {
                    try step(depth)
                    let annotation = try store.dictionary(item)
                    guard let kind = annotation["Subtype"]?.name else { throw PDFObjectError.invalid }
                    if discarded {
                        if kind == "Widget" {
                            guard let widget = item.reference, discardedWidgets.insert(widget).inserted else {
                                throw PDFObjectError.unsupported
                            }
                        }
                        continue
                    }
                    if kind == "Widget", !needsTextAppearance {
                        needsTextAppearance = try missingTextAppearance(annotation)
                    }
                    if kind == "Link", try removesLink(annotation) {
                        deletedLinks[ref, default: IndexSet()].insert(index)
                        continue
                    }
                    if let id = item.reference { retainedAnnotations.insert(id) }
                    // Standalone copies cannot safely replay script navigation
                    // from the original viewer. Keep the link geometry and AP.
                    if exporting, kind == "Link", let action = annotation["A"],
                       try store.dictionary(action)["S"]?.name == "JavaScript" {
                        var inert = annotation
                        inert.removeValue(forKey: "A")
                        let bytes = try PDFObjectStore.encode(inert, replacing: [:])
                        if let id = item.reference {
                            try store.replace(id, with: bytes)
                            kept.append(item.raw)
                        } else {
                            changed = true
                            kept.append(bytes)
                        }
                    } else { kept.append(item.raw) }
                }
                if !discarded && (changed || kept.count != items.count) {
                    try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: ["Annots": token(kept)]))
                }
            }
            return discarded ? 0 : 1
        }
        guard let kids = fields["Kids"] else { throw PDFObjectError.invalid }
        var kept = [Data]()
        var count = 0
        for child in try array(kids) {
            let n = try pages(child, depth: depth + 1)
            if n > 0 { kept.append(child.raw) }
            count += n
        }
        if count > 0, count != fields["Count"]?.integer {
            let patch = ["Kids": try token(kept), "Count": Data(String(count).utf8)]
            try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: patch))
        }
        return count
    }

    // FT and DA can be supplied by different ancestors of a widget.
    private func missingTextAppearance(_ widget: PDFDictionary) throws -> Bool {
        var node = widget
        var type: String?
        var depth = 0
        while true {
            try step(depth)
            if node["DA"] != nil { return false }
            if type == nil { type = try node["FT"].flatMap { try store.resolve($0).name } }
            if let type, type != "Tx", type != "Ch" { return false }
            guard let parent = node["Parent"] else { return type != nil }
            node = try store.dictionary(parent)
            depth += 1
        }
    }

    // A widget can be referenced by both its page and the catalog's field tree.
    // Prune the latter before validating reachability of discarded objects.
    func pruneForm(_ catalog: inout PDFDictionary, patch: inout [String: Data]) throws {
        guard !discardedWidgets.isEmpty || needsTextAppearance, let formValue = catalog["AcroForm"] else { return }
        let form = try store.dictionary(formValue)
        var changes = [String: Data]()
        if !discardedWidgets.isEmpty {
            guard let fields = form["Fields"], form["XFA"] == nil, form["CO"] == nil else {
                throw PDFObjectError.unsupported
            }
            let roots = try array(fields)
            let kept = try roots.filter { try keepField($0, inheritedType: nil, depth: 0) }
            if kept.isEmpty {
                catalog.removeValue(forKey: "AcroForm")
                return
            }
            if kept.count != roots.count { changes["Fields"] = try token(kept.map(\.raw)) }
        }
        if needsTextAppearance, form["DA"] == nil, form["XFA"] == nil {
            // Copy the resource dictionaries. Other pages can share the original font bindings.
            let resources = try form["DR"].map(store.dictionary) ?? [:]
            let fonts = try resources["Font"].map(store.dictionary) ?? [:]
            var key = "SynomancerHelv"
            var suffix = 0
            while fonts[key] != nil {
                suffix += 1
                key = "SynomancerHelv" + String(suffix)
            }
            let font = try store.allocate()
            try store.replace(font, with: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8))
            let bindings = try PDFObjectStore.encode(fonts, replacing: [key: Data(font.token.utf8)])
            changes["DR"] = try PDFObjectStore.encode(resources, replacing: ["Font": bindings])
            changes["DA"] = Data("(/\(key) 0 Tf 0 g)".utf8)
        }
        guard !changes.isEmpty else { return }
        let encoded = try PDFObjectStore.encode(form, replacing: changes)
        if let ref = formValue.reference {
            try store.replace(ref, with: encoded)
        } else {
            patch["AcroForm"] = encoded
        }
    }

    func keepField(_ value: PDFValue, inheritedType: String?, depth: Int) throws -> Bool {
        try step(depth)
        guard let ref = value.reference, fieldNodes.insert(ref).inserted else { throw PDFObjectError.unsupported }
        let field = try store.dictionary(value)
        if discardedWidgets.contains(ref) {
            guard field["Kids"] == nil else { throw PDFObjectError.unsupported }
            return false
        }
        guard let kids = field["Kids"] else { return true }
        let type = field["FT"]?.name ?? inheritedType
        let children = try array(kids)
        let indices = try children.indices.filter {
            try keepField(children[$0], inheritedType: type, depth: depth + 1)
        }
        if indices.count == children.count { return true }
        if indices.isEmpty { return false }
        let kept = indices.map { children[$0] }
        var patch = ["Kids": try token(kept.map(\.raw))]
        if type == "Btn" {
            if let options = field["Opt"] {
                let entries = try array(options)
                guard entries.count == children.count else { throw PDFObjectError.unsupported }
                patch["Opt"] = try token(indices.map { entries[$0].raw })
            }
            // A selected radio option may have lived only on a removed page.
            // Preserve a value if a surviving widget still offers that appearance.
            for key in ["V", "DV"] {
                guard let raw = field[key] else { continue }
                guard let state = try store.resolve(raw).name else { throw PDFObjectError.unsupported }
                if state == "Off" { continue }
                let supported = try kept.contains { child in
                    let widget = try store.dictionary(child)
                    if widget["AS"]?.name == state { return true }
                    guard let ap = widget["AP"], let normal = try store.dictionary(ap)["N"] else { return false }
                    return try store.dictionary(normal)[state] != nil
                }
                if !supported { patch[key] = Data("/Off".utf8) }
            }
        }
        try store.replace(ref, with: PDFObjectStore.encode(field, replacing: patch))
        return true
    }

    func removesLink(_ fields: PDFDictionary) throws -> Bool {
        if let direct = fields["Dest"], try targetsRemoved(direct) { return true }
        if let action = fields["A"] { return try targetsRemoved(action) }
        return false
    }

    func targetsRemoved(_ value: PDFValue, depth: Int = 0) throws -> Bool {
        try step(depth)
        let target = try store.resolve(value)
        if let fields = target.dictionary {
            if let kind = fields["S"]?.name, kind != "GoTo" { return false }
            guard let d = fields["D"] else { return false }
            return try targetsRemoved(d, depth: depth + 1)
        }
        if let first = target.array?.first?.reference { return removed.contains(first) }
        if let key = target.name { return legacy.contains(key) }
        if case .scalar = target.kind, !names.isEmpty, target.raw != Data("null".utf8) {
            return try names.contains(target.stringBytes())
        }
        return false
    }

    func destinations(_ catalog: inout PDFDictionary, patch: inout [String: Data]) throws {
        if let value = catalog["Dests"] {
            var entries = try store.dictionary(value)
            for (key, dest) in entries where try targetsRemoved(dest) {
                legacy.insert(key)
                entries.removeValue(forKey: key)
            }
            if !legacy.isEmpty { patch["Dests"] = try PDFObjectStore.encode(entries, replacing: [:]) }
        }
        guard let value = catalog["Names"] else { return }
        var fields = try store.dictionary(value)
        guard let tree = fields["Dests"] else { return }
        let result = try nameTree(tree, depth: 0)
        if names.isEmpty { return }
        fields.removeValue(forKey: "Dests")
        var replacements = [String: Data]()
        replacements["Dests"] = result?.node
        patch["Names"] = try PDFObjectStore.encode(fields, replacing: replacements)
    }

    typealias Branch = (node: Data, low: Data, high: Data)
    func nameTree(_ value: PDFValue, depth: Int) throws -> Branch? {
        try step(depth)
        if let ref = value.reference, !visited.insert(ref).inserted { throw PDFObjectError.invalid }
        let fields = try store.dictionary(value)
        var children = [Data]()
        var low: Data?, high: Data?
        let key: String
        let before = names.count
        if let kids = fields["Kids"] {
            guard fields["Names"] == nil else { throw PDFObjectError.invalid }
            key = "Kids"
            for child in try array(kids) {
                guard let branch = try nameTree(child, depth: depth + 1) else { continue }
                children.append(branch.node)
                low = low ?? branch.low
                high = branch.high
            }
        } else {
            guard let list = fields["Names"] else { throw PDFObjectError.invalid }
            key = "Names"
            let entries = try array(list)
            guard entries.count.isMultiple(of: 2) else { throw PDFObjectError.invalid }
            for i in stride(from: 0, to: entries.count, by: 2) {
                let label = try store.resolve(entries[i])
                if try targetsRemoved(entries[i + 1]) {
                    guard try names.insert(label.stringBytes()).inserted else { throw PDFObjectError.invalid }
                    continue
                }
                low = low ?? label.raw
                high = label.raw
                children += [label.raw, entries[i + 1].raw]
            }
        }
        guard let low, let high else { return nil }
        if names.count == before { return (value.raw, low, high) }
        var patch = [key: try token(children)]
        if depth > 0 || fields["Limits"] != nil { patch["Limits"] = try token([low, high]) }
        let ref = try store.allocate()
        try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: patch))
        return (Data(ref.token.utf8), low, high)
    }

    struct Heading {
        let ref: Ref
        var fields: PDFDictionary
        var patch: [String: Data]
        let visible: Int
    }

    func outlines(_ root: Ref, depth: Int) throws -> Int {
        guard let fields = try store.object(root).dictionary else { throw PDFObjectError.invalid }
        let children = try headings(fields, parent: root, depth: depth)
        guard !children.isEmpty else { return 0 }
        let patch = links(children, expanded: true)
        try store.replace(root, with: PDFObjectStore.encode(fields, replacing: patch))
        return children.count
    }

    func links(_ children: [Heading], expanded: Bool) -> [String: Data] {
        guard let first = children.first, let last = children.last else { return [:] }
        let count = children.reduce(0) { $0 + $1.visible }
        return ["First": Data(first.ref.token.utf8), "Last": Data(last.ref.token.utf8),
                "Count": Data(String(expanded ? count : -count).utf8)]
    }

    func headings(_ fields: PDFDictionary, parent: Ref, depth: Int) throws -> [Heading] {
        var children = [Heading]()
        var current = fields["First"]
        while let value = current {
            try step(depth)
            guard let ref = value.reference, visited.insert(ref).inserted else { throw PDFObjectError.invalid }
            var item = try store.dictionary(value)
            current = item.removeValue(forKey: "Next")
            item.removeValue(forKey: "Prev")
            let nested = try headings(item, parent: ref, depth: depth + 1)
            let expanded = (item["Count"]?.integer ?? 0) > 0
            let lost = try removesLink(item)
            if nested.isEmpty {
                if lost || (item["First"] != nil && item["Dest"] == nil && item["A"] == nil) { continue }
                for key in ["First", "Last", "Count"] { item.removeValue(forKey: key) }
            } else if lost {
                item.removeValue(forKey: "Dest")
                item.removeValue(forKey: "A")
            }
            let count = expanded ? nested.reduce(0) { $0 + $1.visible } : 0
            children.append(Heading(ref: ref, fields: item, patch: links(nested, expanded: expanded), visible: 1 + count))
        }
        for (i, child) in children.enumerated() {
            var patch = child.patch
            patch["Parent"] = Data(parent.token.utf8)
            if i > 0 { patch["Prev"] = Data(children[i - 1].ref.token.utf8) }
            if i + 1 < children.count { patch["Next"] = Data(children[i + 1].ref.token.utf8) }
            try store.replace(child.ref, with: PDFObjectStore.encode(child.fields, replacing: patch))
        }
        return children
    }
}

private extension Removal {
    /// Rebuild both directions of the tagged graph. MCIDs in page streams
    /// stay unchanged, including gaps left by discarded marked content.
    func retainStructure(_ root: PDFValue) throws {
        guard let rootID = root.reference else { throw PDFObjectError.unsupported }
        let fields = try store.dictionary(root)
        guard let kids = fields["K"] else { throw PDFObjectError.unsupported }
        let pages = Set(store.pages)
        var seen = Set<Ref>()
        var slots = [Int: [Int: Ref]]()
        var objects = [Int: Ref]()
        var keys = [Ref: Int]()
        var slotBudget = 1_000_000
        var ids = StructureIDs()

        func register(_ container: Ref, _ mcid: Int, _ parent: Ref) throws {
            if keys[container] == nil {
                let dict = try store.dictionary(container.value)
                guard let index = dict["StructParents"]?.integer, index >= 0 else {
                    if fields["ParentTree"] == nil { return }
                    throw PDFObjectError.invalid
                }
                keys[container] = index
            }
            guard let key = keys[container], (0..<250_000).contains(mcid),
                  objects[key] == nil, slots[key]?[mcid] == nil else { throw PDFObjectError.invalid }
            slots[key, default: [:]][mcid] = parent
        }

        var discarded = 0
        func visit(_ value: PDFValue, parent: Ref, page: Ref?, depth: Int) throws -> Data? {
            try step(depth)
            let resolved = try store.resolve(value)
            if let children = resolved.array {
                var result = [Data]()
                for child in children {
                    if let data = try visit(child, parent: parent, page: page, depth: depth + 1) { result.append(data) }
                }
                return result.isEmpty ? nil : try token(result)
            }
            if let mcid = resolved.integer {
                guard let page else { throw PDFObjectError.invalid }
                if removed.contains(page) { discarded += 1; return nil }
                try register(page, mcid, parent)
                return value.raw
            }
            guard var node = resolved.dictionary else { throw PDFObjectError.unsupported }
            let owner = node["Pg"]?.reference ?? page
            if let owner, !pages.contains(owner) { throw PDFObjectError.invalid }
            switch node["Type"]?.name {
            case "MCR":
                guard let owner, let mcid = node["MCID"]?.integer else { throw PDFObjectError.invalid }
                if removed.contains(owner) { discarded += 1; return nil }
                try register(node["Stm"]?.reference ?? owner, mcid, parent)
                return value.raw
            case "OBJR":
                guard let object = node["Obj"]?.reference else { throw PDFObjectError.invalid }
                if let owner, removed.contains(owner) { discarded += 1; return nil }
                guard retainedAnnotations.contains(object) else { discarded += 1; return nil }
                if let key = try store.dictionary(object.value)["StructParent"]?.integer {
                    guard key >= 0, slots[key] == nil, objects[key] == nil else { throw PDFObjectError.invalid }
                    objects[key] = parent
                }
                return value.raw
            default: break
            }
            // Some writers repeat the same empty reference placeholder.
            // A leaf without content or a retained page owns no reading slot.
            if node["K"] == nil, node["S"] != nil, owner == nil || owner.map(removed.contains) == true { return nil }
            guard let id = value.reference, seen.insert(id).inserted, node["S"] != nil,
                  node["P"]?.reference == parent, node["Ref"] == nil else { throw PDFObjectError.unsupported }
            var patch = [String: Data]()
            if let children = node["K"] {
                let initial = discarded
                guard let kept = try visit(children, parent: id, page: owner, depth: depth + 1) else { return nil }
                patch["K"] = kept
                if discarded != initial {
                    // An unsplittable description can include text from pages
                    // that no longer exist. Read the retained children instead.
                    node.removeValue(forKey: "ActualText")
                    node.removeValue(forKey: "Alt")
                }
            }
            if let key = node["ID"] { try ids.register(store.resolve(key), element: id) }
            if let owner, removed.contains(owner) { node.removeValue(forKey: "Pg") }
            try store.replace(id, with: PDFObjectStore.encode(node, replacing: patch))
            return value.raw
        }

        let retained = try visit(kids, parent: rootID, page: nil, depth: 0)
        var patch = ["K": retained ?? Data("[]".utf8)]
        if fields["IDTree"] != nil || !ids.entries.isEmpty { patch["IDTree"] = try ids.write(to: store) }
        var pairs = [Data]()
        for key in Set(objects.keys).union(slots.keys).sorted() {
            pairs.append(Data(String(key).utf8))
            if let id = objects[key] {
                pairs.append(Data(id.token.utf8))
            } else if let refs = slots[key], let last = refs.keys.max() {
                slotBudget -= last + 1
                guard slotBudget >= 0 else { throw PDFObjectError.limit }
                let array = try token((0...last).map { Data((refs[$0]?.token ?? "null").utf8) })
                let ref = try store.allocate()
                try store.replace(ref, with: array)
                pairs.append(Data(ref.token.utf8))
            }
        }
        if fields["ParentTree"] != nil || !pairs.isEmpty {
            let tree = try store.allocate()
            try store.replace(tree, with: PDFObjectStore.encode([:], replacing: ["Nums": token(pairs)]))
            patch["ParentTree"] = Data(tree.token.utf8)
        }
        try store.replace(rootID, with: PDFObjectStore.encode(fields, replacing: patch))
    }
}
