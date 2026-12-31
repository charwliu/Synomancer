@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import Foundation
import PDFObjectStore

/// Resolved page replay shares geometry and paint semantics with the file writer.
protocol PDFReplayTarget: AnyObject {
    func saveGState()
    func restoreGState()
    func concatenate(_ t: Affine2D)
    func appendContour(_ path: PDFContour) throws
    func fill(_ boxes: [Rect2D])
    func clip(to box: Rect2D)
    func fillContour(_ rule: FillRule)
    func clipContour(_ rule: FillRule)
    func beginGroup(opacity: Double?, blend: PDFPaintBlend?)
    func endTransparencyLayer()
    func setPaint(_ color: SRGBA, stroke: Bool)
    func hairline(_ pen: StrokeStyle, trimmed: Bool)
    func strokePath()
    func shade(_ ramp: Gradient, maskOpacity: Double?) throws
    func applyRamp(_ ramp: Gradient, paper: Rect2D, bounds: Rect2D, opacity: Double, pixels: inout Int) throws
    func paintPixels(_ pixels: RasterPixels, in box: Rect2D, interpolate: Bool) throws
}

@_spi(PDFRendering) public final class PDFOutput {
    private let writer: PDFObjectStore.Writer
    private var active = false
    private var failed = false
    public init(url: URL? = nil) throws { writer = try PDFObjectStore.Writer(url: url) }
    public var byteCount: Int { writer.byteCount }

    public func drawPage(in bounds: Rect2D, _ draw: (PDFOutputPage) throws -> Void) throws {
        guard !active, !failed, !bounds.isEmpty else { throw PDFUnsupported("invalid output page") }
        active = true
        defer { active = false }
        do {
            let page = PDFOutputPage(writer, bounds)
            try draw(page)
            try page.commit()
        } catch {
            failed = true
            throw error
        }
    }

    @discardableResult public func finish() throws -> Data {
        guard !active, !failed else { throw PDFUnsupported("incomplete output") }
        return try writer.finish()
    }
}

@_spi(PDFRendering) public final class PDFOutputPage: PDFReplayTarget {
    struct Frame {
        var painted = false
        var commands = ""
        var names = [String: [String: String]]()
        mutating func bind(_ kind: String, _ ref: String) -> String {
            if kind == "ExtGState", let name = names[kind]?.first(where: { $0.value == ref })?.key { return name }
            let name = "R\(names[kind]?.count ?? 0)"
            names[kind, default: [:]][name] = ref
            return name
        }
        var resources: String {
            var result = "<<"
            for kind in names.keys.sorted() {
                result += " /\(kind) <<"
                for (name, ref) in names[kind]!.sorted(by: { $0.key < $1.key }) {
                    result += " /\(name) \(ref)"
                }
                result += " >>"
            }
            return result + " >>"
        }
    }

    private struct State {
        var transform = Affine2D.identity
        var width = 1.0
        var cap = LineCap.butt
        var join = LineJoin.miter
        var miter = 10.0
    }
    let writer: PDFObjectStore.Writer
    let bounds: Rect2D
    var frame = Frame()
    private var groups = [(parent: Frame, opacity: Double?, blend: PDFPaintBlend?)]()
    private var state = State()
    private var stack = [State]()
    private var current = PathBuffer2D()
    private var failure: Error?
    private var states = [String: String]()
    var fonts = [OutputFont]()

    fileprivate init(_ writer: PDFObjectStore.Writer, _ bounds: Rect2D) {
        self.writer = writer
        self.bounds = bounds
    }

    fileprivate func commit() throws {
        if let failure { throw failure }
        guard groups.isEmpty, stack.isEmpty else { throw PDFUnsupported("unbalanced PDF output") }
        for font in fonts { frame.names["Font", default: [:]][font.name] = try font.write(writer) }
        try writer.page(box: box, resources: frame.resources, commands: Data(frame.commands.utf8))
        if let failure { throw failure }
    }

