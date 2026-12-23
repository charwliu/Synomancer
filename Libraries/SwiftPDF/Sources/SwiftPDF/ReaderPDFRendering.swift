import PDFKit
import QuartzCore
import os
import Metal

/// One allocation for Quartz, the immutable image and Metal. The provider
/// keeps storage alive even after the cache has released its own reference.
final class ReaderPDFSurface: @unchecked Sendable {
    static let metalEnabled = device != nil

    static let device = MTLCreateSystemDefaultDevice()
    static func charge(_ length: Int) -> Int {
        guard metalEnabled else { return length }
        let page = Int(getpagesize())
        return (length + page - 1) / page * page
    }

    // Count each shared allocation once, for as long as its image provider
    // lives, including images retained beyond scheduler eviction.
    struct Usage: Sendable {
        var live = 0
        var peak = 0
        var sampledDevicePeak = 0
    }
    private static let bytes = OSAllocatedUnfairLock(initialState: Usage())
    static var usage: Usage { bytes.withLock { $0 } }

    static func sampleDevice(_ size: Int) {
        bytes.withLock { $0.sampledDevicePeak = max($0.sampledDevicePeak, size) }
    }

    private final class Storage {
        let buffer: MTLBuffer
        init(_ buffer: MTLBuffer) {
            self.buffer = buffer
            let size = buffer.allocatedSize
            let deviceBytes = buffer.device.currentAllocatedSize
            bytes.withLock {
                $0.live += size
                $0.peak = max($0.peak, $0.live)
                $0.sampledDevicePeak = max($0.sampledDevicePeak, deviceBytes)
            }
        }
        deinit {
            let size = buffer.allocatedSize
            bytes.withLock { $0.live -= size }
        }
    }

    let image: CGImage
    let buffer: MTLBuffer
    private init(_ image: CGImage, _ buffer: MTLBuffer) {
        self.image = image
        self.buffer = buffer
    }

    static func draw(width: Int, height: Int, stride: Int, alpha: CGImageAlphaInfo,
                     space: CGColorSpace, paint: (CGContext) -> Void) -> ReaderPDFSurface? {
        let length = stride * height
        guard let buffer = device?.makeBuffer(length: length, options: .storageModeShared),
              buffer.allocatedSize <= charge(length) else { return nil }
        let allocation = Storage(buffer)
        if alpha == .premultipliedLast { memset(buffer.contents(), 0, length) }
        guard let context = CGContext(data: buffer.contents(), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: stride, space: space,
                                      bitmapInfo: alpha.rawValue) else { return nil }
        paint(context)
        context.flush()
        let storage = Unmanaged.passRetained(allocation)
        guard let provider = CGDataProvider(dataInfo: storage.toOpaque(), data: buffer.contents(), size: length,
                                             releaseData: { info, _, _ in
            if let info { Unmanaged<Storage>.fromOpaque(info).release() }
        }) else { storage.release(); return nil }
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: space, bitmapInfo: .init(rawValue: alpha.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return ReaderPDFSurface(image, buffer)
    }
}


let readerPDFRenderLog = OSLog(subsystem: "Synomancer", category: "PDFRendering")

/// Device and process totals overlap PDF allocations. Drawable pool capacity
/// is a BGRA payload estimate, never an additional budget charge.
@MainActor
struct ReaderPDFMemory {
    static private(set) var canvases = 0
    static private(set) var parked = 0
    static private(set) var poolCapacity = 0
    private static var lastReport = -Double.infinity
    static private(set) var peakPoolCapacity = 0
    static private(set) var inFlight = 0
    static private(set) var peakInFlight = 0
    private static var references: [ObjectIdentifier: Int] = [:]
    let usage: ReaderPDFSurface.Usage
    var buffers: Int { usage.live }

    // GPU inputs are a subset of live storage. Shared paper can occur in
    // multiple commands and is charged only once until the last completion.
    static func track(_ inputs: [ReaderPDFSurface]) -> @MainActor () -> Void {
        for input in inputs {
            let id = ObjectIdentifier(input)
            if references[id] == nil { inFlight += input.buffer.allocatedSize }
            references[id, default: 0] += 1
        }
        peakInFlight = max(peakInFlight, inFlight)
        return {
            for input in inputs {
                let id = ObjectIdentifier(input)
                if references[id] == 1 {
                    references[id] = nil
                    inFlight -= input.buffer.allocatedSize
                } else {
                    references[id, default: 0] -= 1
                }
            }
        }
    }

    let device = ReaderPDFSurface.device?.currentAllocatedSize ?? 0
    let footprint: UInt64?

    init() {
        ReaderPDFSurface.sampleDevice(device)
        usage = ReaderPDFSurface.usage
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        footprint = status == KERN_SUCCESS ? info.phys_footprint : nil
    }

    static func update(canvasDelta: Int = 0, parkedDelta: Int = 0, capacityDelta: Int = 0) {
        canvases += canvasDelta
        parked += parkedDelta
        poolCapacity += capacityDelta
        peakPoolCapacity = max(peakPoolCapacity, poolCapacity)
        guard readerPDFRenderLog.signpostsEnabled else { return }
        let now = CACurrentMediaTime()
        guard canvases == 0 || now - lastReport >= 0.5 else { return }
        lastReport = now
        let sample = Self()
        os_signpost(.event, log: readerPDFRenderLog, name: "PDFMemory",
                    "canvases=%ld parked=%ld poolCapacity=%ld buffers=%ld device=%ld footprint=%llu",
                    canvases, parked, poolCapacity, sample.buffers, sample.device, sample.footprint ?? 0)
        os_signpost(.event, log: readerPDFRenderLog, name: "PDFMemoryPeaks",
                    "buffers=%ld inFlight=%ld leased=%ld poolCapacity=%ld sampledDevice=%ld",
                    sample.usage.peak, peakInFlight, inFlight, peakPoolCapacity, sample.usage.sampledDevicePeak)
    }
}

/// One navigation record per input. Only terminal events enter the
/// denominator. Continuous visibility changes have their own counter.
struct ReaderPDFRenderMetrics {
    enum Outcome { case buffered, native, failed, cancelled }
    private var sequence: UInt64 = 0
    private var pending: (id: UInt64, mandatory: Bool, ready: Bool)?
    private(set) var total = 0
    private(set) var mandatory = 0
    private(set) var resident = 0
    private(set) var hits = 0
    private(set) var failures = 0
    private(set) var cancelled = 0
    private(set) var entries = 0
    var eligible: Int { total - mandatory }
    var readyRate: Double? { eligible > 0 ? Double(resident) / Double(eligible) : nil }
    var hitRate: Double? { eligible > 0 ? Double(hits) / Double(eligible) : nil }
    var overallRate: Double? { total > 0 ? Double(hits) / Double(total) : nil }
    var current: UInt64? { pending?.id }

