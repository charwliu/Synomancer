import Foundation

/// ABI of Kernels/render_bindings.h. These offsets are byte addresses relative
/// to buffer(0); the offsets inside Config refer to words within scene.
struct Arena {
    enum Slot: Int, CaseIterable {
        case config, scene, reduced, reduced2, scan, monoids, pathBounds, drawReduced, drawMonoids
        case info, clipInputs, clipElements, clipBics, clipBounds, drawBounds, bump, indirect
        case headers, paths, lines, bins, tiles, counts, segments, blend, commands
    }

    struct Pass {
        let name: String
        let x, y: Int
        let indirect: Bool
        init(_ name: String, _ x: Int = 1, _ y: Int = 1, indirect: Bool = false) {
            self.name = name
            self.x = x
            self.y = y
            self.indirect = indirect
        }
    }

    private(set) var offsets: [UInt32]
    private(set) var base = 0

    // Keep the upload and zero-padded reduction prefix private. The following
    // 256 bytes hold the batch's completion counters until CPU readback.
    // Serial compute encoders can alias every other producer-written slot.
    static func pack(_ arenas: inout [Arena], limit: Int) -> Int? {
        guard arenas.count > 1 else { return nil }
        let prefix = arenas.reduce(0) { $0 + $1.offset(.reduced2) + 256 }
        let tail = arenas.map { $0.length - $0.offset(.reduced2) }.max()!
        guard prefix + tail <= min(limit, 512 << 20) else { return nil }
        var cursor = 0
        for i in arenas.indices {
            let end = arenas[i].offset(.reduced2)
            arenas[i].base = cursor
            let shift = UInt32(prefix - cursor - end)
            for slot in Slot.reduced2.rawValue..<Slot.allCases.count {
                arenas[i].offsets[slot] += shift
            }
            arenas[i].offsets[Slot.bump.rawValue] = UInt32(end)
            cursor += end + 256
        }
        return prefix + tail
    }
    let config: [UInt32]
    let length: Int
    let passes: [Pass]
    func offset(_ slot: Slot) -> Int { Int(offsets[slot.rawValue]) }

