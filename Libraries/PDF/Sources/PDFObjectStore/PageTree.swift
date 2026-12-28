import Foundation

extension PDFObjectStore {
    typealias Ref = PDFObjectReference

    private func node(_ id: Ref) throws -> PDFDictionary {
        guard let fields = try object(id).dictionary else { throw PDFObjectError.invalid }
        return fields
    }

    private func children(_ fields: PDFDictionary) throws -> [Ref] {
        guard let kids = fields["Kids"], let array = try resolve(kids).array else { throw PDFObjectError.invalid }
        return try array.map {
            guard let ref = $0.reference else { throw PDFObjectError.invalid }
            return ref
        }
    }

    private func kidsToken(_ kids: [Ref]) -> Data {
        Data(("[" + kids.map(\.token).joined(separator: " ") + "]").utf8)
    }

    /// Preserve object identities and destinations. Only move leaves between
    /// existing slots. Inherited values belong to the source, not the slot.
    package func reorder(_ order: [PDFObjectReference]) throws {
        guard order.count == pages.count, Set(order) == Set(pages) else { throw PDFObjectError.invalid }
        var changes = [Ref: [Ref: Ref]]()
        for (index, incoming) in order.enumerated() where incoming != pages[index] {
            try Task.checkCancellation()
            let outgoing = pages[index]
            let page = try node(incoming)
            guard let source = page["Parent"]?.reference,
                  let destination = try node(outgoing)["Parent"]?.reference else { throw PDFObjectError.invalid }
            if source != destination { try transfer(incoming, page, destination) }
            changes[destination, default: [:]][outgoing] = incoming
        }
        // Replace each Kids array once, including cycles and noncontiguous moves.
        for (parent, replacements) in changes {
            try Task.checkCancellation()
            let fields = try node(parent)
            var pending = replacements
            let kids = try children(fields).map { pending.removeValue(forKey: $0) ?? $0 }
            guard pending.isEmpty else { throw PDFObjectError.invalid }
            try replace(parent, with: Self.encode(fields, replacing: ["Kids": kidsToken(kids)]))
        }
    }

    /// Some legacy snapshots contain both a real /Dest and a shadowing GoTo
    /// action whose page operand is a placeholder name. A local explicit
    /// destination must point to a page object. Use only a verified sibling
    /// destination, never infer a target from the placeholder or the page order.
    package func repairShadowedDestinations(in order: [PDFObjectReference]) throws {
        let retained = Set(order)
        var repaired = Set<Ref>()
        var remaining = 1_000_000
        for page in pages where retained.contains(page) {
            try Task.checkCancellation()
            guard let annotations = try node(page)["Annots"], let entries = try resolve(annotations).array else { continue }
            guard entries.count <= remaining else { throw PDFObjectError.limit }
            remaining -= entries.count
            for entry in entries {
                guard let ref = entry.reference, !repaired.contains(ref),
                      var link = try resolve(entry).dictionary, link["Subtype"]?.name == "Link",
                      let direct = link["Dest"], let target = try resolve(direct).array, target.count >= 2,
                      let destination = target[0].reference, retained.contains(destination),
                      let kind = target[1].name, let action = link["A"],
                      let fields = try resolve(action).dictionary, fields["S"]?.name == "GoTo",
                      let value = fields["D"], let broken = try resolve(value).array, broken.count >= 2,
                      broken[0].name != nil, broken[1].name == kind else { continue }
                link.removeValue(forKey: "Dest")
                let fixed = try Self.encode(fields, replacing: ["D": direct.raw])
                try replace(ref, with: Self.encode(link, replacing: ["A": fixed]))
                repaired.insert(ref)
            }
        }
    }

    private func transfer(_ ref: Ref, _ page: PDFDictionary, _ destination: Ref) throws {
        var patch = ["Parent": Data(destination.token.utf8)]
        var parent = page["Parent"]?.reference
        var seen = Set<Ref>()
        let keys = ["Resources", "MediaBox", "CropBox", "Rotate"]
        while let id = parent {
            guard seen.count < 64, seen.insert(id).inserted else { throw PDFObjectError.invalid }
            let ancestor = try node(id)
            for key in keys where page[key] == nil && patch[key] == nil {
                patch[key] = ancestor[key]?.raw
            }
            parent = ancestor["Parent"]?.reference
        }
        guard let media = page["MediaBox"]?.raw ?? patch["MediaBox"] else { throw PDFObjectError.invalid }
        if page["CropBox"] == nil { patch["CropBox"] = patch["CropBox"] ?? media }
        if page["Rotate"] == nil && patch["Rotate"] == nil { patch["Rotate"] = Data("0".utf8) }
        if page["Resources"] == nil && patch["Resources"] == nil { patch["Resources"] = Data("<<>>".utf8) }
        try replace(ref, with: Self.encode(page, replacing: patch))
    }

