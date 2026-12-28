import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreHB
import PDFObjectStore

/// Resolve newly entered text through the same multilingual font service
/// used by the book renderer. Save outline commands in the appearance so
/// viewing a copy does not require the author's fonts.
struct TextAppearance {
    let paths: String
    let inkBounds: CGRect

    init(text: String, box: CGRect, pageToUser: CGAffineTransform, requested: CGFloat, shrink: Bool,
         alignment: Int = 0, multiline: Bool = false, measure: Bool = false,
         families: [String] = ["Helvetica", "PingFang SC", "SF Arabic"]) throws {
        guard box.width > 4, box.height > 4, box.width < 1e6, box.height < 1e6,
            (4...144).contains(requested), text.utf8.count <= 8192
        else { throw PDFUnsupported("text box") }
        if text.isEmpty {
            inkBounds = .null
            paths = ""
            return
        }
        let ink = measure ? CGMutablePath() : nil
        let fonts = try HBSystemFonts.shared.fonts(for: text, families: families)
        let input = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
        var pointSize = requested
        var lines: [HBLine]
        while true {
            try Task.checkCancellation()
            let request = try FontRequest(
                descriptor: FontDescriptor(families: families), size: pointSize, style: .normal,
                language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
            lines = try fonts.layout(input, request: request, extent: box.width - 4)
            if lines.allSatisfy({ $0.origin.y + $0.descent <= box.height - 4 && $0.advance <= box.width - 4 }),
                !shrink || multiline || lines.count == 1
            {
                break
            }
            guard shrink, pointSize > 4 else { throw PDFUnsupported("text does not fit") }
            pointSize = max(4, pointSize * 0.85)
        }
        var stream = ""
        var remaining = 160_000
        for line in lines {
            let offset = (box.width - 4 - line.advance) * Double(alignment) / 2
            for run in line.blob.runs {
                for glyph in run.glyphs {
                    try Task.checkCancellation()
                    guard glyph.id.value != 0, let outline = try fonts.outline(glyph.id, in: run.font) else {
                        throw PDFUnsupported("unavailable text glyph")
                    }
                    remaining -= outline.count
                    guard remaining >= 0 else { throw PDFUnsupported("text outline budget") }
                    func point(_ p: Point2D) -> CGPoint {
                        let x = p.x * run.fontSize
                        let y = p.y * run.fontSize
                        let g = glyph.transform
                        let u = (g?.a ?? 1) * x + (g?.c ?? 0) * y + (g?.tx ?? 0) + glyph.position.x
                        let v = (g?.b ?? 0) * x + (g?.d ?? 1) * y + (g?.ty ?? 0) + glyph.position.y
                        let t = run.runToUser
                        return CGPoint(
                            x: box.minX + 2 + offset + line.origin.x + t.a * u + t.c * v + t.tx,
                            y: box.minY + 2 + line.origin.y + t.b * u + t.d * v + t.ty
                        ).applying(pageToUser)
                    }
                    var current = CGPoint.zero
                    for element in outline {
                        switch element {
                        case .move(let p):
                            current = point(p)
                            ink?.move(to: current)
                            stream += try pointString(current) + " m\n"
                        case .line(let p):
                            current = point(p)
                            ink?.addLine(to: current)
                            stream += try pointString(current) + " l\n"
                        case .quad(let control, let end):
                            let c = point(control)
                            let b = point(end)
                            ink?.addQuadCurve(to: b, control: c)
                            func handle(_ a: CGPoint) -> CGPoint {
                                CGPoint(x: (a.x + 2 * c.x) / 3, y: (a.y + 2 * c.y) / 3)
                            }
                            stream += try
                                "\(pointString(handle(current))) \(pointString(handle(b))) \(pointString(b)) c\n"
                            current = b
                        case .cubic(let a, let b, let end):
                            current = point(end)
                            ink?.addCurve(to: current, control1: point(a), control2: point(b))
                            stream += try
                                "\(pointString(point(a))) \(pointString(point(b))) \(pointString(current)) c\n"
                        case .close:
                            ink?.closeSubpath()
                            stream += "h\n"
                        }
                    }
                    if !outline.isEmpty { stream += "f\n" }
                }
            }
        }
        paths = stream
        inkBounds = ink?.boundingBoxOfPath ?? .null
    }
}

extension PDFObjectStore {
    func textForm(_ widget: PDFDictionary, text: String, multiline: Bool) throws -> Data {
        let rect = try resolve(require(widget["Rect"]))
        guard let coords = rect.array, coords.count == 4 else { throw PDFUnsupported("widget rectangle") }
        let values = try coords.map { v in try require(Double(String(decoding: v.raw, as: UTF8.self))) }
        let width = abs(values[2] - values[0])
        let height = abs(values[3] - values[1])
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        var size = min(12, max(4, height - 6))
        var paint = "0 g"
        if let style = widget["SynomancerText"]?.array, widget["Subtype"]?.name == "FreeText" {
            guard style.count == 5, let rgb = widget["C"]?.array, rgb.count == 3 else {
                throw PDFUnsupported("free text style")
            }
            func scalar(_ v: PDFValue) throws -> CGFloat {
                CGFloat(try require(Double(String(decoding: v.raw, as: UTF8.self))))
            }
            let m = try style.map(scalar)
            guard m.prefix(4).allSatisfy({ [-1, 0, 1].contains($0) }),
                m[0] == -m[3], m[1] == m[2], abs(m[0]) + abs(m[1]) == 1
            else { throw PDFUnsupported("free text orientation") }
            transform = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: 0, ty: 0)
            let frame = CGRect(origin: .zero, size: box.applying(transform.inverted()).size).applying(transform)
            transform.tx = -frame.minX
            transform.ty = -frame.minY
            size = m[4]
            let components = try rgb.map(scalar)
            guard components.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("free text color") }
            paint = try components.map(numberString).joined(separator: " ") + " rg"
        }
        let result = try TextAppearance(
            text: text, box: box.applying(transform.inverted()), pageToUser: transform,
            requested: size, shrink: !multiline)
        let stream = "q \(paint)\n" + result.paths + "Q\n"
        let ref = try allocate()
        let appearance = try """
        << /Type /XObject /Subtype /Form /BBox [0 0 \(numberString(width)) \(numberString(height))]
           /Resources << >> /Length \(stream.utf8.count) >>
        stream
        \(stream)endstream
        """
        try replace(ref, with: Data(appearance.utf8))
        return Data("<< /N \(ref.token) >>".utf8)
    }

    /// Change a single terminal field. For a shared field, changing only
    /// one widget's appearance would leave the others stale, so reject it.
    func updateField(_ value: PDFValue, item: Dict, defaults: Dict?, text: String?, checked: Bool?,
                     validatedNumeric: Bool = false, derived: Bool = false) throws -> Data {
        // Only the validated calculation transaction can write derived outputs.
        let approved = derived || validatedNumeric
        let widget = try dictionary(value)
        guard widget["Subtype"]?.name == "Widget", widget["A"] == nil, approved || widget["AA"] == nil,
            widget["F"] == nil || (widget["F"]?.integer ?? -1) & 0x2e3 == 0
        else {
            throw PDFUnsupported("locked or scripted widget")
        }
        let info = try WidgetInfo(item)
        guard approved || !info.field.readOnly else { throw PDFUnsupported("protected field") }
        var inherited = widget
        let parent = widget["Parent"]?.reference
        let owner: PDFDictionary
        if let parent {
            owner = try require(object(parent).dictionary)
            guard let kids = owner["Kids"], let array = try resolve(kids).array, array.count == 1,
                array.first?.reference == value.reference, value.reference != nil,
                widget["T"] == nil, widget["V"] == nil, owner["Parent"] == nil
            else {
                throw PDFUnsupported("shared or nested field")
            }
            inherited.merge(owner) { a, _ in a }
        } else {
            guard widget["Parent"] == nil else { throw PDFUnsupported("direct field parent") }
            owner = widget
        }
        let flags = try inherited["Ff"].map { try require($0.integer) } ?? 0
        guard flags >= 0, derived || flags & 1 == 0, approved || inherited["AA"] == nil, inherited["A"] == nil else {
            throw PDFUnsupported("read-only field")
        }
        var patch = [String: Data]()
        let token: Data
        if let text {
            guard inherited["FT"]?.name == "Tx", flags & (8192 | 1_048_576 | 16_777_216 | 33_554_432) == 0,
                inherited["RV"] == nil, !text.contains("\u{0}")
            else {
                throw PDFUnsupported("unsupported text field")
            }
            let multiline = flags & 4096 != 0
            guard multiline || !text.contains(where: \.isNewline) else { throw PDFUnsupported("single line field") }
            if let length = inherited["MaxLen"] {
                guard let max = length.integer, text.utf16.count <= max else { throw PDFUnsupported("field length") }
            }
            let form = try GeneratedAppearance(item, replacement: text, defaults: defaults).write(to: self)
            patch["AP"] = Data("<< /N \(form.token) >>".utf8)
            token = try Data(stringToken(text).utf8)
        } else if let checked {
            guard inherited["FT"]?.name == "Btn", flags & (32768 | 65536) == 0 else {
                throw PDFUnsupported("not checkbox")
            }
            let on: String
            if let entry = widget["AP"] {
                let ap = try dictionary(entry)
                let states = try dictionary(require(ap["N"]))
                guard states.count == 2, states["Off"] != nil else { throw PDFUnsupported("checkbox states") }
                on = try require(states.keys.first(where: { $0 != "Off" }))
                let form = try dictionary(require(states[checked ? on : "Off"]))
                guard form["Subtype"]?.name == "Form" else { throw PDFUnsupported("checkbox appearance") }
            } else {
                on = [info.field.value, name(item, "AS")].compactMap { $0 }.first { $0 != "Off" } ?? "Yes"
            }
            guard (1...127).contains(on.utf8.count), on.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
            }) else { throw PDFUnsupported("checkbox export name") }
            if widget["AP"] == nil {
                let off = try GeneratedAppearance(item, checked: false).write(to: self)
                let mark = try GeneratedAppearance(item, checked: true).write(to: self)
                patch["AP"] = Data("<< /N << /Off \(off.token) /\(on) \(mark.token) >> >>".utf8)
            }
            token = Data(("/" + (checked ? on : "Off")).utf8)
            patch["AS"] = token
        } else {
            throw PDFUnsupported("field action")
        }
        if let parent {
            try replace(parent, with: Self.encode(owner, replacing: ["V": token]))
        } else {
            patch["V"] = token
        }
        return try Self.encode(widget, replacing: patch)
    }
}
