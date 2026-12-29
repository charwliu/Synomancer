@_spi(PDFRendering) import PDFCore
import SwiftUI

public struct PDFViewerParagraph: Sendable {
    public typealias Lookup = @Sendable (Data, Int, CGPoint) throws -> PDFViewerParagraph
    public typealias Writer = @Sendable (Data, String, CGRect, String, CGFloat, PDFInkColor, String) throws -> Data
    let text: String
    let frame: CGRect?
    let font: String?
    let size: CGFloat
    let color: PDFInkColor?
    let write: Writer

    public init(text: String, frame: CGRect?, font: String?, size: CGFloat, color: PDFInkColor?,
                write: @escaping Writer) {
        self.text = text
        self.frame = frame
        self.font = font
        self.size = size
        self.color = color
        self.write = write
    }
}

struct ViewerTextFormat: Equatable {
    var font = ""
    var size: CGFloat = 13
    var ink = PDFInkColor(red: 0, green: 0, blue: 0)
    var paper: PDFInkColor?
    var edge = PDFInkColor(red: 0, green: 0, blue: 0)
    var width: CGFloat = 1.5
    var dash = [CGFloat]()
    var ending = PDFTextBoxStyle.Ending.open
    var rotation = 0
    var opacity: CGFloat = 1
    var paperAlpha: CGFloat = 1
    var inkAlpha: CGFloat = 1
    var alignment = "left"
}

@MainActor @Observable final class ViewerTextEditing {
    struct Draft {
        let page: Int
        let original: PDFReadingAnnotation?
        let paragraph: PDFViewerParagraph?
        let initial: ViewerTextFormat
        let frame: CGRect
        let points: [CGPoint]
    }

    private var otherFormat = ViewerTextFormat()
    // A new page paragraph has no original frame. Its writer, not its
    // geometry or the currently highlighted toolbar button, defines its type.
    private var editingBody = false
    var bodyMode: Bool {
        get { draft.map { $0.paragraph != nil } ?? editingBody }
        set {
            guard draft == nil else { return }
            if editingBody != newValue {
                editingBody = newValue
                let previous = format
                format = otherFormat
                otherFormat = previous
            }
        }
    }
    var loading = false
    var draft: Draft?
    var format = ViewerTextFormat()
    var box = CGRect.zero
    var points = [CGPoint]()
    var text = ""
    var typing = false
    var fit = false

    var canLeaveForAnnotation: Bool {
        guard !loading else { return false }
        guard let draft else { return true }
        guard let original = draft.original else { return draft.paragraph == nil && text.isEmpty }
        return text == (original.contents ?? "") && format == draft.initial &&
            box == draft.frame && points == draft.points
    }

    func cancel() {
        if let draft { format = draft.initial }
        clear()
    }

    func clear() {
        draft = nil
        points = []
        text = ""
        typing = false
        fit = false
    }

    func begin(page: Int, size: CGSize, at start: CGPoint, end: CGPoint, callout: Bool,
               item: PDFReadingAnnotation? = nil, paragraph: PDFViewerParagraph? = nil, typing: Bool = true) {
        guard draft == nil else { return }
        bodyMode = paragraph != nil
        let area = CGRect(origin: .zero, size: size)
        if let style = item?.textStyle, let frame = item?.textFrame {
            format = ViewerTextFormat(font: style.font, size: style.size, ink: style.ink.color,
                paper: style.paper.alpha > 0 ? style.paper.color : nil, edge: style.border.color,
                width: style.points.isEmpty ? 1.5 : style.width, dash: style.dash, ending: style.ending,
                rotation: style.rotation, opacity: style.border.alpha,
                paperAlpha: style.paper.alpha > 0 ? style.paper.alpha : 1, inkAlpha: style.ink.alpha,
                alignment: style.alignment == 1 ? "center" : style.alignment == 2 ? "right" : "left")
            box = frame
            points = style.points.map { CGPoint(x: $0.x, y: $0.y) }
        } else if let paragraph, let frame = paragraph.frame {
            format = ViewerTextFormat(font: paragraph.font ?? "", size: paragraph.size,
                                      ink: paragraph.color ?? .init(red: 0, green: 0, blue: 0))
            box = frame
        } else {
            box = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized
            if callout || box.width < 16 || box.height < 20 {
                let w = min(180, size.width), h = min(size.height, max(32, format.size * 1.6))
                var x = end.x
                if callout {
                    let dx: CGFloat = abs(end.x - start.x) < 8 ? (start.x < size.width / 2 ? 55 : -55) : end.x - start.x
                    x = start.x + dx - (dx < 0 ? w : 0)
                }
                box = CGRect(x: min(size.width - w, max(0, x)), y: min(size.height - h, max(0, end.y - h / 2)),
                             width: w, height: h)
                fit = !callout && paragraph == nil
            }
            box = box.intersection(area)
            if callout {
                let x = start.x < box.midX ? box.minX : box.maxX
                let knee = min(size.width, max(0, x + (start.x < box.midX ? -16 : 16)))
                points = [start, CGPoint(x: knee, y: box.midY), CGPoint(x: x, y: box.midY)]
            }
        }
        text = paragraph?.text ?? item?.contents ?? ""
        self.typing = typing
        draft = Draft(page: page, original: item, paragraph: paragraph, initial: format, frame: box, points: points)
    }

