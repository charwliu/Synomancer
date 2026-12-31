import Foundation

extension PDFObjectStore {
    /// Resolve the selected Form without mistaking an indirect state dictionary
    /// for a stream. Never guess a state when AS is missing or stale.
    package func normalForm(in fields: PDFDictionary) throws
        -> (ref: PDFObjectReference, state: PDFValue?, states: PDFDictionary?) {
        guard let ap = fields["AP"], let normal = try dictionary(ap)["N"] else {
            throw PDFObjectError.unsupported
        }
        let entries = try dictionary(normal)
        if let ref = normal.reference, entries["Subtype"]?.name == "Form", entries["BBox"] != nil {
            return (ref, nil, nil)
        }
        guard fields["Subtype"]?.name == "Stamp", let selector = fields["AS"],
              let key = try resolve(selector).name, let ref = entries[key]?.reference,
              let form = try object(ref).dictionary, form["Subtype"]?.name == "Form",
              form["BBox"] != nil else { throw PDFObjectError.unsupported }
        return (ref, try resolve(selector), entries)
    }

    private func annotation(page: Int, index: Int) throws -> PDFDictionary {
        guard pages.indices.contains(page), let list = try object(pages[page]).dictionary?["Annots"],
              let entries = try resolve(list).array, entries.indices.contains(index)
        else { throw PDFObjectError.unsupported }
        return try dictionary(entries[index])
    }

    package func stampSelector(page: Int, index: Int, name: String) throws -> PDFValue {
        guard !name.isEmpty, name.utf8.count <= 1024, !name.utf8.contains(0) else { throw PDFObjectError.invalid }
        var bytes = Data()
        Self.appendName(name, to: &bytes)
        guard bytes.count <= 1025 else { throw PDFObjectError.limit }
        let selector = PDFValue(bytes: bytes, range: bytes.indices, kind: .name(name))
        var fields = try annotation(page: page, index: index)
        fields["AS"] = selector
        let selected = try normalForm(in: fields)
        guard selected.state != nil, let states = selected.states,
              states.keys.contains(where: { $0.utf8.elementsEqual(name.utf8) }),
              try encodedStream(selected.ref, value: object(selected.ref)) != nil else {
            throw PDFObjectError.unsupported
        }
        return selector
    }

    /// Transfer normal artwork and its resource graph, never the parent
    /// annotation. Generic appearance overrides use only the active Form.
    package func normalAppearance(from source: PDFObjectStore, page: Int, index: Int, preserveStates: Bool, selector: PDFValue? = nil) throws
        -> (ref: PDFObjectReference, state: Data?, states: Data?) {
        var fields = try source.annotation(page: page, index: index)
        if let selector { fields["AS"] = selector }
        let selected = try source.normalForm(in: fields)
        let copier = PageImporter(source: source, destination: self)
        if preserveStates, let states = selected.states, let state = selected.state {
            var copies = [String: Data]()
            for key in states.keys.sorted() {
                guard let value = states[key], let ref = value.reference,
                      let form = try source.object(ref).dictionary, form["Subtype"]?.name == "Form",
                      form["BBox"] != nil, form["Length"] != nil else { throw PDFObjectError.unsupported }
                copies[key] = try source === self ? value.raw : copier.copy(value)
            }
            try copier.finish()
            guard let ref = source === self ? selected.ref : copier.mapping[selected.ref] else { throw PDFObjectError.invalid }
            return (ref, state.raw, try PDFObjectStore.encode([:], replacing: copies))
        }
        if source === self { return (selected.ref, nil, nil) }
        _ = try copier.copy(selected.ref.value)
        try copier.finish()
        guard let result = copier.mapping[selected.ref] else { throw PDFObjectError.invalid }
        return (result, nil, nil)
    }

    package func copyAppearanceResource(_ value: PDFValue, from source: PDFObjectStore) throws -> Data {
        let copier = PageImporter(source: source, destination: self)
        let result = try copier.copy(value)
        try copier.finish()
        return result
    }

    /// Import just the artwork of detached stamps. Never transplant page,
    /// action or reply references into a different document.
    package func stampArtwork(from source: PDFObjectStore, entries: [String: (page: Int, index: Int)]) throws
        -> [String: [String: Data]] {
        let copier = PageImporter(source: source, destination: self)
        var result = [String: [String: Data]]()
        for (page, group) in Dictionary(grouping: entries, by: { $0.value.page }) {
            try Task.checkCancellation()
            guard (1...source.pages.count).contains(page),
                  let list = try source.object(source.pages[page - 1]).dictionary?["Annots"],
                  let annotations = try source.resolve(list).array else { throw PDFObjectError.invalid }
            for (id, location) in group {
                guard annotations.indices.contains(location.index) else { throw PDFObjectError.invalid }
                let fields = try source.dictionary(annotations[location.index])
                guard fields["Subtype"]?.name == "Stamp", let ap = fields["AP"],
                      try source.dictionary(ap)["N"] != nil else { throw PDFObjectError.invalid }
                var artwork = ["AP": try copier.copy(ap)]
                for key in ["Name", "AS", "SynoSignType", "ReaddleSignType", "ReaddleStampText"] {
                    if let field = fields[key] { artwork[key] = try copier.copy(field) }
                }
                // Migrate the old local flag when creating a detached stamp.
                // Keep the original Readdle metadata for round trips.
                if artwork["SynoSignType"] == nil, let legacy = fields["SignType"],
                   try source.resolve(legacy).integer == 1 {
                    artwork["SynoSignType"] = Data("1".utf8)
                }
                result[id] = artwork
            }
        }
        try copier.finish()
        return result
    }