    func emit(_ line: String) { frame.commands += line + "\n" }
    private func n(_ value: Double) -> String {
        guard let token = try? outputNumber(value) else { failure = PDFUnsupported("output number"); return "0" }
        return token
    }
    private var box: String { [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].map { n($0) }.joined(separator: " ") }
    var transform: Affine2D { state.transform }
    public func saveGState() { stack.append(state); emit("q") }
    public func restoreGState() {
        guard let last = stack.popLast() else { failure = PDFUnsupported("output stack"); return }
        if !current.isEmpty, last.transform != transform { failure = PDFUnsupported("path across transforms") }
        state = last
        // Empty groups must not reveal their position among sorted mask levels.
        if frame.commands.hasSuffix("q\n") { frame.commands.removeLast(2) }
        else { emit("Q") }
    }
    public func concatenate(_ t: Affine2D) {
        // A path is checked against the redaction region in its original CTM.
        guard current.isEmpty else { failure = PDFUnsupported("transform during path"); return }
        state.transform = t.concatenating(transform)
        emit("\(n(t.a)) \(n(t.b)) \(n(t.c)) \(n(t.d)) \(n(t.tx)) \(n(t.ty)) cm")
    }
    public var isPathEmpty: Bool { current.isEmpty }
    public func beginPath() { current = PathBuffer2D() }
    public func closePath() { current.closeSubpath() }
    func appendElements(_ elements: [PathElement2D]) { current.append(contentsOf: elements) }
    public func move(to point: Point2D) { current.move(to: point) }
    public func addLine(to point: Point2D) { current.addLine(to: point) }
    public func addCurve(to end: Point2D, control1: Point2D, control2: Point2D) {
        current.addCurve(to: end, control1: control1, control2: control2)
    }
    public func addRect(_ rect: Rect2D) { current.addRect(rect) }
    public func rectangle() throws -> Rect2D? {
        var box = Rect2D.zero
        return try PDFContour(current.elements).isRect(&box) ? box : nil
    }
    public func paintBounds(stroking: Bool) throws -> Rect2D {
        guard !current.isEmpty else { throw PDFUnsupported("empty artwork path") }
        let box = try current.boundingBoxOfPath
        guard stroking else { return box }
        let outline = try strokeOutline()
        guard !outline.isEmpty else { return box }
        return try box.union(PDFContour(outline).boundingBox)
    }
    public func finishPath(fill: Bool, evenOdd: Bool, stroke: Bool) {
        if fill { paint(stroke ? (evenOdd ? "B*" : "B") : (evenOdd ? "f*" : "f")) }
        else if stroke { strokePath() }
        else { beginPath() }
    }
    public func clipPath(evenOdd: Bool) { clipContour(evenOdd ? .evenOdd : .nonZero) }

    private func strokeOutline() throws -> [PathElement2D] {
        let pen = try StrokeStyle(width: state.width, join: state.join, startCap: state.cap,
                                  endCap: state.cap, miterLimit: state.miter)
        return try pen.strokeOutline(current.elements)
    }

