import CoreGraphics
import Foundation

struct ReaderNoteGraph: Equatable, Sendable {
    struct Label: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
    }

    struct Node: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let notebook: Label
        let tags: [Label]
        let path: String?

        var folder: String? {
            path.map { value in value.lastIndex(of: "/").map { String(value[..<$0]) } ?? "" }
        }

        func folderLabel() -> Label {
            if let folder {
                return .init(id: "folder:" + folder, title: folder.isEmpty ? String(appLocalized: "Root Folder") : folder)
            }
            return .init(id: "no-folder", title: String(appLocalized: "No Folder"))
        }

        func group(by group: Grouping, activeTag: String?) -> Label? {
            switch group {
            case .none: nil
            case .tag: tags.first { $0.id == activeTag } ?? tags.first
                    ?? .init(id: "untagged", title: String(appLocalized: "Untagged"))
            case .notebook: notebook
            case .folder: folderLabel()
            case .path: path.map { .init(id: "path:" + $0, title: $0) }
                    ?? .init(id: "no-path", title: String(appLocalized: "No Markdown Path"))
            }
        }
    }

    struct Edge: Hashable, Sendable {
        let source: UUID
        let target: UUID
    }

    enum Grouping: CaseIterable, Sendable {
        case none, tag, notebook, folder, path
    }

    struct Filters: Equatable, Sendable {
        var tag: String?
        var notebook: String?
        var folder: String?
        var path = ""

        var isActive: Bool { tag != nil || notebook != nil || folder != nil || !path.isEmpty }

        func includes(_ node: Node) -> Bool {
            let pathQuery = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return (tag.map { id in node.tags.contains { $0.id == id } } ?? true)
                && (notebook.map { node.notebook.id == $0 } ?? true)
                && (folder.map { node.folderLabel().id == $0 } ?? true)
                && (pathQuery.isEmpty || node.path?.localizedStandardContains(pathQuery) == true)
        }
    }

    struct Topology: Equatable, Sendable {
        let ids: [UUID]
        let edges: Set<Edge>
        let focus: UUID?
    }

    let nodes: [Node]
    let edges: Set<Edge>
    let focus: UUID?

    var topology: Topology { .init(ids: nodes.map(\.id), edges: edges, focus: focus) }

    func projected(depth: Int, filters: Filters) -> Self {
        let withinDepth = focus.map { neighborhood(of: $0, depth: depth) }
        let kept = nodes.filter { node in
            node.id == focus || (withinDepth?.contains(node.id) ?? true) && filters.includes(node)
        }
        let ids = Set(kept.map(\.id))
        return .init(nodes: kept, edges: edges.filter { ids.contains($0.source) && ids.contains($0.target) }, focus: focus)
    }

    private func neighborhood(of focus: UUID, depth: Int) -> Set<UUID> {
        var neighbors: [UUID: Set<UUID>] = [:]
        for edge in edges {
            neighbors[edge.source, default: []].insert(edge.target)
            neighbors[edge.target, default: []].insert(edge.source)
        }
        var seen: Set<UUID> = [focus]
        var frontier: Set<UUID> = [focus]
        for _ in 0..<max(0, depth) {
            let next = Set(frontier.flatMap { neighbors[$0, default: []] }).subtracting(seen)
            if next.isEmpty { break }
            seen.formUnion(next)
            frontier = next
        }
        return seen
    }
}

/// Repulsion is local to nearby grid cells so large collections of disconnected notes stay interactive.
struct ReaderNoteGraphLayout: Equatable, Sendable {
    let locations: [UUID: CGPoint]
    let bounds: CGRect

    init(_ topology: ReaderNoteGraph.Topology) throws {
        let ids = topology.ids
        let indexes = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        let fixed = topology.focus.flatMap { indexes[$0] }
        let goldenAngle = Double.pi * (3 - sqrt(5))
        var points = ids.indices.map { index -> SIMD2<Double> in
            let angle = Double(index) * goldenAngle
            let radius = 55 * sqrt(Double(index + 1))
            return index == fixed ? .zero : .init(cos(angle) * radius, sin(angle) * radius)
        }
        let edges = topology.edges.compactMap { edge -> (Int, Int)? in
            guard let from = indexes[edge.source], let to = indexes[edge.target], from != to else { return nil }
            return (min(from, to), max(from, to))
        }.sorted { $0 < $1 }
        var connections: [(Int, Int)] = []
        for edge in edges where connections.last.map({ $0 != edge }) ?? true { connections.append(edge) }
        for iteration in 0..<(points.count > 500 ? 54 : 78) where points.count > 1 {
            try Task.checkCancellation()
            var forces = points.map { $0 * -0.003 }
            let cells = points.map(Cell.init)
            let grid = Dictionary(grouping: points.indices, by: { cells[$0] })
            for index in points.indices {
                let cell = cells[index]
                for dx in -1...1 {
                    for dy in -1...1 {
                        for other in grid[Cell(x: cell.x + dx, y: cell.y + dy), default: []] where other > index {
                            let delta = points[index] - points[other]
                            let distance = Self.length(delta)
                            guard distance < Cell.width else { continue }
                            let direction: SIMD2<Double> = distance > 0.01 ? delta / distance : .init(1, 0)
                            let force = direction * min(28, 11_000 / (distance * distance + 24))
                            forces[index] += force
                            forces[other] -= force
                        }
                    }
                }
            }
            for (from, to) in connections {
                let delta = points[to] - points[from]
                let distance = Self.length(delta)
                guard distance > 0.01 else { continue }
                let strength = min(26, max(-26, (distance - 95) * 0.10))
                let force = delta / distance * strength
                forces[from] += force
                forces[to] -= force
            }
            let maximumStep = max(1, 19 - Double(iteration) * 0.21)
            for index in points.indices where index != fixed {
                let magnitude = Self.length(forces[index])
                if magnitude > 0 { points[index] += forces[index] * min(0.75, maximumStep / magnitude) }
            }
        }
        if points.count == 1 { points[0] = .zero }
        let final = points.map { CGPoint(x: $0.x, y: $0.y) }
        locations = Dictionary(uniqueKeysWithValues: zip(ids, final))
        if let first = final.first {
            let box = final.reduce(CGRect(origin: first, size: .zero)) { rect, point in
                rect.union(CGRect(origin: point, size: .zero))
            }
            if fixed != nil {
                let x = max(abs(box.minX), abs(box.maxX))
                let y = max(abs(box.minY), abs(box.maxY))
                bounds = CGRect(x: -x, y: -y, width: x * 2, height: y * 2)
            } else {
                bounds = box
            }
        } else {
            bounds = .zero
        }
    }

    private static func length(_ vector: SIMD2<Double>) -> Double { hypot(vector.x, vector.y) }

    private struct Cell: Hashable {
        static let width = 125.0
        let x: Int
        let y: Int

        init(_ point: SIMD2<Double>) {
            self.init(x: Int(floor(point.x / Self.width)), y: Int(floor(point.y / Self.width)))
        }

        init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }
}