    func accept(_ item: PDFReadingAnnotation) {
        guard let draft else { return }
        self.draft = Draft(page: draft.page, original: item, paragraph: nil, initial: format, frame: box, points: points)
    }

    func save(_ model: ViewerModel, remove: Bool = false, retain: Bool = false) {
        guard let draft, !model.operation else { return }
        if remove, let item = draft.original {
            model.edit([PDFEdit(page: draft.page, action: .remove(index: item.id))])
            return
        }
        let value = remove ? "" : text
        let old = draft.paragraph?.text ?? draft.original?.contents ?? ""
        if value == old && (value.isEmpty || (draft.frame == box && format == draft.initial && points == draft.points)) {
            if !retain { clear() }
            return
        }
        if let paragraph = draft.paragraph {
            let frame = box, style = format
            model.change(target: draft.page) { editor, id in
                try await editor.editParagraph(expected: id) { data in
                    try paragraph.write(data, value, frame, style.font, style.size, style.ink, style.alignment)
                }
            }
            return
        }
        guard !value.isEmpty else { model.error = String(localized: "Enter text or delete the annotation."); return }
        do {
            let style = try PDFTextBoxStyle(font: format.font, size: format.size, rotation: format.rotation,
                ink: .init(format.ink, alpha: format.inkAlpha), paper: format.paper.map { .init($0, alpha: format.paperAlpha) },
                points: points, ending: format.ending, border: .init(format.edge, alpha: format.opacity),
                width: format.width, dash: format.dash, autoFit: fit,
                alignment: format.alignment == "center" ? 1 : format.alignment == "right" ? 2 : 0)
            let action = PDFPageEdit.styledText(in: box, text: value, style: style)
            var edit = PDFEdit(page: draft.page, action: action)
            if let item = draft.original {
                edit = PDFEdit(page: draft.page, action: .comment(index: item.id, text: value))
                edit.textReplacement = action
                model.commitStyle(edit, page: draft.page, slot: item.id, retain: retain)
            } else {
                model.edit([edit])
            }
        } catch { model.error = String(describing: error) }
    }
}

private extension PDFInkColor {
    var swatch: Color { Color(red: r, green: g, blue: b) }
}

struct ViewerTextToolIcon: View {
    let style: ViewerTextFormat?

    private var font: Font {
        guard let style, !style.font.isEmpty else { return .system(size: 15, weight: .semibold) }
        return .custom(style.font, size: 15)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2).strokeBorder(.primary, lineWidth: 1.4)
            RoundedRectangle(cornerRadius: 2).fill(style?.paper?.swatch ?? .clear).padding(2)
            Text(verbatim: "T")
                .font(font)
                .foregroundStyle(style?.ink.swatch ?? .primary)
            Circle().fill(.primary).frame(width: 4, height: 4).offset(x: -9)
            Circle().fill(.primary).frame(width: 4, height: 4).offset(x: 9)
        }
        .frame(width: 19, height: 19)
        .frame(width: 23, height: 23)
        .accessibilityHidden(true)
    }
}

struct ViewerTextCanvas: View {
    let model: ViewerModel
    @Bindable var edit: ViewerTextEditing
    let size: CGSize
    let scale: CGFloat
    let scope: UUID
    @FocusState private var focused: Bool
    @State private var origin: (CGRect, [CGPoint])?

