import GraphicsCore
import Foundation
import PDFObjectStore

extension PDFObjectStore {
    // Clone the form because other stamps can reference the same artwork.
    // The viewer fits its transformed BBox into the new Rect, including translation.
    func turnedStamp(_ fields: PDFDictionary, degrees: Int) throws -> Data {
        guard degrees == 90 || degrees == -90 || degrees == 180 else { throw PDFUnsupported("stamp rotation") }
        let ref = try normalForm(in: fields).ref
        let value = try object(ref)
        let form = try require(value.dictionary)
        let bytes = try require(encodedStream(ref, value: value))
        var m: [Double] = [1, 0, 0, 1, 0, 0]
        if let matrix = form["Matrix"] {
            let components = try require(resolve(matrix).array)
            guard components.count == 6 else { throw PDFUnsupported("stamp matrix") }
            m = try components.map { Double(try require(Double(String(decoding: $0.raw, as: UTF8.self)))) }
        }
        let rotated = try stampMatrix(m, degrees: degrees)
        var copy = try PDFObjectStore.encode(form, replacing: ["Matrix": Data(stampArray(rotated).utf8)])
        copy.append(Data("\nstream\n".utf8))
        copy.append(bytes)
        copy.append(Data("\nendstream".utf8))
        let next = try allocate()
        try replace(next, with: copy)
        return try replacingStampForm(fields, with: next)
    }

    func replacingStampForm(_ fields: PDFDictionary, with ref: PDFObjectReference) throws -> Data {
        let ap = try dictionary(require(fields["AP"]))
        let selected = try normalForm(in: fields)
        var normal = Data(ref.token.utf8)
        if let states = selected.states, let key = selected.state?.name {
            normal = try PDFObjectStore.encode(states, replacing: [key: normal])
        }
        return try PDFObjectStore.encode(ap, replacing: ["N": normal])
    }

    func stampMatrix(_ m: [Double], degrees: Int) throws -> [Double] {
        guard m.count == 6 else { throw PDFUnsupported("stamp matrix") }
        switch degrees {
        case 0: return m
        case 180: return m.map { -$0 }
        case 90, -90:
            let sign: Double = degrees == 90 ? 1 : -1
            return [-m[1], m[0], -m[3], m[2], -m[5], m[4]].map { $0 * sign }
        default: throw PDFUnsupported("stamp rotation")
        }
    }

    func stampArray(_ values: [Double]) throws -> String {
        let body = try values.map(numberString).joined(separator: " ")
        return "[\(body)]"
    }

    func stampPlacement(_ fields: PDFDictionary, box: Rect2D, degrees: Int) throws -> [String: Data] {
        let rect = try stampArray([box.minX, box.minY, box.maxX, box.maxY])
        var patch = ["Rect": Data(rect.utf8)]
        // A resize only changes Rect. Preserve the AP reference and omit
        // rotation keys entirely when the original had none.
        if degrees == 0 { return patch }
        guard degrees == 90 || degrees == -90 || degrees == 180 else { throw PDFUnsupported("stamp rotation") }
        let angle = ((fields["SynomancerDesignRotation"]?.integer ?? 0) % 360 + degrees + 360) % 360
        patch["SynomancerDesignRotation"] = Data(String(angle).utf8)
        // Custom text stamps also record the angle in unrotated PDF space.
        if let original = fields["SynomancerStampAngle"]?.integer {
            patch["SynomancerStampAngle"] = Data(String((original % 360 + degrees + 360) % 360).utf8)
        }
        return patch
    }