    package func resizeTree(at index: Int, blank: Data?, delete: Bool, rotation: Int = 0) throws -> [PDFObjectReference] {
        let page = try node(pages[index])
        guard let parent = page["Parent"]?.reference, let root = trailer["Root"] else { throw PDFObjectError.invalid }
        let catalog = try dictionary(root)
        guard catalog["StructTreeRoot"] == nil else { throw PDFObjectError.unsupported }
        var expected = pages
        var kids = try children(node(parent))
        guard let slot = kids.firstIndex(of: pages[index]) else { throw PDFObjectError.invalid }
        if delete {
            guard kids.count > 1, pages.count > 1, page["B"] == nil, page["AA"] == nil else {
                throw PDFObjectError.unsupported
            }
            if let annotations = page["Annots"] {
                guard let entries = try resolve(annotations).array, entries.count <= 4096 else {
                    throw PDFObjectError.limit
                }
                for entry in entries {
                    let item = try dictionary(entry)
                    guard let kind = item["Subtype"]?.name, kind != "Widget" else { throw PDFObjectError.unsupported }
                }
            }
            kids.remove(at: slot)
            expected.remove(at: index)
        } else {
            guard pages.count < 100_000 else { throw PDFObjectError.limit }
            let id = try allocate()
            if let blank {
                let empty = try allocate()
                try replace(empty, with: Data("<< /Length 0 >>\nstream\n\nendstream".utf8))
                try replace(id, with: Self.encode([:], replacing: [
                    "Type": Data("/Page".utf8), "Parent": Data(parent.token.utf8),
                    "Resources": Data("<<>>".utf8), "Rotate": Data(String(rotation).utf8),
                    "MediaBox": blank, "CropBox": blank, "Contents": Data(empty.token.utf8)
                ]))
            } else {
                let unsafe = ["Annots", "AA", "B", "StructParents", "ID", "PresSteps"]
                guard unsafe.allSatisfy({ page[$0] == nil }) else { throw PDFObjectError.unsupported }
                try replace(id, with: Self.encode(page, replacing: [:]))
            }
            kids.insert(id, at: slot + 1)
            expected.insert(id, at: index + 1)
        }
        var cursor: Ref? = parent
        var visited = Set<Ref>()
        while let id = cursor {
            let fields = try node(id)
            guard visited.count < 64, visited.insert(id).inserted, let count = fields["Count"]?.integer,
                  (1...pages.count).contains(count) else { throw PDFObjectError.invalid }
            var patch = ["Count": Data(String(count + (delete ? -1 : 1)).utf8)]
            if id == parent { patch["Kids"] = kidsToken(kids) }
            try replace(id, with: Self.encode(fields, replacing: patch))
            cursor = fields["Parent"]?.reference
        }
        return expected
    }

    /// Walk the new catalog, including stream dictionaries but never stream
    /// payloads. The original page object remains in the incremental history.
    /// A reference from a surviving link, outline or field must block deletion.
    package func validateRemoval(of page: PDFObjectReference, from original: PDFObjectStore) throws {
        try validateRemoval(of: [page], from: original)
    }

    package func validateRemoval(of removed: Set<PDFObjectReference>, from original: PDFObjectStore) throws {
        var forbidden = removed
        for page in removed {
            guard let annots = try original.node(page)["Annots"] else { continue }
            guard let items = try original.resolve(annots).array else { throw PDFObjectError.invalid }
            for item in items {
                if let ref = item.reference { forbidden.insert(ref) }
            }
        }
        guard let root = trailer["Root"] else { throw PDFObjectError.invalid }
        var visited = Set<Ref>()
        var remaining = 2_000_000
        var byteLimit = 128 << 20
        var pending = [root]
        while let value = pending.popLast() {
            if remaining % 512 == 0 { try Task.checkCancellation() }
            remaining -= 1
            guard remaining >= 0, pending.count < 250_000 else { throw PDFObjectError.limit }
            switch value.kind {
            case .reference(let id):
                guard !forbidden.contains(id) else { throw PDFObjectError.unsupported }
                if visited.insert(id).inserted {
                    let child = try object(id)
                    byteLimit -= child.range.count
                    guard byteLimit >= 0 else { throw PDFObjectError.limit }
                    pending.append(child)
                }
            case .dictionary(let fields):
                guard fields["S"]?.name != "JavaScript" else { throw PDFObjectError.unsupported }
                pending.append(contentsOf: fields.values)
            case .array(let items): pending.append(contentsOf: items)
            default: break
            }
        }
    }
}