    mutating func enterSpread() { entries += 1 }

    @discardableResult
    mutating func begin(mandatory: Bool, ready: Bool) -> UInt64 {
        if pending != nil { cancelled += 1 }
        sequence &+= 1
        pending = (sequence, mandatory, ready && !mandatory)
        return sequence
    }

    mutating func finish(_ id: UInt64?, _ outcome: Outcome) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        if outcome == .cancelled { cancelled += 1; return }
        total += 1
        if outcome == .failed { failures += 1 }
        if request.mandatory || outcome == .native { mandatory += 1; return }
        if request.ready { resident += 1 }
        if outcome == .buffered && request.ready { hits += 1 }
    }
}

/// Integer backing pixels, measured from the top left of the rotated page.
/// The sample can extend past the displayed region, never past the paper.
struct ReaderPDFRaster: Hashable, Sendable {
    let session: UUID
    let index: Int
    let box: Int
    let bounds: CGRect
    let rotation: Int
    let size: CGSize
    let region: CGRect
    let sample: CGRect
    let tileSize: Int
    let bleed: Int
    let rasterVersion = 1
    static func rowBytes(_ width: CGFloat) -> Int { (Int(width) * 4 + 63) & ~63 }
    var stride: Int { Self.rowBytes(sample.width) }
    var bytes: Int { ReaderPDFSurface.charge(stride * Int(sample.height)) }

    /// Predict only the newly exposed edge. A jump or resolution change
    /// without an overlapping tile is not evidence of a pan.
    static func leadingEdge(from previous: [Self], to current: [Self], depth: Int = 1) -> [Self] {
        let distance = min(3, max(1, depth))
        let old = Set(previous)
        var result = [Self]()
        let groups = Dictionary(grouping: current.filter { $0.tileSize > 0 }, by: \.index)
        for index in groups.keys.sorted() {
            guard let group = groups[index], let base = group.first(where: old.contains) else { continue }
            let before = previous.lazy.filter { $0.index == index }.reduce(CGRect.null) { $0.union($1.region) }
            let now = group.reduce(CGRect.null) { $0.union($1.region) }
            let x = now.maxX > before.maxX ? 1 : (now.minX < before.minX ? -1 : 0)
            let y = now.maxY > before.maxY ? 1 : (now.minY < before.minY ? -1 : 0)
            guard x != 0 || y != 0 else { continue }
            let expanded = now.union(now.offsetBy(dx: CGFloat(x * base.tileSize * distance), dy: CGFloat(y * base.tileSize * distance)))
            for (region, sample) in tiles(size: base.size, visible: expanded, edge: base.tileSize, bleed: base.bleed)
                where now.intersection(region).isEmpty {
                result.append(Self(session: base.session, index: index, box: base.box, bounds: base.bounds,
                                   rotation: base.rotation, size: base.size, region: region, sample: sample,
                                   tileSize: base.tileSize, bleed: base.bleed))
            }
        }
        return result
    }

    static func tiles(size: CGSize, visible: CGRect, edge: Int = 512, bleed: Int = 2) -> [(CGRect, CGRect)] {
        let paper = CGRect(origin: .zero, size: size)
        let clip = paper.intersection(visible)
        guard edge > 0, bleed >= 0, !clip.isEmpty, size.width < 1e7, size.height < 1e7 else { return [] }
        let rows = Int(clip.minY) / edge..<(Int(ceil(clip.maxY)) + edge - 1) / edge
        let columns = Int(clip.minX) / edge..<(Int(ceil(clip.maxX)) + edge - 1) / edge
        guard rows.count * columns.count <= 512 else { return [] }
        let margin = -CGFloat(bleed)
        return rows.flatMap { row in
            columns.map { column in
                let region = paper.intersection(CGRect(x: column * edge, y: row * edge, width: edge, height: edge))
                return (region, paper.intersection(region.insetBy(dx: margin, dy: margin)))
            }
        }
    }
}

/// Measure tile-boundary crossings rather than scroll notification frequency.
/// A reversal, a jump or a new pixel grid starts a fresh prediction history.
struct ReaderPDFPanHistory {
    private var direction = CGPoint.zero
    private var lastTime: CFTimeInterval?
    private var samples: [Double] = []

    mutating func depth(from old: [ReaderPDFRaster], to new: [ReaderPDFRaster],
                        at time: CFTimeInterval, missLatency: Double?) -> Int {
        let previous = Set(old)
        guard let base = new.first(where: { $0.tileSize > 0 && previous.contains($0) }) else {
            self = Self()
            lastTime = time
            return 1
        }
        func extent(_ keys: [ReaderPDFRaster]) -> CGRect {
            keys.lazy.filter { $0.index == base.index }.reduce(CGRect.null) { $0.union($1.region) }
        }
        let a = extent(old), b = extent(new)
        func step(_ first: CGFloat, _ last: CGFloat) -> CGFloat {
            last > 0 ? last : min(first, 0)
        }
        let delta = CGPoint(x: step(b.minX - a.minX, b.maxX - a.maxX),
                            y: step(b.minY - a.minY, b.maxY - a.maxY))
        guard delta != .zero else { return 1 }
        defer { lastTime = time; direction = delta }
        if direction.x * delta.x < 0 || direction.y * delta.y < 0 { samples.removeAll() }
        if let latency = missLatency, latency.isFinite, latency >= 0 {
            samples.append(latency)
            if samples.count > 32 { samples.removeFirst() }
        }
        guard samples.count >= 5, let lastTime, time > lastTime else { return 1 }
        let p95 = samples.sorted()[Int(ceil(Double(samples.count) * 0.95)) - 1]
        let speed = max(abs(delta.x), abs(delta.y)) / CGFloat(base.tileSize) / (time - lastTime)
        return Int(min(3, max(1, ceil(speed * p95))))
    }
}