    /// The normal appearance is fitted to Rect by the PDF viewer. Translate
    /// only page-space geometry so authored appearance streams stay untouched.
    func movedAnnotation(_ fields: PDFDictionary, by delta: Size2D, pageToUser map: Affine2D,
                         size: Size2D, appearance: Data?, metadata: [String: Data] = [:]) throws -> Data {
        guard delta.width.isFinite, delta.height.isFinite, delta != .zero,
              fields["A"] == nil, fields["AA"] == nil,
              fields["Path"] == nil, fields["Measure"] == nil else {
            throw PDFUnsupported("annotation movement")
        }
        let kind = fields["Subtype"]?.name
        guard (kind == "Line") == (fields["L"] != nil),
              (kind == "PolyLine" || kind == "Polygon") == (fields["Vertices"] != nil) else {
            throw PDFUnsupported("annotation geometry")
        }
        let offset = Point2D(x: map.a * delta.width + map.c * delta.height,
                             y: map.b * delta.width + map.d * delta.height)
        var budget = 131_072
        func translate(_ value: PDFValue, key: String) throws -> Data {
            let coords = try require(resolve(value).array)
            budget -= coords.count
            guard budget >= 0, coords.count >= 2, coords.count.isMultiple(of: 2) else {
                throw PDFUnsupported("annotation point list")
            }
            let points = try coords.map { try require(Double(String(decoding: $0.raw, as: UTF8.self))) }
            switch key {
            case "Rect":
                guard points.count == 4 else { throw PDFUnsupported("annotation rectangle") }
                let rectangle = Rect2D(x: points[0], y: points[1], width: points[2] - points[0],
                                       height: points[3] - points[1]).standardized.applying(map.inverted())
                let target = rectangle.offsetBy(dx: delta.width, dy: delta.height)
                guard !target.isEmpty, Rect2D(origin: .zero, size: size).insetBy(dx: -0.00001, dy: -0.00001)
                        .contains(target) else { throw PDFUnsupported("annotation outside page") }
            case "QuadPoints":
                guard points.count.isMultiple(of: 8) else { throw PDFUnsupported("annotation quads") }
            case "L":
                guard points.count == 4 else { throw PDFUnsupported("line endpoints") }
            case "Vertices":
                guard points.count >= (kind == "Polygon" ? 6 : 4) else { throw PDFUnsupported("vertices") }
            case "CL":
                guard [4, 6].contains(points.count) else { throw PDFUnsupported("callout") }
            default: break
            }
            let moved = try points.enumerated().map { i, n in
                try numberString(n + (i.isMultiple(of: 2) ? offset.x : offset.y))
            }
            return Data(("[" + moved.joined(separator: " ") + "]").utf8)
        }

        var patch = metadata
        patch["Rect"] = try translate(require(fields["Rect"]), key: "Rect")
        if kind == "Line", fields["IC"] == nil, let encodedEnds = fields["LE"],
           let endings = (try? resolve(encodedEnds))?.array, endings.count == 2,
           endings.contains(where: { $0.name == "ClosedArrow" }) {
            if let encodedColor = fields["C"] {
                if let color = try? resolve(encodedColor),
                   let components = color.array, [1, 3, 4].contains(components.count),
                   components.allSatisfy({ value in
                       Double(String(decoding: value.raw, as: UTF8.self)).map { (0...1).contains($0) } == true
                   }) { patch["IC"] = color.raw }
            } else {
                patch["IC"] = Data("[0]".utf8)
            }
        }
        if let appearance {
            patch["AP"] = appearance
            if kind == "FreeText" { patch["SynomancerGenerated"] = Data("1".utf8) }
        }
        for key in ["QuadPoints", "CL", "Vertices", "L"] {
            if let value = fields[key] { patch[key] = try translate(value, key: key) }
        }
        if let ink = fields["InkList"] {
            let paths = try require(resolve(ink).array)
            guard (1...4096).contains(paths.count) else { throw PDFUnsupported("ink paths") }
            var data = Data("[".utf8)
            for path in paths {
                try Task.checkCancellation()
                data.append(try translate(path, key: "InkList"))
            }
            data.append(93)
            patch["InkList"] = data
        }
        return try Self.encode(fields, replacing: patch)
    }
}

/// Copy the affected discussion on this page as a unit. Reusing a parent's
/// object number would also edit any other page sharing that object.
struct AnnotationRelations {
    private(set) var fields = [Int: PDFDictionary]()
    private(set) var refs = [Int: PDFObjectReference]()
    private(set) var discarded: Set<Int>