    private func drag(_ index: Int) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(scope)).onChanged { event in
            if origin == nil { origin = (edit.box, edit.points) }
            guard let (box, points) = origin else { return }
            let dx = event.translation.width / scale, dy = event.translation.height / scale
            if index >= 0, points.indices.contains(index), edit.points.indices.contains(index) {
                edit.points[index] = CGPoint(x: min(size.width, max(0, points[index].x + dx)),
                                             y: min(size.height, max(0, points[index].y + dy)))
                return
            }
            if index == -1 {
                edit.box = box.offsetBy(dx: min(size.width - box.maxX, max(-box.minX, dx)),
                                        dy: min(size.height - box.maxY, max(-box.minY, dy)))
            } else {
                edit.fit = false
                edit.box.size = CGSize(width: min(size.width - box.minX, max(16, box.width + dx)),
                                       height: min(size.height - box.minY, max(12, box.height + dy)))
            }
            if let last = points.last, !edit.points.isEmpty {
                edit.points[edit.points.count - 1] = CGPoint(
                    x: edit.box.minX + (last.x - box.minX) * edit.box.width / box.width,
                    y: edit.box.minY + (last.y - box.minY) * edit.box.height / box.height)
            }
        }.onEnded { _ in origin = nil }
    }

    private func handle(_ index: Int, _ point: CGPoint, _ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.white)
            .frame(width: 19, height: 19).background(.blue, in: Circle())
            .frame(width: 28, height: 28).contentShape(Rectangle()).gesture(drag(index))
            .position(x: point.x * scale, y: point.y * scale)
    }

    private var arrowHead: Path {
        var path = Path()
        guard edit.points.count >= 2, edit.format.ending != .none else { return path }
        let tip = edit.points[0]
        let dx = edit.points[1].x - tip.x, dy = edit.points[1].y - tip.y
        let length = hypot(dx, dy)
        guard length > 0.01 else { return path }
        let ratio = min(length, max(5, edit.format.width * 3.5)) / length
        func wing(_ side: CGFloat) -> CGPoint {
            CGPoint(x: (tip.x + ratio * (dx - dy * side)) * scale, y: (tip.y + ratio * (dy + dx * side)) * scale)
        }
        path.addLines([wing(-0.45), CGPoint(x: tip.x * scale, y: tip.y * scale), wing(0.45)])
        if edit.format.ending == .closed { path.closeSubpath() }
        return path
    }

    var body: some View {
        let format = edit.format
        let rect = edit.box.applying(CGAffineTransform(scaleX: scale, y: scale))
        let sideways = !edit.bodyMode && !format.rotation.isMultiple(of: 180)
        let font: Font = format.font.isEmpty ? .system(size: format.size * scale) :
            .custom(format.font, fixedSize: format.size * scale)
        ZStack {
            if let old = edit.draft, old.paragraph?.frame != nil {
                Rectangle().fill(.white).frame(width: old.frame.width * scale, height: old.frame.height * scale)
                    .position(x: old.frame.midX * scale, y: old.frame.midY * scale).allowsHitTesting(false)
            }
            if !edit.points.isEmpty {
                if format.ending == .closed { arrowHead.fill(format.edge.swatch.opacity(format.opacity)) }
                arrowHead.stroke(format.edge.swatch.opacity(format.opacity), lineWidth: max(0.5, format.width) * scale)
                Path { p in
                    p.addLines(edit.points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) })
                    if format.width > 0 { p.addRect(rect) }
                }.stroke(format.edge.swatch.opacity(format.opacity),
                         style: StrokeStyle(lineWidth: max(0.5, format.width) * scale, dash: format.dash.map { $0 * scale }))
            }
            Group {
                if edit.typing {
                    TextEditor(text: $edit.text).scrollContentBackground(.hidden).focused($focused)
                        .onAppear { focused = true }
                } else {
                    Text(verbatim: edit.text)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: format.alignment == "center" ? .center : format.alignment == "right" ? .trailing : .leading)
                        .contentShape(Rectangle()).onTapGesture(count: 2) { edit.typing = true }
                        .gesture(drag(-1))
                }
            }
            .font(font).foregroundStyle(format.ink.swatch)
            .multilineTextAlignment(format.alignment == "center" ? .center : format.alignment == "right" ? .trailing : .leading)
            .frame(width: sideways ? rect.height : rect.width,
                   height: max(sideways ? rect.width : rect.height, edit.typing ? format.size * scale * 1.25 + 16 : 0))
            .background(edit.bodyMode ? Color.white : format.paper?.swatch.opacity(format.paperAlpha) ?? .clear)
            .clipped().rotationEffect(.degrees(edit.bodyMode ? 0 : -Double(format.rotation)))
            .position(x: rect.midX, y: rect.midY)
            Rectangle().stroke(.blue, style: StrokeStyle(lineWidth: 1, dash: [4, 2]))
                .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
            handle(-1, edit.box.origin, "arrow.up.and.down.and.arrow.left.and.right")
            handle(-2, CGPoint(x: edit.box.maxX, y: edit.box.maxY), "arrow.up.left.and.arrow.down.right")
            ForEach(edit.points.indices, id: \.self) { index in
                handle(index, edit.points[index], "circle.fill")
            }
        }.disabled(model.operation)
    }
}