    /// A merged export is a new file. Do not carry previous revisions or
    /// unreachable objects (including deleted annotations) from the first book.
    package func mergedCopy() throws -> Data {
        guard let root = trailer["Root"] else { throw PDFObjectError.invalid }
        let copier = PageImporter(source: self, destination: self, standalone: true)
        try copier.readDestinations(dictionary(root))
        var fields = [String: Data]()
        for key in ["Root", "Info", "ID"] {
            if let value = trailer[key] { fields[key] = try copier.copy(value) }
        }
        return try standaloneCopy(copier, trailer: fields)
    }

    /// Only paint streams and their resources cross this boundary. A fresh
    /// root and flat page tree exclude history, annotations, actions and forms.
    package func printCopy(_ sheets: [(page: PDFObjectReference, box: String, transform: String, named: Bool)]) throws -> Data {
        guard trailer["Encrypt"] == nil, trailer["AuthCode"] == nil, !sheets.isEmpty,
              sheets.count <= 100_000 else { throw PDFObjectError.unsupported }
        let copier = PageImporter(source: self, destination: self, standalone: true)
        copier.reserved = 2 + sheets.count * 2
        var objects = [Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)]
        let kids = sheets.indices.map { "\(3 + $0 * 2) 0 R" }.joined(separator: " ")
        objects.append(Data("<< /Type /Pages /Count \(sheets.count) /Kids [\(kids)] >>".utf8))
        var budget = 128 << 20
        for (i, sheet) in sheets.enumerated() {
            try Task.checkCancellation()
            guard let page = try object(sheet.page).dictionary else { throw PDFObjectError.invalid }
            var ancestor = page
            for _ in 0..<64 {
                guard ancestor["Resources"] == nil, let parent = ancestor["Parent"] else { break }
                ancestor = try dictionary(parent)
            }
            var fields = ["Type": Data("/Page".utf8), "Parent": Data("2 0 R".utf8),
                          "MediaBox": Data(sheet.box.utf8)]
            if let group = page["Group"] { fields["Group"] = try copier.copy(group) }
            if let resources = ancestor["Resources"] {
                let keys: Set<String> = ["Font", "XObject", "ExtGState", "ColorSpace", "Pattern", "Shading", "Properties", "ProcSet"]
                // DefaultGray, DefaultRGB and DefaultCMYK may apply implicitly.
                let drawing = try dictionary(resources).filter {
                    sheet.named ? keys.contains($0.key) : $0.key == "ColorSpace"
                }
                fields["Resources"] = try copier.encode(drawing)
            } else { fields["Resources"] = Data("<<>>".utf8) }
            var sequence = Data("[\(4 + i * 2) 0 R".utf8)
            if let content = page["Contents"] {
                let resolved = try resolve(content)
                let streams = resolved.array ?? (resolved.raw == Data("null".utf8) ? [] : [content])
                guard streams.count < 4096 else { throw PDFObjectError.limit }
                for stream in streams {
                    guard let ref = stream.reference, try encodedStream(ref, value: object(ref)) != nil else {
                        throw PDFObjectError.unsupported
                    }
                    sequence.append(32)
                    sequence.append(try copier.copy(stream))
                }
            }
            sequence.append(93)
            fields["Contents"] = sequence
            let body = try Self.encode([:], replacing: fields)
            budget -= body.count
            guard budget >= 0 else { throw PDFObjectError.limit }
            objects.append(body)
            let prefix = sheet.transform + " cm\n"
            objects.append(Data("<< /Length \(prefix.utf8.count) >>\nstream\n\(prefix)endstream".utf8))
        }
        return try standaloneCopy(copier, trailer: ["Root": Data("1 0 R".utf8)], initial: objects)
    }

    private func standaloneCopy(_ copier: PageImporter, trailer: [String: Data], initial: [Data] = []) throws -> Data {
        var fields = trailer
        var data = Data("%PDF-1.7\n%".utf8)
        data.append(contentsOf: [0xE2, 0xE3, 0xCF, 0xD3, 10])
        var offsets = [Int: Int]()
        func write(_ id: Int, _ bytes: Data) throws {
            guard bytes.count <= (1 << 30) - data.count - 64 else { throw PDFObjectError.limit }
            offsets[id] = data.count
            data.append(Data("\(id) 0 obj\n".utf8))
            data.append(bytes)
            data.append(Data("\nendobj\n".utf8))
        }
        for (index, bytes) in initial.enumerated() { try write(index + 1, bytes) }
        try copier.finish { ref, bytes in try write(ref.number, bytes) }
        let start = data.count
        let size = offsets.count + 1
        data.append(Data("xref\n0 \(size)\n0000000000 65535 f \n".utf8))
        for id in 1..<size {
            if id.isMultiple(of: 512) { try Task.checkCancellation() }
            guard let offset = offsets[id] else { throw PDFObjectError.invalid }
            data.append(Data(String(format: "%010d 00000 n \n", offset).utf8))
        }
        fields["Size"] = Data(String(size).utf8)
        data.append(Data("trailer\n".utf8))
        data.append(try Self.encode([:], replacing: fields))
        data.append(Data("\nstartxref\n\(start)\n%%EOF\n".utf8))
        return data
    }

    /// The outline builder shares the page importer's reference map. Its
    /// second argument copies values, resolving local named destinations first.
    package typealias OutlineBuilder = ([PDFObjectReference], (PDFValue, Bool) throws -> Data) throws -> PDFObjectReference

    /// Insert only the source page graph. Catalog actions and outlines from
    /// the other file must not replace the resident document's navigation.
    package func insert(_ other: PDFObjectStore, at slot: Int, labels: [(Int, Data)],
                        fieldNames: [Int: Data], freshAnnotationNames: Bool, intoEmptyDocument: Bool,
                        outline: OutlineBuilder? = nil) throws -> [PDFObjectReference] {
        guard (0...pages.count).contains(slot), !pages.isEmpty else { throw PDFObjectError.invalid }
        let index = slot == 0 ? 0 : slot - 1
        guard pages.count + other.pages.count <= 100_000,
              let root = trailer["Root"], let catalogID = root.reference,
              let incoming = other.trailer["Root"],
              let parent = try object(pages[index]).dictionary?["Parent"]?.reference else { throw PDFObjectError.invalid }
        let catalog = try dictionary(root)
        let source = try other.dictionary(incoming)
        let copier = PageImporter(source: other, destination: self)
        copier.freshAnnotationNames = freshAnnotationNames
        try copier.readDestinations(source)
        let added = try other.pages.map { try copier.assign($0) }
        var patch = [String: Data]()
        if let structure = source["StructTreeRoot"] {
            copier.copyStructure = true
            if let resident = catalog["StructTreeRoot"] {
                try copier.mergeStructure(structure, into: resident, slot: slot,
                                          language: source["Lang"])
            } else {
                patch["StructTreeRoot"] = try copier.copy(structure)
                if intoEmptyDocument {
                    if let mark = source["MarkInfo"] { patch["MarkInfo"] = try copier.copy(mark) }
                    if let lang = source["Lang"] { patch["Lang"] = try copier.copy(lang) }
                } else {
                    patch["MarkInfo"] = try partialTags(catalog)
                    try copier.inheritLanguage(structure, source["Lang"])
                }
            }
        } else if catalog["StructTreeRoot"] != nil {
            patch["MarkInfo"] = try partialTags(catalog)
        }
        if !labels.isEmpty { patch["PageLabels"] = try encodeLabels(labels) }
        if let form = source["AcroForm"] {
            patch["AcroForm"] = try copier.mergeForm(form, resident: catalog["AcroForm"], names: fieldNames)
        }
        for page in other.pages { try copier.copyPage(page, parent: parent) }
        if let outline {
            let root = try outline(added) { value, destination in
                try copier.copy(destination ? copier.explicit(value) : value)
            }
            patch["Outlines"] = Data(root.token.utf8)
        }
        try copier.finish()
        var cursor: Ref? = parent
        var seen = Set<Ref>()
        while let ref = cursor {
            guard seen.count < 64, seen.insert(ref).inserted, let fields = try object(ref).dictionary,
                  let n = fields["Count"]?.integer, (1...pages.count).contains(n) else { throw PDFObjectError.invalid }
            var changed = ["Count": Data(String(n + added.count).utf8)]
            if ref == parent {
                guard let kids = fields["Kids"], var entries = try resolve(kids).array?.map({ $0.reference }),
                      let offset = entries.firstIndex(of: pages[index]), !entries.contains(nil) else { throw PDFObjectError.invalid }
                entries.insert(contentsOf: added.map(Optional.some), at: offset + (slot == 0 ? 0 : 1))
                changed["Kids"] = Data(("[" + entries.compactMap { $0?.token }.joined(separator: " ") + "]").utf8)
            }
            try replace(ref, with: Self.encode(fields, replacing: changed))
            cursor = fields["Parent"]?.reference
        }
        if !patch.isEmpty { try replace(catalogID, with: Self.encode(catalog, replacing: patch)) }
        var order = pages
        order.insert(contentsOf: added, at: slot)
        return order
    }
}