/// The original document remains confined to PDFKit. Each slot serializes its
/// own drawing handle, including while a cancelled Quartz draw drains.
private actor ReaderPDFRenderWorker {
    private var session: UUID?
    private var document: CGPDFDocument?
    private var scopedURL: URL?

    func close(_ id: UUID) {
        guard id == session else { return }
        document = nil
        session = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    func draw(_ spec: ReaderPDFRaster, url: URL) -> ReaderPDFSurface? {
        autoreleasepool { rasterize(spec, url: url) }
    }

    private func rasterize(_ spec: ReaderPDFRaster, url: URL) -> ReaderPDFSurface? {
        if session != spec.session {
            if let session { close(session) }
            session = spec.session
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            document = CGPDFDocument(url as CFURL)
        }
        guard let document, document.isUnlocked else { return nil }
        guard !Task.isCancelled, let page = document.page(at: spec.index + 1),
              let box = CGPDFBox(rawValue: Int32(spec.box)) else { return nil }
        let region = spec.sample
        let rotation = Int32(spec.rotation) - page.rotationAngle
        // Normalize the rotated box explicitly. Quartz can center an
        // unscaled page inside a larger destination rectangle.
        let bounds = page.getBoxRect(box).intersection(page.getBoxRect(.mediaBox))
        guard !bounds.isEmpty else { return nil }
        let transform = page.getDrawingTransform(box, rect: bounds, rotate: rotation, preserveAspectRatio: true)
        let mapped = bounds.applying(transform).standardized
        guard !mapped.isEmpty else { return nil }
        guard !Task.isCancelled else { return nil }
        return ReaderPDFSurface.draw(width: Int(region.width), height: Int(region.height), stride: spec.stride,
                                     alpha: .noneSkipLast, space: CGColorSpace(name: CGColorSpace.sRGB)!) { context in
            context.saveGState()
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(origin: .zero, size: region.size))
            context.restoreGState()
            context.translateBy(x: -region.minX, y: region.maxY - spec.size.height)
            context.scaleBy(x: spec.size.width / mapped.width, y: spec.size.height / mapped.height)
            context.translateBy(x: -mapped.minX, y: -mapped.minY)
            context.concatenate(transform)
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "Raster", signpostID: signpost,
                        "bytes=%d", spec.bytes)
            context.drawPDFPage(page)
            os_signpost(.end, log: readerPDFRenderLog, name: "Raster", signpostID: signpost)
        }
    }
}

/// A transparent overlay is independent of the paper. Only simple markup with
/// fully described geometry and color may survive the current presentation.
struct ReaderPDFOverlayKey: Hashable, Sendable {
    struct Stroke: Hashable, Sendable {
        let style: Int
        let dash: [Double]
    }
    struct Line: Hashable, Sendable {
        let start: CGPoint
        let end: CGPoint
        let startStyle: Int
        let endStyle: Int
    }
    struct Mark: Hashable, Sendable {
        let type: String
        let bounds: CGRect
        let points: [CGPoint]
        let color: [CGFloat]
        let width: CGFloat
        let stroke: Stroke?
    }
    let paper: ReaderPDFRaster
    let crop: CGRect
    let marks: [Mark]
    // Valid only while a live layer pins this appearance. Unlike stable
    // markup, these entries are evicted as soon as the last lease ends.
    struct Appearance: Hashable, Sendable {
        let identity: ObjectIdentifier
        let kind: String?
        let modified: Date?
        let bounds: CGRect
        let contents: String?
        let color: [CGFloat]
        let fill: [CGFloat]
        let lineWidth: CGFloat
        let stroke: Stroke?
        let line: Line?
        let paths: [[CGFloat]]
        let font: String?
        let fontSize: CGFloat
        let alignment: Int?
        let icon: Int?
        let ink: [CGFloat]
        let points: [CGPoint]
        let stream: Bool
        let simple: Bool
    }
    let transient: [Appearance]?
    var owner: UUID? = nil

    // Only a few revisions can coexist for one tile. Hash its location and
    // counts in constant time. Synthesized equality still checks every mark,
    // including full paths, when a revision actually changes.
    func hash(into hasher: inout Hasher) {
        hasher.combine(paper)
        // CGRect.Hashable is unavailable on macOS 14 and iOS 17.
        hasher.combine(crop.minX)
        hasher.combine(crop.minY)
        hasher.combine(crop.maxX)
        hasher.combine(crop.maxY)
        hasher.combine(marks.count)
        hasher.combine(transient?.count)
        hasher.combine(owner)
    }

    var stride: Int { (Int(crop.width) * 4 + 63) & ~63 }
    var bytes: Int { ReaderPDFSurface.charge(stride * Int(crop.height)) }
}

extension ReaderPDFOverlayKey {
    func bitmap(_ draw: (CGContext) -> Void) -> ReaderPDFSurface? {
        ReaderPDFSurface.draw(width: Int(crop.width), height: Int(crop.height), stride: stride,
                              alpha: .premultipliedLast, space: CGColorSpaceCreateDeviceRGB()) { context in
            context.translateBy(x: -crop.minX, y: crop.maxY - paper.size.height)
            let size = paper.bounds.size
            let rotated = !paper.rotation.isMultiple(of: 180)
            context.scaleBy(x: paper.size.width / (rotated ? size.height : size.width),
                            y: paper.size.height / (rotated ? size.width : size.height))
            draw(context)
        }
    }
}

