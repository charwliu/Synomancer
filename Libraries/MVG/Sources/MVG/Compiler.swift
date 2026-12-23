import struct GraphicsCore.FontID
import struct GraphicsCore.ResourceSnapshot
import struct GraphicsCore.Rect2D
import CoreGraphics
import Foundation

struct GlyphKey: Hashable {
    let font: FontID
    let glyph: UInt32
}

func resolveOutlines(_ commands: [Command], resources: ResourceSnapshot) throws -> [GlyphKey: RecordedPath] {
    var outlines = [GlyphKey: RecordedPath]()
    var seen = Set<GlyphKey>()
    for case .text(let run, _, _) in commands {
        for glyph in run.glyphs {
            try Task.checkCancellation()
            let key = GlyphKey(font: run.font, glyph: glyph)
            if seen.insert(key).inserted,
               let outline = try resources.outline(font: key.font, glyph: glyph) {
                outlines[key] = try RecordedPath(outline)
            }
        }
    }
    return outlines
}

/// Compiled sublists retain their own resource domains. Repeated placements
/// share the same plan without flattening a potentially exponential tree.
final class PagePlan: Sendable {
    let id: UUID
    let spatial: SpatialIndex
    let bounds: Rect2D
    let recording: Recording
    let children: [UUID: PagePlan]
    let outlines: [GlyphKey: RecordedPath]

    init(list: DisplayList, recording: Recording, children: [UUID: PagePlan],
         outlines: [GlyphKey: RecordedPath]) throws {
        id = list.id
        spatial = try SpatialIndex(bounds: list.bounds, commands: recording.commands, outlines: outlines)
        self.bounds = list.bounds
        self.recording = recording
        self.children = children
        self.outlines = outlines
    }
}

struct Compiler {
    private var cache: [UUID: PagePlan] = [:]
    private var recent: [UUID] = []
    private(set) var compilationCount = 0

    mutating func compile(_ list: DisplayList) throws -> CompiledScene {
        var local = [UUID: PagePlan]()
        var visiting = Set<UUID>()
        // Publish the new subplans and LRU order together only after the root succeeds.
        var pending = self
        let plan = try pending.build(list, local: &local, visiting: &visiting)
        try Task.checkCancellation()
        self = pending
        return CompiledScene(listID: list.id, bounds: list.bounds, storage: plan)
    }

    private mutating func build(_ list: DisplayList, local: inout [UUID: PagePlan],
                                visiting: inout Set<UUID>) throws -> PagePlan {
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
        var children = [UUID: PagePlan]()
        let outlines = try resolveOutlines(recording.commands, resources: recording.resources)
        for command in recording.commands {
            let lists: [DisplayList]
            switch command {
            case .child(let child, _, _, _): lists = [child]
            case .effect(let effect): lists = effect.lists
            default: continue
            }
            for child in lists {
                children[child.id] = try build(child, local: &local, visiting: &visiting)
            }
        }
        try Task.checkCancellation()
        let plan = try PagePlan(list: list, recording: recording, children: children, outlines: outlines)
        local[list.id] = plan
        compilationCount += 1
        if recent.count >= 16 { cache.removeValue(forKey: recent.removeFirst()) }
        cache[list.id] = plan
        recent.append(list.id)
        return plan
    }
}