struct ViewerTextProperties: View {
    let model: ViewerModel
    @Bindable var edit: ViewerTextEditing
    let callout: Bool
    let close: () -> Void
    @State private var deleting = false

    private struct Change: Equatable {
        let page, slot: Int
        let text: String
        let format: ViewerTextFormat
    }

    private var pendingChange: Change? {
        guard !model.choosingSaveDestination, let draft = edit.draft, let original = draft.original, !edit.text.isEmpty,
              edit.text != (original.contents ?? "") || edit.format != draft.initial else { return nil }
        return Change(page: draft.page, slot: original.id, text: edit.text, format: edit.format)
    }

    #if os(macOS)
    private var families: [String] { NSFontManager.shared.availableFontFamilies.sorted() }
    private var family: String { NSFont(name: edit.format.font, size: 13)?.familyName ?? "" }
    private func faces(_ family: String) -> [(name: String, title: String)] {
        (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap { row in
            guard row.count > 1, let name = row[0] as? String, let title = row[1] as? String else { return nil }
            return (name, title)
        }
    }
    private func regularFace(_ family: String) -> String {
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: edit.format.size)?.fontName
            ?? faces(family).first?.name ?? ""
    }
    #else
    private var families: [String] { UIFont.familyNames.sorted() }
    private var family: String { UIFont(name: edit.format.font, size: 13)?.familyName ?? "" }
    private func faces(_ family: String) -> [(name: String, title: String)] {
        UIFont.fontNames(forFamilyName: family).map { name in
            let title = UIFont(name: name, size: 13)?.fontDescriptor.object(forKey: .face) as? String
            return (name, title ?? name)
        }
    }
    private func regularFace(_ family: String) -> String {
        let options = faces(family)
        return options.first { $0.title == "Regular" || $0.name == family }?.name ?? options.first?.name ?? ""
    }
    #endif

    private var title: LocalizedStringKey {
        if edit.bodyMode { return "Edit body text" }
        return callout ? "Callout Tool" : "Text Tool"
    }

