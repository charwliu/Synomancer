import CoreGraphics
import Foundation
import PDFObjectStore

extension PDFObjectStore {
    /// The normal appearance is fitted to Rect by the PDF viewer. Translate
    /// only page-space geometry so authored appearance streams stay untouched.
    func movedAnnotation(_ fields: PDFDictionary, by delta: CGSize, pageToUser map: CGAffineTransform,
                         size: CGSize, appearance: Data?, metadata: [String: Data] = [:]) throws -> Data {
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
        let offset = CGPoint(x: map.a * delta.width + map.c * delta.height,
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
                let rectangle = CGRect(x: points[0], y: points[1], width: points[2] - points[0],
                                       height: points[3] - points[1]).standardized.applying(map.inverted())
                let target = rectangle.offsetBy(dx: delta.width, dy: delta.height)
                guard !target.isEmpty, CGRect(origin: .zero, size: size).insetBy(dx: -0.00001, dy: -0.00001)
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

    init(store: PDFObjectStore, entries: [PDFValue], changing: Set<Int>, deleting: Set<Int>,
         replying: Set<Int> = [], detachReplies: Bool) throws {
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
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            let value = try store.resolve(entry)
            budget -= value.raw.count
            guard budget >= 0, let item = value.dictionary else { throw invalid }
            items.append(item)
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
                try store.replace(ref, with: PDFObjectStore.encode(item, replacing: [:]))
            }
        }
    }
}
