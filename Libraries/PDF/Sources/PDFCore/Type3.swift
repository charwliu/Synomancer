import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

/// Editing runs can outlive the page cache. Keep the owner of the resource pointers alive.
struct Type3Font {
    private let owner: CGPDFPage
    let transform: CGAffineTransform
    let glyphBounds: CGRect
    let bounds: CGRect
    private let selectionMatrix: CGAffineTransform
    private let selectionBounds: CGRect
    var translated: Bool { transform.tx != 0 || transform.ty != 0 }

    static func offset(_ t: CGAffineTransform) -> CGPoint {
        let linear = CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: 0, ty: 0)
        return CGPoint(x: t.tx, y: t.ty).applying(linear.inverted())
    }
    let procedures: Dict
    let resources: Dict?

    let native: PDFObjectRef?

    init(_ root: Dict, page: CGPDFPage, native: PDFObjectRef? = nil) throws {
        self.native = native
        owner = page
        transform = try matrix(numbers(list(root, "FontMatrix"), 6))
        let box = try numbers(list(root, "FontBBox"), 4)
        glyphBounds = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
        bounds = glyphBounds == .zero ? .zero : glyphBounds.applying(transform)
        // A normalized copy moves the origin into each CharProc. Keep the
        // original advance cell only when it agrees with the shifted box.
        var placement = transform
        var cell = glyphBounds
        if glyphBounds != .zero, transform.tx == 0, transform.ty == 0,
           let values = try? numbers(list(root, "SynomancerType3Cell"), 6) {
            var original = transform
            original.tx = values[0]
            original.ty = values[1]
            let delta = Self.offset(original)
            let box = CGRect(x: values[2], y: values[3], width: values[4] - values[2], height: values[5] - values[3])
            if abs(box.width - glyphBounds.width) < 1e-7, abs(box.height - glyphBounds.height) < 1e-7,
               abs(box.origin.x + delta.x - glyphBounds.origin.x) < 1e-7,
               abs(box.origin.y + delta.y - glyphBounds.origin.y) < 1e-7 {
                placement = original
                cell = box
            }
        }
        selectionMatrix = placement
        selectionBounds = cell
        procedures = try require(dict(root, "CharProcs"), "Type 3 CharProcs")
        resources = dict(root, "Resources")
        guard !has(root, "Resources") || resources != nil else { throw PDFUnsupported("Type 3 resources") }
    }

    func placement(_ text: CGAffineTransform) -> CGAffineTransform {
        transform.concatenating(CGAffineTransform(scaleX: 1, y: -1)).concatenating(text)
    }

    func selection(_ text: CGAffineTransform, width: CGFloat, ink: CGRect?, visible: Bool) -> PDFTextQuad? {
        if glyphBounds == .zero {
            guard let ink, !ink.isEmpty else { return nil }
            return Self.quad(ink, left: ink.minX, right: ink.maxX, transform: placement(text), visible: visible)
        }
        let glyphBounds = selectionBounds
        guard glyphBounds.height > 0, width != 0 || glyphBounds.width > 0 else { return nil }
        let t = selectionMatrix.concatenating(CGAffineTransform(scaleX: 1, y: -1)).concatenating(text)
        let left = width == 0 ? glyphBounds.minX : 0
        let right = width == 0 ? glyphBounds.maxX : width
        return Self.quad(glyphBounds, left: left, right: right, transform: t, visible: visible)
    }

    private static func quad(_ glyphBounds: CGRect, left: CGFloat, right: CGFloat,
                             transform t: CGAffineTransform, visible: Bool) -> PDFTextQuad {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(t) }
        return PDFTextQuad(topLeft: point(left, glyphBounds.maxY), topRight: point(right, glyphBounds.maxY),
                           bottomRight: point(right, glyphBounds.minY), bottomLeft: point(left, glyphBounds.minY),
                           visible: visible)
    }

    struct Body {
        let content: Data
        let stencil: Bool
        let width: Double
        let metrics: [Double]

        init(_ stream: Stream) throws {
            try self.init(decoded(stream))
        }

        init(_ bytes: Data) throws {
            let (start, values) = try Self.header(bytes)
            metrics = values
            width = values[0]
            stencil = values.count == 6
            content = bytes.subdata(in: start..<bytes.count)
        }

        static func header(_ bytes: Data) throws -> (Int, [Double]) {
            guard bytes.count <= 4 << 20 else { throw PDFUnsupported("Type 3 procedure size") }
            return try bytes.withUnsafeBytes { raw -> (Int, [Double]) in
                var lexer = Lexer(data: raw)
                var values = [Double]()
                while let token = try lexer.next() {
                    if case .op(let op) = token {
                        guard (op == "d0" && values.count == 2) || (op == "d1" && values.count == 6),
                              values[1] == 0 else { throw PDFUnsupported("Type 3 metrics") }
                        return (lexer.i, values)
                    }
                    guard values.count < 6 else { throw PDFUnsupported("Type 3 operands") }
                    values.append(try token.scalar())
                }
                throw PDFUnsupported("missing Type 3 metrics")
            }
        }
    }
}