private extension ReaderPDFRenderWorker {
    func drawMarkup(_ key: ReaderPDFOverlayKey, recording: Data) -> ReaderPDFSurface? {
        autoreleasepool {
            guard let provider = CGDataProvider(data: recording as CFData),
                  let document = CGPDFDocument(provider), let page = document.page(at: 1) else { return nil }
            let signpost = OSSignpostID(log: readerPDFRenderLog)
            os_signpost(.begin, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost)
            defer { os_signpost(.end, log: readerPDFRenderLog, name: "MarkupRaster", signpostID: signpost) }
            return key.bitmap { $0.drawPDFPage(page) }
        }
    }
}

struct ReaderPDFRenderIdentity: Hashable {
    let url: URL
    let generation: String
    let revision: String?
    let fingerprint: String
}

/// Separate from page-step hit rates. One trace spans all restore retries
/// or one gesture, including cancellation, without storing a path or page text.
@MainActor
public final class ReaderPDFNavigationTrace {
    public enum Kind: Int { case opening, jump, drag }
    public enum Outcome: Int { case confirmed, failed, cancelled, released }
    private let id = OSSignpostID(log: readerPDFRenderLog)
    public private(set) var outcome: Outcome?

    public init(_ kind: Kind) {
        os_signpost(.begin, log: readerPDFRenderLog, name: "Navigation", signpostID: id, "kind=%d", kind.rawValue)
    }

    public func finish(_ result: Outcome) {
        guard outcome == nil else { return }
        outcome = result
        os_signpost(.end, log: readerPDFRenderLog, name: "Navigation", signpostID: id, "result=%d", result.rawValue)
    }

    isolated deinit { finish(.cancelled) }
}

/// One synchronous admission domain for all PDF views. Only metadata and
/// publication run on the main actor. Quartz draws run on isolated workers.
@MainActor
public final class ReaderPDFRenderScheduler {
    #if os(macOS)
    public static let shared = ReaderPDFRenderScheduler(limit: 192 << 20, concurrency: 3)
    #else
    public static let shared = ReaderPDFRenderScheduler(limit: 96 << 20, concurrency: 2)
    #endif

    private final class Entry {
        let url: URL
        let order: UInt64
        var pins = Set<UUID>()
        var demand = Set<UUID>()
        var predictor: UUID?
        var surface: ReaderPDFSurface?
        var image: CGImage? { surface?.image }
        var worker: Task<Void, Never>?
        var lastAccess: UInt64
        init(url: URL, order: UInt64) {
            self.url = url
            self.order = order
            lastAccess = order
        }
    }

    private final class Overlay {
        var predictor: UUID?
        var recording: Data?
        var drawing = false
        var surface: ReaderPDFSurface?
        var image: CGImage? { surface?.image }
        var pins = Set<UUID>()
    }

    private struct Ticket {
        let keys: [ReaderPDFRaster]
        let owner: UUID
        let extra: Int
        let overlays: Set<ReaderPDFOverlayKey>
        let speculative: Bool
        // Object-local ink lives only through demand or a retractable prediction.
        var keepPrediction: Bool { speculative && overlays.contains { $0.transient != nil } }
        let deadline: CFTimeInterval
        var ready: (@MainActor (Bool) -> Void)?
        var timeout: Task<Void, Never>?
        var awaitingRemoval = false
    }

    let limit: Int
    private var entries: [ReaderPDFRaster: Entry] = [:]
    // Keep admission and ranking costs proportional to unfinished work.
    private var missing = Set<ReaderPDFRaster>()
    private var overlays: [ReaderPDFOverlayKey: Overlay] = [:]
    // Include both queued and in-flight work until a surface is installed.
    private var missingOverlays = Set<ReaderPDFOverlayKey>()
    private var overlaysByPaper: [ReaderPDFRaster: Set<ReaderPDFOverlayKey>] = [:]
    private(set) var overlayDraws = 0
    private(set) var backgroundOverlayDraws = 0
    private var tickets: [UUID: Ticket] = [:]
    private var free: [ReaderPDFRenderWorker]
    private var affinity: [ObjectIdentifier: UUID] = [:]
    private let workers: [ReaderPDFRenderWorker]
    private var tick: UInt64 = 0
    private var lastService: [UUID: UInt64] = [:]
    private var weights: [UUID: @MainActor () -> Int] = [:]
    private var pressureHandlers: [UUID: @MainActor () -> Void] = [:]
    private var ranking: UUID?
    private var rankedTickets = Set<UUID>()

    func trackViewport(_ owner: UUID, onPressure: (@MainActor () -> Void)? = nil,
                       weight: @escaping @MainActor () -> Int) {
        pressureHandlers[owner] = onPressure
        weights[owner] = weight
    }

    // Charge a shared allocation only once. Visible work can always borrow
    // unused space. The active window may borrow for one adjacent spread.
    private func allowsPrediction(_ cost: Int, owner: UUID, adjacent: Bool) -> Bool {
        guard let weight = weights[owner]?() else { return true }
        guard weight > 0 else { return false }
        let current = weights.values.map { $0() }
        let total = current.reduce(0, +)
        guard total > weight else { return true }
        var pool = limit - used
        var consumed = 0
        for (key, entry) in entries where entry.demand.isEmpty {
            if let predictor = entry.predictor {
                pool += key.bytes
                if predictor == owner { consumed += key.bytes }
            } else if entry.pins.isEmpty && entry.worker == nil {
                pool += key.bytes
            }
        }
        for (key, overlay) in overlays {
            let bytes = key.bytes + (overlay.recording?.count ?? 0)
            if let predictor = overlay.predictor {
                pool += bytes
                if predictor == owner { consumed += bytes }
            } else if overlay.pins.isEmpty && !overlay.drawing {
                pool += bytes
            }
        }
        let share = pool * weight / total
        if cost == 0 || consumed + cost <= share { return true }
        // An indivisible high-zoom spread can exceed its share even with
        // enough reclaimable space. Never borrow for a second prediction,
        // an inactive window, or while another viewport needs visible work.
        let borrow = adjacent && weight == current.max() && consumed == 0 && cost <= pool
        os_signpost(.event, log: readerPDFRenderLog, name: "PredictionQuota",
                    "cost=%d share=%d consumed=%d borrow=%d", cost, share, consumed, borrow ? 1 : 0)
        return borrow
    }