private final class PageImporter {
    typealias Ref = PDFObjectReference
    let source: PDFObjectStore
    let destination: PDFObjectStore
    let standalone: Bool
    var reserved = 0
    var freshAnnotationNames = false
    var copyStructure = false
    var rewrittenIDs = [Ref: Data]()
    var headerIDs = [Data: Data]()
    var roleNames = [String: String]()
    var classNames = [String: String]()
    var parentKeys: [Int: Int]?
    var inheritedLanguages = [Ref: Data]()
    var mapping = [Ref: Ref]()
    let pages: Set<Ref>
    var pending = [Ref]()
    var trueTypeFonts = Set<Ref>()
    var renamed = [Ref: Data]()
    var names = [Data: PDFValue]()
    var legacy = PDFDictionary()
    var budget = 2_000_000

    init(source: PDFObjectStore, destination: PDFObjectStore, standalone: Bool = false) {
        self.standalone = standalone
        pages = Set(source.pages)
        self.source = source
        self.destination = destination
    }

    func assign(_ ref: Ref) throws -> Ref {
        if let known = mapping[ref] { return known }
        guard mapping.count < 250_000 else { throw PDFObjectError.limit }
        let result = try standalone ? Ref(number: reserved + mapping.count + 1, generation: 0) : destination.allocate()
        mapping[ref] = result
        return result
    }