    private func paint(_ op: String) {
        if !current.isEmpty, !op.hasPrefix("W") { frame.painted = true }
        do { emit(try outputPath(current.elements) + op) } catch { failure = error }
        beginPath()
    }
    func setPaint(_ color: SRGBA, stroke: Bool) {
        let c = color.components
        if stroke { setStrokeColor(red: c.x, green: c.y, blue: c.z, alpha: c.w) }
        else { setFillColor(red: c.x, green: c.y, blue: c.z, alpha: c.w) }
    }
    func hairline(_ pen: StrokeStyle, trimmed: Bool) {
        setLineWidth(0)
        capStyle(pen.startCap)
        joinStyle(pen.join)
        setMiterLimit(pen.miterLimit)
        if !trimmed { setLineDash(phase: pen.phase, lengths: pen.dash) }
    }
    func fillContour(_ rule: FillRule) { paint(rule == .evenOdd ? "f*" : "f") }
    func clipContour(_ rule: FillRule) { paint(rule == .evenOdd ? "W* n" : "W n") }
    func appendContour(_ path: PDFContour) { appendElements(path.elements) }
    func applyRamp(_ ramp: Gradient, paper: Rect2D, bounds: Rect2D, opacity: Double, pixels: inout Int) throws {
        try shade(ramp, maskOpacity: opacity)
    }
    func paintPixels(_ pixels: RasterPixels, in box: Rect2D, interpolate: Bool) throws {
        let (rgb, alpha) = try pixels.bytes.withUnsafeBytes {
            try RasterPixels.unassociatedSamples(width: pixels.width, height: pixels.height, rgba: $0,
                                                  stride: pixels.bytesPerRow, preserveAlpha: true)
        }
        try paintSamples(rgb, alpha: alpha, width: pixels.width, height: pixels.height, interpolate: interpolate, in: box)
    }
    public func strokePath() { paint("S") }
    private func rectangle(_ r: Rect2D) -> String { "\(n(r.minX)) \(n(r.minY)) \(n(r.width)) \(n(r.height)) re" }
    public func clip(to rect: Rect2D) { emit(rectangle(rect) + " W n") }
    public func fill(_ rect: Rect2D) {
        guard !rect.isEmpty else { return }
        frame.painted = true
        emit(rectangle(rect) + " f")
    }
    public func fill(_ rects: [Rect2D]) {
        guard !rects.isEmpty else { return }
        frame.painted = true
        for r in rects { emit(rectangle(r)) }
        emit("f")
    }
    public func setLineWidth(_ width: Double) { state.width = width; emit("\(n(width)) w") }
    func capStyle(_ cap: LineCap) { state.cap = cap; emit("\(cap == .round ? 1 : cap == .square ? 2 : 0) J") }
    func joinStyle(_ join: LineJoin) { state.join = join; emit("\(join == .round ? 1 : join == .bevel ? 2 : 0) j") }
    public func setMiterLimit(_ limit: Double) { state.miter = limit; emit("\(n(limit)) M") }
    public func setLineDash(phase: Double, lengths: [Double]) {
        emit("[\(lengths.map { n($0) }.joined(separator: " "))] \(n(phase)) d")
    }
    public func setFillColor(gray: Double, alpha: Double) { emit("\(n(gray)) g"); opacity(alpha, "ca") }
    public func setStrokeColor(gray: Double, alpha: Double) { emit("\(n(gray)) G"); opacity(alpha, "CA") }
    public func setFillColor(red: Double, green: Double, blue: Double, alpha: Double) {
        emit("\(n(red)) \(n(green)) \(n(blue)) rg")
        opacity(alpha, "ca")
    }
    public func setStrokeColor(red: Double, green: Double, blue: Double, alpha: Double) {
        emit("\(n(red)) \(n(green)) \(n(blue)) RG")
        opacity(alpha, "CA")
    }
    private func opacity(_ alpha: Double, _ key: String) {
        // Isolated content starts at full opacity. Explicitly reset the
        // paint alpha so a replay never multiplies in the group alpha twice.
        if alpha != 1 || !groups.isEmpty || !states.isEmpty {
            graphicsState("/\(key) \(n(alpha))")
        }
    }
    public func setAlpha(_ alpha: Double) {
        graphicsState("/ca \(n(alpha)) /CA \(n(alpha))")
    }
    func graphicsState(_ entry: String) {
        do {
            if states[entry] == nil { states[entry] = try writer.append(Data("<< \(entry) >>".utf8)) }
            let name = frame.bind("ExtGState", states[entry]!)
            emit("/\(name) gs")
        } catch { failure = error }
    }
    public func beginTransparencyLayer() {
        beginGroup(opacity: nil)
    }
    func beginGroup(opacity: Double?, blend: PDFPaintBlend? = nil) {
        groups.append((frame, opacity, blend))
        frame = Frame()
    }
    public func endTransparencyLayer() {
        guard let group = groups.popLast() else { failure = PDFUnsupported("output group"); return }
        let child = frame
        frame = group.parent
        // An empty group may correspond to a fully removed mask sample.
        // Do not even allocate its opacity object in the output file.
        guard child.painted else { return }
        if let opacity = group.opacity { setAlpha(opacity) }
        if let blend = group.blend { graphicsState("/BM /\(blend.rawValue)") }
        do {
            let ref = try writer.stream(Data(child.commands.utf8), fields: """
                /Type /XObject /Subtype /Form /BBox [\(box)] /Resources \(child.resources)
                /Group << /S /Transparency /CS /DeviceRGB /I true >>
                """)
            invoke(ref)
        } catch { failure = error }
    }
    func invoke(_ ref: String) {
        frame.painted = true
        let name = frame.bind("XObject", ref)
        emit("/\(name) Do")
    }
    /// Render only the reconstructed artwork. Never transfer the scratch
    /// stream or its resource graph into the destination document.
    public func composite(in box: Rect2D, width: Int, height: Int, clearing masks: [Rect2D],
                          draw: (PDFOutputPage) throws -> Void) throws {
        guard width > 0, height > 0, width <= 16_000_000 / height, masks.count <= 10_000,
              box.width > 0, box.height > 0 else { throw PDFUnsupported("artwork dimensions") }
        let scratch = try PDFOutput()
        try scratch.drawPage(in: box, draw)
        let page = try require(PDFDocumentRef(data: scratch.finish()).page(at: 1))
        let geometry = try PageGeometry(page)
        let grid = try PDFPageRaster(geometry, annotations: .omitted, columns: width, rows: height,
                                     x: 0, y: 0, width: width, height: height, opaque: false)
        // Compute bounds on the exact target grid, rounding every touched
        // pixel outward. Account for the top-down row order of RasterPixels.
        let scale = Affine2D(scaleX: Double(width) / box.width, y: Double(height) / box.height)
        let toPixels = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: -box.minX, ty: box.maxY).concatenating(scale)
        let pagePixels = Rect2D(origin: .zero, size: grid.fullSize)
        let pixels = try grid.render(page)
        var bytes = pixels.bytes
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for mask in masks {
                try Task.checkCancellation()
                let cut = try Geometry64.checked(mask).intersection(box)
                guard !cut.isEmpty else { continue }
                let area = try Geometry64.checked(cut.applying(toPixels)).integral.intersection(pagePixels)
                guard !area.isEmpty else { throw PDFUnsupported("artwork mask") }
                for row in Int(area.minY)..<Int(area.maxY) {
                    let offset = row * pixels.bytesPerRow + 4 * Int(area.minX)
                    memset(buffer.baseAddress! + offset, 0, 4 * Int(area.width))
                }
            }
        }
        let sanitized = try require(RasterPixels(width: width, height: height,
                                                 bytesPerRow: pixels.bytesPerRow, bytes: bytes))
        try paintRaster(sanitized, in: box)
    }

    public func paintRaster(_ pixels: RasterPixels, in rect: Rect2D, interpolate: Bool = false) throws {
        guard pixels.space == .sRGB else { throw PDFUnsupported("output image color space") }
        let (rgb, alpha) = try pixels.unassociatedSamples()
        try paintSamples(rgb, alpha: alpha, width: pixels.width, height: pixels.height, interpolate: interpolate, in: rect)
    }

    func paintSamples(_ rgb: [UInt8], alpha: [UInt8]?, width: Int, height: Int,
                      interpolate: Bool, in rect: Rect2D) throws {
        let ref = try PDFStampImage.writeImage(width: width, height: height,
            rgb: PDFStampImage.compress(rgb), mask: alpha.map(PDFStampImage.compress),
            jpeg: false, interpolate: interpolate, append: writer.append)
        emit("q \(n(rect.width)) 0 0 \(n(rect.height)) \(n(rect.minX)) \(n(rect.minY)) cm")
        invoke(ref)
        emit("Q")
    }
}