    // Weighted virtual time, shared by paper and overlay work. Bound the
    // credit of returning windows to one round. Only waiting owners advance.
    private var serviceFloor: UInt64 = 0
    private func recordService(_ ticket: Ticket) {
        guard !ticket.speculative else { return }
        let owner = ticket.owner
        let weight = weights[owner]?() ?? 1
        let start = max(lastService[owner] ?? 0, serviceFloor)
        lastService[owner] = start &+ (weight > 1 ? 1 : 2)
        serviceFloor = start
    }

    private struct Subscription: Sendable {
        let id: UUID
        let keys: [ReaderPDFRaster]
        let served: UInt64
        let deadline: CFTimeInterval
    }

    // Only immutable values leave the ledger. Recheck the winning ticket
    // against current demand after returning to the main actor.
    private actor QueueSelector {
        func choose(_ requests: [Subscription], available: [ReaderPDFRaster: UInt64],
                    missing: Set<ReaderPDFRaster>) -> UUID? {
            var best: (UInt64, CFTimeInterval, Int, UInt64)?
            var selected: UUID?
            for request in requests {
                guard let key = request.keys.first(where: { available[$0] != nil }),
                      let order = available[key] else { continue }
                let remaining = request.keys.lazy.filter { missing.contains($0) }.prefix(2).count
                let rank = (request.served, request.deadline, remaining == 1 ? 0 : 1, order)
                if let best, best <= rank { continue }
                best = rank
                selected = request.id
            }
            return selected
        }
    }
    private let selector = QueueSelector()
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private var foregroundPending: Bool {
        missing.contains { entries[$0]?.demand.isEmpty == false }
            || missingOverlays.contains { key in
                overlays[key]?.pins.contains { tickets[$0]?.speculative == false } == true
            }
    }