    func readDestinations(_ catalog: PDFDictionary) throws {
        if let value = catalog["Dests"] { legacy = try source.dictionary(value) }
        guard let tree = catalog["Names"], let root = try source.dictionary(tree)["Dests"] else { return }
        var pending = [root]
        var seen = Set<Ref>()
        while let value = pending.popLast() {
            try Task.checkCancellation()
            budget -= 1
            guard budget > 0, pending.count < 100_000 else { throw PDFObjectError.limit }
            if let ref = value.reference, !seen.insert(ref).inserted { throw PDFObjectError.invalid }
            let fields = try source.dictionary(value)
            if let kids = fields["Kids"], let children = try source.resolve(kids).array {
                pending += children
            } else if let pairs = fields["Names"], let entries = try source.resolve(pairs).array,
                      entries.count.isMultiple(of: 2) {
                for i in stride(from: 0, to: entries.count, by: 2) {
                    guard names.count < 100_000 else { throw PDFObjectError.limit }
                    let key = try source.resolve(entries[i]).stringBytes()
                    guard names.updateValue(entries[i + 1], forKey: key) == nil else { throw PDFObjectError.invalid }
                }
            } else { throw PDFObjectError.invalid }
        }
    }

    func explicit(_ value: PDFValue) throws -> PDFValue {
        let raw = try source.resolve(value)
        let result: PDFValue
        if raw.array != nil {
            result = raw
        } else {
            let named: PDFValue?
            if let name = raw.name { named = legacy[name] }
            else { named = try names[raw.stringBytes()] }
            guard let named else { throw PDFObjectError.unsupported }
            let resolved = try source.resolve(named)
            result = try resolved.dictionary?["D"].map(source.resolve) ?? resolved
        }
        guard let array = result.array, (2...6).contains(array.count),
              let ref = array[0].reference, pages.contains(ref), array[1].name != nil else {
            throw PDFObjectError.invalid
        }
        for coordinate in array.dropFirst(2) {
            switch coordinate.kind {
            case .integer, .scalar, .reference: break
            default: throw PDFObjectError.invalid
            }
        }
        return result
    }

    func copyPage(_ ref: Ref, parent: Ref) throws {
        try Task.checkCancellation()
        guard let output = mapping[ref], var page = try source.object(ref).dictionary,
              page["B"] == nil else { throw PDFObjectError.unsupported }
        var ancestor = page.removeValue(forKey: "Parent")
        var depth = 0
        while let value = ancestor {
            depth += 1
            guard depth <= 64 else { throw PDFObjectError.invalid }
            let node = try source.dictionary(value)
            for key in ["MediaBox", "CropBox", "Rotate", "Resources"] where page[key] == nil {
                page[key] = node[key]
            }
            ancestor = node["Parent"]
        }
        guard let media = page["MediaBox"] else { throw PDFObjectError.invalid }
        if page["CropBox"] == nil { page["CropBox"] = media }
        var patch = ["Parent": Data(parent.token.utf8)]
        if page["Resources"] == nil { patch["Resources"] = Data("<<>>".utf8) }
        if page["Rotate"] == nil { patch["Rotate"] = Data("0".utf8) }
        try destination.replace(output, with: encode(page, patch: patch))
    }

    func mergeForm(_ form: PDFValue, resident: PDFValue?, names: [Int: Data]) throws -> Data {
        let incoming = try source.dictionary(form)
        let current = try resident.map(destination.dictionary) ?? [:]
        let roots = try incoming["Fields"].map { try source.resolve($0).array ?? [] } ?? []
        var fields = try current["Fields"].map { try destination.resolve($0).array?.map(\.raw) ?? [] } ?? []
        for (index, root) in roots.enumerated() {
            guard let id = root.reference else { throw PDFObjectError.unsupported }
            renamed[id] = names[index]
            fields.append(try copy(root))
        }
        var array = Data([91])
        for field in fields { array.append(field); array.append(32) }
        array.append(93)
        var patch = ["Fields": array]
        for (key, value) in incoming where key != "Fields" && current[key] == nil {
            patch[key] = try copy(value)
        }
        return try PDFObjectStore.encode(current, replacing: patch)
    }

