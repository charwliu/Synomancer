@_spi(Rendering) import GraphicsCore
import CoreGraphics
import Foundation
import PDFObjectStore

/// Internal bridge for the host's sanitized artwork replay and bitmap compositor.
@_spi(PDFRendering) public protocol PDFPaintTarget: AnyObject {
    var bitmapTarget: CGContext? { get }
    var ctm: CGAffineTransform { get }
    var path: CGPath? { get }
    var isPathEmpty: Bool { get }
    var boundingBoxOfPath: CGRect { get }
    func saveGState()
    func restoreGState()
    func concatenate(_ t: CGAffineTransform)
    func beginPath()
    func closePath()
    func move(to point: CGPoint)
    func addLine(to point: CGPoint)
    func addCurve(to end: CGPoint, control1: CGPoint, control2: CGPoint)
    func addRect(_ rect: CGRect)
    func addPath(_ path: CGPath)
    func replacePathWithStrokedPath()
    func drawPath(using mode: CGPathDrawingMode)
    func strokePath()
    func fill(_ rect: CGRect)
    func fill(_ rects: [CGRect])
    func fillPath(using rule: CGPathFillRule)
    func clip(using rule: CGPathFillRule)
    func clip(to rect: CGRect)
    func setFillColor(_ color: CGColor)
    func setStrokeColor(_ color: CGColor)
    func setFillColor(gray: CGFloat, alpha: CGFloat)
    func setStrokeColor(gray: CGFloat, alpha: CGFloat)
    func setFillColor(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat)
    func setStrokeColor(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat)
    func setAlpha(_ alpha: CGFloat)
    func setLineWidth(_ width: CGFloat)
    func setLineCap(_ cap: CGLineCap)
    func setLineJoin(_ join: CGLineJoin)
    func setMiterLimit(_ limit: CGFloat)
    func setLineDash(phase: CGFloat, lengths: [CGFloat])
    func beginTransparencyLayer(auxiliaryInfo: CFDictionary?)
    func endTransparencyLayer()
    func paintImage(_ image: CGImage, in rect: CGRect) throws
}

extension CGContext {
    func paintPixels(_ pixels: RasterPixels, in box: CGRect, interpolate: Bool) throws {
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("print pixel format") }
        let provider = try require(CGDataProvider(data: pixels.bytes as CFData))
        let image = try require(CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: pixels.bytesPerRow, space: try require(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: interpolate, intent: .defaultIntent))
        draw(image, in: box)
    }
}

@_spi(PDFRendering) extension CGContext: PDFPaintTarget {
    public var bitmapTarget: CGContext? { self }
    @_spi(PDFRendering) public func paintImage(_ image: CGImage, in rect: CGRect) throws {
        draw(image, in: rect)
    }
}

@_spi(PDFRendering) public final class PDFOutput {
    private let writer: PDFObjectStore.Writer
    private var active = false
    private var failed = false
    public init(url: URL? = nil) throws { writer = try PDFObjectStore.Writer(url: url) }
    public var byteCount: Int { writer.byteCount }

