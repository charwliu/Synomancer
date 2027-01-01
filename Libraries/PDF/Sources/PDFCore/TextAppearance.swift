import Foundation
@_spi(Rendering) import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB
import PDFObjectStore

/// Resolve newly entered text through the same multilingual font service
/// used by the book renderer. Save outline commands in the appearance so
/// viewing a copy does not require the author's fonts.
struct TextAppearance {
    let paths: String
    let inkBounds: Rect2D

    init(text: String, box: Rect2D, pageToUser: Affine2D, requested: Double, shrink: Bool,
         alignment: Int = 0, multiline: Bool = false, measure: Bool = false,
         flexibleVerticalPadding: Bool = false, preferredInstalledFont: String? = nil,
         families: [String] = ["Helvetica", "PingFang SC", "SF Arabic"]) throws {
        guard box.width > 4, box.height > 4, box.width < 1e6, box.height < 1e6,
            (4...144).contains(requested), text.utf8.count <= 8192
        else { throw PDFUnsupported("text box") }
        if text.isEmpty {
            inkBounds = .null
            paths = ""
            return
        }
        let ink = measure ? PathBuffer2D() : nil
        let fonts = try HBSystemFonts.pdfAuthoringFonts(for: text, families: families, preferred: preferredInstalledFont)
        let input = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
        var pointSize = requested
        var lines: [HBLine]
        var verticalInset: Double = 2
        while true {
            try Task.checkCancellation()
            let request = try FontRequest(
                descriptor: FontDescriptor(families: families), size: pointSize, style: .normal,
                language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
            lines = try fonts.layout(input, request: request, extent: box.width - 4)
            // Imported FreeText boxes can be only one line high. Use the spare
            // vertical space before shrinking text, keeping the original rectangle.
            if flexibleVerticalPadding {
                let height = lines.map { $0.origin.y + $0.descent }.max() ?? 0
                verticalInset = min(2, max(0, (box.height - height) / 2))
            }
            if lines.allSatisfy({ $0.origin.y + $0.descent <= box.height - 2 * verticalInset && $0.advance <= box.width - 4 }),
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
                    func pointString(_ p: Point2D) throws -> String { try numberString(p.x) + " " + numberString(p.y) }
                    func point(_ p: Point2D) -> Point2D {
                        let x = p.x * run.fontSize
                        let y = p.y * run.fontSize
                        let g = glyph.transform
                        let u = (g?.a ?? 1) * x + (g?.c ?? 0) * y + (g?.tx ?? 0) + glyph.position.x
                        let v = (g?.b ?? 0) * x + (g?.d ?? 1) * y + (g?.ty ?? 0) + glyph.position.y
                        let t = run.runToUser
                        return Point2D(
                            x: box.minX + 2 + offset + line.origin.x + t.a * u + t.c * v + t.tx,
                            y: box.minY + verticalInset + line.origin.y + t.b * u + t.d * v + t.ty
                        ).applying(pageToUser)
                    }
                    var current = Point2D.zero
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
                            func handle(_ a: Point2D) -> Point2D {
                                Point2D(x: (a.x + 2 * c.x) / 3, y: (a.y + 2 * c.y) / 3)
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
        inkBounds = try ink?.boundingBoxOfPath ?? .null
    }
}

extension PDFObjectStore {
    func textForm(_ widget: PDFDictionary, text: String, multiline: Bool) throws -> Data {
        let rect = try resolve(require(widget["Rect"]))
        guard let coords = rect.array, coords.count == 4 else { throw PDFUnsupported("widget rectangle") }
        let values = try coords.map { v in try require(Double(String(decoding: v.raw, as: UTF8.self))) }
        let width = abs(values[2] - values[0])
        let height = abs(values[3] - values[1])
        let box = Rect2D(x: 0, y: 0, width: width, height: height)
        var transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        var size = min(12, max(4, height - 6))
        var paint = "0 g"
        if let style = widget["SynomancerText"]?.array, widget["Subtype"]?.name == "FreeText" {
            guard style.count == 5, let rgb = widget["C"]?.array, rgb.count == 3 else {
                throw PDFUnsupported("free text style")
            }
            func scalar(_ v: PDFValue) throws -> Double {
                Double(try require(Double(String(decoding: v.raw, as: UTF8.self))))
            }
            let m = try style.map(scalar)
            guard m.prefix(4).allSatisfy({ [-1, 0, 1].contains($0) }),
                m[0] == -m[3], m[1] == m[2], abs(m[0]) + abs(m[1]) == 1
            else { throw PDFUnsupported("free text orientation") }
            transform = Affine2D(a: m[0], b: m[1], c: m[2], d: m[3], tx: 0, ty: 0)
            let frame = Rect2D(origin: .zero, size: box.applying(transform.inverted()).size).applying(transform)
            transform = transform.concatenating(Affine2D(translationX: -frame.minX, y: -frame.minY))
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

    private func radioState(_ widget: PDFDictionary, index: Int) throws -> String {
        let key: String
        if let ap = widget["AP"] {
            let states = try dictionary(require(dictionary(ap)["N"]))
            guard states.count == 2, let off = states["Off"], let on = states.keys.first(where: { $0 != "Off" }),
                  try dictionary(off)["Subtype"]?.name == "Form",
                  try dictionary(require(states[on]))["Subtype"]?.name == "Form" else {
                throw PDFUnsupported("radio appearances")
            }
            key = on
        } else {
            let state = widget["AS"]?.name ?? "Off"
            key = state == "Off" ? String(index) : state
        }
        guard (1...127).contains(key.utf8.count) else { throw PDFUnsupported("radio state name") }
        return key
    }

    func buttonName(_ key: String) -> String {
        var result = "/"
        for byte in key.utf8 {
            if (33...126).contains(byte), ![35, 37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(byte) {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result += String(format: "#%02X", byte)
            }
        }
        return result
    }

    private func encodeField(_ fields: PDFDictionary, token: Data, choice: PDFChoiceField?,
                             patch: [String: Data] = [:]) throws -> Data {
        var fields = fields
        var changes = patch
        changes["V"] = token
        if let choice {
            fields.removeValue(forKey: "I")
            if !choice.indices.isEmpty {
                changes["I"] = Data(("[" + choice.indices.map(String.init).joined(separator: " ") + "]").utf8)
            } else if choice.customText == nil { changes["V"] = nil; fields["V"] = nil }
            if !choice.isCombo { changes["TI"] = Data(String(choice.top).utf8) }
        }
        return try Self.encode(fields, replacing: changes)
    }

    /// A terminal field owns V. Each of its widgets owns a distinct AP and AS,
    /// possibly on another page. Stage them together in the same revision.
    func updateField(_ value: PDFValue, item: ResourceDict, defaults: ResourceDict?, text: String?, checked: Bool?,
                     indices: [Int]? = nil, resetting: Bool = false, validatedNumeric: Bool = false, derived: Bool = false) throws -> Data {
        let widget = try dictionary(value)
        let approved = validatedNumeric || derived
        let field = try WidgetInfo(item).field
        let choice: PDFChoiceField?
        if indices != nil || (text != nil && field.type == "Ch") {
            choice = try require(field.choice, "choice field").updating(indices, text: text)
        } else { choice = nil }
        guard let parent = widget["Parent"]?.reference else {
            guard widget["Parent"] == nil else { throw PDFUnsupported("direct field parent") }
            return try prepareWidget(widget, item: item, inherited: widget, defaults: defaults,
                                     text: text, checked: checked, approved: approved, derived: derived, choice: choice).bytes
        }
        let owner = try require(object(parent).dictionary)
        guard let selected = value.reference, let kids = owner["Kids"], let children = try resolve(kids).array,
              (1...4096).contains(children.count), let nativeOwner = dict(item, "Parent"),
              let nativeKids = list(nativeOwner, "Kids"), resourceCount(nativeKids) == children.count,
              children.contains(where: { $0.reference == selected }) else { throw PDFUnsupported("field widget list") }

        var inherited = owner
        var ancestor = owner
        var visited: Set<PDFObjectReference> = [parent]
        while let link = ancestor["Parent"] {
            guard let ref = link.reference, visited.count < 63, visited.insert(ref).inserted else {
                throw PDFUnsupported("field hierarchy")
            }
            ancestor = try dictionary(link)
            guard ancestor["A"] == nil, ancestor["AA"] == nil, !approved else {
                throw PDFUnsupported("scripted field hierarchy")
            }
            inherited.merge(ancestor) { current, _ in current }
        }
        var selection: String?
        if field.isRadioButton, let checked {
            guard checked || resetting || (field.allowsDeselect && field.isSelected),
                  let index = children.firstIndex(where: { $0.reference == selected }) else {
                throw PDFUnsupported("radio deselection")
            }
            selection = try checked ? radioState(widget, index: index) : "Off"
        }
        var result: Data?
        var token: Data?
        var exportName: String?
        for (index, child) in children.enumerated() {
            try Task.checkCancellation()
            var native: ResourceDict?
            guard let ref = child.reference, visited.insert(ref).inserted,
                  resourceDictionary(nativeKids, index, &native), let native else {
                throw PDFUnsupported("duplicate or invalid widget")
            }
            let fields = try dictionary(child)
            guard fields["Parent"]?.reference == parent, fields["T"] == nil, fields["V"] == nil,
                  fields["Kids"] == nil, fields["FT"] == nil || fields["FT"]?.name == inherited["FT"]?.name,
                  children.count == 1 || fields["Ff"] == nil else {
                throw PDFUnsupported("inconsistent widget owner")
            }
            let merged = fields.merging(inherited) { local, _ in local }
            var radioStateName: String?
            var mark = checked
            if let selection {
                let on = try radioState(fields, index: index)
                let unison = (inherited["Ff"]?.integer ?? 0) & (1 << 25) != 0
                radioStateName = on
                mark = selection == on && (ref == selected || unison)
            }
            let edit = try prepareWidget(fields, item: native, inherited: merged, defaults: defaults,
                                         text: text, checked: mark, approved: approved, derived: derived,
                                         radioStateName: radioStateName, selection: selection, choice: choice)
            if let token, token != edit.token || exportName != edit.exportName {
                throw PDFUnsupported("inconsistent widget export values")
            }
            token = edit.token
            exportName = edit.exportName
            if ref == selected { result = edit.bytes } else { try replace(ref, with: edit.bytes) }
        }
        try replace(parent, with: encodeField(owner, token: require(token), choice: choice))
        return try require(result)
    }

    private func prepareWidget(_ widget: PDFDictionary, item: ResourceDict, inherited: PDFDictionary,
                               defaults: ResourceDict?, text: String?, checked: Bool?, approved: Bool,
                               derived: Bool, radioStateName: String? = nil, selection: String? = nil,
                               choice: PDFChoiceField? = nil
    ) throws -> (bytes: Data, token: Data, exportName: String?) {
        // Only the validated calculation transaction can write derived outputs.
        guard widget["Subtype"]?.name == "Widget", widget["A"] == nil, approved || widget["AA"] == nil,
            widget["F"] == nil || (widget["F"]?.integer ?? -1) & 0x2e3 == 0
        else {
            throw PDFUnsupported("locked or scripted widget")
        }
        let info = try WidgetInfo(item)
        guard approved || !info.field.readOnly else { throw PDFUnsupported("protected field") }
        var exportName: String?
        let flags = try inherited["Ff"].map { try require($0.integer) } ?? 0
        guard flags >= 0, derived || flags & 1 == 0, approved || inherited["AA"] == nil, inherited["A"] == nil else {
            throw PDFUnsupported("read-only field")
        }
        var patch = [String: Data]()
        let token: Data
        if let choice {
            guard info.field.choice?.options == choice.options,
                  widget["Parent"] == nil || (widget["I"] == nil && widget["TI"] == nil) else {
                throw PDFUnsupported("conflicting choice widget")
            }
            let form = try GeneratedAppearance(item, defaults: defaults, choice: choice).write(to: self)
            patch["AP"] = Data("<< /N \(form.token) >>".utf8)
            let values = try choice.values.map(stringToken)
            token = Data((values.count == 1 ? values[0] : "[" + values.joined(separator: " ") + "]").utf8)
        } else if let text {
            guard inherited["FT"]?.name == "Tx", flags & (8192 | 1_048_576 | 33_554_432) == 0,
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
        } else if let checked, let selection, let on = radioStateName {
            guard info.field.isRadioButton else { throw PDFUnsupported("radio field type") }
            if widget["AP"] == nil {
                let off = try GeneratedAppearance(item, checked: false).write(to: self)
                let mark = try GeneratedAppearance(item, checked: true).write(to: self)
                patch["AP"] = Data("<< /N << /Off \(off.token) \(buttonName(on)) \(mark.token) >> >>".utf8)
            }
            token = Data(buttonName(selection).utf8)
            patch["AS"] = Data(buttonName(checked ? on : "Off").utf8)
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
            exportName = on
            token = Data(("/" + (checked ? on : "Off")).utf8)
            patch["AS"] = token
        } else {
            throw PDFUnsupported("field action")
        }
        let bytes = try widget["Parent"] == nil ? encodeField(widget, token: token, choice: choice, patch: patch)
                                                : Self.encode(widget, replacing: patch)
        return (bytes, token, exportName)
    }
}