    func encode(_ fields: PDFDictionary, patch: [String: Data] = [:]) throws -> Data {
        if reserved > 0 {
            // Never follow back-references into a document or interactive graph.
            let forbidden = ["Page", "Pages", "Catalog", "Annot", "Filespec", "EmbeddedFile", "Action", "StructElem"]
            if let type = fields["Type"], let name = try source.resolve(type).name, forbidden.contains(name) {
                throw PDFObjectError.unsupported
            }
            if fields["Annots"] != nil || fields["OpenAction"] != nil || fields["EF"] != nil ||
                fields["JS"] != nil || fields["AA"] != nil || fields["AcroForm"] != nil ||
                (fields["Rect"] != nil && fields["Subtype"] != nil) {
                throw PDFObjectError.unsupported
            }
        }
        if let font = fields["FontFile2"]?.reference { trueTypeFonts.insert(font) }
        var updates = patch
        // /S also identifies actions and /C can be an annotation color.
        // Only structure elements use the catalog's roles and classes.
        if fields["Type"]?.name == "StructElem" ||
            (fields["Type"] == nil && fields["Subtype"] == nil &&
             fields["S"] != nil && fields["P"]?.reference != nil) {
            if !roleNames.isEmpty, let value = fields["S"], let role = try source.resolve(value).name,
               let fresh = roleNames[role] {
                updates["S"] = Data("/\(fresh)".utf8)
            }
            if !classNames.isEmpty, let classes = fields["C"] { updates["C"] = try mappedClasses(classes) }
        }
        if !headerIDs.isEmpty, fields["O"]?.name == "Table", let headers = fields["Headers"] {
            guard let list = try source.resolve(headers).array else { throw PDFObjectError.invalid }
            var data = Data([91])
            for item in list {
                let id = try source.resolve(item)
                data.append(try headerIDs[id.stringBytes()] ?? id.raw)
                data.append(32)
                guard data.count < 32 << 20 else { throw PDFObjectError.limit }
            }
            data.append(93)
            updates["Headers"] = data
        }
        if let parentKeys {
            for key in ["StructParent", "StructParents"] {
                guard let value = fields[key] else { continue }
                guard let index = try source.resolve(value).integer, let new = parentKeys[index] else {
                    throw PDFObjectError.unsupported
                }
                updates[key] = Data(String(new).utf8)
            }
        }
        // A page duplicate can return to a document whose live annotations
        // still use these names. Popup and reply references follow the graph.
        if freshAnnotationNames, fields["NM"] != nil, fields["Rect"] != nil, fields["Subtype"] != nil {
            updates["NM"] = Data("(\(UUID().uuidString))".utf8)
        }
        let localLink = fields["Subtype"]?.name == "Link"
        if localLink, let dest = fields["Dest"] {
            // Normalize both direct and named destinations to the same explicit
            // action as the clipboard writer. Ignore legacy placeholder actions.
            var action = Data("<< /S /GoTo /D ".utf8)
            action.append(try copy(explicit(dest)))
            action.append(Data(" >>".utf8))
            updates["A"] = action
        }
        for (key, value) in fields where updates[key] == nil {
            if reserved > 0 && ["Metadata", "PieceInfo", "StructParents", "StructParent", "AF"].contains(key) { continue }
            if localLink && key == "Dest" { continue }
            // Orphan keys from an untagged source have no meaning in another document.
            if !standalone && !copyStructure && (key == "StructParent" || key == "StructParents") { continue }
            if (key == "D" && fields["S"]?.name == "GoTo") || (standalone && key == "Dest" && fields["Title"] != nil) {
                updates[key] = try copy(explicit(value))
            } else { updates[key] = try copy(value) }
        }
        return try PDFObjectStore.encode([:], replacing: updates)
    }

    func copy(_ value: PDFValue) throws -> Data {
        budget -= 1
        guard budget >= 0 else { throw PDFObjectError.limit }
        if budget.isMultiple(of: 512) { try Task.checkCancellation() }
        switch value.kind {
        case .reference(let ref):
            if mapping[ref] == nil { pending.append(ref) }
            return try Data(assign(ref).token.utf8)
        case .array(let items):
            var data = Data([91])
            for item in items {
                data.append(try copy(item))
                guard data.count < 32 << 20 else { throw PDFObjectError.limit }
                data.append(32)
            }
            data.append(93)
            return data
        case .dictionary(let fields): return try encode(fields)
        default: return value.raw
        }
    }