    public func drawPage(in bounds: CGRect, _ draw: (PDFOutputPage) throws -> Void) throws {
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

@_spi(PDFRendering) public final class PDFOutputPage: PDFPaintTarget {
    public var bitmapTarget: CGContext? { nil }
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
        var transform = CGAffineTransform.identity
        var width = 1.0
        var cap = CGLineCap.butt
        var join = CGLineJoin.miter
        var miter = 10.0
    }
    let writer: PDFObjectStore.Writer
    let bounds: CGRect
    var frame = Frame()
    private var groups = [(parent: Frame, opacity: Double?, blend: PDFPaintBlend?)]()
    private var state = State()
    private var stack = [State]()
    private var current = PathBuffer2D()
    private var failure: Error?
    private var states = [String: String]()
    var fonts = [OutputFont]()

    fileprivate init(_ writer: PDFObjectStore.Writer, _ bounds: CGRect) {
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
    public var ctm: CGAffineTransform { state.transform }
    public func saveGState() { stack.append(state); emit("q") }
    public func restoreGState() {
        guard let last = stack.popLast() else { failure = PDFUnsupported("output stack"); return }
        if !current.isEmpty, last.transform != ctm { failure = PDFUnsupported("path across transforms") }
        state = last
        // Empty groups must not reveal their position among sorted mask levels.
        if frame.commands.hasSuffix("q\n") { frame.commands.removeLast(2) }
        else { emit("Q") }
    }
    public func concatenate(_ t: CGAffineTransform) {
        // A path is checked against the redaction region in its original CTM.
        guard current.isEmpty else { failure = PDFUnsupported("transform during path"); return }
        state.transform = t.concatenating(ctm)
        emit("\(n(t.a)) \(n(t.b)) \(n(t.c)) \(n(t.d)) \(n(t.tx)) \(n(t.ty)) cm")
    }
    public var path: CGPath? { try? PDFGeometry.path(current.elements) }
    public var isPathEmpty: Bool { current.isEmpty }
    public var boundingBoxOfPath: CGRect {
        do { return try current.boundingBoxOfPath.platform } catch { failure = error; return .null }
    }
    public func beginPath() { current = PathBuffer2D() }
    public func closePath() { current.closeSubpath() }
    public func move(to point: CGPoint) { current.move(to: Point2D(point)) }
    public func addLine(to point: CGPoint) { current.addLine(to: Point2D(point)) }
    public func addCurve(to end: CGPoint, control1: CGPoint, control2: CGPoint) {
        current.addCurve(to: Point2D(end), control1: Point2D(control1), control2: Point2D(control2))
    }
    public func addRect(_ rect: CGRect) { current.addRect(Rect2D(rect)) }
    func appendElements(_ elements: [PathElement2D]) { current.append(contentsOf: elements) }
    public func addPath(_ path: CGPath) {
        do { appendElements(try PDFGeometry.path(path)) } catch { failure = error }
    }
    public func replacePathWithStrokedPath() {
        do {
            let cap: LineCap = state.cap == .round ? .round : state.cap == .square ? .square : .butt
            let join: LineJoin = state.join == .round ? .round : state.join == .bevel ? .bevel : .miter
            let pen = try StrokeStyle(width: state.width, join: join, startCap: cap, endCap: cap, miterLimit: state.miter)
            let outline = try pen.strokeOutline(current.elements)
            beginPath()
            appendElements(outline)
        } catch { failure = error }
    }
    private func paint(_ op: String) {
        if !current.isEmpty, !op.hasPrefix("W") { frame.painted = true }
        do { emit(try outputPath(current.elements) + op) } catch { failure = error }
        beginPath()
    }
    public func drawPath(using mode: CGPathDrawingMode) {
        switch mode {
        case .fill: paint("f")
        case .eoFill: paint("f*")
        case .stroke: paint("S")
        case .fillStroke: paint("B")
        case .eoFillStroke: paint("B*")
        @unknown default: failure = PDFUnsupported("path operation")
        }
    }
    public func strokePath() { paint("S") }
    public func fillPath(using rule: CGPathFillRule) { paint(rule == .evenOdd ? "f*" : "f") }
    public func clip(using rule: CGPathFillRule) { paint(rule == .evenOdd ? "W* n" : "W n") }
    private func rectangle(_ r: CGRect) -> String { "\(n(r.minX)) \(n(r.minY)) \(n(r.width)) \(n(r.height)) re" }
    public func clip(to rect: CGRect) { emit(rectangle(rect) + " W n") }
    public func fill(_ rect: CGRect) {
        guard !rect.isEmpty else { return }
        frame.painted = true
        emit(rectangle(rect) + " f")
    }
    public func fill(_ rects: [CGRect]) {
        guard !rects.isEmpty else { return }
        frame.painted = true
        for r in rects { emit(rectangle(r)) }
        emit("f")
    }
    public func setLineWidth(_ width: CGFloat) { state.width = width; emit("\(n(width)) w") }
    public func setLineCap(_ cap: CGLineCap) { state.cap = cap; emit("\(cap.rawValue) J") }
    public func setLineJoin(_ join: CGLineJoin) { state.join = join; emit("\(join.rawValue) j") }
    public func setMiterLimit(_ limit: CGFloat) { state.miter = limit; emit("\(n(limit)) M") }
    public func setLineDash(phase: CGFloat, lengths: [CGFloat]) {
        emit("[\(lengths.map { n($0) }.joined(separator: " "))] \(n(phase)) d")
    }
    public func setFillColor(gray: CGFloat, alpha: CGFloat) { emit("\(n(gray)) g"); opacity(alpha, "ca") }
    public func setStrokeColor(gray: CGFloat, alpha: CGFloat) { emit("\(n(gray)) G"); opacity(alpha, "CA") }
    public func setFillColor(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        emit("\(n(red)) \(n(green)) \(n(blue)) rg")
        opacity(alpha, "ca")
    }
    public func setStrokeColor(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        emit("\(n(red)) \(n(green)) \(n(blue)) RG")
        opacity(alpha, "CA")
    }
    public func setFillColor(_ color: CGColor) { colorValue(color, fill: true) }
    public func setStrokeColor(_ color: CGColor) { colorValue(color, fill: false) }
    private func colorValue(_ color: CGColor, fill: Bool) {
        guard let c = color.components, c.count == 4 else { failure = PDFUnsupported("output RGB"); return }
        if fill { setFillColor(red: c[0], green: c[1], blue: c[2], alpha: c[3]) }
        else { setStrokeColor(red: c[0], green: c[1], blue: c[2], alpha: c[3]) }
    }
    private func opacity(_ alpha: Double, _ key: String) {
        // Isolated content starts at full opacity. Explicitly reset the
        // paint alpha so a replay never multiplies in the group alpha twice.
        if alpha != 1 || !groups.isEmpty || !states.isEmpty {
            graphicsState("/\(key) \(n(alpha))")
        }
    }
    public func setAlpha(_ alpha: CGFloat) {
        graphicsState("/ca \(n(alpha)) /CA \(n(alpha))")
    }
    func graphicsState(_ entry: String) {
        do {
            if states[entry] == nil { states[entry] = try writer.append(Data("<< \(entry) >>".utf8)) }
            let name = frame.bind("ExtGState", states[entry]!)
            emit("/\(name) gs")
        } catch { failure = error }
    }
    public func beginTransparencyLayer(auxiliaryInfo: CFDictionary?) {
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
    public func paintImage(_ image: CGImage, in rect: CGRect) throws {
        let (rgb, alpha) = try PDFStampImage.samples(image)
        try paintSamples(rgb, alpha: alpha, width: image.width, height: image.height,
                         interpolate: image.shouldInterpolate, in: rect)
    }

    public func paintRaster(_ pixels: RasterPixels, in rect: CGRect) throws {
        guard pixels.space == .sRGB else { throw PDFUnsupported("output image color space") }
        let (rgb, alpha) = try pixels.unassociatedSamples()
        try paintSamples(rgb, alpha: alpha, width: pixels.width, height: pixels.height, interpolate: false, in: rect)
    }

    func paintSamples(_ rgb: [UInt8], alpha: [UInt8]?, width: Int, height: Int,
                      interpolate: Bool, in rect: CGRect) throws {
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