    // Thumbnails, OCR and indexing only yield between work units. Never hold
    // a drawing worker or an admission ticket while waiting for the viewport.
    public func waitForForeground() async throws {
        while foregroundPending {
            try Task.checkCancellation()
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { idleWaiters[id] = $0 }
            } onCancel: {
                Task { @MainActor in self.idleWaiters.removeValue(forKey: id)?.resume() }
            }
        }
        try Task.checkCancellation()
    }

    private func notifyIdle() {
        guard !idleWaiters.isEmpty, !foregroundPending else { return }
        let pending = idleWaiters
        idleWaiters.removeAll()
        for waiter in pending.values { waiter.resume() }
    }

    // Unverified documents can share only the same live PDFKit object.
    private final class Session {
        weak var document: PDFDocument?
        var owners = Set<UUID>()
        var workingSets: [UUID: Set<ReaderPDFRaster>] = [:]
        let identity: ReaderPDFRenderIdentity?
        init(_ document: PDFDocument, identity: ReaderPDFRenderIdentity?) {
            self.document = document
            self.identity = identity
        }
    }
    private var active: [UUID: Session] = [:]
    private(set) var used = 0
    private(set) var draws = 0
    private(set) var peak = 0
    private var pressure: DispatchSourceMemoryPressure?
    private(set) var constrained = false

    init(limit: Int, concurrency: Int) {
        self.limit = limit
        workers = (0..<max(1, concurrency)).map { _ in ReaderPDFRenderWorker() }
        free = workers
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        monitor.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.setMemoryPressure(self.pressure?.data.contains(.normal) != true)
            }
        }
        monitor.resume()
        pressure = monitor
    }

    func setMemoryPressure(_ active: Bool) {
        constrained = active
        if active {
            for release in pressureHandlers.values { release() }
            trim()
        }
        pump()
    }

    func open(_ document: PDFDocument, owner: UUID, verified: ReaderPDFRenderIdentity? = nil) -> UUID {
        let identity = !document.isEncrypted && document.documentURL?.standardizedFileURL == verified?.url ? verified : nil
        let id = active.first { session in
            session.value.identity == identity && (identity != nil || session.value.document === document)
        }?.key ?? UUID()
        let session = active[id] ?? Session(document, identity: identity)
        session.owners.insert(owner)
        active[id] = session
        return id
    }

    func close(_ session: UUID, owner: UUID) {
        guard let scope = active[session], scope.owners.remove(owner) != nil else { return }
        for (id, ticket) in tickets where ticket.owner == owner && ticket.keys.first?.session == session && !ticket.awaitingRemoval {
            release(id)
        }
        scope.workingSets[owner] = nil
        if !active.values.contains(where: { $0.owners.contains(owner) }) {
            pressureHandlers[owner] = nil
            weights[owner] = nil
            lastService[owner] = nil
        }
        if !scope.owners.isEmpty {
            prune(session)
            return
        }
        active[session] = nil
        for key in Array(overlays.keys) where key.paper.session == session { evictOverlay(key) }
        for key in Array(entries.keys) where key.session == session { evict(key) }
        affinity = affinity.filter { $0.value != session }
        for worker in workers { Task { await worker.close(session) } }
    }

    /// Working sets are soft preferences. A front/back ticket always wins.
    func retain(_ keys: Set<ReaderPDFRaster>, session: UUID, owner: UUID) {
        guard let scope = active[session], scope.owners.contains(owner),
              scope.workingSets[owner] != keys else { return }
        scope.workingSets[owner] = keys
        prune(session)
    }

    private func prune(_ session: UUID) {
        guard let scope = active[session] else { return }
        let keep = scope.workingSets.values.reduce(into: Set<ReaderPDFRaster>()) { $0.formUnion($1) }
        for key in Array(overlays.keys) where key.paper.session == session && !keep.contains(key.paper) {
            evictOverlay(key)
        }
        for key in Array(entries.keys) where key.session == session && !keep.contains(key) { evict(key) }
    }

    private func evictOverlay(_ key: ReaderPDFOverlayKey) {
        guard let overlay = overlays[key], overlay.pins.isEmpty, !overlay.drawing else { return }
        missingOverlays.remove(key)
        overlaysByPaper[key.paper]?.remove(key)
        if overlaysByPaper[key.paper]?.isEmpty == true { overlaysByPaper[key.paper] = nil }
        overlays[key] = nil
        used -= key.bytes + (overlay.recording?.count ?? 0)
    }

    func overlay(_ key: ReaderPDFOverlayKey, ticket: UUID, draw: () -> ReaderPDFSurface?) -> CGImage? {
        guard let entry = overlays[key], entry.pins.contains(ticket) else { return nil }
        if let image = entry.image { return image }
        guard entry.recording == nil, !entry.drawing, let image = draw(), image.image.bytesPerRow * image.image.height <= key.bytes else { return nil }
        missingOverlays.remove(key)
        entry.surface = image
        overlayDraws += 1
        return image.image
    }

    private func evict(_ key: ReaderPDFRaster) {
        guard let entry = entries[key], entry.pins.isEmpty, entry.worker == nil else { return }
        missing.remove(key)
        entries[key] = nil
        used -= key.bytes
    }

    func trim() {
        for id in tickets.compactMap({ $0.value.speculative ? $0.key : nil }) { release(id) }
        for key in Array(overlays.keys) { evictOverlay(key) }
        for key in Array(entries.keys) { evict(key) }
        for worker in free {
            if let id = affinity.removeValue(forKey: ObjectIdentifier(worker)) {
                Task { await worker.close(id) }
            }
        }
    }

    func isActive(_ id: UUID) -> Bool { tickets[id] != nil }

    func contains(_ keys: [ReaderPDFRaster]) -> Bool {
        !keys.isEmpty && keys.allSatisfy { entries[$0]?.image != nil }
    }

    // Synchronous PDFKit recording cannot yield while this scratch lease is held.
    // Transfer the actual data charge to the ticket in the same actor turn.
    func recordOverlay(maximum: Int, draw: (Int) -> Data?) -> Data? {
        let capacity = min(maximum, limit - used)
        guard capacity > 0 else { return nil }
        used += capacity
        peak = max(peak, used)
        defer { used -= capacity }
        guard let data = draw(capacity), data.count <= capacity else { return nil }
        return data
    }

    func needsRecording(_ key: ReaderPDFOverlayKey) -> Bool {
        overlays[key]?.image == nil && overlays[key]?.recording == nil
    }

    func overlayImage(_ key: ReaderPDFOverlayKey) -> CGImage? { overlays[key]?.image }

    func hasOverlay(_ key: ReaderPDFOverlayKey) -> Bool { overlays[key]?.image != nil }

    func surface(_ key: ReaderPDFRaster) -> ReaderPDFSurface? { entries[key]?.surface }
    func surface(_ key: ReaderPDFOverlayKey) -> ReaderPDFSurface? { overlays[key]?.surface }

    func image(_ key: ReaderPDFRaster) -> CGImage? { entries[key]?.image }

    /// Reserve all missing allocations before dispatch. A cache hit also
    /// takes a pin. No partial ticket can survive rejected admission.
    func reserve(_ keys: [ReaderPDFRaster], url: URL, owner: UUID, extra: Int = 0,
                 marks: Set<ReaderPDFOverlayKey> = [], speculative: Bool = false, adjacent: Bool = false,
                 deadline: CFTimeInterval = CACurrentMediaTime(), replacing: UUID? = nil,
                 recordings: [ReaderPDFOverlayKey: Data] = [:]) -> UUID? {
        // Bridge pins protect shared queued keys while retiring an obsolete
        // demand. Keep its callback out of the ledger transaction.
        var retired: (@MainActor (Bool) -> Void)?
        var bridge: UUID?
        if let replacing, let old = tickets[replacing], old.owner == owner,
           old.keys.first?.session == keys.first?.session, !speculative {
            let shared = Set(old.keys).intersection(keys)
            if !shared.isEmpty {
                let id = UUID()
                bridge = id
                for key in shared { entries[key]?.pins.insert(id) }
            }
            retired = old.ready
            tickets[replacing]?.ready = nil
            release(replacing)
        }
        defer {
            if let bridge {
                for key in keys where entries[key]?.pins.remove(bridge) != nil {
                    if entries[key]?.image == nil { evict(key) }
                }
            }
            retired?(false)
        }
        if let id = admit(keys, url: url, owner: owner, extra: extra, marks: marks, speculative: speculative, adjacent: adjacent, deadline: deadline, recordings: recordings) {
            return id
        }
        guard !speculative, let session = keys.first?.session, active[session]?.owners.contains(owner) == true,
              extra >= 0, keys.allSatisfy({ $0.session == session }) else { return nil }
        let needed = Set(keys)
        guard marks.allSatisfy({ needed.contains($0.paper) }),
              needed.reduce(0, { $0 + $1.bytes }) + marks.reduce(0, { $0 + $1.bytes }) <= limit - extra else { return nil }
        // Reclaim queued predictions one ticket at a time. In-flight draws
        // stay charged and a prediction overlapping the target can be promoted.
        // Reclaim invisible predictions first, then our own. Prefer preserving
        // another visible viewport's next spread when both compete for space.
        let weightsNow = weights.mapValues { $0() }
        func reclaimRank(_ ticket: Ticket) -> Int {
            if weightsNow[ticket.owner] == 0 { return 0 }
            return ticket.owner == owner ? 1 : 2
        }
        let victims = tickets.filter { _, ticket in
            ticket.speculative && (ticket.keepPrediction || ticket.keys.contains { key in
                guard !needed.contains(key), let entry = entries[key] else { return false }
                return entry.worker == nil && entry.demand.isEmpty
            })
        }.sorted { lhs, rhs in
            (reclaimRank(lhs.value), lhs.value.keys.count) <
                (reclaimRank(rhs.value), rhs.value.keys.count)
        }
        for (id, _) in victims {
            release(id)
            if let ticket = admit(keys, url: url, owner: owner, extra: extra, marks: marks, speculative: false, deadline: deadline, recordings: recordings) {
                return ticket
            }
        }
        return nil
    }

    private func admit(_ keys: [ReaderPDFRaster], url: URL, owner: UUID, extra: Int,
                       marks: Set<ReaderPDFOverlayKey>, speculative: Bool, adjacent: Bool = false, deadline: CFTimeInterval,
                       recordings: [ReaderPDFOverlayKey: Data]) -> UUID? {
        guard (!speculative || !constrained), let session = keys.first?.session, active[session]?.owners.contains(owner) == true,
              extra >= 0, extra <= limit, keys.allSatisfy({ $0.session == session }) else { return nil }
        let needed = Set(keys)
        guard marks.allSatisfy({ needed.contains($0.paper) }) else { return nil }
        // Discard superseded visual versions without invalidating paper.
        if !overlays.isEmpty && !marks.isEmpty {
            for paper in needed {
                guard let versions = overlaysByPaper[paper] else { continue }
                for key in versions where !marks.contains(key) { evictOverlay(key) }
            }
        }
        let overlayCost = marks.reduce(extra) { sum, key in
            sum + (overlays[key] == nil ? key.bytes : 0) + (needsRecording(key) ? recordings[key]?.count ?? 0 : 0)
        }
        let cost = needed.reduce(overlayCost) { $0 + (entries[$1] == nil ? $1.bytes : 0) }
        guard cost <= limit else { return nil }
        if speculative {
            // Do not let a newly arriving prediction displace foreground
            // allocations for another viewport still assembling its spread.
            guard allowsPrediction(cost, owner: owner, adjacent: adjacent) else { return nil }
            if cost > 0, weights.count > 1, tickets.values.contains(where: {
                !$0.speculative && ($0.owner != owner || adjacent) && !complete($0)
            }) { return nil }
        }
        if used > limit - cost {
            for key in Array(overlays.keys) where !marks.contains(key) && used > limit - cost {
                evictOverlay(key)
            }
            let victims = entries.filter { !needed.contains($0.key) && $0.value.pins.isEmpty && $0.value.worker == nil }
                .sorted { $0.value.lastAccess < $1.value.lastAccess }
            for (key, _) in victims where used > limit - cost { evict(key) }
        }
        guard used <= limit - cost else { return nil }
        let id = UUID()
        os_signpost(.event, log: readerPDFRenderLog, name: "Admission",
                    "resident=%d new=%d keys=%d speculative=%d", used, cost, keys.count, speculative ? 1 : 0)
        tickets[id] = Ticket(keys: keys, owner: owner, extra: extra, overlays: marks, speculative: speculative, deadline: deadline)
        for key in marks {
            let entry = overlays[key] ?? Overlay()
            if overlays[key] == nil {
                overlaysByPaper[key.paper, default: []].insert(key)
                missingOverlays.insert(key)
            }
            if !speculative { entry.predictor = nil }
            else if overlays[key] == nil { entry.predictor = owner }
            if needsRecording(key) { entry.recording = recordings[key] }
            entry.pins.insert(id)
            overlays[key] = entry
        }
        used += cost
        peak = max(peak, used)
        for key in needed {
            tick &+= 1
            let entry = entries[key] ?? Entry(url: url, order: tick)
            entry.pins.insert(id)
            if !speculative {
                entry.demand.insert(id)
                entry.predictor = nil
            } else if entries[key] == nil {
                entry.predictor = owner
            }
            entry.lastAccess = tick
            if entry.image == nil { missing.insert(key) }
            entries[key] = entry
        }
        if speculative, let ticket = tickets[id], !ticket.keepPrediction, complete(ticket) { release(id) }
        pump()
        return id
    }

    private func complete(_ ticket: Ticket) -> Bool {
        contains(ticket.keys) && ticket.overlays.allSatisfy { overlays[$0]?.recording == nil }
    }

    private func deliver(_ pins: Set<UUID>) {
        for id in pins {
            guard let ticket = tickets[id], complete(ticket) else { continue }
            ticket.timeout?.cancel()
            tickets[id]?.timeout = nil
            tickets[id]?.ready = nil
            if ticket.speculative && !ticket.keepPrediction { release(id) }
            ticket.ready?(true)
        }
    }

    func whenReady(_ id: UUID, timeout: Duration = .seconds(2), _ callback: @escaping @MainActor (Bool) -> Void) {
        guard let ticket = tickets[id] else { callback(false); return }
        if complete(ticket) { callback(true) }
        else {
            tickets[id]?.ready = callback
            if timeout <= .zero { expire(id); return }
            tickets[id]?.timeout = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        guard tickets[id]?.ready != nil else { return }
        os_signpost(.event, log: readerPDFRenderLog, name: "PreparationTimeout")
        release(id)
    }

    // The transaction completion owns this pin even if its viewport closes.
    func holdUntilRemoved(_ id: UUID) {
        tickets[id]?.awaitingRemoval = true
    }

    func release(_ id: UUID) {
        guard let ticket = tickets.removeValue(forKey: id) else { return }
        ticket.timeout?.cancel()
        if rankedTickets.remove(id) != nil && rankedTickets.isEmpty {
            // Do not stall a new turn behind a stale queue snapshot.
            ranking = nil
        }
        let closed = ticket.keys.first.map { active[$0.session] == nil } ?? true
        used -= ticket.extra
        for key in ticket.overlays {
            guard let entry = overlays[key] else { continue }
            entry.pins.remove(id)
            if closed || constrained || key.transient != nil || entry.image == nil { evictOverlay(key) }
        }
        for key in ticket.keys {
            guard let entry = entries[key] else { continue }
            entry.pins.remove(id)
            entry.demand.remove(id)
            if entry.pins.isEmpty && (entry.image == nil || constrained || closed) { evict(key) }
        }
        ticket.ready?(false)
        notifyIdle()
    }

    private func dispatchMarkup(allowPrediction: Bool, paperService: UInt64?) -> Bool {
        var candidate: (ReaderPDFOverlayKey, Overlay, Ticket)?
        for key in missingOverlays {
            guard let entry = overlays[key], entry.recording != nil, !entry.drawing else { continue }
            for id in entry.pins {
                guard let ticket = tickets[id], !ticket.speculative || allowPrediction else { continue }
                if let earlier = candidate?.2,
                   (earlier.speculative ? 1 : 0, max(serviceFloor, lastService[earlier.owner] ?? 0), earlier.deadline)
                    <= (ticket.speculative ? 1 : 0, max(serviceFloor, lastService[ticket.owner] ?? 0), ticket.deadline) { continue }
                candidate = (key, entry, ticket)
            }
        }
        if let ticket = candidate?.2, let paperService,
           max(serviceFloor, lastService[ticket.owner] ?? 0) > paperService { return false }
        guard let (key, entry, ticket) = candidate, let recording = entry.recording, let worker = free.popLast() else { return false }
        recordService(ticket)
        entry.drawing = true
        Task(priority: ticket.speculative ? .utility : .userInitiated) {
            let image = await worker.drawMarkup(key, recording: recording)
            if constrained, let session = affinity.removeValue(forKey: ObjectIdentifier(worker)) { await worker.close(session) }
            free.append(worker)
            entry.drawing = false
            entry.recording = nil
            used -= recording.count
            if let image, image.image.bytesPerRow * image.image.height <= key.bytes, !entry.pins.isEmpty {
                missingOverlays.remove(key)
                entry.surface = image
                overlayDraws += 1
                backgroundOverlayDraws += 1
                deliver(entry.pins)
            } else {
                for id in Array(entry.pins) { release(id) }
                evictOverlay(key)
            }
            pump()
        }
        return true
    }

    private func pump(winner: UUID? = nil) {
        guard ranking == nil else { return }
        var winner = winner
        defer { notifyIdle() }
        while !free.isEmpty && (!constrained || free.count == workers.count) {
            // Collect one priority class. Once visible demand appears,
            // discard speculative candidates without filtering a second map.
            var available: [ReaderPDFRaster: UInt64] = [:]
            var subscriptions = Set<UUID>()
            var visible = false
            for key in missing {
                guard let entry = entries[key], entry.worker == nil, !entry.pins.isEmpty else { continue }
                if entry.demand.isEmpty {
                    if visible { continue }
                } else if !visible {
                    visible = true
                    available.removeAll(keepingCapacity: true)
                    subscriptions.removeAll(keepingCapacity: true)
                }
                available[key] = entry.order
                subscriptions.formUnion(visible ? entry.demand : entry.pins)
            }
            // Compare the best subscriber of shared paper with visible ink.
            let paperService = !visible || missingOverlays.isEmpty ? nil : subscriptions.lazy.compactMap { id in
                self.tickets[id].map { max(self.serviceFloor, self.lastService[$0.owner] ?? 0) }
            }.min()
            let canPredict = free.count > 1 || workers.count == 1
            if dispatchMarkup(allowPrediction: !visible && canPredict, paperService: paperService) { continue }
            guard visible || canPredict else { break }
            guard !subscriptions.isEmpty else { break }
            if subscriptions.count > 1, winner.map(subscriptions.contains) != true {
                let requests = subscriptions.compactMap { id -> Subscription? in
                    guard let ticket = tickets[id] else { return nil }
                    return Subscription(id: id, keys: ticket.keys, served: max(serviceFloor, lastService[ticket.owner] ?? 0),
                                        deadline: ticket.deadline)
                }
                let missing = self.missing
                let revision = UUID()
                ranking = revision
                rankedTickets = subscriptions
                Task {
                    let id = await selector.choose(requests, available: available, missing: missing)
                    // A replacement may have entered while the old selection
                    // blocked pump(). If all ranked tickets were cancelled,
                    // revisit live demand without applying the obsolete winner.
                    guard ranking == revision else {
                        if ranking == nil { pump() }
                        return
                    }
                    ranking = nil
                    rankedTickets.removeAll(keepingCapacity: true)
                    pump(winner: id)
                }
                break
            }
            guard let id = subscriptions.count == 1 ? subscriptions.first : winner,
                  let ticket = tickets[id], let key = ticket.keys.first(where: { available[$0] != nil }),
                  let entry = entries[key] else { break }
            winner = nil
            let slot = free.lastIndex { affinity[ObjectIdentifier($0)] == key.session }
                ?? free.lastIndex { affinity[ObjectIdentifier($0)] == nil } ?? free.count - 1
            let worker = free.remove(at: slot)
            affinity[ObjectIdentifier(worker)] = key.session
            tick &+= 1
            recordService(ticket)
            draws += 1
            entry.worker = Task(priority: visible ? .userInitiated : .utility) { [weak self] in
                let image = await worker.draw(key, url: entry.url)
                guard let self else { return }
                if active[key.session] == nil || constrained {
                    affinity[ObjectIdentifier(worker)] = nil
                    await worker.close(key.session)
                }
                free.append(worker)
                entry.worker = nil
                if let image, active[key.session] != nil {
                    missing.remove(key)
                    entry.surface = image
                    // A cancelled draw may finish after its viewport moved away.
                    if entry.pins.isEmpty { evict(key) }
                    deliver(entry.pins)
                } else {
                    for id in Array(entry.pins) { release(id) }
                    evict(key)
                }
                pump()
            }
        }
    }
}

#if PDF_DIRECT_TEST
/// An isolated worker bypasses scheduler residency without flushing application caches.
struct ReaderPDFRasterProbe {
    private let worker = ReaderPDFRenderWorker()

    func draw(_ raster: ReaderPDFRaster, url: URL) async -> Bool {
        await worker.draw(raster, url: url) != nil
    }

    func close(_ id: UUID) async { await worker.close(id) }
}
#endif
