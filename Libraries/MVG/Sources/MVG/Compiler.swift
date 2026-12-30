import struct GraphicsCore.FontID
import struct GraphicsCore.Rect2D
import Foundation

struct GlyphKey: Hashable {
    let font: FontID
    let glyph: UInt32
}

func resolveOutlines(_ commands: [Command]) throws -> [GlyphKey: RecordedPath] {
    var outlines = [GlyphKey: RecordedPath]()
    var seen = Set<GlyphKey>()
    for case .text(let run, _, _) in commands {
        for positioned in run.glyphs {
            let glyph = positioned.id.value
            try Task.checkCancellation()
            let key = GlyphKey(font: run.font, glyph: glyph)
            if seen.insert(key).inserted,
               let outline = try run.lease.outline(positioned.id, in: run.font) {
                outlines[key] = try RecordedPath(outline)
            }
        }
    }
    return outlines
}

/// Compiled sublists retain their own resource domains. Repeated placements
/// share the same plan without flattening a potentially exponential tree.
final class PagePlan: Sendable {
    fileprivate let lease: CPULease
    let id: UUID
    let commandCount: Int
    let chartWeight: Int
    let spatial: SpatialIndex
    let bounds: Rect2D
    let recording: Recording
    let children: [UUID: PagePlan]
    let outlines: [GlyphKey: RecordedPath]

    init(pool: ResourcePool, list: DisplayList, recording: Recording, children: [UUID: PagePlan],
         outlines: [GlyphKey: RecordedPath], pageLocal: Bool) throws {
        id = list.id
        commandCount = list.commandCount
        // Only partition self-contained vector pages. Duplicating image, text
        // or effect surfaces for every strip can cost more than the geometry.
        var weight = 0
        if pageLocal {
            scan: for command in recording.commands {
                switch command {
                case .shape(let path, .solid, _, _, _): weight += max(8, path.path.count)
                case .clip, .end: continue
                default: weight = 0; break scan
                }
            }
        }
        chartWeight = weight
        spatial = try SpatialIndex(bounds: list.bounds, commands: recording.commands, outlines: outlines,
                                   pageLocal: pageLocal)
        var bytes = MemoryLayout<SpatialIndex>.stride + spatial.storageBytes
        bytes += children.capacity * MemoryLayout<(UUID, PagePlan)>.stride
        bytes += outlines.capacity * MemoryLayout<(GlyphKey, RecordedPath)>.stride
        for path in outlines.values { bytes += path.path.storageBytes }
        lease = try pool.retainCPU(bytes)
        self.bounds = list.bounds
        self.recording = recording
        self.children = children
        self.outlines = outlines
    }
}

struct Compiler {
    let pool: ResourcePool
    init(pool: ResourcePool) { self.pool = pool }
    mutating func trim() {
        cache.removeAll()
        recent.removeAll()
    }

    private var cache: [UUID: PagePlan] = [:]
    private var recent: [UUID] = []
    private(set) var compilationCount = 0

    mutating func compile(_ list: DisplayList, pageLocal: Bool = false) throws -> CompiledScene {
        var local = [UUID: PagePlan]()
        var visiting = Set<UUID>()
        // Publish the new subplans and LRU order together only after the root succeeds.
        var pending = self
        let plan = try pending.build(list, local: &local, visiting: &visiting, pageLocal: pageLocal)
        try Task.checkCancellation()
        let built = pending.compilationCount - compilationCount
        MVGFrameTrace.current?.reuse(compiled: built, plans: local.count - built)
        self = pending
        return CompiledScene(listID: list.id, bounds: list.bounds, storage: plan)
    }

    private mutating func build(_ list: DisplayList, local: inout [UUID: PagePlan],
                                visiting: inout Set<UUID>, pageLocal: Bool = false) throws -> PagePlan {
        try Task.checkCancellation()
        if let plan = local[list.id] { return plan }
        if let plan = cache[list.id] {
            recent.removeAll { $0 == list.id }
            recent.append(list.id)
            local[list.id] = plan
            return plan
        }
        guard let recording = list.storage as? Recording, visiting.insert(list.id).inserted
        else { throw MVGError.invalidResource }
        defer { visiting.remove(list.id) }
        // Reject impossible index budgets before walking glyphs or expanding outlines.
        guard recording.commands.count <= pool.budget.cpuBytes / (2 * MemoryLayout<Int>.stride),
              pool.budget.cpuBytes >= MemoryLayout<SpatialIndex>.stride else { throw MVGError.capacityExceeded }
        var children = [UUID: PagePlan]()
        let outlines = try resolveOutlines(recording.commands)
        for command in recording.commands {
            let lists: [DisplayList]
            switch command {
            case .child(let child, _, _, _): lists = [child]
            case .effect(let effect): lists = effect.lists
            case .pattern(let pattern): lists = [pattern.tile]
            default: continue
            }
            for child in lists {
                children[child.id] = try build(child, local: &local, visiting: &visiting)
            }
        }
        try Task.checkCancellation()
        let plan = try PagePlan(pool: pool, list: list, recording: recording, children: children, outlines: outlines,
                                pageLocal: pageLocal)
        local[list.id] = plan
        compilationCount += 1
        if recent.count >= 16 { cache.removeValue(forKey: recent.removeFirst()) }
        cache[list.id] = plan
        recent.append(list.id)
        return plan
    }
}

extension CompiledScene {
    // The pool charges the spatial index and outlines. Include the retained
    // recording as well when deciding whether to keep a window across pages.
    // Leave nested lists and complex paints on the single-window path.
    package var pdfWindowBytes: Int? {
        guard let plan = storage as? PagePlan, plan.children.isEmpty else { return nil }
        let recording = plan.recording
        var bytes = plan.lease.bytes + recording.commands.storageBytes
        bytes += recording.sourceRanges?.storageBytes ?? 0
        for image in recording.images.values {
            bytes += image.bytesPerRow * image.height
        }
        for command in recording.commands {
            switch command {
            case .shape(let path, .solid, _, let stroke, _):
                bytes += path.path.storageBytes + (stroke?.dash.storageBytes ?? 0)
            case .text(let run, .solid, _):
                bytes += run.glyphs.storageBytes + (run.stroke?.dash.storageBytes ?? 0)
            case .clip(let path, _, _, _, _):
                bytes += path.path.storageBytes
            case .end, .image: break
            default: return nil
            }
        }
        return bytes
    }
}