extension PageFont {
    func procedureBytes(_ code: Int, stream: Stream) throws -> Data {
        if let root = type3?.native {
            let label = try require(simpleNames?[code] ?? decodedCharacter(code).flatMap(SimpleGlyphNames.glyph))
            return try require(root["CharProcs"]?[label]).decodedResource()
        }
        return try decoded(stream)
    }

    func procedure(_ code: Int) throws -> Stream {
        let font = try require(type3)
        let label = simpleNames?[code] ?? decodedCharacter(code).flatMap(SimpleGlyphNames.glyph)
        return try require(stream(font.procedures, require(label, "Type 3 code")), "missing Type 3 procedure")
    }

    func canReplace(_ code: Int) -> Bool {
        if type3 != nil { return widths[code] != nil && (try? procedure(code)) != nil }
        guard let (id, _) = try? glyph(code, darken: false, batch: nil) else { return false }
        return id.value != 0
    }
}

extension Interpreter {
    func type3Selection(_ font: PageFont, code: Int, text: CGAffineTransform, visible: Bool) throws -> PDFTextQuad? {
        guard let face = font.type3 else { return nil }
        var ink: CGRect?
        // An all-zero FontBBox means unknown. Cache only the d1 rectangle,
        // without executing CharProcs or retaining their decoded paint streams.
        if face.glyphBounds == .zero, let source = try? font.procedure(code) {
            if let cached = procedureBounds[source] {
                ink = cached
            } else if metricBytes < 64 << 20, procedureBounds.count < 4096 {
                try Task.checkCancellation()
                if let bytes = try? font.procedureBytes(code, stream: source) {
                    metricBytes += bytes.count
                    if let (_, v) = try? Type3Font.Body.header(bytes), v.count == 6, v[4] > v[2], v[5] > v[3] {
                        ink = CGRect(x: v[2], y: v[3], width: v[4] - v[2], height: v[5] - v[3])
                    }
                }
                procedureBounds[source] = ink ?? .null
            }
        }
        return face.selection(text, width: font.widths[code] ?? 0, ink: ink, visible: visible)
    }

    func drawProcedure(_ font: PageFont, _ type3: Type3Font, code: Int, transform: CGAffineTransform,
                       resources: Dict?, depth: Int) throws {
        let stream = try font.procedure(code)
        let body: Type3Font.Body
        if let cached = procedures[stream] {
            body = cached
        } else {
            body = try Type3Font.Body(font.procedureBytes(code, stream: stream))
            procedures[stream] = body
        }
        guard let width = font.widths[code],
              abs(body.width - width) * hypot(type3.transform.a, type3.transform.b) * 1000 < 0.01 else {
            throw PDFUnsupported("Type 3 width mismatch")
        }
        guard activeProcedures.insert(stream).inserted else { throw PDFUnsupported("cyclic Type 3 procedure") }
        let saved = state
        let enclosingStencil = type3Stencil
        let glyphStart = glyphs.count
        let spanStart = spans.count
        defer {
            // Local text is artwork. Only the enclosing character contributes
            // page glyphs and marked-content ranges, including ActualText.
            glyphs.removeSubrange(glyphStart...)
            spans.removeSubrange(spanStart...)
            activeProcedures.remove(stream)
            state = saved
            type3Stencil = enclosingStencil
        }
        type3Stencil = enclosingStencil == true || body.stencil
        state.font = nil
        // Text geometry has a downward y axis. CharProcs use PDF glyph space.
        state.ctm = type3.placement(transform)
        let first = commands.count
        commands.append(.save)
        try run(body.content, type3.resources ?? resources, depth: depth + 1,
                nativeResources: type3.resources == nil ? nativeResources : type3.native?["Resources"])
        commands.append(.restore)
        // Native redaction treats even recursively composed artwork as one glyph.
        if scale == nil, enclosingStencil == nil { procedureRanges[first] = commands.count }
    }
}