    // Some full saves duplicate both dictionaries outside Annots. Only
    // accept a unique pair whose complete fields match the linked copies.
    static func duplicatePanels(_ items: [PDFDictionary], store: PDFObjectStore,
                                listed: Set<PDFObjectReference>) throws -> [Int: Int] {
        var candidates = [PDFObjectReference: [Int]]()
        for (i, item) in items.enumerated() {
            let key = item["Subtype"]?.name == "Popup" ? "Parent" : "Popup"
            if let ref = item[key]?.reference, !listed.contains(ref) {
                candidates[ref, default: []].append(i)
            }
        }
        var pairs = [Int: Int]()
        var budget = 32 << 20
        for (target, indices) in candidates where indices.count == 1 {
            let i = indices[0]
            guard items[i]["Subtype"]?.name != "Popup",
                  let child = try? store.object(target), let panel = child.dictionary,
                  panel["Subtype"]?.name == "Popup", let back = panel["Parent"]?.reference,
                  let matches = candidates[back], matches.count == 1,
                  let original = try? store.object(back), let owner = original.dictionary else { continue }
            budget -= child.raw.count + original.raw.count
            guard budget >= 0 else { throw PDFUnsupported("popup reference budget") }
            let j = matches[0]
            guard i != j, items[j]["Subtype"]?.name == "Popup",
                  owner.mapValues(\.raw) == items[i].mapValues(\.raw),
                  panel.mapValues(\.raw) == items[j].mapValues(\.raw) else { continue }
            pairs[i] = j
        }
        return pairs
    }

    static func duplicatePanels(_ data: Data, page: Int, count: Int) throws -> [Int: Int] {
        let store = try PDFObjectStore(data)
        guard store.pages.indices.contains(page), let value = try store.object(store.pages[page]).dictionary?["Annots"],
              let entries = try store.resolve(value).array, entries.count == count else { return [:] }
        var budget = 32 << 20
        let items = try entries.map { entry in
            let value = try store.resolve(entry)
            budget -= value.raw.count
            guard budget >= 0 else { throw PDFUnsupported("popup dictionary budget") }
            return try require(value.dictionary)
        }
        return try duplicatePanels(items, store: store, listed: Set(entries.compactMap(\.reference)))
    }