    private func trait(_ bold: Bool) -> some View {
        #if os(macOS)
        let font = NSFont(name: edit.format.font, size: 13) ?? .systemFont(ofSize: 13)
        let mask: NSFontTraitMask = bold ? .boldFontMask : .italicFontMask
        let manager = NSFontManager.shared
        let selected = manager.traits(of: font).contains(mask)
        let face = selected ? manager.convert(font, toNotHaveTrait: mask) : manager.convert(font, toHaveTrait: mask)
        let name = face.fontName
        #else
        let font = UIFont(name: edit.format.font, size: 13) ?? .systemFont(ofSize: 13)
        let mask: UIFontDescriptor.SymbolicTraits = bold ? .traitBold : .traitItalic
        let traits = font.fontDescriptor.symbolicTraits
        let selected = traits.contains(mask)
        let descriptor = font.fontDescriptor.withSymbolicTraits(traits.symmetricDifference(mask))
        let name = descriptor.map { UIFont(descriptor: $0, size: 13).fontName } ?? font.fontName
        #endif
        return Button { edit.format.font = name } label: {
            Image(systemName: bold ? "bold" : "italic").foregroundStyle(selected ? Color.accentColor : .primary)
        }.disabled(name == font.fontName)
        .accessibilityLabel(bold ? Text("Bold") : Text("Italic"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var textTool: ViewerTool { callout ? .callout : .freeText }

    private func color(_ title: LocalizedStringKey, role: ViewerCustomColors.Role, _ binding: Binding<PDFInkColor>, presets: [Color]) -> some View {
        ReaderPDFColorChoices(role: role, title: title,
            selection: Binding(get: { binding.wrappedValue }, set: { if let value = $0 { binding.wrappedValue = value } }),
            defaultColor: .black, presets: presets)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Button {
                        if edit.draft == nil { close() }
                        else if edit.draft?.original != nil && !edit.typing { edit.save(model) }
                        else { edit.cancel() }
                    } label: {
                        Image(systemName: "xmark")
                    }.keyboardShortcut(.cancelAction).buttonStyle(.borderless).accessibilityLabel("Close Properties")
                }
                if let draft = edit.draft, edit.bodyMode || edit.typing || draft.original == nil {
                    HStack {
                        if edit.typing || draft.original == nil {
                            Button("Done") { edit.save(model) }.keyboardShortcut(.return, modifiers: .command)
                        }
                        if !edit.typing { Button("Edit") { edit.typing = true } }
                        Spacer()
                        if draft.paragraph?.frame != nil {
                            Button(role: .destructive) { deleting = true } label: { Image(systemName: "trash") }
                                .confirmationDialog("Delete?", isPresented: $deleting) {
                                    Button("Delete", role: .destructive) { edit.save(model, remove: true) }
                                }
                        }
                    }
                }
                Text("Sample").font(edit.format.font.isEmpty ? .system(size: edit.format.size) :
                    .custom(edit.format.font, fixedSize: edit.format.size))
                    .foregroundStyle(edit.format.ink.swatch).lineLimit(1).minimumScaleFactor(0.2)
                    .padding(5).background(edit.bodyMode ? Color.white : edit.format.paper?.swatch ?? .white)
                    .rotationEffect(.degrees(edit.bodyMode ? 0 : -Double(edit.format.rotation)))
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .background(.quaternary, in: .rect(cornerRadius: 8)).clipped()
                Picker("Font", selection: Binding(get: { family }, set: { edit.format.font = ($0.isEmpty ? "" : regularFace($0)) })) {
                    Text("System").tag("")
                    ForEach(families, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                if !family.isEmpty {
                    Picker("Typeface", selection: $edit.format.font) {
                        ForEach(faces(family), id: \.name) { Text(verbatim: $0.title).tag($0.name) }
                    }
                }
                Stepper(value: $edit.format.size, in: 4...144) { Text("Size \(Int(edit.format.size)) pt") }
                HStack { trait(true); trait(false) }
                color("Text Color", role: edit.bodyMode ? .bodyText : .text(textTool), $edit.format.ink, presets: [.red, .black, .blue, .green, .orange])
                if edit.bodyMode {
                    Picker("Alignment", selection: $edit.format.alignment) {
                        Image(systemName: "text.alignleft").tag("left")
                        Image(systemName: "text.aligncenter").tag("center")
                        Image(systemName: "text.alignright").tag("right")
                        Image(systemName: "text.justify").tag("justified")
                    }.pickerStyle(.segmented)
                } else {
                    ReaderPDFColorChoices(role: .paper(textTool), title: "Background Color", selection: $edit.format.paper,
                        defaultColor: .clear, presets: callout ? [.white, .gray, .green, .blue] : [.white, .gray, .yellow, .green],
                        allowsClear: true)
                    HStack {
                        Button("Left", systemImage: "rotate.left") { rotate(90) }
                        Button("Right", systemImage: "rotate.right") { rotate(270) }
                    }
                    if callout {
                        Divider()
                        color("Border Color", role: .border, $edit.format.edge, presets: [.red, .black, .blue, .green])
                        Text("Border Thickness").foregroundStyle(.secondary)
                        HStack {
                            Slider(value: $edit.format.width, in: 0...24, step: 0.5).accessibilityLabel("Border Thickness")
                            Text("\(edit.format.width, format: .number) pt").monospacedDigit()
                        }
                        ReaderPDFBorderStyles(selection: $edit.format.dash, dashed: [5, 3], dotted: [1, 2])
                        Picker("Arrowhead", selection: $edit.format.ending) {
                            Text("None").tag(PDFTextBoxStyle.Ending.none)
                            Text("Open Arrow").tag(PDFTextBoxStyle.Ending.open)
                            Text("Closed Arrow").tag(PDFTextBoxStyle.Ending.closed)
                        }
                        Text("Opacity")
                        Slider(value: $edit.format.opacity, in: 0...1)
                    }
                }
            }.padding(14)
        }.disabled(model.operation)
        .task(id: pendingChange) {
            guard let change = pendingChange else { return }
            do { try await Task.sleep(for: .milliseconds(edit.typing ? 750 : 380)) } catch { return }
            guard !Task.isCancelled, pendingChange == change else { return }
            edit.save(model, retain: true)
        }
    }

    private func rotate(_ angle: Int) {
        edit.format.rotation = (edit.format.rotation + angle) % 360
    }
}