    func finish(write: ((Ref, Data) throws -> Void)? = nil) throws {
        while let ref = pending.popLast() {
            let value = try source.object(ref)
            guard let output = mapping[ref] else { throw PDFObjectError.invalid }
            var data: Data
            if let fields = value.dictionary {
                if !standalone, let type = fields["Type"]?.name, ["Pages", "Page", "Catalog"].contains(type) {
                    throw PDFObjectError.unsupported
                }
                var patch = [String: Data]()
                patch["T"] = renamed[ref]
                patch["Lang"] = inheritedLanguages[ref]
                patch["ID"] = rewrittenIDs[ref]
                var stream = try source.encodedStream(ref, value: value, trueType: trueTypeFonts.contains(ref))
                // Some producers omit the zlib trailer on empty Form XObjects.
                // A valid header without a preset dictionary and a final empty
                // fixed-Huffman block prove the output is empty (Adler-32 = 1).
                if let bytes = stream, bytes.count == 4, fields["Subtype"]?.name == "Form",
                   fields["Filter"]?.name == "FlateDecode", fields["DecodeParms"] == nil,
                   bytes[0] & 0x8f == 8, bytes[1] & 0x20 == 0,
                   (Int(bytes[0]) * 256 + Int(bytes[1])).isMultiple(of: 31),
                   bytes[2] == 3, bytes[3] == 0 {
                    stream?.append(contentsOf: [0, 0, 0, 1])
                }
                if let stream { patch["Length"] = Data(String(stream.count).utf8) }
                data = try encode(fields, patch: patch)
                if let stream {
                    data.append(Data("\nstream\n".utf8))
                    data.append(stream)
                    data.append(Data("\nendstream".utf8))
                }
            } else { data = try copy(value) }
            if let write { try write(output, data) }
            else { try destination.replace(output, with: data) }
        }
    }
}

private extension PDFObjectStore {
    func nonNullMap(_ value: PDFValue) throws -> PDFDictionary {
        // Some producers explicitly null out standard roles.
        let null = Data("null".utf8)
        return try dictionary(value).filter { try resolve($0.value).raw != null }
    }

    // A role can be used directly without an entry in RoleMap. Look only
    // at the structure hierarchy, never action dictionaries or stream data.
    func structureIndex(_ root: PDFDictionary) throws -> (roles: Set<String>, ids: StructureIDs) {
        guard let kids = root["K"] else { throw PDFObjectError.unsupported }
        var roles = Set<String>()
        var ids = StructureIDs()
        var pending = [kids], seen = Set<Ref>()
        var budget = 1_000_000
        while let value = pending.popLast() {
            budget -= 1
            guard budget >= 0 else { throw PDFObjectError.limit }
            if budget.isMultiple(of: 512) { try Task.checkCancellation() }
            if let id = value.reference, !seen.insert(id).inserted { continue }
            let item = try resolve(value)
            if let children = item.array {
                guard children.count + pending.count <= budget else { throw PDFObjectError.limit }
                pending += children
            } else if let node = item.dictionary, let key = node["S"] {
                if let role = try resolve(key).name { roles.insert(role) }
                if let id = node["ID"] {
                    guard let ref = value.reference else { throw PDFObjectError.unsupported }
                    try ids.register(resolve(id), element: ref)
                }
                if let nested = node["K"] { pending.append(nested) }
            }
        }
        return (roles, ids)
    }

    func terminalRole(_ key: String, in map: PDFDictionary) throws -> PDFValue {
        var current = key
        var visited = Set<String>()
        while let item = map[current] {
            guard visited.count < 64, visited.insert(current).inserted else { throw PDFObjectError.invalid }
            let value = try resolve(item)
            guard let next = value.name else { throw PDFObjectError.unsupported }
            if map[next] == nil { return value }
            current = next
        }
        throw PDFObjectError.invalid
    }

    func partialTags(_ catalog: PDFDictionary) throws -> Data {
        let mark = try catalog["MarkInfo"].map(dictionary) ?? [:]
        return try Self.encode(mark, replacing: ["Marked": Data("false".utf8)])
    }

    func structureChildren(_ root: PDFValue) throws -> [PDFValue] {
        guard let kids = try dictionary(root)["K"] else { throw PDFObjectError.unsupported }
        let result = try resolve(kids).array ?? [kids]
        for item in result {
            guard item.reference != nil, try dictionary(item)["P"]?.reference == root.reference else {
                throw PDFObjectError.invalid
            }
        }
        return result
    }

    func parentEntries(_ root: PDFDictionary) throws -> [Int: PDFValue] {
        guard let tree = root["ParentTree"] else { throw PDFObjectError.unsupported }
        var pending = [tree], seen = Set<PDFObjectReference>()
        var entries = [Int: PDFValue]()
        var budget = 250_000
        while let value = pending.popLast() {
            try Task.checkCancellation()
            budget -= 1
            guard budget >= 0 else { throw PDFObjectError.limit }
            if let id = value.reference, !seen.insert(id).inserted { throw PDFObjectError.invalid }
            let node = try dictionary(value)
            if let kids = node["Kids"] {
                guard node["Nums"] == nil, let children = try resolve(kids).array,
                      children.count + pending.count <= budget else { throw PDFObjectError.invalid }
                pending += children
            } else {
                guard let nums = node["Nums"], let items = try resolve(nums).array,
                      items.count.isMultiple(of: 2) else { throw PDFObjectError.invalid }
                for i in stride(from: 0, to: items.count, by: 2) {
                    guard let key = items[i].integer, key >= 0, key < Int(Int32.max),
                          entries[key] == nil, entries.count < 250_000 else { throw PDFObjectError.invalid }
                    entries[key] = items[i + 1]
                }
            }
        }
        return entries
    }
}