    init(store: PDFObjectStore, entries: [PDFValue], changing: Set<Int>, deleting: Set<Int>,
         replying: Set<Int> = [], detachReplies: Bool, popups: [Int: PopupChange] = [:]) throws {
        discarded = deleting
        let seeds = changing.union(deleting).union(replying)
        guard !seeds.isEmpty else { return }
        let invalid = PDFNativeSnapshot.LinkedAnnotation()
        guard entries.count <= 4096, seeds.allSatisfy(entries.indices.contains),
              replying.isDisjoint(with: deleting) else { throw invalid }
        var indices = [PDFObjectReference: Int]()
        var ambiguous = Set<Int>()
        for (i, entry) in entries.enumerated() {
            if let ref = entry.reference, let previous = indices.updateValue(i, forKey: ref) {
                ambiguous.insert(previous)
                ambiguous.insert(i)
            }
        }
        var links = [Int: [String: Int]]()
        var adjacency = [Int: [Int]]()
        var malformed = Set<Int>()
        var items = [PDFDictionary]()
        var budget = 32 << 20
        for entry in entries {
            try Task.checkCancellation()
            let value = try store.resolve(entry)
            budget -= value.raw.count
            guard budget >= 0, let item = value.dictionary else { throw invalid }
            items.append(item)
        }
        let duplicates = try Self.duplicatePanels(items, store: store, listed: Set(indices.keys))
        for (parent, child) in duplicates {
            items[parent]["Popup"] = entries[child]
            items[child]["Parent"] = entries[parent]
        }
        for (i, item) in items.enumerated() {
            let popup = item["Subtype"]?.name == "Popup"
            for key in popup ? ["Parent"] : ["Popup", "IRT"] {
                guard let value = item[key] else { continue }
                guard let ref = value.reference, let j = indices[ref], i != j else {
                    malformed.insert(i)
                    continue
                }
                links[i, default: [:]][key] = j
                adjacency[i, default: []].append(j)
                adjacency[j, default: []].append(i)
            }
        }
        var component = Set<Int>()
        var pending = Array(seeds)
        while let i = pending.popLast() {
            guard component.insert(i).inserted else { continue }
            guard !malformed.contains(i), !ambiguous.contains(i) else { throw invalid }
            pending += adjacency[i] ?? []
        }
        var dependents = [Int: [Int]]()
        var checked = Set<Int>()
        for i in component {
            let item = items[i]
            guard adjacency[i] != nil || replying.contains(i) else { continue }
            let flags = try item["F"].map { try require(store.resolve($0).integer) } ?? 0
            guard let kind = item["Subtype"]?.name,
                  kind == "Popup" || PDFReadingAnnotation.editableKinds.contains(kind),
                  flags >= 0, flags & (64 | 128 | 512) == 0,
                  !["A", "AA", "StructParent"].contains(where: { item[$0] != nil }) else { throw invalid }
            if kind == "Popup" {
                guard let parent = links[i]?["Parent"], links[parent]?["Popup"] == i,
                      item["IRT"] == nil, item["Popup"] == nil else { throw invalid }
                dependents[parent, default: []].append(i)
            } else {
                guard item["Parent"] == nil else { throw invalid }
                if let popup = links[i]?["Popup"] {
                    guard links[popup]?["Parent"] == i else { throw invalid }
                }
                if let parent = links[i]?["IRT"] {
                    guard items[parent]["Subtype"]?.name != "Popup" else { throw invalid }
                    if item["StateModel"] != nil { dependents[parent, default: []].append(i) }
                }
            }
            var chain = Set<Int>()
            var cursor: Int? = i
            while let index = cursor, !checked.contains(index) {
                guard chain.insert(index).inserted else { throw invalid }
                cursor = links[index]?["IRT"]
            }
            checked.formUnion(chain)
        }
        // A detached popup leaves its parent and the rest of the reply thread intact.
        for (parent, change) in popups {
            if case .remove = change {
                guard let child = links[parent]?["Popup"] else { throw invalid }
                discarded.insert(child)
                links[parent]?.removeValue(forKey: "Popup")
                items[parent].removeValue(forKey: "Popup")
            }
        }
        pending = Array(deleting)
        while let parent = pending.popLast() {
            for i in dependents[parent] ?? [] where discarded.insert(i).inserted { pending.append(i) }
        }
        guard discarded.isDisjoint(with: replying), discarded.subtracting(deleting).isDisjoint(with: changing) else {
            throw invalid
        }
        for i in component.sorted() where !discarded.contains(i) {
            if adjacency[i] != nil || replying.contains(i) || changing.contains(i) {
                refs[i] = try store.allocate()
            }
        }
        for (i, ref) in refs {
            var item = items[i]
            for (key, target) in links[i] ?? [:] {
                if let replacement = refs[target] {
                    item[key] = replacement.value
                } else {
                    guard key == "IRT", detachReplies, item["StateModel"] == nil,
                          item["RT"] == nil || item["RT"]?.name == "R" else { throw invalid }
                    item.removeValue(forKey: "IRT")
                    item.removeValue(forKey: "RT")
                }
            }
            fields[i] = item
            if !changing.contains(i) {
                var patch = [String: Data]()
                if let parent = links[i]?["Parent"], case .write(let window) = popups[parent] {
                    patch["Rect"] = Data(window.rect.utf8)
                    patch["Open"] = Data(String(window.open).utf8)
                }
                try store.replace(ref, with: PDFObjectStore.encode(item, replacing: patch))
            }
        }
    }
}