func outputNumber(_ value: Double) throws -> String {
    guard value.isFinite, abs(value) < 1e9 else { throw PDFUnsupported("output coordinate") }
    if value.rounded() == value { return String(Int(value)) }
    var token = String(format: "%.9f", value)
    while token.last == "0" { token.removeLast() }
    if token.last == "." { token.removeLast() }
    return token
}

func outputPath(_ path: [PathElement2D], number: (Double) throws -> String = outputNumber,
                separator: String = "\n") throws -> String {
    var body = ""
    var last = Point2D(x: 0, y: 0), start = last
    func point(_ p: Point2D) throws -> String { try "\(number(p.x)) \(number(p.y)) " }
    for (i, element) in path.enumerated() {
        if i.isMultiple(of: 256) { try Task.checkCancellation() }
        switch element {
        case .move(let p):
            start = p
            last = p
            body += try point(p) + "m"
        case .line(let p):
            last = p
            body += try point(p) + "l"
        case .quad(let c, let p):
            func handle(_ v: Point2D) -> Point2D { Point2D(x: (v.x + 2*c.x)/3, y: (v.y + 2*c.y)/3) }
            body += try point(handle(last)) + point(handle(p)) + point(p) + "c"
            last = p
        case .cubic(let a, let b, let p):
            body += try point(a) + point(b) + point(p) + "c"
            last = p
        case .close:
            last = start
            body += "h"
        }
        body += separator
    }
    return body
}