private extension PageImporter {
    func mappedClasses(_ value: PDFValue) throws -> Data {
        func mapped(_ item: PDFValue) throws -> Data {
            let token = try source.resolve(item)
            if let key = token.name {
                return classNames[key].map { Data("/\($0)".utf8) } ?? token.raw
            }
            guard token.integer != nil else { throw PDFObjectError.invalid }
            return token.raw
        }
        guard let items = try source.resolve(value).array else { return try mapped(value) }
        var array = Data([91])
        for item in items {
            array.append(try mapped(item))
            array.append(32)
            guard array.count < 32 << 20 else { throw PDFObjectError.limit }
        }
        array.append(93)
        return array
    }

    func inheritLanguage(_ root: PDFValue, _ language: PDFValue?) throws {
        guard let language else { return }
        let token = try copy(language)
        for item in try source.structureChildren(root) {
            if let id = item.reference, try source.dictionary(item)["Lang"] == nil {
                inheritedLanguages[id] = token
            }
        }
    }

    // Resolve aliases within their own document before combining the two
    // dictionaries. An existing intermediate name can mean something else.
    private func mergeRoles(_ other: PDFDictionary, host: PDFDictionary, localRoles: Set<String>,
                            incomingRoles: Set<String>, splice: inout StructureSplice) throws -> Data {
        let local = try host["RoleMap"].map(destination.nonNullMap) ?? [:]
        let incoming = try other["RoleMap"].map(source.nonNullMap) ?? [:]
        let hostRoles = try Dictionary(uniqueKeysWithValues: local.keys.map {
            ($0, try destination.terminalRole($0, in: local))
        })
        let importedRoles = try Dictionary(uniqueKeysWithValues: incoming.keys.map {
            ($0, try source.terminalRole($0, in: incoming))
        })
        var active = Set(hostRoles.values.compactMap(\.name))
        var targets = Set(importedRoles.values.compactMap(\.name))
        active.formUnion(localRoles.subtracting(local.keys))
        targets.formUnion(incomingRoles.subtracting(incoming.keys))
        var reserved = Set(local.keys).union(incoming.keys).union(active).union(targets)
        var suffix = 0
        func uniqueName() -> String {
            while true {
                let fresh = "ImportedRole\(suffix)"
                suffix += 1
                if reserved.insert(fresh).inserted { return fresh }
            }
        }
        var merged = [String: Data]()
        for key in hostRoles.keys.sorted() {
            // A host definition such as /Art /P must not capture an
            // incoming /Article /Art. Move the host alias and its uses.
            let output = targets.contains(key) ? uniqueName() : key
            if output != key { splice.residentRoles[key] = output }
            merged[output] = hostRoles[key]?.raw
        }
        for key in importedRoles.keys.sorted() {
            guard let target = importedRoles[key] else { throw PDFObjectError.invalid }
            if hostRoles[key]?.name == target.name { continue }
            let output = merged[key] != nil || active.contains(key) ? uniqueName() : key
            if output != key { roleNames[key] = output }
            merged[output] = target.raw
        }
        return try PDFObjectStore.encode([:], replacing: merged)
    }

    private func mergeClasses(_ classes: PDFValue, resident: PDFValue?) throws -> Data {
        let local = try resident.map(destination.nonNullMap) ?? [:]
        let incoming = try source.nonNullMap(classes)
        var additions = [String: Data]()
        var suffix = 0
        for key in incoming.keys.sorted() {
            guard let item = incoming[key] else { throw PDFObjectError.invalid }
            // Identical serialized references can point to different objects.
            if local[key] != nil {
                var fresh: String
                repeat {
                    fresh = "ImportedClass\(suffix)"
                    suffix += 1
                } while local[fresh] != nil || incoming[fresh] != nil
                classNames[key] = fresh
                additions[fresh] = try copy(item)
            } else { additions[key] = try copy(item) }
        }
        return try PDFObjectStore.encode(local, replacing: additions)
    }

