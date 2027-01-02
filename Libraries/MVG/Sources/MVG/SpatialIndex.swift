import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D

extension Affine2D {
    func checkedGlyphPlacement() throws -> Self {
        // For an axis-aligned matrix within these bounds both the inverse
        // scales and the translated inverse are finite by construction.
        if b == 0, c == 0, abs(a) >= 1e-12, abs(a) <= 1e12, abs(d) >= 1e-12, abs(d) <= 1e12,
           abs(tx) <= 1e12, abs(ty) <= 1e12 { return self }
        return try checked()
    }
}

extension RecordedRun {
    func placement(at i: Int) throws -> Affine2D {
        let point = glyphs[i].position
        // PDF runs already carry the complete linear transform on each glyph.
        if fontSize == 1, runToUser.isIdentity, let t = glyphs[i].transform, t.tx == 0, t.ty == 0 {
            return try Affine2D(a: t.a, b: t.b, c: t.c, d: t.d, tx: point.x, ty: point.y).checkedGlyphPlacement()
        }
        return try runToUser.compose(.init(translationX: point.x, y: point.y))
            .compose(glyphs[i].transform ?? .identity)
            .compose(.init(scaleX: fontSize, y: fontSize)).checked()
    }
}

extension Rect2D {
    func expanded(for stroke: StrokeStyle?) -> Rect2D {
        guard let stroke else { return self }
        // Expand before the CTM, including square caps and miter tips under shear.
        let reach = stroke.width * max(2, stroke.miterLimit) * 0.5
        return insetBy(dx: -reach, dy: -reach)
    }

    fileprivate func conservative(in fallback: Rect2D) -> Rect2D {
        if isNull { return .null }
        guard [minX, minY, maxX, maxY].allSatisfy(\.isFinite) else { return fallback }
        return intersection(fallback)
    }
}

struct ReplaySelection {
    let commands: [Int]
    let glyphs: [Int: [Int]]
    let testedLeaves: Int
}

/// One immutable hierarchy per list. Child placements point into their own list's index.
/// Parent links and matching ends avoid copying the clip stack into every leaf.
struct SpatialIndex: Sendable {
    private struct Leaf: Sendable {
        let bounds: Rect2D
        let command: Int
        let glyph: Int?
    }
    private struct Node: Sendable {
        let bounds: Rect2D
        let range: Range<Int>
        let children: (Int, Int)?
    }
    private var nodes = [Node]()
    private var leaves = [Leaf]()
    private var parents = [Int]()
    private var ends = [Int: Int]()
    private var hasText = false
    private(set) var textGroups = [Int]()

    init(bounds: Rect2D, commands: [Command], outlines: [GlyphKey: RecordedPath], pageLocal: Bool = false) throws {
        var enclosing = -1
        var clip = bounds
        var saved = [Rect2D]()
        var groups = [Int]()
        var group = 0
        for (index, command) in commands.enumerated() {
            try Task.checkCancellation()
            parents.append(enclosing)
            switch command {
            case .text: groups.append(group)
            default:
                group += 1
                groups.append(group)
            }
            func add(_ rect: Rect2D, glyph: Int? = nil) {
                let box = rect.conservative(in: clip)
                if !box.isNull { leaves.append(.init(bounds: box, command: index, glyph: glyph)) }
            }
            switch command {
            case .clip(let path, let transform, _, _, _):
                enclosing = index
                saved.append(clip)
                clip = path.bounds.isEmpty ? .null : path.bounds.applying(transform).conservative(in: clip)
            case .end:
                guard enclosing >= 0, let previous = saved.popLast() else { throw MVGError.invalidState }
                ends[enclosing] = index
                enclosing = parents[enclosing]
                clip = previous
            case .shape(let shape, _, _, let stroke, let state):
                if !shape.path.isEmpty { add(shape.bounds.expanded(for: stroke).applying(state.transform)) }
            case .image(_, let rect, let state):
                add(rect.applying(state.transform))
            case .effect(let effect):
                add(effect.content.bounds.applying(effect.placement))
            case .pattern(let pattern):
                if !pattern.shape.path.isEmpty { add(pattern.shape.bounds.applying(pattern.state.transform)) }
            case .child(let list, let placement, _, _):
                add(list.bounds.applying(placement))
            case .text(let run, _, let state):
                hasText = true
                let stroke = run.stroke
                for i in run.glyphs.indices {
                    try Task.checkCancellation()
                    let key = GlyphKey(font: run.font, glyph: run.glyphs[i].id.value)
                    guard let outline = outlines[key] else { add(clip, glyph: i); continue }
                    if outline.path.isEmpty { continue }
                    let ink = try outline.bounds.applying(run.placement(at: i))
                    add(ink.expanded(for: stroke).applying(state.transform), glyph: i)
                }
            }
        }
        guard enclosing < 0 else { throw MVGError.invalidState }
        textGroups = groups
        // A short PDF text page is usually queried once at full size. Keep
        // its leaves in paint order and avoid building a median-split tree.
        if pageLocal && hasText && leaves.count <= 4096 && parents.count <= 4096 { return }
        if !leaves.isEmpty { _ = try build(leaves.indices) }
    }