    init(
        _ e: Encoding, width: Int, height: Int, background: RGBA, growth: Int = 1,
        capacityHint: ScratchCapacity = .init(), compactPDF: Bool = false, stages: UInt32 = .max, commandWords: Int = 0,
        antialiasing: CoverageSampling = .area, continuation: Bool = false, x: Int = 0, y: Int = 0,
        gridOffset: SIMD2<Int> = .zero
    ) throws {
        let w = (width + (gridOffset.x & 15) + 15) / 16
        let h = (height + (gridOffset.y & 15) + 15) / 16
        let columns = (w + 15) / 16
        let rows = (h + 15) / 16
        // The binning kernel has 256 threadgroup-local bin slots.
        guard columns * rows <= 256 else { throw VectorError.invalidSize }
        let paths = e.draws.count
        let groups = (paths + 255) / 256
        let clips = e.clips
        let tags = e.tags.count / 1024
        let large = tags > 256
        let reduced = large ? (tags + 255) / 256 * 256 : tags
        let pathData = e.tags.count / 4
        let drawTags = pathData + e.points.count
        let drawData = drawTags + paths
        let transforms = drawData + e.data.count
        let styles = transforms + e.transforms.count
        let colorBase = styles + e.styles.count
        let knotBase = colorBase + e.colors.count * 4
        let scene = (knotBase + e.knots.count) * 4
        // Dense paths can exhaust the command stream while most line
        // and segment slots sit idle. Start at two slots per point beyond
        // 256k points. Doubling still reaches the original allocation.
        let dense = e.points.count > (1 << 19)
        // Match Kernels/bump.h. A tile or command overflow gives no reason
        // to enlarge the line or segment arrays of a complex PDF diagram.
        func scale(_ bit: UInt32) -> Int { stages & bit == 0 ? 1 : growth }
        // PDF retries know the required count for each failed stage. Do not
        // multiply it by the retry factor of a later, unrelated overflow.
        func slots(_ bit: UInt32, _ initial: Int, _ required: Int) -> Int {
            required > 0 ? max(initial, required) : initial * scale(bit)
        }
        func capacity(_ bit: UInt32, _ required: Int) -> Int {
            e.points.count * (dense || (compactPDF && (scale(bit) == 1 || required > 0)) ? 1 : 4)
        }
        let needed = capacityHint.required
        let lines = slots(4, max(4096, capacity(4, needed.lines)), needed.lines)
        let bins = slots(1, max(4096, paths * min(16, columns * rows)), needed.bins)
        let tiles = max(capacityHint.tiles, slots(2, max(4096, w * h * 2, paths * 8), needed.tiles))
        let segments = slots(8, max(4096, capacity(8, needed.segments), w * h), needed.segments)
        // Command and blend spill share the coarse-stage failure flag.
        let coarse = commandWords > 0 ? 1 : scale(16)
        let blendSlots = max(capacityHint.blend, max(4096, clips * 256) * coarse)
        let blend = !e.wide && e.clipDepth <= 4 ? blendSlots / 4 : blendSlots
        let commandSlots = max(4096, paths * 16, w * h * 8)
        let dynamicCommands = max(capacityHint.dynamicCommands, max(commandSlots, dense ? e.points.count : 0) * coarse)
        let commands = max(commandWords, w * h * 64 + dynamicCommands)
        let sizes = [
            29 * 4, scene, reduced * 20, 256 * 20, reduced * 20, tags * 256 * 20, paths * 24, groups * 16,
            paths * 16,
            e.info * 4, clips * 8, clips * 32, (clips / 256) * 8, clips * 16, paths * 16, 32, 12,
            groups * 256 * 8, groups * 256 * 32, lines * 24, (e.info + bins) * 4, tiles * 8, segments * 8,
            segments * 24,
            blend * MemoryLayout<SIMD4<Float>>.stride, commands * 4,
        ]
        precondition(sizes.count == Slot.allCases.count)
        var cursor = 256
        var table = [UInt32]()
        for size in sizes {
            table.append(UInt32(cursor))
            cursor += max(1, (size + 255) / 256) * 256
            guard cursor <= 512 * 1024 * 1024 else { throw VectorError.capacityExceeded }
        }
        offsets = table
        length = cursor
        // With a palette the background lives in slot zero, leaving the
        // packed background word available to distinguish sRGB from linear.
        let color: UInt32 = e.colors.isEmpty ? try background.packed() : (e.wide ? 0 : 1)
        config = [
            w, h, width, height, Int(color), paths, paths, clips, e.info, 0, pathData, drawTags, drawData,
            transforms, styles, lines, bins, tiles, segments, segments, blend, commands, continuation ? 1 : 0, x, y,
            e.colors.isEmpty ? 0 : colorBase, knotBase, gridOffset.x, gridOffset.y,
        ].map(UInt32.init)
        var steps = [Pass("pathtag_reduce", tags)]
        if large {
            steps += [
                Pass("pathtag_reduce2", reduced / 256), Pass("pathtag_scan1", reduced / 256),
                Pass("pathtag_scan", tags),
            ]
        } else {
            steps.append(Pass("pathtag_scan_small", tags))
        }
        steps += [
            Pass("bbox_clear", groups), Pass("flatten", tags * 4), Pass("draw_reduce", groups),
            Pass("draw_leaf", groups),
        ]
        if clips > 256 { steps.append(Pass("clip_reduce", (clips - 1) / 256)) }
        if clips > 0 { steps.append(Pass("clip_leaf", (clips + 255) / 256)) }
        steps += [
            Pass("binning", groups), Pass("tile_alloc", groups), Pass("path_count_setup"),
            Pass("path_count", indirect: true), Pass("backdrop_dyn", groups), Pass("coarse", columns, rows),
            Pass("path_tiling_setup"), Pass("path_tiling", indirect: true), Pass(antialiasing.kernel, w, h),
        ]
        passes = steps
    }

    func upload(_ e: Encoding, to buffer: UnsafeMutableRawPointer) {
        var cursor = 0
        func write<T>(_ words: [T]) {
            words.withUnsafeBytes { bytes in
                guard let source = bytes.baseAddress else { return }
                buffer.advanced(by: cursor).copyMemory(from: source, byteCount: bytes.count)
                cursor += bytes.count
            }
        }
        write(offsets)
        cursor = offset(.config)
        write(config)
        cursor = offset(.scene)
        write(e.tags)
        write(e.points)
        write(e.draws)
        write(e.data)
        write(e.transforms)
        write(e.styles)
        write(e.colors)
        write(e.knots)
        precondition(cursor <= offset(.reduced))
        // All other scratch slots are written by their producer kernels.
        memset(buffer.advanced(by: offset(.bump)), 0, 32)
        if e.tags.count > 256 * 1024 {
            memset(buffer.advanced(by: offset(.reduced)), 0, min(offset(.bump), offset(.reduced2)) - offset(.reduced))
        }
    }
}
