import CoreGraphics
import Foundation
import PDFObjectStore
import struct GraphicsCore.Point2D

public struct PDFOutlineEntry: Identifiable, Sendable, Equatable {
    public let id: Int
    public let level: Int
    public let title: String
    public let link: PDFReadingLink?
    public let destinationPoint: CGPoint?
}

extension PDFReadingSnapshot {
    func outline(visit: ((PDFObjectRef, Int, ResolvedTarget?) throws -> Void)? = nil) throws -> [PDFOutlineEntry] {
        guard let documentRef, let first = documentRef.catalog["Outlines"]?["First"] else { return [] }
        var result = [PDFOutlineEntry]()
        var pending = [(first, 0)]
        var visited = Set<PDFObjectReference>()
        var budget = 8 << 20
        var names: [Data: PDFObjectRef]?
        while let (node, level) = pending.popLast() {
            try Task.checkCancellation()
            guard level < 128, result.count < 50_000,
                  node.reference.map({ visited.insert($0).inserted }) ?? true,
                  let bytes = try node["Title"]?.stringBytes(limit: 65538), bytes.count <= 16384
            else { throw PDFUnsupported("outline tree") }
            let title = try PageSpan.decodePDFString(bytes)
            budget -= title.utf8.count
            guard budget >= 0 else { throw PDFUnsupported("outline titles") }
            let destination = documentRef.target(node, names: &names)
            try visit?(node, level, destination)
            result.append(.init(id: result.count, level: level, title: title, link: destination?.link,
                                destinationPoint: destination?.point))
            if let next = node["Next"] { pending.append((next, level)) }
            if let child = node["First"] { pending.append((child, level + 1)) }
        }
        return result
    }
}

extension PDFObjectRef {
    func coordinate(_ i: Int) -> Double? {
        guard let item = self[i] else { return nil }
        if let n = item.number, abs(n) < 1e8 { return n }
        return item.value.raw == Data("null".utf8) ? Double(kPDFDestinationUnspecifiedValue) : nil
    }
}

extension PDFDocumentRef {
    private func destinationNames() -> [Data: PDFObjectRef] {
        guard let tree = catalog["Names"]?["Dests"] else { return [:] }
        var nodes = [tree], seen = Set<PDFObjectReference>()
        var names = [Data: PDFObjectRef]()
        var remaining = 100_000, budget = 8 << 20
        while let node = nodes.popLast() {
            guard !Task.isCancelled, node.reference.map({ seen.insert($0).inserted }) ?? true else { return [:] }
            if let kids = node["Kids"], let count = kids.value.array?.count {
                remaining -= count
                guard remaining >= 0 else { return [:] }
                for i in 0..<count {
                    guard let child = kids[i] else { return [:] }
                    nodes.append(child)
                }
            }
            if let pairs = node["Names"], let count = pairs.value.array?.count {
                remaining -= count / 2
                guard remaining >= 0, count.isMultiple(of: 2) else { return [:] }
                for i in stride(from: 0, to: count, by: 2) {
                    guard let key = try? pairs[i]?.stringBytes(limit: 16386), key.count <= 4096,
                          names[key] == nil, let value = pairs[i + 1] else { return [:] }
                    budget -= key.count
                    guard budget >= 0 else { return [:] }
                    names[key] = value["D"] ?? value
                }
            }
        }
        return names
    }

    func target(_ node: PDFObjectRef, names: inout [Data: PDFObjectRef]?) -> ResolvedTarget? {
        var target = node["Dest"]
        if let action = node["A"] {
            switch action["S"]?.name {
            case "URI":
                guard let text = action["URI"]?.text, let url = URL(string: text), PDFReadingLink.allowed(url) else { return nil }
                return (.web(url), nil, 0, nil)
            case "GoTo": target = action["D"]
            default: return nil
            }
        }
        if let key = target?.name {
            let item = catalog["Dests"]?[key]
            target = item?["D"] ?? item
        } else if let value = target, value.value.array == nil {
            guard let key = try? value.stringBytes(limit: 16386), key.count <= 4096 else { return nil }
            if names == nil { names = destinationNames() }
            target = names?[key]
        }
        guard let dest = target, let pageNode = dest[0], let n = pageNumber(pageNode) else { return nil }
        var zoom = kPDFDestinationUnspecifiedValue
        var xyz: Point2D?
        let kind = dest[1]?.name ?? ""
        if kind == "XYZ", (dest.count ?? 0) >= 5 {
            if let x = dest.coordinate(2), let y = dest.coordinate(3) { xyz = Point2D(x: x, y: y) }
            if let value = dest[4]?.number, (0..<1e8).contains(value) { zoom = value }
        }
        let point = page(at: n).flatMap { try? PageGeometry($0) }.flatMap { geometry in
            PDFReadingSnapshot.landing(kind, geometry: geometry) { i in
                guard let value = dest[i]?.number, abs(value) < 1e8 else { return nil }
                return value
            }
        }
        return (.page(n), point, zoom, xyz)
    }
}

extension PDFReadingDocument {
    public func outline() throws -> [PDFOutlineEntry] { try snapshot.outline() }
}
