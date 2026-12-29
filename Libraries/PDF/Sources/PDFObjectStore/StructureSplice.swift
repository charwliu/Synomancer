import Foundation

/// Split only ancestors spanning the physical insertion boundary. Keep the
/// original page streams, MCIDs and structure elements outside that path.
struct StructureSplice {
    typealias Ref = PDFObjectReference
    let store: PDFObjectStore
    let before: Set<Ref>
    let after: Set<Ref>
    var ids = StructureIDs()
    var residentRoles = [String: String]()
    private var seen = Set<Ref>()
    private var budget = 1_000_000
    private var replacements = [Int: [Int: Ref]]()
    private var objects = [Int: Ref]()

    init(store: PDFObjectStore, slot: Int) {
        self.store = store
        before = Set(store.pages.prefix(slot))
        after = Set(store.pages.dropFirst(slot))
    }

    private struct Part {
        let token: Data
        var element: Ref?
        var output: Ref?
        var patch: [String: Data] = [:]
        var owner: Ref?
        var mcid: Int?
    }

    private func array(_ parts: [Part]) throws -> Data {
        var data = Data([91])
        for item in parts {
            guard item.token.count < (32 << 20) - data.count else { throw PDFObjectError.limit }
            data.append(item.token)
            data.append(32)
        }
        data.append(93)
        return data
    }

    /// Patch the child's parent only after we know whether its parent split.
    private mutating func attach(_ children: [Part], to parent: Ref, original: Ref) throws {
        for child in children {
            if let id = child.element {
                var patch = child.patch
                if parent != original { patch["P"] = Data(parent.token.utf8) }
                if patch.isEmpty { continue }
                let fields = try store.dictionary(id.value)
                let output = child.output ?? id
                try store.replace(output, with: PDFObjectStore.encode(fields, replacing: patch))
            } else if parent != original, let owner = child.owner {
                let fields = try store.dictionary(owner.value)
                if let mcid = child.mcid {
                    guard let key = fields["StructParents"]?.integer, mcid >= 0,
                          replacements[key]?[mcid] == nil else { throw PDFObjectError.invalid }
                    replacements[key, default: [:]][mcid] = parent
                } else {
                    guard let key = fields["StructParent"]?.integer, objects[key] == nil else {
                        throw PDFObjectError.invalid
                    }
                    objects[key] = parent
                }
            }
        }
    }

    private mutating func split(_ value: PDFValue, page: Ref?, parent: Ref, depth: Int,
                                indivisible: Bool = false) throws -> ([Part], [Part]) {
        try Task.checkCancellation()
        budget -= 1
        guard budget >= 0, depth < 64 else { throw PDFObjectError.limit }
        let resolved = try store.resolve(value)
        if let items = resolved.array {
            var left = [Part](), right = [Part]()
            for item in items {
                let (a, b) = try split(item, page: page, parent: parent, depth: depth + 1, indivisible: indivisible)
                left += a
                right += b
            }
            return (left, right)
        }
        let fields = resolved.dictionary ?? [:]
        let owner = fields["Pg"]?.reference ?? page
        guard owner == nil || owner.map(before.contains) == true || owner.map(after.contains) == true else {
            throw PDFObjectError.invalid
        }
        let type = fields["Type"]?.name
        if resolved.integer != nil || type == "MCR" || type == "OBJR" {
            let object = fields["Obj"]?.reference
            let mcid = resolved.integer ?? fields["MCID"]?.integer
            guard let owner, type == "OBJR" ? object != nil : mcid != nil else { throw PDFObjectError.invalid }
            let part = Part(token: value.raw, owner: object ?? fields["Stm"]?.reference ?? owner, mcid: mcid)
            return after.contains(owner) ? ([], [part]) : ([part], [])
        }
        // Layout writers sometimes reuse an empty style placeholder.
        // It contributes no content, order or parent-tree entry.
        if owner == nil, fields["S"] != nil, fields["K"] == nil,
           fields.keys.allSatisfy({ ["Type", "S", "P", "C"].contains($0) }) { return ([], []) }
        guard let id = value.reference, seen.insert(id).inserted, fields["S"] != nil,
              fields["P"]?.reference == parent, fields["Ref"] == nil else { throw PDFObjectError.unsupported }
        var first = Part(token: value.raw, element: id)
        if !residentRoles.isEmpty, let value = fields["S"], let role = try store.resolve(value).name,
           let fresh = residentRoles[role] {
            first.patch["S"] = Data("/\(fresh)".utf8)
        }
        // One alternate description covers the whole subtree. Keep its /K,
        // ID and reverse links together, even across a physical page break.
        let whole = indivisible || fields["ActualText"] != nil || fields["Alt"] != nil
        let (left, right) = try fields["K"].map {
            try split($0, page: owner, parent: id, depth: depth + 1, indivisible: whole)
        } ?? ([], [])
        if whole || left.isEmpty || right.isEmpty {
            if !residentRoles.isEmpty { try attach(left + right, to: id, original: id) }
            let second = left.isEmpty && (!right.isEmpty || owner.map(after.contains) == true)
            return second ? ([], [first]) : ([first], [])
        }
        let clone = try store.allocate()
        first.patch["K"] = try array(left)
        var last = Part(token: Data(clone.token.utf8), element: id, output: clone, patch: first.patch)
        last.patch["K"] = try array(right)
        if fields["ID"] != nil { last.patch["ID"] = try ids.fresh(for: clone) }
        try attach(left, to: id, original: id)
        try attach(right, to: clone, original: id)
        return ([first], [last])
    }

    mutating func splice(_ root: PDFValue, inserting imported: [Data]) throws -> Data {
        guard let id = root.reference, let kids = try store.dictionary(root)["K"] else { throw PDFObjectError.invalid }
        let (left, right) = try split(kids, page: nil, parent: id, depth: 0)
        try attach(left + right, to: id, original: id)
        let added = imported.map { Part(token: $0) }
        if before.isEmpty { return try array(added + left + right) }
        return try array(left + added + right)
    }

    var needsParentChanges: Bool { !replacements.isEmpty || !objects.isEmpty }

    func updatedParents(_ entries: [Int: PDFValue]) throws -> [Int: Data] {
        var patch = [Int: Data]()
        for (key, refs) in replacements {
            guard let value = entries[key], let slots = try store.resolve(value).array,
                  refs.keys.allSatisfy(slots.indices.contains) else { throw PDFObjectError.invalid }
            let values = slots.enumerated().map { index, item in
                Part(token: refs[index].map { Data($0.token.utf8) } ?? item.raw)
            }
            patch[key] = try array(values)
        }
        for (key, ref) in objects {
            guard entries[key]?.reference != nil, patch[key] == nil else { throw PDFObjectError.invalid }
            patch[key] = Data(ref.token.utf8)
        }
        return patch
    }
}