    private mutating func build(_ range: Range<Int>) throws -> Int {
        try Task.checkCancellation()
        let bounds = leaves[range].reduce(Rect2D.null) { $0.union($1.bounds) }
        var children: (Int, Int)?
        if range.count > 8 {
            let mid = range.lowerBound + range.count / 2
            try split(range, at: mid, horizontal: bounds.width >= bounds.height)
            let left = try build(range.lowerBound..<mid)
            let right = try build(mid..<range.upperBound)
            children = (left, right)
        }
        nodes.append(.init(bounds: bounds, range: range, children: children))
        return nodes.count - 1
    }

    // Only the median partition matters to the hierarchy. Three-way
    // partitioning handles repeated centers without sorting both halves.
    private mutating func split(_ range: Range<Int>, at mid: Int, horizontal: Bool) throws {
        func center(_ leaf: Leaf) -> Double { horizontal ? leaf.bounds.midX : leaf.bounds.midY }
        var lo = range.lowerBound, hi = range.upperBound
        for _ in 0..<16 {
            try Task.checkCancellation()
            let pivot = center(leaves[lo + (hi - lo) / 2])
            var left = lo, i = lo, right = hi
            while i < right {
                let key = center(leaves[i])
                if key < pivot {
                    leaves.swapAt(left, i)
                    left += 1
                    i += 1
                } else if key > pivot {
                    right -= 1
                    leaves.swapAt(i, right)
                } else { i += 1 }
            }
            if mid < left { hi = left }
            else if mid > right { lo = right }
            else { return }
        }
        // Bound the cost of adversarial ordering.
        leaves[lo..<hi].sort { center($0) < center($1) }
    }

    var storageBytes: Int {
        let tree = nodes.storageBytes + leaves.storageBytes + parents.storageBytes
        return tree + textGroups.storageBytes + ends.capacity * 2 * MemoryLayout<Int>.stride
    }

    var paintedBounds: Rect2D {
        nodes.last?.bounds ?? leaves.reduce(.null) { $0.union($1.bounds) }
    }

    func query(_ rect: Rect2D) throws -> ReplaySelection {
        if nodes.isEmpty && !leaves.isEmpty {
            var visible = [Bool](repeating: false, count: parents.count)
            var glyphs = [Int: [Int]]()
            for leaf in leaves where leaf.bounds.intersects(rect) {
                if let glyph = leaf.glyph { glyphs[leaf.command, default: []].append(glyph) }
                var index = leaf.command
                while index >= 0 && !visible[index] {
                    visible[index] = true
                    if let end = ends[index] { visible[end] = true }
                    index = parents[index]
                }
            }
            return ReplaySelection(commands: visible.indices.filter { visible[$0] },
                                   glyphs: glyphs, testedLeaves: leaves.count)
        }
        // A whole-page map query visits almost every leaf. Emit command
        // order directly instead of hashing and sorting tens of thousands of IDs.
        if parents.count >= 1024, !hasText, ends.isEmpty,
           let root = nodes.last, rect.contains(root.bounds) {
            var visible = [Bool](repeating: false, count: parents.count)
            for (i, leaf) in leaves.enumerated() {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                if leaf.bounds.intersects(rect) { visible[leaf.command] = true }
            }
            return ReplaySelection(commands: visible.indices.filter { visible[$0] },
                                   glyphs: [:], testedLeaves: leaves.count)
        }
        var chosen = Set<Int>()
        var glyphs = [Int: [Int]]()
        var tested = 0
        func include(_ command: Int) {
            guard chosen.insert(command).inserted else { return }
            var parent = parents[command]
            while parent >= 0, chosen.insert(parent).inserted {
                if let end = ends[parent] { chosen.insert(end) }
                parent = parents[parent]
            }
        }
        func visit(_ index: Int) throws {
            try Task.checkCancellation()
            let node = nodes[index]
            guard node.bounds.intersects(rect) else { return }
            if let (left, right) = node.children {
                try visit(left)
                try visit(right)
                return
            }
            tested += node.range.count
            for leaf in leaves[node.range] where leaf.bounds.intersects(rect) {
                if let glyph = leaf.glyph {
                    glyphs[leaf.command, default: []].append(glyph)
                }
                include(leaf.command)
            }
        }
        if !nodes.isEmpty { try visit(nodes.count - 1) }
        for key in Array(glyphs.keys) { glyphs[key]?.sort() }
        return ReplaySelection(commands: chosen.sorted(), glyphs: glyphs, testedLeaves: tested)
    }
}