    /// Reuse the resident root so imported /P references point back to it.
    /// MCIDs stay local to their page or stream. Only ParentTree keys move.
    func mergeStructure(_ incoming: PDFValue, into resident: PDFValue, slot: Int,
                        language: PDFValue?) throws {
        let host = try destination.dictionary(resident)
        let other = try source.dictionary(incoming)
        let supported: Set<String> = ["Type", "K", "ParentTree", "ParentTreeNextKey", "RoleMap", "ClassMap", "IDTree"]
        guard let old = incoming.reference, let target = resident.reference, mapping[old] == nil,
              Set(other.keys).isSubset(of: supported), Set(host.keys).isSubset(of: supported)
        else { throw PDFObjectError.unsupported }
        mapping[old] = target
        var splice = StructureSplice(store: destination, slot: slot)
        let middle = slot > 0 && slot < destination.pages.count
        let imported = try source.structureChildren(incoming).map(copy)
        var patch = [String: Data]()
        let local = try destination.structureIndex(host)
        let foreign = try source.structureIndex(other)
        splice.ids = local.ids
        for (key, entry) in foreign.ids.entries.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            _ = try copy(entry.element.value)
            guard let output = mapping[entry.element] else { throw PDFObjectError.invalid }
            if local.ids.entries[key] != nil {
                let replacement = try splice.ids.fresh(for: output, excluding: foreign.ids)
                rewrittenIDs[entry.element] = replacement
                headerIDs[key] = replacement
            } else { try splice.ids.add(key, token: entry.token, element: output) }
        }
        if other["RoleMap"] != nil || host["RoleMap"] != nil {
            patch["RoleMap"] = try mergeRoles(other, host: host, localRoles: local.roles,
                                              incomingRoles: foreign.roles, splice: &splice)
        }
        if middle || !splice.residentRoles.isEmpty {
            patch["K"] = try splice.splice(resident, inserting: imported)
        } else {
            let local = try destination.structureChildren(resident).map(\.raw)
            var kids = Data([91])
            for item in (slot == 0 ? imported + local : local + imported) {
                kids.append(item)
                kids.append(32)
            }
            kids.append(93)
            patch["K"] = kids
        }
        if !splice.ids.entries.isEmpty || host["IDTree"] != nil || other["IDTree"] != nil {
            patch["IDTree"] = try splice.ids.write(to: destination)
        }
        let incomingEntries = try source.parentEntries(other)
        let preserve = incomingEntries.isEmpty && !splice.needsParentChanges
        // Parent keys need not follow page order. Append the new range to
        // the existing number tree even when the page goes in the middle.
        var branches = [Ref]()
        var upper = -1
        if !preserve, !splice.needsParentChanges, let tree = host["ParentTree"],
           let kids = try destination.dictionary(tree)["Kids"],
           let nodes = try destination.resolve(kids).array, let last = nodes.last,
           let bounds = try destination.dictionary(last)["Limits"],
           let limits = try destination.resolve(bounds).array, limits.count == 2,
           let end = limits[1].integer, end >= 0, end < Int(Int32.max) {
            branches = nodes.compactMap(\.reference)
            guard branches.count == nodes.count else { throw PDFObjectError.invalid }
            upper = end
        }
        let current = try preserve || !branches.isEmpty ? [:] : destination.parentEntries(host)
        var next = max((current.keys.max() ?? upper) + 1, host["ParentTreeNextKey"]?.integer ?? 0)
        guard next <= Int(Int32.max) - incomingEntries.count else { throw PDFObjectError.limit }
        var remap = [Int: Int]()
        for key in incomingEntries.keys.sorted() {
            remap[key] = next
            next += 1
        }
        parentKeys = remap
        try inheritLanguage(incoming, language)
        if let classes = other["ClassMap"] {
            patch["ClassMap"] = try mergeClasses(classes, resident: host["ClassMap"])
        }
        // A page with no parent entries does not require reading or
        // flattening the host's potentially very sparse number tree.
        if preserve {
            try destination.replace(target, with: PDFObjectStore.encode(host, replacing: patch))
            return
        }
        let revised = try splice.updatedParents(current)
        var tree = Data("<<".utf8)
        if !branches.isEmpty {
            tree.append(Data(" /Limits [\(next - remap.count) \(next - 1)]".utf8))
        }
        tree.append(Data(" /Nums [".utf8))
        for (index, entries) in [current, incomingEntries].enumerated() {
            // The same key may occur in both trees.
            for key in entries.keys.sorted() {
                guard let value = entries[key] else { throw PDFObjectError.invalid }
                let newKey = index == 0 ? key : remap[key]
                guard let newKey else { throw PDFObjectError.invalid }
                tree.append(Data(" \(newKey) ".utf8))
                tree.append(index == 0 ? (revised[key] ?? value.raw) : try copy(value))
                guard tree.count < 32 << 20 else { throw PDFObjectError.limit }
            }
        }
        tree.append(Data(" ] >>".utf8))
        var parent = try destination.allocate()
        try destination.replace(parent, with: tree)
        if !branches.isEmpty {
            branches.append(parent)
            parent = try destination.allocate()
            let kids = branches.map(\.token).joined(separator: " ")
            try destination.replace(parent, with: Data("<< /Kids [\(kids)] >>".utf8))
        }
        patch["ParentTree"] = Data(parent.token.utf8)
        patch["ParentTreeNextKey"] = Data(String(next).utf8)
        try destination.replace(target, with: PDFObjectStore.encode(host, replacing: patch))
    }
}
