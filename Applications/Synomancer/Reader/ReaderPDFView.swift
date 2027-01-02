import EBookLayout
@_spi(PDFRendering) import class GraphicsCore.RasterPixels
@_spi(PDFText) import GraphicsCoreHB
import CoreTransferable
#if os(iOS)
import CoreText
#endif
@_spi(PDFRendering) import PDFCore
#if canImport(PDFViewer)
import PDFRenderer
@_spi(PDFRendering) import PDFViewer
#endif
import SwiftUI
import Translation
import UniformTypeIdentifiers
#if os(iOS)
import PencilKit
#endif

private struct ReaderPDFShare: Transferable {
    let filename: String
    let data: @MainActor @Sendable () async throws -> Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { item in
            try await item.data()
        }
        .suggestedFileName { $0.filename }
    }
}

private struct ReaderPDFMarkupStyle: Hashable {
    let kind: ReaderPDFMark.Kind
    let color: Color
}

private struct ReaderPDFMarkupPreview: TextRenderer {
    let style: ReaderPDFMarkupStyle?

    init(kind: ReaderPDFMark.Kind, color: Color) { style = .init(kind: kind, color: color) }
    init() { style = nil }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                let styles = run[ReaderPDFParagraphMarkupStyles.self]?.values ?? (style.map { [$0] } ?? [])
                for style in styles where style.kind == .highlight {
                    context.fill(Path(run.typographicBounds.rect), with: .color(style.color))
                }
            }
            for run in line {
                context.draw(run)
                let styles = run[ReaderPDFParagraphMarkupStyles.self]?.values ?? (style.map { [$0] } ?? [])
                for style in styles where style.kind != .highlight {
                    stroke(style, in: run.typographicBounds.rect, context: &context)
                }
            }
        }
    }

    private func stroke(_ style: ReaderPDFMarkupStyle, in bounds: CGRect, context: inout GraphicsContext) {
        let y = style.kind == .strikeOut ? bounds.midY : bounds.maxY - 1
        let path = Path { path in
            path.move(to: CGPoint(x: bounds.minX, y: y))
            if style.kind == .squiggly {
                for x in stride(from: bounds.minX + 1, to: bounds.maxX, by: 1) {
                    path.addLine(to: CGPoint(x: x, y: y + sin((x - bounds.minX) * .pi / 3)))
                }
            }
            path.addLine(to: CGPoint(x: bounds.maxX, y: y))
        }
        context.stroke(path, with: .color(style.color), lineWidth: 1.1)
    }
}

private struct ReaderPDFParagraphMarkupStyles: TextAttribute {
    let values: [ReaderPDFMarkupStyle]
}

private enum ReaderPDFAnnotationRow: Identifiable {
    case individual(ReaderPDFMark)
    case paragraph(page: String, contents: ReaderPDFAnnotations.MarkupParagraph, marks: [ReaderPDFMark])

    var id: String {
        switch self {
        case .individual(let mark): mark.id
        case .paragraph(let page, let contents, _): "paragraph:\(page):\(contents.offset)"
        }
    }

    var markIDs: Set<String> {
        switch self {
        case .individual(let mark): [mark.id]
        case .paragraph(_, _, let marks): Set(marks.map(\.id))
        }
    }
}

private struct ReaderPDFGroupedMarkupIcon: View {
    var body: some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: 18, y: 7))
                path.addQuadCurve(to: CGPoint(x: 21, y: 10), control: CGPoint(x: 21, y: 7))
                path.addLine(to: CGPoint(x: 21, y: 18))
                path.addQuadCurve(to: CGPoint(x: 18, y: 21), control: CGPoint(x: 21, y: 21))
                path.addLine(to: CGPoint(x: 9, y: 21))
                path.addQuadCurve(to: CGPoint(x: 6, y: 18), control: CGPoint(x: 6, y: 21))
            }
            .stroke(.primary, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(.primary, lineWidth: 1.35)
                .frame(width: 16, height: 16)
                .overlay {
                    Text(verbatim: "A").font(.system(size: 12, weight: .medium))
                }
                .offset(x: -1, y: -1)
        }
        .frame(width: 23, height: 23)
    }
}

private struct ReaderPDFAnnotationStatusButton: View {
    let completed: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    var body: some View {
        let highlighted = hovered && enabled
        let color: Color = completed ? .green : highlighted ? .primary : .secondary
        let shape = RoundedRectangle(cornerRadius: 4)
        let actionLabel: LocalizedStringKey = completed ? "Mark as Incomplete" : "Mark as Completed"
        let stateLabel: LocalizedStringKey = completed ? "Completed" : "Incomplete"
        Button(action: action) {
            Text("COMPLETED")
                .font(.caption2.weight(.medium))
                .tracking(0.5)
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(highlighted ? color.opacity(0.12) : .clear, in: shape)
                .overlay { shape.strokeBorder(color.opacity(completed || highlighted ? 0.85 : 0.55)) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(actionLabel)
        .accessibilityLabel(Text(actionLabel))
        .accessibilityValue(Text(stateLabel))
        .accessibilityIdentifier("ReaderPDFAnnotationStatus")
    }
}

private struct ReaderPDFNoteIcon: View {
    let color: Color

    var body: some View {
        Canvas { graphics, size in
            let artwork = ReaderPDFAnnotations.noteIcon(in: CGRect(origin: .zero, size: size),
                                                         fill: graphics.pdfToolColor(color))
            graphics.drawPDFTool(artwork, size: size, yUp: true)
        }
    }
}

private struct ReaderPDFAnnotationThumbnail: View {
    let mark: ReaderPDFMark
    let page: PDFPage
    let authored: ReaderPDFAnnotations.AuthoredStamp?
    @State private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 220, maxHeight: 76)
                    .padding(8)
                    .background(.background, in: .rect(cornerRadius: 6))
                    .accessibilityLabel(mark.kind.name)
            } else {
                Text(mark.kind.name)
            }
        }
        .onChange(of: mark, initial: true) {
            thumbnail = ReaderPDFAnnotations.annotationPreview(for: mark, on: page, authored: authored, maximumSide: 440)
        }
    }
}

private struct ReaderPDFMarkupLine: Shape {
    let wavy: Bool

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            if wavy {
                let waves = max(1, Int((rect.width / 10).rounded()))
                let steps = waves * 8
                for step in 1...steps {
                    let progress = CGFloat(step) / CGFloat(steps)
                    path.addLine(to: CGPoint(x: rect.minX + rect.width * progress,
                                             y: rect.midY + rect.height * 0.3 * sin(progress * CGFloat(waves) * 2 * .pi)))
                }
            } else {
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

private struct ReaderPDFMarkupIcon: View {
    let kind: ReaderPDFMark.Kind
    var color: Color?

    var body: some View {
        ZStack {
            if kind == .highlight {
                RoundedRectangle(cornerRadius: 3).fill(color ?? .primary.opacity(0.8)).frame(width: 20, height: 20)
            }
            Text(verbatim: "A")
                .font(.system(size: 18, weight: .medium))
                #if os(macOS)
                .foregroundStyle(kind == .highlight ? Color(nsColor: .windowBackgroundColor) : .primary)
                #else
                .foregroundStyle(kind == .highlight ? Color(uiColor: .systemBackground) : .primary)
                #endif
            if kind != .highlight {
                ReaderPDFMarkupLine(wavy: kind == .squiggly)
                    .stroke(color ?? .primary, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .frame(width: 19, height: 5)
                    .offset(y: kind == .strikeOut ? -0.8 : 9.5)
            }
        }
        .frame(width: 23, height: 23)
        .accessibilityHidden(true)
    }
}

private struct ReaderPDFTextToolIcon: View {
    var style: ReaderPDFTextStyle?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2).strokeBorder(.primary, lineWidth: 1.4)
            RoundedRectangle(cornerRadius: 2).fill(style?.background?.swiftUI ?? .clear).padding(2)
            Text(verbatim: "T")
                .font(style?.fontName.map { .custom($0, size: 15) } ?? .system(size: 15, weight: .semibold))
                .foregroundStyle(style?.foreground?.swiftUI ?? .primary)
            Circle().fill(.primary).frame(width: 4, height: 4).offset(x: -9)
            Circle().fill(.primary).frame(width: 4, height: 4).offset(x: 9)
        }
        .frame(width: 19, height: 19)
        .frame(width: 23, height: 23)
        .accessibilityHidden(true)
    }
}

private enum ReaderPDFPropertyChange {
    case text(ReaderPDFTextStyle)
    case callout(ReaderPDFCallout, ReaderPDFTextStyle)
    case shape(ReaderPDFMark.Kind, ReaderPDFShapeStyle)
    case pen(ReaderPDFPenStyle)
    case markup(ReaderPDFMark.Kind, ReaderPDFAnnotationStyle.Color?)
    case note(ReaderPDFNoteStyle)
    case signatureColor(ReaderPDFAnnotationStyle.Color)

    func applying(to mark: ReaderPDFMark) -> ReaderPDFMark {
        var updated = mark
        switch self {
        case .text(let style) where mark.kind == .textBox || mark.isInlineNote:
            updated.textStyle = style
        case .callout(let geometry, let style) where mark.callout != nil:
            updated.callout = geometry
            updated.textStyle = style
        case .shape(let kind, let style) where mark.kind.isShape:
            updated.kind = kind
            updated.shapeStyle = style
        case .pen(let style) where mark.kind == .ink:
            updated.penStyle = style
        case .markup(let kind, let color) where mark.kind.isTextMarkup:
            updated.kind = kind
            updated.markupColor = color
        case .note(let style) where mark.isStickyNote:
            updated.noteStyle = style
        case .signatureColor(let color) where mark.isHandwrittenSignature:
            updated.signatureColor = color
        default:
            break
        }
        return updated
    }
}

enum ReaderPDFSigningDateFormat: CaseIterable, Hashable {
    case long, numeric, iso8601

    func string(for date: Date) -> String {
        switch self {
        case .long: date.formatted(date: .long, time: .omitted)
        case .numeric: date.formatted(date: .numeric, time: .omitted)
        case .iso8601: date.formatted(Date.ISO8601FormatStyle(dateSeparator: .dash, timeZone: .current).year().month().day())
        }
    }
}

struct ReaderPDFTextProperties: View {
    @Binding var style: ReaderPDFTextStyle
    var textRole: ReaderPDFColorChoices.Role = .text
    var bodyAlignment: Binding<ReaderPDFBodyText.Alignment>?
    var allowsRotation = true
    var showsPreview = true
    var showsBackground = true
    var dateFormat: Binding<ReaderPDFSigningDateFormat>?

    #if os(macOS)
    private var fonts: NSFontManager { .shared }
    private var font: NSFont {
        ReaderPDFAnnotations.annotationFont(style.fontName, size: style.size) ?? .systemFont(ofSize: style.size)
    }

    private var family: String { font.familyName ?? "" }
    private var faces: [FontFace] {
        (fonts.availableMembers(ofFontFamily: family) ?? []).compactMap { row in
            guard row.count > 1, let name = row[0] as? String, let title = row[1] as? String else { return nil }
            return FontFace(id: name, title: title)
        }
    }

    private var fontFamilies: [String] { fonts.availableFontFamilies }
    private func defaultFace(_ family: String) -> String? {
        fonts.font(withFamily: family, traits: [], weight: 5, size: style.size)?.fontName
            ?? fonts.availableMembers(ofFontFamily: family)?.first?.first as? String
    }
    #else
    private var font: UIFont {
        ReaderPDFAnnotations.annotationFont(style.fontName, size: style.size) ?? .systemFont(ofSize: style.size)
    }

    private var family: String {
        if font.familyName == UIFont.systemFont(ofSize: style.size).familyName {
            return "SF Pro"
        }
        if let face = ReaderPDFAnnotations.hannotateFont(style.fontName, size: style.size) {
            let name = CTFontCopyPostScriptName(face) as String
            return name.hasPrefix("HannotateTC") ? "Hannotate TC" : "Hannotate SC"
        }
        return font.familyName
    }

    private var faces: [FontFace] {
        faces(in: family)
    }

    private var fontFamilies: [String] {
        var families = UIFont.familyNames.filter { !ReaderPDFAnnotations.isHannotate($0) }
        if !families.contains("SF Pro") { families.append("SF Pro") }
        families += ["Hannotate SC", "Hannotate TC"].filter { !faces(in: $0).isEmpty }
        return families.sorted()
    }

    private func faces(in family: String) -> [FontFace] {
        if family == "SF Pro" {
            return HBSystemFontWeight.allCases.map {
                FontFace(id: $0.fontName, title: $0.rawValue)
            }
        }
        if family == "Hannotate SC" || family == "Hannotate TC" {
            let prefix = family.replacingOccurrences(of: " ", with: "") + "-"
            return ReaderPDFAnnotations.hannotateFaces.filter { $0.name.hasPrefix(prefix) }.map {
                FontFace(id: $0.name, title: $0.name.hasSuffix("W7") ? String(appLocalized: "Bold") : String(appLocalized: "Regular"))
            }
        }
        return UIFont.fontNames(forFamilyName: family).map { name in
            let typeface = UIFont(name: name, size: style.size)?.fontDescriptor.object(forKey: .face) as? String
            return .init(id: name, title: typeface ?? name)
        }
    }

    private func defaultFace(_ family: String) -> String? {
        let options = faces(in: family)
        return options.first { $0.title == "Regular" || $0.title == String(appLocalized: "Regular") }?.id
            ?? UIFont(name: family, size: style.size)?.fontName ?? options.first?.id
    }
    #endif

    var body: some View {
        if showsPreview {
            if let dateFormat {
                TimelineView(.everyMinute) { context in
                    textPreview(Text(verbatim: dateFormat.wrappedValue.string(for: context.date)))
                }
            } else {
                textPreview(Text("Sample"))
            }
        }
        let families = fontFamilies
        let currentFamily = family.hasPrefix(".") && families.contains("SF Pro") ? "SF Pro" : family
        Picker("Font", selection: Binding(get: { currentFamily }, set: { selected in
            if let face = defaultFace(selected) { style.fontName = face }
        })) {
            if !families.contains(currentFamily) {
                Text(verbatim: currentFamily.hasPrefix(".") ? "SF Pro" : currentFamily).tag(currentFamily).disabled(true)
            }
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }
        HStack(spacing: 10) {
            let selected = selectedFace() ?? font.fontName
            let available = faces
            if !available.isEmpty {
                Picker("Font Weight", selection: Binding(get: { selected }, set: { style.fontName = $0 })) {
                    ForEach(available) { face in Text(face.title).tag(face.id) }
                    if !available.contains(where: { $0.id == selected }) {
                        Text("Unavailable").tag(selected)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("Font Weight")
                Spacer(minLength: 0)
            }
            Stepper(value: $style.size, in: 4...144) {
                Text("\(Int(style.size)) pt")
            }
            .accessibilityLabel("Size  \(Int(style.size)) pt")
            .fixedSize(horizontal: true, vertical: false)
        }
        HStack {
            #if os(macOS)
            traitButton("Bold", symbol: "bold", modifier: .boldFontMask)
            traitButton("Italic", symbol: "italic", modifier: .italicFontMask)
            #else
            traitButton("Bold", symbol: "bold", modifier: .traitBold)
            traitButton("Italic", symbol: "italic", modifier: .traitItalic)
            #endif
            if let bodyAlignment {
                Spacer(minLength: 4)
                alignmentButton(.left, title: "Align Left", symbol: "text.alignleft", alignment: bodyAlignment)
                alignmentButton(.center, title: "Align Center", symbol: "text.aligncenter", alignment: bodyAlignment)
                alignmentButton(.right, title: "Align Right", symbol: "text.alignright", alignment: bodyAlignment)
                alignmentButton(.justified, title: "Justify", symbol: "text.justify", alignment: bodyAlignment)
            }
        }
        ReaderPDFColorChoices(role: textRole, title: "Text Color", selection: $style.foreground,
                              defaultColor: .black, presets: [.red, .black, .blue, .green, .orange])
        if bodyAlignment == nil && showsBackground {
            ReaderPDFColorChoices(role: .textBackground, title: "Background Color", selection: $style.background,
                                  defaultColor: .clear, presets: [.white, .gray, .yellow, .green], allowsClear: true)
            if let dateFormat {
                TimelineView(.everyMinute) { context in
                    Picker("Format", selection: dateFormat) {
                        ForEach(ReaderPDFSigningDateFormat.allCases, id: \.self) { format in
                            Text(verbatim: format.string(for: context.date)).tag(format)
                        }
                    }
                }
            }
            if allowsRotation {
                HStack {
                    Button("Left", systemImage: "rotate.left") { style.rotation = (style.rotation + 90) % 360 }
                    Button("Right", systemImage: "rotate.right") { style.rotation = (style.rotation + 270) % 360 }
                }
            }
        }
    }

    private func textPreview(_ text: Text) -> some View {
        text
            .font(annotationPreviewFont)
            .foregroundStyle(style.foreground?.swiftUI ?? .black)
            .padding(5)
            .background { Color.white.overlay(style.background?.swiftUI ?? .clear) }
            .rotationEffect(.degrees(-Double(style.rotation)))
            .frame(maxWidth: .infinity, minHeight: 90)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .clipped()
    }

    private func alignmentButton(_ value: ReaderPDFBodyText.Alignment, title: LocalizedStringKey, symbol: String,
                                 alignment: Binding<ReaderPDFBodyText.Alignment>) -> some View {
        Button(title, systemImage: symbol) { alignment.wrappedValue = value }
            .labelStyle(.iconOnly)
            .accessibilityAddTraits(alignment.wrappedValue == value ? .isSelected : [])
    }

    private var annotationPreviewFont: Font {
        #if os(iOS)
        if let font = ReaderPDFAnnotations.hannotateFont(style.fontName, size: style.size) { return Font(font) }
        #endif
        return Font(font)
    }

    private func selectedFace() -> String? {
        #if os(iOS)
        if family == "SF Pro" {
            if let name = style.fontName, HBSystemFontWeight(fontName: name) != nil { return name }
            let nativeName = font.fontName
            return HBSystemFontWeight.allCases.first {
                UIFont.systemFont(ofSize: style.size, weight: .init(rawValue: $0.coreTextWeight)).fontName == nativeName
            }?.fontName ?? HBSystemFontWeight.regular.fontName
        }
        if let name = style.fontName, ReaderPDFAnnotations.isHannotate(name) {
            return ReaderPDFAnnotations.hannotateFont(name, size: style.size)
                .map { CTFontCopyPostScriptName($0) as String } ?? name
        }
        #endif
        return nil
    }

    private struct FontFace: Identifiable {
        let id: String
        let title: String
    }

    #if os(macOS)
    private func traitButton(_ title: LocalizedStringKey, symbol: String, modifier: NSFontTraitMask) -> some View {
        let active = fonts.traits(of: font).contains(modifier)
        return Button(title, systemImage: symbol) {
            let adjusted = active ? fonts.convert(font, toNotHaveTrait: modifier) : fonts.convert(font, toHaveTrait: modifier)
            if adjusted.fontName != font.fontName { style.fontName = adjusted.fontName }
        }
        .labelStyle(.iconOnly)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    #else
    private func traitButton(_ title: LocalizedStringKey, symbol: String, modifier: UIFontDescriptor.SymbolicTraits) -> some View {
        let traits = font.fontDescriptor.symbolicTraits
        let active = traits.contains(modifier)
        return Button(title, systemImage: symbol) {
            if family == "SF Pro", modifier == .traitBold, !traits.contains(.traitItalic) {
                style.fontName = (active ? HBSystemFontWeight.regular : .bold).fontName
                return
            }
            let requested = active ? traits.subtracting(modifier) : traits.union(modifier)
            if let descriptor = font.fontDescriptor.withSymbolicTraits(requested) {
                style.fontName = UIFont(descriptor: descriptor, size: style.size).fontName
            }
        }
        .labelStyle(.iconOnly)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    #endif
}

private extension ReaderPDFAnnotationStyle.Color {
    init?(_ color: Color) {
        #if os(macOS)
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        self.init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: rgb.alphaComponent)
        #else
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let values = UIColor(color).cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              values.count == 4 else { return nil }
        self.init(red: values[0], green: values[1], blue: values[2], alpha: values[3])
        #endif
    }

    var swiftUI: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
}

// Custom colors belong to this reader and tool, independent of the active annotation.
@Observable private final class ReaderPDFCustomColors {
    var values: [ReaderPDFColorChoices.Role: ReaderPDFAnnotationStyle.Color] = [:]
}

struct ReaderPDFColorChoices: View {
    enum Role: Hashable {
        case markup(ReaderPDFMark.Kind), stroke(ReaderPDFDrawingTool), fill(ReaderPDFDrawingTool)
        case bodyText, text, textBackground, calloutText, calloutBorder, calloutBackground
        case signature, pen, note
    }

    let role: Role
    @Environment(ReaderPDFCustomColors.self) private var palette
    let title: LocalizedStringKey
    @Binding var selection: ReaderPDFAnnotationStyle.Color?
    let defaultColor: Color
    let presets: [Color]
    var presetLabels: [LocalizedStringKey] = []
    var allowsClear = false
    var swatchColor: ((ReaderPDFAnnotationStyle.Color?) -> Color)?
    @State private var activeRole: Role?

    private var isCustomColorSelected: Bool {
        activeRole == role && selection != nil && selection == palette.values[role]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if allowsClear {
                    Button {
                        activeRole = nil
                        selection = nil
                    } label: { Image(systemName: "nosign") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("No Background")
                    .accessibilityAddTraits(selection == nil ? .isSelected : [])
                }
                ForEach(presets.indices, id: \.self) { index in
                    let color = presets[index]
                    let label = presetLabels.indices.contains(index) ? presetLabels[index] : LocalizedStringKey(color.description)
                    let value = ReaderPDFAnnotationStyle.Color(color)
                    let isDefault = swatchColor != nil && selection == nil
                        && value == ReaderPDFAnnotationStyle.Color(defaultColor)
                    let selected = !isCustomColorSelected && (value == selection || isDefault)
                    Button {
                        activeRole = nil
                        selection = value
                    } label: {
                        Circle().fill(swatchColor?(value) ?? color)
                            .frame(width: 15, height: 15)
                            .padding(3)
                            .overlay {
                                Circle().strokeBorder(selected ? Color.accentColor : .clear)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .help(label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                customColorControls
            }
        }
    }

    private var customColorControls: some View {
        let saved = palette.values[role] ?? ReaderPDFAnnotationStyle.Color(defaultColor == .clear ? .white : defaultColor)
        let define: @MainActor @Sendable (Color) -> Void = { color in
            guard let value = ReaderPDFAnnotationStyle.Color(color), value.isValid else { return }
            let apply = isCustomColorSelected
            palette.values[role] = value
            if apply { selection = value }
        }
        return HStack(spacing: 3) {
            Button {
                guard let saved else { return }
                palette.values[role] = saved
                activeRole = role
                selection = saved
            } label: {
                Circle().fill(swatchColor?(saved) ?? saved?.swiftUI ?? defaultColor)
                    .frame(width: 15, height: 15)
                    .padding(3)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Use Custom Color")
            .accessibilityAddTraits(isCustomColorSelected ? .isSelected : [])
            .help("Use Custom Color")

            Group {
                #if os(macOS)
                ReaderPDFColorWheel(color: saved?.swiftUI ?? defaultColor, onChange: define)
                #else
                ColorPicker("Choose Custom Color", selection: Binding(
                    get: { saved?.swiftUI ?? defaultColor }, set: define
                )).labelsHidden().opacity(0.02)
                #endif
            }
            .id(role)
            .frame(width: 21, height: 21)
            .overlay {
                Circle()
                    .fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                                          center: .center))
                    .frame(width: 15, height: 15)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .help("Choose Custom Color")
        }
        .padding(2)
        .background(.quaternary, in: .rect(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isCustomColorSelected ? Color.accentColor : Color.secondary.opacity(0.25))
                .allowsHitTesting(false)
        }
    }
}

#if os(macOS)
/// Keep the visual selection in the scrolling document. SwiftUI retains
/// the gesture targets, but scrolling never waits for a SwiftUI layout pass.
private struct ReaderPDFSelectionOutline: NSViewRepresentable {
    struct Handle: Equatable {
        let point: CGPoint
        var round = false
    }

    struct Geometry: Equatable {
        var boxes: [CGRect]
        var handles: [Handle] = []
        var markup = false
        var handleSize: CGFloat = 9
        var solidBoxes: [CGRect] = []
        var blueOutline = false
    }

    let pdfView: PDFView
    let geometry: @MainActor () -> Geometry

    final class Outline: ReaderPDFRasterOverlay {
        var geometry = Geometry(boxes: [])

        override func renderOverlay() {
            let blue = ReaderPDFAnnotations.components(NSColor.systemBlue)
                ?? .init(red: 0.05, green: 0.46, blue: 0.98, alpha: 1)
            let accent = geometry.blueOutline ? blue : ReaderPDFAnnotations.components(NSColor.controlAccentColor) ?? blue
            let artwork = ReaderPDFToolArtwork.selectionOutline(boxes: geometry.boxes, solid: geometry.solidBoxes,
                handles: geometry.handles.map { ($0.point, $0.round) }, handleSize: geometry.handleSize,
                markup: geometry.markup, accent: accent, blue: blue)
            present((try? artwork.raster(in: bounds, scale: rasterScale)).map { [$0] } ?? [])
        }
    }

    func makeCoordinator() -> Outline { Outline(frame: .zero) }
    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        let outline = context.coordinator
        guard let host = pdfView.documentView else { outline.removeFromSuperview(); return }
        // Compute and convert in one pass. A cached viewport rect may already
        // be obsolete by the time SwiftUI calls updateNSView.
        var shape = geometry()
        var area = (shape.boxes + shape.solidBoxes).reduce(CGRect.null) { $0.union($1) }
        for handle in shape.handles { area = area.union(CGRect(origin: handle.point, size: .zero)) }
        guard !area.isNull else { outline.removeFromSuperview(); return }
        area = area.insetBy(dx: -6, dy: -6)
        var viewport = area
        if !pdfView.isFlipped { viewport.origin.y = pdfView.bounds.height - area.maxY }
        let frame = host.convert(viewport, from: pdfView).standardized
        shape.boxes = shape.boxes.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) }
        shape.solidBoxes = shape.solidBoxes.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) }
        shape.handles = shape.handles.map {
            Handle(point: CGPoint(x: $0.point.x - area.minX, y: $0.point.y - area.minY), round: $0.round)
        }
        if outline.superview !== host {
            outline.removeFromSuperview()
            outline.wantsLayer = true
            host.addSubview(outline, positioned: .above, relativeTo: nil)
            outline.layer?.zPosition = 3
        }
        if outline.frame != frame { outline.frame = frame }
        let sizeChanged = outline.bounds.size != area.size
        if sizeChanged { outline.bounds = CGRect(origin: .zero, size: area.size) }
        if sizeChanged || outline.geometry != shape {
            outline.geometry = shape
            outline.invalidateRaster()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Outline) {
        coordinator.removeFromSuperview()
    }
}

private struct ReaderPDFColorWheel: NSViewRepresentable {
    let color: Color
    let onChange: @MainActor @Sendable (Color) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.openPanel(_:)))
        button.isBordered = false
        button.setAccessibilityLabel(String(appLocalized: "Choose Custom Color"))
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onChange = onChange
        let color = NSColor(color)
        if context.coordinator.well.color != color { context.coordinator.well.color = color }
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) {
        coordinator.well.deactivate()
    }

    @MainActor final class Coordinator: NSObject {
        let well = NSColorWell()
        var onChange: (@MainActor @Sendable (Color) -> Void)?

        override init() {
            super.init()
            well.supportsAlpha = true
            well.isContinuous = true
            well.target = self
            well.action = #selector(changeColor(_:))
        }

        @objc func openPanel(_ button: NSButton) {
            well.activate(true)
            NSColorPanel.shared.makeKeyAndOrderFront(button)
        }

        @objc private func changeColor(_ sender: NSColorWell) {
            onChange?(Color(nsColor: sender.color))
        }
    }
}
#endif

// Only overlay bodies observe per-frame geometry. The PDF host needs to
// relayout when the scroll rail appears or disappears, not as its thumb moves.
@MainActor @Observable
private final class ReaderPDFScrollGeometry {
    var metrics: PDFScrollMetrics? {
        didSet {
            if (metrics == nil) != (oldValue == nil) { hasMetrics = metrics != nil }
        }
    }
    private(set) var hasMetrics = false
    var corners: [Int: CGRect] = [:]
    #if os(macOS)
    var selectedLinkFrame: CGRect?
    #elseif os(iOS)
    var selectedAnnotationFrame: CGRect?
    var inlineTextFrame: CGRect?
    #endif
}

private struct ReaderPDFScrollOverlay<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

#if os(macOS)
// A fresh focused closure invalidates the app command graph. Publish only
// when the print target or its availability changes, not on viewport updates.
private struct ReaderPDFPrintFocus: View, Equatable {
    let owner: UUID
    let document: ObjectIdentifier?
    let action: ReaderPrintKey.Value?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.document == rhs.document && (lhs.action == nil) == (rhs.action == nil)
    }

    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .focusedSceneValue(\.readerPrint, action)
    }
}
#endif

struct ReaderPDFView: View {
    let file: URL
    let book: ReaderBook
    let jump: ReaderBookmark?
    let library: ReaderLibrary
    let onLocation: (ReaderLocation, Bool, Bool) -> Void
    var initialLocation: ReaderLocation? = nil
    var bookmarkPanel: ReaderBookmarkPanel? = nil
    var readingLease: ReaderReadingLease? = nil
    var resumeRequest: ReaderPositionRequest? = nil
    var onPositionRestored: ((ReaderLocation) -> Void)? = nil
    var onResume: ((UUID, ReaderLocation?, Bool) -> Void)? = nil
    var onAddBookmark: ((ReaderLocation, String?, Bool) -> Void)? = nil
    var readOnly = false
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerBookToolbar) private var bookToolbar
    @Environment(\.readerReadingPositionWriter) private var positionWriter
    @Environment(\.readerAINoteCitationRequest) private var noteCitationRequest
    @Environment(\.saveReaderNoteExcerpt) private var saveReaderNoteExcerpt
    @Environment(\.readerControls) private var controls
    @Environment(\.openURL) private var openURL
    @Environment(\.readerPDFRevisionWrites) private var revisionWrites
    #if os(iOS)
    @Environment(\.readerTabBar) private var tabBar
    #endif
    @Environment(\.readerPDFPane) private var pane
    @Environment(\.readerPDFComparisonMenu) private var comparisonMenu
    #if os(macOS)
    @Environment(\.readerPDFSplitOptions) private var splitOptions
    @Environment(\.readerPDFUsesSharedToolbar) private var usesSharedToolbar
    #endif
    @State private var navigationInput = ReaderPDFNavigationInput()
    @State private var reportedPageID: String?
    @State private var preferredPageLocation: ReaderLocation?
    @State private var pendingBookmarkJump: ReaderBookmark?
    @State private var completedResume: UUID?
    // Activation can reoffer a request that already has a native restore and a jump origin.
    @State private var startedBookmark: AvailablePageRequest<String>?
    @State private var startedResume: AvailablePageRequest<UUID>?
    @State private var revisionLoad: UUID?
    @State private var revisionRetry = UUID()
    @State private var displayedAnnotationVersion: Int?
    @State private var displayedOriginalDrawingAdoption = false
    @State private var displayedOriginalInkAdoption = false
    @State private var displayedOriginalGeometryAdoption = false
    @State private var handledNoteCitation: UUID?
    @State private var pdfView = ReaderPDFNavigationView(frame: .zero)
    #if os(iOS)
    @State private var pencilOverlay = ReaderPDFPencilOverlay()
    #endif
    @State private var document: PDFDocument?
    @State private var loadFailed = false
    @State private var waitingForFirstFrame = false
    @State private var retryOpening: (() -> Void)?
    @State private var chapterTitles: ReaderPDFChapterTitles?
    @State private var pageIndex = 0
    @State private var scrollGeometry = ReaderPDFScrollGeometry()
    #if os(macOS)
    @State private var menuResize: GridResizeRequest?
    @AppStorage("reader.pdf.gridShowsPageSize") private var gridShowsPageSize = false
    @AppStorage("reader.pdf.pinsToolbar") private var pinsToolbar = true
    #endif
    #if os(macOS)
    @AppStorage("reader.pdf.theme") private var readerTheme = "system"
    @State private var pdfSidebarInsets = PDFSidebarInsets()
    @AppStorage("reader.pdf.toolbarPosition") private var toolbarPosition: ReaderPDFToolbarPosition = .top
    @State private var sidebarPlacement = PDFSidebarPlacement()
    @State private var revisionPreview: (id: UUID, image: CGImage)?
    @State private var finishRevisionPreview: Task<Void, Never>?
    #endif
    @AppStorage("reader.pdf.showsFirstPageAlone") private var showsFirstPageAlone = false
    @State private var password = ""
    @State private var locked = false
    @State private var invalidPassword = false
    @State private var protection: ReaderPDFEditing.Protection?
    @State private var query = ""
    @State private var pendingJump: PendingJump?
    @State private var selectedSearchPage: Int?
    @FocusState private var searchFocused: Bool
    @FocusState private var thumbnailPanelFocused: Bool
    #if os(iOS)
    @State private var searchFocusRequest = 0
    #endif
    @State private var matchSearchCase = false
    @State private var matchWholeWords = false
    @State private var searchHistory: [String] = []
    @State private var pendingSearchTerm: String?
    @State private var commandOwner = UUID()
    @Environment(\.readerPDFTabID) private var tabID
    @Environment(\.readerSavedPDF) private var savedPDF
    #if os(macOS)
    @Environment(\.readerPDFSaveAsState) private var saveAsState
    @State private var pendingSavedPanels: SavedPanels?
    @State private var pdfSaveRequest: PDFSaveRequest?
    @State private var savingFile = false
    @State private var pdfChangeNumber = 0
    @State private var savedPDFChangeNumber = 0
    @State private var formModified = false
    #endif
    @State private var matches: [PDFSelection] = []
    @State private var boundarySearch: Task<Void, Never>?
    @State private var isSearching = false
    @State private var textIndex = ReaderSearchSession()
    @State private var localSidebarSection: ReaderSidebarSection?
    @State private var zoomScale: CGFloat?
    private var zoomPercentage: Int? { zoomScale.map { Int(($0 * 100).rounded()) } }

    private var sidebarSection: ReaderSidebarSection? {
        get {
            #if os(macOS)
            if let splitOptions { return splitOptions.navigationSection.wrappedValue }
            #endif
            return localSidebarSection
        }
        nonmutating set {
            #if os(macOS)
            if let splitOptions {
                splitOptions.navigationSection.wrappedValue = newValue
                return
            }
            #endif
            localSidebarSection = newValue
        }
    }
    #if os(macOS)
    @State private var showsAI = false
    @State private var pdfPropertiesHeight: CGFloat = 0
    @State private var lastNavigationSection: ReaderSidebarSection = .contents
    @State private var showingZoomOptions = false
    @State private var customZoom = ""
    @State private var pansPDF = false
    @State private var panZoom = ReaderPDFPanZoomPanel()
    #endif
    @State private var outlineDestination: OutlineDestination?
    @State private var outlinePreview: ReaderOutlinePreview?
    @State private var removedOriginalAnnotations = false
    @State private var expandedOutlinePaths: Set<[Int]> = []
    @State private var selectedOutlinePath: [Int]?
    @FocusState private var focusedOutlinePath: [Int]?
    @State private var outlineTitleEdit: OutlineTitleEdit?
    @State private var outlineTitleFingerprint: String?
    @State private var tools = ToolMode.read
    @State private var showingPageJump = false
    @State private var jumpHistory = ReaderPDFJumpHistory()
    #if os(macOS)
    @State private var mode: PDFDisplayMode = .singlePageContinuous
    #else
    @State private var mode: PDFDisplayMode = ReaderPresentation.usesFullReader ? .singlePage : .singlePageContinuous
    #endif
    @State private var restoring = false
    @State private var marks: [ReaderPDFMark] = []
    @State private var annotationParagraphs: [Int: [ReaderPDFAnnotations.MarkupParagraph]] = [:]
    @State private var renderedMarks: [String: PDFAnnotation] = [:]
    @State private var authoredStamps: [String: ReaderPDFAnnotations.AuthoredStamp] = [:]
    @State private var originalTextFonts: [String: String] = [:]
    @State private var originalReviewStates: [String: ReaderPDFAnnotations.Review] = [:]
    @State private var originalReviewReplies: Set<String> = []
    @State private var snapshotAnnotations: [String: PDFAnnotation] = [:]
    @State private var pendingSnapshotAnnotations: Set<String> = []
    @State private var committedWhileWaiting: [ReaderPDFMark] = []
    @State private var annotationLoad = UUID()
    @State private var showingNote = false
    @State private var noteText = ""
    @State private var noteToEdit: ReaderPDFMark?
    @State private var textBoxDraft: ReaderPDFMark?
    @FocusState private var textEditorFocused: Bool
    @State private var textStyle = ReaderPDFTextStyle()
    @State private var shapeStyle = ReaderPDFShapeStyle()
    @State private var calloutTextDefaults = ReaderPDFTextStyle(fontName: "Helvetica", size: 12, foreground: .init(red: 1, green: 0, blue: 0, alpha: 1))
    @State private var calloutDefaults = ReaderPDFCallout(tip: .zero, knee: .zero, attachment: .zero, width: 3, ending: .closedArrow)
    @State private var penStyle = ReaderPDFPenStyle()
    @State private var pendingAnnotationStyles: [String: ReaderPDFPropertyChange] = [:]
    @State private var savingAnnotationStyles: [String: ReaderPDFPropertyChange] = [:]
    @State private var annotationStyleWrite: Task<Void, Never>?
    @State private var pendingGeometryEdit: ReaderPDFMarkEdit?
    #if os(macOS)
    @State private var showsTextProperties = false
    @GestureState private var textDragOffset: CGSize = .zero
    @State private var shapeTool: ReaderPDFDrawingTool?
    @State private var showsPenProperties = false
    @State private var showsNoteProperties = false
    @State private var stickyNoteDraft: ReaderPDFMark?
    @State private var stickyNoteAnchor: CGPoint?
    @FocusState private var stickyNoteFocused: Bool
    @State private var focusesNewStickyNote = false
    @State private var styledMarkID: String?
    @State private var drawingPreview: ReaderPDFMark?
    @State private var editsBodyText = false
    @State private var pageContentTool: PageContentTool?
    @State private var pageContentRegions: [ReaderPDFPageContent.Region] = []
    @State private var pageContentDrag: CGRect?
    @State private var pageImageSelection: PageImageSelection?
    @State private var pageImageHoverTarget: HoverTarget?
    @State private var pageImageFrame: CGRect?
    @State private var pageImagePreview: (pixels: RasterPixels, image: CGImage)?
    @State private var pageImageSourcePreview: CGImage?
    @State private var pageImageDrag: PageImageDrag?
    @State private var pageImageDragPreview: PageImageDragPreview?
    @State private var pageImageCache: [Int: [ReaderPDFPageContent.PlacedImage]] = [:]
    @State private var croppingPageImage = false
    @State private var croppingStamp = false
    @State private var pageLinkIsWeb = false
    @State private var pageLinkURL = ""
    @State private var pageLinkNumber = ""
    @FocusState private var pageLinkDestinationFocused: Bool
    @State private var pickingPageLinkDestination = false
    @State private var selectedPageLink: ReaderPDFPageContent.ExistingLink?
    @State private var savedPageLinkDestination: ReaderPDFPageContent.Link.Destination?
    @GestureState private var pageLinkDrag: (draftIndex: Int?, geometry: PageImageDrag)?
    @State private var pendingPageLinkBounds: CGRect?
    @State private var redactionStyle = ReaderPDFPageContent.Redaction.blackout
    @State private var redactionQuery = ""
    @State private var searchingRedaction = false
    @State private var selectingRedactionText = false
    @State private var redactionMatches: [[ReaderPDFPageContent.Region]] = []
    @State private var redactionMatchIndex = 0
    @State private var markedRedactionMatches: Set<[ReaderPDFPageContent.Region]> = []
    @State private var bodyTextDraft: BodyTextDraft?
    @State private var bodyText = ""
    @State private var bodyTextStyle = ReaderPDFTextStyle()
    @State private var bodyTextAlignment = ReaderPDFBodyText.Alignment.left
    @State private var bodyTextViewport: CGRect?
    @State private var bodyTextHoverTarget: HoverTarget?
    @State private var showsBodyTextEntryOutline = false
    @State private var bodyTextParagraphs: (page: PDFPage, regions: [ReaderPDFBodyText.Paragraph])?
    @GestureState private var draggingBodyText = false
    @GestureState private var resizingBodyText: Int?
    @State private var bodyTextMoveOrigin: CGRect?
    @State private var bodyTextMovePreview: BodyTextMovePreview?
    @State private var savingBodyTextGeometry: BodyTextDraft?
    @State private var selectedAnnotationFrame: CGRect?
    @GestureState private var textResize: (fromMinimum: Bool, delta: CGFloat)?
    #endif
    @State private var underlineStyle = ReaderPDFMark.Kind.squiggly
    @State private var markupColor: ReaderPDFAnnotationStyle.Color?
    @State private var markupColors: [ReaderPDFMark.Kind: ReaderPDFAnnotationStyle.Color] = [:]
    @State private var customColors = ReaderPDFCustomColors()
    @State private var markupTool: ReaderPDFMark.Kind?
    @State private var placingNote = false
    @State private var noteStyle = ReaderPDFNoteStyle()
    @State private var positionedNote: ReaderPDFMark?
    @State private var placementPanel: PlacementPanel?
    @State private var replacingPlacement: ReaderPDFMark?
    @State private var signingDateFormat: ReaderPDFSigningDateFormat = .long
    @State private var signingDateStyle = ReaderPDFTextStyle(fontName: "HelveticaNeue")
    @State private var preparingSigningImage = false
    @State private var selectedStamp = ReaderPDFStamp.standardStamps[0]
    @State private var showingCustomStamps = false
    @AppStorage(ReaderPDFPresetSync.stampStorage) private var customStampData = Data()
    @State private var showingNewStamp = false
    @State private var savedSignatures: [ReaderPDFSignaturePreset] = []
    @AppStorage("readerPDFSelectedSignatureID") private var selectedSignatureID = ""
    @State private var drawTool: ReaderPDFDrawingTool?
    @State private var drawColor: ReaderPDFMark.Color = .blue
    @State private var redactionResolution = PDFRedactedCopy.Resolution.dpi300
    @State private var redacting = false
    @State private var erasingInk = false
    @State private var eraserSize: CGFloat = 10
    @State private var eraserPoints: [CGPoint] = []
    #if os(iOS)
    @State private var ipadPenStyle = ReaderPDFPenStyle(width: 2, color: nil)
    @State private var iPadContentTool: ReaderPDFIPadContentTool?
    @State private var ipadToolInspector: ToolInspector?
    @State private var showsIPadPenSettings = false
    @State private var showsIPadContentProperties = false
    @State private var ipadShapeTool = ReaderPDFDrawingTool.rectangle
    @State private var ipadCloudTool = ReaderPDFDrawingTool.cloud
    @State private var ipadPenInput = ReaderPDFDrawingTool.pencil
    @State private var selectedIPadAnnotationID: String?
    @State private var ipadAnnotationPropertyDraft: ReaderPDFMark?
    @State private var showsIPadAnnotationProperties = false
    @GestureState private var ipadAnnotationDrag: IPadAnnotationDrag?
    @State private var queuedIPadAnnotationDrags: [IPadAnnotationDrag] = []
    #endif
    @State private var drawingSamples: [CGPoint] = []
    @State private var drawingPage: String?
    @State private var showingSignature = false
    @State private var writingMarks = false
    @State private var queuedMarkAdds: [[ReaderPDFMarkEdit]] = []
    @State private var queuedNoteEdits: [[ReaderPDFMarkEdit]] = []
    @State private var markFilter: ReaderPDFMark.Kind?
    @State private var annotationQuery = ""
    @State private var annotationColorFilter: Int?
    #if os(macOS)
    @State private var annotationAuthorFilter: String?
    @State private var annotationStatusFilter: Bool?
    @State private var showsAnnotationFilters = false
    @AppStorage("reader.pdf.showAnnotationMetadata") private var showsAnnotationMetadata = true
    @AppStorage("reader.pdf.showAnnotationStatus") private var showsAnnotationStatus = true
    #endif
    @State private var annotationExcerpts: [String: String] = [:]
    @State private var isSelectingAnnotations = false
    @State private var selectedAnnotationIDs: Set<String> = []
    @State private var annotationDeletion: AnnotationDeletion?
    @State private var selectedText = false
    @State private var selectionReadingContinuation: (document: ObjectIdentifier, origin: ReaderPDFSpeech.Origin)?
    @State private var selectedTranslationText = ""
    @State private var showingTranslation = false
    @State private var translationAnchor = UnitPoint.top
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @State private var speechID = UUID()
    @State private var readingRetryMessage: String?
    @State private var exporting = false
    @State private var exportDocument: ReaderPDFExport?
    @State private var preparingPageExport: Task<Void, Never>?
    @State private var preparingPrint: Task<Void, Never>?
    @State private var presentingPrint = false
    @State private var exportingNotes = false
    @State private var notesExport: ReaderMarkdownNotes?
    @State private var notesExportFormat: ReaderMarkdownNotes.Format = .markdown
    @State private var operationError: String?
    @State private var revision: ReaderPDFRevision?
    @State private var pageOrder = ReaderPDFPageOrder([])
    private var pageIDs: [String] { pageOrder.ids }
    @State private var selectedPageIDs: Set<String> = []
    @State private var activePageID: String?
    @State private var savingRevision = false
    @State private var editHistory = ReaderPDFEditHistory()
    @State private var pendingEdit: ReaderPendingPDFEdit?
    @State private var confirmingDiscardEdit = false
    @State private var showingFileImporter = false
    @State private var fileImportRequest: FileImportRequest?
    @State private var showingPages = false
    @State private var splitExports: [ReaderPDFExport] = []
    @State private var exportingSplit = false
    @State private var hasForms = false
    @AppStorage("readerPDFRecognitionLanguages") private var recognitionLanguages = ""
    @Environment(\.locale) private var locale
    @State private var recognizedPages: [String: [ReaderPDFRecognizedLine]] = [:]
    @State private var wholeOCRPages: [String: [ReaderPDFRecognizedLine]] = [:]
    @State private var ocrCatalogVersion = UUID()
    @State private var recognizedWordWork: (id: UUID, task: Task<Void, Never>)?
    @State private var latestRecognition: [Int: [ReaderPDFRecognizedLine]] = [:]
    @State private var latestRecognitionKeys: [Int: ReaderPDFRecognitionCacheKey] = [:]
    @State private var reviewingRecognition = false
    @State private var recognitionCorrection: RecognitionCorrection?
    @State private var showingRecognitionCorrection = false
    @State private var correctedRecognitionText = ""
    @State private var searchPages: ReaderPDFSearchPages?
    @State private var privateRecognition: Task<ReaderPDFSessionRecognition, Error>?
    @State private var preparingSearchablePDF = false
    @State private var ocrTask: Task<Void, Never>?
    @State private var ocrProgress: Double?
    @State private var ocrQuery = ""
    @State private var ocrResults = ReaderPDFOCRSearchResult.Results()
    @State private var ocrSearchTask: Task<Void, Never>?
    @State private var ocrSearchEnabled = false
    @State private var choosingOCRRegion = false
    @State private var regionStart: CGPoint?
    @State private var regionEnd: CGPoint?

    private var availableTools: [ToolMode] {
        readOnly ? [.read, .export] : ToolMode.allCases
    }

    private enum ToolMode: String, CaseIterable, Identifiable {
        case read, annotate, edit, fillAndSign, export
        #if os(macOS)
        case scan
        #endif
        var id: Self { self }
        #if os(macOS)
        var suppressesDetectedDataHover: Bool {
            switch self {
            case .annotate, .edit, .fillAndSign: true
            case .read, .export, .scan: false
            }
        }
        #endif
        var icon: String {
            switch self {
            case .read: "book"
            case .annotate: "a.square"
            case .edit: "text.cursor"
            case .fillAndSign: "signature"
            case .export: "square.and.arrow.up"
            #if os(macOS)
            case .scan: "text.viewfinder"
            #endif
            }
        }
        var title: String {
            switch self {
            case .read: String(appLocalized: "Read")
            case .annotate: String(appLocalized: "Annotate")
            case .edit: String(appLocalized: "Edit")
            case .fillAndSign: String(appLocalized: "Fill & Sign")
            case .export: String(appLocalized: "Export")
            #if os(macOS)
            case .scan: String(appLocalized: "Scan & OCR")
            #endif
            }
        }
    }

    private enum PlacementPanel {
        case stamp, signature, date, checkmark, cross

        var indicator: ReaderPDFStamp.Standard? {
            switch self {
            case .checkmark: .blackCheck
            case .cross: .blackCross
            default: nil
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .stamp: "Stamps"
            case .signature: "Signatures"
            case .date: "Date Tool"
            case .checkmark: "Checkmark"
            case .cross: "Cross"
            }
        }

        var placementLabel: LocalizedStringKey {
            switch self {
            case .stamp: "Place Stamp"
            case .signature: "Place Signature"
            case .date: "Place Date"
            case .checkmark: "Place Checkmark"
            case .cross: "Place Cross"
            }
        }
    }

    private enum FileImportRequest {
        case pdf(after: String)
        case signingImage(PDFPage)
        #if os(macOS)
        case pageImage
        #endif

        var contentType: UTType {
            if case .pdf = self { return .pdf }
            return .image
        }
    }

    #if os(macOS)
    private enum PageContentTool: String, CaseIterable {
        case image, link, redact

        var title: LocalizedStringKey {
            switch self {
            case .image: "Image"
            case .link: "Link"
            case .redact: "Redact"
            }
        }

        var icon: String {
            switch self {
            case .image: "photo"
            case .link: "link"
            case .redact: "rectangle.and.pencil.and.ellipsis"
            }
        }
    }

    private struct PageImageSelection: Equatable {
        let pageID: String
        let imageID: ReaderPDFPageContent.ImageID
    }

    private struct PageImageDrag {
        let frame: CGRect
        let horizontal: Int
        let vertical: Int
        var isMoving: Bool { horizontal == 0 && vertical == 0 }
    }

    private struct PageImageDragPreview {
        let source: PDFDocument
        let pageIndex: Int
        let background: CGImage
        let region: CGRect
    }

    private struct HoverTarget: Equatable {
        let page: PDFPage
        let bounds: CGRect
    }

    private struct BodyTextDraft {
        let id = UUID()
        let pageID: String
        let original: ReaderPDFBodyText.Line?
        let initialStyle: ReaderPDFTextStyle
        let sourceLayout: ReaderPDFBodyText.SourceLayout?
        let initialFrame: CGRect
        let clickOffset: CGPoint
        let insertionOffset: Int?
        var frame: CGRect
    }

    private struct BodyTextMovePreview {
        let id: UUID
        let background: PDFDocument
        let pageIndex: Int
        let sourceBounds: CGRect
        let baseline: CGFloat?
        let text: PDFDocumentRef?
    }

    private var offersBodyTextSelection: Bool {
        tools == .edit && pageContentTool == nil && isTabActive && !showingPages && !pansPDF
    }

    private var offersDirectImageSelection: Bool {
        offersBodyTextSelection && !editsBodyText
    }

    private var hasPageImageTool: Bool {
        pageContentTool == .image || (offersDirectImageSelection && pageImageSelection != nil)
    }

    private var directlySelectedPageTool: PageContentTool? {
        guard offersDirectImageSelection else { return nil }
        if selectedPageLink != nil { return .link }
        return pageImageSelection == nil ? nil : .image
    }
    #endif

    private var documentFingerprint: String { revision?.file.fingerprint ?? book.id }

    private var canExtractText: Bool { !locked && document?.allowsCopying == true }

    private var canRecognize: Bool { canExtractText && (document?.isEncrypted == false || privateRecognition != nil) }

    private var recognitionProfile: ReaderPDFRecognitionProfile {
        ReaderPDFRecognition.profile(for: recognitionLanguages.split(separator: ",").map(String.init))
    }

    private var canManagePages: Bool {
        !readOnly && pendingEdit == nil && !locked && protection == nil
            && document?.allowsDocumentAssembly == true
    }

    private var canExportPages: Bool {
        canManagePages && !revisionIsBusy && !writingMarks && canStartPDFExport
    }

    private var canStartPDFExport: Bool {
        !redacting && !exporting && !exportingSplit && preparingPageExport == nil
    }

    private var canEditBodyText: Bool {
        canManagePages && !revisionIsBusy && !writingMarks && document?.allowsDocumentChanges == true
    }

    private var canAnnotate: Bool {
        !readOnly && !locked && protection == nil && document?.allowsCommenting == true
    }

    private var canPrint: Bool {
        isTabActive && !locked && !revisionIsBusy && !writingMarks && preparingPrint == nil && !presentingPrint
            && ReaderPDFPrintJob.isAvailable && document.map(ReaderPDFPrintJob.canPrint) == true
    }

    private var revisionIsBusy: Bool { savingRevision || revisionWrites?.contains(book.id) == true }

    #if os(macOS)
    @MainActor
    final class SaveAsState {
        let viewport = ReaderPDFSaveAsViewport()
        var panels: SavedPanels?
        weak var destination: ReaderLibrary?
        var history = ReaderPDFEditHistory()
    }

    // Keep values only. Holding the old reader here would retain its document
    // and its file access for the lifetime of the new window contents.
    @MainActor
    struct SavedPanels {
        private let navigation: ReaderSidebarSection?
        private let lastNavigation: ReaderSidebarSection
        private let ai: Bool
        private let insets: PDFSidebarInsets
        private let placement: PDFSidebarPlacement
        private let mode: ToolMode
        private let selection: ReaderPDFSavedSelection
        private let active: String?
        private let multiple: Set<String>
        private let selecting: Bool
        private let filter: ReaderPDFMark.Kind?
        private let filters: (String, Int?, String?, Bool?, Bool)
        private let drawing: ReaderPDFDrawingTool?
        private let markup: ReaderPDFMark.Kind?
        private let placementPanel: PlacementPanel?
        private let note: Bool
        private let eraser: Bool
        private let bodyText: Bool
        private let content: PageContentTool?
        private let anchor: CGPoint?

        init(_ reader: ReaderPDFView) {
            navigation = reader.sidebarSection
            lastNavigation = reader.lastNavigationSection
            ai = reader.showsAI
            insets = reader.pdfSidebarInsets
            placement = reader.sidebarPlacement
            mode = reader.tools
            active = reader.styledMarkID
            anchor = reader.stickyNoteAnchor
            multiple = reader.selectedAnnotationIDs
            selecting = reader.isSelectingAnnotations
            selection = ReaderPDFSavedSelection(ids: multiple.union([active].compactMap { $0 }),
                                                marks: reader.marks, order: reader.pageOrder)
            filter = reader.markFilter
            filters = (reader.annotationQuery, reader.annotationColorFilter, reader.annotationAuthorFilter,
                       reader.annotationStatusFilter, reader.showsAnnotationFilters)
            drawing = reader.drawTool
            markup = reader.markupTool
            placementPanel = reader.placementPanel
            note = reader.placingNote
            eraser = reader.erasingInk
            bodyText = reader.editsBodyText
            content = reader.pageContentTool ?? reader.directlySelectedPageTool
        }

        func restoreLayout(in reader: ReaderPDFView) {
            reader.lastNavigationSection = lastNavigation
            if reader.sidebarSection != navigation { reader.sidebarSection = navigation }
            reader.showsAI = ai && reader.canOpenAI
            reader.pdfSidebarInsets = insets
            reader.sidebarPlacement = placement
            reader.tools = mode
            reader.markFilter = filter
            reader.annotationQuery = filters.0
            reader.annotationColorFilter = filters.1
            reader.annotationAuthorFilter = filters.2
            reader.annotationStatusFilter = filters.3
            reader.showsAnnotationFilters = filters.4
            if reader.canEditBodyText {
                if bodyText { reader.toggleBodyTextEditing() }
                else if let content { reader.selectPageContentTool(content) }
            }
            guard active == nil, reader.canAnnotate else { return }
            if let placementPanel { reader.openPlacementPanel(placementPanel) }
            else if let drawing { reader.beginDrawing(drawing) }
            else if let markup { reader.selectMarkupTool(markup) }
            else if note { reader.startStickyNoteTool() }
            else if eraser { reader.erasingInk = true }
        }

        func restoreSelection(in reader: ReaderPDFView) {
            guard reader.canAnnotate else { return }
            var matches = selection.resolve(in: reader.marks)
            if !reader.editHistory.undo.isEmpty || !reader.editHistory.redo.isEmpty {
                // The independent edit catalog preserves the original IDs.
                matches = Dictionary(uniqueKeysWithValues: reader.marks.map { ($0.id, $0) })
            }
            reader.isSelectingAnnotations = selecting
            reader.selectedAnnotationIDs = Set(multiple.compactMap { matches[$0]?.id })
            guard let active, let mark = matches[active], reader.renderedMarks[mark.id] != nil else { return }
            // Restore properties without navigating to the mark or stealing keyboard focus.
            reader.styledMarkID = mark.id
            reader.displayAnnotationProperties(for: mark, noteAnchor: anchor)
            reader.refreshSelectedAnnotationFrame()
        }
    }

    private struct PDFSaveRequest {
        let id = UUID()
        let destination: URL?
        var panels: SavedPanels?
        var completion: CheckedContinuation<Bool, Never>?
    }

    private func finishPDFSave(_ success: Bool) {
        let completion = pdfSaveRequest?.completion
        pdfSaveRequest = nil
        completion?.resume(returning: success)
    }

    private var canWritePDF: Bool {
        !readOnly && document != nil && !locked && ReaderPDFEditing.allowsFormSaving(protection)
            && canStartPDFExport && pdfSaveRequest == nil && !savingFile && pendingEdit == nil
    }

    private func saveBeforeClosing() async -> Bool {
        guard canWritePDF, !editorBusy else { return false }
        guard pdfModified else { return true }
        operationError = nil
        return await withCheckedContinuation { completion in
            pdfSaveRequest = PDFSaveRequest(destination: nil, completion: completion)
        }
    }

    private var pendingPDFDraft: Bool {
        if editsBodyText, let draft = bodyTextDraft, !keepsOriginalBodyText(draft),
           draft.original != nil || !bodyText.isEmpty { return true }
        if let draft = stickyNoteDraft, noteText != draft.contents || noteStyle != draft.effectiveNoteStyle { return true }
        if let draft = textBoxDraft, noteText != draft.contents || (draft.textStyle != nil && draft.textStyle != textStyle) { return true }
        if let linkDestination,
           (pageContentTool == .link && !pageContentRegions.isEmpty)
            || (selectedPageLink != nil && linkDestination != savedPageLinkDestination) { return true }
        return !pendingAnnotationStyles.isEmpty
    }

    private var pdfModified: Bool {
        pdfChangeNumber != savedPDFChangeNumber || formModified || pendingPDFDraft || writingMarks || savingRevision
    }

    private struct PDFSaveStep: Equatable {
        let request: UUID
        let change: Int
    }

    private var readyPDFSave: PDFSaveStep? {
        guard !writingMarks, !revisionIsBusy, revisionLoad == nil, !savingFile else { return nil }
        return pdfSaveRequest.map { PDFSaveStep(request: $0.id, change: pdfChangeNumber) }
    }

    private func requestPDFSave(asCopy: Bool) {
        guard canWritePDF else { return }
        var destination: URL?
        if asCopy {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = String(book.title.prefix(100)).replacingOccurrences(of: "/", with: "–") + ".pdf"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            // Comparison panes share their window's registration with the primary PDF.
            let target = ReaderWindow.fileID(url)
            if ReaderLibraryPresentation.existingReader(target) != nil ||
                ReaderPDFQuit.windows.values.contains(where: { editors in
                    editors.contains { ReaderWindow.fileID($0.file) == target }
                }) {
                operationError = String(appLocalized: "The destination PDF is already open.")
                return
            }
            destination = url
        }
        operationError = nil
        pdfSaveRequest = PDFSaveRequest(destination: destination, panels: destination == nil ? nil : SavedPanels(self))
    }

    // A text edit can produce a revision and a style edit can enqueue a mark
    // write. Resume when those transactions finish, never on a fixed delay.
    private func continuePDFSave() {
        guard let request = pdfSaveRequest, readyPDFSave?.request == request.id else { return }
        guard operationError == nil, pendingEdit == nil, let document else { finishPDFSave(false); return }
        if editsBodyText, bodyTextDraft != nil { finishBodyText(save: true) }
        guard readyPDFSave != nil else { return }
        if textBoxDraft != nil { finishInlineTextEdit(save: true) }
        if stickyNoteDraft != nil { finishStickyNote() }
        flushAnnotationStyles()
        guard readyPDFSave != nil else { return }
        if (pageContentTool == .link || selectedPageLink != nil) && pendingPDFDraft { commitPageLinkDestination() }
        guard readyPDFSave != nil else { return }
        guard operationError == nil, !pendingPDFDraft else { finishPDFSave(false); return }
        finishFormEditing()
        if canSaveForm && pdfView.hasChangedFormFields {
            performEdit(nil)
            if readyPDFSave != nil { finishPDFSave(false) }
            return
        }
        let change = pdfChangeNumber
        let expected = revision?.id
        let window = pdfView.window
        savingFile = true
        Task {
            var succeeded = false
            defer {
                savingFile = false
                finishPDFSave(succeeded && !pdfModified)
            }
            guard let bytes = await pdfCopyData(), self.document === document, change == pdfChangeNumber,
                  !revisionIsBusy, !writingMarks, !pendingPDFDraft else {
                if operationError == nil { operationError = ReaderFailure.pdfRevisionChanged.localizedDescription }
                return
            }
            do {
                let url = try await library.saveReadingPDF(bytes, book: book, revisionID: expected,
                                                           pageCount: document.pageCount, destination: request.destination,
                                                           copyOnly: request.destination != nil)
                if let url {
                    let history = editHistory
                    let file = try await library.openSavedPDF(ReaderImportSource(url), output: bytes, book: book,
                                                              revisionID: expected, history: history)
                    guard self.document === document, change == pdfChangeNumber, !pendingPDFDraft,
                          !pdfView.hasChangedFormFields, window === pdfView.window,
                          savedPDF(file, commandOwner) else {
                        operationError = String(appLocalized: "The PDF was saved, but the active document changed.")
                        return
                    }
                    saveAsState?.destination = file.library
                    saveAsState?.history = history
                    saveAsState?.panels = request.panels
                    saveAsState?.viewport.capture(pdfView, for: file.library, fingerprint: documentFingerprint)
                }
                savedPDFChangeNumber = change
                if !pdfView.hasChangedFormFields { formModified = false }
                succeeded = true
            } catch { operationError = error.localizedDescription }
        }
    }
    #endif

    private var editorBusy: Bool {
        #if os(macOS)
        if savingFile || pdfSaveRequest != nil { return true }
        #endif
        return revisionIsBusy || writingMarks || !canStartPDFExport
    }

    private var editors: [ReaderPDFEditorHandle] {
        guard !readOnly, let tabID else { return [] }
        #if os(macOS)
        let modified = pdfModified
        let canSave = canWritePDF && !editorBusy && modified
        let save: @MainActor () async -> Bool = { await saveBeforeClosing() }
        let canClose: @MainActor (Bool) -> Bool = { discard in
            !editorBusy && (discard || !pdfModified)
        }
        #else
        // The iPad reader commits annotations and revisions through the library.
        let modified = false
        let canSave = false
        let save: @MainActor () async -> Bool = { false }
        let canClose: @MainActor (Bool) -> Bool = { _ in !editorBusy }
        #endif
        return [.init(file: file, tab: tabID, comparison: pane?.side == .comparison, revision: commandOwner,
                      modified: modified, busy: editorBusy, canSave: canSave, canClose: canClose,
                      save: save, saveBeforeQuit: save, canQuitWithoutSaving: { canClose(true) })]
    }

    private var canSaveForm: Bool {
        !readOnly && !locked && hasForms && document?.allowsFormFieldEntry == true && ReaderPDFEditing.allowsFormSaving(protection)
            && !revisionIsBusy && !writingMarks && pendingEdit == nil
    }

    private var bookCommands: ReaderCommandActions? {
        guard isTabActive, document != nil, !locked else { return nil }
        let exportOriginalOnly = !ReaderPDFEditing.allowsFormSaving(protection)
        var actions = ReaderCommandActions(owner: commandOwner,
                                           exportTitle: exportOriginalOnly ? "Export Original PDF" : "Export PDF Copy")
        actions.find = showSearch
        actions.goToPage = openPageJump
        if jumpHistory.canGoBack { actions.back = { goThroughHistory(back: true) } }
        if jumpHistory.canGoForward { actions.forward = { goThroughHistory(back: false) } }
        if canAnnotate && selectedText && !writingMarks { actions.highlight = { addMark(.highlight) } }
        if canSaveForm { actions.saveForm = { performEdit(nil) } }
        actions.supportsPDFHistory = canManagePages || canAnnotate
        if canSelectHistory(undo: true) { actions.undoPDFEdit = { selectHistory(undo: true) } }
        if canSelectHistory(undo: false) { actions.redoPDFEdit = { selectHistory(undo: false) } }
        if exportOriginalOnly { actions.export = exportOriginal }
        else { actions.export = { prepareExport() } }
        if !showingPages && canExtractText {
            actions.reading = readingActions
        } else if speech.isReading(for: speechID) {
            actions.reading = ReaderSpeechActions(sessionID: speechID)
        }
        #if os(macOS)
        actions.desktop = desktopCommands
        actions.modifiedPDF = pdfModified
        if canWritePDF {
            if pdfModified || canSaveForm { actions.savePDF = { requestPDFSave(asCopy: false) } }
            actions.savePDFAs = { requestPDFSave(asCopy: true) }
        }
        if showingPages {
            actions.highlight = nil
            actions.find = nil
            actions.goToPage = nil
            actions.back = nil
            actions.forward = nil
        }
        if !canStartPDFExport { actions.export = nil }
        #endif
        return actions
    }

    #if os(macOS)
    private var desktopCommands: ReaderMenuActions {
        var menu = ReaderMenuActions()
        guard let document else { return menu }
        let stops = pageStops(for: document)
        if !showingPages, outlineTitleEdit == nil {
            if stops.nextPage(from: pageIndex, forward: false) != nil {
                menu[.previous] = { stepPositionRail(false, stops: pageStops(for: document)) }
            }
            if stops.nextPage(from: pageIndex, forward: true) != nil {
                menu[.next] = { stepPositionRail(true, stops: pageStops(for: document)) }
            }
            if pageIndex > 0 { menu[.first] = { go(to: 0) } }
            if pageIndex < document.pageCount - 1 { menu[.last] = { go(to: document.pageCount - 1) } }
            if focusedOutlinePath == nil {
                menu[.up] = { pdfView.scrollReadingLine(down: false) { readerDidNavigate() } }
                menu[.down] = { pdfView.scrollReadingLine(down: true) { readerDidNavigate() } }
            }
        }
        if !showingPages {
            if let toolbar = bookmarkToolbar, toolbar.canBookmark && !toolbar.isBookmarked {
                menu[.bookmark] = { bookmarkToolbar?.addBookmark() }
            }
            if canEditOutline, activePageID != nil {
                menu[.addOutline] = addOutlineEntry
            }
            if canExtractText && selectedText { menu[.translate] = translateSelection }
        }
        if canStartPDFExport && ReaderPDFEditing.allowsFormSaving(protection) {
            menu[.original] = exportOriginal
            if protection == nil { menu[.flattened] = { prepareExport(flattened: true) } }
            if !writingMarks && !revisionIsBusy { menu.share = { AnyView(shareToolbarButton) } }
        }
        if !(marks.isEmpty && committedWhileWaiting.isEmpty) && !writingMarks {
            menu.summaryExport = { AnyView(annotationSummaryExportMenu) }
        }
        configureViewMenu(&menu)
        configureAnnotationMenu(&menu)
        configurePageMenu(&menu)
        configureRecognitionMenu(&menu)
        return menu
    }

    private func configureViewMenu(_ menu: inout ReaderMenuActions) {
        menu.toggle(.grid, showingPages, togglePageThumbnails)
        menu.toggle(.pinToolbar, pinsToolbar) { pinsToolbar.toggle() }
        menu.toggle(.system, readerTheme == "system") { readerTheme = "system" }
        menu.toggle(.light, readerTheme == "light") { readerTheme = "light" }
        menu.toggle(.dark, readerTheme == "dark") { readerTheme = "dark" }
        guard !showingPages else { return }
        menu.toggle(.single, !mode.readerShowsSpread) {
            mode = .singlePageContinuous
        }
        menu.toggle(.spread, mode.readerShowsSpread && !showsFirstPageAlone) {
            showsFirstPageAlone = false
            mode = .twoUpContinuous
        }
        menu.toggle(.cover, mode.readerShowsSpread && showsFirstPageAlone) {
            showsFirstPageAlone = true
            mode = .twoUpContinuous
        }
        if let splitOptions {
            menu.toggle(.noSplit, splitOptions.layout == .none) { splitOptions.select(.none) }
            menu.toggle(.vertical, splitOptions.layout == .vertical) { splitOptions.select(.vertical) }
            menu.toggle(.horizontal, splitOptions.layout == .horizontal) { splitOptions.select(.horizontal) }
        }
        let panels: [(ReaderMenuActions.Item, ReaderSidebarSection)] = [
            (.bookmarks, .bookmarks), (.outline, .contents), (.summary, .annotations), (.thumbnails, .pages)
        ]
        for (item, section) in panels where sidebarSections.contains(section) {
            menu.toggle(item, sidebarSection == section) {
                sidebarSection = sidebarSection == section ? nil : section
            }
        }
        if sidebarSection?.isPDFNavigation == true || splitOptions?.showsSidebar.wrappedValue == true {
            menu[.hidePanel] = {
                splitOptions?.showsSidebar.wrappedValue = false
                if sidebarSection?.isPDFNavigation == true { sidebarSection = nil }
            }
        }
        if canOpenAI { menu[.ai] = { showsAI.toggle() } }
        let modes: [(ReaderMenuActions.Item, ToolMode)] = [
            (.annotate, .annotate), (.edit, .edit), (.scan, .scan), (.fill, .fillAndSign), (.export, .export)
        ]
        for (item, mode) in modes where availableTools.contains(mode) && (mode != .scan || canRecognize) {
            menu.toggle(item, tools == mode) { toggleToolMode(mode) }
        }
        if tools != .read { menu[.hideTools] = { toggleToolMode(.read) } }
        if (zoomScale ?? pdfView.scaleFactor) < pdfView.maxScaleFactor {
            menu[.zoomIn] = { changeZoom { pdfView.zoomIn(nil) } }
        }
        if (zoomScale ?? pdfView.scaleFactor) > pdfView.minScaleFactor {
            menu[.zoomOut] = { changeZoom { pdfView.zoomOut(nil) } }
        }
        menu[.actual] = { setZoomPercentage(100) }
        menu[.fitPage] = { changeZoom { pdfView.fit(.page) } }
        menu[.fitWidth] = { changeZoom { pdfView.fit(.width) } }
        menu[.panZoom] = openPanZoom
    }

    private func configureAnnotationMenu(_ menu: inout ReaderMenuActions) {
        guard !showingPages else { return }
        menu[.contentSelection] = {
            toggleToolMode(.read)
            pansPDF = false
            pdfView.window?.makeFirstResponder(pdfView)
        }
        guard canManageAnnotations else { return }
        func annotate(_ action: @escaping ReaderCommandActions.Action) -> ReaderCommandActions.Action {
            {
                if tools != .annotate { toggleToolMode(.annotate) }
                action()
            }
        }
        menu[.highlight] = annotate { selectMarkupTool(.highlight) }
        menu[.underline] = annotate { selectMarkupTool(.underline) }
        menu[.strike] = annotate { selectMarkupTool(.strikeOut) }
        menu[.note] = annotate(toggleNoteTool)
        menu[.eraser] = annotate(toggleInkEraser)
        menu[.stamp] = annotate { openPlacementPanel(.stamp) }
        menu[.signature] = annotate { openPlacementPanel(.signature) }
        let drawings: [(ReaderMenuActions.Item, ReaderPDFDrawingTool)] = [
            (.textBox, .textBox), (.pen, .freehand), (.callout, .callout), (.shape, .rectangle),
            (.ellipse, .ellipse), (.line, .line), (.arrow, .arrow), (.doubleArrow, .doubleArrow)
        ]
        for (key, tool) in drawings {
            menu[key] = annotate {
                closeAnnotationProperties()
                beginDrawing(tool)
            }
        }
        if markupTool != nil {
            let colors: [(ReaderMenuActions.Item, Color)] = [
                (.yellow, .yellow), (.red, .red), (.orange, .orange), (.green, .green), (.purple, .purple)
            ]
            for (key, color) in colors {
                let value = ReaderPDFAnnotationStyle.Color(color)
                menu.toggle(key, markupColor == value) { markupColorBinding.wrappedValue = value }
            }
        }
        if selectedStampMark != nil {
            menu[.rotateStampLeft] = { rotateSelectedStamp(by: 90) }
            menu[.rotateStampRight] = { rotateSelectedStamp(by: -90) }
            menu[.rotateStampHalf] = { rotateSelectedStamp(by: 180) }
        }
        if !marks.isEmpty {
            menu[.clearAnnotations] = { annotationDeletion = .init(marks: marks, isEntireDocument: true) }
        }
    }

    private var editingThumbnails: Bool {
        showingPages || (sidebarSection == .pages && thumbnailPanelFocused)
    }

    private var menuPages: Set<String> {
        editingThumbnails ? selectedPageIDs : (activePageID.map { [$0] } ?? [])
    }

    private func configurePageMenu(_ menu: inout ReaderMenuActions) {
        if !showingPages && canEditBodyText {
            menu[.text] = toggleBodyTextEditing
            menu[.image] = { selectPageContentTool(.image) }
            menu[.link] = { selectPageContentTool(.link) }
            menu[.redact] = { selectPageContentTool(.redact) }
        }
        if editingThumbnails {
            menu.toggle(.pageSize, gridShowsPageSize) { gridShowsPageSize.toggle() }
        }
        guard !revisionIsBusy, preparingPageExport == nil, !pageIDs.isEmpty else { return }
        if editingThumbnails {
            menu[.selectAll] = { selectedPageIDs = Set(pageIDs) }
            if !selectedPageIDs.isEmpty {
                if canExportPages {
                    menu[.copy] = { preparePageExport(.extract(selectedPageIDs), destination: .clipboard) }
                    menu[.extract] = { preparePageExport(.extract(selectedPageIDs)) }
                }
            }
        } else if canExportPages && pageIndex > 0 {
            menu[.split] = splitAtCurrentPage
        }
        guard canManagePages else { return }
        menu[.insert] = {
            if let id = pageIDs.last(where: menuPages.contains) ?? activePageID ?? pageIDs.last {
                performEdit(.blank(after: id))
            }
        }
        menu[.append] = { importPDF(after: pageIDs.last) }
        if canEditBodyText {
            menu[.resize] = {
                let index = pageIDs.firstIndex(where: menuPages.contains) ?? pageIndex
                guard let page = document?.page(at: index) else { return }
                menuResize = GridResizeRequest(selected: menuPages, size: GridPaper.dimensions(page.readerPreview()))
            }
        }
        guard !menuPages.isEmpty else { return }
        menu[.rotateLeft] = { performEdit(.rotate(menuPages, -90)) }
        menu[.rotateRight] = { performEdit(.rotate(menuPages, 90)) }
        if editingThumbnails {
            menu[.paste] = {
                if let id = pageIDs.last(where: selectedPageIDs.contains) { pastePages(after: id) }
            }
            if selectedPageIDs.count < pageIDs.count {
                menu[.delete] = { performEdit(.delete(selectedPageIDs)) }
            }
        }
    }

    private func configureRecognitionMenu(_ menu: inout ReaderMenuActions) {
        guard canRecognize else { return }
        menu.languages = { AnyView(recognitionLanguageMenu) }
        if ocrTask != nil {
            menu[.cancelRecognition] = { ocrTask?.cancel() }
        } else {
            if activePageID != nil {
                menu[.recognizeCurrent] = {
                    if let activePageID { recognize([activePageID]) }
                }
                if !showingPages { menu[.recognizeRegion] = beginRegionRecognition }
            }
            if editingThumbnails && !selectedPageIDs.isEmpty { menu[.recognizeSelected] = { recognize(selectedPageIDs) } }
            menu[.recognizeAll] = { recognize(Set(pageIDs)) }
        }
        if !showingPages, !recognizedPages.isEmpty { menu[.recognizedText] = openRecognizedText }
        if protection == nil && !latestRecognition.isEmpty && ocrTask == nil && !preparingSearchablePDF {
            if !showingPages { menu[.review] = reviewRecognition }
            menu[.searchable] = prepareSearchableExport
        }
    }

    private func toggleInkEraser() {
        let wasSelected = erasingInk
        closeAnnotationProperties()
        endDrawing()
        if !wasSelected {
            pansPDF = false
            pdfView.clearSelection()
            pdfView.clearOCRSelection()
        }
        erasingInk = !wasSelected
    }

    private var printCommand: ReaderPrintKey.Value? {
        guard canPrint else { return nil }
        return { printPDF() }
    }
    #endif

    private var isPagesPresented: Bool { showingPages }

    private var presentedDocument: some View {
        #if os(macOS)
        ZStack {
            pdfFilePresentations(inPages: false) { readerWithPresentations }
                .allowsHitTesting(!showingPages)
                .accessibilityHidden(showingPages)
                .opacity(showingPages ? 0 : 1)
            if showingPages {
                VStack(spacing: 0) {
                    if !usesSharedToolbar { splitPageOrganizerToolbar }
                    pageOrganizer
                }
                .preference(key: ReaderPDFSplitToolbar.self, value: usesSharedToolbar && isTabActive
                            ? [(pane?.side ?? .primary): AnyView(splitPageOrganizerToolbar)] : [:])
            }
        }
        .preference(key: ReaderPDFLayoutSidebar.self, value: isTabActive && splitOptions?.showsSidebar.wrappedValue == true
                    ? AnyView(pdfLayoutOptions) : nil)
        #else
        pdfFilePresentations(inPages: false) {
            readerWithPresentations
        }
        .fullScreenCover(isPresented: $showingPages) { pageOrganizer }
        #endif
    }

    private var pageOrganizer: some View {
        pdfFilePresentations(inPages: true) { organizedPages }
    }

    private var usesFullReader: Bool {
        #if os(macOS)
        pane == nil
        #else
        ReaderPresentation.usesFullReader
        #endif
    }

    private var readerWithPresentations: some View {
        ReaderSidebarLayout(section: Binding(get: { sidebarSection }, set: { sidebarSection = $0 }),
                            sections: sidebarSections,
                            usesFullReader: usesFullReader, usesGroupedDocumentToolbar: true,
                            documentToolOptions: documentToolOptions, documentSidebarActions: documentSidebarActions,
                            documentProperties: rightSidebarContent,
                            publishesSplitToolbar: !showingPages) {
            documentView
                .translationPresentation(isPresented: $showingTranslation, text: selectedTranslationText,
                                         attachmentAnchor: .point(translationAnchor))
        } panel: { section, didNavigate in
            sidebar(section, didNavigate: didNavigate)
        } tools: {
            readerToolbar
        }
        #if os(macOS)
        .reportingPDFSidebarInsets(to: { pdfSidebarInsets = $0 }, toolbarPosition: toolbarPosition, showsAI: showsAI)
        #endif
        #if os(iOS)
        .modifier(ReaderIdleImmersion(enabled: UIDevice.current.userInterfaceIdiom == .pad && isTabActive
            && document != nil && !locked && sidebarSection == nil && tools == .read && drawTool == nil
            && !showingPageJump && !showingPages && !showingNote && textBoxDraft == nil && !showingSignature && !showingTranslation
            && !choosingOCRRegion && !selectedText && !confirmingDiscardEdit && operationError == nil
            && !exporting && !exportingNotes && !showingFileImporter && !presentingPrint))
        #endif
        .onChange(of: documentFingerprint) { outlineDestination = nil }
        .onChange(of: isTabActive) { if !isTabActive { outlineDestination = nil } }
        .onChange(of: showingPages) { if showingPages { outlineDestination = nil } }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewScaleChanged, object: pdfView)) { _ in
            #if os(iOS)
            pdfView.artwork.refresh()
            #endif
            updateZoomPercentage()
        }
        #if os(macOS)
        .onChange(of: pageLinkDestinationFocused) { wasFocused, focused in
            if wasFocused, !focused { commitPageLinkDestination() }
        }
        .onChange(of: sidebarSection) { _, section in
            if let section, section.isPDFNavigation { lastNavigationSection = section }
        }
        .onChange(of: isTabActive) { _, active in
            if !active {
                panZoom.close()
                closePageContentTool()
                finishBodyText(save: true)
                if textBoxDraft != nil { finishInlineTextEdit(save: true) }
                if stickyNoteDraft != nil { finishStickyNote() }
                flushAnnotationStyles()
                showingZoomOptions = false
            }
        }
        .onChange(of: showingPages) { _, visible in
            if visible {
                panZoom.close()
                closePageContentTool()
            }
        }
        .onChange(of: documentFingerprint) {
            if hasPageImageTool {
                pageContentRegions = []
                pageImageCache = [:]
                clearPageImageDrag()
                refreshPageImageSelection(reloadPreview: true)
            } else {
                pageImageCache = [:]
                let savingLink = revisionIsBusy && (selectedPageLink != nil || pageContentTool == .link)
                if !savingLink { closePageContentTool() }
            }
        }
        #endif
        #if os(iOS)
        .accessibilityAction(named: Text("Show or Hide Reading Controls")) {
            guard isTabActive else { return }
            navigationInput.reset()
            controls?.toggle()
        }
        #endif
        .preference(key: ReaderBookCommandsPreference.self, value: bookCommands)
        .preference(key: ReaderPDFEditorsPreference.self, value: editors)
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: ReaderPDFNavigationView.formChanged, object: pdfView)) { _ in
            formModified = true
        }
        .onChange(of: readyPDFSave) { _, request in
            if request != nil { continuePDFSave() }
        }
        .disabled(savingFile)
        .background {
            ReaderPDFPrintFocus(owner: commandOwner, document: document.map(ObjectIdentifier.init),
                                action: printCommand).equatable()
        }
        .preference(key: ReaderPDFToolbarHeld.self, value: isTabActive && (searchFocused || showingZoomOptions || showingPages))
        .sheet(item: $menuResize) { request in
            GridResizeSheet(request: request, pageIDs: pageIDs) { pages, size in
                guard canEditBodyText, pages.isSubset(of: pageIDs) else { return }
                performEdit(.resize(pages, size))
            }
        }
        #endif
        .sheet(isPresented: $showingPageJump) {
            if let document {
                ReaderPageJumpView(count: document.pageCount, labels: pdfPageLabels(in: document)) {
                    jumpToVisiblePage($0, in: document)
                }
                .id(documentFingerprint)
            }
        }
        .sheet(isPresented: $showingSignature) {
            ReaderPDFSignatureView(save: addSignature)
                .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        }
        .sheet(isPresented: $showingNewStamp) {
            ReaderPDFNewStamp(existingNames: Set(customStamps.map(\.id)), save: addCustomStamp)
                .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        }
        .alert("Correct Recognized Text", isPresented: $showingRecognitionCorrection) {
            TextField("Recognized Text", text: $correctedRecognitionText)
            Button("Cancel", role: .cancel) { recognitionCorrection = nil }
            Button("Save", action: correctRecognizedLine)
                .disabled(correctedRecognitionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("PDF Note", isPresented: $showingNote) {
            TextField("Note", text: $noteText)
            Button("Cancel", role: .cancel) { noteToEdit = nil; positionedNote = nil }
            Button("Save", action: saveNote)
        }
        .confirmationDialog("Discard Pending PDF Edit?", isPresented: $confirmingDiscardEdit, presenting: pendingEdit) { edit in
            Button("Discard Pending PDF Edit", role: .destructive) { discardPendingEdit(edit) }
        }
        .fileExporter(isPresented: $exportingSplit, documents: splitExports, contentTypes: [.pdf]) { result in
            splitExports.removeAll()
            if case .failure(let error) = result { operationError = error.localizedDescription }
        } onCancellation: {
            splitExports.removeAll()
        }
        .fileExporter(isPresented: $exportingNotes, document: notesExport, contentType: notesExportFormat.contentType,
                      defaultFilename: String(appLocalized: "\(book.title) Notes") + "." + notesExportFormat.fileExtension) { result in
            notesExport = nil
            if case .failure(let error) = result { operationError = error.localizedDescription }
        }
    }

    // Present over the page organizer when it's open, and over the reader otherwise.
    private func pdfFilePresentations<Content: View>(
        inPages: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .alert("PDF", isPresented: Binding(
                get: { inPages == isPagesPresented && operationError != nil },
                set: { if !$0, inPages == isPagesPresented { operationError = nil } }
            )) {
                Button("OK", role: .cancel) { operationError = nil }
            } message: {
                Text(operationError ?? "")
            }
            .fileExporter(isPresented: Binding(
                get: { inPages == isPagesPresented && exporting },
                set: { if inPages == isPagesPresented { exporting = $0 } }
            ), document: exportDocument, contentTypes: [.pdf], defaultFilename: exportDocument?.filename ?? book.title) { result in
                exportDocument = nil
                if case .failure(let error) = result { operationError = error.localizedDescription }
            } onCancellation: {
                exportDocument = nil
            }
            .fileImporter(isPresented: Binding(
                get: { inPages == isPagesPresented && showingFileImporter },
                set: { if inPages == isPagesPresented { showingFileImporter = $0 } }
            ), allowedContentTypes: [fileImportRequest?.contentType ?? .pdf],
              allowsMultipleSelection: false, onCompletion: finishFileImport) {
                fileImportRequest = nil
            }
    }

    private func importPDF(after page: String?) {
        guard let page else { return }
        startFileImport(.pdf(after: page))
    }

    private func startFileImport(_ request: FileImportRequest) {
        guard fileImportRequest == nil else { return }
        fileImportRequest = request
        showingFileImporter = true
    }

    private func finishFileImport(_ result: Result<[URL], any Error>) {
        guard let request = fileImportRequest else { return }
        fileImportRequest = nil
        do {
            guard let url = try result.get().first else { return }
            switch request {
            case .pdf(let page):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try insertPDF(Data(contentsOf: url), after: page)
            case .signingImage(let page):
                insertSigningImage(url, on: page)
            #if os(macOS)
            case .pageImage:
                try insertPageImage(url)
            #endif
            }
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func insertPDF(_ data: Data, after page: String) throws {
        guard pageOrder.indices[page] != nil, let source = PDFDocument(data: data), source.pageCount > 0,
              !ReaderPDFEditing.isProtected(source), source.allowsDocumentAssembly else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        performEdit(.insert(source, after: page))
    }

    var body: some View {
        presentedDocument
        .environment(customColors)
        .environment(\.readerBookToolbar, bookmarkToolbar)
        .task {
            let opening = document == nil
            if readOnly {
                if opening { await loadTranslationSource() }
                return
            }
            if opening {
                var upgraded: ReaderBook?
                if book.nativePDFDrawingAnnotationsAdopted != true || book.nativePDFInkGeometryAdopted != true
                    || book.nativePDFShapeGeometryAdopted != true {
                    do {
                        upgraded = try await library.adoptOriginalPDFDrawingAnnotations(for: book.generation, source: file)
                        if upgraded != nil, !library.opensExternalFile {
                            let change = ReaderShelfChange(scope: book.generation, field: .pdfAnnotations)
                            NotificationCenter.default.post(name: .readerLibraryChanged, object: change)
                            ReaderCloudController.shared.requestSync()
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        operationError = error.localizedDescription
                    }
                }
                preferredPageLocation = initialLocation ?? book.location
                await reloadRevision(book.pdfRevisionID, keeping: preferredPageLocation, repairingFontLengths: true)
                guard !Task.isCancelled else { return }
                if document == nil { load(selectedBook: upgraded) }
            }
            await refreshPendingPDFEdit()
            if opening, let pendingEdit {
                retryPendingEdit(pendingEdit, automatic: true)
            }
            await loadMarks()
            await loadRecognition()
        }
        .task(id: automaticReload) {
            guard let request = automaticReload, needsRevisionReload else { return }
            await reloadRevision(request.revisionID)
            if !Task.isCancelled { await refreshPendingPDFEdit() }
        }
        .task(id: noteCitationLoad) {
            guard noteCitationLoad.ready, !Task.isCancelled, let request = noteCitationRequest,
                  handledNoteCitation != request.id, request.reference.source.bookScope == book.generation else { return }
            handledNoteCitation = request.id
            if !request.matches(book.generation, revision: revision?.id)
                || !openPDFCitation(request.reference.target, finished: request.finish) { request.finish(false) }
        }
        .onChange(of: recognitionProfile) { _, _ in
            ocrTask?.cancel()
            clearOCRSearchResults()
            pdfView.clearOCRSelection()
            recognizedWordWork?.task.cancel()
            wholeOCRPages.removeAll()
            recognizedPages.removeAll()
            latestRecognition.removeAll()
            Task { await loadRecognition() }
        }
        .onChange(of: mode) { _, value in
            #if os(macOS)
            // Save As configures the native layout before SwiftUI observes mode.
            if pdfView.displayMode == value { return }
            #endif
            changePageLayout(to: value)
        }
        .onChange(of: showsFirstPageAlone) { _, _ in
            if mode.readerShowsSpread { changePageLayout(to: mode) }
        }
        .onChange(of: book.pdfRevisionID) { _, selected in
            if revision?.id != selected {
                pdfView.cancelReadingRestore(notify: false)
                pendingJump = nil
                startedBookmark = nil
                startedResume = nil
            }
        }
        .onChange(of: jump, initial: true) { _, value in
            guard let value else { return }
            cancelPendingPageRequest()
            pendingBookmarkJump = value
        }
        .onChange(of: availableBookmark, initial: true) { _, available in
            guard let available, available != startedBookmark,
                  let bookmark = pendingBookmarkJump, bookmark.id == available.request else { return }
            startedBookmark = available
            jumpToBookmark(bookmark)
        }
        .onChange(of: resumeRequest) { _, request in
            if request != nil, pendingBookmarkJump != nil {
                pendingBookmarkJump = nil
                pdfView.cancelReadingRestore(notify: false)
            }
        }
        .onChange(of: availableResume, initial: true) { _, available in
            guard let available, available != startedResume,
                  let request = resumeRequest, request.id == available.request else { return }
            startedResume = available
            resume(request)
        }
        .onAppear { pdfView.setReadingViewportActive(isTabActive) }
        .onChange(of: isTabActive) { _, active in
            pdfView.setReadingViewportActive(active)
            if !active {
                navigationInput.reset()
                pdfView.clearOCRSelection()
                recognizedWordWork?.task.cancel()
                preparingPrint?.cancel()
                preparingPageExport?.cancel()
                showingPageJump = false
                showingTranslation = false
                #if os(macOS)
                if let responder = pdfView.window?.firstResponder as? NSView, responder.isDescendant(of: pdfView) {
                    _ = pdfView.window?.makeFirstResponder(nil)
                }
                #else
                pdfView.endEditing(true)
                #endif
            }
            #if os(macOS)
            if active, pane != nil, let window = pdfView.window, window.isKeyWindow {
                let responder = window.firstResponder as? NSView
                if responder?.isDescendant(of: pdfView) != true { _ = window.makeFirstResponder(pdfView) }
            }
            #endif
        }
        .onChange(of: pane != nil, initial: true) { _, split in
            if split, let pane { pane.focus.attach(pdfView, to: pane.side) }
        }
        .onDisappear {
            if let pane { pane.focus.detach(pdfView, from: pane.side) }
        }
        .onChange(of: showingTranslation) { _, visible in
            if !visible { selectedTranslationText = "" }
        }
        .onChange(of: speech.readingError(for: speechID)) { _, error in
            if isTabActive { readingRetryMessage = error }
        }
        .onChange(of: speech.readingHighlight(for: speechID)) { _, segment in
            pdfView.showNarrationHighlight(segment)
        }
        .alert("Read Aloud", isPresented: Binding(get: { readingRetryMessage != nil && isTabActive },
                                                 set: { if !$0 { readingRetryMessage = nil } })) {
            Button("Try Again") { speech.retryReading(for: speechID) }
            Button("OK", role: .cancel) {}
        } message: {
            Text(readingRetryMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: pdfView)) { _ in
            guard !pdfView.isFitting else { return }
            #if os(iOS)
            guard !pdfView.isDraggingPageTurn else { return }
            if !pdfView.usesStablePageTurns { pdfView.requestFitUpdate() }
            #endif
            storeCurrentPage()
            pdfView.updateOCRCitation()
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderPDFNavigationView.readingViewportDidChange, object: pdfView)) { _ in
            let metrics = pdfView.positionScrollMetrics
            if scrollGeometry.metrics != metrics { scrollGeometry.metrics = metrics }
            #if os(macOS)
            refreshSidebarPageBounds()
            refreshSelectedAnnotationFrame()
            if pageImageSelection != nil { refreshPageImageFrame() }
            if selectedPageLink != nil { refreshPageLinkFrame() }
            #else
            refreshIPadAnnotationFrame()
            #endif
            refreshBookmarkCorners()
            scheduleComparisonSync()
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderPDFNavigationView.readingScrollCapture, object: pdfView)) { _ in
            captureReadingScroll()
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderReadingPositionWriter.captureVisiblePositions)) { event in
            guard let positionWriter, event.object as? ReaderReadingPositionWriter === positionWriter else { return }
            captureReadingScroll()
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewScaleChanged, object: pdfView)) { _ in
            pdfView.refreshBufferedScale()
            #if os(macOS)
            refreshSidebarPageBoundsAfterLayout(centering: true)
            if pageImageSelection != nil { refreshPageImageFrame() }
            if selectedPageLink != nil { refreshPageLinkFrame() }
            #else
            if pdfView.usesStablePageTurns { pdfView.requestFitUpdate() }
            #endif
            refreshBookmarkCornersAfterLayout()
            scheduleComparisonSync()
            pdfView.updateOCRCitation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewSelectionChanged, object: pdfView)) { _ in
            pdfView.updateReaderWord()
            selectedText = pdfView.selectedOCRText != nil || pdfView.currentSelection?.string?.isEmpty == false
            if selectedText {
                pdfView.clearPassageHighlights()
            }
        }
        .onChange(of: tools) { oldMode, mode in
            if mode == .annotate || mode == .fillAndSign, let presets = try? ReaderPDFSignaturePreset.load() {
                savedSignatures = presets
                if selectedSignature == nil { selectedSignatureID = presets.first?.id.uuidString ?? "" }
            }
            #if os(iOS)
            if mode != .edit { iPadContentTool = nil }
            if mode != oldMode {
                ipadToolInspector = nil
                showsIPadContentProperties = false
                finishInlineTextEdit(save: true)
                clearIPadAnnotationSelection()
            }
            guard mode != oldMode, oldMode == .annotate || oldMode == .fillAndSign else { return }
            closePlacementPanel()
            placingNote = false
            markupTool = nil
            endDrawing()
            #else
            if mode != .edit {
                closePageContentTool()
                finishBodyText(save: editsBodyText)
                editsBodyText = false
                clearBodyTextHover()
            } else {
                refreshBookmarkCornersAfterLayout()
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerPDFMarksChanged)) { event in
            if event.object as? String == book.id { Task { await loadMarks() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { event in
            if let change = event.object as? ReaderShelfChange,
               change.scope != book.generation || change.field != .pdfAnnotations || library.opensExternalFile { return }
            if needsRevisionReload, revisionLoad == nil { revisionRetry = UUID() }
            Task { await loadMarks() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerPDFEditsChanged)) { event in
            if event.object as? String == book.id { Task { await refreshPendingPDFEdit() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFDocumentDidFindMatch)) { event in
            guard event.object as? PDFDocument === document,
                  let result = event.userInfo?[PDFDocumentFoundSelectionKey] as? PDFSelection else { return }
            if matchWholeWords {
                guard let page = result.pages.first, let text = page.string,
                      result.numberOfTextRanges(on: page) > 0 else { return }
                let range = result.range(at: 0, on: page)
                let interiors = ReaderSearchOptions.wordInteriors(in: text as NSString)
                guard !interiors.contains(range.location), !interiors.contains(NSMaxRange(range)) else { return }
            }
            matches.append(result)
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFDocumentDidEndFind)) { event in
            if event.object as? PDFDocument === document { isSearching = false }
        }
        .onDisappear {
            #if os(macOS)
            if !savingFile, pdfSaveRequest != nil { finishPDFSave(false) }
            clearRevisionPreview()
            clearPageImageDrag()
            panZoom.close()
            if textBoxDraft != nil { finishInlineTextEdit(save: true) }
            if stickyNoteDraft != nil { finishStickyNote() }
            flushAnnotationStyles()
            #else
            finishInlineTextEdit(save: true)
            #endif
            recognizedWordWork?.task.cancel()
            recognizedWordWork = nil
            preparingPageExport?.cancel()
            pdfView.clearOCRSelection()
            pdfView.cancelReadingRestore(notify: false)
            pendingJump = nil
            startedBookmark = nil
            startedResume = nil
            revisionLoad = nil
            speech.stopReading(for: speechID)
            document?.cancelFindString()
            cancelBoundarySearch()
            textIndex.stop()
            ocrTask?.cancel()
            clearOCRSearchResults()
            showingTranslation = false
            selectedTranslationText = ""
            privateRecognition?.cancel()
            privateRecognition = nil
            if document?.isEncrypted == true {
                wholeOCRPages.removeAll()
                recognizedPages.removeAll()
                matches.removeAll()
                query = ""
                ocrQuery = ""
                ocrSearchEnabled = false
            }
            preparingPrint?.cancel()
        }
    }

    private var bookmarkToolbar: ReaderBookToolbar? {
        guard var toolbar = bookToolbar else { return nil }
        if let document, let visiblePages = pageStops(for: document).pages(containing: pageIndex) {
            let visibleIDs = visiblePages.compactMap { pageIDs.indices.contains($0) ? pageIDs[$0] : nil }
            if let bookmarks = bookmarkPanel?.list.pdfIDsByPage {
                if let activePageID, visibleIDs.contains(activePageID), let ids = bookmarks[activePageID] {
                    toolbar.bookmarkIDs = ids
                } else if let ids = visibleIDs.lazy.compactMap({ bookmarks[$0] }).first {
                    toolbar.bookmarkIDs = ids
                }
            }
        }
        if let onAddBookmark {
            toolbar.addBookmark = {
                guard let location = displayedLocation(capturingPoint: true) else { return }
                onAddBookmark(location, bookmarkDetails(at: location).chapter, false)
            }
        }
        return toolbar
    }

    private func bookmarkDetails(at location: ReaderLocation) -> (chapter: String?, page: Int?) {
        guard let index = pageOrder.index(for: location),
              let page = document?.page(at: index) else { return (nil, nil) }
        let chapter = chapterTitles?.title(at: index, on: page, point: location.pdfPagePoint)
        return (chapter, index + 1)
    }

    private var pdfSurface: some View {
        let surface = platformPDFView
            #if os(macOS)
            .modifier(ReaderPageArrowKeys(enabled: canFocusPageArrows, spaceTurnsRight: true,
                                          includesVerticalKeys: true,
                                          repeatTurn: { handlePageKey($0, repeating: true) },
                                          turn: { handlePageKey($0, repeating: false) }))
            .overlay {
                if let preview = revisionPreview {
                    Image(decorative: preview.image, scale: 1)
                        .resizable()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay { annotationSelectionOutline }
            .overlay { bodyTextGeometryPreview }
            .overlay { bodyTextHoverOutline }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewVisiblePagesChanged, object: pdfView)) { _ in
                refreshSidebarPageBoundsAfterLayout()
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                refreshBookmarkCornersAfterLayout()
                refreshSidebarPageBoundsAfterLayout()
                if selectedPageLink != nil { refreshPageLinkFrame() }
            }
            .onChange(of: styledMarkID) { refreshSelectedAnnotationFrame() }
            .onChange(of: isTabActive) { _, active in
                if active { refreshBookmarkCornersAfterLayout() }
                else { clearBodyTextHover() }
            }
            .onChange(of: showingPages) { refreshBookmarkCornersAfterLayout() }
            .onChange(of: pansPDF) { refreshBookmarkCornersAfterLayout() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
                if event.object as? NSWindow === pdfView.window { clearBodyTextHover() }
            }
            #else
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                refreshBookmarkCornersAfterLayout()
                refreshIPadAnnotationFrame()
            }
            .onChange(of: isTabActive) { _, active in
                if !active {
                    finishInlineTextEdit(save: true)
                    clearIPadAnnotationSelection()
                }
            }
            .onChange(of: showingPages) { _, visible in
                if visible { finishInlineTextEdit(save: true) }
            }
            .onChange(of: documentFingerprint) { clearIPadAnnotationSelection() }
            #endif
            .overlay { ReaderPDFScrollOverlay { pageBookmarkMarkers } }
            .onChange(of: pageIndex) { refreshBookmarkCornersAfterLayout() }
            .onChange(of: documentFingerprint) { refreshBookmarkCornersAfterLayout() }
            .onAppear(perform: refreshBookmarkCornersAfterLayout)
            .onChange(of: showsPageLinkHighlights, initial: true) { updatePageLinkRendering() }
            .onChange(of: pageLinkToolActive) { updatePageLinkRendering() }
            #if os(macOS)
            .onChange(of: showsPageLinkHover, initial: true) { pdfView.showsLinkHover = showsPageLinkHover }
            .onChange(of: selectedPageLink) { updatePageLinkSelectionRendering() }
            .onChange(of: pendingPageLinkBounds) { refreshPageLinkFrame() }
            .onChange(of: document.map(ObjectIdentifier.init)) { updatePageLinkSelectionRendering() }
            .onChange(of: pageContentRegions) { updateDraftLinkRendering() }
            .onChange(of: draftLinkTitle) { updateDraftLinkRendering() }
            .onChange(of: pageLinkDrag?.geometry.frame) {
                if pageLinkDrag == nil { pdfView.clearLinkRegionPreview(unlessAwaitingRevision: true) }
                updateDraftLinkRendering()
            }
            #endif
            .overlay { editingOverlay }
            #if os(macOS)
            .overlay { ReaderPDFScrollOverlay { selectedPageLinkDragOverlay } }
            #endif
            .overlay(alignment: .top) {
                if outlineDestination != nil { outlineDestinationPrompt }
            }
            .coordinateSpace(name: "ReaderPDFEditingSurface")
        #if os(macOS)
        return surface.clipped()
        #elseif os(iOS)
        return Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                GeometryReader { viewport in
                    let isPortrait = viewport.size.height >= viewport.size.width
                    let edges: Edge.Set = isPortrait ? .vertical : .bottom
                    surface.ignoresSafeArea(.container, edges: edges)
                }
            } else {
                surface
            }
        }
        #else
        return surface
        #endif
    }

    @ViewBuilder
    private var documentView: some View {
        #if os(macOS)
        pdfDocumentContent
        #else
        HStack(spacing: 0) {
            pdfDocumentContent
            if !isIPadAnnotationMenuEnabled, isTabActive, !showingPages, !isImmersivePDF, canAnnotate {
                annotationToolPanel
            }
        }
        #endif
    }

    #if os(macOS)
    private var showsPDFProperties: Bool {
        guard isTabActive, !showingPages else { return false }
        if editsBodyText || pageContentTool != nil || directlySelectedPageTool != nil { return true }
        return canAnnotate && (placementPanel.map { $0.indicator == nil } == true || selectedSignatureMark != nil || selectedStampMark != nil
            || showsTextProperties || markupTool != nil || shapeTool != nil || showsPenProperties
            || erasingInk || showsNoteProperties)
    }

    @ViewBuilder
    private var pdfProperties: some View {
        if editsBodyText {
            annotationPanel {
                propertyScroll {
                    placementHeader("Text") { toggleBodyTextEditing() }
                    ReaderPDFTextProperties(style: $bodyTextStyle, textRole: .bodyText, bodyAlignment: $bodyTextAlignment)
                }
            }
        } else if let tool = pageContentTool ?? directlySelectedPageTool {
            annotationPanel { pageContentProperties(tool) }
        } else {
            annotationToolPanel.id(styledMarkID)
        }
    }

    private var verticalPositionRailWidth: CGFloat {
        guard showsPageEdgeControls, !locked, let document, hasPositionRail(pageStops(for: document)) else { return 0 }
        return ReaderPDFPositionRail.width
    }

    private var pdfReadingInsets: PDFSidebarInsets {
        var insets = pdfSidebarInsets
        insets.trailing += verticalPositionRailWidth
        return insets
    }

    private func refreshSidebarPageBounds(centering: Bool = false) {
        let width = pdfView.bounds.width
        let insets = pdfSidebarInsets
        pdfView.updateReadingSidebar(pdfReadingInsets, offset: sidebarPlacement.offset)
        guard width > 0, let page = pdfView.sidebarPageBounds else { return }
        var placement = sidebarPlacement
        placement.update(viewportWidth: width, page: page, insets: insets,
                         scrollbarWidth: verticalPositionRailWidth, centering: centering)
        let revealsLeadingEdge = sidebarPlacement.isOpeningRightSidebar(insets) && page.width >= width
        if sidebarPlacement != placement { sidebarPlacement = placement }
        pdfView.updateReadingSidebar(pdfReadingInsets, offset: placement.offset)
        if revealsLeadingEdge { pdfView.revealLeadingEdge(of: page) }
    }

    private func refreshSidebarPageBoundsAfterLayout(centering: Bool = false) {
        Task { @MainActor in
            await Task.yield()
            refreshSidebarPageBounds(centering: centering)
        }
    }
    #endif

    private var rightSidebarContent: AnyView? {
        #if os(macOS)
        guard isTabActive, !showingPages, pane?.isReading != false else { return nil }
        if showsAI {
            return AnyView(GeometryReader { sidebar in
                let available = sidebar.size.height
                let divider: CGFloat = 1
                let chatHeader = min(48, available / 2)
                let contentHeight = max(0, available - divider)
                let properties = min(max(pdfPropertiesHeight, 1), max(0, contentHeight - chatHeader))
                VStack(spacing: 0) {
                    aiPanel
                        .frame(maxWidth: .infinity)
                        .frame(height: showsPDFProperties ? contentHeight - properties : available, alignment: .top)
                        .clipped()
                    if showsPDFProperties {
                        Divider().frame(height: divider)
                        pdfProperties
                            .frame(maxWidth: .infinity)
                            .frame(height: properties, alignment: .top)
                    }
                }
            })
        }
        return showsPDFProperties ? AnyView(pdfProperties) : nil
        #else
        return nil
        #endif
    }

    @ViewBuilder
    private var annotationToolPanel: some View {
        #if os(macOS)
        if placementPanel == nil, let mark = selectedSignatureMark {
            annotationPanel { signatureProperties(mark) }
        } else if (placementPanel == nil || isPlacingStamps), let mark = selectedStampMark {
            annotationPanel { stampProperties(mark) }
        } else {
            annotationPlacementToolPanel
        }
        #else
        annotationPlacementToolPanel
        #endif
    }

    @ViewBuilder
    private var annotationPlacementToolPanel: some View {
        if let placementPanel, placementPanel.indicator == nil {
            annotationPanel {
                placementProperties(placementPanel)
            }
        } else {
            #if os(macOS)
            if showsTextProperties || markupTool != nil || shapeTool != nil || showsPenProperties
                || erasingInk || showsNoteProperties {
                annotationPanel { pdfAnnotationProperties }
            }
            #else
            if placingNote {
                annotationPanel {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            placementHeader("Note Tool") { placingNote = false }
                            noteToolPreview
                            toolColorChoices(role: .note, selection: $noteStyle.color)
                            Stepper("Size  \(Int(noteStyle.size)) pt", value: $noteStyle.size, in: 6...48)
                        }.padding(14)
                    }
                }
            }
            #endif
        }
    }

    #if os(macOS)
    private var isPlacingStamps: Bool { placementPanel == .stamp && replacingPlacement == nil }

    private var selectedStampMark: ReaderPDFMark? {
        guard let styledMarkID else { return nil }
        return marks.first { $0.id == styledMarkID && $0.kind == .stamp && !$0.isHandwrittenSignature }
    }

    private var selectedSignatureMark: ReaderPDFMark? {
        guard let styledMarkID else { return nil }
        return marks.first { $0.id == styledMarkID && $0.isHandwrittenSignature }
    }

    private func signatureProperties(_ mark: ReaderPDFMark) -> some View {
        let preview = annotationPage(for: mark).flatMap {
            ReaderPDFAnnotations.annotationPreview(for: mark, on: $0, authored: authoredStamps[mark.id], maximumSide: 460)
        }
        let color = Binding<ReaderPDFAnnotationStyle.Color?>(
            get: { mark.signatureColor ?? mark.penStyle?.color ?? mark.stamp?.color
                ?? ReaderPDFAnnotationStyle.Color(Color.black) },
            set: { color in
                guard canAnnotate, !writingMarks, !revisionIsBusy, let color,
                      let selected = selectedSignatureMark, selected.id == mark.id else { return }
                var updated = selected
                updated.signatureColor = color
                if updated != selected { persist([updated], replacing: selected) }
            })
        return propertyScroll(spacing: 12) {
            placementHeader("Signature", dismiss: closeAnnotationProperties)
            if let preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 108)
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 100)
                    .background(.quaternary, in: .rect(cornerRadius: 8))
                    .accessibilityLabel("Signature Preview")
            }
            ReaderPDFColorChoices(role: .signature, title: "Color", selection: color, defaultColor: .black,
                                  presets: [.purple, .blue, .black])
                .disabled(writingMarks || revisionIsBusy || !canAnnotate)
        }
        .accessibilityIdentifier("ReaderPDFSignatureProperties")
    }

    private func stampProperties(_ mark: ReaderPDFMark) -> some View {
        let page = annotationPage(for: mark)
        let preview = page.flatMap {
            ReaderPDFAnnotations.stampPreview(for: mark, on: $0, authored: authoredStamps[mark.id])
        }
        return propertyScroll(spacing: 12) {
            placementHeader("Stamp", dismiss: closeAnnotationProperties)
            if let preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 108)
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 100)
                    .background(.quaternary, in: .rect(cornerRadius: 8))
                    .accessibilityLabel("Stamp Preview")
            }
            HStack {
                Button("Rotate Left", systemImage: "rotate.left") { rotateSelectedStamp(by: 90) }
                Button("Rotate Right", systemImage: "rotate.right") { rotateSelectedStamp(by: -90) }
            }
            .disabled(writingMarks || !canAnnotate || page == nil)
            if mark.stamp?.image != nil, let preview, let page {
                Button("Crop…", systemImage: "crop") { croppingStamp = true }
                    .disabled(writingMarks || !canAnnotate)
                    .sheet(isPresented: $croppingStamp) {
                        ReaderPDFImageCropSheet(preview: preview) { crop in
                            guard selectedStampMark == mark, canAnnotate, !writingMarks else { return }
                            do {
                                let cropped = try ReaderPDFAnnotations.croppingImageStamp(mark, to: crop, on: page)
                                persist([cropped], replacing: mark)
                            }
                            catch { operationError = error.localizedDescription }
                        }
                    }
            }
        }
        .accessibilityIdentifier("ReaderPDFStampProperties")
    }

    private func rotateSelectedStamp(by degrees: Int) {
        guard canAnnotate, !writingMarks, let mark = selectedStampMark, let page = annotationPage(for: mark),
              let rotated = ReaderPDFAnnotations.rotatingStamp(mark, by: degrees, on: page) else { return }
        persist([rotated], replacing: mark)
    }
    #endif

    private func annotationPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Group {
            #if os(macOS)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #else
            Divider()
            content()
                .frame(width: 255)
                .background(.background)
            #endif
        }
    }

    private func propertyScroll<Content: View>(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing, content: content)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded(.up) }) { height in
                    pdfPropertiesHeight = height
                }
                #endif
        }
    }

    private func placementHeader(_ title: LocalizedStringKey, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button("Close Properties", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private var noteToolPreview: some View { notePreview(noteStyle) }

    private func notePreview(_ style: ReaderPDFNoteStyle) -> some View {
        ReaderPDFNoteIcon(color: style.color.map { Color(cgColor: $0.cgColor) } ?? .yellow)
            .frame(width: 44, height: 44)
            .frame(maxWidth: .infinity, minHeight: 86)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .accessibilityLabel("Note Preview")
    }

    private func toolColorChoices(role: ReaderPDFColorChoices.Role, selection: Binding<ReaderPDFAnnotationStyle.Color?>) -> some View {
        let colors: [(LocalizedStringKey, ReaderPDFAnnotationStyle.Color)] = [
            ("Black", .init(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)),
            ("Yellow", .init(red: 1, green: 0.96, blue: 0.65, alpha: 1)),
            ("Red", .init(red: 0.73, green: 0.18, blue: 0.16, alpha: 1)),
            ("Green", .init(red: 0.14, green: 0.48, blue: 0.30, alpha: 1)),
            ("Blue", .init(red: 0.19, green: 0.32, blue: 0.72, alpha: 1)),
            ("Purple", .init(red: 0.47, green: 0.23, blue: 0.62, alpha: 1))
        ]
        return ReaderPDFColorChoices(role: role, title: "Color", selection: selection,
                                     defaultColor: role == .note ? .yellow : .black,
                                     presets: colors.map { $0.1.swiftUI }, presetLabels: colors.map { $0.0 })
    }

    private func placementProperties(_ panel: PlacementPanel) -> some View {
        let identifier = switch panel {
        case .stamp: "ReaderPDFStamps"
        case .signature: "ReaderPDFSignatures"
        case .date: "ReaderPDFDateTool"
        case .checkmark, .cross: "ReaderPDFIndicatorTool"
        }
        return propertyScroll {
            placementHeader(panel.title, dismiss: closePlacementPanel)
            switch panel {
            case .stamp: stampChoices
            case .signature: signatureChoices
            case .date: signingDateProperties
            case .checkmark, .cross: EmptyView()
            }
        }
        .accessibilityIdentifier(identifier)
    }

    private var signingDateProperties: some View {
        ReaderPDFTextProperties(style: $signingDateStyle, dateFormat: $signingDateFormat)
    }

    private var stampChoices: some View {
        Group {
            Picker("Stamp Library", selection: $showingCustomStamps) {
                Text("Standard").tag(false)
                Text("Custom").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if showingCustomStamps {
                Button("New Stamp", systemImage: "plus") {
                    showingNewStamp = true
                }.disabled(customStamps.count >= 32)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 8) {
                ForEach(showingCustomStamps ? customStamps : ReaderPDFStamp.standardStamps) { stamp in
                    Button {
                        selectStamp(stamp)
                    } label: {
                        ReaderPDFStampPreview(stamp: stamp, height: 40, selected: selectedStamp == stamp)
                            .padding(6)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background {
                                if stamp.image == nil { RoundedRectangle(cornerRadius: 6).fill(.quaternary) }
                            }
                            .overlay {
                                if stamp.image == nil, selectedStamp == stamp {
                                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor)
                                }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(stamp.accessibleName)
                    .accessibilityAddTraits(selectedStamp == stamp ? .isSelected : [])
                    .contextMenu {
                        if stamp.standard == nil {
                            Button("Delete Custom Stamp", role: .destructive) { removeCustomStamp(stamp) }
                        }
                    }
                }
            }
        }.disabled(writingMarks)
    }

    private var signatureChoices: some View {
        Group {
            Button("New Signature", systemImage: "plus") { showingSignature = true }
                .disabled(savedSignatures.count >= ReaderPDFSignaturePreset.maximumCount)
            ForEach(Array(savedSignatures.enumerated()), id: \.element.id) { index, preset in
                Button {
                    selectSignature(preset)
                } label: {
                    ReaderPDFSignaturePreview(preset: preset, lineWidth: 2.5)
                        .frame(height: 52)
                        .padding(7)
                        .background(.quaternary, in: .rect(cornerRadius: 6))
                        .overlay {
                            if selectedSignatureID == preset.id.uuidString {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Signature \(index + 1)")
                .accessibilityAddTraits(selectedSignatureID == preset.id.uuidString ? .isSelected : [])
                .contextMenu {
                    Button("Delete Saved Signature", role: .destructive) { removeSignature(preset) }
                }
            }
            if let selectedSignature, selectedSignature.supportsInkColor {
                toolColorChoices(role: .signature, selection: Binding(get: { selectedSignature.color }, set: { color in
                    if let color { changeSignatureColor(color, for: selectedSignature) }
                }))
            }
        }.disabled(writingMarks)
    }

    private var customStamps: [ReaderPDFStamp] {
        (try? JSONDecoder().decode([ReaderPDFStamp].self, from: customStampData)) ?? []
    }

    private func addCustomStamp(_ stamp: ReaderPDFStamp) {
        guard stamp.isValid, customStamps.count < 32, !customStamps.contains(where: { $0.id == stamp.id }) else { return }
        do {
            try ReaderPDFPresetSync.storeStamps(customStamps + [stamp])
            selectStamp(stamp)
        } catch { operationError = error.localizedDescription }
    }

    private func removeCustomStamp(_ stamp: ReaderPDFStamp) {
        do {
            try ReaderPDFPresetSync.storeStamps(customStamps.filter { $0.id != stamp.id })
            if selectedStamp == stamp { selectedStamp = ReaderPDFStamp.standardStamps[0] }
        } catch { operationError = error.localizedDescription }
    }

    private var selectedSignature: ReaderPDFSignaturePreset? {
        savedSignatures.first { $0.id.uuidString == selectedSignatureID }
    }

    private func openPlacementPanel(_ panel: PlacementPanel, replacing mark: ReaderPDFMark? = nil) {
        let wasSelected = placementPanel == panel
        #if os(macOS)
        closeAnnotationProperties()
        #else
        closePlacementPanel()
        #endif
        endDrawing()
        markupTool = nil
        placingNote = false
        choosingOCRRegion = false
        guard mark != nil || !wasSelected else { return }
        #if os(macOS)
        pansPDF = false
        #endif
        controls?.show()
        placementPanel = panel
        replacingPlacement = mark
        #if os(macOS)
        styledMarkID = mark?.id
        refreshSelectedAnnotationFrame()
        #endif
        if panel == .signature {
            do {
                savedSignatures = try ReaderPDFSignaturePreset.load()
                if selectedSignature == nil { selectedSignatureID = savedSignatures.first?.id.uuidString ?? "" }
            } catch {
                operationError = error.localizedDescription
            }
        } else if panel == .stamp {
            do { try ReaderPDFPresetSync.refreshStamps() }
            catch { operationError = error.localizedDescription }
            if let stamp = mark?.stamp {
                selectedStamp = ReaderPDFStamp.standardStamps.first { $0.standard == stamp.standard } ?? stamp
                showingCustomStamps = stamp.standard == nil
            } else if selectedStamp.standard == nil, let current = customStamps.first(where: { $0.id == selectedStamp.id }) {
                selectedStamp = current
            } else if selectedStamp.standard == nil {
                selectedStamp = ReaderPDFStamp.standardStamps[0]
            }
        }
    }

    private func closePlacementPanel() {
        #if os(macOS)
        if let replacingPlacement, styledMarkID == replacingPlacement.id {
            styledMarkID = nil
            selectedAnnotationFrame = nil
        }
        #endif
        placementPanel = nil
        replacingPlacement = nil
    }

    private func selectStamp(_ stamp: ReaderPDFStamp) {
        selectedStamp = stamp
        guard let id = replacingPlacement?.id, let original = marks.first(where: { $0.id == id }),
              original.kind == .stamp else { return }
        let applied: ReaderPDFStamp
        if let previous = original.stamp, previous.id == stamp.id {
            applied = previous
        } else {
            applied = stamp.applied()
        }
        var updated = original
        updated.stamp = applied
        updated.contents = applied.annotationContents
        updated.nativeStampName = nil
        closePlacementPanel()
        if updated != original { persist([updated], replacing: original) }
    }

    private func addSignature(_ preset: ReaderPDFSignaturePreset) {
        do {
            var presets = try ReaderPDFSignaturePreset.load()
            guard presets.count < ReaderPDFSignaturePreset.maximumCount else { return }
            presets.append(preset)
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
            selectSignature(preset)
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func selectSignature(_ preset: ReaderPDFSignaturePreset) {
        selectedSignatureID = preset.id.uuidString
        guard let id = replacingPlacement?.id, let original = marks.first(where: { $0.id == id }),
              original.isHandwrittenSignature else { return }
        var updated = original
        updated.kind = .signature
        updated.stamp = nil
        updated.nativeStampName = nil
        updated.nativeStampSignature = nil
        updated.contents = ""
        updated.nativeStyle?.lineWidth = nil
        updated.nativeStyle?.borderStyle = nil
        updated.nativeStyle?.dashPattern = nil
        guard applySignature(preset, to: &updated) else { return }
        closePlacementPanel()
        if updated != original { persist([updated], replacing: original) }
    }

    private func removeSignature(_ preset: ReaderPDFSignaturePreset) {
        do {
            let presets = try ReaderPDFSignaturePreset.load().filter { $0.id != preset.id }
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
            if selectedSignatureID == preset.id.uuidString { selectedSignatureID = presets.first?.id.uuidString ?? "" }
        } catch { operationError = error.localizedDescription }
    }

    private func changeSignatureColor(_ color: ReaderPDFAnnotationStyle.Color, for preset: ReaderPDFSignaturePreset) {
        do {
            var presets = try ReaderPDFSignaturePreset.load()
            guard let index = presets.firstIndex(where: { $0.id == preset.id }) else { return }
            presets[index].color = color
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
        } catch { operationError = error.localizedDescription }
    }

    private func fittedSignature(_ preset: ReaderPDFSignaturePreset, in bounds: CGRect) -> [[CGPoint]]? {
        let inset = min(3, min(bounds.width, bounds.height) / 6)
        // Signature presets are captured in view coordinates where Y increases downwards.
        let strokes = preset.paths.map { $0.map { CGPoint(x: $0.x, y: -$0.y) } }
        return ReaderPDFStrokeGeometry.fit(strokes, inside: bounds.insetBy(dx: inset, dy: inset))
    }

    private func applySignature(_ preset: ReaderPDFSignaturePreset, to mark: inout ReaderPDFMark) -> Bool {
        mark.signatureAppearance = preset.appearance
        mark.signatureFontName = preset.fontName
        if preset.appearance == nil { mark.signatureRotation = nil }
        mark.paths = preset.appearance == nil ? fittedSignature(preset, in: mark.bounds) : nil
        mark.penStyle = ReaderPDFPenStyle(width: preset.inkWidth, color: preset.color)
        return mark.hasValidGeometry
    }

    private func placeAnnotation(at point: CGPoint, in panel: PlacementPanel) {
        guard canAnnotate, !writingMarks, replacingPlacement == nil, let document,
              let page = pdfView.page(for: viewPoint(point), nearest: false) else { return }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return }
        let pageBox = page.bounds(for: .cropBox)
        let anchor = pdfView.convert(viewPoint(point), to: page)
        switch panel {
        case .checkmark, .cross:
            guard let indicator = panel.indicator else { return }
            let edit = marks.reversed().lazy.compactMap { mark -> ReaderPDFMarkEdit? in
                guard let annotation = self.renderedMarks[mark.id], annotation.page === page,
                      annotation.shouldDisplay, annotation.bounds.contains(anchor) else { return nil }
                return mark.togglingIndicator(indicator)
            }.first
            if let edit {
                commitMarkEdits([edit])
            } else {
                let stamp = indicator.template
                let bounds = placementBounds(for: stamp.nominalSize, at: anchor, in: pageBox)
                persist([ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds,
                                       kind: .stamp, contents: stamp.annotationContents, stamp: stamp)])
            }
        case .stamp:
            #if os(macOS)
            if let mark = annotation(at: viewPoint(point)), mark.kind == .stamp, !mark.isHandwrittenSignature {
                selectStampInPlacementMode(mark)
                return
            }
            deselectStampInPlacementMode()
            #endif
            let stamp = selectedStamp.applied()
            let nominal = stamp.nominalSize
            let fit = stamp.image == nil ? 1 : min(1, pageBox.width / nominal.width, pageBox.height / nominal.height)
            let bounds = placementBounds(for: CGSize(width: nominal.width * fit, height: nominal.height * fit),
                                         at: anchor, in: pageBox)
            let mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds,
                                     kind: .stamp, contents: stamp.annotationContents, stamp: stamp)
            #if os(macOS)
            commitMarkEdits([.init(before: nil, after: mark)], onSaved: {
                guard isPlacingStamps, styledMarkID == nil, document === pdfView.document,
                      let saved = marks.first(where: { $0.id == mark.id }) else { return }
                selectStampInPlacementMode(saved)
            })
            #else
            persist([mark])
            #endif
        case .signature:
            guard let selectedSignature else { return }
            let bounds = placementBounds(for: ReaderPDFAnnotations.typedSignatureSize, at: anchor, in: pageBox)
            var mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds,
                                     kind: .signature, contents: "", color: .black)
            if applySignature(selectedSignature, to: &mark) { persist([mark]) }
        case .date:
            let date = signingDateFormat.string(for: .now)
            let style = signingDateStyle
            let font = ReaderPDFAnnotations.annotationFont(style.fontName, size: style.size)
                ?? AnnotationFont.systemFont(ofSize: style.size)
            let measured = (date as NSString).size(withAttributes: [.font: font])
            let size = CGSize(width: ceil(measured.width) + 12, height: ceil(measured.height) + 10)
            let sideways = !style.rotation.isMultiple(of: 180)
            let displayed = placementBounds(for: sideways ? CGSize(width: size.height, height: size.width) : size,
                                            at: anchor, in: pageBox)
            let bounds = ReaderPDFAnnotations.textResizeAnchor(displayed, sideways: sideways)
            let mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds,
                                     kind: .textBox, contents: date, textStyle: style)
            persist([mark])
        }
    }

    private func placementBounds(for size: CGSize, at anchor: CGPoint, in pageBox: CGRect) -> CGRect {
        let width = min(pageBox.width, size.width)
        let height = min(pageBox.height, size.height)
        return CGRect(x: min(max(pageBox.minX, anchor.x - width / 2), pageBox.maxX - width),
                      y: min(max(pageBox.minY, anchor.y - height / 2), pageBox.maxY - height),
                      width: width, height: height)
    }

    private var canInsertSigningImage: Bool {
        canAnnotate && !writingMarks && !preparingSigningImage && pdfView.readingFocusPage != nil
    }

    private func chooseSigningImage() {
        guard canInsertSigningImage, let page = pdfView.readingFocusPage, page.document === document else { return }
        startFileImport(.signingImage(page))
    }

    private func insertSigningImage(_ url: URL, on page: PDFPage) {
        guard let document, page.document === document, canAnnotate else { return }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return }
        let pageID = pageIDs[index]
        let visible = pdfView.pasteBounds(on: page) ?? page.bounds(for: .cropBox)
        let rotation = page.rotation
        let bookID = book.id
        preparingSigningImage = true
        Task {
            defer { preparingSigningImage = false }
            do {
                let mark = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let limit = ReaderPDFPageContent.Image.maximumBytes
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard (1...limit).contains(size) else {
                        throw ReaderFailure.storage(String(appLocalized: "Choose an image smaller than 24 MB."))
                    }
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    guard data.count <= limit else {
                        throw ReaderFailure.storage(String(appLocalized: "Choose an image smaller than 24 MB."))
                    }
                    let image = try ReaderPDFPageContent.pasteImage(data, on: pageID, in: visible,
                                                                   pageRotation: rotation)
                    return try ReaderPDFPageContent.imageStamp(from: image, bookID: bookID, pageIndex: index,
                                                               pageRotation: rotation)
                }.value
                guard canAnnotate, pdfView.document === document,
                      pageIDs.indices.contains(index), pageIDs[index] == pageID else { return }
                endDrawing()
                #if os(macOS)
                closeAnnotationProperties()
                commitMarkEdits([.init(before: nil, after: mark)], onSaved: {
                    if isTabActive, tools == .fillAndSign, pdfView.document === document,
                       let saved = marks.first(where: { $0.id == mark.id }) {
                        editAnnotationProperties(saved)
                    }
                })
                #else
                closePlacementPanel()
                placingNote = false
                markupTool = nil
                persist([mark])
                #endif
            } catch {
                if pdfView.document === document { operationError = error.localizedDescription }
            }
        }
    }

    #if os(macOS)
    private var pdfAnnotationProperties: some View {
        propertyScroll {
            HStack {
                if let markupTool {
                    Text("\(markupTool.name) Tool").font(.headline)
                } else if let shapeTool {
                    Text(shapeTool.isCloud ? LocalizedStringKey("Cloud Tool") : shapeTool.name).font(.headline)
                } else if showsPenProperties {
                    Text("Pen Tool").font(.headline)
                } else if erasingInk {
                    Text("Eraser Tool").font(.headline)
                } else if showsNoteProperties {
                    Text("Note Tool").font(.headline)
                } else {
                    Text(selectedCallout != nil ? "Callout Tool" : "Text Tool").font(.headline)
                }
                Spacer()
                Button("Close Properties", systemImage: "xmark", action: closeAnnotationProperties)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            if let markupTool {
                markupControls(markupTool, color: markupColorBinding)
                if markupTool == .underline || markupTool == .squiggly {
                    Text("Style").foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        underlineStyleButton(.underline, title: "Straight underline")
                        underlineStyleButton(.squiggly, title: "Wavy underline")
                    }
                }
            } else if let shapeTool {
                shapeProperties(shapeTool)
            } else if showsPenProperties {
                penProperties
            } else if erasingInk {
                eraserProperties
            } else if showsNoteProperties {
                noteProperties
            } else {
                if let callout = selectedCallout {
                    calloutProperties(callout)
                } else {
                    ReaderPDFTextProperties(style: Binding(get: { textStyle }, set: changeTextStyle))
                }
            }
        }
        .accessibilityIdentifier("ReaderPDFAnnotationProperties")
    }

    private var selectedCallout: ReaderPDFCallout? {
        if let textBoxDraft { return textBoxDraft.callout }
        if let mark = marks.first(where: { $0.id == styledMarkID }) { return previewingAnnotationStyle(mark).callout }
        return drawTool == .callout ? calloutDefaults : nil
    }

    private func calloutProperties(_ geometry: ReaderPDFCallout) -> some View {
        let callout = Binding(get: { selectedCallout ?? geometry }, set: { updated in
            if textBoxDraft != nil {
                textBoxDraft?.callout = updated
                refreshSelectedAnnotationFrame()
                if styledMarkID == nil {
                    calloutDefaults.width = updated.width
                    calloutDefaults.borderLine = updated.borderLine
                    calloutDefaults.borderColor = updated.borderColor
                    calloutDefaults.ending = updated.ending
                }
            }
            else if styledMarkID != nil { queueAnnotationStyle(.callout(updated, textStyle)) }
            else { calloutDefaults = updated }
        })
        return Group {
            calloutControls(callout, style: Binding(get: { textStyle }, set: changeTextStyle))
            if textBoxDraft == nil, let mark = marks.first(where: { $0.id == styledMarkID }) {
                Button("Edit Annotation Text") { startInlineTextEdit(mark, replacing: true) }
            }
        }
    }

    private func underlineStyleButton(_ style: ReaderPDFMark.Kind, title: LocalizedStringKey) -> some View {
        let selected = markupTool == style
        return Button {
            markupTool = style
            underlineStyle = style
            queueAnnotationStyle(.markup(style, markupColor))
        } label: {
            ReaderPDFMarkupLine(wavy: style == .squiggly)
                .stroke(.primary, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                .frame(height: 6)
                .padding(.horizontal, 11)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(.quaternary, in: .rect(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(selected ? Color.accentColor : .secondary.opacity(0.3)) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func closeAnnotationProperties() {
        croppingStamp = false
        closePlacementPanel()
        if textBoxDraft != nil { finishInlineTextEdit(save: true) }
        finishStickyNote()
        flushAnnotationStyles()
        showsTextProperties = false
        showsPenProperties = false
        erasingInk = false
        eraserPoints.removeAll()
        placingNote = false
        showsNoteProperties = false
        stickyNoteDraft = nil
        stickyNoteAnchor = nil
        styledMarkID = nil
        selectedAnnotationFrame = nil
        pdfView.previewAnnotationMove(nil)
        markupTool = nil
        if drawTool == .textBox || drawTool == .callout || drawTool == .freehand || shapeTool != nil { endDrawing() }
        shapeTool = nil
    }

    private var hasAnnotationMode: Bool {
        placementPanel != nil || drawTool != nil || markupTool != nil || placingNote || erasingInk
            || showsTextProperties || showsNoteProperties || showsPenProperties || shapeTool != nil || styledMarkID != nil
    }

    private func exitAnnotationMode() {
        if isPlacingStamps, selectedStampMark != nil {
            deselectStampInPlacementMode()
            return
        }
        if textBoxDraft != nil { finishInlineTextEdit(save: false) }
        closeAnnotationProperties()
        endDrawing()
    }

    private func exitPDFToolMode() {
        if pansPDF {
            pansPDF = false
        } else if choosingOCRRegion {
            choosingOCRRegion = false
            regionStart = nil
            regionEnd = nil
        } else if editsBodyText || bodyTextDraft != nil || pageContentTool != nil || directlySelectedPageTool != nil {
            finishBodyText(save: false)
            editsBodyText = false
            clearBodyTextHover()
            closePageContentTool()
        } else if hasAnnotationMode {
            exitAnnotationMode()
        } else {
            NSSound.beep()
        }
    }

    private func deselectStampInPlacementMode() {
        styledMarkID = nil
        selectedAnnotationFrame = nil
        pdfView.previewAnnotationMove(nil)
    }

    private func selectStampInPlacementMode(_ mark: ReaderPDFMark) {
        styledMarkID = mark.id
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        pdfView.window?.makeFirstResponder(pdfView)
        refreshSelectedAnnotationFrame()
    }

    private func selectMarkupTool(_ kind: ReaderPDFMark.Kind) {
        let wasSelected = markupTool.map { markupColorKey($0) == markupColorKey(kind) } ?? false
        let hasSelection = selectedText
        closeAnnotationProperties()
        endDrawing()
        guard !wasSelected else { return }
        pansPDF = false
        showsTextProperties = false
        shapeTool = nil
        styledMarkID = nil
        markupTool = kind
        markupColor = markupColors[markupColorKey(kind)]
        if hasSelection { addMark(kind) }
    }

    private var penProperties: some View {
        penControls(Binding(get: { penStyle }, set: changePenStyle))
    }

    #endif

    private func penControls(_ properties: Binding<ReaderPDFPenStyle>) -> some View {
        let penStyle = properties.wrappedValue
        return Group {
            Canvas { context, size in
                let points = (0...90).map { index in
                    let t = Double(index) / 90
                    return CGPoint(x: 22 + (size.width - 44) * t,
                                   y: size.height / 2 + 18 * sin(t * 2 * .pi))
                }
                context.drawPDFTool(ReaderPDFPenDrawing.artwork([points], style: penStyle), size: size)
            }
            .frame(height: 86)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .accessibilityLabel("Pen Preview")
            Text("Line Width").foregroundStyle(.secondary)
            HStack {
                Slider(value: properties.width, in: 0.5...24, step: 0.5).accessibilityLabel("Line Width")
                Text("\(penStyle.width, format: .number) pt").monospacedDigit()
            }
            Picker("Pen Sensitivity", selection: properties.variableWidth) {
                Text("Uniform").tag(false)
                Text("Tapered").tag(true)
            }
            .pickerStyle(.segmented)
            Text("Opacity").foregroundStyle(.secondary)
            HStack {
                Slider(value: properties.opacity, in: 0...1).accessibilityLabel("Opacity")
                Text(penStyle.opacity, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
            ReaderPDFColorChoices(role: .pen, title: "Color", selection: properties.color, defaultColor: .red,
                                  presets: [.red, .black, .green, .orange, .purple])
        }
    }

    private var eraserProperties: some View {
        Group {
            Rectangle().strokeBorder(.secondary, lineWidth: 1.5)
                .frame(width: eraserSize * 2, height: eraserSize * 2)
                .frame(maxWidth: .infinity, minHeight: 86)
                .background(.quaternary, in: .rect(cornerRadius: 8))
                .accessibilityLabel("Eraser Preview")
            Text("Size").foregroundStyle(.secondary)
            HStack {
                Slider(value: $eraserSize, in: 1...40, step: 1).accessibilityLabel("Eraser Size")
                Text("\(Int(eraserSize)) px").monospacedDigit()
            }
        }
    }

    private var noteProperties: some View { noteControls($noteStyle) }

    private func noteControls(_ style: Binding<ReaderPDFNoteStyle>) -> some View {
        Group {
            notePreview(style.wrappedValue)
            ReaderPDFColorChoices(role: .note, title: "Color", selection: style.color, defaultColor: .yellow,
                                  presets: [Color.yellow.opacity(0.55), Color.red.opacity(0.35),
                                            Color.orange.opacity(0.35), Color.green.opacity(0.35),
                                            Color.blue.opacity(0.35), Color.purple.opacity(0.45)])
            Picker("Font Style", selection: style.weight) {
                Text("Regular").tag(ReaderPDFNoteStyle.Weight.regular)
                Text("Medium").tag(ReaderPDFNoteStyle.Weight.medium)
                Text("Bold").tag(ReaderPDFNoteStyle.Weight.bold)
                Text("Italic").tag(ReaderPDFNoteStyle.Weight.italic)
            }
            Stepper("Size  \(Int(style.wrappedValue.size)) pt", value: style.size, in: 6...48)
        }
    }

    #if os(macOS)
    private var stickyNoteFont: Font {
        let font = Font.system(size: noteStyle.size, weight: noteStyle.weight == .bold ? .bold
                               : noteStyle.weight == .medium ? .medium : .regular)
        return noteStyle.weight == .italic ? font.italic() : font
    }

    private func stickyNoteEditor(_ note: ReaderPDFMark, anchor: CGPoint) -> some View {
        GeometryReader { geometry in
            let width = min(345, geometry.size.width)
            let height = min(230, geometry.size.height)
            let x = min(max(anchor.x, 0), geometry.size.width - width)
            let y = min(max(anchor.y + 8, 0), geometry.size.height - height)
            Color.clear.contentShape(Rectangle())
                .onTapGesture { finishStickyNote() }
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                TextEditor(text: $noteText)
                    .font(stickyNoteFont)
                    .foregroundStyle(.black)
                    .scrollContentBackground(.hidden)
                    .focused($stickyNoteFocused)
                    .accessibilityLabel("Note Text")
                HStack {
                    Spacer()
                    Button("Delete Note", systemImage: "trash", role: .destructive) {
                        discardStickyNote()
                        if let original = marks.first(where: { $0.id == note.id }) { removeAnnotation(original) }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(writingMarks)
                }
            }
            .padding(12)
            .frame(width: width, height: height)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.white)
                RoundedRectangle(cornerRadius: 8)
                    .fill((noteStyle.color?.swiftUI ?? .yellow).opacity(0.36))
            }
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.black.opacity(0.15)) }
            .shadow(radius: 5)
            .position(x: x + width / 2, y: y + height / 2)
            .environment(\.colorScheme, .light)
            .onExitCommand(perform: exitAnnotationMode)
            .task(id: note.id) {
                if focusesNewStickyNote { stickyNoteFocused = true }
            }
            .onChange(of: stickyNoteFocused) { wasFocused, focused in
                if wasFocused, !focused, !isShowingColorPanel { finishStickyNote() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
            guard event.object as? NSWindow === pdfView.window else { return }
            Task { @MainActor in
                await Task.yield()
                if !isShowingColorPanel { finishStickyNote() }
            }
        }
    }

    private var isShowingColorPanel: Bool { NSApp.keyWindow is NSColorPanel }

    private func startStickyNoteTool() {
        closeAnnotationProperties()
        endDrawing()
        choosingOCRRegion = false
        pansPDF = false
        placingNote = true
        showsNoteProperties = true
    }

    private func openStickyNote(_ mark: ReaderPDFMark, at point: CGPoint, focusText: Bool) {
        noteStyle = mark.effectiveNoteStyle
        controls?.show()
        showsNoteProperties = true
        focusesNewStickyNote = focusText
        noteText = mark.contents
        stickyNoteDraft = mark
        stickyNoteAnchor = point
    }

    private func discardStickyNote() {
        if styledMarkID == stickyNoteDraft?.id { styledMarkID = nil }
        stickyNoteDraft = nil
        stickyNoteAnchor = nil
        stickyNoteFocused = false
        showsNoteProperties = false
        placingNote = false
    }

    private func finishStickyNote(movingTo bounds: CGRect? = nil) {
        guard let draft = stickyNoteDraft, canAnnotate else { return }
        let exists = styledMarkID == draft.id
        let contents = String(noteText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        var updated = draft
        if let bounds { updated.bounds = bounds }
        if noteText != draft.contents { updated.contents = contents }
        if !exists || noteStyle != draft.effectiveNoteStyle { updated.noteStyle = noteStyle }
        discardStickyNote()
        guard exists ? updated != draft : !contents.isEmpty else { return }
        // Use the version opened for editing so a concurrent update is detected by the library.
        let edit = ReaderPDFMarkEdit(before: exists ? draft : nil, after: updated)
        if writingMarks {
            queuedNoteEdits.append([edit])
        } else {
            commitMarkEdits([edit])
        }
    }

    private func shapeProperties(_ tool: ReaderPDFDrawingTool) -> some View {
        let properties = Binding(get: { shapeStyle }, set: changeShapeStyle)
        let closed = tool.lineEnds == nil && tool != .polyline
        return VStack(alignment: .leading, spacing: 14) {
            shapePreview(tool, style: properties.wrappedValue)
            if tool.isCloud {
                HStack {
                    cloudShapeButton(.cloud, label: "Rectangular Cloud")
                    cloudShapeButton(.freeformCloud, label: "Freeform Cloud")
                }
            } else if styledMarkID == nil || !tool.placesVertices {
                HStack {
                    shapeChoice(.rectangle, icon: "rectangle", title: "Rectangle")
                    shapeChoice(.ellipse, icon: "oval", title: "Oval")
                    shapeChoice(.line, icon: "line.diagonal", title: "Line Tool")
                    shapeChoice(.arrow, icon: "arrow.up.right", title: "Arrow Tool")
                    shapeChoice(.doubleArrow, icon: "arrow.up.left.and.arrow.down.right", title: "Double Arrow Tool")
                }
                if styledMarkID == nil {
                    HStack {
                        shapeChoice(.polyline, icon: "point.topleft.down.to.point.bottomright.curvepath", title: "Polyline")
                        shapeChoice(.polygon, icon: "pentagon", title: "Polygon")
                    }
                }
            }
            shapeControls(tool, style: properties, closed: closed)
            if styledMarkID != nil {
                Button("Delete Shape", systemImage: "trash", role: .destructive, action: deleteSelectedAnnotation)
                    .labelStyle(.iconOnly)
                    .disabled(writingMarks)
            }
        }
    }

    private func cloudShapeButton(_ tool: ReaderPDFDrawingTool, label: LocalizedStringKey) -> some View {
        Button {
            if styledMarkID != nil { beginDrawing(tool) }
            else if shapeTool != tool {
                drawTool = tool
                shapeTool = tool
                clearDrawingSamples()
            }
        } label: {
            Canvas { context, size in
                let rect = CGRect(x: size.width / 2 - 9, y: size.height / 2 - 7, width: 18, height: 14)
                let points = tool.placesVertices ? Self.shapeSamplePoints(tool, in: rect)
                    : [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
                context.drawPDFTool(.cloud(points, spacing: 4, color: context.pdfToolColor(.primary)), size: size)
            }
            .frame(height: 28)
            .background(.quaternary, in: .rect(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(shapeTool == tool ? Color.accentColor : .secondary.opacity(0.3)) }
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(shapeTool == tool ? .isSelected : [])
    }

    private func shapeChoice(_ tool: ReaderPDFDrawingTool, icon: String, title: LocalizedStringKey) -> some View {
        let selected = shapeTool == tool
        return Button(title, systemImage: icon) {
            if styledMarkID == nil {
                beginDrawing(tool)
            } else {
                shapeTool = tool
                var style = shapeStyle
                if let ends = tool.lineEnds { style.ends = ends }
                shapeStyle = style
                queueAnnotationStyle(.shape(tool.kind, style))
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .tint(selected ? .accentColor : nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
        .disabled(styledMarkID != nil && (shapeTool?.lineEnds != nil) != (tool.lineEnds != nil))
    }
    #endif

    private func calloutControls(_ callout: Binding<ReaderPDFCallout>, style: Binding<ReaderPDFTextStyle>) -> some View {
        let geometry = callout.wrappedValue
        return Group {
            Canvas { context, size in
                context.drawPDFTool(ReaderPDFAnnotations.calloutPreview(geometry, style: style.wrappedValue, size: size),
                                    size: size, yUp: true)
            }
            .frame(height: 92)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .accessibilityLabel("Callout Preview")
            ReaderPDFTextProperties(style: style,
                                    textRole: .calloutText, allowsRotation: false, showsPreview: false, showsBackground: false)
            let borderColor = Binding(get: { callout.wrappedValue.borderColor ?? style.wrappedValue.foreground }, set: {
                callout.borderColor.wrappedValue = $0
            })
            ReaderPDFColorChoices(role: .calloutBorder, title: "Border Color", selection: borderColor, defaultColor: .black,
                                  presets: [.red, .black, .blue, .green])
            Text("Border Thickness").foregroundStyle(.secondary)
            HStack {
                Slider(value: callout.width, in: 0.5...24, step: 0.5).accessibilityLabel("Border Thickness")
                Text("\(geometry.width, format: .number) pt").monospacedDigit()
            }
            borderStyles(Binding(get: { geometry.borderLine ?? .solid }, set: { callout.borderLine.wrappedValue = $0 }))
            ReaderPDFColorChoices(role: .calloutBackground, title: "Background Color",
                                  selection: style.background, defaultColor: .clear,
                                  presets: [.white, .gray, .green, .blue], allowsClear: true)
            Picker("Arrowhead", selection: callout.ending) {
                Text("None").tag(ReaderPDFCallout.Ending.none)
                Text("Open Arrow").tag(ReaderPDFCallout.Ending.openArrow)
                Text("Closed Arrow").tag(ReaderPDFCallout.Ending.closedArrow)
            }
        }
    }

    private func shapePreview(_ tool: ReaderPDFDrawingTool, style: ReaderPDFShapeStyle) -> some View {
        Canvas { context, size in
            let bounds = CGRect(x: size.width / 2 - 42, y: size.height / 2 - 32, width: 84, height: 64)
            let points = [CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.minY)]
            let vertex = tool.placesVertices
                ? ReaderPDFVertexShape(points: Self.shapeSamplePoints(tool, in: bounds), closed: tool.closesVertices) : nil
            let artwork = ReaderPDFShapeDrawing.artwork(tool.kind, style: style, bounds: bounds,
                                                         endpoints: points, vertex: vertex)
            context.drawPDFTool(artwork, size: size)
        }
        .frame(height: 92)
        .background(.quaternary, in: .rect(cornerRadius: 8))
        .accessibilityLabel("Shape Preview")
    }

    private func shapeControls(_ tool: ReaderPDFDrawingTool, style properties: Binding<ReaderPDFShapeStyle>, closed: Bool) -> some View {
        Group {
            let widthLabel: LocalizedStringKey = tool == .polyline ? "Line Width" : "Stroke Width"
            Text(widthLabel).foregroundStyle(.secondary)
            HStack {
                Slider(value: properties.width, in: 0.5...24, step: 0.5).accessibilityLabel(widthLabel)
                Text("\(properties.wrappedValue.width, format: .number) pt").monospacedDigit()
            }
            if !tool.isCloud { borderStyles(properties.line, allowsScalloped: tool == .polygon || tool == .rectangle || tool == .ellipse) }
            if closed { hatchChoices(properties) }
            Text("Opacity").foregroundStyle(.secondary)
            HStack {
                Slider(value: properties.opacity, in: 0...1).accessibilityLabel("Opacity")
                Text(properties.wrappedValue.opacity, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
            ReaderPDFColorChoices(role: .stroke(tool), title: tool == .polyline ? "Color" : "Stroke Color",
                                  selection: properties.stroke, defaultColor: .red,
                                  presets: tool == .polyline ? [.red, .black, .blue, .green] : [.red, .black, .green],
                                  allowsClear: tool != .polyline)
            if closed {
                ReaderPDFColorChoices(role: .fill(tool), title: "Fill Color", selection: properties.fill, defaultColor: .clear,
                                      presets: [.white, .gray, Color(red: 0.74, green: 1, blue: 0.74)], allowsClear: true)
            }
        }
    }

    private static func shapeSamplePoints(_ tool: ReaderPDFDrawingTool, in rect: CGRect) -> [CGPoint] {
        let points: [CGPoint] = switch tool {
        case .freeformCloud: [.init(x: 0.08, y: 0.36), .init(x: 0.24, y: 0.14), .init(x: 0.56, y: 0.07),
                              .init(x: 0.83, y: 0.23), .init(x: 0.92, y: 0.52), .init(x: 0.77, y: 0.82),
                              .init(x: 0.43, y: 0.91), .init(x: 0.14, y: 0.72)]
        case .polygon: [.init(x: 0.05, y: 0.55), .init(x: 0.25, y: 0.09), .init(x: 0.78, y: 0.09),
                        .init(x: 0.95, y: 0.45), .init(x: 0.75, y: 0.91), .init(x: 0.25, y: 0.91)]
        default: [.init(x: 0.15, y: 0.10), .init(x: 0.85, y: 0.10), .init(x: 0.85, y: 0.90), .init(x: 0.15, y: 0.90)]
        }
        return points.map { CGPoint(x: rect.minX + rect.width * $0.x, y: rect.minY + rect.height * $0.y) }
    }

    private func borderStyles(_ selection: Binding<ReaderPDFShapeStyle.Line>, allowsScalloped: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Border Style").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(ReaderPDFShapeStyle.Line.allCases.filter { allowsScalloped || $0 != .scalloped }, id: \.self) { line in
                    Button {
                        selection.wrappedValue = line
                    } label: {
                        Canvas { context, size in
                            let start = CGPoint(x: 5, y: size.height - 5)
                            let end = CGPoint(x: size.width - 5, y: 5)
                            var path = Path()
                            path.move(to: start)
                            if line == .scalloped {
                                let dx = (end.x - start.x) / 3, dy = (end.y - start.y) / 3
                                for index in 0..<3 {
                                    let t = CGFloat(index)
                                    path.addQuadCurve(to: CGPoint(x: start.x + dx * (t + 1), y: start.y + dy * (t + 1)),
                                                      control: CGPoint(x: start.x + dx * (t + 0.1), y: start.y + dy * (t + 0.9)))
                                }
                            } else { path.addLine(to: end) }
                            context.stroke(path, with: .color(.primary), style: StrokeStyle(lineWidth: 1.25, dash: line.dashes))
                        }
                        .frame(width: 25, height: 25)
                        .background(selection.wrappedValue == line ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(line.rawValue)
                    .accessibilityAddTraits(selection.wrappedValue == line ? .isSelected : [])
                    .help(line.rawValue)
                }
            }
        }
    }

    private func hatchChoices(_ properties: Binding<ReaderPDFShapeStyle>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Hatch Patterns").foregroundStyle(.secondary)
                Spacer()
                if properties.wrappedValue.pattern != .none {
                    Button("Rotate") { properties.patternRotation.wrappedValue = ((properties.wrappedValue.patternRotation ?? 0) + 45) % 180 }
                        .buttonStyle(.borderless)
                }
            }
            HStack(spacing: 6) {
                ForEach([ReaderPDFShapeStyle.Pattern.none, .weave, .dots, .diagonal, .crosshatch, .stipple], id: \.self) { pattern in
                    Button {
                        properties.pattern.wrappedValue = pattern
                    } label: {
                        Canvas { context, size in
                            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
                            let artwork: ReaderPDFToolArtwork
                            if pattern == .none {
                                var symbol = ReaderPDFToolArtwork.rectangle(rect, color: context.pdfToolColor(.secondary),
                                                                           width: 1, oval: true)
                                symbol.append(.polyline(
                                    [CGPoint(x: rect.minX + 2, y: rect.maxY - 2), CGPoint(x: rect.maxX - 2, y: rect.minY + 2)],
                                    color: context.pdfToolColor(.red), width: 1))
                                artwork = symbol
                            } else {
                                let hatch = PDFAnnotationHatch(.init(rawValue: pattern.rawValue) ?? .none)
                                artwork = .hatch(hatch, bounds: rect, color: .init(red: 1, green: 1, blue: 1, alpha: 0.85))
                            }
                            context.drawPDFTool(artwork, size: size)
                        }
                        .frame(width: 25, height: 25)
                        .background(properties.wrappedValue.pattern == pattern ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pattern.rawValue)
                    .accessibilityAddTraits(properties.wrappedValue.pattern == pattern ? .isSelected : [])
                    .help(pattern.rawValue)
                }
            }
        }
    }

    private func markupControls(_ kind: ReaderPDFMark.Kind, color: Binding<ReaderPDFAnnotationStyle.Color?>) -> some View {
        Group {
            let sample = Color(cgColor: ReaderPDFAnnotations.markupToolColor(for: kind, selection: color.wrappedValue))
            Text("Sample").font(.title2)
                .foregroundStyle(kind == .highlight ? Color.black : Color.primary)
                .textRenderer(ReaderPDFMarkupPreview(kind: kind, color: sample))
                .frame(maxWidth: .infinity, minHeight: 85)
                .background {
                    if kind == .highlight { RoundedRectangle(cornerRadius: 8).fill(.white) }
                    else { RoundedRectangle(cornerRadius: 8).fill(.quaternary) }
                }
            ReaderPDFColorChoices(role: .markup(markupColorKey(kind)), title: "Color", selection: color,
                                  defaultColor: kind == .highlight ? .yellow : .orange,
                                  presets: [.yellow, .red, .orange, .green, .purple],
                                  swatchColor: { Color(cgColor: ReaderPDFAnnotations.markupToolColor(for: kind, selection: $0)) })
        }
    }

    private var isImmersivePDF: Bool {
        #if os(macOS)
        false
        #else
        controls?.hidden == true
        #endif
    }

    private var openingBackground: Color {
        #if os(macOS)
        Color(nsColor: ReaderPDFNavigationView.readingBackgroundColor)
        #else
        Color(uiColor: pdfView.backgroundColor)
        #endif
    }

    private var pdfDocumentContent: some View {
        #if os(iOS)
        let immersive = isImmersivePDF
        #endif
        return Group {
            if locked {
                ContentUnavailableView {
                    Label("Password Required", systemImage: "lock")
                } actions: {
                    VStack {
                        SecureField("PDF password", text: $password)
                            .frame(maxWidth: 240)
                            .onSubmit(unlock)
                        Button("Unlock", action: unlock).disabled(password.isEmpty)
                        if invalidPassword { Text("Incorrect password").foregroundStyle(.red) }
                    }
                }
            } else if document == nil {
                if loadFailed {
                    ContentUnavailableView("Could Not Read PDF", systemImage: "doc")
                } else {
                    openingBackground
                }
            } else {
                pdfSurface
                    #if os(macOS)
                    .offset(x: sidebarPlacement.offset)
                    .clipped()
                    .background(Color(nsColor: ReaderPDFNavigationView.readingBackgroundColor))
                    .onChange(of: pdfReadingInsets) { refreshSidebarPageBounds() }
                    .onChange(of: documentFingerprint) {
                        sidebarPlacement = PDFSidebarPlacement()
                        refreshSidebarPageBoundsAfterLayout()
                    }
                    #endif
                    #if os(macOS)
                    .overlay(alignment: .trailing) {
                        if verticalPositionRailWidth > 0, let document {
                            ReaderPDFScrollOverlay { positionRail(for: document) }
                                .frame(maxHeight: .infinity)
                                .background {
                                    Color(nsColor: ReaderPDFNavigationView.readingBackgroundColor)
                                        .allowsHitTesting(false)
                                }
                                .padding(.trailing, pdfSidebarInsets.trailing)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isTabActive, !showingPages, pane?.isVisible != false,
                           let document, document.pageCount > 0 {
                            macOSPositionBadge(for: document)
                                .padding(.trailing, pdfSidebarInsets.trailing + verticalPositionRailWidth + 12)
                                .padding(.bottom, 12)
                        }
                    }
                    #else
                    .overlayPreferenceValue(ReaderPageBookmarkHitRegions.self) { bookmarkHitRegions in
                        if showsPageTurnControls {
                            ReaderPageEdgeControls(canGoToPrevious: canTurnPage(false),
                                                   canGoToNext: canTurnPage(true),
                                                   trailingInset: showsPageEdgeControls ? positionRailInset : 0,
                                                   bookmarkHitRegions: bookmarkHitRegions) { right in
                                turnAdjacentPage(right, viewport: pdfView.pageTurnViewport)
                            }
                            .allowsHitTesting(!pdfView.usesStablePageTurns)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if showsPageEdgeControls, !usesCompactPositionFooter, !immersive, let document {
                            ReaderPDFScrollOverlay { positionRail(for: document) }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if (usesCompactPositionFooter || immersive),
                           let document, document.pageCount > 0 {
                            ReaderPDFScrollOverlay { compactPositionFooter(for: document, hidesWhenIdle: immersive) }
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if showsPageEdgeControls, !usesCompactPositionFooter, !immersive,
                           let document, document.pageCount > 0 {
                            positionBadge(for: document)
                        }
                    }
                    #endif
                    .overlay {
                        if waitingForFirstFrame {
                            openingBackground.transition(.identity).overlay {
                                if let retryOpening {
                                    VStack {
                                        Text("Could not display the requested PDF page.")
                                        Button("Try Again", action: retryOpening)
                                    }
                                }
                            }
                        }
                    }
                    .onAppear { pdfView.observePositionScroll(true) }
                    .onDisappear { pdfView.observePositionScroll(false) }
            }
        }
    }

    private var usesCompactPositionFooter: Bool { usesFullReader }

    private func refreshBookmarkCornersAfterLayout() {
        Task { @MainActor in
            await Task.yield()
            refreshBookmarkCorners()
            #if os(macOS)
            refreshSelectedAnnotationFrame()
            #endif
        }
    }

    private func refreshBookmarkCorners() {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        #endif
        let corners = pdfView.visibleBookmarkCorners(size: ReaderPageBookmarkButton.size)
        if scrollGeometry.corners != corners { scrollGeometry.corners = corners }
    }

    #if os(macOS)
    private func refreshSelectedAnnotationFrame() {
        refreshBodyTextFrame()
        var frame: CGRect?
        if var draft = textBoxDraft, let page = annotationPage(for: draft) {
            let bounds: CGRect
            if draft.callout != nil {
                draft.contents = String(noteText.prefix(4_000))
                draft.textStyle = textStyle
                ReaderPDFAnnotations.fitCalloutText(&draft, in: page.bounds(for: .cropBox))
                bounds = noteToEdit.map { draft.bounds.union($0.bounds) } ?? draft.bounds
            } else {
                bounds = noteToEdit.flatMap { renderedMarks[$0.id]?.bounds } ?? draft.bounds
            }
            frame = annotationFrame(bounds, on: page)
        } else if let styledMarkID, let annotation = renderedMarks[styledMarkID], let page = annotation.page {
            let mark = drawingPreview ?? marks.first { $0.id == styledMarkID }.map(previewingAnnotationStyle)
            let bounds = if let mark, mark.callout != nil { mark.bounds }
                else if let drawingPreview { ReaderPDFAnnotations.drawingBounds(for: drawingPreview) }
                else { annotation.bounds }
            frame = annotationFrame(bounds, on: page)
        }
        if selectedAnnotationFrame != frame { selectedAnnotationFrame = frame }
    }

    @ViewBuilder
    private var annotationSelectionOutline: some View {
        if isTabActive, !showingPages, textBoxDraft == nil, selectedAnnotationFrame != nil,
           let styledMarkID, let annotation = renderedMarks[styledMarkID], let page = annotation.page,
           let mark = drawingPreview ?? marks.first(where: { $0.id == styledMarkID }).map(previewingAnnotationStyle),
           mark.kind.isTextMarkup || mark.hasDrawingHandles || showsNoteProperties {
            ReaderPDFSelectionOutline(pdfView: pdfView) {
                if mark.kind.isTextMarkup {
                    let boxes = ReaderPDFAnnotations.markupTextRegions(for: mark).map {
                        annotationFrame($0, on: page).insetBy(dx: -1, dy: -1)
                    }
                    return .init(boxes: boxes, markup: true)
                }
                let bounds = mark.callout != nil ? mark.bounds :
                    (drawingPreview.map { ReaderPDFAnnotations.drawingBounds(for: $0) } ?? annotation.bounds)
                let frame = annotationFrame(bounds, on: page)
                let boxes = mark.kind == .arrow || mark.vertexShape != nil ? [] : [Self.drawingOutlineFrame(frame)]
                let handles = drawingHandles(for: mark, in: frame).map { handle, point -> ReaderPDFSelectionOutline.Handle in
                    if mark.callout != nil, case .endpoint = handle { return .init(point: point, round: true) }
                    return .init(point: point)
                }
                return .init(boxes: boxes, handles: handles)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private enum DrawingHandle {
        case endpoint(Int)
        case calloutWidth(fromMinimum: Bool)
        case edge(horizontal: Int, vertical: Int)
    }

    private enum DrawingHit {
        case move
        case resize(DrawingHandle)
    }

    private static func drawingOutlineFrame(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: -3, dy: -3)
    }

    private static func textOutlineFrame(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: -2.5, dy: -2.5)
    }

    private func drawingHandles(for mark: ReaderPDFMark, in frame: CGRect) -> [(DrawingHandle, CGPoint)] {
        if let callout = mark.callout, let page = annotationPage(for: mark) {
            let resize = [true, false].map { fromMinimum in
                (DrawingHandle.calloutWidth(fromMinimum: fromMinimum),
                 calloutWidthHandlePoint(mark.bounds, on: page, fromMinimum: fromMinimum))
            }
            let leader: [(DrawingHandle, CGPoint)] = [callout.tip, callout.knee].enumerated().map { index, point in
                (.endpoint(index), viewPoint(pdfView.convert(point, from: page)))
            }
            return resize + leader
        }
        let points = mark.vertexShape?.points ?? (mark.kind == .arrow ? mark.paths?.first : nil)
        if let endpoints = points, let page = annotationPage(for: mark) {
            return endpoints.enumerated().map { (.endpoint($0.offset), viewPoint(pdfView.convert($0.element, from: page))) }
        }
        guard mark.hasDrawingHandles else { return [] }
        return Self.edgeHandles(in: frame)
    }

    private func calloutWidthHandlePoint(_ bounds: CGRect, on page: PDFPage, fromMinimum: Bool) -> CGPoint {
        let center = viewPoint(pdfView.convert(CGPoint(x: bounds.midX, y: bounds.midY), from: page))
        let x = fromMinimum ? bounds.minX : bounds.maxX
        let edge = viewPoint(pdfView.convert(CGPoint(x: x, y: bounds.midY), from: page))
        let dx = edge.x - center.x
        let dy = edge.y - center.y
        let distance = max(hypot(dx, dy), 0.01)
        return CGPoint(x: edge.x + 3 * dx / distance, y: edge.y + 3 * dy / distance)
    }

    private static func edgeHandles(in frame: CGRect) -> [(DrawingHandle, CGPoint)] {
        let outline = drawingOutlineFrame(frame)
        let xs = [outline.minX, outline.midX, outline.maxX]
        let ys = [outline.minY, outline.midY, outline.maxY]
        return xs.indices.flatMap { x in
            ys.indices.compactMap { y in
                x == 1 && y == 1 ? nil : (.edge(horizontal: x - 1, vertical: y - 1), CGPoint(x: xs[x], y: ys[y]))
            }
        }
    }

    private func drawingHandle(at point: CGPoint, for mark: ReaderPDFMark, in frame: CGRect) -> DrawingHandle? {
        let nearest = drawingHandles(for: mark, in: frame)
            .map { (handle: $0.0, distance: hypot($0.1.x - point.x, $0.1.y - point.y)) }
            .min { $0.distance < $1.distance }
        guard let nearest, nearest.distance <= 9 else { return nil }
        return nearest.handle
    }

    private func selectedDrawingHit(at point: CGPoint, for mark: ReaderPDFMark, in frame: CGRect) -> DrawingHit? {
        guard mark.hasDrawingHandles, !frame.isEmpty else { return nil }
        let location = viewPoint(point)
        if let handle = drawingHandle(at: location, for: mark, in: frame) { return .resize(handle) }
        if mark.kind == .arrow || mark.callout != nil || mark.vertexShape != nil {
            return annotation(at: point)?.id == mark.id ? .move : nil
        }
        return Self.drawingOutlineFrame(frame).insetBy(dx: -1, dy: -1).contains(location) ? .move : nil
    }

    private static func resizeCursor(horizontal: Int, vertical: Int) -> NSCursor {
        let position: NSCursor.FrameResizePosition? = switch (horizontal, vertical) {
        case (-1, -1): .topLeft
        case (0, -1): .top
        case (1, -1): .topRight
        case (-1, 0): .left
        case (1, 0): .right
        case (-1, 1): .bottomLeft
        case (0, 1): .bottom
        case (1, 1): .bottomRight
        default: nil
        }
        guard let position else { return .arrow }
        return .frameResize(position: position, directions: .all)
    }

    private func drawingResizeCursor(for handle: DrawingHandle, mark: ReaderPDFMark, frame: CGRect) -> NSCursor {
        switch handle {
        case .edge(let horizontal, let vertical):
            return Self.resizeCursor(horizontal: horizontal, vertical: vertical)
        case .calloutWidth(let fromMinimum):
            guard let page = annotationPage(for: mark) else { return .resizeLeftRight }
            let edge = calloutWidthHandlePoint(mark.bounds, on: page, fromMinimum: fromMinimum)
            let opposite = calloutWidthHandlePoint(mark.bounds, on: page, fromMinimum: !fromMinimum)
            return Self.inlineTextResizeCursor(at: edge, opposite: opposite)
        case .endpoint:
            if mark.callout != nil { return .crosshair }
            let endpoints = drawingHandles(for: mark, in: frame).map(\.1)
            guard endpoints.count == 2 else { return .crosshair }
            let dx = endpoints[1].x - endpoints[0].x
            let dy = endpoints[1].y - endpoints[0].y
            let angle = atan2(abs(dy), abs(dx))
            let horizontal = angle > 3 * .pi / 8 ? 0 : dx < 0 ? -1 : 1
            let vertical = angle < .pi / 8 ? 0 : dy < 0 ? -1 : 1
            return Self.resizeCursor(horizontal: horizontal, vertical: vertical)
        }
    }

    private func annotationCursor(at point: CGPoint) -> NSCursor? {
        let toolCursor = isTabActive && pdfView.page(for: point, nearest: false) != nil ? activePDFToolCursor : nil
        if offersBodyTextSelection, let frame = liveBodyTextFrame {
            let location = viewPoint(point)
            let outline = editsBodyText ? bodyTextOutlineFrame(frame) : bodyTextMoveOutline(frame)
            for side in [-1, 1] {
                let x = side < 0 ? outline.minX : outline.maxX
                if abs(location.x - x) <= 9, abs(location.y - outline.midY) <= 9 {
                    return Self.resizeCursor(horizontal: side, vertical: 0)
                }
            }
            if !editsBodyText { return outline.contains(location) ? .openHand : toolCursor }
            if outline.insetBy(dx: -5, dy: -5).contains(location),
               !outline.insetBy(dx: 5, dy: 5).contains(location) { return .openHand }
            return outline.contains(location) ? .iBeam : toolCursor
        }
        guard (pane?.isVisible ?? isTabActive), !showingPages, !choosingOCRRegion, textBoxDraft == nil,
              stickyNoteDraft == nil else { return nil }
        let location = viewPoint(point)
        if let frame = pageImageFrame, hasPageImageTool {
            if let handle = pageImageHandle(at: location, in: frame) { return pageContentCursor(handle) }
            if Self.drawingOutlineFrame(frame).insetBy(dx: -5, dy: -5).contains(location) { return .openHand }
        }
        if let frame = directPageLinkFrame, !pickingPageLinkDestination {
            if let handle = pageImageHandle(at: location, in: frame, handleInset: 3) { return pageContentCursor(handle) }
            if Self.drawingOutlineFrame(frame).insetBy(dx: -5, dy: -5).contains(location) { return .openHand }
        }
        if pageContentTool != nil || editsBodyText { return toolCursor }
        guard placementPanel == nil || replacingPlacement != nil || isPlacingStamps,
              let frame = selectedAnnotationFrame, !frame.isEmpty,
              let mark = marks.first(where: { $0.id == styledMarkID }) else { return toolCursor }
        if handlesAnnotationDrag, let hit = selectedDrawingHit(at: point, for: mark, in: frame) {
            switch hit {
            case .resize(let handle): return drawingResizeCursor(for: handle, mark: mark, frame: frame)
            case .move: return .openHand
            }
        }
        guard drawTool == nil else { return toolCursor }
        if let handles = inlineTextResizeHandles(for: mark) {
            if let edge = [handles.first, handles.last].first(where: {
                abs($0.x - location.x) <= 9 && abs($0.y - location.y) <= 9
            }) {
                return Self.inlineTextResizeCursor(at: edge, opposite: edge == handles.first ? handles.last : handles.first)
            }
            return Self.textOutlineFrame(frame).contains(location) ? .openHand : toolCursor
        }
        return mark.isStickyNote && frame.contains(location) ? .openHand : toolCursor
    }

    private var activePDFToolCursor: NSCursor? {
        if pickingPageLinkDestination { return ReaderPDFToolCursor.linkDestination.cursor }
        if editsBodyText { return ReaderPDFToolCursor.editText.cursor }
        switch pageContentTool ?? directlySelectedPageTool {
        case .image: return ReaderPDFToolCursor.image.cursor
        case .link: return ReaderPDFToolCursor.link.cursor
        case .redact: return ReaderPDFToolCursor.redact.cursor
        case nil: break
        }
        if offersBodyTextSelection, bodyTextHoverTarget != nil { return ReaderPDFToolCursor.editText.cursor }
        if placingNote { return ReaderPDFToolCursor.note.cursor }
        if let placementPanel, replacingPlacement == nil {
            if isPlacingStamps { return ReaderPDFToolCursor.stamp.cursor }
            if placementPanel == .signature, selectedSignature != nil { return ReaderPDFToolCursor.signature.cursor }
            if placementPanel == .date { return ReaderPDFToolCursor.text.cursor }
            if placementPanel.indicator != nil { return .crosshair }
        }
        if let markupTool, styledMarkID == nil {
            switch markupTool {
            case .highlight: return ReaderPDFToolCursor.highlight.cursor
            case .underline: return ReaderPDFToolCursor.underline.cursor
            case .squiggly: return ReaderPDFToolCursor.squiggly.cursor
            case .strikeOut: return ReaderPDFToolCursor.strikeOut.cursor
            default: break
            }
        }
        guard let drawTool else { return nil }
        let cursor: ReaderPDFToolCursor = switch drawTool {
        case .pencil, .freehand: .pen
        case .textBox, .callout: .text
        case .rectangle, .cloud, .freeformCloud, .polyline, .polygon: .rectangle
        case .ellipse: .ellipse
        case .line: .line
        case .arrow: .arrow
        case .doubleArrow: .doubleArrow
        }
        return cursor.cursor
    }

    private func inlineTextResizeHandles(for mark: ReaderPDFMark) -> (first: CGPoint, last: CGPoint)? {
        guard isTabActive, showsTextProperties, mark.callout == nil, mark.kind == .textBox || mark.isInlineNote,
              let annotation = renderedMarks[mark.id], let page = annotation.page else { return nil }
        let style = previewingAnnotationStyle(mark).textStyle ?? textStyle
        let sideways = style.rotation % 180 != 0
        return (textWidthHandlePoint(annotation.bounds, on: page, sideways: sideways, fromMinimum: true),
                textWidthHandlePoint(annotation.bounds, on: page, sideways: sideways, fromMinimum: false))
    }

    private static func inlineTextResizeCursor(at edge: CGPoint, opposite: CGPoint) -> NSCursor {
        let dx = edge.x - opposite.x
        let dy = edge.y - opposite.y
        if abs(dx) >= abs(dy) { return resizeCursor(horizontal: dx < 0 ? -1 : 1, vertical: 0) }
        return resizeCursor(horizontal: 0, vertical: dy < 0 ? -1 : 1)
    }

    private func inlineTextDragCursor() -> NSCursor? {
        if let drag = pageImageDrag { return pageContentCursor(drag, moving: .closedHand) }
        if draggingBodyText { return .closedHand }
        if let drag = pageLinkDrag?.geometry {
            return drag.isMoving ? .closedHand : Self.resizeCursor(horizontal: drag.horizontal, vertical: drag.vertical)
        }
        if let resizingBodyText { return Self.resizeCursor(horizontal: resizingBodyText, vertical: 0) }
        if let resize = textResize, let mark = marks.first(where: { $0.id == styledMarkID }),
           let handles = inlineTextResizeHandles(for: mark) {
            return resize.fromMinimum ? Self.inlineTextResizeCursor(at: handles.first, opposite: handles.last)
                : Self.inlineTextResizeCursor(at: handles.last, opposite: handles.first)
        }
        return textDragOffset == .zero ? nil : .closedHand
    }

    private func editingOverlayOwnsPointer(at location: CGPoint) -> Bool {
        let point = viewPoint(location)
        if canEditBodyText, let frame = selectedPageLinkDragFrame,
           Self.drawingOutlineFrame(frame).insetBy(dx: -5, dy: -5).contains(point) {
            return true
        }
        guard isTabActive, !showingPages, textBoxDraft == nil,
              let frame = selectedAnnotationFrame, let mark = marks.first(where: { $0.id == styledMarkID }),
              let handles = inlineTextResizeHandles(for: mark) else { return false }
        if Self.textOutlineFrame(frame).contains(point) { return true }
        return [handles.first, handles.last].contains {
            abs(point.x - $0.x) <= 9 && abs(point.y - $0.y) <= 9
        }
    }

    private var handlesAnnotationDrag: Bool {
        tools != .edit && (pane?.isVisible ?? isTabActive) && !showingPages && !pansPDF && !editsBodyText && !placingNote && !erasingInk
            && textBoxDraft == nil && !choosingOCRRegion && markupTool == nil && pageContentTool == nil
            && (drawTool == nil || drawTool == .freehand || drawTool?.kind.isShape == true)
    }

    private var splitPageOrganizerToolbar: some View {
        pdfLeadingTools
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: ReaderPresentation.toolbarHeight, alignment: .leading)
            .background(.bar)
    }

    #endif

    private func bookmarks(onPage index: Int) -> Set<String> {
        guard pageIDs.indices.contains(index), let bookmarkPanel else { return [] }
        return bookmarkPanel.list.pdfIDsByPage[pageIDs[index]] ?? []
    }

    @ViewBuilder
    private var pageBookmarkMarkers: some View {
        #if os(macOS)
        let available = true
        #else
        let available = UIDevice.current.userInterfaceIdiom == .pad && tools == .read
        #endif
        if available, isTabActive, !showingPages, drawTool == nil, !choosingOCRRegion, let toolbar = bookToolbar {
            ZStack {
                ForEach(scrollGeometry.corners.keys.sorted(), id: \.self) { index in
                    if let corner = scrollGeometry.corners[index] {
                        let ids = bookmarks(onPage: index)
                        #if os(macOS)
                        let showsUnmarked = true
                        #else
                        let showsUnmarked = !isImmersivePDF && !selectedText
                        #endif
                        if showsUnmarked || !ids.isEmpty {
                            ReaderPageBookmarkButton(ids: ids, enabled: toolbar.canBookmark, remove: toolbar.removeBookmarks) {
                                if let document, let page = document.page(at: index),
                                   let location = pageLocation(at: index, in: document, point: pdfView.readingPagePoint(on: page)) {
                                    #if os(macOS)
                                    controls?.show()
                                    sidebarSection = .bookmarks
                                    onAddBookmark?(location, bookmarkDetails(at: location).chapter, true)
                                    #else
                                    onAddBookmark?(location, bookmarkDetails(at: location).chapter, false)
                                    #endif
                                }
                            }
                            .accessibilityIdentifier("ReaderPDFCornerBookmark-\(index)")
                            .position(x: corner.midX, y: corner.midY)
                        }
                    }
                }
            }
        }
    }

    #if os(iOS)
    private var positionRailInset: CGFloat {
        guard !usesCompactPositionFooter, !isImmersivePDF, !locked,
              let document, hasPositionRail(pageStops(for: document)) else { return 0 }
        return ReaderPDFPositionRail.width
    }

    private var positionRailVisible: Bool { !isImmersivePDF }
    #endif

    private func hasPositionRail(_ stops: PDFPageStops) -> Bool {
        mode.readerIsContinuous ? scrollGeometry.hasMetrics : stops.count > 1
    }

    private func pageStops(for document: PDFDocument) -> PDFPageStops {
        #if os(macOS)
        return .init(pageCount: document.pageCount, spread: mode.readerShowsSpread, cover: showsFirstPageAlone)
        #else
        return .init(pageCount: document.pageCount, spread: !mode.readerIsContinuous && mode.readerShowsSpread,
                     cover: pdfView.displaysAsBook)
        #endif
    }

    @ViewBuilder
    private func positionRail(for document: PDFDocument) -> some View {
        let stops = pageStops(for: document)
        let scroll = mode.readerIsContinuous ? scrollGeometry.metrics : nil
        #if os(macOS)
        let visible = true
        #else
        let visible = positionRailVisible
        #endif
        if hasPositionRail(stops) {
            ReaderPDFPositionRail(fraction: scroll?.fraction ?? stops.fraction(for: pageIndex),
                                  visibleFraction: scroll?.visibleFraction,
                                  pageLabel: { fraction in
                                      let target = scroll == nil ? fraction : nil
                                      let range = target.flatMap { stops.pages(at: $0) } ?? stops.pages(containing: pageIndex)
                                      return positionDescription(range, in: document)
                                  },
                                  seek: { seekPositionRail($0, stops: stops) },
                                  step: { stepPositionRail($0, stops: stops) },
                                  visible: visible)
                .padding(.top, ReaderPDFPositionRail.topInset)
                .padding(.bottom, ReaderPDFPositionRail.bottomInset)
                .id(PositionRailIdentity(fingerprint: documentFingerprint, mode: mode))
        }
    }

    #if os(iOS)
    private func compactPositionFooter(for document: PDFDocument, hidesWhenIdle: Bool) -> some View {
        let stops = pageStops(for: document)
        let showsOptions = usesCompactPositionFooter && isTabActive
        let trailingControlWidth: CGFloat = showsOptions ? 48 : 0
        return VStack(spacing: 0) {
            if hasPositionRail(stops), let pages = stops.pages(containing: pageIndex) {
                let fraction = mode.readerIsContinuous ? scrollGeometry.metrics?.fraction : nil
                ReaderEbookProgressBar(position: pdfProgressPosition(pages, in: document, fraction: fraction),
                                       preview: { value in
                                           guard let target = stops.pages(at: value) else { return nil }
                                           return pdfProgressPosition(target, in: document)
                                       },
                                       prepare: { _ in },
                                       seek: { seekPositionRail($0, stops: stops) },
                                       step: { stepPositionRail($0, stops: stops) },
                                       rightToLeft: false, visible: canUsePageArrows, floating: true,
                                       hidesWhenIdle: hidesWhenIdle, trailingControlWidth: trailingControlWidth,
                                       inBottomStatusArea: true,
                                       registersPDFOverlay: true,
                                       pageJump: .init(count: document.pageCount, labels: { pdfPageLabels(in: document) },
                                                       go: { jumpToVisiblePage($0, in: document) }))
                    .padding(.horizontal, 8)
                    .id(documentFingerprint)
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: ReaderEbookProgressBar.bottomStatusHeight)
        .overlay(alignment: .leading) {
            if showsOptions && canUsePageArrows {
                ReaderEbookFooterHistoryButton(canGoBack: jumpHistory.canGoBack, canGoForward: jumpHistory.canGoForward,
                                              previousPage: historyPage(for: .backward), nextPage: historyPage(for: .forward),
                                              goBack: { goThroughHistory(back: true) }, goForward: { goThroughHistory(back: false) })
                    .padding(.leading, 12)
            }
        }
        .overlay(alignment: .trailing) {
            if showsOptions {
                pdfFooterOptions(for: document)
                    .padding(.trailing, 12)
            }
        }
    }

    private func pdfFooterOptions(for document: PDFDocument) -> some View {
        Menu {
            shareToolbarButton
            searchToolbarButton
            ReaderSidebarToggle(section: $localSidebarSection)
            displayOptionsMenu
            moreToolsActions(document, includesAI: true)
        } label: {
            ReaderRoundButtonLabel(symbol: "ellipsis")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reading Options")
        .accessibilityIdentifier("ReaderPDFReadingOptions")
    }
    #endif

    private func pdfPageLabels(in document: PDFDocument) -> [String?] {
        (0..<document.pageCount).map { document.page(at: $0)?.label }
    }

    #if os(iOS)
    private func pdfProgressPosition(_ pages: ClosedRange<Int>, in document: PDFDocument,
                                     fraction: Double? = nil) -> ReaderEbookPosition {
        var position = ReaderEbookPosition(fraction: fraction ?? pageStops(for: document).fraction(for: pages.lowerBound),
                                           label: .pages(pages, count: document.pageCount))
        let labels = pages.compactMap { index in
            document.page(at: index)?.label.map { (label: $0, differs: $0 != String(index + 1)) }
        }
        if labels.contains(where: \.differs) {
            position.authoredPage = labels.map(\.label).joined(separator: ", ")
        }
        return position
    }

    private func positionBadge(for document: PDFDocument, compactFooter: Bool = false) -> some View {
        let range = pageStops(for: document).pages(containing: pageIndex)
        let description = positionDescription(range, in: document)
        return Button(action: openPageJump) {
            Group {
                if let range, range.lowerBound < range.upperBound {
                    Text("\(range.lowerBound + 1)–\(range.upperBound + 1) / \(document.pageCount)")
                } else {
                    Text("\(pageIndex + 1) / \(document.pageCount)")
                }
            }
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 10)
            .frame(minHeight: compactFooter ? 36 : 34)
            .foregroundStyle(compactFooter ? Color.secondary : Color.primary)
            .background {
                if !compactFooter { Capsule().fill(.regularMaterial) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(description)
        .accessibilityLabel("Go to page")
        .accessibilityValue(description)
        .accessibilityIdentifier("ReaderPDFPagePosition")
        .padding(compactFooter ? 0 : 8)
    }
    #endif

    #if os(macOS)
    private func macOSPositionBadge(for document: PDFDocument) -> some View {
        let current = min(max(0, pageIndex), document.pageCount - 1)
        let description = positionDescription(current...current, in: document)
        return Button(action: openPageJump) {
            Text("\(current + 1) of \(document.pageCount)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(.regularMaterial, in: .rect(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15)) }
                .contentShape(.rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
        .help("Go to Page")
        .accessibilityLabel("Go to page")
        .accessibilityValue(description)
        .accessibilityIdentifier("ReaderPDFPagePosition")
    }
    #endif

    private struct PositionRailIdentity: Hashable {
        let fingerprint: String
        let mode: PDFDisplayMode
    }

    private func seekPositionRail(_ fraction: Double, stops: PDFPageStops) {
        if mode.readerIsContinuous {
            activatePositionPane()
            readerDidNavigate()
            pdfView.clearOCRSelection()
            pdfView.clearPassageHighlights()
            pdfView.scrollToPositionFraction(fraction)
            captureReadingScroll()
        } else if let target = stops.pages(at: fraction), !target.contains(pageIndex) {
            activatePositionPane()
            go(to: target.lowerBound, viewport: mode == .twoUp ? pdfView.pageTurnViewport : nil)
        }
    }

    private func stepPositionRail(_ forward: Bool, stops: PDFPageStops) {
        guard let page = stops.nextPage(from: pageIndex, forward: forward) else { return }
        activatePositionPane()
        if mode.readerIsContinuous || pdfView.usesStablePageTurns { turnWithArrow(forward) }
        else { go(to: page) }
    }

    private func positionDescription(_ range: ClosedRange<Int>?, in document: PDFDocument) -> Text {
        guard let range else { return Text("Page \(pageIndex + 1) of \(document.pageCount)") }
        if range.lowerBound < range.upperBound {
            return Text("Pages \(range.lowerBound + 1)–\(range.upperBound + 1) of \(document.pageCount)")
        }
        let number = range.lowerBound + 1
        if let label = document.page(at: range.lowerBound)?.label, label != String(number) {
            return Text("Page label \(label), page \(number) of \(document.pageCount)")
        }
        return Text("Page \(number) of \(document.pageCount)")
    }

    private func activatePositionPane() {
        #if os(macOS)
        pane?.activate()
        #endif
    }

    private func openPageJump() {
        activatePositionPane()
        showingPageJump = true
    }

    private var canUsePageArrows: Bool {
        #if os(macOS)
        guard !showingPages, pane?.isVisible != false else { return false }
        #endif
        return isTabActive && drawTool == nil && !choosingOCRRegion && !placingNote && placementPanel == nil
    }

    private var showsPageEdgeControls: Bool {
        #if os(macOS)
        let visible = pane?.isVisible ?? isTabActive
        #else
        if UIDevice.current.userInterfaceIdiom == .pad && controls?.hidden == true { return false }
        let visible = isTabActive
        #endif
        return visible && drawTool == nil && !choosingOCRRegion && !placingNote && placementPanel == nil
    }

    #if os(iOS)
    private var showsPageTurnControls: Bool {
        if UIDevice.current.userInterfaceIdiom == .pad { return canUsePageArrows }
        return showsPageEdgeControls
    }
    #endif

    #if os(macOS)
    private var canFocusPageArrows: Bool { canUsePageArrows && pane?.isReading != false }

    private func handlePageKey(_ right: Bool, repeating: Bool) {
        pdfView.pageKey(right, repeating: repeating, turn: turnWithArrow)
    }
    #endif

    private func turnWithArrow(_ right: Bool) {
        turnAdjacentPage(right, viewport: nil)
    }

    private func turnAdjacentPage(_ right: Bool, viewport: PDFPageTurnViewport?) {
        if mode.readerIsContinuous || pdfView.usesStablePageTurns {
            guard let page = adjacentPDFPage(right) else { return }
            let viewport = viewport ?? pdfView.pageTurnViewport
            pdfView.requestPageStep(to: page, viewport: viewport) {
                navigate(preservesOCRCitation: true) {
                    pdfView.go(toAdjacentReaderPage: page, viewport: viewport)
                }
            }
            return
        }
        navigate(preservesOCRCitation: true) {
            if right { pdfView.goToNextPage(nil) }
            else { pdfView.goToPreviousPage(nil) }
        }
    }

    #if os(iOS)
    private func pageSlideDestination(forward: Bool) -> PDFPage? {
        guard canUsePageArrows, pdfView.usesStablePageTurns else { return nil }
        return adjacentPDFPage(forward)
    }
    #endif

    #if os(iOS)
    private func canTurnPage(_ right: Bool) -> Bool {
        if mode == .singlePageContinuous || pdfView.usesStablePageTurns { return adjacentPDFPage(right) != nil }
        return right ? pdfView.canGoToNextPage : pdfView.canGoToPreviousPage
    }
    #endif

    private func adjacentPDFPage(_ right: Bool) -> PDFPage? {
        guard let document, let page = pdfView.readingCurrentPage else { return nil }
        let current = document.index(for: page)
        guard (0..<document.pageCount).contains(current) else { return nil }
        guard let adjacent = pageStops(for: document).nextPage(from: current, forward: right) else { return nil }
        return document.page(at: adjacent)
    }

    private var platformPDFView: ReaderPDFPlatformView {
        #if os(macOS)
        let selectsReaderWords = isTabActive && !showingPages && canExtractText && drawTool == nil
            && !pansPDF && !erasingInk && !choosingOCRRegion && !editsBodyText && (pageContentTool == nil || selectingRedactionText)
        let handlesPageClick = !placingNote && stickyNoteDraft == nil && !erasingInk && textBoxDraft == nil
            && !pansPDF && !editsBodyText && pageContentTool == nil
        #else
        let selectsReaderWords = isTabActive && !showingPages && canExtractText && drawTool == nil && !choosingOCRRegion
            && iPadContentTool == nil && !offersIPadPDFInsertionMenu
        #endif
        let recognizeWord: ReaderPDFNavigationView.RecognizedWordFinder = { page, point, completion in
            findRecognizedWord(page, point, completion)
        }
        let annotateSelection: ((ReaderPDFMark.Kind) -> Void)? = selectsReaderWords && canAnnotate && !writingMarks
            ? { kind in
                if kind == .note { addNoteAtSelection() }
                else { addMark(kind) }
            } : nil
        let translate: (() -> Void)? = if isTabActive { { translateSelection() } } else { nil }
        let placedCursor: () -> Void = { [weak controls, speech, speechID] in
            selectionReadingContinuation = nil
            speech.stopReading(for: speechID)
            controls?.show()
        }
        let readAloud: ((ReaderPDFSpeech.Origin) -> Void)? = if isTabActive && canExtractText {
            { readPDF($0) }
        } else { nil }
        let addSelection: (() -> Void)? = if isTabActive && canExtractText && document?.isEncrypted == false && saveReaderNoteExcerpt != nil {
            { saveExcerpt() }
        } else { nil }
        #if os(iOS)
        let toggleControls: (() -> Void)? = if isTabActive && !showingPages && drawTool == nil && !choosingOCRRegion,
                                              iPadContentTool == nil, let controls {
            { [weak controls, weak navigationInput] in
                navigationInput?.reset()
                controls?.toggle()
            }
        } else { nil }
        #endif
        #if os(macOS)
        let keyboardTurn: ((Bool, Bool) -> Void)? = if canUsePageArrows {
            { right, isRepeat in handlePageKey(right, repeating: isRepeat) }
        } else { nil }
        let textMarkup: ReaderPDFPlatformView.TextMarkup?
        if selectsReaderWords, pane?.isReading != false, canAnnotate, let markupTool, styledMarkID == nil {
            let color = selectedMarkupColor(for: markupTool)
            textMarkup = .init(makeMarks: { selection, recognized in
                textMarks(markupTool, color: color, selection: selection, recognized: recognized)
            }, save: { marks in
                guard canAnnotate, !marks.isEmpty else { return }
                pdfView.holdTextMarkupWhileSaving(marks)
                persist(marks)
            })
        } else {
            textMarkup = nil
        }
        let selectAnnotation: ((CGPoint, Int) -> Bool)? = if offersBodyTextSelection {
            { location, clicks in
                if pickingPageLinkDestination { return false }
                if editsBodyText { return editBodyText(at: location, clickCount: clicks) }
                if canEditBodyText, pageLink(at: location) != nil {
                    selectPageLink(at: location)
                    return true
                }
                if selectedPageLink != nil { clearSelectedPageLink() }
                if let frame = pageImageFrame, Self.drawingOutlineFrame(frame).insetBy(dx: -5, dy: -5).contains(viewPoint(location)) {
                    return false
                }
                if let frame = liveBodyTextFrame,
                   bodyTextMoveOutline(frame).insetBy(dx: -8, dy: -8).contains(viewPoint(location)) { return false }
                return selectBodyTextForMove(at: location) || selectPageImageDirectly(at: location)
            }
        } else if tools != .edit && !editsBodyText && (pane?.isVisible ?? isTabActive) && !showingPages
            && (handlesPageClick || textBoxDraft != nil) && canAnnotate && drawTool == nil
            && !choosingOCRRegion {
            { selectAnnotation(at: $0, clickCount: $1) }
        } else { nil }
        let dragNote: ((CGPoint) -> ReaderPDFNoteDrag?)? = if handlesAnnotationDrag {
            { point in drawingDrag(at: point) ?? (drawTool == nil ? stickyNoteDrag(at: point) : nil) }
        } else { nil }
        let pickingOutline = outlineDestination != nil && isTabActive && !showingPages
        let pickDestination: ((CGPoint) -> Void)? = if pickingOutline {
            { point in pickOutlineDestination(at: point) }
        } else { nil }
        let cursor: ((CGPoint) -> NSCursor?)? = if (pane?.isVisible ?? isTabActive) && !showingPages {
            { point in annotationCursor(at: point) }
        } else { nil }
        let exitTool: (() -> Void)?
        if pickingOutline {
            exitTool = { outlineDestination = nil }
        } else if isTabActive && (pane?.isReading ?? true) && !showingPages && !searchFocused
            && (tools != .read || pansPDF || choosingOCRRegion || hasAnnotationMode) {
            exitTool = { exitPDFToolMode() }
        } else {
            exitTool = nil
        }
        let hoverBodyText: ((CGPoint?) -> Void)? = if offersBodyTextSelection {
            { updateBodyTextHover(at: $0) }
        } else { nil }
        let editObject: ((ReaderPDFObjectKey) -> Bool)? = if canDeletePageImage || styledMarkID != nil || canPastePDFObject
            || editHistory.next(undoing: true) != nil || editHistory.next(undoing: false) != nil {
            { performPDFObjectKey($0) }
        } else { nil }
        let objectMenu: ((CGPoint) -> ReaderPDFObjectMenu?)? = if isTabActive && !showingPages {
            { pageLinkContextMenu(at: $0) ?? imageContextMenu(at: $0) ?? annotationContextMenu(at: $0) }
        } else { nil }
        return ReaderPDFPlatformView(view: pdfView, followLink: followInternalLink, openWebLink: { openURL($0) },
                                     translateSelection: translate, readAloud: readAloud, placedCursor: placedCursor, addSelectionToNote: addSelection,
                                     canFindRecognizedWord: canFindRecognizedWord, findRecognizedWord: recognizeWord,
                                     annotateSelection: annotateSelection,
                                     highlightSelection: { color in
                                         let rgb = color.epubColor().channels
                                         addMark(.highlight, overrideColor: .init(red: rgb.x, green: rgb.y, blue: rgb.z, alpha: 0.32))
                                     },
                                     textMarkup: textMarkup,
                                     pickOutline: pickDestination,
                                     selectAnnotation: selectAnnotation,
                                     dragNote: dragNote,
                                     annotationCursor: cursor,
                                     eraserCursor: erasingInk && isTabActive && !showingPages
                                         ? ReaderPDFToolCursor.eraser(diameter: eraserSize) : nil,
                                     suppressDetectedDataHover: tools.suppressesDetectedDataHover && isTabActive && !showingPages,
                                     exitTool: exitTool,
                                     hoverBodyText: hoverBodyText,
                                     editingOverlayOwnsPointer: editingOverlayOwnsPointer(at:),
                                     forwardsEditorScroll: pageLinkToolActive || selectedPageLink != nil,
                                     inlineTextDragCursor: inlineTextDragCursor,
                                     editObject: editObject,
                                     objectMenu: objectMenu,
                                     pagePasteAction: pagePasteAction(at:),
                                     ocrSelectionPage: ocrSelectionPage, loadOCRSelectionPages: prepareOCRSelectionPages,
                                     selectsReaderWords: selectsReaderWords && pane?.isReading != false,
                                     pane: showingPages ? nil : pane,
                                     turnWithArrow: keyboardTurn, pansPDF: (pane?.isVisible ?? isTabActive) && !showingPages && pansPDF,
                                     bookmarkGeometry: isTabActive && !showingPages && drawTool == nil && !choosingOCRRegion && bookToolbar != nil
                                         ? scrollGeometry : nil,
                                     zoomBook: usesFullReader ? book.generation : nil,
                                     didNavigate: { _ in readerDidNavigate() })
        #else
        let pencilStrokeHandler: (([[CGPoint]], PDFPage) -> Void)?
        if isTabActive && drawTool == .pencil && canAnnotate {
            pencilStrokeHandler = { paths, page in pencilStroke(paths, on: page) }
        } else {
            pencilStrokeHandler = nil
        }
        let pageTurn: ((Bool, PDFPageTurnViewport?) -> Void)? = if canUsePageArrows {
            { right, viewport in turnAdjacentPage(right, viewport: viewport) }
        } else { nil }
        let navigateFromGesture: (() -> Void)? = if canUsePageArrows { { readerDidNavigate() } } else { nil }
        let allowsAnnotationSelection = tools == .annotate || tools == .fillAndSign || (tools == .read && isIPadAnnotationMenuEnabled)
        let selectAnnotation: ((CGPoint) -> Bool)? = if allowsAnnotationSelection && isTabActive && !showingPages
            && drawTool == nil && !erasingInk && !placingNote && placementPanel == nil && !choosingOCRRegion {
            selectIPadAnnotation(at:)
        } else { nil }
        return ReaderPDFPlatformView(view: pdfView, followLink: followInternalLink, openWebLink: { openURL($0) },
                                     translateSelection: translate, readAloud: readAloud,
                                     placedCursor: speech.isReading(for: speechID) ? nil : placedCursor,
                                     addSelectionToNote: addSelection,
                                     canFindRecognizedWord: canFindRecognizedWord, findRecognizedWord: recognizeWord,
                                     annotateSelection: annotateSelection,
                                     ocrSelectionPage: ocrSelectionPage, loadOCRSelectionPages: prepareOCRSelectionPages,
                                     selectsReaderWords: selectsReaderWords && textBoxDraft == nil,
                                     markupColorAction: markupColorAction,
                                     selectAnnotation: selectAnnotation,
                                     toggleControls: toggleControls,
                                     pencilOverlay: pencilOverlay, pencilStyle: ipadResolvedPenStyle, onPencil: pencilStrokeHandler,
                                     turnPage: pageTurn,
                                     slideDestination: pageSlideDestination,
                                     usesVerticalPageKeys: mode == .singlePage && pdfView.usesStablePageTurns,
                                     didNavigate: navigateFromGesture)
        #endif
    }

    private func saveExcerpt(mark: ReaderPDFMark? = nil, inbox: Bool = false) {
        guard isTabActive, let saveReaderNoteExcerpt, let document, !document.isLocked else { return }
        let page: PDFPage?
        if let mark {
            page = pageOrder.index(for: mark).flatMap { document.page(at: $0) }
        } else {
            page = pdfView.readingCurrentPage
        }
        let selection: PDFSelection?
        if document.allowsCopying, !document.isEncrypted {
            if let mark {
                switch mark.kind {
                case .highlight, .underline, .squiggly, .strikeOut: selection = page?.selection(for: mark.bounds)
                default: selection = nil
                }
            } else {
                selection = pdfView.currentSelection
            }
        } else {
            selection = nil
        }
        let draft: ReaderNoteExcerptDraft
        if mark == nil, let active = pdfView.selectedOCRText, !document.isEncrypted,
           let passage = ReaderAIPDFCitation.captureOCR(active, in: document, fingerprint: documentFingerprint,
                                                        pageIDs: pageIDs),
           let target = passage.citation {
            draft = .init(book: book, revision: revision?.id, target: target, quote: passage.text, annotationID: nil)
        } else if let selection, let passage = ReaderAIPDFCitation.capture(selection, in: document,
                                                                    fingerprint: documentFingerprint, pageIDs: pageIDs),
           let target = passage.citation {
            draft = .init(book: book, revision: revision?.id, target: target, quote: passage.text, annotationID: mark?.id)
        } else if let page, (mark != nil || !document.allowsCopying || document.isEncrypted) {
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { return }
            let rect = mark.map { $0.bounds.intersection(page.bounds(for: .cropBox)) }.flatMap { $0.isEmpty ? nil : $0 }
            let target = ReaderAICitationTarget(label: String(appLocalized: "Page \(index + 1)"),
                                                anchor: .pdfPosition(fingerprint: documentFingerprint, pageID: pageIDs[index], rect: rect),
                                                text: "")
            draft = .init(book: book, revision: revision?.id, target: target, quote: "", annotationID: mark?.id)
        } else {
            operationError = ReaderNoteError.invalidExcerpt.localizedDescription
            return
        }
        if draft.isValid { saveReaderNoteExcerpt((draft, nil, inbox)) }
        else { operationError = ReaderNoteError.invalidExcerpt.localizedDescription }
    }

    private func translateSelection() {
        guard isTabActive, canExtractText else { return }
        if let active = pdfView.selectedOCRText {
            let text = active.extractedText
            guard !text.isEmpty else { return }
            translationAnchor = pdfView.visibleOCRSelectionBounds.flatMap { selectionAnchor(for: $0) } ?? .top
            selectedTranslationText = text
        } else if let selection = pdfView.currentSelection {
            let text = pdfView.selectedReaderWord.map { ReaderPDFTranslation.segmentedText([$0]) }
                ?? ReaderPDFTranslation.text(for: selection)
            guard !text.isEmpty else { return }
            translationAnchor = selectionAnchor(for: selection)
            selectedTranslationText = text
        } else {
            return
        }
        showingTranslation = true
    }

    private func readFromCurrentPage() {
        if pdfView.selectedOCRText != nil || pdfView.currentSelection?.string?.isEmpty == false {
            readPDF(.fromSelection)
            return
        }
        if let continuation = selectionReadingContinuation, let document,
           continuation.document == ObjectIdentifier(document) {
            readPDF(continuation.origin)
        } else if let cursor = pdfView.readingCursor {
            readPDF(cursor.origin, resuming: cursor.stream)
        } else if let document, let page = pdfView.readingFocusPage, page.document === document {
            readPDF(.page(document.index(for: page)))
        }
    }

    private func readPDF(_ requested: ReaderPDFSpeech.Origin, resuming: SpeechReadingStream? = nil) {
        guard isTabActive, canExtractText, let document else { return }
        selectionReadingContinuation = nil
        let interrupted = { (message: String?) in
            operationError = message ?? String(appLocalized: "Reading was interrupted. Choose a position and start reading again.")
        }
        var origin = requested
        let stream: SpeechReadingStream
        var selectedOCR: ReaderPDFOCRSelection?
        if let active = pdfView.selectedOCRText {
            switch requested {
            case .selection:
                selectedOCR = active
            case .fromSelection:
                origin = .recognized(page: active.start.page, line: active.start.line, offset: active.start.offset)
            default: break
            }
        }
        let originalSelection = pdfView.currentSelection
        let continuation: ReaderPDFSpeech.Origin?
        if case .selection = requested {
            continuation = selectedOCR.map { .afterOCRSelection($0.end) }
                ?? originalSelection.flatMap { ReaderPDFSpeech.continuation(after: $0, in: document) }
        } else {
            continuation = nil
        }
        let empty = String(appLocalized: "There is no readable text at this position.")
        if let resuming {
            stream = resuming
        } else {
            var recognition: [Int: [ReaderPDFRecognizedLine]] = [:]
            for (index, id) in pageIDs.enumerated() { recognition[index] = recognizedPages[id] }
            if let selectedOCR {
                stream = ReaderPDFSpeech.stream(for: selectedOCR, in: document, recognition: recognition)
            } else if let source = ReaderPDFSpeech(document: document, recognition: recognition,
                                                   selection: pdfView.currentSelection, origin: origin,
                                                   bySentence: true) {
                stream = source.stream()
            } else {
                operationError = empty
                return
            }
        }
        do {
            var narratedPage: Int?
            try speech.read(stream, for: speechID, onSegmentStarted: { position in
                if self.document === document, pdfView.document === document,
                   let segment = speech.readingHighlight(for: speechID) {
                    if narratedPage == nil {
                        switch requested {
                        case .selection, .fromSelection:
                            pdfView.clearSelection()
                            pdfView.clearOCRSelection()
                        default:
                            break
                        }
                    }
                    switch requested {
                    case .selection: break // Keep the continuous position when reading a finite excerpt.
                    default: pdfView.followReadingCursor(segment, in: stream)
                    }
                }
                guard pdfView.readingViewportIsActive, !showingPages,
                      self.document === document, pdfView.document === document,
                      position.section != narratedPage, (0..<document.pageCount).contains(position.section),
                      let page = document.page(at: position.section) else { return }
                let first = narratedPage == nil
                narratedPage = position.section
                // Keep the start of the passage and the other half of a visible spread in place.
                let keepVisiblePage = first || (pdfView.displayMode.readerShowsSpread && !pdfView.displayMode.readerIsContinuous)
                guard pdfView.readingFocusPage !== page,
                      !keepVisiblePage || !pdfView.isReadingPageVisible(page) else { return }
                pdfView.requestPageStep(to: page, viewport: nil) {
                    navigate { pdfView.go(toAdjacentReaderPage: page, viewport: nil) }
                }
            }, onEmpty: { operationError = empty }, onInterrupted: interrupted, onCompleted: {
                guard let continuation, self.document === document, pdfView.document === document else { return }
                if let selectedOCR {
                    if let current = pdfView.selectedOCRText, current.start == selectedOCR.start, current.end == selectedOCR.end {
                        pdfView.clearOCRSelection()
                    }
                } else if let originalSelection, let current = pdfView.currentSelection,
                          current.pages == originalSelection.pages,
                          current.pages.allSatisfy({ page in
                              let count = current.numberOfTextRanges(on: page)
                              return count == originalSelection.numberOfTextRanges(on: page)
                                  && (0..<count).allSatisfy {
                                      current.range(at: $0, on: page) == originalSelection.range(at: $0, on: page)
                                  }
                          }) {
                    pdfView.clearSelection()
                }
                selectionReadingContinuation = (ObjectIdentifier(document), continuation)
            })
        } catch { operationError = error.localizedDescription }
    }

    private var readingActions: ReaderSpeechActions {
        var actions = ReaderSpeechActions(sessionID: speechID, readHere: readFromCurrentPage)
        if selectedText { actions.readSelection = { readPDF(.selection) } }
        return actions
    }

    private var readingTransport: some View {
        ReaderSpeechToolbar(actions: readingActions, ready: canExtractText, identifierPrefix: "ReaderPDF")
    }

    private func selectionAnchor(for selection: PDFSelection) -> UnitPoint {
        for page in selection.pages {
            if let anchor = selectionAnchor(for: selection.bounds(for: page), on: page) { return anchor }
        }
        return .top
    }

    private func selectionAnchor(for region: CGRect, on page: PDFPage) -> UnitPoint? {
        selectionAnchor(for: pdfView.convert(region, from: page))
    }

    private func selectionAnchor(for region: CGRect) -> UnitPoint? {
        let viewport = pdfView.bounds
        let rect = region.intersection(viewport)
        guard !viewport.isEmpty, !rect.isNull, !rect.isEmpty else { return nil }
        #if os(macOS)
        let y = pdfView.isFlipped ? rect.minY - viewport.minY : viewport.maxY - rect.maxY
        #else
        let y = rect.minY - viewport.minY
        #endif
        return UnitPoint(x: (rect.midX - viewport.minX) / viewport.width, y: y / viewport.height)
    }

    private var sidebarSections: [ReaderSidebarSection] {
        #if os(macOS)
        return (bookmarkPanel == nil ? [] : [.bookmarks]) + [.contents, .annotations, .pages]
        #else
        let documentSections: [ReaderSidebarSection] = bookmarkPanel == nil
            ? [.contents, .annotations] : [.contents, .bookmarks, .annotations]
        return library.opensExternalFile ? documentSections : documentSections + [.ai]
        #endif
    }

    private var documentSidebarActions: ((ReaderSidebarSection) -> AnyView?)? {
        #if os(macOS)
        return { section in
            switch section {
            case .bookmarks:
                guard let bookmarkToolbar else { return nil }
                return AnyView(Button("Add Bookmark", systemImage: "plus", action: bookmarkToolbar.addBookmark)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .disabled(!bookmarkToolbar.canBookmark || bookmarkToolbar.isBookmarked))
            case .annotations:
                return AnyView(Menu("Annotation Options", systemImage: "ellipsis") {
                    Section("Export Annotations as") { annotationSummaryExportActions }
                    Section("Display Options") {
                        Button(showsAnnotationMetadata ? "Hide Date and Author" : "Show Date and Author") {
                            showsAnnotationMetadata.toggle()
                        }
                        Button(showsAnnotationStatus ? "Hide Status" : "Show Status") { showsAnnotationStatus.toggle() }
                    }
                    Section { annotationManagementActions }
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityIdentifier("ReaderPDFManageAnnotations"))
            case .contents:
                return AnyView(addOutlineButton)
            default: return nil
            }
        }
        #else
        return { section in section == .contents ? AnyView(addOutlineButton) : nil }
        #endif
    }

    private func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage] {
        guard isTabActive, canExtractText, let document, !document.isEncrypted, let searchPages else {
            throw ReaderAIBookSearch.Failure.unavailable
        }
        let fingerprint = documentFingerprint
        let profile = recognitionProfile
        let ids = pageIDs
        let cache = try await library.cachedPDFRecognition(fingerprint, profile: profile)
        let recognized = try await searchPages.recognizedPassages(cache, pageIDs: ids)
        let hits = try await textIndex.aiBookHits(for: question, recognizedPDFText: recognized.mapValues { $0.map(\.text) })
        let passages = try await searchPages.bookPassages(hits, recognized: recognized,
                                                          fingerprint: fingerprint, pageIDs: ids)
        try Task.checkCancellation()
        guard isTabActive, canExtractText, self.document === document,
              fingerprint == documentFingerprint, profile == recognitionProfile else {
            throw CancellationError()
        }
        guard !passages.isEmpty else { throw ReaderAIBookSearch.Failure.noMatches }
        return passages
    }

    private var aiPanel: some View {
        #if os(macOS)
        let canShareText = canExtractText && document?.isEncrypted == false
        return ApplicationEntry(chatDetailOnly: true, readBookContext: readChatContext)
            .environment(\.closeReaderChat, CloseReaderChatAction(isPresented: $showsAI))
            .environment(\.readerChatActions, canShareText ? ReaderChatActions(
                readBookPassages: aiBookPassages,
                readSummarySource: aiSummarySource,
                fingerprint: { isTabActive && canShareText ? documentFingerprint : nil },
                openCitation: { target in openAICitation(target) }
            ) : nil)
        #else
        var panel = ReaderBookAIPanel(book: book, revisionID: revision?.id,
                          pdfAccess: ReaderAIPDFAccess(isEncrypted: document?.isEncrypted, isLocked: locked,
                                                      allowsCopying: canExtractText), readSelection: {
            guard isTabActive, canExtractText, let selection = pdfView.currentSelection, let document else { return nil }
            return ReaderAIPDFCitation.capture(selection, in: document, fingerprint: documentFingerprint, pageIDs: pageIDs)
        }, readCurrentText: { aiCurrentText() }, openCitation: { target in openAICitation(target) })
        if document?.isEncrypted == false {
            panel.readBookPassages = { question in try await aiBookPassages(for: question) }
        }
        panel.readSummarySource = { try await aiSummarySource() }
        return VStack(spacing: 0) {
            panel
            if canRecognize, let activePageID, pdfView.readingCurrentPage?.numberOfCharacters == 0,
               recognizedPages[activePageID]?.isEmpty != false {
                Divider()
                Button("Recognize This Page", systemImage: "text.viewfinder") { recognize([activePageID]) }
                    .disabled(ocrTask != nil)
                    .padding(10)
            }
        }
        #endif
    }

    #if os(macOS)
    private func readChatContext(_ scope: ReaderChatContext.Scope) throws -> ReaderChatContext {
        guard isTabActive, let document, !locked else { throw ReaderChatContextError.noReadableText }
        guard canExtractText else { throw ReaderChatContextError.restrictedPDF }
        guard !document.isEncrypted else { throw ReaderChatContextError.encryptedPDF }
        let source = ReaderAISource(title: book.title, author: book.author, format: "PDF")
        return try ReaderChatContext(source: source, scope: scope, currentText: aiCurrentText(),
                                     selection: pdfView.selectedOCRText?.extractedText
                                        ?? pdfView.selectedReaderWord.map { ReaderPDFTranslation.segmentedText([$0]) }
                                        ?? pdfView.currentSelection.map(ReaderPDFTranslation.text(for:)))
    }
    #endif

    private func aiCurrentText() -> ReaderAICurrentText? {
        guard isTabActive, canExtractText, let document, let page = pdfView.readingCurrentPage else { return nil }
        let index = document.index(for: page)
        if let native = ReaderAIPDFCitation.currentPage(in: document, index: index,
                                                        fingerprint: documentFingerprint, pageIDs: pageIDs) { return native }
        guard pageIDs.indices.contains(index), let lines = recognizedPages[pageIDs[index]] else { return nil }
        let recognized = ReaderAIPDFCitation.recognizedPassages(lines, on: page, pageID: pageIDs[index])
        guard let passage = ReaderAIPDFCitation.recognizedText(recognized, in: document, index: index,
                                                               fingerprint: documentFingerprint, pageIDs: pageIDs),
              let label = passage.citation?.label else { return nil }
        return ReaderAICurrentText(label: label, isPartial: true, passage: passage)
    }

    private func aiSummarySource() async throws -> ReaderAIBookSummary.Source {
        guard isTabActive, canExtractText, let document else { throw ReaderAIBookSummary.Failure.noReadableText }
        let fingerprint = documentFingerprint
        let profile = recognitionProfile
        let ids = pageIDs
        let searchPages = searchPages
        let cache: [String: [ReaderPDFRecognizedLine]]
        let completed: Set<String>
        if document.isEncrypted {
            cache = recognizedPages
            completed = []
        } else {
            guard searchPages != nil else { throw ReaderAIBookSummary.Failure.noReadableText }
            (cache, completed) = try await library.pdfRecognitionForSummary(fingerprint, profile: profile)
        }
        try Task.checkCancellation()
        guard self.document === document, fingerprint == documentFingerprint,
              ids.count == document.pageCount else { throw ReaderAIBookSummary.Failure.sourceChanged }
        var headings: [Int: String] = [:]
        var outlineHeadings: [Int: [String]] = [:]
        if let root = document.outlineRoot {
            var pending = (0..<root.numberOfChildren).reversed().compactMap { index in
                root.child(at: index).map { (item: $0, level: 0, startsGroup: true) }
            }
            var visited: Set<ObjectIdentifier> = []
            while let (item, level, startsGroup) = pending.popLast() {
                guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
                if let title = item.label, let page = item.destination?.page, page.document === document {
                    let position = document.index(for: page)
                    if ids.indices.contains(position) {
                        outlineHeadings[position, default: []].append((level == 0 ? "# " : "## ") + title)
                        if startsGroup, headings[position] == nil || level > 0 { headings[position] = title }
                    }
                }
                let childrenStartChapters = startsGroup && item.label.map(ReaderAIBookSummary.startsBookPart) == true
                for index in (0..<item.numberOfChildren).reversed() {
                    if let child = item.child(at: index) { pending.append((child, level + 1, childrenStartChapters)) }
                }
            }
        }
        var group = 0
        var heading: String?
        let authoredLabels = pdfPageLabels(in: document)
        let rotations = ids.indices.map { document.page(at: $0)?.rotation ?? 0 }
        let sourceHeadings = outlineHeadings
        let units = ids.indices.map { index in
            if let title = headings[index] {
                group = index + 1
                heading = title
            }
            let label = heading.map { String(appLocalized: "\($0) · Page \(index + 1)") } ?? String(appLocalized: "Page \(index + 1)")
            let pageLabels = Set([String(index + 1), authoredLabels[index]].compactMap { $0 })
            let links = index < max(12, ids.count / 4) ? (document.page(at: index)?.annotations ?? []).lazy.filter { annotation in
                guard annotation.type == "Link" else { return false }
                let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
                return destination?.page?.document === document
            }.count : 0
            return ReaderAIBookSummary.Unit(label: label, group: headings.isEmpty ? index / 8 : group,
                pageLabels: pageLabels, heading: sourceHeadings[index]?.first, contentsLinkCount: links)
        }
        return .init(title: book.title, fingerprint: fingerprint, kind: .pages, units: units) { index in
            let id = ids[index]
            let lines: [ReaderPDFRecognizedLine]
            if cache[id]?.isEmpty == false {
                let neighbors = Array(max(0, index - 2)...min(ids.count - 1, index + 2))
                let located = Dictionary(uniqueKeysWithValues: neighbors.map { neighbor in
                    (neighbor, ReaderPDFTranslation.recognitionLines(cache[ids[neighbor]] ?? [], page: neighbor, rotation: rotations[neighbor]))
                })
                let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
                let margins = ReaderPDFTranslation.repeatedMargins(on: neighbors,
                    page: { ReaderPDFTranslation.displayed(unit, rotation: rotations[$0]) },
                    lines: { located[$0] ?? [] }, pageLabel: { authoredLabels[$0] })
                lines = (located[index] ?? []).filter { !ReaderPDFTranslation.isRunningMatter($0, margins: margins) }.compactMap(\.recognition)
            } else {
                lines = []
            }
            if let searchPages {
                do {
                    return try await searchPages.summaryContents(on: index, fingerprint: fingerprint, pageIDs: ids,
                        recognized: lines, completedOCR: completed.contains(id), headings: sourceHeadings[index] ?? [])
                } catch ReaderFailure.missingBook {
                    return .missing
                }
            }
            return try ReaderAIPDFCitation.summaryContents(in: document, index: index, fingerprint: fingerprint,
                                                            pageIDs: ids, recognized: lines, completedOCR: false)
        }
    }

    private var noteCitationLoad: ReaderAINoteCitationLoad {
        ReaderAINoteCitationLoad(request: noteCitationRequest?.id,
                                 ready: isTabActive && document != nil && !locked && revision?.id == book.pdfRevisionID)
    }

    private func openAICitation(_ target: ReaderAICitationTarget) -> Bool {
        openPDFCitation(target) { _ in }
    }

    private func openPDFCitation(_ target: ReaderAICitationTarget, finished: @escaping (Bool) -> Void) -> Bool {
        guard isTabActive, !locked, let document,
              let focus = ReaderAIPDFCitation.resolveViewport(target, in: document, fingerprint: documentFingerprint,
                                                             pageIDs: pageIDs, displayBox: pdfView.displayBox) else { return false }
        let destination = ReaderPDFNavigationView.ReadingTarget.page(focus.page, region: focus.region)
        restoreVisibleTarget(destination, in: document, from: currentViewport()) { location in
            if location != nil { focus.showHighlight(in: pdfView) }
            finished(location != nil)
        }
        return true
    }

    @ViewBuilder
    private func sidebar(_ section: ReaderSidebarSection, didNavigate: @escaping () -> Void) -> some View {
        switch section {
        case .contents: outline(didNavigate: didNavigate)
        case .bookmarks:
            #if os(macOS)
            bookmarkPanel?.content(afterSelection: didNavigate, editsOnClick: true,
                                   pageOrder: pageOrder.indices, publicationDetails: bookmarkDetails)
            #else
            bookmarkPanel?.content(afterSelection: didNavigate, pageOrder: pageOrder.indices, publicationDetails: bookmarkDetails)
            #endif
        case .annotations: marksPanel(didNavigate: didNavigate)
        case .ai: aiPanel
        case .pages:
            if let document {
                #if os(macOS)
                if !showingPages {
                    pageOrganizerContent(document, inSidebar: true)
                        .focusedPanel($thumbnailPanelFocused)
                }
                #else
                ReaderPDFPagesView(pageAt: { document.page(at: $0)?.readerPreview(surface: pdfView) },
                                   pageIDs: pageIDs, currentID: activePageID,
                                   canEdit: canManagePages, canExport: canExportPages,
                                   isSaving: revisionIsBusy, selection: $selectedPageIDs,
                                   open: { id in go(toID: id); didNavigate() },
                                   change: { performEdit($0) }, extract: { preparePageExport(.extract($0)) })
                    .id(revision?.id)
                #endif
            }
        case .search: searchPanel(didNavigate: didNavigate)
        }
    }

    private var readerToolbar: AnyView {
        // Keep the toolbar's menu types out of ReaderSidebarLayout's nested layout types.
        #if os(macOS)
        AnyView(documentToolbar)
        #else
        usesFullReader ? AnyView(documentToolbar) : AnyView(standardToolbar)
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var standardToolbar: some View {
        if let document, !locked {
            HStack(spacing: 10) {
                pageThumbnailsButton
            }
            Spacer(minLength: 3)
            HStack(spacing: 8) {
                toolModePicker
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)
                activeToolMenu
            }
            Spacer(minLength: 3)
            HStack(spacing: 10) {
                shareToolbarButton
                searchToolbarButton
                ReaderSidebarToggle(section: $localSidebarSection)
                displayOptionsMenu
                moreToolsMenu(document)
                aiToolbarButton()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary, in: .capsule)
        }
    }
    #endif

    private var documentToolbar: some View {
        let navigation = AnyView(documentNavigation)
        let editing = AnyView(documentEditingTools(compact: false))
        let compactEditing = AnyView(documentEditingTools(compact: true))
        let reading = AnyView(documentReadingTools())
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                #if os(macOS)
                navigation.fixedSize(horizontal: true, vertical: false)
                #else
                navigation.frame(width: 176, alignment: .leading)
                #endif
                Spacer(minLength: 0)
                editing
                Spacer(minLength: 0)
                reading.fixedSize(horizontal: true, vertical: false)
            }
            HStack(spacing: 8) {
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        navigation
                        compactEditing
                        documentReadingTools(compact: true)
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                if document != nil && !locked {
                    #if os(iOS)
                    readingTransport.fixedSize(horizontal: true, vertical: false)
                    #endif
                    documentAIButton.fixedSize()
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func modeToolsLayout<Content: View>(vertical: Bool, spacing: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        let layout = vertical
            ? AnyLayout(VStackLayout(spacing: min(spacing, 6)))
            : AnyLayout(HStackLayout(spacing: spacing))
        layout { content() }
        #else
        HStack(spacing: spacing, content: content)
        #endif
    }

    @ViewBuilder
    private var documentModeToolbar: some View {
        #if os(macOS)
        ReaderPDFModeToolbar(position: $toolbarPosition) {
            ReaderPDFAnnotationToolButton(title: "Pan", selected: pansPDF, action: togglePDFPan) { _ in
                Image(systemName: "hand.raised").font(.body)
            }
            .accessibilityIdentifier("ReaderPDFPan")
            .disabled(showingPages)
        } actions: { vertical in
            documentModeActions(vertical: vertical)
        }
        #else
        if isIPadAnnotationMenuEnabled {
            ReaderPDFModeToolbarRow {
                ReaderPDFAnnotationToolButton(title: "Pan", selected: ipadPanSelected, action: activateIPadPan) { _ in
                    Image(systemName: "hand.raised").font(.body)
                }
                .accessibilityIdentifier("ReaderPDFPan")
                .disabled(showingPages)
            } actions: {
                documentModeActions()
            } trailing: {
                EmptyView()
            }
            .accessibilityIdentifier("ReaderPDFModeTools")
        } else {
            phoneDocumentModeToolbar
        }
        #endif
    }

    #if os(iOS)
    private var phoneDocumentModeToolbar: some View {
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                documentModeActions().fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal) { documentModeActions() }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: .infinity)
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("ReaderPDFModeTools")
    }
    #endif

    private func documentModeActions(vertical: Bool = false) -> some View {
        modeToolsLayout(vertical: vertical, spacing: 16) {
            switch tools {
            case .read: EmptyView()
            case .annotate:
                annotationToolbarActions(vertical: vertical)
            case .edit:
                #if os(macOS)
                pageContentButton("Text", icon: "text.cursor", vertical: vertical, selected: editsBodyText, action: toggleBodyTextEditing)
                ForEach(PageContentTool.allCases, id: \.self) { tool in
                    pageContentButton(tool.title, icon: tool.icon, vertical: vertical, selected: pageContentTool == tool) {
                        selectPageContentTool(tool)
                    }
                }
                #else
                iPadContentToolButtons
                if UIDevice.current.userInterfaceIdiom == .pad {
                    cancelPageExportButton
                } else {
                    editingActions(includesPageChanges: true)
                }
                #endif
            case .fillAndSign:
                textToolButton
                signatureToolButton
                dateToolButton
                indicatorToolButton(.checkmark)
                indicatorToolButton(.cross)
                stampToolButton
                annotationToolButton("Image", icon: "photo", selected: false, action: chooseSigningImage)
                    .disabled(!canInsertSigningImage)
            case .export: exportActions
            #if os(macOS)
            case .scan: ocrMenu.disabled(!canRecognize)
            #endif
            }
        }
    }

    @ViewBuilder
    private var textToolButton: some View {
        #if os(macOS)
        let selected = showsTextProperties && selectedCallout == nil
        sharedTextToolButton(selected: selected)
        #else
        let selected = drawTool == .textBox
        if isIPadAnnotationMenuEnabled { sharedTextToolButton(selected: selected) }
        else {
            annotationToolButton("Text Box", icon: "textformat", selected: selected) { toggleDrawingTool(.textBox) }
                .disabled(!canAnnotate || writingMarks)
        }
        #endif
    }

    private func sharedTextToolButton(selected: Bool) -> some View {
        inspectorToolButton("Text Tool", selected: selected, inspector: .text, action: {
            toggleDrawingTool(.textBox)
        }) { showsStyle in
            ReaderPDFTextToolIcon(style: showsStyle ? textStyle : nil)
        }
        .disabled(!canAnnotate || writingMarks)
    }

    private var documentNavigation: some View {
        #if os(macOS)
        pdfLeadingTools
        #else
        HStack(spacing: 8) {
            if let tabBar {
                ReaderPublicationExitButton(tabBar: tabBar, followsTheme: true)
            }
            Menu {
                displayOptionsActions
                if let comparisonMenu { comparisonMenu }
            } label: {
                Label("Pages", systemImage: "square.grid.2x2")
            } primaryAction: {
                showPageThumbnails(toggleSidebar: true)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .accessibilityIdentifier("ReaderPDFPages")
            .disabled(locked || document == nil)
        }
        .controlSize(.large)
        #endif
    }

    #if os(macOS)
    private var pdfSidebarButton: some View {
        let isShowing = sidebarSection?.isPDFNavigation == true
        return Button("Reader Sidebar", systemImage: "sidebar.leading") {
            splitOptions?.showsSidebar.wrappedValue = false
            sidebarSection = isShowing ? nil : lastNavigationSection
        }
        .foregroundStyle(isShowing ? Color.accentColor : .primary)
        .accessibilityIdentifier("ReaderPDFSidebarToggle")
        .accessibilityValue(isShowing ? sidebarSection?.title ?? "" : String(appLocalized: "Hidden"))
        .accessibilityAddTraits(isShowing ? .isSelected : [])
        .help(isShowing ? "Hide Reader Sidebar" : "Show Reader Sidebar")
    }

    private var pdfLeadingTools: some View {
        let layoutVisible = splitOptions?.showsSidebar.wrappedValue == true
        return HStack(spacing: 8) {
            pdfSidebarButton.disabled(showingPages)
            pageThumbnailsButton.help("Page Thumbnails")
            Button {
                if !layoutVisible { sidebarSection = nil }
                splitOptions?.showsSidebar.wrappedValue = !layoutVisible
            } label: {
                Label("Page Layout", systemImage: "book")
                    .padding(5)
                    .foregroundStyle(layoutVisible ? Color.accentColor : .primary)
            }
            .accessibilityIdentifier("ReaderPDFPageLayout")
            .accessibilityAddTraits(layoutVisible ? .isSelected : [])
            .help(layoutVisible ? "Hide Layout Sidebar" : "Show Layout Sidebar")
            .disabled(showingPages || splitOptions == nil)
            Button {
                customZoom = zoomPercentage.map { String($0) } ?? ""
                showingZoomOptions.toggle()
            } label: {
                HStack(spacing: 5) {
                    if let zoomPercentage { Text("\(zoomPercentage)%").monospacedDigit() }
                    else { Text("Zoom") }
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .frame(minWidth: 58)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
            }
            .popover(isPresented: $showingZoomOptions, arrowEdge: .bottom) { pdfZoomOptions }
            .accessibilityLabel("Zoom")
            .accessibilityValue(zoomPercentage.map { "\($0)%" } ?? "")
            .accessibilityIdentifier("ReaderPDFZoom")
            .help("Zoom")
            .disabled(showingPages)
            HStack(spacing: 0) {
                Button("Zoom Out", systemImage: "minus") { changeZoom { pdfView.zoomOut(nil) } }
                    .accessibilityIdentifier("ReaderPDFZoomOut")
                    .help("Zoom Out")
                    .disabled((zoomScale ?? pdfView.scaleFactor) <= pdfView.minScaleFactor)
                Button("Zoom In", systemImage: "plus") { changeZoom { pdfView.zoomIn(nil) } }
                    .accessibilityIdentifier("ReaderPDFZoomIn")
                    .help("Zoom In")
                    .disabled((zoomScale ?? pdfView.scaleFactor) >= pdfView.maxScaleFactor)
            }
            .font(.system(size: 13, weight: .medium))
            .overlay {
                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 1, height: 16)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .disabled(showingPages)
        }
        .buttonStyle(ReaderPDFToolbarButtonStyle())
        .disabled(locked || document == nil)
    }

    private var pdfLayoutOptions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Layout Options").font(.headline)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Page Layout").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Picker("Page Layout", selection: Binding(
                        get: { mode.readerShowsSpread }, set: { mode = $0 ? .twoUpContinuous : .singlePageContinuous }
                    )) {
                        Label("Single Page", systemImage: "doc").tag(false)
                        Label("Two Pages", systemImage: "book").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    if mode.readerShowsSpread {
                        Toggle("Show first page alone", isOn: $showsFirstPageAlone)
                    }
                }
                if let splitOptions {
                    Divider()
                    pdfSplitOptions(splitOptions)
                }
            }
            .padding(16)
        }
        .labelStyle(.titleAndIcon)
        .frame(maxHeight: .infinity)
        .background(.bar)
        .accessibilityIdentifier("ReaderPDFLayoutOptions")
    }

    private func pdfSplitOptions(_ options: ReaderPDFSplitOptions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Split View").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(ReaderPDFSplitLayout.allCases) { layout in
                    let isSelected = layout == options.layout
                    Button {
                        options.select(layout)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: layout.icon).font(.title3)
                            Text(layout.title).font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(isSelected ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2))
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            if options.layout != .none {
                options.documents
            }
        }
    }

    private var pdfZoomOptions: some View {
        VStack(alignment: .leading, spacing: 5) {
            zoomOption("Fit Page") {
                changeZoom { pdfView.fit(.page) }
            }
            zoomOption("Fit Width") {
                changeZoom { pdfView.fit(.width) }
            }
            Divider()
            zoomOption("Pan & Zoom", action: openPanZoom)
                .accessibilityIdentifier("ReaderPDFPanZoom")
            Divider()
            ForEach([25, 50, 75, 100, 150, 200], id: \.self) { percentage in
                zoomOption("\(percentage)%") { setZoomPercentage(Double(percentage)) }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("Custom Zoom", text: $customZoom)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("ReaderPDFCustomZoom")
                    .onSubmit(applyCustomZoom)
                Button("Apply", action: applyCustomZoom).disabled(customZoomValue == nil)
            }
        }
        .padding(12)
        .frame(width: 230)
        .accessibilityIdentifier("ReaderPDFZoomOptions")
    }

    private func zoomOption(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            showingZoomOptions = false
            action()
        } label: {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).padding(5).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var customZoomValue: Double? {
        let input = customZoom.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "%")))
        guard let value = try? Double(input, format: .number), value.isFinite, value > 0 else { return nil }
        return value
    }

    private func applyCustomZoom() {
        guard let value = customZoomValue else { return }
        setZoomPercentage(value)
        showingZoomOptions = false
    }

    private func setZoomPercentage(_ percentage: Double) {
        changeZoom { pdfView.setReadingZoom(percentage / 100) }
    }

    private func openPanZoom() {
        guard isTabActive, !locked, !showingPages, let window = pdfView.window,
              let document = pdfView.document, document.pageCount > 0 else { return }
        panZoom.show(in: window, for: pdfView, bookID: book.id, moveTo: { page, center, scale in
            guard page.document === pdfView.document else { return }
            if abs(scale - pdfView.scaleFactor) > 0.001 {
                changeZoom { pdfView.setPanZoomViewport(center: center, scale: scale, on: page) }
            } else {
                readerDidNavigate()
                pdfView.setPanZoomViewport(center: center, scale: scale, on: page)
                captureReadingScroll()
            }
        }, zoom: setZoomPercentage, goToPage: { go(to: $0) })
    }
    #endif

    @ViewBuilder
    private var organizedPages: some View {
        if let document { pageOrganizerContent(document, inSidebar: false) }
    }

    private func pageOrganizerContent(_ document: PDFDocument, inSidebar: Bool) -> ReaderPDFPageOrganizer {
        ReaderPDFPageOrganizer(
            title: book.title, pageAt: { document.page(at: $0)?.readerPreview(surface: pdfView) },
            pageIDs: pageIDs, currentID: activePageID,
            canEdit: canManagePages && !revisionIsBusy, canExport: canExportPages,
            canUndo: canSelectHistory(undo: true),
            isWorking: revisionIsBusy || preparingPageExport != nil,
            selection: $selectedPageIDs,
            close: { showingPages = false },
            open: { go(toID: $0); if !inSidebar { showingPages = false } },
            change: { performEdit($0) },
            insert: { importPDF(after: $0) },
            paste: pastePages,
            export: { preparePageExport(.extract($0), destination: $1) },
            undo: { selectHistory(undo: true) }, inSidebar: inSidebar
        )
    }

    private func pastePages(after page: String) {
        #if os(macOS)
        guard let data = NSPasteboard.general.data(forType: .pdf) else { return }
        #else
        guard let data = UIPasteboard.general.data(forPasteboardType: UTType.pdf.identifier) else { return }
        #endif
        do {
            try insertPDF(data, after: page)
        } catch {
            operationError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func documentEditingTools(compact: Bool) -> some View {
        if document != nil && !locked {
            HStack(spacing: 8) {
                if compact {
                    #if os(macOS)
                    toolModeButtons
                    #else
                    Menu("Editing Tools", systemImage: "slider.horizontal.3") {
                        ForEach(availableTools.filter { $0 != .read }) { mode in
                            Button {
                                toggleToolMode(mode)
                            } label: {
                                if tools == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    }
                    #endif
                } else {
                    toolModeButtons
                }
            }
            .padding(.horizontal, compact ? 4 : 10)
            .frame(height: ReaderPresentation.editingToolsHeight)
            #if os(iOS)
            .background(.quaternary, in: .rect(cornerRadius: 11))
            #endif
        }
    }

    private var documentAIButton: some View {
        #if os(macOS)
        aiToolbarButton()
            .buttonStyle(ReaderPDFToolbarButtonStyle())
            .foregroundStyle(showsAI ? Color.accentColor : .primary)
        #else
        aiToolbarButton(round: true)
            .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder
    private func documentReadingTools(compact: Bool = false) -> some View {
        if document != nil && !locked {
            HStack(spacing: 12) {
                #if os(macOS)
                readingTransport
                #else
                if !compact { readingTransport }
                #endif
                #if os(macOS)
                shareToolbarButton
                    .buttonStyle(ReaderPDFToolbarButtonStyle())
                documentSearchTool
                #else
                shareToolbarButton
                searchToolbarButton
                if !usesFullReader, let bookmarkToolbar {
                    bookmarkToolbar.bookmarkButton(round: true, dark: true)
                }
                #endif
                if !compact { documentAIButton }
            }
            .buttonStyle(.plain)
        }
    }

    private var shareToolbarButton: some View {
        let name = String(book.title.prefix(100)).replacingOccurrences(of: "/", with: "–")
        let filename = name.lowercased().hasSuffix(".pdf") ? name : name + ".pdf"
        let item = ReaderPDFShare(filename: filename) { [document] in
            guard let document, self.document === document, let bytes = await pdfCopyData() else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            return bytes
        }
        return ShareLink(item: item, preview: SharePreview(book.title)) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .help("Share")
        .disabled(!ReaderPDFEditing.allowsFormSaving(protection) || !canStartPDFExport || writingMarks || revisionIsBusy)
    }

    private var searchToolbarButton: some View {
        Button("Search PDF", systemImage: "magnifyingglass", action: showSearch)
            .keyboardShortcut("f")
    }

    #if os(iOS)
    private var toolModePicker: some View {
        Picker("PDF Tool Mode", selection: $tools) {
            ForEach(availableTools) { mode in Text(mode.title).tag(mode) }
        }
        .accessibilityIdentifier("PDFToolMode")
    }
    #endif

    private var documentToolOptions: AnyView? {
        guard document != nil, !locked, tools != .read else { return nil }
        #if os(iOS)
        guard usesFullReader else { return nil }
        #endif
        return AnyView(documentModeToolbar)
    }

    private var toolModeButtons: some View {
        HStack(spacing: 2) {
            ForEach(availableTools.filter { $0 != .read }) { mode in
                Button {
                    toggleToolMode(mode)
                } label: {
                    Label(mode.title, systemImage: mode.icon)
                        .labelStyle(.titleAndIcon)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        #if os(macOS)
                        .foregroundStyle(tools == mode ? Color.accentColor : .primary)
                        #else
                        .background {
                            if tools == mode { Capsule().fill(.background) }
                        }
                        .contentShape(.rect)
                        #endif
                }
                #if os(macOS)
                .buttonStyle(ReaderPDFToolbarButtonStyle())
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityAddTraits(tools == mode ? .isSelected : [])
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func toggleToolMode(_ mode: ToolMode) {
        guard availableTools.contains(mode) else { return }
        outlineDestination = nil
        endDrawing()
        closePlacementPanel()
        #if os(macOS)
        finishBodyText(save: editsBodyText)
        editsBodyText = false
        clearBodyTextHover()
        closeAnnotationProperties()
        closePageContentTool()
        #else
        placingNote = false
        markupTool = nil
        #endif
        choosingOCRRegion = false
        regionStart = nil
        regionEnd = nil
        tools = tools == mode ? .read : mode
    }

    #if os(macOS)
    private func togglePDFPan() {
        guard !showingPages, !locked, document != nil else { return }
        if pansPDF {
            pansPDF = false
            return
        }
        finishBodyText(save: editsBodyText)
        editsBodyText = false
        clearBodyTextHover()
        closeAnnotationProperties()
        closePageContentTool()
        endDrawing()
        choosingOCRRegion = false
        regionStart = nil
        regionEnd = nil
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        pansPDF = true
    }
    #endif

    @ViewBuilder
    private var activeToolMenu: some View {
        switch tools {
        case .read: EmptyView()
        case .annotate: annotationMenu
        case .edit: editingMenu
        case .fillAndSign: signMenu
        case .export: exportMenu
        #if os(macOS)
        case .scan: ocrMenu.disabled(!canRecognize)
        #endif
        }
    }

    @ViewBuilder
    private func aiToolbarButton(round: Bool = false) -> some View {
        if canOpenAI {
            Button {
                #if os(macOS)
                showsAI.toggle()
                #else
                sidebarSection = sidebarSection == .ai ? nil : .ai
                #endif
            } label: {
                if round {
                    ReaderRoundButtonLabel(symbol: "sparkles", dark: true, showsBackground: !usesFullReader)
                        .accessibilityLabel("AI")
                } else {
                    Label("AI", systemImage: "sparkles")
                }
            }
        }
    }

    private var canOpenAI: Bool {
        #if os(macOS)
        !readOnly
        #else
        !readOnly && !library.opensExternalFile
        #endif
    }

    private func moreToolsMenu(_ document: PDFDocument) -> some View {
        Menu("More PDF Tools", systemImage: "ellipsis.circle") {
            moreToolsActions(document, includesAI: false)
            pageNumberButton(document)
        }
    }

    #if os(iOS)
    private func historyPage(for direction: ReaderPDFJumpHistory.Direction) -> Int? {
        guard let target = jumpHistory.target(for: direction), let index = pageOrder.indices[target.pageID] else { return nil }
        return index + 1
    }
    #endif

    @ViewBuilder
    private func moreToolsActions(_ document: PDFDocument, includesAI: Bool) -> some View {
        if includesAI {
            aiToolbarButton()
            bookToolbar?.otherActions
        }
        if saveReaderNoteExcerpt != nil {
            if canExtractText && !document.isEncrypted {
                Button("Add to Note", systemImage: "note.text") { saveExcerpt() }
                    .disabled(!selectedText)
                Button("加入收件箱", systemImage: "tray.and.arrow.down") { saveExcerpt(inbox: true) }
                    .disabled(!selectedText)
            } else {
                Button("Add Page Location to Note", systemImage: "note.text") { saveExcerpt() }
                Button("仅将页面位置加入收件箱", systemImage: "tray.and.arrow.down") { saveExcerpt(inbox: true) }
            }
        }
        historyMenu
        #if os(iOS)
        if !usesFullReader {
            Menu("Read Aloud", systemImage: speech.isReading(for: speechID) ? "speaker.wave.2.fill" : "speaker.wave.2") {
                ReaderSpeechMenuItems(actions: readingActions)
            }
            .disabled(!canExtractText)
        }
        #endif
        if canRecognize { ocrMenu }
        if let pendingEdit {
            Button("Retry Pending PDF Edit") { retryPendingEdit(pendingEdit) }.disabled(revisionIsBusy)
            Button("Discard Pending PDF Edit", role: .destructive) { confirmingDiscardEdit = true }
                .disabled(revisionIsBusy)
        }
    }

    private func togglePageThumbnails() {
        #if os(macOS)
        if showingPages {
            showingPages = false
            if selectedPageIDs.count == 1, let id = selectedPageIDs.first, id != activePageID {
                go(toID: id)
            }
            return
        }
        #endif
        showPageThumbnails(toggleSidebar: true)
    }

    private var pageThumbnailsButton: some View {
        Button(action: togglePageThumbnails) {
            Label("Page Thumbnails", systemImage: "square.grid.2x2")
                #if os(macOS)
                .padding(5)
                .foregroundStyle(showingPages ? Color.accentColor : .primary)
                #endif
        }
        .accessibilityIdentifier("ReaderPDFPages")
        .accessibilityAddTraits(showingPages ? .isSelected : [])
    }

    private func showPageThumbnails(toggleSidebar: Bool = false) {
        guard document != nil, !locked else { return }
        if ReaderPresentation.usesFullReader {
            endDrawing()
            #if os(macOS)
            controls?.show()
            selectedPageIDs = activePageID.map { [$0] } ?? []
            splitOptions?.showsSidebar.wrappedValue = false
            if pane != nil { sidebarSection = nil }
            if let responder = pdfView.window?.firstResponder as? NSView, responder.isDescendant(of: pdfView) {
                pdfView.window?.makeFirstResponder(nil)
            }
            #endif
            showingPages = true
            return
        }
        sidebarSection = toggleSidebar && sidebarSection == .pages ? nil : .pages
    }

    private func pageNumberButton(_ document: PDFDocument) -> some View {
        let pageLabel = document.page(at: pageIndex)?.label ?? String(pageIndex + 1)
        return Button("Go to Page \(pageLabel) of \(document.pageCount)", systemImage: "number") {
            openPageJump()
        }
    }

    private var historyMenu: some View {
        Menu("Jump History", systemImage: "arrow.turn.up.left") {
            Button("Go Back", systemImage: "arrow.left") { goThroughHistory(back: true) }
                .disabled(!jumpHistory.canGoBack)
            Button("Go Forward", systemImage: "arrow.right") { goThroughHistory(back: false) }
                .disabled(!jumpHistory.canGoForward)
        }
        .disabled(!jumpHistory.canGoBack && !jumpHistory.canGoForward)
    }

    private var displayOptionsMenu: some View {
        Menu {
            displayOptionsActions
        } label: {
            #if os(macOS)
            HStack(spacing: 5) {
                Image(systemName: "rectangle.split.2x1")
                if let zoomPercentage { Text("\(zoomPercentage)%").monospacedDigit() }
            }
            .accessibilityLabel("Page Display and Zoom")
            #else
            Label("Page Display", systemImage: "rectangle.split.2x1")
            #endif
        }
    }

    @ViewBuilder
    private var displayOptionsActions: some View {
        pageLayoutActions
        #if os(iOS)
        if mode.readerShowsSpread { Toggle("Show first page alone", isOn: $showsFirstPageAlone) }
        #endif
        zoomPresetActions
        Button("Zoom In") { changeZoom { pdfView.zoomIn(nil) } }
        Button("Zoom Out") { changeZoom { pdfView.zoomOut(nil) } }
    }

    private var pageLayoutActions: some View {
        Picker("Layout", selection: $mode) {
            #if os(macOS)
            Text("Single Page").tag(PDFDisplayMode.singlePageContinuous)
            Text("Two Pages").tag(PDFDisplayMode.twoUpContinuous)
            #else
            if usesCompactPositionFooter {
                Text("Horizontal Scroll").tag(PDFDisplayMode.singlePage)
                Text("Vertical Scroll").tag(PDFDisplayMode.singlePageContinuous)
            } else {
                Text("Single Page").tag(PDFDisplayMode.singlePage)
                Text("Continuous").tag(PDFDisplayMode.singlePageContinuous)
            }
            Text("Two Pages").tag(PDFDisplayMode.twoUp)
            #endif
        }
    }

    @ViewBuilder
    private var zoomPresetActions: some View {
        Button("Fit Page") { changeZoom { pdfView.fit(.page) } }
        Button("Fit Width") { changeZoom { pdfView.fit(.width) } }
    }

    private var annotationMenu: some View {
        Menu("Annotation Tools", systemImage: "highlighter") { annotationActions }
    }

    private func markupColorKey(_ kind: ReaderPDFMark.Kind) -> ReaderPDFMark.Kind {
        kind == .underline ? .squiggly : kind
    }

    private enum ToolInspector: Equatable {
        case markup(ReaderPDFMark.Kind), pen, eraser, text, callout, cloud, shape, note, stamp, signature, date
    }

    @ViewBuilder
    private func inspectorToolButton<Icon: View>(_ title: LocalizedStringKey, selected: Bool, inspector: ToolInspector,
                                                  action: @escaping () -> Void, @ViewBuilder icon: @escaping (Bool) -> Icon) -> some View {
        #if os(iOS)
        if isIPadAnnotationMenuEnabled {
            HStack(spacing: 2) {
                ReaderPDFAnnotationToolButton(title: title, selected: false, action: action) { _ in icon(false) }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                if selected {
                    ReaderPDFAnnotationToolButton(title: "Properties", selected: false, action: {
                        ipadToolInspector = inspector
                    }) { _ in
                        ipadCurrentToolIcon(inspector, icon: icon)
                    }
                    .accessibilityIdentifier("ReaderIPadPDFCurrentTool")
                    .popover(isPresented: Binding(get: { ipadToolInspector == inspector }, set: { shown in
                        if !shown && ipadToolInspector == inspector { ipadToolInspector = nil }
                    })) {
                        ipadToolbarProperties(inspector)
                            .presentationCompactAdaptation(.popover)
                    }
                }
            }
            .padding(.horizontal, selected ? 3 : 0)
            .background(selected ? Color.primary.opacity(0.08) : .clear, in: .capsule)
        } else {
            ReaderPDFAnnotationToolButton(title: title, selected: selected, action: action, icon: icon)
        }
        #else
        ReaderPDFAnnotationToolButton(title: title, selected: selected, action: action, icon: icon)
        #endif
    }

    @ViewBuilder
    private func annotationToolbarActions(vertical: Bool) -> some View {
        if canAnnotate {
            #if os(iOS)
            if !isIPadAnnotationMenuEnabled { phoneAnnotationTools }
            else { sharedAnnotationTools(vertical: vertical) }
            #else
            sharedAnnotationTools(vertical: vertical)
            #endif
        }
    }

    @ViewBuilder
    private func sharedAnnotationTools(vertical: Bool) -> some View {
        modeToolsLayout(vertical: vertical, spacing: 4) {
            markupToolbarButton(.highlight, title: "Highlight")
            markupToolbarButton(underlineStyle, title: underlineStyle == .squiggly ? "Squiggly" : "Underline")
            markupToolbarButton(.strikeOut, title: "Strikeout")
        }
        modeToolsLayout(vertical: vertical, spacing: 4) {
            drawingAnnotationTools
        }
        modeToolsLayout(vertical: vertical, spacing: 4) {
            placementAnnotationTools
        }
    }

    @ViewBuilder
    private var drawingAnnotationTools: some View {
        #if os(macOS)
        let penSelected = showsPenProperties
        let penColor = penStyle.color
        let penTool = ReaderPDFDrawingTool.freehand
        let erase = toggleInkEraser
        let calloutSelected = selectedCallout != nil
        let cloudSelected = shapeTool?.isCloud == true
        let shapeSelected = shapeTool != nil && shapeTool?.isCloud == false
        let toggleCloud = toggleCloudTool
        #else
        let penSelected = drawTool == .pencil || drawTool == .freehand
        let penColor = ipadResolvedPenStyle.color
        let penTool = ipadPenInput
        let erase = toggleIPadEraser
        let calloutSelected = drawTool == .callout
        let cloudSelected = drawTool?.isCloud == true
        let shapeSelected = drawTool?.kind.isShape == true && !cloudSelected
        let toggleCloud = { toggleDrawingTool(ipadCloudTool) }
        #endif
        inspectorToolButton("Pen", selected: penSelected, inspector: .pen, action: { toggleDrawingTool(penTool) }) { showsStyle in
            ReaderPDFPenToolIcon(color: showsStyle ? penColor?.swiftUI : nil)
        }
        .disabled(writingMarks)
        inspectorToolButton("Eraser", selected: erasingInk, inspector: .eraser, action: erase) { showsStyle in
            ReaderPDFEraserToolIcon(color: showsStyle ? penColor?.swiftUI : nil)
        }
        .disabled(writingMarks)
        textToolButton
        inspectorToolButton("Callout", selected: calloutSelected, inspector: .callout, action: { toggleDrawingTool(.callout) }) { _ in
            Image(systemName: "text.bubble")
        }
        .disabled(writingMarks)
        inspectorToolButton("Cloud", selected: cloudSelected, inspector: .cloud, action: toggleCloud) { _ in
            Image(systemName: "cloud")
        }
        .disabled(writingMarks)
        inspectorToolButton("Shapes", selected: shapeSelected, inspector: .shape, action: {
            #if os(macOS)
            toggleDrawingTool(.rectangle)
            #else
            toggleDrawingTool(ipadShapeTool)
            #endif
        }) { showsStyle in
            Image(systemName: "square.on.circle")
                .font(.body)
                .foregroundStyle(showsStyle ? shapeStyle.stroke?.swiftUI ?? .primary : .primary)
        }
        .disabled(writingMarks)
    }

    @ViewBuilder
    private var placementAnnotationTools: some View {
        inspectorToolButton("Note", selected: noteToolSelected, inspector: .note, action: toggleNoteTool) { _ in
            ReaderPDFNoteIcon(color: noteStyle.color.map { Color(cgColor: $0.cgColor) } ?? .yellow)
                .frame(width: 20, height: 20)
        }
        .disabled(writingMarks)
        stampToolButton
        signatureToolButton
    }

    private var stampToolButton: some View {
        inspectorToolButton("Stamp", selected: placementPanel == .stamp, inspector: .stamp, action: {
            openPlacementPanel(.stamp)
        }) { showsStyle in
            ReaderPDFStampToolIcon(color: showsStyle ? Color(cgColor: selectedStamp.color.cgColor) : nil)
        }
        .disabled(!canAnnotate || writingMarks)
    }

    private var signatureToolButton: some View {
        inspectorToolButton("Signature", selected: placementPanel == .signature, inspector: .signature, action: {
            openPlacementPanel(.signature)
        }) { showsStyle in
            if showsStyle, let selectedSignature {
                ReaderPDFSignaturePreview(preset: selectedSignature).frame(width: 26, height: 20)
            } else {
                Image(systemName: "signature")
            }
        }
        .disabled(!canAnnotate || writingMarks)
    }

    private var dateToolButton: some View {
        inspectorToolButton("Date", selected: placementPanel == .date, inspector: .date, action: {
            openPlacementPanel(.date)
        }) { _ in
            Image(systemName: "calendar")
        }
        .disabled(!canAnnotate || writingMarks)
    }

    private func indicatorToolButton(_ panel: PlacementPanel) -> some View {
        annotationToolButton(panel.title, icon: panel == .checkmark ? "checkmark.square" : "xmark.square",
                             selected: placementPanel == panel) { openPlacementPanel(panel) }
            .disabled(!canAnnotate)
    }

    #if os(iOS)
    @ViewBuilder
    private var phoneAnnotationTools: some View {
        HStack(spacing: 4) {
                ipadMarkupButton(.highlight, title: "Highlight", icon: "highlighter")
                ipadMarkupButton(.underline, title: "Underline", icon: "underline")
                ipadMarkupButton(.squiggly, title: "Squiggly", icon: "waveform.path")
                ipadMarkupButton(.strikeOut, title: "Strikeout", icon: "strikethrough")
                if let markupTool, selectedText {
                    annotationToolButton("Apply Markup to Selection", icon: "checkmark", selected: false) {
                        addMark(markupTool)
                    }
                }
        }
        HStack(spacing: 4) {
                annotationToolButton(ReaderPDFDrawingTool.pencil.name, icon: "pencil.tip.crop.circle",
                                     selected: drawTool == .pencil) { toggleDrawingTool(.pencil) }
                annotationToolButton("Eraser", icon: "eraser", selected: erasingInk) { toggleIPadEraser() }
                Button("Pen Settings", systemImage: "slider.horizontal.3") { showsIPadPenSettings = true }
                    .labelStyle(.iconOnly)
                    .popover(isPresented: $showsIPadPenSettings) { ipadPenSettings }
            textToolButton
                Menu("Shapes", systemImage: "square.on.circle") {
                    Button("Select Existing Shapes", systemImage: "cursorarrow") {
                        endDrawing()
                        closePlacementPanel()
                        placingNote = false
                        markupTool = nil
                    }
                    ForEach([ReaderPDFDrawingTool.rectangle, .ellipse, .line, .arrow, .doubleArrow, .freehand, .polyline, .polygon, .cloud, .freeformCloud, .callout]) { tool in
                        Button(tool == .freeformCloud ? LocalizedStringKey("Freeform Cloud") : tool.name) { toggleDrawingTool(tool) }
                    }
                    Picker("Color", selection: $drawColor) {
                        ForEach(ReaderPDFMark.Color.allCases) { color in Text(color.name).tag(color) }
                    }
                }.help("Shapes")
        }
        HStack(spacing: 4) { placementAnnotationTools }
    }
    #endif

    private func annotationToolButton(_ title: LocalizedStringKey, icon: String, selected: Bool,
                                      styledIcon: String? = nil, color: Color? = nil,
                                      action: @escaping () -> Void) -> some View {
        ReaderPDFAnnotationToolButton(title: title, selected: selected, action: action) { showsStyle in
            Image(systemName: showsStyle ? styledIcon ?? icon : icon)
                .foregroundStyle(showsStyle ? color ?? .primary : .primary)
        }
        .disabled(writingMarks)
    }

    private var noteToolSelected: Bool {
        #if os(macOS)
        showsNoteProperties
        #else
        placingNote
        #endif
    }

    private func toggleNoteTool() {
        #if os(macOS)
        if noteToolSelected { closeAnnotationProperties() } else { startStickyNoteTool() }
        #else
        let wasSelected = placingNote
        closePlacementPanel()
        endDrawing()
        markupTool = nil
        choosingOCRRegion = false
        placingNote = !wasSelected
        #endif
    }

    private func toggleDrawingTool(_ tool: ReaderPDFDrawingTool) {
        #if os(macOS)
        let wasSelected: Bool
        if tool.kind.isShape { wasSelected = shapeTool?.isCloud == false }
        else if tool == .callout { wasSelected = selectedCallout != nil }
        else if tool == .textBox { wasSelected = showsTextProperties && selectedCallout == nil }
        else { wasSelected = showsPenProperties }
        closeAnnotationProperties()
        #else
        let wasSelected = drawTool == tool
        closePlacementPanel()
        placingNote = false
        #endif
        markupTool = nil
        endDrawing()
        if !wasSelected { beginDrawing(tool) }
    }

    #if os(iOS)
    private var ipadPanSelected: Bool {
        drawTool == nil && markupTool == nil && placementPanel == nil && !placingNote && !erasingInk && iPadContentTool == nil
    }

    private func activateIPadPan() {
        closePlacementPanel()
        endDrawing()
        placingNote = false
        erasingInk = false
        markupTool = nil
        iPadContentTool = nil
        choosingOCRRegion = false
    }

    private func selectIPadMarkupTool(_ kind: ReaderPDFMark.Kind) {
        let wasSelected = markupTool.map { markupColorKey($0) == markupColorKey(kind) } ?? false
        closePlacementPanel()
        endDrawing()
        placingNote = false
        markupTool = wasSelected ? nil : kind
        if !wasSelected && selectedText { addMark(kind) }
    }

    @ViewBuilder
    private func ipadCurrentToolIcon<Icon: View>(_ inspector: ToolInspector, icon: (Bool) -> Icon) -> some View {
        if inspector == .shape || inspector == .cloud {
            let tool = inspector == .shape ? ipadShapeTool : ipadCloudTool
            let symbol = switch tool {
            case .ellipse: "oval"
            case .line: "line.diagonal"
            case .arrow: "arrow.up.right"
            case .doubleArrow: "arrow.up.left.and.arrow.down.right"
            case .polyline: "point.topleft.down.to.point.bottomright.curvepath"
            case .polygon: "pentagon"
            case .cloud: "cloud"
            case .freeformCloud: "lasso"
            default: "rectangle"
            }
            Image(systemName: symbol).foregroundStyle(shapeStyle.stroke?.swiftUI ?? .primary)
        } else if case .markup(let kind) = inspector {
            let current = markupTool ?? kind
            ReaderPDFMarkupIcon(kind: current, color: Color(cgColor: ReaderPDFAnnotations.markupToolColor(
                for: current, selection: markupColors[markupColorKey(current)])))
        } else {
            icon(true)
        }
    }

    private func ipadToolbarProperties(_ inspector: ToolInspector) -> some View {
        let title: LocalizedStringKey = switch inspector {
        case .markup: "Color"
        case .pen: "Pen Tool"
        case .eraser: "Eraser Tool"
        case .text: "Text Tool"
        case .callout: "Callout Tool"
        case .cloud: "Cloud Tool"
        case .shape: "Shapes"
        case .note: "Note Tool"
        case .stamp: "Stamps"
        case .signature: "Signatures"
        case .date: "Date Tool"
        }
        return ipadPropertiesPopover(title) { ipadToolInspector = nil } content: {
            ipadToolbarPropertyControls(inspector)
        }
    }

    @ViewBuilder
    private func ipadToolbarPropertyControls(_ inspector: ToolInspector) -> some View {
        switch inspector {
        case .markup(let kind):
            let current = markupTool ?? kind
            markupControls(current, color: Binding(get: { markupColors[kind] }, set: { markupColors[kind] = $0 }))
            if kind == .squiggly {
                Picker("Style", selection: Binding(get: { underlineStyle }, set: { style in
                    underlineStyle = style
                    markupTool = style
                })) {
                    Text("Straight underline").tag(ReaderPDFMark.Kind.underline)
                    Text("Wavy underline").tag(ReaderPDFMark.Kind.squiggly)
                }
                .pickerStyle(.segmented)
            }
        case .pen:
            Picker("Pen Tool", selection: Binding(get: { ipadPenInput }, set: { tool in
                ipadPenInput = tool
                beginDrawing(tool)
            })) {
                Text(ReaderPDFDrawingTool.pencil.name).tag(ReaderPDFDrawingTool.pencil)
                Text(ReaderPDFDrawingTool.freehand.name).tag(ReaderPDFDrawingTool.freehand)
            }
            .pickerStyle(.segmented)
            penControls(Binding(get: { ipadResolvedPenStyle }, set: { ipadPenStyle = $0 }))
        case .eraser:
            eraserProperties
        case .text:
            ReaderPDFTextProperties(style: $textStyle)
        case .callout:
            calloutControls($calloutDefaults, style: $calloutTextDefaults)
        case .shape, .cloud:
            let tool = inspector == .shape ? ipadShapeTool : ipadCloudTool
            shapePreview(tool, style: shapeStyle)
            let candidates: [ReaderPDFDrawingTool] = inspector == .shape
                ? [.rectangle, .ellipse, .line, .arrow, .doubleArrow, .polyline, .polygon] : [.cloud, .freeformCloud]
            Picker("Shape", selection: Binding(get: { tool }, set: { selected in
                if inspector == .shape { ipadShapeTool = selected } else { ipadCloudTool = selected }
                beginDrawing(selected)
            })) {
                ForEach(candidates) { Text($0.name).tag($0) }
            }
            shapeControls(tool, style: ipadShapeStyle, closed: tool.lineEnds == nil && tool != .polyline)
        case .note:
            noteProperties
        case .stamp:
            stampChoices
        case .signature:
            signatureChoices
        case .date:
            signingDateProperties
        }
    }

    private var ipadShapeStyle: Binding<ReaderPDFShapeStyle> {
        Binding(get: { shapeStyle }, set: { value in
            var style = value
            style.cloud = style.line == .scalloped ? style.cloud ?? .init() : nil
            if style.isValid { shapeStyle = style }
        })
    }

    private var ipadPenSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pen Settings").font(.headline)
            ReaderPDFColorChoices(role: .pen, title: "Color", selection: Binding(
                get: { ipadResolvedPenStyle.color },
                set: { color in
                    if let preset = ReaderPDFMark.Color.allCases.first(where: {
                        ReaderPDFAnnotationStyle.Color(penColor($0).swiftUI) == color
                    }) {
                        drawColor = preset
                        ipadPenStyle.color = nil
                    } else {
                        ipadPenStyle.color = color
                    }
                }
            ), defaultColor: .blue, presets: ReaderPDFMark.Color.allCases.map { penColor($0).swiftUI },
               presetLabels: ReaderPDFMark.Color.allCases.map { LocalizedStringKey($0.name) })
            Text("Width \(Int(ipadPenStyle.width)) pt")
            Slider(value: $ipadPenStyle.width, in: 1...18, step: 1).accessibilityLabel("Pen Width")
            Text("Opacity \(Int(ipadPenStyle.opacity * 100))%")
            Slider(value: $ipadPenStyle.opacity, in: 0.1...1, step: 0.05).accessibilityLabel("Pen Opacity")
            Text("Eraser Size \(Int(eraserSize)) pt")
            Slider(value: $eraserSize, in: 2...40, step: 1).accessibilityLabel("Eraser Size")
        }
        .frame(minWidth: 250)
        .padding(16)
        .presentationCompactAdaptation(.popover)
    }

    private var ipadResolvedPenStyle: ReaderPDFPenStyle {
        var style = ipadPenStyle
        style.color = style.color ?? ReaderPDFAnnotationStyle.Color(penColor(drawColor).swiftUI)
        return style
    }

    private func penColor(_ color: ReaderPDFMark.Color) -> ReaderPDFAnnotationStyle.Color {
        switch color {
        case .black: .init(red: 0, green: 0, blue: 0, alpha: 1)
        case .blue: .init(red: 0, green: 0.48, blue: 1, alpha: 1)
        case .red: .init(red: 1, green: 0.23, blue: 0.19, alpha: 1)
        case .green: .init(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)
        }
    }

    private func toggleIPadEraser() {
        let enabling = !erasingInk
        closePlacementPanel()
        endDrawing()
        placingNote = false
        markupTool = nil
        choosingOCRRegion = false
        if enabling {
            pdfView.clearSelection()
            pdfView.clearOCRSelection()
        }
        erasingInk = enabling
    }

    private func ipadMarkupButton(_ kind: ReaderPDFMark.Kind, title: LocalizedStringKey, icon: String) -> some View {
        annotationToolButton(title, icon: icon, selected: markupTool == kind,
                             color: kind == .highlight ? .yellow : .orange) {
            let wasSelected = markupTool == kind
            closePlacementPanel()
            endDrawing()
            placingNote = false
            markupTool = wasSelected ? nil : kind
            if !wasSelected, selectedText { addMark(kind) }
        }
    }
    #endif

    @ViewBuilder
    private var annotationActions: some View {
        #if os(iOS)
        Button("Show Annotations", systemImage: "list.bullet.rectangle") { sidebarSection = .annotations }
        #endif
        if canAnnotate {
            #if os(macOS)
            markupToolbarButton(.highlight, title: "Highlight")
            markupToolbarButton(underlineStyle, title: "Underline or Squiggly")
            markupToolbarButton(.strikeOut, title: "Strikeout")
            annotationButton(.note, icon: "ellipsis.bubble")
            #else
            annotationButton(.highlight, icon: "highlighter")
            annotationButton(.underline, icon: "underline")
            annotationButton(.squiggly, icon: "waveform.path")
            annotationButton(.strikeOut, icon: "strikethrough")
            annotationButton(.note, icon: "note.text")
            placementMenuAction(.stamp)
            placementMenuAction(.signature)
            Menu("Drawing Tools", systemImage: "pencil.tip") {
                Button(ReaderPDFDrawingTool.pencil.name) { beginDrawing(.pencil) }
                ForEach([ReaderPDFDrawingTool.freehand, .rectangle, .ellipse, .arrow, .textBox, .polyline, .polygon, .cloud, .freeformCloud, .callout]) { tool in
                    Button(tool == .freeformCloud ? LocalizedStringKey("Freeform Cloud") : tool.name) { beginDrawing(tool) }
                }
                Picker("Color", selection: $drawColor) {
                    ForEach(ReaderPDFMark.Color.allCases) { color in Text(color.name).tag(color) }
                }
            }
            .disabled(writingMarks)
            #endif
        }
    }

    private func markupToolbarButton(_ kind: ReaderPDFMark.Kind, title: LocalizedStringKey) -> some View {
        let selected = markupTool.map { markupColorKey($0) == markupColorKey(kind) } ?? false
        let color = Color(cgColor: ReaderPDFAnnotations.markupToolColor(
            for: kind, selection: selected ? markupColor : markupColors[markupColorKey(kind)]))
        return inspectorToolButton(title, selected: selected, inspector: .markup(markupColorKey(kind)), action: {
            #if os(macOS)
            selectMarkupTool(kind)
            #else
            selectIPadMarkupTool(kind)
            #endif
        }) { showsStyle in
            ReaderPDFMarkupIcon(kind: selected ? markupTool ?? kind : kind, color: showsStyle ? color : nil)
        }
        .disabled(writingMarks)
    }

    private func annotationButton(_ kind: ReaderPDFMark.Kind, icon: String) -> some View {
        Button(kind.name, systemImage: icon) {
            #if os(macOS)
            if kind.isTextMarkup { selectMarkupTool(kind) }
            else if kind == .note { startStickyNoteTool() }
            else { addMark(kind) }
            #else
            addMark(kind)
            #endif
        }
        #if os(macOS)
        .accessibilityAddTraits((markupTool == kind || (kind == .note && showsNoteProperties)) ? .isSelected : [])
        .disabled(writingMarks)
        #else
        .disabled(writingMarks || (kind != .note && !selectedText))
        #endif
    }

    private var editingMenu: some View {
        Menu("Page Editing", systemImage: "doc.on.doc") {
            #if os(macOS)
            Button("Text", systemImage: "textformat", action: toggleBodyTextEditing)
                .disabled(!canEditBodyText)
            editingActions(includesPageChanges: true)
            #else
            iPadContentToolButtons
            editingActions(includesPageChanges: false)
            #endif
        }
    }

    #if os(iOS)
    private var iPadContentToolButtons: some View {
        ForEach(ReaderPDFIPadContentTool.allCases) { tool in
            let selected = iPadContentTool == tool
            HStack(spacing: 2) {
                ReaderPDFAnnotationToolButton(title: tool.title, selected: selected && !isIPadAnnotationMenuEnabled, action: {
                    guard canEditBodyText else { return }
                    showsIPadContentProperties = false
                    pdfView.clearSelection()
                    pdfView.clearOCRSelection()
                    iPadContentTool = selected ? nil : tool
                }) { _ in
                    if isIPadAnnotationMenuEnabled {
                        Label(tool.title, systemImage: tool.symbol).labelStyle(.titleAndIcon).padding(.horizontal, 9)
                    } else {
                        Image(systemName: tool.symbol)
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                if selected, isIPadAnnotationMenuEnabled {
                    ReaderPDFAnnotationToolButton(title: "Properties", selected: false, action: {
                        showsIPadContentProperties = true
                    }) { _ in
                        Image(systemName: tool.symbol).foregroundStyle(Color.accentColor)
                    }
                }
            }
            .padding(.horizontal, selected && isIPadAnnotationMenuEnabled ? 3 : 0)
            .background(selected && isIPadAnnotationMenuEnabled ? Color.primary.opacity(0.08) : .clear, in: .capsule)
            .disabled(!canEditBodyText)
        }
    }
    #endif

    @ViewBuilder
    private var cancelPageExportButton: some View {
        if preparingPageExport != nil {
            Button("Cancel Page Export", systemImage: "xmark") { preparingPageExport?.cancel() }
        }
    }

    @ViewBuilder
    private func editingActions(includesPageChanges: Bool) -> some View {
        #if os(iOS)
        Button("Page Thumbnails", systemImage: "square.grid.2x2") { showPageThumbnails() }
        #endif
        cancelPageExportButton
        if canManagePages && includesPageChanges {
            Button("Insert Pages from PDF", systemImage: "folder") { importPDF(after: activePageID) }
                .disabled(revisionIsBusy)
            Button("Split Before Current Page", systemImage: "scissors") { splitAtCurrentPage() }
                .disabled(!canExportPages || pageIndex == 0)
        }
    }

    private var signMenu: some View {
        Menu("Form and Signature Tools", systemImage: "signature") {
            if let protection { Text(String(appLocalized: protection.message)) }
            placementMenuAction(.signature)
            placementMenuAction(.date)
            placementMenuAction(.checkmark)
            placementMenuAction(.cross)
            placementMenuAction(.stamp)
            Button("Choose Image…", systemImage: "photo", action: chooseSigningImage)
                .disabled(!canInsertSigningImage)
        }
    }

    private func placementMenuAction(_ panel: PlacementPanel) -> some View {
        let (title, icon): (LocalizedStringKey, String) = switch panel {
        case .signature: ("Signature", "signature")
        case .stamp: ("Stamp", "seal")
        case .date: ("Date", "calendar")
        case .checkmark: ("Checkmark", "checkmark.square")
        case .cross: ("Cross", "xmark.square")
        }
        return Button(title, systemImage: icon) {
            openPlacementPanel(panel)
        }
        .disabled(!canAnnotate || writingMarks)
    }

    private var exportMenu: some View {
        Menu("Export and Print", systemImage: "square.and.arrow.up") {
            if let protection { Text(String(appLocalized: protection.message)) }
            exportActions
        }
    }

    @ViewBuilder
    private var exportActions: some View {
        Button("Export Original PDF", systemImage: "doc.richtext") { exportOriginal() }.disabled(!canStartPDFExport)
        if ReaderPDFEditing.allowsFormSaving(protection) {
            Button("Export PDF Copy", systemImage: "doc.on.doc") { prepareExport() }.disabled(!canStartPDFExport)
        }
        if protection == nil {
            Button("Export Flattened Copy", systemImage: "doc.zipper") { prepareExport(flattened: true) }
                .disabled(!canStartPDFExport)
        }
        annotationSummaryExportMenu
        if preparingPrint != nil {
            Button("Cancel Preparing to Print", systemImage: "xmark") { preparingPrint?.cancel() }
        } else {
            Button("Print…", systemImage: "printer", action: printPDF).disabled(!canPrint)
        }
    }

    private func followReadingChapter(_ location: ReaderLocation?) {
        guard sidebarSection == .contents, outlineTitleEdit == nil, outlineDestination == nil,
              outlinePreview == nil, !showingPages, let chapterTitles, let document,
              let index = location?.pageIndex, let page = document.page(at: index) else { return }
        let path = chapterTitles.outlinePath(at: index, on: page, point: location?.pdfPagePoint)
        guard selectedOutlinePath != path else { return }
        if let path {
            for depth in 1..<path.count { expandedOutlinePaths.insert(Array(path.prefix(depth))) }
        }
        // Updating the highlight must not navigate back to the chapter's start.
        selectedOutlinePath = path
        if focusedOutlinePath != nil { focusedOutlinePath = path }
    }

    private func outline(didNavigate: @escaping () -> Void) -> some View {
        let preview = outlinePreview?.document === document ? outlinePreview : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if let root = document?.outlineRoot, root.numberOfChildren > 0 {
                        let editor: ((PDFOutline, [Int]) -> AnyView)? = canEditOutline ? { AnyView(outlineActions($0, path: $1)) } : nil
                        ForEach(0..<(preview?.count(root) ?? root.numberOfChildren), id: \.self) { index in
                            if let child = preview?.child(root, at: index) ?? root.child(at: index) {
                                ReaderPDFOutlineItem(item: child, path: [index], preview: preview,
                                                     insertionAfter: outlineTitleEdit?.insertionAfter,
                                                     selection: $selectedOutlinePath, expanded: $expandedOutlinePaths,
                                                     focus: $focusedOutlinePath,
                                                     titleEditor: outlineTitleEditor, rename: renameOutline, edit: editor) { source, target in
                                    outlineDestination = nil
                                    followInternalLink(target, from: source)
                                    didNavigate()
                                }
                            }
                        }
                    } else if outlineTitleEdit == nil {
                        Text("This PDF has no table of contents.").foregroundStyle(.secondary)
                    }
                    if outlineTitleEdit?.insertionAfter == nil, let field = outlineTitleEditor(at: []) {
                        field.padding(.horizontal, 6).padding(.leading, ReaderPDFOutlineItem.indentation).id("ReaderNewOutlineEntry")
                    }
                }
                .padding(8)
            }
            .onAppear { followReadingChapter(displayedLocation(capturingPoint: true)) }
            .task(id: selectedOutlinePath) {
                guard let path = selectedOutlinePath, !path.isEmpty, outlineTitleEdit == nil else { return }
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(path) }
            }
            #if os(macOS)
            .modifier(ReaderOutlineDrag(root: document?.outlineRoot, enabled: canEditOutline && outlineTitleEdit == nil) { move in
                guard let document, canEditOutline, let path = move.resultPath,
                      let preview = ReaderOutlinePreview(document: document, move: move) else { return }
                let previousSelection = selectedOutlinePath
                let previousExpansion = expandedOutlinePaths
                outlineDestination = nil
                outlinePreview = preview
                expandedOutlinePaths = Set(previousExpansion.map { move.updatedPath($0) })
                for depth in 1..<path.count { expandedOutlinePaths.insert(Array(path.prefix(depth))) }
                selectedOutlinePath = path
                performEdit(.outline(.relocate(move)), onFinish: {
                    outlinePreview = nil
                    if self.document === document {
                        expandedOutlinePaths = previousExpansion
                        if selectedOutlinePath == path { selectedOutlinePath = previousSelection }
                    }
                })
            })
            #endif
            .task(id: outlineTitleEdit) {
                guard case .add = outlineTitleEdit else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo("ReaderNewOutlineEntry", anchor: .bottom)
            }
        }
    }

    private enum OutlineTitleEdit: Equatable {
        case add(pageID: String, title: String, after: [Int]?)
        case rename(path: [Int], expectedTitle: String?)

        var insertionAfter: [Int]? {
            if case .add(_, _, let path) = self { return path }
            return nil
        }

        // The empty path distinguishes the draft from every existing row.
        var path: [Int] {
            switch self {
            case .add: []
            case .rename(let path, _): path
            }
        }
    }

    private var canEditOutline: Bool {
        canManagePages && document?.allowsDocumentChanges == true && !revisionIsBusy && !writingMarks
    }

    private var addOutlineButton: some View {
        Button("Add Outline Entry at Current Page", systemImage: "plus", action: addOutlineEntry)
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .disabled(activePageID == nil || !canEditOutline || selectedOutlinePath == [])
    }

    private func addOutlineEntry() {
        guard canEditOutline, let activePageID, let index = pageOrder.indices[activePageID],
              let page = document?.page(at: index) else { return }
        // Capture the PDF selection before the outline field takes focus.
        let selection = canExtractText ? (pdfView.selectedReaderWord ?? pdfView.currentSelection?.string) : nil
        let title = ReaderPDFChapterTitles.suggestedOutlineTitle(at: index, selectedText: selection,
                                                                pageText: canExtractText ? page.string : nil)
        let after = selectedOutlinePath.flatMap { path -> [Int]? in
            guard !path.isEmpty, var item = document?.outlineRoot else { return nil }
            for index in path {
                guard index < item.numberOfChildren, let child = item.child(at: index) else { return nil }
                item = child
            }
            return path
        }
        if let after {
            for depth in 1..<after.count { expandedOutlinePaths.insert(Array(after.prefix(depth))) }
        }
        presentOutlineTitle(.add(pageID: activePageID, title: title, after: after))
    }

    private func presentOutlineTitle(_ change: OutlineTitleEdit) {
        guard canEditOutline else { return }
        #if os(macOS)
        splitOptions?.showsSidebar.wrappedValue = false
        #endif
        outlineDestination = nil
        sidebarSection = .contents
        selectedOutlinePath = change.path
        outlineTitleFingerprint = documentFingerprint
        outlineTitleEdit = change
    }

    private func renameOutline(_ item: PDFOutline, path: [Int]) {
        presentOutlineTitle(.rename(path: path, expectedTitle: item.label))
    }

    private func outlineTitleEditor(at path: [Int]) -> ReaderSidebarTitleEditor? {
        guard let edit = outlineTitleEdit, edit.path == path, let fingerprint = outlineTitleFingerprint else { return nil }
        let title: String = switch edit {
        case .add(_, let title, _): title
        case .rename(_, let label): label ?? ""
        }
        return ReaderSidebarTitleEditor(title: title, isSelected: selectedOutlinePath == path,
                                        isNew: path.isEmpty, prompt: "Title", identifier: "ReaderPDFOutlineTitle") { name in
            guard canEditOutline, documentFingerprint == fingerprint else { return }
            let change: ReaderPDFEditing.OutlineEdit = switch edit {
            case .add(let id, _, let after): .add(label: name, pageID: id, after: after)
            case .rename(let path, let label): .rename(path: path, expected: label, label: name)
            }
            let after = edit.insertionAfter
            var savedPath = path.isEmpty ? [document?.outlineRoot?.numberOfChildren ?? 0] : path
            if let after, let index = after.last { savedPath = Array(after.dropLast()) + [index + 1] }
            performEdit(.outline(change), onSuccess: {
                if let after {
                    let depth = after.count - 1
                    expandedOutlinePaths = Set(expandedOutlinePaths.map { branch in
                        var updated = branch
                        if branch.count > depth, branch.starts(with: after.dropLast()), branch[depth] > after[depth] {
                            updated[depth] += 1
                        }
                        return updated
                    })
                }
                if selectedOutlinePath == (path.isEmpty ? after : path) { selectedOutlinePath = savedPath }
            })
        } close: {
            guard outlineTitleEdit == edit else { return }
            if selectedOutlinePath == [] { selectedOutlinePath = edit.insertionAfter }
            outlineTitleEdit = nil
            outlineTitleFingerprint = nil
        }
    }

    private struct OutlineDestination {
        let path: [Int]
        let label: String?
        let fingerprint: String
    }

    @ViewBuilder
    private func outlineActions(_ item: PDFOutline, path: [Int]) -> some View {
        let label = item.label
        Button("Delete", role: .destructive) {
            outlineDestination = nil
            selectedOutlinePath = nil
            performEdit(.outline(.delete(path: path, expected: label)))
        }
        Button("Rename") { renameOutline(item, path: path) }
        Button("Change Destination") {
            guard canEditOutline else { return }
            toggleToolMode(.read)
            #if os(macOS)
            pansPDF = false
            #else
            sidebarSection = nil
            #endif
            selectedOutlinePath = path
            outlineDestination = OutlineDestination(path: path, label: label, fingerprint: documentFingerprint)
        }
    }

    private func pickOutlineDestination(at point: CGPoint) {
        guard let target = outlineDestination, canEditOutline, target.fingerprint == documentFingerprint,
              let document, pdfView.document === document, let page = pdfView.page(for: point, nearest: false) else { return }
        let index = document.index(for: page)
        let location = pdfView.convert(point, to: page)
        guard pageIDs.indices.contains(index), page.bounds(for: .cropBox).contains(location) else { return }
        outlineDestination = nil
        performEdit(.outline(.retarget(path: target.path, expected: target.label, pageID: pageIDs[index], point: location)))
    }

    private var outlineDestinationPrompt: some View {
        HStack {
            Image(systemName: "scope")
            #if os(macOS)
            Text("Double-click the PDF to set the destination")
            #else
            Text("Double-tap the PDF to set the destination")
            #endif
            Button("Cancel", role: .cancel) { outlineDestination = nil }
        }
        .padding(8)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        #if os(macOS)
        .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
        #endif
        .padding(8)
    }

    private var pdfSearchOptions: ReaderSearchOptions {
        .init(caseSensitiveQuery: matchSearchCase ? query.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
              wholeWords: matchWholeWords)
    }

    #if os(macOS)
    private var searchHistoryKey: String { "reader.pdf.searchHistory." + book.id }

    private func saveSearchHistory(_ terms: [String]) {
        pendingSearchTerm = nil
        searchHistory = terms
        guard document?.isEncrypted == false else { return }
        if terms.isEmpty { UserDefaults.standard.removeObject(forKey: searchHistoryKey) }
        else { UserDefaults.standard.set(terms, forKey: searchHistoryKey) }
    }

    private func rememberSearch() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= 256, searchHistory.first != term else { return }
        saveSearchHistory([term] + Array(searchHistory.filter { $0 != term }.prefix(9)))
    }

    private var searchOptionsMenu: some View {
        Menu {
            Toggle("Match Case", isOn: $matchSearchCase)
            Toggle("Whole Words", isOn: $matchWholeWords)
            Divider()
            Section("Search History") {
                ForEach(searchHistory, id: \.self) { term in
                    Button {
                        query = term
                        showSearch()
                        submitPDFSearch()
                    } label: { Text(verbatim: term).lineLimit(1) }
                }
            }
            Divider()
            Button("Clear Search History") { saveSearchHistory([]) }
                .disabled(searchHistory.isEmpty)
        } label: {
            HStack(spacing: 1) {
                Image(systemName: "magnifyingglass")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(matchSearchCase || matchWholeWords ? Color.accentColor : .secondary)
            .frame(width: 26, height: 26)
            .contentShape(.rect)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Search Options")
        .onChange(of: matchSearchCase) { if !query.isEmpty { search() } }
        .onChange(of: matchWholeWords) { if !query.isEmpty { search() } }
    }

    private var documentSearchTool: some View {
        HStack(spacing: 4) {
            searchOptionsMenu
            pdfSearchField
                .textFieldStyle(.plain)
                .frame(width: 132)
                .task(id: pendingSearchTerm) {
                    guard let term = pendingSearchTerm, term == query else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    if term.trimmingCharacters(in: .whitespacesAndNewlines) != ocrQuery { search() }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled && pendingSearchTerm == query { rememberSearch() }
                }
                .onExitCommand {
                    pendingSearchTerm = nil
                    searchFocused = false
                    if sidebarSection == .search { sidebarSection = nil }
                }
            Button {
                query = ""
                pendingSearchTerm = nil
                search()
                showSearch()
            } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Clear Search")
            .disabled(query.isEmpty)
            .opacity(query.isEmpty ? 0 : 1)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(.primary.opacity(0.08), in: .rect(cornerRadius: 5))
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor.opacity(0.7), lineWidth: 3)
                    .allowsHitTesting(false)
            }
        }
        .background { searchToolbarButton.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true) }
        .onAppear {
            if document?.isEncrypted == false {
                searchHistory = UserDefaults.standard.stringArray(forKey: searchHistoryKey) ?? []
            }
        }
    }
    #endif

    private func submitPDFSearch() {
        #if os(macOS)
        rememberSearch()
        #endif
        search()
    }

    private func showSearch() {
        #if os(macOS)
        searchFocused = true
        #else
        reviewingRecognition = false
        sidebarSection = .search
        searchFocusRequest += 1
        #endif
    }

    @ViewBuilder
    private func searchPanel(didNavigate: @escaping () -> Void) -> some View {
        if reviewingRecognition && !latestRecognition.isEmpty { recognitionReview }
        else { regularSearchPanel(didNavigate: didNavigate) }
    }

    private var pdfSearchField: some View {
        TextField("Search in \(book.title)", text: Binding(get: { query }, set: { value in
            guard value != query else { return }
            query = value
            pendingSearchTerm = value
        }))
            .focused($searchFocused)
            .onSubmit(submitPDFSearch)
            #if os(iOS)
            .task(id: searchFocusRequest) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                searchFocused = true
            }
            #endif
    }

    #if os(macOS)
    private enum SearchResult {
        case indexed(ReaderSearchHit)
        case selection(PDFSelection)
        case scan(ReaderPDFOCRSearchResult)
    }

    private struct SearchPage: Identifiable {
        let id: Int
        let count: Int
        let items: [SearchResult]
    }

    private var groupedSearchResults: [SearchPage] {
        var rows: [Int: [SearchResult]] = [:]
        var counts = textIndex.pdfPages.counts
        for hit in textIndex.matches {
            rows[hit.unit, default: []].append(.indexed(hit))
            if textIndex.pdfPages.counts.isEmpty { counts[hit.unit, default: 0] += 1 }
        }
        for (page, hit) in textIndex.pdfPages.first where rows[page] == nil {
            rows[page] = [.indexed(hit)]
        }
        if let document {
            for selection in matches {
                guard let page = selection.pages.first, page.document === document else { continue }
                let index = document.index(for: page)
                rows[index, default: []].append(.selection(selection))
                counts[index, default: 0] += 1
            }
        }
        if canExtractText && !ocrResults.pages.counts.isEmpty {
            let scans = Dictionary(grouping: ocrResults.matches, by: \.pageID)
            for (id, first) in ocrResults.pages.first {
                guard let index = pageOrder.indices[id] else { continue }
                counts[index, default: 0] += ocrResults.pages.counts[id] ?? 0
                rows[index, default: []].append(contentsOf: (scans[id] ?? [first]).map(SearchResult.scan))
            }
        }
        return rows.keys.sorted().map { SearchPage(id: $0, count: counts[$0] ?? 0, items: rows[$0] ?? []) }
    }

    private func reveal(_ result: SearchResult) {
        rememberSearch()
        switch result {
        case .indexed(let hit): revealSearchHit(hit)
        case .selection(let selection): revealSearchSelection(selection)
        case .scan(let scan): revealOCRResult(pageID: scan.pageID, regions: scan.regions)
        }
    }

    private func stepSearch(_ pages: [SearchPage], forward: Bool, proxy: ScrollViewProxy) {
        guard let target = ReaderPDFMatchNavigation.next(in: pages, id: \.id, selected: selectedSearchPage,
                                                         visible: pageIndex, forward: forward),
              let result = target.items.first else { return }
        reveal(result)
        proxy.scrollTo(target.id, anchor: .top)
    }

    private func searchPageControls(_ pages: [SearchPage], proxy: ScrollViewProxy) -> some View {
        let count = pages.reduce(0) { $0 + $1.count }
        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                Button("Previous Matching Page", systemImage: "chevron.left") {
                    stepSearch(pages, forward: false, proxy: proxy)
                }
                Button("Next Matching Page", systemImage: "chevron.right") {
                    stepSearch(pages, forward: true, proxy: proxy)
                }
            }
            .disabled(pages.isEmpty || pendingJump?.isSearch == true)
            Spacer(minLength: 2)
            Text("Found: \(count)").fontWeight(.bold).monospacedDigit().lineLimit(1)
            Spacer(minLength: 2)
            if searchInProgress {
                Button("Cancel Search", systemImage: "stop.circle", action: cancelPDFSearch)
            } else {
                ReaderSearchIndexMenu(session: textIndex)
            }
            Button("Close Search", systemImage: "xmark") { sidebarSection = nil }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(ReaderPDFToolbarButtonStyle())
        .padding(.horizontal, 6)
        .frame(height: 44)
    }

    @ViewBuilder
    private func searchPreview(_ result: SearchResult) -> some View {
        switch result {
        case .indexed(let hit):
            Button { reveal(result) } label: { searchExcerpt(hit.excerpt, match: hit.excerptRange) }
        case .selection(let selection):
            Button { reveal(result) } label: {
                if canExtractText, let page = selection.pages.first, let text = page.string,
                   selection.numberOfTextRanges(on: page) > 0,
                   let range = Range(selection.range(at: 0, on: page), in: text) {
                    let preview = ReaderSearchText.preview(text as NSString, around: NSRange(range, in: text))
                    searchExcerpt(preview.text, match: preview.range)
                } else {
                    Text("Match")
                }
            }
        case .scan(let scan):
            Button { reveal(result) } label: { searchExcerpt(scan.hit.excerpt, match: scan.hit.excerptRange) }
                .contextMenu {
                    ocrActions(scan.hit.match, pageID: scan.pageID, regions: scan.regions, exact: scan.hasExactRegions)
                }
        }
    }

    private func searchExcerpt(_ excerpt: String, match: NSRange?) -> Text {
        var value = AttributedString(excerpt)
        if let match, let range = Range(match, in: value) {
            value[range].backgroundColor = Color(red: 1, green: 0.92, blue: 0.49)
            value[range].foregroundColor = .black
        }
        return Text(value)
    }

    private func searchGroup(_ page: SearchPage) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Page \(page.id + 1)")
                Spacer()
                Group {
                    if page.count == 1 { Text("1 item") } else { Text("\(page.count) items") }
                }
                .foregroundStyle(.secondary)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 20)
            .frame(height: 30)
            .background(.primary.opacity(0.035))
            Divider()
            ForEach(Array(page.items.enumerated()), id: \.offset) { _, item in
                searchPreview(item)
                    .buttonStyle(ReaderPDFSearchPreviewStyle())
            }
            Divider()
        }
    }
    #endif

    private var searchInProgress: Bool {
        isSearching || boundarySearch != nil || textIndex.isWorking || ocrSearchTask != nil || pendingJump?.isSearch == true
    }

    private func cancelPDFSearch() {
        cancelSearchJump()
        document?.cancelFindString()
        isSearching = false
        textIndex.cancel()
        cancelBoundarySearch()
        ocrSearchEnabled = false
        ocrSearchTask?.cancel()
        ocrSearchTask = nil
    }

    private func regularSearchPanel(didNavigate: @escaping () -> Void) -> some View {
        #if os(macOS)
        let pages = groupedSearchResults
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                searchPageControls(pages, proxy: proxy)
                Divider()
                ReaderSearchStatus(session: textIndex, showsIndexMenu: false)
                    .padding(.horizontal, 10)
                if canExtractText && ocrQuery.isEmpty && !recognizedPages.isEmpty {
                    searchList(didNavigate: didNavigate)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(pages) { page in searchGroup(page).id(page.id) }
                        }
                    }
                }
            }
        }
        #else
        return VStack {
            HStack {
                pdfSearchField
                if searchInProgress { Button("Cancel", action: cancelPDFSearch) }
                Button("Search", action: search)
            }
            ReaderSearchStatus(session: textIndex)
            searchList(didNavigate: didNavigate)
        }
        .padding()
        #endif
    }

    private func searchList(didNavigate: @escaping () -> Void) -> some View {
        List {
            ForEach(textIndex.matches) { match in
                Button {
                    revealSearchHit(match)
                    didNavigate()
                } label: {
                    VStack(alignment: .leading) {
                        Text(match.excerpt).lineLimit(3)
                        if let label = document?.page(at: match.unit)?.label {
                            Text(label).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            ForEach(Array(matches.enumerated()), id: \.offset) { _, match in
                Button {
                    revealSearchSelection(match)
                    didNavigate()
                } label: {
                    VStack(alignment: .leading) {
                        Text(canExtractText ? match.string ?? String(appLocalized: "Match") : String(appLocalized: "Match"))
                            .lineLimit(2)
                        if let page = match.pages.first, let label = page.label {
                            Text(label).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if canExtractText, ocrQuery.isEmpty, !recognizedPages.isEmpty {
                Section("Scan Recognition") {
                    ForEach(pageIDs.flatMap { recognizedPages[$0] ?? [] }) { line in
                        ocrResult(line.text, excerpt: line.text, pageID: line.pageID, regions: [line.bounds],
                                  exact: true, navigate: didNavigate)
                    }
                }
            } else if canExtractText, !ocrResults.matches.isEmpty {
                Section("Scan Recognition") {
                    ForEach(ocrResults.matches) { result in
                        ocrResult(result.hit.match, excerpt: result.hit.excerpt, pageID: result.pageID,
                                  regions: result.regions, exact: result.hasExactRegions, navigate: didNavigate)
                    }
                }
            }
        }
    }

    private var recognitionLanguageMenu: some View {
        Menu("Recognition Languages", systemImage: "globe") {
            let selected = recognitionProfile.languages
            Button("Reset Recognition Languages") { recognitionLanguages = "" }
                .disabled(recognitionLanguages.isEmpty)
            Divider()
            ForEach(ReaderPDFRecognition.availableLanguages, id: \.self) { language in
                Toggle(isOn: Binding(get: { selected.contains(language) }, set: { enabled in
                    let other = selected.filter { $0 != language }
                    recognitionLanguages = (enabled ? other + [language] : other).joined(separator: ",")
                })) {
                    Text(verbatim: locale.localizedString(forIdentifier: language) ?? language)
                }
                .disabled(selected == [language])
            }
        }
        .disabled(ReaderPDFRecognition.availableLanguages.isEmpty)
    }

    private func beginRegionRecognition() {
        #if os(macOS)
        toggleToolMode(.read)
        pansPDF = false
        #endif
        choosingOCRRegion = true
        regionStart = nil
        regionEnd = nil
    }

    private func reviewRecognition() {
        openRecognizedText()
        reviewingRecognition = true
        searchFocused = false
    }

    private var ocrMenu: some View {
        Menu("Scan Recognition", systemImage: "text.viewfinder") {
            if privateRecognition != nil { Text("Recognition results are available while this PDF is open.") }
            recognitionLanguageMenu
            if let fraction = ocrProgress {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                Button("Cancel Recognition", role: .cancel) { ocrTask?.cancel() }
            } else {
                Button("Recognize Current Page") {
                    if let activePageID { recognize([activePageID]) }
                }.disabled(activePageID == nil)
                Button("Recognize Selected Pages") {
                    recognize(selectedPageIDs)
                }.disabled(selectedPageIDs.isEmpty)
                Button("Recognize Page Region", action: beginRegionRecognition).disabled(activePageID == nil)
                Button("Recognize Entire PDF") { recognize(Set(pageIDs)) }
            }
            Button("View Recognized Text", action: openRecognizedText).disabled(recognizedPages.isEmpty)
            if protection == nil {
                Button("Review Last Recognition", action: reviewRecognition)
                .disabled(latestRecognition.isEmpty || ocrTask != nil || preparingSearchablePDF)
                Button("Export Last Recognition as Searchable PDF") { prepareSearchableExport() }
                    .disabled(latestRecognition.isEmpty || ocrTask != nil || preparingSearchablePDF)
            }
        }
    }

    private func openRecognizedText() {
        selectedSearchPage = nil
        reviewingRecognition = false
        cancelSearchJump()
        document?.cancelFindString()
        isSearching = false
        query = ""
        ocrQuery = ""
        ocrSearchEnabled = false
        clearOCRSearchResults()
        cancelBoundarySearch()
        matches.removeAll()
        textIndex.search("")
        sidebarSection = .search
    }

    private struct RecognitionCorrection {
        let line: ReaderPDFRecognizedLine
        let key: ReaderPDFRecognitionCacheKey
    }

    private var recognitionReview: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Review Scan Recognition").font(.headline)
                Spacer()
                Button("Done") { reviewingRecognition = false }
            }
            .padding(.horizontal, 10)
            List {
                ForEach(latestRecognition.keys.sorted(), id: \.self) { index in
                    Section("Page \(index + 1)") {
                        ForEach(latestRecognition[index, default: []]) { line in
                            HStack {
                                Button {
                                    if let document, let page = document.page(at: index) {
                                        jumpToConfirmedTarget(.page(page, region: line.bounds), in: document)
                                    }
                                } label: {
                                    Text(line.text).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                Button("Correct", systemImage: "square.and.pencil") {
                                    guard let key = latestRecognitionKeys[index] else { return }
                                    recognitionCorrection = .init(line: line, key: key)
                                    correctedRecognitionText = line.text
                                    showingRecognitionCorrection = true
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .disabled(ocrTask != nil || preparingSearchablePDF)
                            }
                        }
                    }
                }
            }
        }
        .padding(.top, 10)
    }

    private func correctRecognizedLine() {
        guard let correction = recognitionCorrection, canRecognize, ocrTask == nil, !preparingSearchablePDF,
              let document, correction.key.fingerprint == documentFingerprint else { return }
        let text = correctedRecognitionText
        recognitionCorrection = nil
        Task {
            do {
                let key = correction.key
                let lines = try await library.correctPDFRecognitionLine(correction.line, text: text, key: key, for: book.generation)
                guard self.document === document, documentFingerprint == key.fingerprint, recognitionProfile == key.profile
                else { return }
                latestRecognition[key.target.index] = lines
                wholeOCRPages.removeValue(forKey: key.target.pageID)
                pdfView.clearOCRSelection()
                try await refreshRecognition(document, fingerprint: key.fingerprint, profile: key.profile, pageID: key.target.pageID)
                if ocrSearchEnabled && !ocrQuery.isEmpty { searchRecognizedText() }
            } catch is CancellationError {
                return
            } catch { operationError = error.localizedDescription }
        }
    }

    private func revealOCRResult(pageID: String, regions: [CGRect]) {
        guard canExtractText, let index = pageOrder.indices[pageID],
              let page = document?.page(at: index) else { return }
        let boxes = regions.map { $0.intersection(page.bounds(for: .cropBox)) }.filter { !$0.isEmpty }
        revealSearchResult(on: page, region: boxes.first) {
            pdfView.showOCRHighlights([.init(page: page, regions: boxes)])
        }
    }

    private func ocrResult(_ text: String, excerpt: String, pageID: String, regions: [CGRect], exact: Bool,
                           navigate onNavigate: @escaping () -> Void) -> some View {
        Button {
            revealOCRResult(pageID: pageID, regions: regions)
            onNavigate()
        } label: {
            VStack(alignment: .leading) {
                Text(excerpt).lineLimit(3)
                if let index = pageOrder.indices[pageID] {
                    Text("OCR · Page \(index + 1)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu { ocrActions(text, pageID: pageID, regions: regions, exact: exact) }
    }

    @ViewBuilder
    private func ocrActions(_ text: String, pageID: String, regions: [CGRect], exact: Bool) -> some View {
        Button("Copy Text") {
            guard canExtractText else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #else
            UIPasteboard.general.string = text
            #endif
        }
        if exact, canAnnotate {
            Button("Highlight Text") {
                guard let index = pageOrder.indices[pageID] else { return }
                let highlights = regions.enumerated().map { offset, bounds in
                    ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageID, bounds: bounds,
                                  kind: .highlight, contents: offset == 0 ? text : "")
                }
                persist(highlights.filter(\.hasValidGeometry))
            }
        }
    }

    private var ocrRegionPicker: some View {
        GeometryReader { _ in
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.16)
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .local)
                        .onChanged { event in
                            regionStart = event.startLocation
                            regionEnd = event.location
                        }.onEnded { event in
                            chooseRegion(from: event.startLocation, to: event.location)
                        })
                if let regionStart, let regionEnd {
                    let rect = rectangle(from: regionStart, to: regionEnd)
                    Rectangle().stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
                Button("Cancel Region Selection") { choosingOCRRegion = false }
                    .buttonStyle(.borderedProminent).padding()
            }
        }
    }

    @ViewBuilder
    private var editingOverlay: some View {
        if outlineDestination != nil {
            #if os(iOS)
            Color.clear.contentShape(.rect)
                .onTapGesture(count: 2) { point in pickOutlineDestination(at: viewPoint(point)) }
            #endif
        } else {
            toolEditingOverlay
        }
    }

    @ViewBuilder
    private var toolEditingOverlay: some View {
        #if os(macOS)
        if pageContentTool == .image, isTabActive, !showingPages, !pansPDF {
            pageImageSelectionOverlay
        } else if pickingPageLinkDestination, isTabActive, !showingPages, !pansPDF {
            Color.clear.contentShape(.rect)
                .onTapGesture { point in pickPageLinkDestination(at: point) }
                .onExitCommand(perform: exitPDFToolMode)
                .accessibilityLabel("Pick Destination Page")
        } else if pageContentTool != nil, isTabActive, !showingPages, !pansPDF {
            pageContentSelectionOverlay
        } else if offersDirectImageSelection, let frame = pageImageFrame {
            directPageImageOverlay(in: frame)
        } else if offersBodyTextSelection, let draft = savingBodyTextGeometry {
            bodyTextSelectionFrame(for: draft, editing: false)
        } else if offersBodyTextSelection, let frame = bodyTextViewport {
            if editsBodyText { bodyTextEditor(in: frame) }
            else { bodyTextMoveSelection(in: frame) }
        } else {
            annotationEditingOverlay
        }
        #else
        let activeTool = iPadContentTool ?? (showsPageLinkHighlights && isIPadAnnotationMenuEnabled ? .link : nil)
        if isTabActive, !showingPages, let tool = activeTool, let document {
            ReaderPDFIPadContentEditor(tool: tool, pdfView: pdfView, document: document, pageIDs: pageIDs,
                                      canEdit: canEditBodyText && !redacting,
                                      floatingProperties: isIPadAnnotationMenuEnabled, linksOnly: iPadContentTool == nil,
                                      offersInsertionMenu: offersIPadPDFInsertionMenu,
                                      showsProperties: $showsIPadContentProperties,
                                      edit: { performEdit($0) },
                                      moveLink: { link in
                                          performEdit(.link(link), onFinish: { pdfView.clearLinkRegionPreview() })
                                      },
                                      redact: { prepareRedactedExport($0, $1, searchable: $2, precise: $3) },
                                      dismiss: { iPadContentTool = nil }, error: { operationError = $0 })
                .id(tool)
        } else {
            annotationEditingOverlay
        }
        #endif
    }

    private var showsPageLinkHighlights: Bool {
        tools == .edit && isTabActive && !showingPages
    }

    #if os(macOS)
    private var showsPageLinkHover: Bool {
        tools == .read && isTabActive && !showingPages && !pansPDF
    }
    #endif

    #if os(iOS)
    private var offersIPadPDFInsertionMenu: Bool {
        showsPageLinkHighlights && isIPadAnnotationMenuEnabled && canEditBodyText && !redacting
    }
    #endif

    private var pageLinkToolActive: Bool {
        #if os(macOS)
        return pageContentTool == .link && !pansPDF
        #else
        return iPadContentTool == .link
        #endif
    }

    private func annotationFrame(_ bounds: CGRect, on page: PDFPage) -> CGRect {
        let viewport = pdfView.convert(bounds, from: page).standardized
        #if os(macOS)
        let origin = pdfView.isFlipped ? viewport.origin : CGPoint(x: viewport.minX, y: viewport.maxY)
        return CGRect(origin: viewPoint(origin), size: viewport.size)
        #else
        return viewport
        #endif
    }

    private func updatePageLinkRendering() {
        pdfView.linkRegionTitle = { annotation, document in
            switch ReaderPDFPageContent.LinkTarget(annotation, in: document) {
            case .web(let url): String(appLocalized: "to \(url.absoluteString)")
            case .page(let number): String(appLocalized: "to Page \(number)")
            case .unknown: String(appLocalized: "No Destination")
            }
        }
        pdfView.linkRegionDisplay = !showsPageLinkHighlights ? .hidden : (pageLinkToolActive ? .destinations : .regions)
        #if os(macOS)
        updatePageLinkSelectionRendering()
        updateDraftLinkRendering()
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var bodyTextHoverOutline: some View {
        if offersBodyTextSelection, let target = bodyTextHoverTarget ?? pageImageHoverTarget {
            let blue = bodyTextHoverTarget == nil
            ReaderPDFSelectionOutline(pdfView: pdfView) {
                guard target.page.document === pdfView.document else { return .init(boxes: []) }
                return .init(boxes: [], solidBoxes: [annotationFrame(target.bounds, on: target.page)], blueOutline: blue)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
    #endif

    @ViewBuilder
    private var annotationEditingOverlay: some View {
        if tools != .edit {
            if isTabActive, let placementPanel, replacingPlacement == nil,
               placementPanel != .signature || selectedSignature != nil {
                placementTapOverlay(placementPanel)
            } else {
                noteAndDrawingOverlay
            }
        }
    }

    private func placementTapOverlay(_ panel: PlacementPanel) -> some View {
        Color.clear.contentShape(.rect)
            .onTapGesture { point in placeAnnotation(at: point, in: panel) }
            .accessibilityLabel(panel.placementLabel)
    }

    @ViewBuilder
    private var noteAndDrawingOverlay: some View {
        #if os(macOS)
        if isTabActive, textBoxDraft != nil, let frame = selectedAnnotationFrame {
            inlineTextEditor(frame: frame)
        } else if isTabActive, showsTextProperties, let styledMarkID, let frame = selectedAnnotationFrame,
                  let mark = marks.first(where: { $0.id == styledMarkID && $0.callout == nil && ($0.kind == .textBox || $0.isInlineNote) }) {
            selectedInlineText(mark, frame: frame)
        } else if erasingInk, isTabActive {
            inkEraserOverlay
        } else if isTabActive && (placingNote || stickyNoteDraft != nil) {
            ZStack {
                if placingNote, stickyNoteDraft == nil {
                    Color.clear.contentShape(.rect)
                        .onTapGesture { point in placeStickyNote(at: point) }
                        .accessibilityLabel("Place Note")
                }
                if let stickyNoteDraft, let stickyNoteAnchor {
                    let anchor = selectedAnnotationFrame.map { CGPoint(x: $0.midX, y: $0.maxY) } ?? stickyNoteAnchor
                    stickyNoteEditor(stickyNoteDraft, anchor: anchor)
                }
            }
        } else {
            drawingOverlay
        }
        #else
        if isTabActive, textBoxDraft != nil {
            ReaderPDFScrollOverlay {
                Group {
                    if let draft = textBoxDraft, let frame = scrollGeometry.inlineTextFrame {
                        ipadInlineTextEditor(frame: frame, style: inlineAnnotationStyle(draft))
                    }
                }
            }
        } else if erasingInk, isTabActive {
            inkEraserOverlay
        } else if isTabActive, let selectedIPadAnnotationID,
                  let mark = marks.first(where: { $0.id == selectedIPadAnnotationID }),
                  let page = annotationPage(for: mark) {
            ReaderPDFScrollOverlay { ipadAnnotationSelection(mark, on: page) }
        } else if placingNote, isTabActive {
            Color.clear.contentShape(.rect)
                .onTapGesture { point in
                    guard let note = positionedNote(at: point) else { return }
                    if let page = document?.page(at: note.pageIndex),
                       let existing = marks.last(where: { mark in
                           guard mark.isStickyNote, let annotation = renderedMarks[mark.id],
                                 annotation.page === page, annotation.shouldDisplay || pdfView.artwork.preview(for: annotation) != nil else { return false }
                           return annotation.bounds.contains(pdfView.convert(viewPoint(point), to: page))
                       }) {
                        noteToEdit = existing
                        noteText = existing.contents
                        noteStyle = existing.effectiveNoteStyle
                    } else {
                        positionedNote = note
                        noteToEdit = nil
                        noteText = ""
                    }
                    showingNote = true
                }
                .accessibilityLabel("Place Note")
        } else {
            drawingOverlay
        }
        #endif
    }

    @ViewBuilder
    private var drawingOverlay: some View {
        if choosingOCRRegion {
            ocrRegionPicker
        } else if let drawTool, drawTool.placesVertices {
            vertexPlacementOverlay(drawTool)
        } else if let drawTool {
            let color: Color = switch drawColor {
            case .black: .black
            case .blue: .blue
            case .red: .red
            case .green: .green
            }
            ReaderPDFDrawingView(tool: drawTool, color: color,
                                 samples: drawingSamples,
                                 shapeStyle: activeShapeStyle(for: drawTool),
                                 penStyle: drawTool == .freehand ? activePenStyle : nil,
                                 update: appendDrawingPoint,
                                 finish: { point in appendDrawingPoint(point); submitDrawing() }, cancel: endDrawing)
        }
    }

    private func vertexPlacementOverlay(_ tool: ReaderPDFDrawingTool) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(.rect)
                .onTapGesture { point in
                    guard drawingSamples.count < ReaderPDFMark.maximumPathPoints,
                          let page = pdfView.page(for: viewPoint(point), nearest: false), let document,
                          pageIDs.indices.contains(document.index(for: page)),
                          drawingPage == nil || drawingPage == pageIDs[document.index(for: page)] else { return }
                    appendDrawingPoint(point)
                }
                .accessibilityLabel("Place Vertex")
            Canvas { context, size in
                let geometry = ReaderPDFVertexShape(points: drawingSamples, closed: tool.closesVertices && drawingSamples.count > 2)
                let artwork: ReaderPDFToolArtwork
                if geometry.isValid, let style = activeShapeStyle(for: tool) {
                    artwork = ReaderPDFShapeDrawing.artwork(tool.kind, style: style, bounds: .zero, vertex: geometry)
                } else {
                    artwork = .polyline(drawingSamples, closed: geometry.closed, color: context.pdfToolColor(.accentColor), width: 2)
                }
                context.drawPDFTool(artwork, size: size)
                for point in drawingSamples {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)), with: .color(.accentColor))
                }
            }.allowsHitTesting(false)
            HStack {
                Button("Finish Shape", action: submitVertexShape)
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(drawingSamples.count < (tool.closesVertices ? 3 : 2))
                Button("Cancel", action: endDrawing)
            }.buttonStyle(.bordered).padding(12).background(.regularMaterial, in: .rect(cornerRadius: 7))
                .padding(12)
        }
    }

    private func submitVertexShape() {
        guard canAnnotate, let tool = drawTool, tool.placesVertices, let drawingPage,
              let index = pageOrder.indices[drawingPage], let page = document?.page(at: index) else { return }
        let points = drawingSamples.map { pdfView.convert(viewPoint($0), to: page) }
        let geometry = ReaderPDFVertexShape(points: points, closed: tool.closesVertices,
                                           isFreeformCloud: tool.isCloud ? true : nil)
        guard geometry.isValid else { return }
        var style = activeShapeStyle(for: tool) ?? ReaderPDFShapeStyle()
        if tool == .polyline {
            if style.line == .scalloped { style.line = .solid }
            style.cloud = nil
            style.pattern = .none
            style.fill = nil
        }
        let mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: drawingPage,
                                 bounds: ReaderPDFAnnotations.vertexBounds(points, width: style.width),
                                 kind: .rectangle, contents: "", vertexShape: geometry, shapeStyle: style)
        guard mark.hasValidGeometry else { return }
        endDrawing()
        persist([mark])
    }

    private var activePenStyle: ReaderPDFPenStyle? {
        #if os(macOS)
        return penStyle
        #else
        return ipadResolvedPenStyle
        #endif
    }

    private func activeShapeStyle(for tool: ReaderPDFDrawingTool) -> ReaderPDFShapeStyle? {
        #if os(macOS)
        return tool.kind.isShape ? shapeStyle : nil
        #else
        if isIPadAnnotationMenuEnabled, tool.kind.isShape { return shapeStyle }
        return tool.isCloud ? ReaderPDFShapeStyle(line: .scalloped, cloud: .init()) : nil
        #endif
    }

    #if os(macOS)
    private func pageContentButton(_ title: LocalizedStringKey, icon: String, vertical: Bool, selected: Bool,
                                   action: @escaping () -> Void) -> some View {
        ReaderPDFAnnotationToolButton(title: title, selected: selected, action: action) { _ in
            if !vertical {
                Label(title, systemImage: icon)
                    .labelStyle(.titleAndIcon)
                    .padding(.horizontal, 9)
            } else {
                Image(systemName: icon)
            }
        }
        .disabled(!canEditBodyText)
    }

    private func closePageContentTool() {
        clearSelectedPageLink()
        pickingPageLinkDestination = false
        pageContentTool = nil
        pageContentRegions = []
        pageContentDrag = nil
        if importingPageImage {
            showingFileImporter = false
            fileImportRequest = nil
        }
        clearPageImageDrag()
        pageImageCache = [:]
        croppingPageImage = false
        setPageImageSelection(nil)
        searchingRedaction = false
        selectingRedactionText = false
        redactionMatches = []
        redactionMatchIndex = 0
        markedRedactionMatches = []
        redactionQuery = ""
        pageLinkURL = ""
        pageLinkNumber = ""
    }

    private func selectPageContentTool(_ tool: PageContentTool) {
        let wasSelected = pageContentTool == tool
        let selection = pdfView.currentSelection
        let redactionSelection = tool == .redact ? redactionSelectionRegions() : []
        closePageContentTool()
        finishBodyText(save: editsBodyText)
        editsBodyText = false
        clearBodyTextHover()
        guard !wasSelected, canEditBodyText else { return }
        closeAnnotationProperties()
        endDrawing()
        pansPDF = false
        choosingOCRRegion = false
        regionStart = nil
        regionEnd = nil
        controls?.show()
        tools = .edit
        pageContentTool = tool
        pane?.activate()
        pdfView.window?.makeFirstResponder(pdfView)
        pageLinkIsWeb = false
        if tool != .link { pageLinkNumber = String(pageIndex + 1) }
        if tool == .redact { pageContentRegions = redactionSelection }
        else if tool == .link, let selection { pageContentRegions = contentRegions(for: selection) }
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
    }

    private func contentRegions(for selection: PDFSelection) -> [ReaderPDFPageContent.Region] {
        guard let document else { return [] }
        return selection.selectionsByLine().flatMap { line in
            line.pages.compactMap { page in
                let index = document.index(for: page)
                let bounds = line.bounds(for: page).intersection(page.bounds(for: .cropBox))
                guard pageIDs.indices.contains(index), !bounds.isEmpty else { return nil }
                return .init(pageID: pageIDs[index], bounds: bounds)
            }
        }
    }

    private var pageContentSelectionOverlay: some View {
        let regions = pageContentTool == .redact ? redactionRegions : pageContentRegions
        let preview = regions.enumerated().compactMap { offset, region -> (Int, CGRect)? in
            guard let index = pageOrder.indices[region.pageID], let page = document?.page(at: index),
                  pdfView.visiblePages.contains(where: { $0 === page }) else { return nil }
            let frame = annotationFrame(region.bounds, on: page)
            return frame.isEmpty ? nil : (offset, frame)
        }
        return Color.clear
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 4)
                .onChanged { drag in
                    pageContentDrag = rectangle(from: drag.startLocation, to: drag.location)
                }
                .onEnded { drag in
                    pageContentDrag = nil
                    selectPageContentRegion(from: drag.startLocation, to: drag.location)
                })
            .overlay {
                Canvas { context, _ in
                    let color: Color = pageContentTool == .redact ? .red : .accentColor
                    if pageContentTool != .link {
                        for (_, rect) in preview {
                            context.fill(Path(rect), with: .color(color.opacity(0.16)))
                            context.stroke(Path(rect), with: .color(color), lineWidth: 1)
                        }
                    }
                    if let pageContentDrag {
                        context.stroke(Path(pageContentDrag), with: .color(color),
                                       style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay {
                if pageContentTool == .link {
                    ZStack {
                        ForEach(preview, id: \.0) { offset, frame in
                            linkRegionOverlay(in: frame, draftIndex: offset) { updatedFrame in
                                moveDraftPageLink(at: offset, to: updatedFrame)
                            }
                            .zIndex(pageLinkDrag?.draftIndex == offset ? 1 : 0)
                        }
                    }
                }
            }
            .onTapGesture { point in
                guard pageContentTool == .link else { return }
                if !pageContentRegions.isEmpty { pageLinkDestinationFocused = false; return }
                selectPageLink(at: viewPoint(point))
            }
            .onExitCommand(perform: exitPDFToolMode)
            .accessibilityLabel("Select a PDF page region")
            .allowsHitTesting(pageContentTool != .redact || !selectingRedactionText)
    }

    private func moveDraftPageLink(at index: Int, to frame: CGRect) {
        guard pageContentTool == .link, canEditBodyText, pageContentRegions.indices.contains(index) else { return }
        let region = pageContentRegions[index]
        guard let pageIndex = pageOrder.indices[region.pageID], let page = document?.page(at: pageIndex),
              let bounds = linkBounds(for: frame, on: page) else { return }
        pageContentRegions[index] = .init(pageID: region.pageID, bounds: bounds)
    }

    private var draftLinkTitle: String {
        if pageLinkIsWeb {
            let address = pageLinkURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return address.isEmpty ? "https://" : String(appLocalized: "to \(address)")
        }
        if case .page? = linkDestination, let number = Int(pageLinkNumber) { return String(appLocalized: "to Page \(number)") }
        return String(appLocalized: "No Destination")
    }

    private func updateDraftLinkRendering() {
        guard showsPageLinkHighlights, pageLinkToolActive, let document else {
            pdfView.showDraftLinkRegions([])
            return
        }
        let title = draftLinkTitle
        let drafts = pageContentRegions.enumerated().compactMap { index, region -> PDFView.LinkRegionDraft? in
            guard let pageIndex = pageOrder.indices[region.pageID], let page = document.page(at: pageIndex)
            else { return nil }
            let bounds = pageLinkDrag.flatMap {
                $0.draftIndex == index ? linkBounds(for: $0.geometry.frame, on: page) : nil
            } ?? region.bounds
            return .init(page: page, bounds: bounds, title: title, resizeHandles: true)
        }
        pdfView.showDraftLinkRegions(drafts)
    }

    private var pageImageSelectionOverlay: some View {
        let moving = pageImageDrag != nil || pageImageDragPreview != nil
        let frame = moving ? pageContentDrag ?? pageImageFrame : pageImageFrame
        return Color.clear
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    if let drag = pageImageDrag {
                        updatePageImageCursor(for: drag)
                    } else if let frame, let handle = pageImageHandle(at: point, in: frame) {
                        updatePageImageCursor(for: handle)
                    } else if frame?.insetBy(dx: -4, dy: -4).contains(point) == true {
                        NSCursor.openHand.set()
                    } else {
                        ReaderPDFToolCursor.image.cursor.set()
                    }
                case .ended:
                    NSCursor.arrow.set()
                }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged(updatePageImageDrag).onEnded(endPageImageDrag))
            .overlay { pageImageDragOverlay }
            .overlay { pageImageOutline(frame) }
            .onExitCommand(perform: exitPDFToolMode)
            .accessibilityLabel("Select, move or resize a PDF image")
    }

    @ViewBuilder
    private var pageImageDragOverlay: some View {
        GeometryReader { _ in
            if let drag = pageImageDragPreview, let preview = pageImagePreview, let frame = pageContentDrag {
                ZStack(alignment: .topLeading) {
                    Image(decorative: drag.background, scale: 1)
                        .resizable()
                        .frame(width: drag.region.width, height: drag.region.height)
                        .position(x: drag.region.midX, y: drag.region.midY)
                    Image(decorative: preview.image, scale: 1)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
                .clipped()
                .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
    }

    private func pageImageOutline(_ frame: CGRect?) -> some View {
        Canvas { context, size in
            let accent = context.pdfToolColor(.accentColor)
            if let frame {
                let artwork = ReaderPDFToolArtwork.selectionOutline(boxes: [Self.drawingOutlineFrame(frame)], solid: [],
                    handles: Self.edgeHandles(in: frame).map { ($0.1, false) }, handleSize: 9,
                    markup: false, accent: accent, blue: context.pdfToolColor(.blue))
                context.drawPDFTool(artwork, size: size)
            } else if let pageContentDrag {
                var artwork = ReaderPDFToolArtwork()
                artwork.stroke(ReaderPDFToolArtwork.boxPath(pageContentDrag), accent, width: 1.5,
                               dash: [4, 3], join: .miter, cap: .butt)
                context.drawPDFTool(artwork, size: size)
            }
        }
        .allowsHitTesting(false)
    }

    private func directPageImageOverlay(in frame: CGRect) -> some View {
        let hitFrame = Self.drawingOutlineFrame(frame).insetBy(dx: -5, dy: -5)
        return Color.clear
            .contentShape(.rect)
            .frame(width: hitFrame.width, height: hitFrame.height)
            .onContinuousHover { phase in
                if case .active(let point) = phase {
                    let position = CGPoint(x: hitFrame.minX + point.x, y: hitFrame.minY + point.y)
                    if let drag = pageImageDrag ?? pageImageHandle(at: position, in: frame) {
                        updatePageImageCursor(for: drag)
                    } else { NSCursor.openHand.set() }
                } else if pageImageDrag == nil { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("ReaderPDFEditingSurface"))
                .onChanged(updatePageImageDrag).onEnded(endPageImageDrag))
            .position(x: hitFrame.midX, y: hitFrame.midY)
            .overlay { pageImageDragOverlay }
            .overlay { pageImageOutline(pageContentDrag ?? frame) }
            .onExitCommand(perform: exitPDFToolMode)
            .accessibilityLabel("Move or resize a PDF image")
    }

    private func pageImages(on page: PDFPage, index: Int) -> [ReaderPDFPageContent.PlacedImage] {
        if let images = pageImageCache[index] { return images }
        let images = ReaderPDFPageContent.placedImages(on: page)
        pageImageCache[index] = images
        return images
    }

    private func selectedPageImage() -> (PageImageSelection, PDFPage, ReaderPDFPageContent.PlacedImage)? {
        guard let selection = pageImageSelection, let index = pageOrder.indices[selection.pageID],
              let page = document?.page(at: index),
              let image = pageImages(on: page, index: index).first(where: { $0.id == selection.imageID }) else { return nil }
        return (selection, page, image)
    }

    private func setPageImageSelection(_ selection: PageImageSelection?) {
        clearPageImageDrag()
        pageImageSelection = selection
        refreshPageImageSelection(reloadPreview: true)
    }

    private func refreshPageImageSelection(reloadPreview: Bool) {
        guard let (selection, page, image) = selectedPageImage() else {
            pageImageSelection = nil
            pageImageFrame = nil
            pageImagePreview = nil
            pageImageSourcePreview = nil
            return
        }
        refreshPageImageFrame()
        if reloadPreview {
            let pixels = try? ReaderPDFPageContent.imagePixels(for: selection.imageID, on: page, maximumSide: 420)
            pageImageSourcePreview = pixels.flatMap { try? PDFPlatformImage.make($0) }
            pageImagePreview = pixels.flatMap { source in
                guard let preview = try? image.preview(using: source, pageRotation: page.rotation),
                      let presented = try? PDFPlatformImage.make(preview) else { return nil }
                return (preview, presented)
            }
        }
    }

    private func refreshPageImageFrame() {
        guard let (_, page, image) = selectedPageImage(),
              pdfView.document === document, pdfView.visiblePages.contains(where: { $0 === page }) else {
            if pageImageFrame != nil { pageImageFrame = nil }
            return
        }
        let frame = annotationFrame(image.bounds, on: page)
        if pageImageFrame != frame { pageImageFrame = frame }
    }

    private func pageImage(at point: CGPoint) -> (PageImageSelection, PDFPage, ReaderPDFPageContent.PlacedImage)? {
        guard let document, let page = pdfView.page(for: point, nearest: false) else {
            return nil
        }
        let index = document.index(for: page)
        let pagePoint = pdfView.convert(point, to: page)
        guard pageIDs.indices.contains(index),
              let image = pageImages(on: page, index: index).last(where: { $0.contains(pagePoint) }) else { return nil }
        return (.init(pageID: pageIDs[index], imageID: image.id), page, image)
    }

    private func selectPageImage(at location: CGPoint) {
        guard let (selection, _, _) = pageImage(at: viewPoint(location)) else {
            setPageImageSelection(nil)
            return
        }
        pageContentRegions = []
        setPageImageSelection(selection)
    }

    private func selectPageImageDirectly(at location: CGPoint) -> Bool {
        guard offersDirectImageSelection, canEditBodyText else { return false }
        guard let (selection, _, _) = pageImage(at: location) else {
            if pageImageSelection != nil { setPageImageSelection(nil) }
            return false
        }
        finishBodyText(save: false)
        clearSelectedPageLink()
        clearBodyTextHover()
        closeAnnotationProperties()
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        setPageImageSelection(selection)
        pdfView.window?.makeFirstResponder(pdfView)
        return true
    }

    private func updatePageImageDrag(_ value: DragGesture.Value) {
        guard canEditBodyText else { return }
        if pageImageDrag == nil, pageContentDrag == nil {
            pane?.activate()
            pdfView.window?.makeFirstResponder(pdfView)
            let start = value.startLocation
            if let frame = pageImageFrame, let handle = pageImageHandle(at: start, in: frame) {
                pageImageDrag = handle
            } else {
                if pageImageFrame?.insetBy(dx: -4, dy: -4).contains(start) != true {
                    selectPageImage(at: start)
                }
                if let frame = pageImageFrame {
                    pageImageDrag = .init(frame: frame, horizontal: 0, vertical: 0)
                }
            }
        }
        guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
        guard let drag = pageImageDrag, let (selection, page, image) = selectedPageImage() else {
            pageContentDrag = rectangle(from: value.startLocation, to: value.location)
            return
        }
        if pageContentDrag == nil, pageImagePreview != nil {
            pageImageDragPreview = preparePageImageDrag(selection, page: page, image: image)
        }
        updatePageImageCursor(for: drag)
        let paper = annotationFrame(page.bounds(for: .cropBox), on: page)
        let dx = value.translation.width
        let dy = value.translation.height
        let frame = drag.frame
        if drag.isMoving {
            let x = max(paper.minX, min(paper.maxX - frame.width, frame.minX + dx))
            let y = max(paper.minY, min(paper.maxY - frame.height, frame.minY + dy))
            pageContentDrag = CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
        } else {
            let x0 = drag.horizontal < 0 ? max(paper.minX, min(frame.maxX - 8, frame.minX + dx)) : frame.minX
            let x1 = drag.horizontal > 0 ? min(paper.maxX, max(frame.minX + 8, frame.maxX + dx)) : frame.maxX
            let y0 = drag.vertical < 0 ? max(paper.minY, min(frame.maxY - 8, frame.minY + dy)) : frame.minY
            let y1 = drag.vertical > 0 ? min(paper.maxY, max(frame.minY + 8, frame.maxY + dy)) : frame.maxY
            pageContentDrag = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
    }

    private func preparePageImageDrag(_ selection: PageImageSelection, page: PDFPage,
                                      image: ReaderPDFPageContent.PlacedImage) -> PageImageDragPreview? {
        guard let document, let index = pageOrder.indices[selection.pageID] else { return nil }
        let original = document.documentURL.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        let source = original.flatMap { try? ReaderPDFPageContent.documentWithoutImage(selection.imageID, at: index, in: $0) }
            ?? document.dataRepresentation().flatMap {
                try? ReaderPDFPageContent.documentWithoutImage(selection.imageID, at: index, in: $0)
            }
        guard let source, let body = source.page(at: index),
              let (pixels, region) = pdfView.imageDragBackground(on: page, body: body,
                  region: image.bounds.insetBy(dx: -0.5, dy: -0.5).intersection(page.bounds(for: pdfView.displayBox))),
              let background = try? PDFPlatformImage.make(pixels)
        else { return nil }
        return .init(source: source, pageIndex: index, background: background, region: region)
    }

    private func clearPageImageDrag() {
        pageImageDrag = nil
        pageImageDragPreview = nil
        pageContentDrag = nil
    }

    private func pageImageHandle(at point: CGPoint, in frame: CGRect, handleInset: CGFloat = 0) -> PageImageDrag? {
        let nearest = Self.edgeHandles(in: frame.insetBy(dx: handleInset, dy: handleInset)).min {
            hypot($0.1.x - point.x, $0.1.y - point.y) < hypot($1.1.x - point.x, $1.1.y - point.y)
        }
        guard let (handle, center) = nearest, hypot(center.x - point.x, center.y - point.y) <= 8,
              case .edge(let horizontal, let vertical) = handle else { return nil }
        return .init(frame: frame, horizontal: horizontal, vertical: vertical)
    }

    private func pageContentCursor(_ drag: PageImageDrag, moving: NSCursor = .openHand) -> NSCursor {
        drag.isMoving ? moving : Self.resizeCursor(horizontal: drag.horizontal, vertical: drag.vertical)
    }

    private func updatePageImageCursor(for drag: PageImageDrag) {
        pageContentCursor(drag, moving: .closedHand).set()
    }

    private func endPageImageDrag(_ value: DragGesture.Value) {
        let drag = pageImageDrag
        let frame = pageContentDrag
        pageImageDrag = nil
        if drag?.isMoving == true { NSCursor.openHand.set() }
        guard canEditBodyText else { clearPageImageDrag(); return }
        guard let frame else {
            clearPageImageDrag()
            if drag == nil, pageContentTool == .image { insertPageImage(at: value.startLocation) }
            return
        }
        if let drag, let (selection, page, _) = selectedPageImage(), drag.frame != frame {
            let corners = [frame.origin, CGPoint(x: frame.maxX, y: frame.maxY)].map { pdfView.convert(viewPoint($0), to: page) }
            let bounds = rectangle(from: corners[0], to: corners[1])
            performEdit(.image(.init(region: .init(pageID: selection.pageID, bounds: bounds), data: nil,
                                     target: selection.imageID)), onFinish: clearPageImageDrag)
        } else if drag == nil {
            clearPageImageDrag()
            selectPageContentRegion(from: value.startLocation, to: value.location)
        } else {
            clearPageImageDrag()
        }
    }

    private func insertPageImage(at location: CGPoint) {
        guard let document, let page = pdfView.page(for: viewPoint(location), nearest: false) else { return }
        let point = pdfView.convert(viewPoint(location), to: page)
        let crop = page.bounds(for: .cropBox)
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index), crop.contains(point), crop.width >= 3, crop.height >= 3 else { return }
        let width = min(144, crop.width / 3)
        let height = min(108, crop.height / 3)
        let x = max(crop.minX, min(crop.maxX - width, point.x - width / 2))
        let y = max(crop.minY, min(crop.maxY - height, point.y - height / 2))
        pageContentRegions = [.init(pageID: pageIDs[index], bounds: CGRect(x: x, y: y, width: width, height: height))]
        startFileImport(.pageImage)
    }

    private func selectPageContentRegion(from start: CGPoint, to end: CGPoint) {
        guard let tool = pageContentTool, canEditBodyText,
              let target = pdfView.ocrRegion(from: viewPoint(start), to: viewPoint(end)),
              pageIDs.indices.contains(target.pageIndex), target.bounds.width >= 1, target.bounds.height >= 1 else { return }
        let region = ReaderPDFPageContent.Region(pageID: pageIDs[target.pageIndex], bounds: target.bounds)
        if tool == .redact {
            guard pageContentRegions.count < 10_000 else { return }
            pageContentRegions.append(region)
        } else {
            if tool == .link, selectedPageLink != nil {
                clearSelectedPageLink()
                pageLinkURL = ""
                pageLinkNumber = ""
            }
            pageContentRegions = [region]
            if tool == .link, !pageLinkDestinationFocused { commitPageLinkDestination() }
            if tool == .image { startFileImport(.pageImage) }
        }
    }

    @ViewBuilder
    private var pageImageProperties: some View {
        if let preview = pageImagePreview {
            Image(decorative: preview.image, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 140)
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Selected image preview")
            HStack(spacing: 12) {
                Button("Rotate Left", systemImage: "rotate.left") { rotatePageImage(1) }
                Button("Rotate Right", systemImage: "rotate.right") { rotatePageImage(-1) }
            }
            Button("Replace…", systemImage: "photo.on.rectangle", action: replaceSelectedPageImage)
                .disabled(!canDeletePageImage)
            Button("Export…", systemImage: "square.and.arrow.up", action: exportPageImage)
            Button("Crop…", systemImage: "crop") {
                croppingPageImage = true
            }
            .sheet(isPresented: $croppingPageImage) {
                if let source = pageImageSourcePreview {
                    ReaderPDFImageCropSheet(preview: source, onCrop: cropPageImage)
                }
            }
        } else {
            Text("Click an image to select it. Click or drag in an empty area to insert an image.")
                .foregroundStyle(.secondary)
            if !pageContentRegions.isEmpty {
                Button("Choose Image…", systemImage: "photo") { startFileImport(.pageImage) }
            }
        }
        if pageImageSelection != nil {
            Button("Delete Image", systemImage: "trash", role: .destructive, action: deleteSelectedPageImage)
                .disabled(!canDeletePageImage)
        }
    }

    private var canDeletePageImage: Bool {
        canPastePageImage && hasPageImageTool && pageImageSelection != nil
    }

    private var canPastePageImage: Bool {
        canPastePDFObject && (tools == .edit ? canEditBodyText : canPastePDFAnnotation)
    }

    private var canPastePDFAnnotation: Bool {
        canAnnotate && !revisionIsBusy && !writingMarks
    }

    private var canPastePDFObject: Bool {
        isTabActive && !showingPages && !pansPDF && !croppingPageImage && !croppingStamp && !importingPageImage
            && (pane?.isReading ?? true) && pageImageDrag == nil && !redacting
    }

    private var canPastePageText: Bool {
        canPastePDFAnnotation && bodyTextDraft == nil && textBoxDraft == nil && stickyNoteDraft == nil
    }

    private static let pdfPasteImageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)
    ]

    private func pagePasteAction(at point: CGPoint) -> (() -> Void)? {
        guard canPastePDFObject, let page = pdfView.page(for: point, nearest: false),
              page.document === document, pdfView.pasteBounds(on: page) != nil else { return nil }
        let clipboard = NSPasteboard.general
        let hasImage = canPastePageImage && clipboard.availableType(from: Self.pdfPasteImageTypes) != nil
        let hasText = canPastePageText && clipboard.availableType(from: [.string]) != nil
        guard hasImage || hasText else { return nil }
        return { _ = pastePDFObject(on: page) }
    }

    private func deleteSelectedPageImage() {
        guard canDeletePageImage, let (selection, _, image) = selectedPageImage() else { return }
        let region = ReaderPDFPageContent.Region(pageID: selection.pageID, bounds: image.bounds)
        performEdit(.image(.init(region: region, data: nil, target: selection.imageID, removesTarget: true)))
    }

    private func replaceSelectedPageImage() {
        guard canDeletePageImage else { return }
        startFileImport(.pageImage)
    }

    private func imageContextMenu(at point: CGPoint) -> ReaderPDFObjectMenu? {
        guard isTabActive, !showingPages, !pansPDF, !croppingPageImage, !importingPageImage,
              hasPageImageTool, pageImageDrag == nil, !revisionIsBusy,
              let (selection, page, image) = selectedPageImage(), pdfView.page(for: point, nearest: false) === page,
              image.contains(pdfView.convert(point, to: page)) else { return nil }
        let editable = canEditBodyText
        let fingerprint = documentFingerprint
        return ReaderPDFObjectMenu(groups: [[
            .init(.cut, enabled: canExtractText && editable),
            .init(.copy, enabled: canExtractText),
            .init(.replace, enabled: editable),
            .init(.delete, enabled: editable)
        ]]) { action in
            guard hasPageImageTool, documentFingerprint == fingerprint, pageImageSelection == selection else { return }
            switch action {
            case .cut:
                if canDeletePageImage && copySelectedPageImage() { deleteSelectedPageImage() }
            case .copy:
                _ = copySelectedPageImage()
            case .replace:
                replaceSelectedPageImage()
            case .delete:
                deleteSelectedPageImage()
            default:
                break
            }
        }
    }

    private func annotationContextMenu(at point: CGPoint) -> ReaderPDFObjectMenu? {
        guard tools != .edit, !pansPDF, !croppingStamp, pageContentTool == nil, textBoxDraft == nil,
              let mark = annotation(at: point), let page = annotationPage(for: mark) else { return nil }
        let editable = canChangeAnnotationStatus
        let canRotate = mark.callout == nil && (mark.kind == .stamp || mark.kind == .signature || mark.kind == .textBox || mark.isInlineNote)
        var editing: [ReaderPDFObjectMenu.Item] = [.init(.delete, enabled: editable)]
        if !mark.isHandwrittenSignature { editing.insert(.init(.copy, enabled: canExtractText), at: 0) }
        let status: [ReaderPDFObjectMenu.Item] = [
            .init(annotationIsCompleted(mark) ? .markIncomplete : .markCompleted, enabled: editable)
        ]
        let stacking: [ReaderPDFObjectMenu.Item] = [
            .init(.front, enabled: editable),
            .init(.back, enabled: editable)
        ]
        let transforms: [ReaderPDFObjectMenu.Item] = ReaderPDFAnnotations.flippingArrow(mark) == nil
            ? [] : [.init(.flipArrow, enabled: editable)]
        let fingerprint = documentFingerprint
        let colors: ((ReaderPDFAnnotations.MarkupColor) -> Void)? = editable && mark.kind.isTextMarkup
            ? { changeMarkupColor($0, id: mark.id, fingerprint: fingerprint) } : nil
        return ReaderPDFObjectMenu(groups: [editing, status, stacking], transforms: transforms,
                                   rotate: canRotate ? editable : nil, colors: colors) { action in
            guard documentFingerprint == fingerprint, let current = marks.first(where: { $0.id == mark.id }) else { return }
            if action == .copy {
                _ = copyPDFAnnotation(current, on: page)
                return
            }
            guard canAnnotate, !writingMarks, !revisionIsBusy else { return }
            switch action {
            case .markCompleted, .markIncomplete: toggleAnnotationStatus(current)
            case .delete: removeAnnotation(current)
            case .front, .back: reorderPDFAnnotation(current, toFront: action == .front)
            case .rotateLeft, .rotateRight, .rotateHalf:
                let degrees = action == .rotateLeft ? 90 : action == .rotateRight ? -90 : 180
                if let updated = ReaderPDFAnnotations.rotatingAnnotation(current, by: degrees, on: page) {
                    persist([updated], replacing: current)
                }
            case .flipArrow:
                if let updated = ReaderPDFAnnotations.flippingArrow(current) { persist([updated], replacing: current) }
            default: break
            }
        }
    }

    private func reorderPDFAnnotation(_ mark: ReaderPDFMark, toFront: Bool) {
        writingMarks = true
        Task {
            defer { writingMarks = false; flushAnnotationStyles() }
            do {
                try await library.reorderPDFMark(mark, toFront: toFront, in: book.generation)
                await loadMarks()
                announceMarks()
            } catch {
                await loadMarks()
                operationError = error.localizedDescription
            }
        }
    }

    private func copyPDFAnnotation(_ mark: ReaderPDFMark, on page: PDFPage) -> Bool {
        guard canExtractText, !mark.isHandwrittenSignature else { return false }
        if mark.kind.isTextMarkup {
            guard let text = ReaderPDFAnnotations.markedText(for: mark, on: page) else { return false }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        guard let pixels = ReaderPDFAnnotations.annotationPreviewPixels(for: previewingAnnotationStyle(mark), on: page,
                                                        authored: authoredStamps[mark.id]) else { return false }
        let bounds = renderedMarks[mark.id]?.bounds ?? mark.bounds
        let size = page.rotation.isMultiple(of: 180) ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
        do {
            try ReaderPDFPageContent.writeImage(pixels, size: size, to: .general)
            return true
        } catch {
            operationError = error.localizedDescription
            return false
        }
    }

    private func copySelectedPageImage() -> Bool {
        guard canExtractText, let (selection, page, image) = selectedPageImage() else { return false }
        do {
            let pixels = try ReaderPDFPageContent.imagePixels(for: selection.imageID, on: page, maximumSide: 8192)
            let size = page.rotation.isMultiple(of: 180) ? image.bounds.size
                : CGSize(width: image.bounds.height, height: image.bounds.width)
            try ReaderPDFPageContent.writeImage(image.preview(using: pixels, pageRotation: page.rotation),
                                                size: size, to: .general)
            return true
        } catch {
            operationError = error.localizedDescription
            return false
        }
    }

    private func performPDFObjectKey(_ key: ReaderPDFObjectKey) -> Bool {
        if key == .paste { return pastePDFObject() }
        if key == .undo || key == .redo {
            guard isTabActive, !showingPages else { return false }
            return selectHistory(undo: key == .undo)
        }
        if hasPageImageTool, pageImageSelection != nil {
            switch key {
            case .copy:
                return copySelectedPageImage()
            case .cut:
                guard canDeletePageImage, copySelectedPageImage() else { return false }
                deleteSelectedPageImage()
            case .delete:
                guard canDeletePageImage else { return false }
                deleteSelectedPageImage()
            case .paste, .undo, .redo:
                return false
            }
            return true
        }
        guard isTabActive, !showingPages, !pansPDF, !croppingStamp,
              let styledMarkID, let mark = marks.first(where: { $0.id == styledMarkID }),
              let page = annotationPage(for: mark), pdfView.visiblePages.contains(where: { $0 === page })
        else { return false }
        if mark.isHandwrittenSignature && (key == .copy || key == .cut) { return true }
        if key != .copy && (!canAnnotate || writingMarks || revisionIsBusy) { return false }
        if key != .delete, !copyPDFAnnotation(mark, on: page) { return false }
        if key == .cut || key == .delete { removeAnnotation(mark) }
        return true
    }

    private func pastePDFObject(on targetPage: PDFPage? = nil) -> Bool {
        guard canPastePDFObject, let document, pdfView.document === document,
              let page = targetPage ?? pdfView.readingFocusPage, page.document === document else { return false }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index),
              let visible = pdfView.pasteBounds(on: page) else { return false }
        let pasteboard = NSPasteboard.general
        let formats = Self.pdfPasteImageTypes
        if canPastePageImage,
           let item = pasteboard.pasteboardItems?.first(where: { item in formats.contains(where: item.types.contains) }),
           let data = formats.lazy.compactMap({ item.data(forType: $0) }).first {
            pastePageImage(data, from: item, page: page, index: index, visible: visible)
        } else if canPastePageText, let text = pasteboard.string(forType: .string) {
            return pasteTextAnnotation(text, index: index, visible: visible)
        } else {
            return false
        }
        return true
    }

    private func pastePageImage(_ data: Data, from item: NSPasteboardItem, page: PDFPage, index: Int, visible: CGRect) {
        let size = item.data(forType: ReaderPDFPageContent.pasteboardImageSizeType)
            .flatMap { try? JSONDecoder().decode(CGSize.self, from: $0) }
        do {
            let image = try ReaderPDFPageContent.pasteImage(data, on: pageIDs[index], in: visible,
                                                            pageRotation: page.rotation, copiedSize: size)
            if tools == .edit {
                if pageContentTool != .image { selectPageContentTool(.image) }
                performEdit(.image(image))
            } else {
                let stamp = try ReaderPDFPageContent.imageStamp(from: image, bookID: book.id, pageIndex: index,
                                                                pageRotation: page.rotation)
                closeAnnotationProperties()
                endDrawing()
                commitMarkEdits([.init(before: nil, after: stamp)], onSaved: {
                    if isTabActive, let inserted = marks.first(where: { $0.id == stamp.id }) {
                        editAnnotationProperties(inserted)
                    }
                })
            }
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func pasteTextAnnotation(_ text: String, index: Int, visible: CGRect) -> Bool {
        do {
            guard let mark = try ReaderPDFAnnotations.pastedText(text, bookID: book.id, pageIndex: index,
                    pageID: pageIDs[index], in: visible, style: textStyle) else { return false }
            editsBodyText = false
            closePageContentTool()
            closeAnnotationProperties()
            endDrawing()
            commitMarkEdits([.init(before: nil, after: mark)], onSaved: {
                if isTabActive, let inserted = marks.first(where: { $0.id == mark.id }) {
                    editAnnotationProperties(inserted)
                }
            })
        } catch {
            operationError = error.localizedDescription
        }
        return true
    }

    private func rotatePageImage(_ quarterTurns: Int) {
        guard canEditBodyText, let (selection, page, image) = selectedPageImage() else { return }
        let box = page.bounds(for: .cropBox)
        let old = image.bounds
        let scale = min(1, box.width / old.height, box.height / old.width)
        let width = old.height * scale
        let height = old.width * scale
        let x = max(box.minX, min(box.maxX - width, old.midX - width / 2))
        let y = max(box.minY, min(box.maxY - height, old.midY - height / 2))
        let region = ReaderPDFPageContent.Region(pageID: selection.pageID, bounds: .init(x: x, y: y, width: width, height: height))
        performEdit(.image(.init(region: region, data: nil, target: selection.imageID, quarterTurns: quarterTurns)))
    }

    private func exportPageImage() {
        guard let (selection, page, _) = selectedPageImage(), let window = pdfView.window else { return }
        do {
            let pixels = try ReaderPDFPageContent.imagePixels(for: selection.imageID, on: page, maximumSide: 8192)
            let bytes = try pixels.pngData()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "Image.png"
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                do { try bytes.write(to: url, options: .atomic) }
                catch { operationError = error.localizedDescription }
            }
        } catch { operationError = error.localizedDescription }
    }

    private func cropPageImage(_ crop: CGRect) {
        guard canEditBodyText, let (selection, page, image) = selectedPageImage() else { return }
        do {
            let source = try ReaderPDFPageContent.imagePixels(for: selection.imageID, on: page)
            let width = CGFloat(source.width)
            let height = CGFloat(source.height)
            let rect = CGRect(x: crop.minX * width, y: crop.minY * height,
                              width: crop.width * width, height: crop.height * height).integral
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !rect.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            let pixels = try source.cropped(x: Int(rect.minX), y: Int(rect.minY),
                                             width: Int(rect.width), height: Int(rect.height))
            let unit = CGRect(x: rect.minX / width, y: 1 - rect.maxY / height,
                              width: rect.width / width, height: rect.height / height)
            let region = ReaderPDFPageContent.Region(pageID: selection.pageID, bounds: unit.applying(image.transform))
            let data = try pixels.pngData()
            performEdit(.image(.init(region: region, data: data, target: selection.imageID,
                                     name: ReaderPDFPageContent.ImageID.makeName())))
        } catch { operationError = error.localizedDescription }
    }

    private func pageContentProperties(_ tool: PageContentTool) -> some View {
        propertyScroll {
            placementHeader(tool.title, dismiss: closePageContentTool)
            switch tool {
            case .image:
                pageImageProperties
            case .link:
                pageLinkProperties
            case .redact:
                redactionProperties
            }
        }
        .accessibilityIdentifier("ReaderPDFPageContentProperties")
    }

    private var linkDestination: ReaderPDFPageContent.Link.Destination? {
        if pageLinkIsWeb {
            let text = pageLinkURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: text), ExternalLink.isWebURL(url) else { return nil }
            return .web(url)
        }
        guard let number = Int(pageLinkNumber), number > 0, number <= pageIDs.count else { return nil }
        return .page(pageIDs[number - 1])
    }

    private var pageLinkProperties: some View {
        Group {
            if pageContentRegions.isEmpty && selectedPageLink == nil {
                Text("Drag over an area or select text before opening Link.")
                    .foregroundStyle(.secondary)
            }
            Picker("Destination", selection: $pageLinkIsWeb) {
                Text("Link to Page").tag(false)
                Text("Link to Web").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: pageLinkIsWeb) {
                if !pageLinkDestinationFocused { saveSelectedPageLinkDestination() }
            }
            if pageLinkIsWeb {
                TextField("Web Address", text: $pageLinkURL, prompt: Text("https://"))
                    .focused($pageLinkDestinationFocused)
                    .onSubmit { pageLinkDestinationFocused = false }
                if selectedPageLink != nil || !pageContentRegions.isEmpty {
                    Button("Go to URL", systemImage: "arrow.up.right.square") {
                        guard case .web(let url)? = linkDestination else { return }
                        pageLinkDestinationFocused = false
                        commitPageLinkDestination()
                        openURL(url)
                    }
                    .disabled(linkDestination == nil)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Landing Page").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("Landing Page", text: $pageLinkNumber)
                            .labelsHidden()
                            .focused($pageLinkDestinationFocused)
                            .onSubmit { pageLinkDestinationFocused = false }
                        Button("Pick Destination Page", systemImage: "scope") {
                            pickingPageLinkDestination.toggle()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .tint(pickingPageLinkDestination ? .accentColor : .primary)
                        .disabled((selectedPageLink == nil && pageContentRegions.isEmpty) || !canEditBodyText)
                        .help("Pick Destination Page")
                    }
                }
                if let number = Int(pageLinkNumber), number > 0, let page = document?.page(at: number - 1) {
                    Image(nsImage: page.readerPreview(surface: pdfView).thumbnail(of: CGSize(width: 120, height: 160)))
                        .accessibilityHidden(true)
                    Button("Go to Page") {
                        pageLinkDestinationFocused = false
                        commitPageLinkDestination()
                        go(to: number - 1)
                    }
                }
            }
        }
    }

    private func removeSelectedPageLink() {
        guard canEditBodyText, let target = selectedPageLink else { return }
        performEdit(.link(.removing(target)), onSuccess: {
            guard selectedPageLink == target else { return }
            selectedPageLink = nil
            savedPageLinkDestination = nil
            pageLinkURL = ""
            pageLinkNumber = ""
            pageLinkDestinationFocused = false
        })
    }

    private func pickPageLinkDestination(at point: CGPoint) {
        guard let document, let page = pdfView.page(for: viewPoint(point), nearest: false) else { return }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return }
        pageLinkNumber = String(index + 1)
        pickingPageLinkDestination = false
        pageLinkDestinationFocused = false
        commitPageLinkDestination()
    }

    private func commitPageLinkDestination() {
        guard !pickingPageLinkDestination else { return }
        if selectedPageLink != nil {
            saveSelectedPageLinkDestination()
        } else if pageContentTool == .link, canEditBodyText, !pageContentRegions.isEmpty, let linkDestination {
            let regions = pageContentRegions
            performEdit(.link(.init(regions: regions, destination: linkDestination)), onSuccess: {
                guard showsPageLinkHighlights, let region = regions.last,
                      let index = pageOrder.indices[region.pageID], let page = document?.page(at: index) else { return }
                let links = page.annotations.filter { $0.type == "Link" && $0.bounds.insetBy(dx: -0.1, dy: -0.1).contains(region.bounds) }
                guard let inserted = links.last else { return }
                pageContentRegions = []
                let occurrence = links.filter { $0.bounds == inserted.bounds }.count - 1
                selectedPageLink = .init(pageID: region.pageID, bounds: inserted.bounds, occurrence: occurrence)
                savedPageLinkDestination = linkDestination
                switch linkDestination {
                case .page(let id):
                    pageLinkIsWeb = false
                    pageLinkNumber = pageOrder.indices[id].map { String($0 + 1) } ?? ""
                case .web(let url):
                    pageLinkIsWeb = true
                    pageLinkURL = url.absoluteString
                }
            })
        }
    }

    private func saveSelectedPageLinkDestination() {
        guard canEditBodyText, let target = selectedPageLink, let linkDestination,
              linkDestination != savedPageLinkDestination else { return }
        let region = ReaderPDFPageContent.Region(pageID: target.pageID, bounds: target.bounds)
        performEdit(.link(.init(regions: [region], destination: linkDestination, replacing: target)), onSuccess: {
            guard selectedPageLink == target, let index = pageOrder.indices[target.pageID],
                  let page = document?.page(at: index) else { return }
            let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == target.bounds }
            guard matches.indices.contains(target.occurrence) else { return }
            savedPageLinkDestination = linkDestination
            if !pageLinkDestinationFocused { saveSelectedPageLinkDestination() }
        })
    }

    private func clearSelectedPageLink() {
        saveSelectedPageLinkDestination()
        pageLinkDestinationFocused = false
        selectedPageLink = nil
        savedPageLinkDestination = nil
    }

    private var redactionProperties: some View {
        Group {
            Picker("Appearance", selection: $redactionStyle) {
                ForEach(ReaderPDFPageContent.Redaction.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            Picker("Selection", selection: $selectingRedactionText) {
                Text("Area").tag(false)
                Text("Text").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: selectingRedactionText) {
                pdfView.clearSelection()
                pdfView.clearOCRSelection()
            }
            Picker("Flattened Copy Resolution", selection: $redactionResolution) {
                Text("300 DPI").tag(PDFRedactedCopy.Resolution.dpi300)
                Text("600 DPI").tag(PDFRedactedCopy.Resolution.dpi600)
            }
            .pickerStyle(.segmented)
            Text("The exported copy contains flattened pages.")
                .foregroundStyle(.secondary)
            if selectingRedactionText {
                Button("Mark Selected Text") {
                    let regions = redactionSelectionRegions()
                    guard validateRedactionCount(Set(regions).union(redactionRegions).count) else { return }
                    pageContentRegions.append(contentsOf: regions.filter { !pageContentRegions.contains($0) })
                    pdfView.clearSelection()
                    pdfView.clearOCRSelection()
                }
                .disabled(!selectedText || !canEditBodyText)
            }
            Button("Find and Redact…", systemImage: "magnifyingglass") { searchingRedaction.toggle() }
            if searchingRedaction {
                TextField("Find Text", text: $redactionQuery)
                    .onSubmit(findRedactionRegions)
                    .onChange(of: redactionQuery) { redactionMatches.removeAll(); redactionMatchIndex = 0 }
                Button("Find Matches", action: findRedactionRegions)
                    .disabled(redactionQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if redactionMatches.indices.contains(redactionMatchIndex) {
                    redactionMatchControls
                }
            }
            if !redactionRegions.isEmpty {
                Text("\(redactionRegions.count) marked")
                    .foregroundStyle(.secondary)
                Button("Clear Marks") {
                    pageContentRegions = []
                    markedRedactionMatches = []
                }
                Button("Export Redacted Copy…", systemImage: "square.and.arrow.up", action: exportRedactedCopy)
                    .disabled(!canEditBodyText || !canStartPDFExport)
                Text("精确模式重排保留字形，移除批注和外链，目录改用页码。复杂裁切与透明组所在页的图形会转成位图。图片和 Form 按每次绘制单独删改，其他位置的副本仍会保留。请核对导出结果。").font(.caption)
                Button("精确删改副本…") {
                    prepareRedactedExport(redactionRegions, redactionStyle, precise: true)
                }.disabled(!canEditBodyText || !canStartPDFExport)
                Button("Export Searchable Redacted Copy…", systemImage: "text.viewfinder") {
                    prepareRedactedExport(redactionRegions, redactionStyle, searchable: true)
                }
                .disabled(!canEditBodyText || !canStartPDFExport)
            }
            if redacting { ProgressView("Preparing Redacted Copy…") }
        }
    }

    private var redactionRegions: [ReaderPDFPageContent.Region] {
        var seen = Set<ReaderPDFPageContent.Region>()
        return (pageContentRegions + markedRedactionMatches.flatMap { $0 }).filter { seen.insert($0).inserted }
    }

    private var redactionMatchControls: some View {
        let match = redactionMatches[redactionMatchIndex]
        let marked = markedRedactionMatches.contains(match)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Previous Match", systemImage: "chevron.left") { showRedactionMatch(redactionMatchIndex - 1) }
                    .labelStyle(.iconOnly)
                    .disabled(redactionMatchIndex == 0)
                Text("Match \(redactionMatchIndex + 1) of \(redactionMatches.count)")
                Button("Next Match", systemImage: "chevron.right") { showRedactionMatch(redactionMatchIndex + 1) }
                    .labelStyle(.iconOnly)
                    .disabled(redactionMatchIndex == redactionMatches.count - 1)
            }
            Button(marked ? "Unmark Match" : "Mark Match") {
                if marked { markedRedactionMatches.remove(match) }
                else if validateRedactionCount(Set(match).union(redactionRegions).count) {
                    markedRedactionMatches.insert(match)
                }
            }
            Button("Mark All Matches") {
                let proposed = Set(redactionMatches.flatMap { $0 }).union(redactionRegions)
                if validateRedactionCount(proposed.count) { markedRedactionMatches.formUnion(redactionMatches) }
            }
        }
    }

    private func redactionSelectionRegions() -> [ReaderPDFPageContent.Region] {
        if let selection = pdfView.selectedOCRText {
            return selection.fragments.flatMap { fragment -> [ReaderPDFPageContent.Region] in
                guard pageIDs.indices.contains(fragment.page) else { return [] }
                return fragment.regions.map { .init(pageID: pageIDs[fragment.page], bounds: $0) }
            }
        }
        return pdfView.currentSelection.map(contentRegions(for:)) ?? []
    }

    private func validateRedactionCount(_ count: Int) -> Bool {
        guard count <= 10_000 else {
            operationError = String(appLocalized: "Too many regions were selected for one export.")
            return false
        }
        return true
    }

    private func showRedactionMatch(_ index: Int) {
        guard redactionMatches.indices.contains(index), let match = redactionMatches[index].first,
              let pageIndex = pageOrder.indices[match.pageID], let document,
              let page = document.page(at: pageIndex) else { return }
        redactionMatchIndex = index
        jumpToConfirmedTarget(.page(page, region: match.bounds), in: document)
    }

    private func findRedactionRegions() {
        let query = redactionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document, !query.isEmpty else { return }
        let matches = document.findString(query, withOptions: .caseInsensitive).map(contentRegions(for:)).filter { !$0.isEmpty }
        guard !matches.isEmpty else {
            operationError = String(appLocalized: "No matching text was found.")
            return
        }
        redactionMatches = matches
        showRedactionMatch(0)
    }

    private var importingPageImage: Bool {
        if case .pageImage = fileImportRequest { return showingFileImporter }
        return false
    }

    private func insertPageImage(_ url: URL) throws {
        guard canEditBodyText, hasPageImageTool else { return }
        let selected = selectedPageImage()
        let replacement = selected.map { ReaderPDFPageContent.Region(pageID: $0.0.pageID, bounds: $0.2.bounds) }
        guard let region = replacement ?? pageContentRegions.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= ReaderPDFPageContent.Image.maximumBytes else {
            throw ReaderFailure.storage(String(appLocalized: "Choose an image smaller than 24 MB."))
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        performEdit(.image(.init(region: region, data: data, target: selected?.0.imageID,
                                 name: ReaderPDFPageContent.ImageID.makeName(), preserveAspectRatio: true)))
    }

    private func exportRedactedCopy() {
        prepareRedactedExport(redactionRegions, redactionStyle)
    }

    private func toggleBodyTextEditing() {
        if editsBodyText {
            finishBodyText(save: true)
            editsBodyText = false
            bodyTextHoverTarget = nil
            bodyTextParagraphs = nil
            return
        }
        guard canEditBodyText else { return }
        closePageContentTool()
        closeAnnotationProperties()
        clearBodyTextHover()
        controls?.show()
        pansPDF = false
        tools = .edit
        editsBodyText = true
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        pane?.activate()
        pdfView.window?.makeFirstResponder(pdfView)
        if let draft = bodyTextDraft, let page = bodyTextEditingPage, let point = draft.original?.point {
            beginBodyTextEdit(at: point, on: page, pageID: draft.pageID)
        }
    }

    private func bodyTextParagraph(at point: CGPoint, on page: PDFPage) -> ReaderPDFBodyText.Paragraph? {
        if bodyTextParagraphs?.page !== page {
            bodyTextParagraphs = (page, ReaderPDFBodyText.paragraphs(on: page))
        }
        return bodyTextParagraphs?.regions.first { $0.bounds.insetBy(dx: -1, dy: -1).contains(point) }
    }

    private func updateBodyTextHover(at location: CGPoint?) {
        guard selectedPageLink == nil, let location, offersBodyTextSelection, pdfView.window?.isKeyWindow == true else {
            clearBodyTextHover()
            return
        }
        let insideEditor = liveBodyTextFrame.map {
            (editsBodyText ? bodyTextOutlineFrame($0) : bodyTextMoveOutline($0)).contains(viewPoint(location))
        } == true
        if showsBodyTextEntryOutline, !insideEditor { showsBodyTextEntryOutline = false }
        let frame: HoverTarget? = if canEditBodyText, !insideEditor,
            let page = pdfView.page(for: location, nearest: false), page.rotation == 0,
            let paragraph = bodyTextParagraph(at: pdfView.convert(location, to: page), on: page),
            paragraph.ranges != bodyTextDraft?.original?.paragraphRanges || page !== bodyTextEditingPage {
            HoverTarget(page: page, bounds: paragraph.bounds)
        } else { nil }
        if bodyTextHoverTarget != frame { bodyTextHoverTarget = frame }
        let imageFrame: HoverTarget? = if frame == nil, !insideEditor, offersDirectImageSelection, canEditBodyText,
            let (selection, page, image) = pageImage(at: location), selection != pageImageSelection {
            HoverTarget(page: page, bounds: image.bounds)
        } else { nil }
        if pageImageHoverTarget != imageFrame { pageImageHoverTarget = imageFrame }
    }

    private func clearBodyTextHover() {
        if bodyTextHoverTarget != nil { bodyTextHoverTarget = nil }
        if pageImageHoverTarget != nil { pageImageHoverTarget = nil }
        if showsBodyTextEntryOutline { showsBodyTextEntryOutline = false }
    }

    private var bodyTextEditingPage: PDFPage? {
        bodyTextDraft.flatMap { bodyTextEditingPage(for: $0) }
    }

    private func bodyTextEditingPage(for draft: BodyTextDraft) -> PDFPage? {
        pageOrder.indices[draft.pageID].flatMap { document?.page(at: $0) }
    }

    private func pageLink(at location: CGPoint) -> (ReaderPDFPageContent.ExistingLink, PDFAnnotation)? {
        guard let document, let page = pdfView.page(for: location, nearest: false) else { return nil }
        let index = document.index(for: page)
        let point = pdfView.convert(location, to: page)
        guard pageIDs.indices.contains(index),
              let annotation = page.annotations.last(where: { $0.type == "Link" && $0.bounds.contains(point) }) else { return nil }
        let matching = page.annotations.filter { $0.type == "Link" && $0.bounds == annotation.bounds }
        guard let occurrence = matching.firstIndex(where: { $0 === annotation }) else { return nil }
        return (.init(pageID: pageIDs[index], bounds: annotation.bounds, occurrence: occurrence), annotation)
    }

    private func pageLinkContextMenu(at location: CGPoint) -> ReaderPDFObjectMenu? {
        guard showsPageLinkHighlights, !pansPDF, pageContentTool == nil || pageLinkToolActive,
              let document, let (target, annotation) = pageLink(at: location)
        else { return nil }
        selectPageLink(at: location)
        let clipboardText = ReaderPDFPageContent.LinkTarget(annotation, in: document).clipboardText
        let canCopy = document.allowsCopying && clipboardText != nil
        return ReaderPDFObjectMenu(groups: [[
            .init(.cut, enabled: canCopy && canEditBodyText),
            .init(.copy, enabled: canCopy),
            .init(.delete, enabled: canEditBodyText)
        ]]) { action in
            guard pdfView.document === document else { return }
            if action == .cut || action == .copy {
                guard document.allowsCopying, let clipboardText else { return }
                let clipboard = NSPasteboard.general
                clipboard.clearContents()
                guard clipboard.setString(clipboardText, forType: .string) else { return }
            }
            if (action == .cut || action == .delete), selectedPageLink == target { removeSelectedPageLink() }
        }
    }

    private func selectPageLink(at location: CGPoint) {
        guard showsPageLinkHighlights, canEditBodyText, let document else { return }
        guard let (target, annotation) = pageLink(at: location) else {
            if selectedPageLink != nil {
                clearSelectedPageLink()
                pageLinkURL = ""
                pageLinkNumber = ""
            }
            pageLinkDestinationFocused = false
            return
        }
        guard selectedPageLink != target else { pageLinkDestinationFocused = false; return }
        clearSelectedPageLink()
        finishBodyText(save: editsBodyText)
        editsBodyText = false
        clearBodyTextHover()
        closeAnnotationProperties()
        if pageImageSelection != nil { setPageImageSelection(nil) }
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        pageLinkURL = ""
        pageLinkNumber = ""
        switch ReaderPDFPageContent.LinkTarget(annotation, in: document) {
        case .web(let url):
            pageLinkIsWeb = true
            pageLinkURL = url.absoluteString
        case .page(let number):
            pageLinkIsWeb = false
            pageLinkNumber = String(number)
        case .unknown:
            pageLinkIsWeb = true
        }
        selectedPageLink = target
        savedPageLinkDestination = linkDestination
        pdfView.window?.makeFirstResponder(pdfView)
    }

    private func annotation(for target: ReaderPDFPageContent.ExistingLink) -> PDFAnnotation? {
        guard let index = pageOrder.indices[target.pageID], let page = document?.page(at: index) else { return nil }
        let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == target.bounds }
        return matches.indices.contains(target.occurrence) ? matches[target.occurrence] : nil
    }

    private func updatePageLinkSelectionRendering() {
        let annotation: PDFAnnotation?
        if showsPageLinkHighlights, !pansPDF {
            // The viewer binds the selection to the new object during a move, before Reader finishes reloading.
            if pendingPageLinkBounds != nil, let landed = pdfView.selectedLinkRegion,
               landed.page?.document === document {
                annotation = landed
            } else {
                annotation = selectedPageLink.flatMap(self.annotation(for:))
            }
        } else {
            annotation = nil
        }
        pdfView.selectLinkRegion(annotation, resizeHandles: true)
        refreshPageLinkFrame()
    }

    private var directPageLinkFrame: CGRect? {
        guard showsPageLinkHighlights, !pansPDF,
              let target = selectedPageLink, let index = pageOrder.indices[target.pageID],
              let page = document?.page(at: index), pdfView.visiblePages.contains(where: { $0 === page }) else { return nil }
        return annotationFrame(pendingPageLinkBounds ?? target.bounds, on: page)
    }

    private func refreshPageLinkFrame() {
        let frame = directPageLinkFrame
        if scrollGeometry.selectedLinkFrame != frame { scrollGeometry.selectedLinkFrame = frame }
    }

    private var selectedPageLinkDragFrame: CGRect? {
        guard showsPageLinkHighlights, !pansPDF, !pickingPageLinkDestination,
              outlineDestination == nil, selectedPageLink != nil else { return nil }
        return scrollGeometry.selectedLinkFrame
    }

    @ViewBuilder private var selectedPageLinkDragOverlay: some View {
        if let frame = selectedPageLinkDragFrame {
            linkRegionOverlay(in: frame, onChange: moveSelectedPageLink(to:))
        }
    }

    private func linkRegionOverlay(in frame: CGRect, draftIndex: Int? = nil,
                                   onChange: @escaping (CGRect) -> Void) -> some View {
        let outline = Self.drawingOutlineFrame(frame)
        let active = pageLinkDrag.flatMap { $0.draftIndex == draftIndex ? $0.geometry : nil }
        let cornerPadding: CGFloat = 5
        let handleInset: CGFloat = 3
        return Color.clear
            .contentShape(.rect)
            .frame(width: outline.width + 2 * cornerPadding, height: outline.height + 2 * cornerPadding)
            .onContinuousHover { phase in
                if case .active(let local) = phase {
                    let point = CGPoint(x: outline.minX - cornerPadding + local.x, y: outline.minY - cornerPadding + local.y)
                    if let drag = active ?? pageImageHandle(at: point, in: frame, handleInset: handleInset) {
                        updatePageImageCursor(for: drag)
                    }
                    else { NSCursor.openHand.set() }
                } else if pageLinkDrag == nil { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("ReaderPDFEditingSurface"))
                .updating($pageLinkDrag) { value, drag, _ in
                    drag = (draftIndex, pageLinkGeometry(for: frame, drag: value, handleInset: handleInset))
                }
                .onChanged { value in
                    let geometry = pageLinkGeometry(for: frame, drag: value, handleInset: handleInset)
                    updatePageImageCursor(for: geometry)
                    if draftIndex == nil, let target = selectedPageLink, let annotation = annotation(for: target),
                       let page = annotation.page, let bounds = linkBounds(for: geometry.frame, on: page) {
                        pdfView.previewLinkRegion(annotation, at: bounds)
                    }
                }
                .onEnded { value in onChange(pageLinkGeometry(for: frame, drag: value, handleInset: handleInset).frame) },
                including: canEditBodyText ? .all : .none)
            .position(x: outline.midX, y: outline.midY)
            .accessibilityLabel("Move or resize a PDF link")
    }

    private func pageLinkGeometry(for frame: CGRect, drag value: DragGesture.Value, handleInset: CGFloat) -> PageImageDrag {
        let handle = pageImageHandle(at: value.startLocation, in: frame, handleInset: handleInset)
        let dx = value.translation.width
        let dy = value.translation.height
        guard let handle else { return .init(frame: frame.offsetBy(dx: dx, dy: dy), horizontal: 0, vertical: 0) }
        let left = handle.horizontal < 0 ? min(frame.maxX - 4, frame.minX + dx) : frame.minX
        let right = handle.horizontal > 0 ? max(frame.minX + 4, frame.maxX + dx) : frame.maxX
        let top = handle.vertical < 0 ? min(frame.maxY - 4, frame.minY + dy) : frame.minY
        let bottom = handle.vertical > 0 ? max(frame.minY + 4, frame.maxY + dy) : frame.maxY
        return .init(frame: CGRect(x: left, y: top, width: right - left, height: bottom - top),
                     horizontal: handle.horizontal, vertical: handle.vertical)
    }

    private func moveSelectedPageLink(to frame: CGRect) {
        guard canEditBodyText, let target = selectedPageLink, let index = pageOrder.indices[target.pageID],
              let page = document?.page(at: index) else { return }
        guard let bounds = linkBounds(for: frame, on: page), bounds != target.bounds else { return }
        let edit = ReaderPDFPageContent.Link.moving(target, to: bounds)
        // The independent writer keeps the link in its original position, even when rectangles overlap.
        let links = page.annotations.filter { $0.type == "Link" }
        let matches = links.indices.filter { links[$0].bounds == target.bounds }
        guard matches.indices.contains(target.occurrence) else { return }
        let ordinal = matches[target.occurrence]
        pdfView.previewLinkRegion(links[ordinal], at: bounds, awaitingRevision: true)
        pendingPageLinkBounds = bounds
        performEdit(.link(edit), onSuccess: {
            guard selectedPageLink == target, let page = document?.page(at: index) else { return }
            let moved = page.annotations.filter { $0.type == "Link" }
            guard moved.indices.contains(ordinal) else { selectedPageLink = nil; return }
            let savedBounds = moved[ordinal].bounds
            let occurrence = moved.prefix(ordinal).filter { $0.bounds == savedBounds }.count
            selectedPageLink = .init(pageID: target.pageID, bounds: savedBounds, occurrence: occurrence)
            if !pageLinkDestinationFocused { saveSelectedPageLinkDestination() }
        }, onFinish: {
            pendingPageLinkBounds = nil
            pdfView.clearLinkRegionPreview()
        })
    }

    private func linkBounds(for frame: CGRect, on page: PDFPage) -> CGRect? {
        let start = pdfView.convert(viewPoint(frame.origin), to: page)
        let end = pdfView.convert(viewPoint(CGPoint(x: frame.maxX, y: frame.maxY)), to: page)
        let bounds = rectangle(from: start, to: end).intersection(page.bounds(for: .cropBox))
        return bounds.width >= 1 && bounds.height >= 1 ? bounds : nil
    }

    private func selectBodyTextForMove(at location: CGPoint) -> Bool {
        guard canEditBodyText, let document, let page = pdfView.page(for: location, nearest: false),
              page.rotation == 0 else {
            if canEditBodyText { finishBodyText(save: false) }
            return false
        }
        let point = pdfView.convert(location, to: page)
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index), bodyTextParagraph(at: point, on: page) != nil else {
            finishBodyText(save: false)
            return false
        }
        closeAnnotationProperties()
        if pageImageSelection != nil { setPageImageSelection(nil) }
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        beginBodyTextEdit(at: point, on: page, pageID: pageIDs[index])
        showsBodyTextEntryOutline = false
        pdfView.window?.makeFirstResponder(pdfView)
        return true
    }

    private func bodyTextMoveOutline(_ frame: CGRect) -> CGRect {
        let draft = savingBodyTextGeometry ?? bodyTextDraft
        let content = draft.map { $0.frame.width != $0.initialFrame.width } == true ? bodyTextContentFrame(frame) : frame
        return content.insetBy(dx: -bodyTextEditorPadding, dy: -bodyTextEditorPadding)
    }

    private func keepsOriginalBodyText(_ draft: BodyTextDraft) -> Bool {
        draft.original?.string == bodyText && draft.initialStyle == bodyTextStyle
            && draft.frame == draft.initialFrame && bodyTextAlignment == .left
    }

    private var bodyTextGeometryPreview: some View {
        GeometryReader { _ in
            if isTabActive, !showingPages, let draft = savingBodyTextGeometry ?? bodyTextDraft,
               let page = bodyTextEditingPage(for: draft), revisionPreview == nil {
                let visibleEditor = savingBodyTextGeometry == nil && offersBodyTextSelection && editsBodyText
                    && !keepsOriginalBodyText(draft)
                let previewsMove = savingBodyTextGeometry != nil
                    || (offersBodyTextSelection && !editsBodyText && draft.frame != draft.initialFrame)
                if let preview = bodyTextMovePreview, preview.id == draft.id, visibleEditor || previewsMove,
                   let background = preview.background.page(at: preview.pageIndex) {
                    let box = pdfView.displayBox
                    let paper = annotationFrame(page.bounds(for: box), on: page)
                    let source = annotationFrame(preview.sourceBounds.insetBy(dx: -0.5, dy: -0.5), on: page)
                    let foreground = pdfView.screenAnnotations(on: page)
                    let raster = page.readerPreview(box: box, body: background, foreground: foreground)
                    Canvas { context, _ in
                        if let (pixels, frame) = ReaderPageTurnScene.pagePixels(raster, frame: paper, visible: source,
                                                                             scale: context.environment.displayScale),
                            let image = try? PDFPlatformImage.make(pixels) {
                            context.draw(Image(decorative: image, scale: 1), in: frame)
                        }
                    }
                    if previewsMove, let text = bodyTextMoveDocument(preview, draft: draft, on: page) {
                        bodyTextVectorPreview(text, draft: draft, on: page)
                    }
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func bodyTextMoveDocument(_ preview: BodyTextMovePreview, draft: BodyTextDraft, on page: PDFPage) -> PDFPageRef? {
        if draft.frame.width == draft.initialFrame.width && !editsBodyText { return preview.text?.page(at: 1) }
        let frame = CGRect(x: draft.initialFrame.minX, y: draft.initialFrame.minY, width: draft.frame.width,
                           height: draft.initialFrame.height)
        let edit = ReaderPDFBodyText.Edit(pageID: draft.pageID, original: draft.original, text: bodyText,
            frame: frame, style: bodyTextStyle, alignment: bodyTextAlignment)
        return ReaderPDFBodyText.movePreview(for: edit, baseline: preview.baseline, crop: page.bounds(for: .cropBox))?.page(at: 1)
    }

    private func bodyTextVectorPreview(_ vector: PDFPageRef, draft: BodyTextDraft, on page: PDFPage) -> some View {
        let paper = annotationFrame(page.bounds(for: pdfView.displayBox), on: page)
        let original = vector.getBoxRect(.cropBox)
        let target = annotationFrame(original.offsetBy(dx: draft.frame.minX - draft.initialFrame.minX,
                                                       dy: draft.frame.maxY - draft.initialFrame.maxY), on: page)
        return Canvas { context, _ in
            if let preview = try? PDFPagePreview(body: vector),
               let (pixels, frame) = ReaderPageTurnScene.pagePixels(preview, frame: target, visible: paper,
                                                                scale: context.environment.displayScale, opaque: false),
                let image = try? PDFPlatformImage.make(pixels) {
                context.draw(Image(decorative: image, scale: 1), in: frame)
            }
        }
    }

    private func prepareBodyTextMovePreview(_ draft: BodyTextDraft, on page: PDFPage) -> BodyTextMovePreview? {
        guard let document = page.document, let index = pageOrder.indices[draft.pageID] else { return nil }
        let edit = ReaderPDFBodyText.Edit(pageID: draft.pageID, original: draft.original, text: bodyText,
            frame: draft.initialFrame, style: bodyTextStyle, alignment: bodyTextAlignment)
        let data = document.documentURL.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        let source = data.flatMap { try? ReaderPDFBodyText.dragSource(for: edit, at: index, in: $0) }
            ?? document.dataRepresentation().flatMap { try? ReaderPDFBodyText.dragSource(for: edit, at: index, in: $0) }
        guard let (background, bounds, baseline) = source else { return nil }
        let text = ReaderPDFBodyText.movePreview(for: edit, baseline: baseline, crop: page.bounds(for: .cropBox))
        return .init(id: draft.id, background: background, pageIndex: index, sourceBounds: bounds, baseline: baseline, text: text)
    }

    private func bodyTextSelectionFrame(for draft: BodyTextDraft, editing: Bool) -> some View {
        let showEntry = editing && showsBodyTextEntryOutline
        return ReaderPDFSelectionOutline(pdfView: pdfView) {
            guard let page = bodyTextEditingPage(for: draft) else { return .init(boxes: []) }
            let frame = annotationFrame(draft.frame, on: page)
            let outer = editing ? bodyTextOutlineFrame(frame) : bodyTextMoveOutline(frame)
            let handles = [outer.minX, outer.maxX].map {
                ReaderPDFSelectionOutline.Handle(point: CGPoint(x: $0, y: outer.midY))
            }
            let entry = showEntry ? [bodyTextContentFrame(frame).insetBy(dx: 0.5, dy: 0.5)] : []
            return .init(boxes: [outer.insetBy(dx: 0.5, dy: 0.5)], handles: handles,
                         markup: true, handleSize: 8.5, solidBoxes: entry)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func bodyTextMoveSelection(in frame: CGRect) -> some View {
        if let draft = bodyTextDraft, let page = bodyTextEditingPage {
            let outline = bodyTextMoveOutline(frame)
            bodyTextSelectionFrame(for: draft, editing: false)
            Color.clear
            .frame(width: outline.width, height: outline.height, alignment: .topLeading)
            .contentShape(.rect)
            .onHover { inside in
                if !draggingBodyText { (inside ? NSCursor.openHand : .arrow).set() }
            }
            .onTapGesture { location in
                let viewLocation = CGPoint(x: outline.minX + location.x, y: outline.minY + location.y)
                let point = pdfView.convert(viewPoint(viewLocation), to: page)
                editsBodyText = true
                beginBodyTextEdit(at: point, on: page, pageID: draft.pageID)
            }
            .gesture(bodyTextMoveGesture(savesOnDrop: true))
            .overlay(alignment: .leading) { bodyTextResizeHandle(fromLeft: true, savesOnDrop: true).offset(x: -8) }
            .overlay(alignment: .trailing) { bodyTextResizeHandle(fromLeft: false, savesOnDrop: true).offset(x: 8) }
            .onExitCommand(perform: exitPDFToolMode)
            .position(x: outline.midX, y: outline.midY)
        }
    }

    private func editBodyText(at location: CGPoint, clickCount: Int) -> Bool {
        if let frame = liveBodyTextFrame, bodyTextOutlineFrame(frame).insetBy(dx: -8, dy: -8).contains(viewPoint(location)) {
            return false
        }
        guard clickCount == 1, canEditBodyText, let document,
              let page = pdfView.page(for: location, nearest: false) else { return true }
        guard page.rotation == 0 else {
            operationError = ReaderFailure.unsupportedPDFBodyText.localizedDescription
            return true
        }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return true }
        let point = pdfView.convert(location, to: page)
        let crop = page.bounds(for: .cropBox)
        guard crop.contains(point) else { return true }
        let pageID = pageIDs[index]
        let paragraph = bodyTextParagraph(at: point, on: page)
        if bodyTextDraft != nil {
            let next: (() -> Void)? = if paragraph != nil {
                {
                    guard editsBodyText, !pansPDF, isTabActive, canEditBodyText,
                          let index = pageOrder.indices[pageID], let page = self.document?.page(at: index) else { return }
                    beginBodyTextEdit(at: point, on: page, pageID: pageID)
                }
            } else { nil }
            finishBodyText(save: true, onSaved: next)
            return true
        }
        beginBodyTextEdit(at: point, on: page, pageID: pageID)
        return true
    }

    private func beginBodyTextEdit(at point: CGPoint, on page: PDFPage, pageID: String) {
        let paragraph = bodyTextParagraph(at: point, on: page)
        let selected = paragraph.flatMap { $0.selection(at: point, on: page) }
        guard selected != nil || (paragraph == nil && ReaderPDFBodyText.selection(at: point, on: page) == nil) else {
            operationError = ReaderFailure.unsupportedPDFBodyText.localizedDescription
            return
        }
        let original = selected?.source
        if let selection = selected?.lines.first, let attributes = selection.attributedString, attributes.length > 0 {
            let font = attributes.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            let color = attributes.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            bodyTextStyle.size = min(144, max(4, font?.pointSize ?? 13))
            bodyTextStyle.fontName = ReaderPDFBodyText.installedFont(for: selection, on: page, size: bodyTextStyle.size)?.fontName
                ?? font?.fontName
            bodyTextStyle.foreground = ReaderPDFBodyText.originalForeground(for: selection, on: page)
                ?? color.flatMap { ReaderPDFAnnotationStyle.Color(Color(nsColor: $0)) }
            bodyTextAlignment = .left
        }
        let crop = page.bounds(for: .cropBox)
        let frame: CGRect
        if let paragraph {
            frame = paragraph.bounds
        } else {
            let x = min(point.x, crop.maxX - min(24, crop.width))
            let height = min(crop.height, max(16, bodyTextStyle.size * 1.35))
            let top = max(point.y, crop.minY + height)
            frame = CGRect(x: x, y: top - height, width: min(180, crop.maxX - x), height: height)
        }
        bodyText = original?.string ?? ""
        bodyTextHoverTarget = nil
        showsBodyTextEntryOutline = original != nil
        let viewport = annotationFrame(frame, on: page)
        let click = viewPoint(pdfView.convert(point, from: page))
        let layout = paragraph.flatMap { paragraph in
            selected.flatMap { ReaderPDFBodyText.SourceLayout(paragraph: paragraph, lines: $0.lines, page: page) }
        }
        bodyTextDraft = BodyTextDraft(pageID: pageID, original: original, initialStyle: bodyTextStyle,
                                      sourceLayout: layout, initialFrame: frame,
                                      clickOffset: CGPoint(x: click.x - viewport.minX, y: click.y - viewport.minY),
                                      insertionOffset: layout?.insertionOffset(atPDFPoint: point), frame: frame)
        if editsBodyText, let draft = bodyTextDraft, original != nil {
            bodyTextMovePreview = prepareBodyTextMovePreview(draft, on: page)
        } else {
            bodyTextMovePreview = nil
        }
        refreshBodyTextFrame()
    }

    private var liveBodyTextFrame: CGRect? {
        bodyTextDraft.flatMap { draft in bodyTextEditingPage.map { annotationFrame(draft.frame, on: $0) } }
    }

    private func refreshBodyTextFrame() {
        let frame = liveBodyTextFrame
        if bodyTextViewport != frame { bodyTextViewport = frame }
    }

    private var bodyTextEditorPadding: CGFloat {
        max(4, bodyTextStyle.size * pdfView.scaleFactor * 0.3)
    }

    private func bodyTextOutlineFrame(_ frame: CGRect) -> CGRect {
        let padding = bodyTextEditorPadding
        return bodyTextContentFrame(frame).insetBy(dx: -padding, dy: -padding)
    }

    private func bodyTextContentFrame(_ frame: CGRect) -> CGRect {
        let fontSize = bodyTextStyle.size * max(pdfView.scaleFactor, 0.01)
        let guide = NSFont(name: bodyTextStyle.fontName ?? "", size: fontSize) ?? .systemFont(ofSize: fontSize)
        let width = max(32, frame.width)
        let draft = savingBodyTextGeometry ?? bodyTextDraft
        if let draft, keepsOriginalBodyText(draft) { return frame }
        let keepsOriginalHeight = bodyText == draft?.original?.string && draft?.frame.width == draft?.initialFrame.width
        let minimumHeight = keepsOriginalHeight ? max(18, frame.height) : 18
        let usedHeight = (bodyText as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: guide]).height
        return CGRect(origin: frame.origin, size: CGSize(width: width, height: max(minimumHeight, ceil(usedHeight) + 4)))
    }

    @ViewBuilder
    private func bodyTextEditor(in frame: CGRect) -> some View {
        if let draft = bodyTextDraft {
            let fontSize = bodyTextStyle.size * max(pdfView.scaleFactor, 0.01)
            let font = NSFont(name: bodyTextStyle.fontName ?? "", size: fontSize) ?? .systemFont(ofSize: fontSize)
            let color = bodyTextStyle.foreground.flatMap { NSColor(cgColor: $0.cgColor) } ?? .black
            let alignment: NSTextAlignment = switch bodyTextAlignment {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justified: .justified
            }
            let inner = bodyTextContentFrame(frame)
            let outer = bodyTextOutlineFrame(frame)
            ReaderPDFBodyTextEditor(text: $bodyText, pdfView: pdfView, font: font, color: color, alignment: alignment,
                showsSource: keepsOriginalBodyText(draft), sourceLayout: draft.sourceLayout,
                scale: max(pdfView.scaleFactor, 0.01), click: draft.clickOffset, insertionOffset: draft.insertionOffset,
                save: { finishBodyText(save: true) }, cancel: exitPDFToolMode)
                .id(draft.id)
                .frame(width: inner.width, height: inner.height)
                .padding(bodyTextEditorPadding)
                .frame(width: outer.width, height: outer.height, alignment: .topLeading)
                .overlay { bodyTextSelectionFrame(for: draft, editing: true) }
                .overlay(alignment: .top) { bodyTextMoveEdge(horizontal: true) }
                .overlay(alignment: .bottom) { bodyTextMoveEdge(horizontal: true) }
                .overlay(alignment: .leading) { bodyTextMoveEdge(horizontal: false) }
                .overlay(alignment: .trailing) { bodyTextMoveEdge(horizontal: false) }
                .overlay(alignment: .leading) { bodyTextResizeHandle(fromLeft: true).offset(x: -8) }
                .overlay(alignment: .trailing) { bodyTextResizeHandle(fromLeft: false).offset(x: 8) }
                .position(x: outer.midX, y: outer.midY)
        }
    }

    private func bodyTextMoveEdge(horizontal: Bool) -> some View {
        Color.clear
            .frame(width: horizontal ? nil : 8, height: horizontal ? 8 : nil)
            .contentShape(.rect)
            .onHover { inside in
                if !draggingBodyText { (inside ? NSCursor.openHand : .arrow).set() }
            }
            .gesture(bodyTextMoveGesture(savesOnDrop: false))
            .accessibilityHidden(true)
    }

    private func bodyTextMoveGesture(savesOnDrop: Bool) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("ReaderPDFEditingSurface"))
            .updating($draggingBodyText) { _, dragging, _ in dragging = true }
            .onChanged { value in
                guard var draft = bodyTextDraft, let page = bodyTextEditingPage else { return }
                if savesOnDrop && bodyTextMoveOrigin == nil && bodyTextMovePreview?.id != draft.id {
                    bodyTextMovePreview = prepareBodyTextMovePreview(draft, on: page)
                }
                let origin = bodyTextMoveOrigin ?? draft.frame
                bodyTextMoveOrigin = origin
                let start = pdfView.convert(viewPoint(value.startLocation), to: page)
                let end = pdfView.convert(viewPoint(value.location), to: page)
                draft.frame = ReaderPDFAnnotations.movedNoteBounds(origin, from: start, to: end,
                                                                    in: page.bounds(for: .cropBox))
                bodyTextDraft = draft
                refreshBodyTextFrame()
                NSCursor.closedHand.set()
            }
            .onEnded { _ in
                bodyTextMoveOrigin = nil
                NSCursor.openHand.set()
                if savesOnDrop { saveBodyTextGeometry() }
            }
    }

    private func saveBodyTextGeometry() {
        guard let draft = bodyTextDraft, draft.frame != draft.initialFrame else { return }
        let firstLineHeight: CGFloat = if let page = bodyTextEditingPage, let range = draft.original?.paragraphRanges?.first,
            let selection = page.selection(for: NSRange(range)) {
            selection.bounds(for: page).height
        } else { draft.frame.height }
        let destination = CGPoint(x: draft.frame.minX + 1, y: draft.frame.maxY - firstLineHeight / 2)
        finishBodyText(save: true) {
            guard offersBodyTextSelection, !editsBodyText, canEditBodyText,
                  let index = pageOrder.indices[draft.pageID], let page = document?.page(at: index),
                  bodyTextParagraph(at: destination, on: page) != nil else { return }
            beginBodyTextEdit(at: destination, on: page, pageID: draft.pageID)
            showsBodyTextEntryOutline = false
        }
    }

    private func bodyTextResizeHandle(fromLeft: Bool, savesOnDrop: Bool = false) -> some View {
        Color.clear.frame(width: 16, height: 16)
            .contentShape(.rect)
            .onHover { inside in
                if resizingBodyText == nil { (inside ? Self.resizeCursor(horizontal: fromLeft ? -1 : 1, vertical: 0) : .arrow).set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("ReaderPDFEditingSurface"))
                .updating($resizingBodyText) { _, side, _ in side = fromLeft ? -1 : 1 }
                .onChanged { value in
                    guard var draft = bodyTextDraft, let index = pageOrder.indices[draft.pageID],
                          let page = document?.page(at: index), page.rotation == 0 else { return }
                    if savesOnDrop && draft.frame == draft.initialFrame && bodyTextMovePreview?.id != draft.id {
                        bodyTextMovePreview = prepareBodyTextMovePreview(draft, on: page)
                    }
                    let padding = bodyTextEditorPadding
                    let point = CGPoint(x: value.location.x + (fromLeft ? padding : -padding), y: value.location.y)
                    let x = pdfView.convert(viewPoint(point), to: page).x
                    let crop = page.bounds(for: .cropBox)
                    let left = fromLeft ? max(crop.minX, min(draft.frame.maxX - 24, x)) : draft.frame.minX
                    let right = fromLeft ? draft.frame.maxX : min(crop.maxX, max(draft.frame.minX + 24, x))
                    draft.frame = CGRect(x: left, y: draft.frame.minY, width: right - left, height: draft.frame.height)
                    bodyTextDraft = draft
                    refreshBodyTextFrame()
                    Self.resizeCursor(horizontal: fromLeft ? -1 : 1, vertical: 0).set()
                }
                .onEnded { _ in
                    if savesOnDrop { saveBodyTextGeometry() }
                })
            .accessibilityLabel(fromLeft ? "Resize from Left" : "Resize from Right")
    }

    private func finishBodyText(save: Bool, onSaved: (() -> Void)? = nil) {
        guard let draft = bodyTextDraft else { return }
        bodyTextDraft = nil
        showsBodyTextEntryOutline = false
        bodyTextMoveOrigin = nil
        bodyTextViewport = nil
        defer {
            if savingBodyTextGeometry == nil, bodyTextMovePreview?.id == draft.id { bodyTextMovePreview = nil }
        }
        guard save else { return }
        if keepsOriginalBodyText(draft) {
            onSaved?()
            return
        } else if draft.original == nil && bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onSaved?()
            return
        }
        let edit = ReaderPDFBodyText.Edit(pageID: draft.pageID, original: draft.original, text: bodyText,
                                          frame: draft.frame, style: bodyTextStyle, alignment: bodyTextAlignment)
        if edit.isValid {
            if draft.frame != draft.initialFrame { savingBodyTextGeometry = draft }
            performEdit(.bodyText(edit), onSuccess: onSaved, onFinish: {
                if savingBodyTextGeometry?.id == draft.id {
                    savingBodyTextGeometry = nil
                }
                if bodyTextMovePreview?.id == draft.id { bodyTextMovePreview = nil }
            })
        }
        else { operationError = ReaderFailure.unsupportedPDFBodyText.localizedDescription }
    }

    private var inlineEditorFrame: CGRect? {
        selectedAnnotationFrame.map { frame in
            if textBoxDraft?.callout != nil { return frame }
            return CGRect(origin: frame.origin, size: CGSize(width: max(56, frame.width), height: max(26, frame.height)))
        }
    }

    private func inlineTextEditor(frame: CGRect) -> some View {
        inlineAnnotationField(frame: frame, style: textStyle)
            .onExitCommand(perform: exitAnnotationMode)
            .background(inlineTextSaveShortcut)
            .onChange(of: noteText) {
                if textBoxDraft?.callout != nil { refreshSelectedAnnotationFrame() }
            }
    }

    private var inlineTextSaveShortcut: some View {
        Button("Save Text") { finishInlineTextEdit(save: true) }
            .keyboardShortcut(.return, modifiers: .command)
            .frame(width: 0, height: 0)
            .clipped()
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func selectedInlineText(_ mark: ReaderPDFMark, frame: CGRect) -> some View {
        if let annotation = renderedMarks[mark.id], let page = annotation.page {
            let bounds = annotation.bounds
            let style = previewingAnnotationStyle(mark).textStyle ?? textStyle
            let sideways = style.rotation % 180 != 0
            let crop = page.bounds(for: .cropBox)
            let previewBounds = textResize.map {
                ReaderPDFAnnotations.resizedTextBounds(bounds, on: crop, outwardBy: $0.delta,
                                                       sideways: sideways, fromMinimum: $0.fromMinimum)
            } ?? bounds
            let target = Self.textOutlineFrame(annotationFrame(previewBounds, on: page))
            let offset = inlineTextMoveOffset(textDragOffset, from: frame, bounds: bounds, on: page)
            ReaderPDFSelectionOutline(pdfView: pdfView) {
                let rect = Self.textOutlineFrame(annotationFrame(previewBounds, on: page))
                    .offsetBy(dx: offset.width, dy: offset.height).insetBy(dx: 0.75, dy: 0.75)
                let handles = [true, false].map { minimum -> ReaderPDFSelectionOutline.Handle in
                    let edge = textWidthHandlePoint(previewBounds, on: page, sideways: sideways, fromMinimum: minimum)
                    return .init(point: CGPoint(x: edge.x + offset.width, y: edge.y + offset.height))
                }
                return .init(boxes: [rect], handles: handles, handleSize: 6.5)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            Color.clear
                .contentShape(.rect)
                .frame(width: target.width, height: target.height)
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("ReaderPDFEditingSurface"))
                    .updating($textDragOffset) { value, offset, _ in offset = value.translation }
                    .onEnded { value in
                        moveInlineText(mark, by: value.translation, from: frame)
                        pdfView.previewAnnotationMove(nil)
                    }
                    .exclusively(before: TapGesture().onEnded { _ in startInlineTextEdit(mark, replacing: true) }))
                .onChange(of: textDragOffset) { _, translation in
                    let move = inlineTextMoveOffset(translation, from: frame, bounds: bounds, on: page)
                    pdfView.previewAnnotationMove(move == .zero ? nil : annotation, offset: move)
                }
                .onDisappear { pdfView.previewAnnotationMove(nil) }
                .accessibilityLabel(mark.contents)
                .accessibilityAction(named: Text("Edit Annotation Text")) { startInlineTextEdit(mark, replacing: true) }
                .position(x: target.midX + offset.width, y: target.midY + offset.height)
                .overlay {
                    textWidthHandle(mark, on: page, bounds: bounds, preview: previewBounds,
                                    sideways: sideways, fromMinimum: true, move: offset)
                    textWidthHandle(mark, on: page, bounds: bounds, preview: previewBounds,
                                    sideways: sideways, fromMinimum: false, move: offset)
                }
        }
    }

    private func textWidthHandle(_ mark: ReaderPDFMark, on page: PDFPage, bounds: CGRect, preview: CGRect,
                                 sideways: Bool, fromMinimum: Bool, move: CGSize) -> some View {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let start = viewPoint(pdfView.convert(center, from: page))
        let end = textWidthHandlePoint(bounds, on: page, sideways: sideways, fromMinimum: fromMinimum)
        let horizontal = abs(end.x - start.x) >= abs(end.y - start.y)
        let direction: CGFloat = (horizontal ? end.x - start.x : end.y - start.y) >= 0 ? 1 : -1
        let scale = max(pdfView.scaleFactor, 0.01)
        let edge = textWidthHandlePoint(preview, on: page, sideways: sideways, fromMinimum: fromMinimum)
        return Color.clear
            .frame(width: 8, height: 8)
            .padding(5)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("ReaderPDFEditingSurface"))
                .updating($textResize) { value, resize, _ in
                    let delta = direction * (horizontal ? value.translation.width : value.translation.height)
                    resize = (fromMinimum, delta / scale)
                }
                .onEnded { value in
                    let delta = direction * (horizontal ? value.translation.width : value.translation.height)
                    resizeInlineText(mark, on: page, from: bounds, outwardBy: delta / scale, fromMinimum: fromMinimum)
                })
            .help("Resize Text Width")
            .accessibilityLabel(fromMinimum ? Text("Resize Text Width From First Edge") : Text("Resize Text Width From Second Edge"))
            .accessibilityAdjustableAction { adjustment in
                switch adjustment {
                case .increment: resizeInlineText(mark, on: page, from: bounds, outwardBy: 12 / scale, fromMinimum: fromMinimum)
                case .decrement: resizeInlineText(mark, on: page, from: bounds, outwardBy: -12 / scale, fromMinimum: fromMinimum)
                @unknown default: break
                }
            }
            .position(x: edge.x + move.width, y: edge.y + move.height)
    }

    private func textWidthHandlePoint(_ bounds: CGRect, on page: PDFPage, sideways: Bool, fromMinimum: Bool) -> CGPoint {
        let edge = sideways ? CGPoint(x: bounds.midX, y: fromMinimum ? bounds.minY : bounds.maxY)
            : CGPoint(x: fromMinimum ? bounds.minX : bounds.maxX, y: bounds.midY)
        return viewPoint(pdfView.convert(edge, from: page))
    }

    private func resizeInlineText(_ mark: ReaderPDFMark, on page: PDFPage, from displayed: CGRect,
                                  outwardBy delta: CGFloat, fromMinimum: Bool) {
        guard !writingMarks, abs(delta * pdfView.scaleFactor) >= 1 else { return }
        let style = previewingAnnotationStyle(mark).textStyle ?? textStyle
        let sideways = style.rotation % 180 != 0
        let resized = ReaderPDFAnnotations.resizedTextBounds(displayed, on: page.bounds(for: .cropBox),
                                                            outwardBy: delta, sideways: sideways, fromMinimum: fromMinimum)
        guard resized != displayed else { return }
        var updated = mark
        updated.textStyle = style
        updated.bounds = ReaderPDFAnnotations.textResizeAnchor(resized, sideways: sideways)
        pendingAnnotationStyles.removeValue(forKey: mark.id)
        persist([updated], replacing: mark)
    }

    private func movedInlineTextBounds(_ bounds: CGRect, by offset: CGSize, from frame: CGRect, on page: PDFPage) -> CGRect {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let destination = CGPoint(x: center.x + offset.width, y: center.y + offset.height)
        return ReaderPDFAnnotations.movedNoteBounds(bounds, from: pdfView.convert(viewPoint(center), to: page),
            to: pdfView.convert(viewPoint(destination), to: page), in: page.bounds(for: .cropBox))
    }

    private func inlineTextMoveOffset(_ offset: CGSize, from frame: CGRect, bounds: CGRect, on page: PDFPage) -> CGSize {
        guard offset != .zero else { return .zero }
        let moved = annotationFrame(movedInlineTextBounds(bounds, by: offset, from: frame, on: page), on: page)
        return CGSize(width: moved.minX - frame.minX, height: moved.minY - frame.minY)
    }

    private func moveInlineText(_ mark: ReaderPDFMark, by offset: CGSize, from frame: CGRect) {
        guard !writingMarks, let annotation = renderedMarks[mark.id], let page = annotation.page else { return }
        let moved = movedInlineTextBounds(annotation.bounds, by: offset, from: frame, on: page)
        guard moved != annotation.bounds else { return }
        let style = previewingAnnotationStyle(mark).textStyle ?? textStyle
        var updated = mark
        updated.textStyle = style
        updated.bounds = ReaderPDFAnnotations.textResizeAnchor(moved, sideways: style.rotation % 180 != 0)
        pendingAnnotationStyles.removeValue(forKey: mark.id)
        persist([updated], replacing: mark)
    }

    private func drawingDrag(at point: CGPoint) -> ReaderPDFNoteDrag? {
        guard replacingPlacement != nil || placementPanel == nil || isPlacingStamps else { return nil }
        let selected = marks.first { $0.id == styledMarkID }
        let hit = selected.flatMap { mark in
            selectedAnnotationFrame.flatMap { selectedDrawingHit(at: point, for: mark, in: $0) }
        }
        guard canAnnotate, !writingMarks, let mark = hit == nil ? annotation(at: point) : selected,
              mark.hasDrawingHandles,
              !isPlacingStamps || (mark.kind == .stamp && !mark.isHandwrittenSignature),
              let original = renderedMarks[mark.id], let page = original.page else { return nil }
        let handle: DrawingHandle? = if case .resize(let handle) = hit { handle } else { nil }
        let initial = previewingAnnotationStyle(mark)
        let crop = page.bounds(for: .cropBox)
        let start = pdfView.convert(point, to: page)
        let startView = viewPoint(point)
        let frame = annotationFrame(mark.stamp?.image == nil ? mark.bounds : original.bounds, on: page)

        func transformed(at location: CGPoint) -> ReaderPDFMark? {
            let destination = pdfView.convert(location, to: page)
            switch handle {
            case .endpoint(let index):
                return ReaderPDFAnnotations.movingDrawingEndpoint(initial, at: index, by: CGSize(
                    width: destination.x - start.x, height: destination.y - start.y), in: crop)
            case .calloutWidth(let fromMinimum):
                return ReaderPDFAnnotations.resizingCallout(initial, by: destination.x - start.x,
                                                            fromMinimum: fromMinimum, in: crop)
            case .edge(let horizontal, let vertical):
                let movement = viewPoint(location)
                let limit = annotationFrame(crop, on: page)
                let minX = horizontal < 0 ? min(frame.maxX - 4, max(limit.minX, frame.minX + movement.x - startView.x)) : frame.minX
                let maxX = horizontal > 0 ? max(frame.minX + 4, min(limit.maxX, frame.maxX + movement.x - startView.x)) : frame.maxX
                let minY = vertical < 0 ? min(frame.maxY - 4, max(limit.minY, frame.minY + movement.y - startView.y)) : frame.minY
                let maxY = vertical > 0 ? max(frame.minY + 4, min(limit.maxY, frame.maxY + movement.y - startView.y)) : frame.maxY
                let proposed = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                let resized = initial.stamp?.image == nil ? proposed : ReaderPDFAnnotations.resizedImageStampBounds(
                    frame, proposed: proposed, on: limit, horizontal: horizontal, vertical: vertical)
                let first = pdfView.convert(viewPoint(CGPoint(x: resized.minX, y: resized.minY)), to: page)
                let last = pdfView.convert(viewPoint(CGPoint(x: resized.maxX, y: resized.maxY)), to: page)
                let bounds = CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
                return ReaderPDFAnnotations.transformingDrawing(initial, to: bounds.standardized)
            case nil:
                return ReaderPDFAnnotations.movingDrawing(initial, from: start, to: destination, in: crop)
            }
        }

        func select() {
            guard styledMarkID != mark.id else { return }
            if isPlacingStamps { selectStampInPlacementMode(mark) }
            else { editAnnotationProperties(mark) }
        }
        return ReaderPDFNoteDrag(click: {
            if handle == nil, styledMarkID == mark.id, mark.callout != nil { startInlineTextEdit(mark, replacing: true) }
            else { select() }
        }, preview: { location in
            if location != nil { select() }
            if location != nil { annotationStyleWrite?.cancel() }
            drawingPreview = location.flatMap(transformed)
            if handle == nil, !original.needsArrowheadFillRepair {
                // Move the original appearance, including imported stamps and signatures.
                let offset = drawingPreview.map { moved in
                    let from = annotationFrame(initial.bounds, on: page)
                    let to = annotationFrame(moved.bounds, on: page)
                    return CGSize(width: to.minX - from.minX, height: to.minY - from.minY)
                }
                pdfView.previewAnnotationMove(offset == nil ? nil : original, offset: offset ?? .zero)
            } else {
                pdfView.previewDrawing(original, as: drawingPreview.flatMap {
                    authoredAnnotation(for: $0, on: page)
                })
            }
            refreshSelectedAnnotationFrame()
            if location == nil { Task { @MainActor in flushAnnotationStyles() } }
        }, commit: { location in
            guard let current = marks.first(where: { $0.id == mark.id }), current.bounds == mark.bounds,
                  current.paths == mark.paths, current.callout == mark.callout, current.vertexShape == mark.vertexShape,
                  let newGeometry = transformed(at: location), !writingMarks else { return }
            var updated = previewingAnnotationStyle(current)
            updated.bounds = newGeometry.bounds
            updated.paths = newGeometry.paths
            updated.callout = newGeometry.callout
            updated.vertexShape = newGeometry.vertexShape
            guard updated != current, updated.hasValidGeometry else { return }
            pendingAnnotationStyles.removeValue(forKey: mark.id)
            persist([updated], replacing: current)
        }, resizeCursor: handle.map { drawingResizeCursor(for: $0, mark: mark, frame: frame) })
    }

    private func stickyNoteDrag(at point: CGPoint) -> ReaderPDFNoteDrag? {
        guard canAnnotate, !writingMarks, let mark = annotation(at: point), mark.isStickyNote,
              let annotation = renderedMarks[mark.id], let page = annotation.page else { return nil }
        let crop = page.bounds(for: .cropBox)
        let start = pdfView.convert(point, to: page)
        let position = viewPoint(point)
        func movedBounds(_ location: CGPoint) -> CGRect {
            let end = pdfView.convert(location, to: page)
            return ReaderPDFAnnotations.movedNoteBounds(mark.bounds, from: start, to: end, in: crop)
        }
        return ReaderPDFNoteDrag(click: {
            if styledMarkID != mark.id { editAnnotationProperties(mark, noteAnchor: position) }
        }, preview: { location in
            let original = annotationFrame(annotation.bounds, on: page)
            let offset = location.map { location in
                let frame = annotationFrame(movedBounds(location), on: page)
                return CGSize(width: frame.minX - original.minX, height: frame.minY - original.minY)
            } ?? .zero
            pdfView.previewAnnotationMove(location == nil ? nil : annotation, offset: offset)
        }, commit: { location in
            guard !writingMarks else { return }
            let bounds = movedBounds(location)
            if stickyNoteDraft?.id == mark.id {
                finishStickyNote(movingTo: bounds)
                return
            }
            var updated = mark
            updated.bounds = bounds
            guard updated != mark else { return }
            if styledMarkID == mark.id { closeAnnotationProperties() }
            persist([updated], replacing: mark)
        })
    }

    private func placeStickyNote(at point: CGPoint) {
        if let mark = annotation(at: viewPoint(point)), mark.isStickyNote {
            editAnnotationProperties(mark, noteAnchor: point)
            return
        }
        guard let note = positionedNote(at: point) else { return }
        openStickyNote(note, at: point, focusText: true)
    }

    private func selectAnnotation(at viewLocation: CGPoint, clickCount: Int) -> Bool {
        let point = viewPoint(viewLocation)
        if textBoxDraft != nil {
            if clickCount == 1, inlineEditorFrame?.contains(point) != true { finishInlineTextEdit(save: true) }
            return false
        }
        let hit = annotation(at: viewLocation)
        if isPlacingStamps { return false }
        if let hit, hit.id == styledMarkID, hit.callout != nil, !writingMarks {
            startInlineTextEdit(hit, replacing: true)
            return true
        }
        if styledMarkID != nil, showsTextProperties,
           selectedAnnotationFrame?.insetBy(dx: -10, dy: -10).contains(point) == true { return false }
        if let hit {
            if styledMarkID != hit.id { editAnnotationProperties(hit, noteAnchor: point) }
        } else if styledMarkID != nil {
            closeAnnotationProperties()
        }
        return hit != nil
    }

    private func annotation(at viewLocation: CGPoint) -> ReaderPDFMark? {
        guard let hit = pdfView.editableAnnotation(at: viewLocation, marks: marks.map(previewingAnnotationStyle),
                                                   rendered: renderedMarks) else { return nil }
        return marks.first { $0.id == hit.id }
    }

    private func editAnnotationProperties(_ mark: ReaderPDFMark, noteAnchor: CGPoint? = nil, focusNoteText: Bool = false) {
        guard tools != .edit else { return }
        pansPDF = false
        closeAnnotationProperties()
        controls?.show()
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        styledMarkID = mark.id
        pdfView.window?.makeFirstResponder(pdfView)
        displayAnnotationProperties(for: mark, noteAnchor: noteAnchor, focusNoteText: focusNoteText)
        refreshSelectedAnnotationFrame()
    }

    private func displayAnnotationProperties(for mark: ReaderPDFMark, noteAnchor: CGPoint? = nil,
                                             focusNoteText: Bool = false) {
        let mark = previewingAnnotationStyle(mark)
        guard !mark.isHandwrittenSignature else { return }
        let color = ReaderPDFAnnotations.previewStyleColor(for: mark)
        switch mark.kind {
        case .note where mark.isStickyNote:
            openStickyNote(mark, at: noteAnchor ?? CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY),
                           focusText: focusNoteText)
        case .ink:
            penStyle = mark.penStyle ?? ReaderPDFPenStyle(width: mark.nativeStyle?.lineWidth ?? 2.2, color: color)
            showsPenProperties = true
        case .rectangle, .ellipse, .arrow:
            shapeStyle = ReaderPDFShapeDrawing.style(for: mark, stroke: color)
            shapeTool = switch mark.kind {
            case .rectangle where mark.vertexShape?.isFreeformCloud == true: .freeformCloud
            case .rectangle where mark.vertexShape?.closed == true: .polygon
            case .rectangle where mark.vertexShape != nil: .polyline
            case .rectangle where shapeStyle.cloud != nil: .cloud
            case .rectangle: .rectangle
            case .ellipse: .ellipse
            default:
                switch shapeStyle.ends {
                case .none: .line
                case .arrow: .arrow
                case .doubleArrow: .doubleArrow
                }
            }
        case .stamp, .signature:
            break
        case .highlight, .underline, .squiggly, .strikeOut:
            markupTool = mark.kind
            markupColor = color
        case .textBox, .note:
            textStyle = inlineAnnotationStyle(mark)
            showsTextProperties = true
        }
    }

    private func updateSelectedAnnotationProperties() {
        guard let styledMarkID, textBoxDraft == nil, stickyNoteDraft == nil,
              let mark = marks.first(where: { $0.id == styledMarkID }) else { return }
        displayAnnotationProperties(for: mark)
    }

    private func deleteSelectedAnnotation() {
        guard let styledMarkID, !writingMarks,
              let mark = marks.first(where: { $0.id == styledMarkID }) else { return }
        removeAnnotation(mark)
    }
    #endif

    private func positionedNote(at point: CGPoint) -> ReaderPDFMark? {
        guard canAnnotate, !writingMarks, let document,
              let page = pdfView.page(for: viewPoint(point), nearest: false) else { return nil }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return nil }
        let position = pdfView.convert(viewPoint(point), to: page)
        let crop = page.bounds(for: .cropBox)
        let icon = CGRect(x: position.x - 10, y: position.y - 10, width: 20, height: 20).intersection(crop)
        return ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                             bounds: icon, kind: .note, contents: "", noteStyle: noteStyle)
    }

    private func removeAnnotation(_ mark: ReaderPDFMark) {
        removeAnnotations([mark])
    }

    private func removeAnnotations(_ targets: [ReaderPDFMark], onSaved: (() -> Void)? = nil) {
        guard canAnnotate, !writingMarks, !revisionIsBusy, !targets.isEmpty else { return }
        let ids = Set(targets.map(\.id))
        if let replacement = replacingPlacement, ids.contains(replacement.id) { closePlacementPanel() }
        #if os(macOS)
        for id in ids { pendingAnnotationStyles.removeValue(forKey: id) }
        if let stickyNoteDraft, ids.contains(stickyNoteDraft.id) { discardStickyNote() }
        if let styledMarkID, ids.contains(styledMarkID) { closeAnnotationProperties() }
        pdfView.window?.makeFirstResponder(pdfView)
        #endif
        commitMarkEdits(targets.map { ReaderPDFMarkEdit(before: $0, after: nil) }, onSaved: onSaved)
    }

    private var inkEraserOverlay: some View {
        Color.clear.contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if eraserPoints.count == 1_024 {
                        eraserPoints = ReaderPDFStrokeGeometry.sampled(eraserPoints, maximum: 512)
                    }
                    if eraserPoints.last != value.location { eraserPoints.append(value.location) }
                }
                .onEnded { value in
                    if eraserPoints.last != value.location { eraserPoints.append(value.location) }
                    eraseInk()
                })
            #if os(iOS)
            .overlay(alignment: .topLeading) {
                if let point = eraserPoints.last {
                    Rectangle().strokeBorder(.secondary)
                        .frame(width: eraserSize, height: eraserSize)
                        .position(point)
                        .allowsHitTesting(false)
                }
            }
            #endif
            .accessibilityLabel("Erase Pen Marks")
            #if os(macOS)
            .onExitCommand(perform: closeAnnotationProperties)
            #endif
    }

    private func eraseInk() {
        defer { eraserPoints.removeAll() }
        guard canAnnotate, !writingMarks, let document else { return }
        let radius = eraserSize / (2 * max(pdfView.scaleFactor, 0.01))
        var byPage: [String: [CGPoint]] = [:]
        var visitedPages: [String: PDFPage] = [:]
        for point in eraserPoints {
            let viewLocation = viewPoint(point)
            guard let page = pdfView.page(for: viewLocation, nearest: false) else { continue }
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { continue }
            let id = pageIDs[index]
            visitedPages[id] = page
            byPage[id, default: []].append(pdfView.convert(viewLocation, to: page))
        }
        let edits = marks.compactMap { mark -> ReaderPDFMarkEdit? in
            let id = mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)
            guard mark.kind == .ink, let paths = mark.paths,
                  let gesture = byPage[id], let first = gesture.first, let page = visitedPages[id] else { return nil }
            let gestureBounds = ReaderPDFStrokeGeometry.bounds(of: [gesture]).insetBy(dx: -radius, dy: -radius)
            guard gestureBounds.intersects(mark.bounds) else { return nil }
            let lineWidth = mark.penStyle?.width ?? mark.nativeStyle?.lineWidth ?? 2.2
            let remaining = ReaderPDFStrokeGeometry.erase(paths, along: gesture, radius: radius + lineWidth / 2, first: first)
            guard remaining != paths else { return nil }
            guard !remaining.isEmpty else { return ReaderPDFMarkEdit(before: mark, after: nil) }
            var updated = mark
            updated.paths = remaining
            let padding = lineWidth / 2 + 1
            updated.bounds = ReaderPDFStrokeGeometry.bounds(of: remaining).insetBy(dx: -padding, dy: -padding)
                .intersection(page.bounds(for: .cropBox))
            guard updated.hasValidGeometry else { return nil }
            return ReaderPDFMarkEdit(before: mark, after: updated)
        }
        commitMarkEdits(edits)
    }

    private func marksPanel(didNavigate: @escaping () -> Void) -> some View {
        let sections = annotationRowsByPage
        return VStack(alignment: .leading, spacing: 0) {
            annotationFilters.padding(10)
            #if os(macOS)
            Divider()
            #endif
            if !pendingSnapshotAnnotations.isEmpty {
                Label("Some annotations are waiting to sync", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding([.top, .horizontal], 10)
            }
            if sections.isEmpty {
                ContentUnavailableView(annotationFiltersAreActive ? "No Matching Annotations" : "No Annotations",
                                       systemImage: "text.bubble")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                #if os(macOS)
                let selectedRow = styledMarkID.flatMap { id in
                    sections.lazy.flatMap(\.rows).first { $0.markIDs.contains(id) }?.id
                }
                ScrollViewReader { proxy in
                    List {
                        ForEach(sections) { group in
                            Section {
                                annotationRows(group.rows, didNavigate: didNavigate)
                            } header: {
                                HStack {
                                    Text(group.pageLabel).fontWeight(.semibold)
                                    Spacer()
                                    Text("\(group.itemCount) items").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .task(id: selectedRow) {
                        guard let selectedRow else { return }
                        await Task.yield()
                        if !Task.isCancelled { proxy.scrollTo(selectedRow) }
                    }
                }
                #else
                List { annotationRows(sections.flatMap(\.rows), didNavigate: didNavigate) }
                #endif
            }
        }
        .task(id: annotationParagraphInput) { await refreshAnnotationParagraphs() }
        .confirmationDialog("Remove Annotations?", isPresented: Binding(
            get: { annotationDeletion != nil }, set: { if !$0 { annotationDeletion = nil } }
        ), titleVisibility: .visible, presenting: annotationDeletion) { deletion in
            Button("Remove \(deletion.marks.count) Annotations", role: .destructive) {
                removeAnnotations(deletion.marks) {
                    selectedAnnotationIDs.removeAll()
                    isSelectingAnnotations = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { deletion in
            if deletion.isEntireDocument {
                Text("Remove all \(deletion.marks.count) annotations in this PDF, including those hidden by filters?")
            } else {
                Text("Remove the \(deletion.marks.count) selected annotations?")
            }
        }
    }

    private func annotationRows(_ rows: [ReaderPDFAnnotationRow], didNavigate: @escaping () -> Void) -> some View {
        ForEach(rows) { row in
            if isSelectingAnnotations {
                annotationSelectionRow(row)
            } else {
                annotationRow(row, didNavigate: didNavigate)
                    #if os(macOS)
                    .id(row.id)
                    .listRowBackground(styledMarkID.map { row.markIDs.contains($0) } == true
                        ? Color.accentColor.opacity(0.18) : Color.clear)
                    #endif
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            }
        }
    }

    @ViewBuilder
    private func annotationRow(_ row: ReaderPDFAnnotationRow, didNavigate: @escaping () -> Void) -> some View {
        switch row {
        case .individual(let mark):
            annotationListRow(mark) { navigateToAnnotation(mark, didNavigate: didNavigate) }
                .contextMenu { annotationMenuItems(mark, didNavigate: didNavigate) }
        case .paragraph(_, let contents, let marks):
            annotationParagraphRow(contents, marks: marks, didNavigate: didNavigate)
        }
    }

    private func annotationSelectionRow(_ row: ReaderPDFAnnotationRow) -> some View {
        let ids = row.markIDs
        let isSelected = ids.isSubset(of: selectedAnnotationIDs)
        let icon = isSelected ? "checkmark.circle.fill"
            : (ids.isDisjoint(with: selectedAnnotationIDs) ? "circle" : "minus.circle.fill")
        return Button {
            if isSelected { selectedAnnotationIDs.subtract(ids) }
            else { selectedAnnotationIDs.formUnion(ids) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    switch row {
                    case .individual(let mark):
                        Text(annotationKindName(mark)).font(.caption.bold())
                        annotationListPreview(mark)
                        annotationListMetadata([mark])
                    case .paragraph(_, let contents, let marks):
                        Text("\(marks.count) Text Markups").font(.caption.bold())
                        Text(verbatim: contents.spans.map(\.text).joined()).lineLimit(4)
                        annotationListMetadata(marks)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    }

    private struct AnnotationDeletion {
        let marks: [ReaderPDFMark]
        let isEntireDocument: Bool
    }

    private var annotationFiltersAreActive: Bool {
        hasAnnotationFilters || !annotationSearchTerm.isEmpty
    }

    private var hasAnnotationFilters: Bool {
        #if os(macOS)
        if annotationAuthorFilter != nil || annotationStatusFilter != nil { return true }
        #endif
        return markFilter != nil || annotationColorFilter != nil
    }

    private var annotationSearchTerm: String { annotationQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var annotationFilterColors: [Int] { Set(marks.compactMap(ReaderPDFAnnotations.filterColor)).sorted() }
    private var canManageAnnotations: Bool { canAnnotate && !writingMarks && !revisionIsBusy }

    private func clearAnnotationFilters() {
        markFilter = nil
        annotationColorFilter = nil
        annotationQuery = ""
        #if os(macOS)
        annotationAuthorFilter = nil
        annotationStatusFilter = nil
        #endif
    }

    private func annotationFilterColor(_ rgb: Int) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255,
              green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private var annotationFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Start searching…", text: $annotationQuery)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search Annotations")
                        .accessibilityIdentifier("ReaderPDFAnnotationSearch")
                    if !annotationQuery.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { annotationQuery = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .background(.quaternary, in: .rect(cornerRadius: 5))
                Button {
                    showsAnnotationFilters.toggle()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(hasAnnotationFilters ? Color(nsColor: .systemBlue) : Color.primary)
                        .frame(width: 28, height: 28)
                        .background(.quaternary, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Filter Annotations")
                .accessibilityAddTraits(hasAnnotationFilters ? .isSelected : [])
                .help("Filter Annotations")
                .accessibilityIdentifier("ReaderPDFAnnotationFilters")
                .popover(isPresented: $showsAnnotationFilters, arrowEdge: .bottom) {
                    annotationFilterPopover
                }
            }
            if isSelectingAnnotations { annotationSelectionControls }
            #else
            TextField("Search Annotations", text: $annotationQuery)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("ReaderPDFAnnotationSearch")
            HStack(spacing: 8) {
                Menu("Filter Annotations", systemImage: "line.3.horizontal.decrease") {
                    annotationTypeOptions
                    Picker("Annotation Color", selection: $annotationColorFilter) {
                        Text("All Colors").tag(nil as Int?)
                        ForEach(annotationFilterColors, id: \.self) { rgb in
                            Label {
                                Text(verbatim: String(format: "#%06X", rgb))
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(annotationFilterColor(rgb))
                            }
                            .tag(Optional(rgb))
                        }
                    }
                    Button("Clear Filters", action: clearAnnotationFilters).disabled(!annotationFiltersAreActive)
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .accessibilityIdentifier("ReaderPDFAnnotationFilters")
                if isSelectingAnnotations {
                    annotationSelectionControls
                } else {
                    Spacer(minLength: 0)
                    Menu("Manage Annotations", systemImage: "ellipsis.circle") { annotationManagementActions }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .disabled(!canManageAnnotations || marks.isEmpty)
                        .accessibilityIdentifier("ReaderPDFManageAnnotations")
                }
            }
            #endif
        }
    }

    private var annotationSelectionControls: some View {
        HStack(spacing: 8) {
            Text("\(selectedAnnotationIDs.count) selected").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Remove Selected Annotations", systemImage: "trash") {
                annotationDeletion = .init(marks: marks.filter { selectedAnnotationIDs.contains($0.id) },
                                           isEntireDocument: false)
            }
            .labelStyle(.iconOnly)
            .disabled(!canManageAnnotations || selectedAnnotationIDs.isEmpty)
            Button("Done") {
                isSelectingAnnotations = false
                selectedAnnotationIDs.removeAll()
            }
        }
    }

    @ViewBuilder
    private var annotationManagementActions: some View {
        Button("Select Annotations", systemImage: "checkmark.circle") { isSelectingAnnotations = true }
            .disabled(!canManageAnnotations || marks.isEmpty)
        Button("Remove All Annotations", systemImage: "trash", role: .destructive) {
            annotationDeletion = .init(marks: marks, isEntireDocument: true)
        }
        .disabled(!canManageAnnotations || marks.isEmpty)
    }

    #if os(macOS)
    private var annotationFilterPopover: some View {
        let authors = Set(marks.compactMap(\.displayAuthor)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Author").font(.caption).foregroundStyle(.secondary)
            Picker("Author", selection: $annotationAuthorFilter) {
                Text("All Authors").tag(nil as String?)
                ForEach(authors, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
            }
            .labelsHidden()
            if !annotationFilterColors.isEmpty {
                Divider()
                Text("Color").font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 27), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(annotationFilterColors, id: \.self) { rgb in
                        let selected = annotationColorFilter == rgb
                        Button {
                            annotationColorFilter = selected ? nil : rgb
                        } label: {
                            Circle().fill(annotationFilterColor(rgb)).frame(width: 17, height: 17)
                                .padding(4)
                                .background { Circle().strokeBorder(selected ? Color.accentColor : .clear) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(format: "#%06X", rgb))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            Divider()
            Text("Status").font(.caption).foregroundStyle(.secondary)
            Picker("Status", selection: $annotationStatusFilter) {
                Text("All Statuses").tag(nil as Bool?)
                Text("Completed").tag(Optional(true))
                Text("None").tag(Optional(false))
            }
            .labelsHidden()
            Divider()
            annotationTypeOptions
            Divider()
            Button("Clear All", action: clearAnnotationFilters)
                .disabled(!annotationFiltersAreActive)
        }
        .padding(12)
        .frame(width: 210)
    }
    #endif

    private struct AnnotationParagraphInput: Equatable {
        struct Anchor: Equatable {
            let id: String
            let pageID: String
            let regions: [CGRect]
        }

        let document: ObjectIdentifier?
        let anchors: [Anchor]
    }

    private var annotationParagraphInput: AnnotationParagraphInput {
        AnnotationParagraphInput(document: canExtractText ? document.map(ObjectIdentifier.init) : nil,
            anchors: marks.filter(\.kind.isTextMarkup).map {
                .init(id: $0.id, pageID: $0.pageID ?? ReaderPDFAnchor.originalID(at: $0.pageIndex),
                      regions: ReaderPDFAnnotations.markupTextRegions(for: $0))
            })
    }

    private func refreshAnnotationParagraphs() async {
        guard canExtractText, let document else {
            annotationParagraphs = [:]
            annotationExcerpts = [:]
            return
        }
        let byPage = Dictionary(grouping: marks.filter(\.kind.isTextMarkup)) { mark in
            pageOrder.index(for: mark)
        }
        var paragraphs: [Int: [ReaderPDFAnnotations.MarkupParagraph]] = [:]
        var excerpts: [String: String] = [:]
        for (index, marks) in byPage {
            await Task.yield()
            guard !Task.isCancelled, self.document === document else { return }
            guard let index, let page = document.page(at: index) else { continue }
            paragraphs[index] = ReaderPDFAnnotations.markupParagraphs(for: marks, on: page)
            for mark in marks where mark.nativeOriginID != nil {
                excerpts[mark.id] = ReaderPDFAnnotations.markedText(for: mark, on: page)
            }
        }
        annotationParagraphs = paragraphs
        annotationExcerpts = excerpts
    }

    private struct AnnotationPageRows: Identifiable {
        let id: Int
        let pageLabel: String
        let rows: [ReaderPDFAnnotationRow]
        let itemCount: Int
    }

    private var annotationRowsByPage: [AnnotationPageRows] {
        let query = annotationSearchTerm
        let visible = marks.filter { mark in
            guard markFilter == nil || mark.kind == markFilter else { return false }
            if let annotationColorFilter, ReaderPDFAnnotations.filterColor(for: mark) != annotationColorFilter { return false }
            #if os(macOS)
            if let annotationAuthorFilter, mark.displayAuthor != annotationAuthorFilter { return false }
            if let annotationStatusFilter, annotationIsCompleted(mark) != annotationStatusFilter { return false }
            #endif
            guard !query.isEmpty else { return true }
            return ReaderPDFAnnotations.matchesSearch(query, mark: mark, allowsCopying: canExtractText,
                excerpt: mark.nativeOriginID == nil ? mark.contents : annotationExcerpts[mark.id])
        }
        let byPage = Dictionary(grouping: visible) { pageOrder.index(for: $0) ?? Int.max }
        return byPage.keys.sorted().map { index in
            let onPage = byPage[index] ?? []
            let byID = Dictionary(uniqueKeysWithValues: onPage.map { ($0.id, $0) })
            var represented = Set<String>()
            let paragraphs = (canExtractText && query.isEmpty ? annotationParagraphs[index] ?? [] : []).compactMap { paragraph -> ReaderPDFAnnotationRow? in
                let members = paragraph.markIDs.compactMap { byID[$0] }
                guard !members.isEmpty, pageIDs.indices.contains(index) else { return nil }
                represented.formUnion(members.map(\.id))
                return .paragraph(page: pageIDs[index], contents: paragraph, marks: members)
            }
            let individual = onPage.filter { !represented.contains($0.id) }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            let label = if pageIDs.indices.contains(index) {
                String(appLocalized: "Page \(document?.page(at: index)?.label ?? String(index + 1))")
            } else {
                String(appLocalized: "Unknown Page")
            }
            return AnnotationPageRows(id: index, pageLabel: label,
                                      rows: paragraphs + individual.map(ReaderPDFAnnotationRow.individual), itemCount: onPage.count)
        }
    }

    private func navigateToAnnotation(_ mark: ReaderPDFMark, didNavigate: () -> Void) {
        guard revealAnnotation(mark) else { return }
        #if os(macOS)
        if tools != .edit, mark.kind == .textBox, canAnnotate, !writingMarks, !editsBodyText, pageContentTool == nil {
            editAnnotationProperties(mark)
        }
        #endif
        didNavigate()
    }

    @ViewBuilder
    private func annotationMenuItems(_ mark: ReaderPDFMark, didNavigate: @escaping () -> Void) -> some View {
        Button(annotationIsCompleted(mark) ? "Mark as Incomplete" : "Mark as Completed",
               systemImage: annotationIsCompleted(mark) ? "circle" : "checkmark.circle") {
            toggleAnnotationStatus(mark)
        }
        .disabled(!canChangeAnnotationStatus)
        Divider()
        if saveReaderNoteExcerpt != nil {
            let missingPage = pageOrder.index(for: mark) == nil
            Button("Add to Note", systemImage: "note.text") { saveExcerpt(mark: mark) }
                .disabled(missingPage)
            Button("加入收件箱", systemImage: "tray.and.arrow.down") { saveExcerpt(mark: mark, inbox: true) }
                .disabled(missingPage)
        }
        if mark.hasEditableText {
            Button("Edit Annotation Text") {
                #if os(macOS)
                if mark.isStickyNote {
                    if revealAnnotation(mark) { editAnnotationProperties(mark, focusNoteText: true) }
                    return
                }
                #endif
                if mark.isInlineTextAnnotation {
                    if revealAnnotation(mark) { startInlineTextEdit(mark, replacing: true) }
                    return
                }
                noteToEdit = mark
                noteText = mark.contents
                didNavigate()
                showingNote = true
            }
            .disabled(writingMarks || tools == .edit)
        }
        #if os(macOS)
        if mark.kind == .textBox || mark.kind == .note || mark.kind.isTextMarkup
            || mark.kind.isShape || mark.kind == .ink {
            Button("Properties", systemImage: "slider.horizontal.3") {
                if revealAnnotation(mark) { editAnnotationProperties(mark) }
            }
            .disabled(writingMarks || !canAnnotate || tools == .edit)
        }
        #endif
        if mark.kind == .stamp || mark.kind == .signature {
            Button(mark.kind == .stamp ? "Change Stamp" : "Replace Signature", systemImage: "slider.horizontal.3") {
                if revealAnnotation(mark) {
                    openPlacementPanel(mark.isHandwrittenSignature ? .signature : .stamp, replacing: mark)
                }
            }.disabled(writingMarks || !canAnnotate || tools == .edit)
        } else {
            Menu("Color") {
                ForEach(ReaderPDFMark.Color.allCases) { color in
                    Button(color.name) {
                        var updated = mark
                        updated.color = color
                        updated.markupColor = nil
                        if let chosen = ReaderPDFAnnotations.previewStyleColor(for: updated) {
                            updated.textStyle?.foreground = chosen
                            updated.penStyle?.color = chosen
                            updated.shapeStyle?.stroke = chosen
                        }
                        persist([updated], replacing: mark)
                    }
                }
            }
            .disabled(writingMarks)
        }
        Divider()
        Button("Remove Annotation", role: .destructive) {
            removeAnnotation(mark)
        }.disabled(writingMarks || !canAnnotate)
    }

    private func annotationListRow(_ mark: ReaderPDFMark, navigate: @escaping () -> Void) -> some View {
        annotationCard {
            annotationRowHeader([mark], navigate: navigate) { annotationListIcon(mark) }
            Button(action: navigate) {
                annotationListPreview(mark)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            annotationListMetadata([mark])
        }
    }

    private func annotationParagraphRow(_ contents: ReaderPDFAnnotations.MarkupParagraph, marks: [ReaderPDFMark],
                                        didNavigate: @escaping () -> Void) -> some View {
        let styles = Dictionary(uniqueKeysWithValues: marks.map { mark in
            (mark.id, ReaderPDFMarkupStyle(kind: mark.kind, color: Color(cgColor: ReaderPDFAnnotations.previewColor(for: mark))))
        })
        let preview = contents.spans.reduce(Text("")) { text, span in
            let applied = span.markIDs.compactMap { styles[$0] }
            let part = Text(verbatim: span.text)
            let styled = applied.isEmpty ? part : part.customAttribute(ReaderPDFParagraphMarkupStyles(values: applied))
            return Text("\(text)\(styled)")
        }
        let navigate = {
            if let first = marks.first { navigateToAnnotation(first, didNavigate: didNavigate) }
        }
        return annotationCard {
            annotationRowHeader(marks, navigate: navigate) {
                if marks.count > 1 { ReaderPDFGroupedMarkupIcon() }
                else if let first = marks.first { annotationListIcon(first) }
            }
            Button(action: navigate) {
                preview
                    .textRenderer(ReaderPDFMarkupPreview())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            ForEach(marks.filter { $0.nativeOriginID != nil && !$0.contents.isEmpty }) { mark in
                Text(mark.contents).font(.caption).lineLimit(3)
            }
            annotationListMetadata(marks)
        }
        .contextMenu {
            if marks.count == 1, let mark = marks.first {
                annotationMenuItems(mark, didNavigate: didNavigate)
            } else {
                let completed = marks.allSatisfy(annotationIsCompleted)
                Button(completed ? "Mark as Incomplete" : "Mark as Completed",
                       systemImage: completed ? "circle" : "checkmark.circle") {
                    toggleAnnotationStatus(marks)
                }
                .disabled(!canChangeAnnotationStatus)
                Divider()
                ForEach(Array(marks.enumerated()), id: \.element.id) { index, mark in
                    let text = annotationListExcerpt(mark) ?? ""
                    let name = annotationKindName(mark)
                    let title = text.isEmpty ? "\(index + 1). \(name)" : "\(index + 1). \(name) · \(text.prefix(48))"
                    Menu {
                        Button("Go to Annotation", systemImage: "arrow.turn.down.right") {
                            navigateToAnnotation(mark, didNavigate: didNavigate)
                        }
                        annotationMenuItems(mark, didNavigate: didNavigate)
                    } label: {
                        Text(verbatim: title)
                    }
                }
            }
        }
    }

    private func annotationRowHeader<Icon: View>(_ marks: [ReaderPDFMark], navigate: @escaping () -> Void,
                                                @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 6) {
            Button(action: navigate) {
                icon().frame(width: 23, height: 23).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(marks.count > 1 ? Text("\(marks.count) Annotations")
                : Text(marks.first.map(annotationKindName) ?? ""))
            Spacer(minLength: 4)
            if displaysAnnotationStatus {
                ReaderPDFAnnotationStatusButton(completed: marks.allSatisfy(annotationIsCompleted)) {
                    toggleAnnotationStatus(marks)
                }
                .disabled(!canChangeAnnotationStatus)
            }
        }
    }

    private var displaysAnnotationStatus: Bool {
        #if os(macOS)
        showsAnnotationStatus
        #else
        true
        #endif
    }

    private func annotationCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 8))
            .contentShape(.rect)
    }

    @ViewBuilder
    private func annotationListMetadata(_ marks: [ReaderPDFMark]) -> some View {
        #if os(macOS)
        if showsAnnotationMetadata { annotationMetadata(marks) }
        #else
        annotationMetadata(marks)
        #endif
    }

    private func annotationMetadata(_ marks: [ReaderPDFMark]) -> some View {
        var seen = Set<String>()
        let authors = marks.compactMap(\.displayAuthor).filter { seen.insert($0).inserted }
        let date = marks.compactMap(\.displayDate).max()
        return ViewThatFits(in: .horizontal) {
            HStack {
                annotationListAuthor(authors).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                annotationListDate(date).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                annotationListAuthor(authors)
                annotationListDate(date)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var canChangeAnnotationStatus: Bool { canAnnotate && !writingMarks && !revisionIsBusy }

    private func toggleAnnotationStatus(_ mark: ReaderPDFMark) {
        toggleAnnotationStatus([mark])
    }

    private func toggleAnnotationStatus(_ marks: [ReaderPDFMark]) {
        guard canChangeAnnotationStatus, !marks.isEmpty else { return }
        let completed = !marks.allSatisfy(annotationIsCompleted)
        let date = Date()
        #if os(macOS)
        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewer = !name.isEmpty && name.utf8.count <= 512 ? name : nil
        #else
        let reviewer: String? = nil
        #endif
        commitMarkEdits(marks.filter { annotationIsCompleted($0) != completed }.map { mark in
            var updated = mark
            updated.completed = completed
            updated.reviewedAt = date
            updated.reviewer = reviewer
            return ReaderPDFMarkEdit(before: mark, after: updated)
        })
    }

    private func annotationIsCompleted(_ mark: ReaderPDFMark) -> Bool {
        mark.completed ?? originalReviewStates[mark.id]?.completed ?? false
    }

    private func annotationListAuthor(_ authors: [String]) -> Text {
        if !authors.isEmpty { return Text("by \(authors.formatted(.list(type: .and)))") }
        return Text("Unknown Author")
    }

    private func annotationListDate(_ date: Date?) -> Text {
        if let date { return Text(date, format: .dateTime.month(.abbreviated).day().hour().minute()) }
        return Text("Unknown Date")
    }

    private func annotationKindName(_ mark: ReaderPDFMark) -> String {
        mark.isHandwrittenSignature ? ReaderPDFMark.Kind.signature.name : mark.displayKindName
    }

    @ViewBuilder
    private func annotationListIcon(_ mark: ReaderPDFMark) -> some View {
        let color = Color(cgColor: ReaderPDFAnnotations.previewColor(for: mark))
        #if os(macOS)
        if mark.kind.isTextMarkup {
            ReaderPDFMarkupIcon(kind: mark.kind, color: color)
        } else {
            Image(systemName: annotationListSymbol(mark)).foregroundStyle(Color.accentColor)
        }
        #else
        Image(systemName: annotationListSymbol(mark))
            .foregroundStyle(mark.kind.isTextMarkup ? color : Color.accentColor)
        #endif
    }

    private func annotationListSymbol(_ mark: ReaderPDFMark) -> String {
        if mark.isHandwrittenSignature { return "signature" }
        switch mark.kind {
        case .highlight: return "highlighter"
        case .underline, .squiggly: return "underline"
        case .strikeOut: return "strikethrough"
        case .note: return "note.text"
        case .textBox: return "textformat"
        case .ink: return "pencil.tip"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .arrow: return "arrow.up.right"
        case .stamp: return "seal"
        case .signature: return "signature"
        }
    }

    @ViewBuilder
    private func annotationListPreview(_ mark: ReaderPDFMark) -> some View {
        if mark.kind.isTextMarkup {
            let excerpt = annotationListExcerpt(mark)
            if let excerpt {
                Text(excerpt).lineLimit(4)
                    .textRenderer(ReaderPDFMarkupPreview(kind: mark.kind,
                                                         color: Color(cgColor: ReaderPDFAnnotations.previewColor(for: mark))))
            }
            if mark.nativeOriginID != nil, excerpt != mark.contents, !mark.contents.isEmpty {
                Text(mark.contents).lineLimit(3)
            }
        } else if mark.hasDrawingHandles, let page = annotationPage(for: mark) {
            ReaderPDFAnnotationThumbnail(mark: mark, page: page, authored: authoredStamps[mark.id])
        } else if !mark.contents.isEmpty {
            Text(mark.contents).lineLimit(4)
        }
    }

    private func annotationListExcerpt(_ mark: ReaderPDFMark) -> String? {
        guard canExtractText, let page = annotationPage(for: mark) else { return nil }
        return ReaderPDFAnnotations.markedText(for: mark, on: page)
    }

    private func annotationPage(for mark: ReaderPDFMark) -> PDFPage? {
        pageOrder.index(for: mark).flatMap { document?.page(at: $0) }
    }

    private var annotationTypeOptions: some View {
        Picker("Annotation Type", selection: $markFilter) {
            Text("All Annotations").tag(nil as ReaderPDFMark.Kind?)
            ForEach(ReaderPDFMark.Kind.allCases.filter { kind in marks.contains { $0.kind == kind } }) { kind in
                Text(kind.name).tag(Optional(kind))
            }
        }
    }

    private func revealAnnotation(_ mark: ReaderPDFMark) -> Bool {
        guard let document, let index = pageOrder.index(for: mark),
              let page = document.page(at: index) else { return false }
        let pageBounds = page.bounds(for: pdfView.displayBox)
        guard let region = renderedMarks[mark.id]?.bounds.intersection(pageBounds) ?? mark.navigationRegion(in: pageBounds),
              !region.isEmpty else {
            operationError = String(appLocalized: "Could not display the requested PDF page.")
            return false
        }
        pdfView.clearOCRSelection()
        jumpToConfirmedTarget(.page(page, region: region), in: document)
        return true
    }

    // Pin the exact verified edition. Do not replay library edits over its embedded annotations.
    private func loadTranslationSource() async {
        PDFMetalDocument.prewarm()
        do {
            var edition: ReaderPDFRevision?
            var source = file
            if let id = book.pdfRevisionID {
                guard let selected = try await library.pdfRevision(id, for: book.id) else {
                    throw ReaderFailure.pdfRevisionChanged
                }
                edition = selected
                source = try await library.file(for: selected)
            }
            let data = try await library.independentPDFData(book: book, original: file)
            try Task.checkCancellation()
            guard let value = PDFDocument(data: data),
                  edition.map({ $0.pages.count == value.pageCount }) ?? true else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            document = value
            locked = value.isLocked
            preferredPageLocation = initialLocation ?? book.location
            if !locked { showDocument(value, source: source, revision: edition, preferred: preferredPageLocation) }
        } catch is CancellationError {
            return
        } catch {
            loadFailed = true
            operationError = error.localizedDescription
        }
    }

    private func load(selectedBook: ReaderBook? = nil) {
        #if canImport(PDFViewer)
        PDFMetalDocument.prewarm()
        #endif
        guard let value = PDFDocument(url: file) else { loadFailed = true; return }
        loadFailed = false
        document = value
        locked = value.isLocked
        preferredPageLocation = initialLocation ?? book.location
        if !locked {
            showDocument(value, source: file, revision: nil, preferred: preferredPageLocation, selectedBook: selectedBook)
        }
    }

    private func unlock() {
        guard let document else { return }
        let enteredPassword = password
        let success = document.unlock(withPassword: enteredPassword)
        password = ""
        invalidPassword = !success
        if success {
            locked = false
            showDocument(document, source: file, revision: nil, preferred: preferredPageLocation,
                         recognitionPassword: enteredPassword)
        }
    }

    private func showDocument(_ document: PDFDocument, source: URL, revision: ReaderPDFRevision?,
                              preferred: ReaderLocation?, recognitionPassword: String? = nil,
                              selectedBook: ReaderBook? = nil, keepingViewport: Bool = false,
                              bodyTextPreviewPageID: String? = nil) {
        var viewport = keepingViewport ? currentViewport(includingPagedScroll: true) : nil
        let newOrder = ReaderPDFPageOrder(revision?.pages ?? ReaderPDFAnchor.originalPages(count: document.pageCount))
        #if os(macOS)
        var previewID: UUID?
        clearRevisionPreview()
        let bodyTextReplacement = bodyTextPreviewPageID.flatMap { id -> (page: PDFPage, body: PDFPage)? in
            guard let previousIndex = pageOrder.indices[id], let page = self.document?.page(at: previousIndex),
                  revision != nil, let index = newOrder.indices[id], let updated = document.page(at: index) else { return nil }
            return (page, updated)
        }
        if viewport != nil, pdfView.replacementForLinkRegion(in: document) == nil,
           let pixels = captureRevisionPreview(replacing: bodyTextReplacement),
           let preview = try? PDFPlatformImage.make(pixels) {
            let id = UUID()
            revisionPreview = (id, preview)
            previewID = id
            // Also release the preview if the restore is interrupted, such as by switching tabs.
            releaseRevisionPreview(id, after: .seconds(1))
        }
        #endif
        let sourceBook = selectedBook ?? book
        endDrawing()
        #if os(macOS)
        closeAnnotationProperties()
        #endif
        restoring = true
        pdfView.cancelReadingRestore(notify: false)
        pendingJump = nil
        selectedSearchPage = nil
        let scale = pdfView.document != nil && pdfView.fitMode == nil && !pdfView.autoScales ? pdfView.scaleFactor : nil
        navigationInput.reset()
        reportedPageID = nil
        pdfView.clearPassageHighlights()
        self.document?.cancelFindString()
        self.revision = revision
        displayedAnnotationVersion = sourceBook.nativePDFAnnotationVersion
        displayedOriginalDrawingAdoption = sourceBook.nativePDFDrawingAnnotationsAdopted == true
        displayedOriginalInkAdoption = sourceBook.nativePDFInkGeometryAdopted == true
        displayedOriginalGeometryAdoption = sourceBook.nativePDFShapeGeometryAdopted == true
        self.document = document
        annotationParagraphs = [:]
        chapterTitles = ReaderPDFChapterTitles(document: document)
        pageOrder = newOrder
        snapshotAnnotations = readOnly ? [:] : ReaderPDFAnnotations.detachSnapshot(revision?.embeddedAnnotations ?? [],
                                                                   from: document, order: newOrder)
        pendingSnapshotAnnotations = []
        committedWhileWaiting = []
        jumpHistory.retainPages(pageIDs)
        selectedPageIDs.formIntersection(Set(pageIDs))
        #if os(iOS)
        queuedIPadAnnotationDrags.removeAll()
        pdfView.artwork.reset()
        #endif
        renderedMarks.removeAll()
        if textBoxDraft != nil {
            textBoxDraft = nil
            noteToEdit = nil
            textEditorFocused = false
        }
        #if os(iOS)
        scrollGeometry.inlineTextFrame = nil
        #else
        pdfView.resetAnnotationSurface()
        #endif
        marks.removeAll()
        cancelBoundarySearch()
        matches.removeAll()
        isSearching = false
        if !document.isEncrypted && document.allowsCopying {
            let pages = ReaderPDFSearchPages(file: source, readingLease: readingLease)
            searchPages = pages
            let corpus = ReaderSearchDocument(bookID: book.id, fingerprint: documentFingerprint, format: .pdf,
                                              generation: book.generation.number)
            textIndex.open(.mapped(document: corpus, unitCount: document.pageCount, library: library) { index in
                try await pages.passages(on: index)
            })
        } else {
            searchPages = nil
            textIndex.stop()
        }
        ocrTask?.cancel()
        privateRecognition?.cancel()
        privateRecognition = nil
        if document.isEncrypted && document.allowsCopying {
            privateRecognition = Task.detached(priority: .utility) {
                try ReaderPDFSessionRecognition(source: source, password: recognitionPassword)
            }
        }
        pdfView.clearOCRSelection()
        recognizedWordWork?.task.cancel()
        wholeOCRPages.removeAll()
        recognizedPages.removeAll()
        clearOCRSearchResults()
        latestRecognition.removeAll()
        protection = ReaderPDFEditing.protection(for: document)
        authoredStamps.removeAll()
        originalTextFonts.removeAll()
        originalReviewStates.removeAll()
        originalReviewReplies.removeAll()
        removedOriginalAnnotations = false
        if !readOnly, sourceBook.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion,
           document.allowsCommenting, protection == nil {
            let includesDrawingAnnotations = sourceBook.nativePDFDrawingAnnotationsAdopted == true
            let original = revision != nil || includesDrawingAnnotations ? PDFDocument(url: file) : nil
            let review = ReaderPDFAnnotations.originalReviewMetadata(in: original ?? document, scope: book.generation)
            originalReviewStates = review.states
            originalReviewReplies = review.replies
            if includesDrawingAnnotations, let original {
                authoredStamps = ReaderPDFAnnotations.originalStamps(in: original, scope: book.generation, includeDrawings: true)
            }
            // A revision needs the source for matching before removing any annotations.
            if revision == nil || original != nil {
                var fonts: [String: String] = [:]
                removedOriginalAnnotations = ReaderPDFAnnotations.removeOriginals(
                    from: document, pages: pageIDs, scope: book.generation, original: revision == nil ? nil : original,
                    includesDrawingAnnotations: includesDrawingAnnotations,
                    recoversInkOutsideBounds: sourceBook.nativePDFInkGeometryAdopted == true,
                    includesShapeGeometry: sourceBook.nativePDFShapeGeometryAdopted == true,
                    onOriginalFont: { fonts[$0] = $1 })
                originalTextFonts = fonts
            }
        }
        let canFill = !readOnly && ReaderPDFEditing.allowsFormSaving(protection) && document.allowsFormFieldEntry
        hasForms = ReaderPDFEditing.configureFormWidgets(in: document, readOnly: !canFill)
        let openingDocument = pdfView.document == nil
        let openingFullReader = openingDocument && usesFullReader
        #if os(macOS)
        let saved = openingDocument ? saveAsState?.viewport.take(for: library, pageCount: document.pageCount) : nil
        if openingDocument, let saveAsState, saveAsState.destination === library {
            saveAsState.destination = nil
            editHistory = saveAsState.history
            saveAsState.history = ReaderPDFEditHistory()
            pendingSavedPanels = saveAsState.panels
            saveAsState.panels = nil
            pendingSavedPanels?.restoreLayout(in: self)
        }
        if let saved {
            mode = saved.layout
            viewport = saved.viewport(pageID: pageIDs[saved.index])
        }
        #endif
        pdfView.prepareNavigation {
            pdfView.displaysAsBook = mode.readerShowsSpread && showsFirstPageAlone
            pdfView.configureReadingLayout(mode)
            #if os(iOS)
            pdfView.pageOverlayViewProvider = pencilOverlay
            #endif
            pdfView.document = document
            pdfView.configureFormCalculation(canFill && protection == .calculatedForm
                ? ReaderPDFEditing.formCalculation(in: document) : nil)
            #if os(macOS)
            formModified = false
            pdfView.trackFormFields(hasForms ? document : nil)
            #endif
            #if os(macOS)
            if let saved {
                pdfView.restoreSaveAsZoom(saved)
                return
            }
            #endif
            if openingFullReader {
                #if os(macOS)
                pdfView.restoreReadingZoom(for: book.generation)
                #else
                pdfView.fit(.width)
                #endif
            } else if let scale {
                pdfView.autoScales = false
                pdfView.scaleFactor = min(pdfView.maxScaleFactor, max(pdfView.minScaleFactor, scale))
            } else if pdfView.fitMode == nil {
                pdfView.autoScales = true
            }
        }
        if let pane { pane.focus.attach(pdfView, to: pane.side) }
        updateZoomPercentage()
        let viewportIndex = viewport.flatMap { pageOrder.indices[$0.pageID] }
        let index = viewportIndex ?? preferred.flatMap {
            pageOrder.index(for: $0)
        }
        let target = index ?? ReaderPDFAnchor.nearbyIndex(in: pageIDs, location: preferred)
        storeCurrentPage()
        restoring = false
        guard let page = document.page(at: target) else { return }
        let point = index == nil ? nil : preferred?.pdfPagePoint
        let region = point.flatMap { pdfView.readingRegion(for: $0, on: page) }
        let readingTarget: ReaderPDFNavigationView.ReadingTarget
        if var viewport, viewportIndex != nil {
            viewport.scroll = viewport.scroll?.rebased(to: documentFingerprint)
            readingTarget = .history(viewport, page: page, fingerprint: documentFingerprint)
        } else {
            readingTarget = .page(page, region: region)
        }
        func restoreOpening() {
            guard pdfView.document === document else { return }
            pdfView.cancelReadingRestore()
            retryOpening = nil
            waitingForFirstFrame = openingDocument
            let reveal: (() -> Void)? = openingDocument ? {
                if pdfView.document === document { waitingForFirstFrame = false }
            } : nil
            pdfView.restoreReadingTarget(readingTarget, firstFrameReady: reveal) { result in
                guard pdfView.document === document else { return }
                #if os(macOS)
                if let previewID {
                    // PDFKit can report the page visible before its new tiles have been painted.
                    releaseRevisionPreview(previewID, after: result == .visible ? .milliseconds(140) : .zero)
                }
                #endif
                if openingDocument, result == .unavailable {
                    retryOpening = restoreOpening
                    return
                }
                guard result == .visible else { return }
                #if os(macOS)
                if viewportIndex == nil {
                    pdfView.alignRestoredPage(page, at: point)
                }
                #endif
                storeCurrentPage()
                if !keepingViewport { followReadingChapter(displayedLocation(capturingPoint: true)) }
                if let pane { pane.focus.scheduleSync(from: pane.focus.side) }
                let restoredPoint: ReaderPDFPagePoint?
                if viewportIndex != nil || (openingDocument && region != nil && !pdfView.isReadingPageVisible(page, region: region)) {
                    restoredPoint = pdfView.readingPagePoint(on: page)
                } else {
                    restoredPoint = region == nil ? nil : point
                }
                if let index, revision?.id == sourceBook.pdfRevisionID,
                   let displayed = pageLocation(at: index, in: document, point: restoredPoint) {
                    onPositionRestored?(displayed)
                }
            }
        }
        restoreOpening()
    }

    #if os(macOS)
    private func captureRevisionPreview(replacing bodyText: (page: PDFPage, body: PDFPage)?) -> RasterPixels? {
        guard let drag = pageImageDragPreview, let target = pageContentDrag, let pixels = pageImagePreview?.pixels,
              let page = pdfView.document?.page(at: drag.pageIndex), let body = drag.source.page(at: drag.pageIndex) else {
            return pdfView.revisionViewportPixels(hiding: bodyText)
        }
        return pdfView.revisionViewportPixels(hiding: (page, body), moving: (pixels, target))
    }

    private func releaseRevisionPreview(_ id: UUID, after delay: Duration) {
        guard revisionPreview?.id == id else { return }
        finishRevisionPreview?.cancel()
        finishRevisionPreview = Task { @MainActor in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard revisionPreview?.id == id else { return }
            revisionPreview = nil
            finishRevisionPreview = nil
        }
    }

    private func clearRevisionPreview() {
        finishRevisionPreview?.cancel()
        finishRevisionPreview = nil
        revisionPreview = nil
    }
    #endif

    private func scheduleComparisonSync() {
        guard let pane, pane.isReading, !locked else { return }
        pane.focus.scheduleSync(from: pane.side)
    }

    private func changePageLayout(to layout: PDFDisplayMode) {
        restoring = true
        defer { restoring = false }
        navigationInput.reset()
        pdfView.changeReadingLayout(to: layout, displaysAsBook: layout.readerShowsSpread && showsFirstPageAlone,
                                    finished: storeCurrentPage)
    }

    private func changeZoom(_ action: () -> Void) {
        restoring = true
        defer { restoring = false }
        navigationInput.reset()
        #if os(macOS)
        pdfView.updateReadingSidebar(pdfReadingInsets, offset: sidebarPlacement.offset)
        #endif
        pdfView.prepareNavigation(action)
        #if os(macOS)
        if usesFullReader { pdfView.saveReadingZoom(for: book.generation) }
        refreshSidebarPageBoundsAfterLayout(centering: true)
        #endif
        updateZoomPercentage()
        storeCurrentPage()
    }

    private func updateZoomPercentage() {
        let scale = pdfView.scaleFactor
        zoomScale = scale.isFinite && scale > 0 && scale <= pdfView.maxScaleFactor ? scale : nil
    }

    private func navigate(preservesOCRCitation: Bool = false, _ action: () -> Void) {
        selectionReadingContinuation = nil
        pdfView.clearOCRSelection()
        if !preservesOCRCitation { pdfView.clearPassageHighlights() }
        if !restoring { readerDidNavigate(explicitPageChange: true) }
        pdfView.prepareNavigation(action)
        storeCurrentPage()
    }

    private func go(to index: Int, recordsReading: Bool = true, viewport: PDFPageTurnViewport? = nil) {
        guard let document, document.pageCount > 0,
              let page = document.page(at: min(max(index, 0), document.pageCount - 1)) else { return }
        cancelPendingPageRequest()
        restoreVisibleTarget(.page(page), in: document, from: currentViewport(), turnViewport: viewport) { location in
            if recordsReading, let location { reportJump(location, in: document) }
        }
    }

    private func followInternalLink(_ destination: PDFDestination) {
        followInternalLink(destination, from: nil)
    }

    private func followInternalLink(_ destination: PDFDestination, from outline: PDFOutline?) {
        guard let document, let target = pdfView.readingTarget(for: destination, from: outline) else { return }
        jumpToConfirmedTarget(target, in: document, fromOutline: outline != nil)
    }

    private func currentViewport(includingPagedScroll: Bool = false) -> ReaderPDFJumpHistory.Viewport? {
        let destination = pdfView.currentDestination
        let page = includingPagedScroll ? pdfView.readingFocusPage : pdfView.readingCurrentPage
        guard let page, let document, pdfView.document === document else { return nil }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return nil }
        let point = destination?.page === page ? destination?.point : nil
        let knownPoint = point.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        let scroll = includingPagedScroll ? pdfView.readingScrollPosition(fingerprint: documentFingerprint)
            : pdfView.scrollPosition(fingerprint: documentFingerprint)
        let scale: CGFloat? = includingPagedScroll && (pdfView.fitMode != nil || pdfView.autoScales) ? nil : pdfView.scaleFactor
        return .init(pageID: pageIDs[index], point: knownPoint, scroll: scroll, scale: scale)
    }

    private func goThroughHistory(back: Bool) {
        let direction: ReaderPDFJumpHistory.Direction = back ? .backward : .forward
        guard let target = jumpHistory.target(for: direction), let index = pageOrder.indices[target.pageID],
              let document, let page = document.page(at: index) else { return }
        jumpToConfirmedTarget(.history(target, page: page, fingerprint: documentFingerprint), in: document,
                              traversal: (direction, target))
    }

    private func go(toID id: String) {
        if let index = pageOrder.indices[id] { go(to: index) }
    }

    private func index(for position: ReaderLocation) -> Int? {
        guard let index = pageOrder.index(for: position) else {
            operationError = String(appLocalized: "That page was removed from the current PDF revision.")
            return nil
        }
        return index
    }

    private struct AvailablePageRequest<ID: Equatable>: Equatable {
        let request: ID
        let document: ObjectIdentifier
    }

    private func availablePageRequest<ID: Equatable>(_ request: ID?) -> AvailablePageRequest<ID>? {
        guard isTabActive, !locked, let request, let document,
              revision?.id == book.pdfRevisionID else { return nil }
        return .init(request: request, document: ObjectIdentifier(document))
    }

    private var availableResume: AvailablePageRequest<UUID>? {
        guard let request = resumeRequest, request.id != completedResume else { return nil }
        return availablePageRequest(request.id)
    }

    private var availableBookmark: AvailablePageRequest<String>? {
        availablePageRequest(pendingBookmarkJump?.id)
    }

    private func finishResume(_ request: ReaderPositionRequest, at location: ReaderLocation?, reachedEnd: Bool = false) {
        guard completedResume != request.id else { return }
        completedResume = request.id
        onResume?(request.id, location, reachedEnd)
    }

    private func cancelPendingPageRequest() {
        pendingJump = nil
        pendingBookmarkJump = nil
        if let request = resumeRequest { finishResume(request, at: nil) }
        #if os(macOS)
        pdfView.clearContinuousReadingStep()
        #endif
        pdfView.cancelReadingRestore(notify: false)
    }

    private func readerDidNavigate(explicitPageChange: Bool = false) {
        #if os(iOS)
        if pdfView.isZoomingReadingViewport {
            navigationInput.reset()
            return
        }
        #endif
        cancelPendingPageRequest()
        navigationInput.begin(at: pdfView.readingScrollPosition(fingerprint: documentFingerprint),
                              explicitPageChange: explicitPageChange)
    }

    private func jumpToVisiblePage(_ index: Int, in document: PDFDocument) {
        guard pdfView.document === document else { return }
        cancelPendingPageRequest()
        restoreVisiblePage(index, in: document) { location in
            if let location { reportJump(location, in: document) }
        }
    }

    private func jumpToBookmark(_ bookmark: ReaderBookmark) {
        guard let document, let index = index(for: bookmark.location) else {
            pendingBookmarkJump = nil
            return
        }
        restoreVisiblePage(index, in: document, point: bookmark.location.pdfPagePoint) { location in
            guard pendingBookmarkJump?.id == bookmark.id else { return }
            pendingBookmarkJump = nil
            if let location { reportJump(location, in: document) }
        }
    }

    private func reportJump(_ location: ReaderLocation, in document: PDFDocument) {
        guard pdfView.document === document else { return }
        onLocation(location, pdfView.hasReachedReadingEnd, true)
    }

    private func resume(_ request: ReaderPositionRequest) {
        guard let document, let index = index(for: request.location) else {
            finishResume(request, at: nil)
            return
        }
        pendingBookmarkJump = nil
        restoreVisiblePage(index, in: document, point: request.location.pdfPagePoint) { location in
            finishResume(request, at: location, reachedEnd: location != nil && pdfView.hasReachedReadingEnd)
        }
    }

    private func restoreVisiblePage(_ index: Int, in document: PDFDocument, point: ReaderPDFPagePoint? = nil,
                                    finished: @escaping (ReaderLocation?) -> Void) {
        guard let page = document.page(at: index) else {
            finished(nil)
            return
        }
        let region = point.flatMap { pdfView.readingRegion(for: $0, on: page) }
        if point != nil, region == nil {
            operationError = String(appLocalized: "Could not display the requested PDF page.")
            finished(nil)
            return
        }
        restoreVisibleTarget(.page(page, region: region), in: document, from: currentViewport(),
                             point: point, finished: finished)
    }

    private func restoreVisibleTarget(_ target: ReaderPDFNavigationView.ReadingTarget, in document: PDFDocument,
                                      from origin: ReaderPDFJumpHistory.Viewport?, point: ReaderPDFPagePoint? = nil,
                                      turnViewport: PDFPageTurnViewport? = nil,
                                      recordHistory: Bool = true, notifyOnReplacement: Bool = true,
                                      restoresFailedSearch: Bool = false, fromOutline: Bool = false,
                                      finished: @escaping (ReaderLocation?) -> Void) {
        guard pdfView.document === document, target.page.document === document else {
            finished(nil)
            return
        }
        let index = document.index(for: target.page)
        navigationInput.reset()
        pdfView.clearOCRSelection()
        pdfView.clearPassageHighlights()
        pdfView.restoreReadingTarget(target, canProceed: {
            #if os(macOS)
            pane?.isReading ?? true
            #else
            true
            #endif
        }, notifyOnReplacement: notifyOnReplacement, confirmsNavigation: true, turnViewport: turnViewport) { result in
            guard result == .visible, pdfView.document === document else {
                if result == .unavailable {
                    operationError = String(appLocalized: "Could not display the requested PDF page.")
                    if restoresFailedSearch {
                        cancelSearchJump()
                        return
                    }
                }
                finished(nil)
                return
            }
            storeCurrentPage()
            if recordHistory, let origin, let destination = currentViewport() {
                jumpHistory.record(from: origin, to: destination)
            }
            let location = pageLocation(at: index, in: document, point: point ?? pdfView.readingPagePoint(on: target.page))
            if let location {
                preferredPageLocation = location
                if !fromOutline { followReadingChapter(location) }
            }
            finished(location)
        }
    }

    private func displayedLocation(capturingPoint: Bool = false) -> ReaderLocation? {
        let activePage = capturingPoint ? pdfView.readingFocusPage : pdfView.readingCurrentPage
        guard let document, let page = activePage else { return nil }
        let point = capturingPoint ? pdfView.readingPagePoint(on: page) : nil
        return pageLocation(at: document.index(for: page), in: document, point: point)
    }

    private func pageLocation(at index: Int, in document: PDFDocument, point: ReaderPDFPagePoint? = nil) -> ReaderLocation? {
        guard pageIDs.indices.contains(index) else { return nil }
        return ReaderLocation(pageIndex: index, pdfPageID: pageIDs[index],
                              progression: Double(index + 1) / Double(document.pageCount), pdfPagePoint: point)
    }

    private var canCaptureReadingPosition: Bool {
        #if os(macOS)
        let ownsViewport = pane?.isReading ?? isTabActive
        #else
        let ownsViewport = isTabActive && !pdfView.isZoomingReadingViewport
        #endif
        return ownsViewport && !restoring && pendingJump == nil && !pdfView.isFitting && !pdfView.isRestoringReadingPage
    }

    private var allowsReadingMomentum: Bool {
        #if os(iOS)
        pdfView.hasScrollMomentum
        #else
        false
        #endif
    }

    @discardableResult
    private func captureReadingScroll() -> Bool {
        guard !pdfView.defersReadingPosition, canCaptureReadingPosition, let document, pdfView.document === document,
              let location = navigationInput.captureScroll(in: pdfView, pageIDs: pageIDs, fingerprint: documentFingerprint,
                                                           allowingMomentum: allowsReadingMomentum),
              let index = location.pageIndex else { return false }
        pageIndex = index
        activePageID = location.pdfPageID
        reportedPageID = location.pdfPageID
        preferredPageLocation = location
        followReadingChapter(location)
        onLocation(location, pdfView.hasReachedReadingEnd, true)
        return true
    }

    private func storeCurrentPage() {
        guard !pdfView.defersReadingPosition else { return }
        scheduleComparisonSync()
        guard let document, let page = pdfView.readingCurrentPage,
              let location = pageLocation(at: document.index(for: page), in: document,
                                          point: pdfView.readingPagePoint(on: page)),
              let index = location.pageIndex else { return }
        pageIndex = index
        let pageID = location.pdfPageID
        activePageID = pageID
        let changed = reportedPageID != pageID
        reportedPageID = pageID
        guard pendingJump == nil else { return }
        let userNavigation = canCaptureReadingPosition && changed
            && navigationInput.canReportPageChange(at: pdfView.readingScrollPosition(fingerprint: documentFingerprint),
                                                   allowingMomentum: allowsReadingMomentum)
        if userNavigation, captureReadingScroll() { return }
        if userNavigation {
            preferredPageLocation = location
            followReadingChapter(location)
        }
        onLocation(location, userNavigation && pdfView.hasReachedReadingEnd, userNavigation)
    }

    private func cancelBoundarySearch() {
        boundarySearch?.cancel()
        boundarySearch = nil
    }

    private func search() {
        selectedSearchPage = nil
        cancelSearchJump()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        #if os(macOS)
        if text.isEmpty {
            if sidebarSection == .search && !reviewingRecognition { sidebarSection = nil }
        } else {
            reviewingRecognition = false
            sidebarSection = .search
        }
        #endif
        ocrQuery = text
        ocrSearchEnabled = !text.isEmpty
        searchRecognizedText()
        document?.cancelFindString()
        cancelBoundarySearch()
        matches.removeAll()
        if textIndex.unitCount > 0 {
            isSearching = false
            textIndex.search(text, options: pdfSearchOptions)
            if !text.isEmpty, let searchPages, let document {
                let options = pdfSearchOptions
                boundarySearch = Task {
                    defer { if !Task.isCancelled { boundarySearch = nil } }
                    guard let hits = try? await searchPages.boundaryMatches(text, options: options),
                          !Task.isCancelled, self.document === document else { return }
                    matches = hits.compactMap { $0.selection(in: document) }
                }
            }
        } else {
            isSearching = !text.isEmpty
            if !text.isEmpty { document?.beginFindString(text, withOptions: matchSearchCase ? [] : [.caseInsensitive]) }
        }
    }

    private func clearOCRSearchResults() {
        ocrSearchTask?.cancel()
        ocrSearchTask = nil
        ocrResults = .init()
    }

    private func searchRecognizedText() {
        clearOCRSearchResults()
        guard ocrSearchEnabled, canExtractText, let document, !recognizedPages.isEmpty else { return }
        let pages: [ReaderPDFOCRSearchResult.Page] = pageIDs.enumerated().compactMap { index, id in
            guard let lines = recognizedPages[id], !lines.isEmpty, let page = document.page(at: index) else { return nil }
            return .init(id: id, rotation: page.rotation, bounds: page.bounds(for: .cropBox), lines: lines)
        }
        let query = ocrQuery
        ocrSearchTask = Task(priority: .userInitiated) {
            defer { if !Task.isCancelled { ocrSearchTask = nil } }
            guard let results = try? await ReaderPDFOCRSearchResult.search(query, on: pages, options: pdfSearchOptions),
                  !Task.isCancelled, self.document === document else { return }
            ocrResults = results
        }
    }

    private func revealSearchHit(_ match: ReaderSearchHit) {
        guard let page = document?.page(at: match.unit) else { return }
        guard let exactSelection = ReaderPDFNativeSearch.selection(for: match, on: page) else {
            cancelSearchJump()
            operationError = String(appLocalized: "Could not locate the search result. Rebuild the search index and try again.")
            return
        }
        revealSearchSelection(exactSelection)
    }

    private func revealSearchSelection(_ selection: PDFSelection) {
        let page = selection.pages.first
        let region = page.flatMap {
            ReaderPDFMatchNavigation.region(for: selection, on: $0, displayBox: pdfView.displayBox)
        }
        if region == nil, let page,
           let recovered = ReaderPDFMatchNavigation.recoveredRegion(for: selection, on: page, displayBox: pdfView.displayBox) {
            revealSearchResult(on: page, region: recovered) {
                pdfView.showOCRHighlights([.init(page: page, regions: [recovered])])
            }
        } else {
            revealSearchResult(on: page, region: region) {
                pdfView.showSearchSelection(selection)
            }
        }
    }

    private func revealSearchResult(on page: PDFPage?, region: CGRect?, highlight: @escaping () -> Void) {
        guard let document, let page, page.document === document else {
            cancelSearchJump()
            operationError = String(appLocalized: "Could not display the requested PDF page.")
            return
        }
        // PDFKit can find hidden text outside the crop box. The page is still a valid destination.
        let clipped = region?.intersection(page.bounds(for: pdfView.displayBox))
        let target = clipped.flatMap { $0.isEmpty ? nil : $0 }
        jumpToConfirmedTarget(.page(page, region: target), in: document, isSearch: true) {
            selectedSearchPage = document.index(for: page)
            if target != nil { highlight() }
        }
    }

    private func jumpToConfirmedTarget(
        _ target: ReaderPDFNavigationView.ReadingTarget, in document: PDFDocument, isSearch: Bool = false,
        fromOutline: Bool = false,
        traversal: (direction: ReaderPDFJumpHistory.Direction, target: ReaderPDFJumpHistory.Viewport)? = nil,
        highlight: (() -> Void)? = nil
    ) {
        guard pdfView.document === document, target.page.document === document else { return }
        let origin = if let pendingJump { pendingJump.origin } else { currentViewport() }
        guard origin != nil || traversal == nil else { return }
        cancelPendingPageRequest()
        activatePositionPane()
        pendingJump = PendingJump(origin: origin, isSearch: isSearch)
        pdfView.setCurrentSelection(nil, animate: false)
        restoreVisibleTarget(target, in: document, from: origin, recordHistory: traversal == nil,
                             restoresFailedSearch: isSearch, fromOutline: fromOutline) { location in
            pendingJump = nil
            guard let location else { return }
            if let traversal {
                guard let origin, jumpHistory.confirm(traversal.direction, from: origin, to: traversal.target) else { return }
            }
            highlight?()
            reportJump(location, in: document)
        }
    }

    private struct PendingJump {
        let origin: ReaderPDFJumpHistory.Viewport?
        let isSearch: Bool
    }

    private func cancelSearchJump() {
        guard let jump = pendingJump, jump.isSearch else { return }
        guard let origin = jump.origin, let document, pdfView.document === document,
              let index = pageOrder.indices[origin.pageID], let page = document.page(at: index) else {
            pendingJump = nil
            pdfView.cancelReadingRestore(notify: false)
            return
        }
        pendingJump = PendingJump(origin: origin, isSearch: false)
        let target = ReaderPDFNavigationView.ReadingTarget.history(origin, page: page, fingerprint: documentFingerprint)
        restoreVisibleTarget(target, in: document, from: nil, recordHistory: false, notifyOnReplacement: false) { _ in
            pendingJump = nil
        }
    }

    private func rectangle(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    private func chooseRegion(from start: CGPoint, to end: CGPoint) {
        choosingOCRRegion = false
        defer { regionStart = nil; regionEnd = nil }
        guard let document, pdfView.document === document,
              let target = pdfView.ocrRegion(from: viewPoint(start), to: viewPoint(end)),
              pageIDs.indices.contains(target.pageIndex) else { return }
        recognize([pageIDs[target.pageIndex]], region: target.bounds)
    }

    private func viewPoint(_ point: CGPoint) -> CGPoint {
        #if os(macOS)
        return pdfView.isFlipped ? point : CGPoint(x: point.x, y: pdfView.bounds.height - point.y)
        #else
        return point
        #endif
    }

    private func canFindRecognizedWord(_ page: PDFPage, _ point: CGPoint) -> Bool {
        guard canExtractText, let document, page.document === document else { return false }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index), let lines = recognizedPages[pageIDs[index]] else { return false }
        if ReaderPDFOCRWordSelection.word(at: point, in: lines, rotation: page.rotation) != nil { return true }
        return canRecognize && ocrTask == nil && lines.contains { $0.glyphs == nil && $0.bounds.contains(point) }
    }

    private func findRecognizedWord(_ page: PDFPage, _ point: CGPoint,
                                    _ complete: @escaping ReaderPDFNavigationView.RecognizedWordCompletion) -> Bool {
        recognizedWordWork?.task.cancel()
        recognizedWordWork = nil
        guard canExtractText, let document, page.document === document else { return false }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return false }
        let id = pageIDs[index]
        let lines = recognizedPages[id] ?? []
        if let word = ReaderPDFOCRWordSelection.word(at: point, in: lines, rotation: page.rotation) {
            complete(word)
            return true
        }
        guard canRecognize, ocrTask == nil, lines.contains(where: { $0.glyphs == nil && $0.bounds.contains(point) })
        else { return false }
        let request = UUID()
        let work = Task {
            defer { if recognizedWordWork?.id == request { recognizedWordWork = nil } }
            do {
                try await loadOCRSelectionPages([index])
                let updated = wholeOCRPages[id] ?? []
                complete(ReaderPDFOCRWordSelection.word(at: point, in: updated, rotation: page.rotation))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, isTabActive, self.document === document else { return }
                complete(nil)
                operationError = error.localizedDescription
            }
        }
        recognizedWordWork = (request, work)
        return true
    }

    private func ocrSelectionPage(_ index: Int) -> ReaderPDFOCRSelection.Page? {
        guard let document, pageIDs.indices.contains(index), let page = document.page(at: index) else { return nil }
        let id = pageIDs[index]
        let whole = wholeOCRPages[id]
        return .init(rotation: page.rotation, bounds: page.bounds(for: .cropBox),
                     lines: whole ?? recognizedPages[id] ?? [], complete: whole != nil)
    }

    private func prepareOCRSelectionPages(_ indices: [Int]) async throws {
        do {
            try await loadOCRSelectionPages(indices)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !Task.isCancelled, isTabActive { operationError = error.localizedDescription }
            throw error
        }
    }

    private func loadOCRSelectionPages(_ indices: [Int]) async throws {
        guard isTabActive, canRecognize, let document else { throw CancellationError() }
        let fingerprint = documentFingerprint
        let profile = recognitionProfile
        let fileRevision = revision
        let session = privateRecognition
        var updatedRecognition = false
        defer {
            if updatedRecognition, self.document === document, recognitionProfile == profile, ocrSearchEnabled {
                searchRecognizedText()
            }
        }
        for index in indices {
            try Task.checkCancellation()
            guard isTabActive, self.document === document, fingerprint == documentFingerprint,
                  profile == recognitionProfile, pageIDs.indices.contains(index) else { throw CancellationError() }
            let id = pageIDs[index]
            guard wholeOCRPages[id] == nil else { continue }
            let target = ReaderPDFRecognitionTarget(pageID: id, index: index, region: nil)
            var lines: [ReaderPDFRecognizedLine]
            if let session {
                lines = try await session.value.recognize(target: target, profile: profile)
            } else {
                let key = ReaderPDFRecognitionCacheKey(fingerprint: fingerprint, target: target, profile: profile)
                if let cached = try await library.cachedPDFRecognitionResult(key, for: book.generation),
                   cached.allSatisfy({ $0.glyphs != nil }) {
                    lines = cached
                } else {
                    let source: URL
                    if let fileRevision { source = try await library.file(for: fileRevision) }
                    else { source = file }
                    let worker = Task.detached(priority: .userInitiated) {
                        try ReaderPDFRecognition.recognize(source: source, target: target, profile: profile)
                    }
                    lines = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    lines = try await library.savePDFRecognitionResult(lines, key: key, for: book.generation)
                }
                try await refreshRecognition(document, fingerprint: fingerprint, profile: profile, pageID: id)
            }
            try Task.checkCancellation()
            guard isTabActive, self.document === document, fingerprint == documentFingerprint,
                  profile == recognitionProfile, pageIDs.indices.contains(index), pageIDs[index] == id else {
                throw CancellationError()
            }
            if session == nil { wholeOCRPages[id] = lines }
            else { rememberPrivateOCRPage(lines, id: id) }
            updatedRecognition = true
        }
    }

    private func rememberPrivateOCRPage(_ lines: [ReaderPDFRecognizedLine], id: String) {
        let previous = recognizedPages[id] ?? []
        let identified = lines.map { line in
            var value = line
            if let original = previous.first(where: {
                $0.text.utf8.elementsEqual(line.text.utf8) && ReaderPDFRecognition.sameLine($0, line)
            }) {
                value.id = original.id
            }
            return value
        }
        wholeOCRPages[id] = identified
        if !identified.isEmpty {
            recognizedPages[id] = ReaderPDFRecognition.merge(identified, adding: previous)
        }
    }

    private func loadRecognition() async {
        guard canRecognize, let document, !document.isEncrypted else { return }
        do {
            try await refreshRecognition(document, fingerprint: documentFingerprint, profile: recognitionProfile)
            if ocrSearchEnabled { searchRecognizedText() }
        } catch is CancellationError {
            return
        } catch { operationError = error.localizedDescription }
    }

    private func refreshRecognition(_ document: PDFDocument, fingerprint: String, profile: ReaderPDFRecognitionProfile,
                                    pageID: String? = nil) async throws {
        while self.document === document, fingerprint == documentFingerprint, profile == recognitionProfile {
            try Task.checkCancellation()
            let version = ocrCatalogVersion
            let pages = try await library.cachedPDFRecognition(fingerprint, profile: profile, pageID: pageID)
            try Task.checkCancellation()
            guard self.document === document, fingerprint == documentFingerprint, profile == recognitionProfile else { break }
            // A newer publication may have installed a different snapshot while this read was suspended.
            guard version == ocrCatalogVersion else { continue }
            if let pageID { recognizedPages[pageID] = pages[pageID] }
            else { recognizedPages = pages }
            ocrCatalogVersion = UUID()
            return
        }
        throw CancellationError()
    }

    private func recognize(_ ids: Set<String>, region: CGRect? = nil) {
        guard canRecognize, ocrTask == nil, let document else { return }
        let targets = pageIDs.enumerated().compactMap { index, id in
            ids.contains(id) ? ReaderPDFRecognitionTarget(pageID: id, index: index, region: region) : nil
        }
        guard !targets.isEmpty else { return }
        let fingerprint = documentFingerprint
        let revision = self.revision
        let privateRecognition = self.privateRecognition
        let profile = recognitionProfile
        ocrProgress = 0
        ocrTask = Task(priority: .utility) {
            defer {
                ocrTask = nil
                ocrProgress = nil
                if self.document === document, recognitionProfile == profile, ocrSearchEnabled {
                    searchRecognizedText()
                }
            }
            do {
                var batch: [Int: [ReaderPDFRecognizedLine]] = [:]
                var keys: [Int: ReaderPDFRecognitionCacheKey] = [:]
                let privateSession = try await privateRecognition?.value
                let source: URL
                if let revision { source = try await library.file(for: revision) }
                else { source = file }
                for (index, target) in targets.enumerated() {
                    try await PDFRenderScheduler.shared.waitForForeground()
                    let lines: [ReaderPDFRecognizedLine]
                    if let privateSession {
                        lines = try await privateSession.recognize(target: target, profile: profile)
                    } else {
                        let key = ReaderPDFRecognitionCacheKey(fingerprint: fingerprint, target: target, profile: profile)
                        if let cached = try await library.cachedPDFRecognitionResult(key, for: book.generation) {
                            lines = cached
                        } else {
                            let worker = Task.detached(priority: .utility) {
                                try autoreleasepool {
                                    try ReaderPDFRecognition.recognize(source: source, target: target, profile: profile)
                                }
                            }
                            let result = try await withTaskCancellationHandler {
                                try await worker.value
                            } onCancel: { worker.cancel() }
                            lines = try await library.savePDFRecognitionResult(result, key: key, for: book.generation)
                        }
                    }
                    try Task.checkCancellation()
                    guard self.document === document, fingerprint == documentFingerprint,
                          profile == recognitionProfile else { return }
                    if privateSession == nil {
                        try await refreshRecognition(document, fingerprint: fingerprint, profile: profile, pageID: target.pageID)
                    }
                    if target.region == nil, lines.allSatisfy({ $0.glyphs != nil }) {
                        if privateSession == nil { wholeOCRPages[target.pageID] = lines }
                        else { rememberPrivateOCRPage(lines, id: target.pageID) }
                    } else if privateSession != nil, !lines.isEmpty {
                        recognizedPages[target.pageID] = ReaderPDFRecognition.merge(
                            recognizedPages[target.pageID] ?? [], adding: lines)
                    }
                    if !document.isEncrypted && !lines.isEmpty {
                        batch[target.index] = lines
                        keys[target.index] = .init(fingerprint: fingerprint, target: target, profile: profile)
                    }
                    ocrProgress = Double(index + 1) / Double(targets.count)
                }
                latestRecognition = batch
                latestRecognitionKeys = keys
                if !recognizedPages.isEmpty { openRecognizedText() }
            } catch is CancellationError {
                return
            } catch { operationError = error.localizedDescription }
        }
    }

    #if os(macOS)
    private func toggleCloudTool() {
        if drawTool?.isCloud == true { closeAnnotationProperties() }
        else {
            closeAnnotationProperties()
            beginDrawing(.cloud)
        }
    }
    #endif

    private func beginDrawing(_ tool: ReaderPDFDrawingTool) {
        guard canAnnotate else { return }
        closePlacementPanel()
        placingNote = false
        markupTool = nil
        finishInlineTextEdit(save: true)
        #if os(macOS)
        pansPDF = false
        if stickyNoteDraft != nil { finishStickyNote() }
        #endif
        clearDrawingSamples()
        choosingOCRRegion = false
        drawTool = tool
        #if os(macOS)
        markupTool = nil
        showsTextProperties = tool == .textBox || tool == .callout
        if tool == .callout { textStyle = calloutTextDefaults }
        showsPenProperties = tool == .freehand
        erasingInk = false
        placingNote = false
        showsNoteProperties = false
        stickyNoteDraft = nil
        stickyNoteAnchor = nil
        shapeTool = tool.kind.isShape ? tool : nil
        if let ends = tool.lineEnds { shapeStyle.ends = ends }
        if tool.isCloud {
            shapeStyle.line = .scalloped
            shapeStyle.cloud = .init()
        } else if shapeStyle.cloud != nil {
            shapeStyle.cloud = nil
            shapeStyle.line = .solid
        }
        if tool == .polyline, shapeStyle.stroke == nil { shapeStyle.stroke = ReaderPDFShapeStyle().stroke }
        styledMarkID = nil
        #else
        if isIPadAnnotationMenuEnabled && tool.kind.isShape {
            if let ends = tool.lineEnds { shapeStyle.ends = ends }
            if tool.isCloud {
                shapeStyle.line = .scalloped
                if shapeStyle.cloud == nil { shapeStyle.cloud = .init() }
            } else if shapeStyle.cloud != nil {
                shapeStyle.cloud = nil
                shapeStyle.line = .solid
            }
            if tool == .polyline && shapeStyle.stroke == nil { shapeStyle.stroke = ReaderPDFShapeStyle().stroke }
        }
        #endif
        pdfView.clearSelection()
    }

    private func endDrawing() {
        #if os(iOS)
        finishInlineTextEdit(save: true)
        #endif
        drawTool = nil
        #if os(iOS)
        erasingInk = false
        eraserPoints.removeAll()
        ipadToolInspector = nil
        showsIPadContentProperties = false
        clearIPadAnnotationSelection()
        #endif
        clearDrawingSamples()
    }

    private func clearDrawingSamples() {
        drawingPage = nil
        drawingSamples.removeAll(keepingCapacity: true)
    }

    private func appendDrawingPoint(_ point: CGPoint) {
        guard let document else { return }
        if drawingPage == nil {
            guard let page = pdfView.page(for: viewPoint(point), nearest: false) else { return }
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { return }
            drawingPage = pageIDs[index]
        }
        if drawingSamples.count >= ReaderPDFMark.maximumPathPoints {
            drawingSamples = ReaderPDFStrokeGeometry.sampled(drawingSamples, maximum: 1_024)
        }
        if drawingSamples.last != point { drawingSamples.append(point) }
    }

    private func inlineAnnotationField(frame: CGRect, style: ReaderPDFTextStyle) -> some View {
        let callout = textBoxDraft?.callout
        let width = callout == nil ? max(56, frame.width) : frame.width
        let height = callout == nil ? max(26, frame.height) : frame.height
        let scaledSize = style.size * pdfView.scaleFactor
        let size = callout == nil ? max(6, scaledSize) : scaledSize
        let font: Font
        #if os(iOS)
        if let installed = ReaderPDFAnnotations.hannotateFont(style.fontName, size: size) {
            font = Font(installed)
        } else {
            font = ReaderPDFAnnotations.annotationFont(style.fontName, size: size).map { Font($0) } ?? .system(size: size)
        }
        #else
        font = ReaderPDFAnnotations.annotationFont(style.fontName, size: size).map { Font($0) } ?? .system(size: size)
        #endif
        let alignment: TextAlignment = switch textBoxDraft?.nativeStyle?.alignment {
        case NSTextAlignment.center.rawValue: .center
        case NSTextAlignment.right.rawValue: .trailing
        default: .leading
        }
        let padding = callout.map { $0.textHorizontalInset(imported: textBoxDraft?.nativeOriginID != nil) * pdfView.scaleFactor } ?? max(2, 4 * pdfView.scaleFactor)
        return TextField("Annotation Text", text: $noteText, axis: .vertical)
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(alignment)
            .foregroundStyle(style.foreground?.swiftUI ?? .black)
            .padding(.horizontal, padding)
            .frame(width: width, alignment: .leading)
            .frame(minHeight: height, maxHeight: callout == nil ? nil : height, alignment: .leading)
            .background { Color.white.overlay(style.background?.swiftUI ?? .clear) }
            .overlay { Rectangle().strokeBorder(Color.accentColor) }
            .position(x: frame.minX + width / 2, y: frame.minY + height / 2)
            .focused($textEditorFocused)
            .onSubmit { finishInlineTextEdit(save: true) }
            .accessibilityIdentifier("ReaderPDFInlineAnnotationText")
            .task { textEditorFocused = true }
    }

    private func inlineAnnotationStyle(_ mark: ReaderPDFMark) -> ReaderPDFTextStyle {
        mark.textStyle ?? ReaderPDFTextStyle(fontName: originalTextFonts[mark.id] ?? mark.nativeStyle?.fontName,
            size: min(144, max(4, mark.fontSize ?? mark.nativeStyle?.fontSize ?? 13)),
            foreground: mark.nativeStyle?.fontColor, background: mark.nativeStyle?.color)
    }

    private func startInlineTextEdit(_ mark: ReaderPDFMark, replacing: Bool) {
        guard tools != .edit, canAnnotate, !writingMarks, !revisionIsBusy, textBoxDraft == nil else { return }
        #if os(macOS)
        pansPDF = false
        if replacing, styledMarkID != mark.id { editAnnotationProperties(mark) }
        #else
        pdfView.dismissAnnotationActions()
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        showsIPadAnnotationProperties = false
        ipadAnnotationPropertyDraft = nil
        selectedIPadAnnotationID = replacing ? mark.id : nil
        #endif
        let draft = previewingAnnotationStyle(mark)
        textBoxDraft = draft
        noteToEdit = replacing ? mark : nil
        noteText = mark.contents
        // The opaque editor covers the text box while the committed appearance
        // stays in the Metal layer underneath, including during keyboard dismissal.
        #if os(macOS)
        refreshSelectedAnnotationFrame()
        #else
        refreshIPadAnnotationFrame()
        #endif
    }

    private func finishInlineTextEdit(save: Bool) {
        guard let draft = textBoxDraft else { return }
        let original = noteToEdit
        textBoxDraft = nil
        noteToEdit = nil
        textEditorFocused = false
        defer {
            #if os(macOS)
            refreshSelectedAnnotationFrame()
            #else
            scrollGeometry.inlineTextFrame = nil
            refreshIPadAnnotationFrame()
            #endif
            if let original, pendingAnnotationStyles[original.id] != nil { flushAnnotationStyles() }
        }
        guard save, canAnnotate else { return }
        let contents = String(noteText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        guard !contents.isEmpty || original != nil else { return }
        var updated = draft
        if noteText != draft.contents, !contents.isEmpty || updated.callout != nil {
            updated.contents = contents
        }
        #if os(macOS)
        if original == nil || textStyle != inlineAnnotationStyle(draft) { updated.textStyle = textStyle }
        #endif
        guard updated != original else { return }
        if updated.callout != nil, let page = annotationPage(for: updated) {
            ReaderPDFAnnotations.fitCalloutText(&updated, in: page.bounds(for: .cropBox))
        }
        pendingAnnotationStyles.removeValue(forKey: updated.id)
        let edit = ReaderPDFMarkEdit(before: original, after: updated)
        if writingMarks { queuedNoteEdits.append([edit]) }
        else { commitMarkEdits([edit]) }
    }

    #if os(iOS)
    private func ipadInlineTextEditor(frame: CGRect, style: ReaderPDFTextStyle) -> some View {
        inlineAnnotationField(frame: frame, style: style)
            .onChange(of: textEditorFocused) { wasFocused, focused in
                if wasFocused, !focused { finishInlineTextEdit(save: true) }
            }
            .onKeyPress(.escape) {
                finishInlineTextEdit(save: false)
                return .handled
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var isIPadAnnotationMenuEnabled: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private enum IPadShapeHandle {
        case move, edge(horizontal: Int, vertical: Int), endpoint(Int)
        case calloutWidth(fromMinimum: Bool), textWidth(fromMinimum: Bool), textMove
    }

    private struct IPadAnnotationDrag {
        let markID: String
        let page: PDFPage
        let handle: IPadShapeHandle
        let start: CGPoint
        let end: CGPoint
    }

    private func selectIPadAnnotation(at location: CGPoint) -> Bool {
        if textBoxDraft != nil {
            if scrollGeometry.inlineTextFrame?.contains(location) != true { finishInlineTextEdit(save: true) }
            return true
        }
        guard canAnnotate, !writingMarks, !revisionIsBusy else { return false }
        let hadSelection = selectedIPadAnnotationID != nil
        guard let page = pdfView.page(for: location, nearest: false) else {
            clearIPadAnnotationSelection()
            return hadSelection
        }
        let point = pdfView.convert(location, to: page)
        guard let hit = marks.last(where: { mark in
            guard let annotation = renderedMarks[mark.id], annotation.page === page, annotation.shouldDisplay || pdfView.artwork.preview(for: annotation) != nil else { return false }
            return ReaderPDFAnnotations.contains(point, in: mark, bounds: annotation.bounds,
                                                 tolerance: 5 / max(pdfView.scaleFactor, 0.01))
        }), isIPadAnnotationMenuEnabled || hit.kind.isShape || hit.isInlineTextAnnotation else {
            clearIPadAnnotationSelection()
            return hadSelection
        }
        if hit.id == selectedIPadAnnotationID, hit.isInlineTextAnnotation {
            startInlineTextEdit(hit, replacing: true)
            return true
        }
        if hit.id != selectedIPadAnnotationID { clearIPadAnnotationSelection() }
        pdfView.clearSelection()
        selectedIPadAnnotationID = hit.id
        if let annotation = renderedMarks[hit.id], annotation.type == "Stamp" {
            pdfView.artwork.prepareStamp(annotation, on: page)
        }
        refreshIPadAnnotationFrame()
        if isIPadAnnotationMenuEnabled { presentIPadAnnotationMenu(hit, on: page) }
        return true
    }

    private func clearIPadAnnotationSelection() {
        pdfView.dismissAnnotationActions()
        selectedIPadAnnotationID = nil
        scrollGeometry.selectedAnnotationFrame = nil
        showsIPadAnnotationProperties = false
        ipadAnnotationPropertyDraft = nil
    }

    private func refreshIPadAnnotationFrame() {
        if let draft = textBoxDraft, let page = annotationPage(for: draft) {
            let bounds = draft.callout == nil ? (renderedMarks[draft.id]?.bounds ?? draft.bounds) : draft.bounds
            let frame = annotationFrame(bounds, on: page)
            if scrollGeometry.inlineTextFrame != frame { scrollGeometry.inlineTextFrame = frame }
            return
        }
        guard let id = selectedIPadAnnotationID else { return }
        guard let mark = marks.first(where: { $0.id == id }), let page = annotationPage(for: mark),
              pdfView.visiblePages.contains(where: { $0 === page }) else {
            clearIPadAnnotationSelection()
            return
        }
        let displayed = renderedMarks[mark.id]?.bounds ?? mark.bounds
        let frame = annotationFrame(displayed, on: page)
        if frame != scrollGeometry.selectedAnnotationFrame {
            pdfView.dismissAnnotationActions()
            scrollGeometry.selectedAnnotationFrame = frame
        }
    }

    private func editIPadAnnotationText(_ mark: ReaderPDFMark) {
        if mark.isInlineTextAnnotation {
            startInlineTextEdit(mark, replacing: true)
            return
        }
        noteToEdit = mark
        noteText = mark.contents
        showingNote = true
    }

    private func presentIPadAnnotationMenu(_ mark: ReaderPDFMark, on page: PDFPage) {
        guard selectedIPadAnnotationID == mark.id, let target = scrollGeometry.selectedAnnotationFrame else { return }
        let fingerprint = documentFingerprint
        func action(_ title: String, image: String, attributes: UIMenuElement.Attributes = [],
                    perform: @escaping @MainActor (ReaderPDFMark) -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: image), attributes: attributes) { _ in
                guard documentFingerprint == fingerprint, selectedIPadAnnotationID == mark.id,
                      canAnnotate, !writingMarks, !revisionIsBusy,
                      let current = marks.first(where: { $0.id == mark.id }) else { return }
                perform(current)
            }
        }
        var items = [UIAction]()
        if mark.kind.isTextMarkup, canExtractText,
           let selected = page.selection(for: mark.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selected.isEmpty {
            items.append(action(String(appLocalized: "Copy"), image: "doc.on.doc") { _ in UIPasteboard.general.string = selected })
            if let word = ReaderWordSelection.dictionaryTerm(selected) {
                items.append(action(String(appLocalized: "Look Up"), image: "book.closed") { _ in pdfView.lookUpReaderWord(word) })
            }
        }
        let title = mark.kind.isTextMarkup ? String(appLocalized: "Color…") : String(appLocalized: "Properties")
        items.append(action(title, image: mark.kind.isTextMarkup ? "paintpalette" : "slider.horizontal.3") { current in
            ipadAnnotationPropertyDraft = previewingAnnotationStyle(current)
            showsIPadAnnotationProperties = true
        })
        if mark.isInlineTextAnnotation {
            if canExtractText, !mark.contents.isEmpty {
                items.append(action(String(appLocalized: "Copy"), image: "doc.on.doc") { current in
                    guard canExtractText else { return }
                    UIPasteboard.general.string = current.contents
                })
            }
        } else if mark.kind.hasEditableText || mark.kind.isTextMarkup {
            items.append(action(String(appLocalized: "Note"), image: "square.and.pencil", perform: editIPadAnnotationText))
        }
        items.append(action(String(appLocalized: "Delete"), image: "trash", attributes: .destructive) { current in
            pendingAnnotationStyles.removeValue(forKey: current.id)
            clearIPadAnnotationSelection()
            commitMarkEdits([.init(before: current, after: nil)])
        })
        if mark.isInlineTextAnnotation {
            items.append(action(String(appLocalized: "Edit"), image: "square.and.pencil", perform: editIPadAnnotationText))
        }
        pdfView.presentAnnotationActions(items, at: target)
    }

    @ViewBuilder
    private func ipadAnnotationSelection(_ mark: ReaderPDFMark, on page: PDFPage) -> some View {
        if let frame = scrollGeometry.selectedAnnotationFrame {
            let preview = ipadAnnotationDragPreview(for: mark.id)
            ZStack(alignment: .topLeading) {
                if mark.hasDrawingHandles {
                    ipadShapeHandles(mark, on: page, frame: frame, preview: preview)
                } else if mark.isInlineTextAnnotation {
                    ipadInlineTextSelection(mark, on: page, frame: frame, preview: preview)
                } else {
                    let regions = mark.kind.isTextMarkup
                        ? ReaderPDFAnnotations.markupTextRegions(for: mark).map { annotationFrame($0, on: page) } : [frame]
                    ForEach(regions.indices, id: \.self) { index in
                        let region = regions[index]
                        Rectangle().strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .frame(width: region.width, height: region.height)
                            .position(x: region.midX, y: region.midY)
                            .allowsHitTesting(false)
                    }
                }
                Color.clear.frame(width: max(frame.width, 1), height: max(frame.height, 1))
                    .allowsHitTesting(false)
                    .popover(isPresented: $showsIPadAnnotationProperties) {
                        ipadAnnotationProperties(mark, on: page)
                            .presentationCompactAdaptation(.popover)
                    }
                    .position(x: frame.midX, y: frame.midY)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onChange(of: showsIPadAnnotationProperties) { _, shown in
                if !shown { ipadAnnotationPropertyDraft = nil }
            }
            .onChange(of: preview) { _, preview in
                showIPadAnnotationDragPreview(preview, id: mark.id, on: page)
            }
            .onChange(of: renderedMarks[mark.id].map(ObjectIdentifier.init)) {
                if preview != nil { showIPadAnnotationDragPreview(preview, id: mark.id, on: page) }
            }
            .onDisappear {
                if let original = renderedMarks[mark.id] { pdfView.artwork.previewDrawing(original, as: nil) }
            }
        }
    }

    private func ipadInlineTextSelection(_ mark: ReaderPDFMark, on page: PDFPage, frame: CGRect,
                                         preview: ReaderPDFMark?) -> some View {
        let style = inlineAnnotationStyle(preview ?? previewingAnnotationStyle(mark))
        let previewBounds = preview.map { draft in
            guard draft.textStyle != nil else { return draft.bounds }
            return ReaderPDFAnnotations.inlineTextBounds(for: draft.contents, style: style, anchor: draft.bounds,
                                                         in: page.bounds(for: .cropBox),
                                                         resizeWidth: draft.isInlineNote && draft.bounds.width <= 24)
        }
        let displayed = previewBounds ?? renderedMarks[mark.id]?.bounds ?? mark.bounds
        let outline = previewBounds.map { annotationFrame($0, on: page) } ?? frame
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(.rect)
                .overlay { Rectangle().strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
                .frame(width: outline.width, height: outline.height)
                .gesture(ipadShapeGesture(.textMove, markID: mark.id, page: page)
                    .exclusively(before: TapGesture().onEnded { _ in startInlineTextEdit(mark, replacing: true) }))
                .onLongPressGesture { presentIPadAnnotationMenu(mark, on: page) }
                .accessibilityLabel(mark.contents)
                .accessibilityAction(named: Text("Edit Annotation Text")) { startInlineTextEdit(mark, replacing: true) }
                .accessibilityAction(named: Text("Annotation Actions")) { presentIPadAnnotationMenu(mark, on: page) }
                .position(x: outline.midX, y: outline.midY)
            ForEach([true, false], id: \.self) { fromMinimum in
                let point = style.rotation.isMultiple(of: 180)
                    ? CGPoint(x: fromMinimum ? displayed.minX : displayed.maxX, y: displayed.midY)
                    : CGPoint(x: displayed.midX, y: fromMinimum ? displayed.minY : displayed.maxY)
                ipadShapeHandle(.textWidth(fromMinimum: fromMinimum), at: point, mark: mark, page: page)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func ipadProperty<Value>(_ mark: ReaderPDFMark, read: @escaping (ReaderPDFMark) -> Value,
                                    change: @escaping (ReaderPDFMark, Value) -> ReaderPDFPropertyChange) -> Binding<Value> {
        Binding(get: { read(ipadAnnotationPropertyDraft ?? mark) }, set: { value in
            guard let current = ipadAnnotationPropertyDraft, current.id == mark.id,
                  canAnnotate, !revisionIsBusy else { return }
            let edit = change(current, value)
            let updated = edit.applying(to: current)
            guard updated.hasValidGeometry, updated != current else { return }
            ipadAnnotationPropertyDraft = updated
            queueAnnotationStyle(edit, for: mark.id)
        })
    }

    private func ipadAnnotationProperties(_ mark: ReaderPDFMark, on page: PDFPage) -> some View {
        let draft = ipadAnnotationPropertyDraft ?? mark
        let title: LocalizedStringKey = draft.isHandwrittenSignature ? "Signature" : draft.kind.isShape ? "Shapes"
            : draft.kind == .ink ? "Pen" : draft.kind.isTextMarkup ? "Color" : LocalizedStringKey(draft.kind.name)
        return ipadPropertiesPopover(title) { showsIPadAnnotationProperties = false } content: {
            ipadAnnotationPropertyControls(draft, on: page)
        }
        .disabled(!canAnnotate || revisionIsBusy)
        .accessibilityIdentifier("ReaderIPadPDFAnnotationProperties")
    }

    private func ipadPropertiesPopover<Content: View>(_ title: LocalizedStringKey, dismiss: @escaping () -> Void,
                                                        @ViewBuilder content: () -> Content) -> some View {
        let body = VStack(alignment: .leading, spacing: 14) {
            placementHeader(title, dismiss: dismiss)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            body.fixedSize(horizontal: false, vertical: true)
            ScrollView { body }
        }
        .frame(width: 310)
        .frame(maxHeight: max(180, min(520, pdfView.bounds.height * 0.72)))
    }

    @ViewBuilder
    private func ipadAnnotationPropertyControls(_ mark: ReaderPDFMark, on page: PDFPage) -> some View {
        if mark.isHandwrittenSignature {
            let black = ReaderPDFAnnotationStyle.Color(red: 0, green: 0, blue: 0, alpha: 1)
            let color = ipadProperty(mark, read: { $0.signatureColor ?? $0.penStyle?.color ?? $0.stamp?.color },
                                     change: { _, color in .signatureColor(color ?? black) })
            ReaderPDFAnnotationThumbnail(mark: mark, page: page, authored: authoredStamps[mark.id])
            ReaderPDFColorChoices(role: .signature, title: "Color", selection: color, defaultColor: .black,
                                  presets: [.purple, .blue, .black])
        } else if mark.kind.isShape {
            ipadShapeProperties(mark)
        } else if mark.kind.isTextMarkup {
            let color = ipadProperty(mark, read: { $0.markupColor ?? ReaderPDFAnnotations.previewStyleColor(for: $0) },
                                     change: { .markup($0.kind, $1) })
            markupControls(mark.kind, color: color)
            if markupColorKey(mark.kind) == .squiggly {
                let kind = ipadProperty(mark, read: \.kind, change: { _, kind in .markup(kind, color.wrappedValue) })
                Picker("Style", selection: kind) {
                    Text("Straight underline").tag(ReaderPDFMark.Kind.underline)
                    Text("Wavy underline").tag(ReaderPDFMark.Kind.squiggly)
                }
                .pickerStyle(.segmented)
            }
        } else if mark.kind == .ink {
            let pen = ipadProperty(mark, read: { item in
                item.penStyle ?? ReaderPDFPenStyle(width: min(24, max(0.5, item.nativeStyle?.lineWidth ?? 2)),
                    color: ReaderPDFAnnotations.previewStyleColor(for: item))
            }, change: { _, style in .pen(style) })
            penControls(pen)
        } else if mark.kind == .stamp {
            ReaderPDFAnnotationThumbnail(mark: mark, page: page, authored: authoredStamps[mark.id])
            HStack {
                Button("Rotate Left", systemImage: "rotate.left") { rotateIPadStamp(mark, on: page, by: 90) }
                Button("Rotate Right", systemImage: "rotate.right") { rotateIPadStamp(mark, on: page, by: -90) }
            }
            .disabled(writingMarks)
        } else if mark.isStickyNote {
            let style = ipadProperty(mark, read: \.effectiveNoteStyle, change: { _, style in .note(style) })
            noteControls(style)
        } else {
            let style = ipadProperty(mark, read: inlineAnnotationStyle, change: { item, style in
                if let callout = item.callout { .callout(callout, style) } else { .text(style) }
            })
            if let geometry = mark.callout {
                let callout = ipadProperty(mark, read: { $0.callout ?? geometry },
                                           change: { _, callout in .callout(callout, style.wrappedValue) })
                calloutControls(callout, style: style)
            } else {
                ReaderPDFTextProperties(style: style)
            }
        }
    }

    private func ipadShapeProperties(_ mark: ReaderPDFMark) -> some View {
        let style = ipadProperty(mark, read: { ReaderPDFShapeDrawing.style(for: $0,
            stroke: ReaderPDFAnnotations.previewStyleColor(for: $0)) }, change: { item, value in
            var style = value
            style.cloud = style.line == .scalloped ? style.cloud ?? .init() : nil
            return .shape(item.kind, style)
        })
        let kind = ipadProperty(mark, read: \.kind, change: { _, kind in .shape(kind, style.wrappedValue) })
        let closed = mark.kind != .arrow && mark.vertexShape?.closed != false
        let tool: ReaderPDFDrawingTool = switch mark.kind {
        case .arrow:
            switch style.wrappedValue.ends {
            case .none: .line
            case .arrow: .arrow
            case .doubleArrow: .doubleArrow
            }
        case .ellipse: .ellipse
        default:
            if mark.vertexShape?.isFreeformCloud == true { .freeformCloud }
            else if mark.vertexShape?.closed == true { .polygon }
            else if mark.vertexShape != nil { .polyline }
            else { style.wrappedValue.cloud != nil ? .cloud : .rectangle }
        }
        return Group {
            shapePreview(tool, style: style.wrappedValue)
            if mark.kind == .arrow {
                Picker("Arrowheads", selection: style.ends) {
                    Text("None").tag(ReaderPDFShapeStyle.Ends.none)
                    Text("Arrow").tag(ReaderPDFShapeStyle.Ends.arrow)
                    Text("Double Arrow").tag(ReaderPDFShapeStyle.Ends.doubleArrow)
                }
                .pickerStyle(.segmented)
            } else if mark.vertexShape == nil && !tool.isCloud {
                Picker("Shape", selection: kind) {
                    Label("Rectangle", systemImage: "rectangle").tag(ReaderPDFMark.Kind.rectangle)
                    Label("Oval", systemImage: "oval").tag(ReaderPDFMark.Kind.ellipse)
                }
                .pickerStyle(.segmented)
            }
            shapeControls(tool, style: style, closed: closed)
        }
    }

    private func rotateIPadStamp(_ mark: ReaderPDFMark, on page: PDFPage, by degrees: Int) {
        guard !writingMarks, let original = marks.first(where: { $0.id == mark.id }),
              let rotated = ReaderPDFAnnotations.rotatingStamp(original, by: degrees, on: page) else { return }
        ipadAnnotationPropertyDraft = rotated
        persist([rotated], replacing: original)
    }

    private func ipadShapeHandles(_ mark: ReaderPDFMark, on page: PDFPage, frame storedFrame: CGRect,
                                  preview updated: ReaderPDFMark?) -> some View {
        let preview = updated ?? mark
        let frame = updated == nil ? storedFrame : annotationFrame(ReaderPDFAnnotations.drawingBounds(for: preview), on: page)
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(.rect)
                .overlay { Rectangle().strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
                .frame(width: frame.width, height: frame.height)
                .gesture(ipadShapeGesture(.move, markID: mark.id, page: page))
                .onTapGesture {
                    if mark.callout != nil { startInlineTextEdit(mark, replacing: true) }
                    else if isIPadAnnotationMenuEnabled { presentIPadAnnotationMenu(mark, on: page) }
                }
                .onLongPressGesture {
                    if isIPadAnnotationMenuEnabled, mark.callout != nil { presentIPadAnnotationMenu(mark, on: page) }
                }
                .accessibilityLabel("Move Annotation")
                .position(x: frame.midX, y: frame.midY)
            if let callout = preview.callout {
                ipadShapeHandle(.endpoint(0), at: callout.tip, mark: mark, page: page)
                ipadShapeHandle(.endpoint(1), at: callout.knee, mark: mark, page: page)
                ipadShapeHandle(.calloutWidth(fromMinimum: true),
                                at: CGPoint(x: preview.bounds.minX, y: preview.bounds.midY), mark: mark, page: page)
                ipadShapeHandle(.calloutWidth(fromMinimum: false),
                                at: CGPoint(x: preview.bounds.maxX, y: preview.bounds.midY), mark: mark, page: page)
            } else if let endpoints = preview.vertexShape?.points ?? (preview.kind == .arrow ? preview.paths?.first : nil) {
                ForEach(endpoints.indices, id: \.self) { index in
                    ipadShapeHandle(.endpoint(index), at: endpoints[index], mark: mark, page: page)
                }
            } else {
                ForEach([0, 1, 2, 3, 5, 6, 7, 8], id: \.self) { index in
                    let x = index % 3 - 1, y = index / 3 - 1
                    let dx = CGFloat(x) * preview.bounds.width / 2, dy = CGFloat(y) * preview.bounds.height / 2
                    let point = CGPoint(x: preview.bounds.midX + dx, y: preview.bounds.midY + dy)
                    ipadShapeHandle(.edge(horizontal: x, vertical: y), at: point, mark: mark, page: page)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func ipadShapeHandle(_ handle: IPadShapeHandle, at point: CGPoint,
                                 mark: ReaderPDFMark, page: PDFPage) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(.background)
            .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(Color.accentColor, lineWidth: 1.5) }
            .frame(width: 12, height: 12)
            .frame(width: 32, height: 32)
            .contentShape(.rect)
            .highPriorityGesture(ipadShapeGesture(handle, markID: mark.id, page: page))
            .accessibilityLabel("Resize Annotation")
            .position(pdfView.convert(point, from: page))
    }

    private func ipadShapeGesture(_ handle: IPadShapeHandle, markID: String, page: PDFPage) -> some Gesture {
        func drag(_ value: DragGesture.Value) -> IPadAnnotationDrag {
            IPadAnnotationDrag(markID: markID, page: page, handle: handle,
                               start: pdfView.convert(value.startLocation, to: page),
                               end: pdfView.convert(value.location, to: page))
        }

        return DragGesture(minimumDistance: 2, coordinateSpace: .named("ReaderPDFEditingSurface"))
            .updating($ipadAnnotationDrag) { value, preview, _ in preview = drag(value) }
            .onEnded { value in
                guard canAnnotate, !revisionIsBusy, page.document === document else { return }
                let movement = drag(value)
                if writingMarks { queuedIPadAnnotationDrags.append(movement) }
                else { commitIPadAnnotationDrag(movement) }
            }
    }

    private func ipadAnnotationDragPreview(for markID: String) -> ReaderPDFMark? {
        guard pendingGeometryEdit?.before?.id != markID else { return nil }
        if let drag = ipadAnnotationDrag, drag.markID == markID {
            return ipadAnnotationDragEdit(drag)?.after
        }
        return queuedIPadAnnotationDrags.last(where: { $0.markID == markID })
            .flatMap { ipadAnnotationDragEdit($0)?.after }
    }

    private func showIPadAnnotationDragPreview(_ preview: ReaderPDFMark?, id: String, on page: PDFPage) {
        if preview != nil { pdfView.dismissAnnotationActions() }
        guard let original = renderedMarks[id], original.page === page else { return }
        let moving = preview.flatMap { draft -> PDFAnnotation? in
            guard original.type == "Stamp" else { return authoredAnnotation(for: draft, on: page) }
            let stamp = pdfView.artwork.preview(for: original) ?? original.copy() as? PDFAnnotation
            stamp?.bounds = ReaderPDFAnnotations.drawingBounds(for: draft)
            return stamp
        }
        pdfView.artwork.previewDrawing(original, as: moving)
    }

    private func commitIPadAnnotationDrag(_ drag: IPadAnnotationDrag) {
        guard canAnnotate, !revisionIsBusy, let edit = ipadAnnotationDragEdit(drag) else { return }
        let pendingStyle = pendingAnnotationStyles.removeValue(forKey: drag.markID)
        commitMarkEdits([edit], onFailure: { [self] in
            guard drag.page.document === document, pendingAnnotationStyles[drag.markID] == nil else { return }
            pendingAnnotationStyles[drag.markID] = pendingStyle
        })
    }

    private func ipadAnnotationDragEdit(_ drag: IPadAnnotationDrag) -> ReaderPDFMarkEdit? {
        guard drag.page.document === document, let stored = marks.first(where: { $0.id == drag.markID }),
              let annotation = renderedMarks[stored.id], annotation.page === drag.page else { return nil }
        let mark = previewingAnnotationStyle(stored)
        guard let moved = movedIPadAnnotation(mark, drag: drag, displayed: annotation.bounds),
              moved != mark, moved.hasValidGeometry else { return nil }
        return ReaderPDFMarkEdit(before: stored, after: moved)
    }

    private func movedIPadAnnotation(_ mark: ReaderPDFMark, drag: IPadAnnotationDrag,
                                     displayed: CGRect) -> ReaderPDFMark? {
        let (start, end) = (drag.start, drag.end)
        let crop = drag.page.bounds(for: .cropBox)
        let bounds = mark.stamp?.image == nil ? mark.bounds : displayed
        switch drag.handle {
        case .move:
            return ReaderPDFAnnotations.movingDrawing(mark, from: start, to: end, in: crop)
        case .endpoint(let index):
            return ReaderPDFAnnotations.movingDrawingEndpoint(mark, at: index,
                by: CGSize(width: end.x - start.x, height: end.y - start.y), in: crop)
        case .calloutWidth(let fromMinimum):
            return ReaderPDFAnnotations.resizingCallout(mark, by: end.x - start.x, fromMinimum: fromMinimum, in: crop)
        case .textMove:
            let moved = ReaderPDFAnnotations.movedNoteBounds(displayed, from: start, to: end, in: crop)
            guard moved != displayed else { return nil }
            var updated = mark
            updated.bounds = updated.bounds.offsetBy(dx: moved.minX - displayed.minX,
                                                     dy: moved.minY - displayed.minY)
            return updated.hasValidGeometry ? updated : nil
        case .textWidth(let fromMinimum):
            var updated = mark
            let style = inlineAnnotationStyle(updated)
            let sideways = !style.rotation.isMultiple(of: 180)
            let movement = sideways ? end.y - start.y : end.x - start.x
            let resized = ReaderPDFAnnotations.resizedTextBounds(
                displayed, on: crop, outwardBy: fromMinimum ? -movement : movement,
                sideways: sideways, fromMinimum: fromMinimum)
            guard resized != displayed else { return nil }
            updated.textStyle = style
            updated.bounds = ReaderPDFAnnotations.textResizeAnchor(resized, sideways: sideways)
            return updated.hasValidGeometry ? updated : nil
        case .edge(let horizontal, let vertical):
            let dx = end.x - start.x
            let dy = end.y - start.y
            let minX = horizontal < 0 ? max(crop.minX, min(bounds.maxX - 4, bounds.minX + dx)) : bounds.minX
            let maxX = horizontal > 0 ? min(crop.maxX, max(bounds.minX + 4, bounds.maxX + dx)) : bounds.maxX
            let minY = vertical < 0 ? max(crop.minY, min(bounds.maxY - 4, bounds.minY + dy)) : bounds.minY
            let maxY = vertical > 0 ? min(crop.maxY, max(bounds.minY + 4, bounds.maxY + dy)) : bounds.maxY
            let proposed = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            let resized = mark.stamp?.image == nil ? proposed : ReaderPDFAnnotations.resizedImageStampBounds(
                bounds, proposed: proposed, on: crop, horizontal: horizontal, vertical: vertical)
            return ReaderPDFAnnotations.transformingDrawing(mark, to: resized)
        }
    }

    private func pencilStroke(_ paths: [[CGPoint]], on page: PDFPage) {
        guard drawTool == .pencil, canAnnotate, let document, page.document === document else { return }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return }
        let crop = page.bounds(for: .cropBox)
        let style = ipadResolvedPenStyle
        let marks = paths.compactMap { path -> ReaderPDFMark? in
            guard let ink = ReaderPDFStrokeGeometry.ink([path], in: crop, padding: style.width / 2 + 1) else { return nil }
            let mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                                     bounds: ink.bounds, kind: .ink, contents: "", color: drawColor,
                                     paths: ink.paths, penStyle: style)
            return mark.hasValidGeometry ? mark : nil
        }
        persist(marks)
    }
    #endif

    private func submitDrawing() {
        defer { clearDrawingSamples() }
        guard canAnnotate, let drawTool, let drawingPage,
              let index = pageOrder.indices[drawingPage], let page = document?.page(at: index),
              let start = drawingSamples.first, let end = drawingSamples.last else { return }
        let crop = page.bounds(for: .cropBox)
        let viewBounds = rectangle(from: start, to: end)
        #if os(macOS)
        if (drawTool.kind.isShape || drawTool == .freehand), max(viewBounds.width, viewBounds.height) < 4,
           let mark = annotation(at: viewPoint(end)) {
            editAnnotationProperties(mark, noteAnchor: end)
            return
        }
        #endif
        let pageBounds = pdfView.convert(rectangle(from: viewPoint(start), to: viewPoint(end)), to: page)
        let paths: [[CGPoint]]?
        let bounds: CGRect
        switch drawTool {
        case .pencil:
            return
        case .freehand, .line, .arrow, .doubleArrow:
            let rawPaths: [[CGPoint]]
            switch drawTool {
            case .freehand: rawPaths = [drawingSamples.map { pdfView.convert(viewPoint($0), to: page) }]
            case .line, .arrow, .doubleArrow:
                rawPaths = [[pdfView.convert(viewPoint(start), to: page), pdfView.convert(viewPoint(end), to: page)]]
            default: return
            }
            let padding: CGFloat = switch drawTool {
            case .line, .arrow, .doubleArrow: max(10, (activeShapeStyle(for: drawTool)?.width ?? 2) * 2)
            case .freehand: max(3, (activePenStyle?.width ?? 0) / 2 + 1)
            default: 3
            }
            guard let ink = ReaderPDFStrokeGeometry.ink(rawPaths, in: crop, padding: padding) else { return }
            bounds = ink.bounds
            paths = ink.paths
        case .rectangle, .ellipse, .cloud:
            bounds = pageBounds.intersection(crop)
            guard bounds.width >= 4, bounds.height >= 4 else { return }
            paths = nil
        case .polyline, .polygon, .freeformCloud:
            return
        case .textBox, .callout:
            let drawn = pageBounds.intersection(crop)
            if drawn.width >= 16 && drawn.height >= 14 {
                bounds = drawn
            } else {
                #if os(macOS)
                let point = pdfView.convert(viewPoint(start), to: page)
                bounds = ReaderPDFAnnotations.textPlacement(at: point, in: crop)
                #else
                return
                #endif
            }
            paths = nil
        }
        var mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: drawingPage, bounds: bounds,
                                 kind: drawTool.kind, contents: "", color: drawColor,
                                 paths: paths,
                                 shapeStyle: activeShapeStyle(for: drawTool),
                                 penStyle: drawTool == .freehand ? activePenStyle : nil)
        #if os(iOS)
        if isIPadAnnotationMenuEnabled, drawTool == .textBox { mark.textStyle = textStyle }
        #endif
        if drawTool == .callout {
            #if os(macOS)
            mark.callout = ReaderPDFAnnotations.positionCallout(calloutDefaults, around: bounds, in: crop)
            mark.textStyle = textStyle
            #else
            let geometry = isIPadAnnotationMenuEnabled ? calloutDefaults : .init(tip: .zero, knee: .zero, attachment: .zero)
            mark.callout = ReaderPDFAnnotations.positionCallout(geometry, around: bounds, in: crop)
            mark.textStyle = isIPadAnnotationMenuEnabled ? calloutTextDefaults : ReaderPDFTextStyle()
            #endif
        }
        guard mark.hasValidGeometry else { return }
        if drawTool == .textBox || drawTool == .callout {
            endDrawing()
            #if os(macOS)
            if drawTool == .textBox, let existing = annotation(at: viewPoint(start)), existing.kind == .textBox || existing.isInlineNote,
               max(viewBounds.width, viewBounds.height) < 4 {
                startInlineTextEdit(existing, replacing: true)
            } else {
                startInlineTextEdit(mark, replacing: false)
            }
            #else
            startInlineTextEdit(mark, replacing: false)
            #endif
        } else {
            #if os(iOS)
            if drawTool != .freehand && (!isIPadAnnotationMenuEnabled || !drawTool.kind.isShape) { endDrawing() }
            #endif
            persist([mark])
        }
    }

    private func markRecognizedWord(_ kind: ReaderPDFMark.Kind, overrideColor: ReaderPDFAnnotationStyle.Color?) {
        guard canAnnotate, !writingMarks, let active = pdfView.selectedOCRText else { return }
        let marks = textMarks(kind, color: overrideColor ?? selectedMarkupColor(for: kind), recognized: active)
        guard !marks.isEmpty else { return }
        pdfView.clearOCRSelection()
        persist(marks)
    }

    private func addMark(_ kind: ReaderPDFMark.Kind, overrideColor: ReaderPDFAnnotationStyle.Color? = nil) {
        if kind != .note, pdfView.selectedOCRText != nil {
            markRecognizedWord(kind, overrideColor: overrideColor)
            return
        }
        guard document != nil, canAnnotate else { return }
        endDrawing()
        if kind == .note {
            textBoxDraft = nil
            noteToEdit = nil
            noteText = ""
            showingNote = true
            #if os(macOS)
            shapeTool = nil
            showsPenProperties = false
            erasingInk = false
            markupTool = nil
            styledMarkID = nil
            showsTextProperties = true
            placingNote = false
            showsNoteProperties = false
            stickyNoteDraft = nil
            stickyNoteAnchor = nil
            #endif
            return
        }
        guard let selection = pdfView.currentSelection else { return }
        persist(textMarks(kind, color: overrideColor ?? selectedMarkupColor(for: kind), selection: selection))
        pdfView.clearSelection()
    }

    private func textMarks(_ kind: ReaderPDFMark.Kind, color: ReaderPDFAnnotationStyle.Color?,
                           selection: PDFSelection? = nil, recognized: ReaderPDFOCRSelection? = nil) -> [ReaderPDFMark] {
        guard let document else { return [] }
        if let recognized {
            return recognized.fragments.flatMap { fragment -> [ReaderPDFMark] in
                let index = fragment.page
                guard pageIDs.indices.contains(index), let page = document.page(at: index) else { return [] }
                let crop = page.bounds(for: .cropBox)
                return zip(fragment.regions, fragment.excerpts).map { rect, excerpt in
                    ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                                  bounds: rect.intersection(crop), kind: kind, contents: String(excerpt.prefix(4_000)),
                                  markupColor: color)
                }.filter(\.hasValidGeometry)
            }
        }
        guard let selection else { return [] }
        return selection.selectionsByLine().flatMap { line in
            line.pages.compactMap { page -> ReaderPDFMark? in
                let bounds = line.bounds(for: page)
                let index = document.index(for: page)
                guard pageIDs.indices.contains(index), !bounds.isNull, !bounds.isEmpty else { return nil }
                return ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds, kind: kind,
                                     contents: String((line.string ?? "").prefix(4_000)),
                                     markupColor: color)
            }
        }
    }

    private func addNoteAtSelection() {
        guard canAnnotate, !writingMarks, !revisionIsBusy, let document else { return }
        let page: PDFPage
        let region: CGRect
        if let fragment = pdfView.selectedOCRText?.fragments.first,
           let target = document.page(at: fragment.page), let bounds = fragment.regions.first {
            page = target
            region = bounds
        } else if let selection = pdfView.currentSelection,
                  let line = selection.selectionsByLine().first, let target = line.pages.first {
            page = target
            region = line.bounds(for: page)
        } else { return }
        let index = document.index(for: page)
        let crop = page.bounds(for: .cropBox)
        guard pageIDs.indices.contains(index), !region.isEmpty, crop.width >= 20, crop.height >= 20 else { return }
        let x = max(crop.minX, min(crop.maxX - 20, region.minX - 20))
        let y = max(crop.minY, min(crop.maxY - 20, region.midY - 10))
        noteToEdit = nil
        textBoxDraft = nil
        noteText = ""
        positionedNote = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                                       bounds: CGRect(x: x, y: y, width: 20, height: 20),
                                       kind: .note, contents: "", noteStyle: noteStyle)
        pdfView.clearSelection()
        pdfView.clearOCRSelection()
        showingNote = true
    }

    private func changeMarkupColor(_ color: ReaderPDFAnnotations.MarkupColor, id: String, fingerprint: String) {
        guard documentFingerprint == fingerprint, canAnnotate, !writingMarks, !revisionIsBusy,
              let current = marks.first(where: { $0.id == id }), current.kind.isTextMarkup else { return }
        #if os(macOS)
        pendingAnnotationStyles.removeValue(forKey: id)
        #endif
        let updated = color.applying(to: current)
        if updated != current { persist([updated], replacing: current) }
    }

    #if os(iOS)
    private func markupColorAction(at location: CGPoint) -> ((ReaderPDFAnnotations.MarkupColor) -> Void)? {
        guard isTabActive, canAnnotate, !writingMarks, !revisionIsBusy,
              let page = pdfView.page(for: location, nearest: false) else { return nil }
        let point = pdfView.convert(location, to: page)
        guard let mark = marks.last(where: { mark in
            guard let annotation = renderedMarks[mark.id], annotation.page === page, annotation.shouldDisplay || pdfView.artwork.preview(for: annotation) != nil else { return false }
            return ReaderPDFAnnotations.contains(point, in: mark, bounds: annotation.bounds,
                                                 tolerance: 3 / max(pdfView.scaleFactor, 0.01))
        }), mark.kind.isTextMarkup else { return nil }
        let fingerprint = documentFingerprint
        return { changeMarkupColor($0, id: mark.id, fingerprint: fingerprint) }
    }
    #endif

    private func saveNote() {
        let text = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { noteToEdit = nil; positionedNote = nil }
        guard canAnnotate, !text.isEmpty else { return }
        let contents = String(text.prefix(4_000))
        if let original = noteToEdit {
            var note = original
            note.contents = contents
            #if os(iOS)
            if note.isStickyNote {
                if noteText == original.contents { note.contents = original.contents }
                note.fontSize = original.fontSize
                if placingNote && noteStyle != original.effectiveNoteStyle { note.noteStyle = noteStyle }
                guard note != original else { return }
            }
            #endif
            persist([note], replacing: original)
        } else if var draft = positionedNote {
            draft.contents = contents
            persist([draft])
        } else {
            guard let page = pdfView.readingCurrentPage, let document else { return }
            let pageBounds = page.bounds(for: .cropBox)
            let selection = pdfView.currentSelection?.bounds(for: page)
            let x = selection.flatMap { $0.isEmpty ? nil : $0.minX } ?? pageBounds.midX - 12
            let y = selection.flatMap { $0.isEmpty ? nil : $0.minY - 4 } ?? pageBounds.midY + 12
            let noteBounds = CGRect(x: x, y: y - 24, width: 24, height: 24)
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { return }
            let note = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                                     bounds: noteBounds, kind: .note, contents: contents)
            persist([note])
            pdfView.clearSelection()
            pdfView.clearOCRSelection()
        }
    }

    private func selectedMarkupColor(for kind: ReaderPDFMark.Kind) -> ReaderPDFAnnotationStyle.Color? {
        #if os(macOS)
        if markupTool == kind, styledMarkID == nil { return markupColor }
        return markupColors[markupColorKey(kind)]
        #else
        return markupColors[markupColorKey(kind)]
        #endif
    }

    #if os(macOS)
    private var markupColorBinding: Binding<ReaderPDFAnnotationStyle.Color?> {
        Binding(get: { markupColor }, set: { color in
            guard markupColor != color else { return }
            markupColor = color
            guard let markupTool else { return }
            if styledMarkID == nil {
                markupColors[markupColorKey(markupTool)] = color
            } else {
                queueAnnotationStyle(.markup(markupTool, color))
            }
        })
    }

    private func changeShapeStyle(_ requested: ReaderPDFShapeStyle) {
        var style = requested
        if shapeTool?.isCloud == true { style.line = .scalloped }
        if style.line == .scalloped {
            if style.cloud == nil { style.cloud = .init() }
        } else { style.cloud = nil }
        guard style.isValid, style != shapeStyle else { return }
        shapeStyle = style
        if let shapeTool { queueAnnotationStyle(.shape(shapeTool.kind, style)) }
    }

    private func changePenStyle(_ style: ReaderPDFPenStyle) {
        guard style.isValid, style != penStyle else { return }
        penStyle = style
        queueAnnotationStyle(.pen(style))
    }

    private func changeTextStyle(_ style: ReaderPDFTextStyle) {
        guard style.isValid, style != textStyle else { return }
        textStyle = style
        if styledMarkID == nil && (drawTool == .callout || textBoxDraft?.callout != nil) { calloutTextDefaults = style }
        if textBoxDraft?.callout != nil {
            refreshSelectedAnnotationFrame()
        } else if textBoxDraft == nil {
            if let callout = selectedCallout, styledMarkID != nil { queueAnnotationStyle(.callout(callout, style)) }
            else { queueAnnotationStyle(.text(style)) }
        }
    }

    private func queueAnnotationStyle(_ change: ReaderPDFPropertyChange) {
        if let styledMarkID { queueAnnotationStyle(change, for: styledMarkID) }
    }
    #endif

    private func previewingAnnotationStyle(_ stored: ReaderPDFMark) -> ReaderPDFMark {
        let mark = pendingGeometryEdit?.geometryPreview(for: stored) ?? stored
        guard let change = pendingAnnotationStyles[mark.id] ?? savingAnnotationStyles[mark.id] else { return mark }
        var updated = change.applying(to: mark)
        if updated.callout != nil, let page = annotationPage(for: mark) {
            ReaderPDFAnnotations.fitCalloutText(&updated, in: page.bounds(for: .cropBox))
        }
        return updated
    }

    private func queueAnnotationStyle(_ change: ReaderPDFPropertyChange, for id: String) {
        guard let mark = marks.first(where: { $0.id == id }) else { return }
        let updated = change.applying(to: mark)
        guard updated.hasValidGeometry else { return }
        pendingAnnotationStyles[mark.id] = updated == mark && !writingMarks ? nil : change
        refreshRenderedAnnotation(mark.id)
        #if os(macOS)
        refreshSelectedAnnotationFrame()
        #else
        refreshIPadAnnotationFrame()
        #endif
        annotationStyleWrite?.cancel()
        annotationStyleWrite = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(160)) }
            catch { return }
            flushAnnotationStyles()
        }
    }

    private func refreshRenderedAnnotation(_ id: String, keepingLanding: Bool = false) {
        guard let stored = marks.first(where: { $0.id == id }), let page = annotationPage(for: stored) else { return }
        let mark = previewingAnnotationStyle(stored)
        guard let replacement = authoredAnnotation(for: mark, on: page) else { return }
        let holdsLanding = keepingLanding && replacement.shouldDisplay && pdfView.visiblePages.contains { $0 === page }
        if holdsLanding {
            #if os(iOS)
            if replacement.type == "Stamp", let current = renderedMarks[id], stored.stamp == mark.stamp,
               stored.signatureAppearance == mark.signatureAppearance, stored.signatureColor == mark.signatureColor {
                pdfView.artwork.retainStampPixels(from: current, for: replacement)
            }
            #endif
            pdfView.holdAnnotationLanding(replacement, on: page)
        }
        if let current = renderedMarks[id] {
            #if os(macOS)
            pdfView.forgetScreenAnnotation(current)
            #else
            pdfView.artwork.remove(current)
            #endif
            current.page?.removeAnnotation(current)
        }
        attachRenderedAnnotation(replacement, for: mark, to: page)
        #if os(macOS)
        applyAnnotationStacking()
        #endif
        pdfView.annotationsChanged(on: page)
        if holdsLanding { pdfView.releaseAnnotationLandingAfterPresentation(replacement) }
        #if os(macOS)
        pdfView.updateAnnotationSurface()
        #endif
    }

    private func flushAnnotationStyles() {
        annotationStyleWrite?.cancel()
        annotationStyleWrite = nil
        guard canAnnotate, !writingMarks, !pendingAnnotationStyles.isEmpty else { return }
        let editingID = textBoxDraft?.id
        let edits = marks.compactMap { mark -> ReaderPDFMarkEdit? in
            guard mark.id != editingID else { return nil }
            let updated = previewingAnnotationStyle(mark)
            guard updated != mark, updated.hasValidGeometry else { return nil }
            return ReaderPDFMarkEdit(before: mark, after: updated)
        }
        let savingIDs = Set(edits.compactMap { $0.before?.id })
        savingAnnotationStyles = pendingAnnotationStyles.filter { savingIDs.contains($0.key) }
        pendingAnnotationStyles = pendingAnnotationStyles.filter { $0.key == editingID }
        commitMarkEdits(edits)
    }

    private func persist(_ changes: [ReaderPDFMark], replacing original: ReaderPDFMark? = nil) {
        commitMarkEdits(changes.map { ReaderPDFMarkEdit(before: original, after: $0) })
    }

    private func commitMarkEdits(_ changes: [ReaderPDFMarkEdit], historyDirection: Bool? = nil,
                                 onFailure: (() -> Void)? = nil, onSaved: (() -> Void)? = nil) {
        guard canAnnotate, !changes.isEmpty else { return }
        let edits = changes.map { edit in
            guard historyDirection == nil, edit.before == nil, var mark = edit.after,
                  mark.nativeOriginID == nil, mark.author == nil else { return edit }
            #if os(macOS)
            let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
            mark.author = !name.isEmpty && name.utf8.count <= 512 ? name : nil
            #endif
            return ReaderPDFMarkEdit(before: nil, after: mark)
        }
        if writingMarks {
            if edits.allSatisfy({ $0.before == nil }) { queuedMarkAdds.append(edits) }
            return
        }
        writingMarks = true
        // Present the landing position immediately while the persisted model
        // still holds the original geometry for conflict detection and rollback.
        if edits.count == 1, let before = edits[0].before, renderedMarks[before.id] != nil,
           edits[0].geometryPreview(for: before) != nil {
            pendingGeometryEdit = edits[0]
            refreshRenderedAnnotation(before.id, keepingLanding: true)
            #if os(macOS)
            refreshSelectedAnnotationFrame()
            #else
            refreshIPadAnnotationFrame()
            #endif
        }
        Task {
            defer {
                pendingGeometryEdit = nil
                savingAnnotationStyles.removeAll()
                #if os(macOS)
                pdfView.removePendingTextMarkup(edits.compactMap { $0.before == nil ? $0.after?.id : nil })
                #endif
                writingMarks = false
                if !queuedNoteEdits.isEmpty {
                    commitMarkEdits(queuedNoteEdits.removeFirst())
                }
                if !writingMarks, !queuedMarkAdds.isEmpty {
                    let next = queuedMarkAdds.removeFirst()
                    commitMarkEdits(next)
                }
                #if os(iOS)
                while !writingMarks, !queuedIPadAnnotationDrags.isEmpty {
                    commitIPadAnnotationDrag(queuedIPadAnnotationDrags.removeFirst())
                }
                #endif
                flushAnnotationStyles()
            }
            do {
                try await library.applyPDFMarkEdits(edits, for: book.id, expectedGeneration: book.generation.number)
                if let historyDirection {
                    let original = historyDirection ? edits.reversed().map(\.inverse) : edits
                    editHistory.complete(undoing: historyDirection, reverse: .annotationDeletion(original))
                } else if edits.contains(where: { $0.after == nil }) {
                    editHistory.record(.annotationDeletion(edits))
                } else {
                    editHistory.discardRedo(for: edits)
                }
                await loadMarks()
                let editedPages = Set(edits.flatMap { edit in
                    [edit.before, edit.after].compactMap { mark in
                        mark.flatMap { annotationPage(for: $0) }
                    }
                })
                for page in editedPages { pdfView.annotationsChanged(on: page) }
                announceMarks()
                onSaved?()
            } catch {
                pendingGeometryEdit = nil
                savingAnnotationStyles.removeAll()
                if case ReaderFailure.pdfMarkChanged = error {
                    await loadMarks()
                }
                onFailure?()
                for edit in edits {
                    if let mark = edit.before { refreshRenderedAnnotation(mark.id) }
                }
                #if os(macOS)
                updateSelectedAnnotationProperties()
                refreshSelectedAnnotationFrame()
                #else
                if let id = selectedIPadAnnotationID, let mark = marks.first(where: { $0.id == id }) {
                    ipadAnnotationPropertyDraft = previewingAnnotationStyle(mark)
                }
                refreshIPadAnnotationFrame()
                #endif
                operationError = error.localizedDescription
            }
        }
    }

    private func announceMarks() {
        #if os(macOS)
        pdfChangeNumber &+= 1
        #endif
        NotificationCenter.default.post(name: .readerPDFMarksChanged, object: book.id)
        if !library.opensExternalFile { ReaderCloudController.shared.requestSync() }
    }

    @discardableResult
    private func loadMarks() async -> Bool {
        if readOnly { return document != nil }
        guard let document, !document.isEncrypted else { return false }
        let load = UUID()
        annotationLoad = load
        let manifest = (revision?.embeddedAnnotations ?? []).filter { snapshotAnnotations[$0.id] != nil }
        do {
            let presentation = try await library.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
            guard self.document === document, annotationLoad == load, !Task.isCancelled else { return false }
            committedWhileWaiting = presentation.committedWhileWaiting.filter { !originalReviewReplies.contains($0.id) }
            let incomingMarks = presentation.marks.filter { !originalReviewReplies.contains($0.id) }
            let snapshotsChanged = pendingSnapshotAnnotations != presentation.waitingFor
            let annotationsChanged = snapshotsChanged || marks != incomingMarks
            defer {
                #if os(macOS)
                if let panels = pendingSavedPanels {
                    pendingSavedPanels = nil
                    panels.restoreSelection(in: self)
                }
                #endif
                if annotationsChanged {
                    for page in pdfView.visiblePages { pdfView.annotationsChanged(on: page) }
                }
            }
            if snapshotsChanged {
                for item in manifest {
                    guard let annotation = snapshotAnnotations[item.id],
                          let index = pageOrder.indices[item.pageID],
                          let page = document.page(at: index) else { continue }
                    let visible = page.annotations.contains { $0 === annotation }
                    if presentation.waitingFor.contains(item.id) {
                        if !visible { page.addAnnotation(annotation) }
                    } else if visible {
                        #if os(macOS)
                        pdfView.forgetScreenAnnotation(annotation)
                        #else
                        pdfView.artwork.remove(annotation)
                        #endif
                        page.removeAnnotation(annotation)
                    }
                }
                pendingSnapshotAnnotations = presentation.waitingFor
            }
            guard marks != incomingMarks else {
                #if os(macOS)
                pdfView.removePendingTextMarkup(renderedMarks.keys)
                pdfView.updateAnnotationSurface()
                #endif
                return true
            }
            let previous = Dictionary(uniqueKeysWithValues: marks.map { ($0.id, $0) })
            let incoming = Dictionary(uniqueKeysWithValues: incomingMarks.map { ($0.id, $0) })
            for (id, annotation) in renderedMarks where previous[id] != incoming[id] {
                #if os(macOS)
                pdfView.forgetScreenAnnotation(annotation)
                #else
                pdfView.artwork.remove(annotation)
                #endif
                annotation.page?.removeAnnotation(annotation)
                renderedMarks.removeValue(forKey: id)
            }
            marks = incomingMarks
            selectedAnnotationIDs.formIntersection(incoming.keys)
            if let markFilter, !marks.contains(where: { $0.kind == markFilter }) { self.markFilter = nil }
            if let annotationColorFilter, !marks.contains(where: { ReaderPDFAnnotations.filterColor(for: $0) == annotationColorFilter }) {
                self.annotationColorFilter = nil
            }
            for mark in marks where renderedMarks[mark.id] == nil {
                let presentationMark = previewingAnnotationStyle(mark)
                guard let index = pageOrder.index(for: mark),
                      let page = document.page(at: index),
                      let annotation = authoredAnnotation(for: presentationMark, on: page) else { continue }
                attachRenderedAnnotation(annotation, for: presentationMark, to: page)
            }
            #if os(macOS)
            applyAnnotationStacking()
            pdfView.removePendingTextMarkup(renderedMarks.keys)
            pdfView.updateAnnotationSurface()
            if let styledMarkID, !marks.contains(where: { $0.id == styledMarkID }) {
                if stickyNoteDraft?.id == styledMarkID { discardStickyNote() }
                closeAnnotationProperties()
            } else {
                refreshSelectedAnnotationFrame()
            }
            #else
            refreshIPadAnnotationFrame()
            #endif
            return true
        } catch {
            operationError = error.localizedDescription
            return false
        }
    }

    // Keep committed annotations on the page so Metal presents them with its body.
    private func attachRenderedAnnotation(_ annotation: PDFAnnotation, for mark: ReaderPDFMark, to page: PDFPage) {
        page.addAnnotation(annotation)
        renderedMarks[mark.id] = annotation
    }

    #if os(macOS)
    private func applyAnnotationStacking() {
        var pageAnnotations: [PDFPage: [(ReaderPDFMark, PDFAnnotation)]] = [:]
        for mark in marks {
            guard let annotation = renderedMarks[mark.id], let page = annotation.page else { continue }
            pageAnnotations[page, default: []].append((mark, annotation))
        }
        for (page, annotations) in pageAnnotations where annotations.contains(where: { $0.0.stackOrder != nil }) {
            ReaderPDFAnnotations.applyStacking(annotations, on: page)
        }
    }
    #endif

    private func authoredAnnotation(for mark: ReaderPDFMark, on page: PDFPage) -> PDFAnnotation? {
        // Older imports cached PDFKit's substitute font. Correct the display
        // copy only, so the stored revision and explicit style edits stay intact.
        var display = mark
        if mark.textStyle == nil, let name = originalTextFonts[mark.id] {
            display.nativeStyle?.fontName = name
        }
        return ReaderPDFAnnotations.annotation(for: display, on: page, forReading: true, authoredStamp: authoredStamps[mark.id])
    }

    private var annotationSummaryExportMenu: some View {
        Menu("Export Annotation Summary", systemImage: "note.text") {
            annotationSummaryExportActions
        }
        .disabled((marks.isEmpty && committedWhileWaiting.isEmpty) || writingMarks)
    }

    private var annotationSummaryExportActions: some View {
        ForEach([ReaderMarkdownNotes.Format.html, .plainText, .markdown]) { format in
            Button { exportNotes(format) } label: {
                #if os(macOS)
                if format == .plainText { Text("Text") }
                else { Text(format.title) }
                #else
                Text(format.title)
                #endif
            }
            .disabled((marks.isEmpty && committedWhileWaiting.isEmpty) || writingMarks)
        }
    }

    private func prepareExport(flattened: Bool = false) {
        Task {
            guard let bytes = await pdfCopyData(flattened: flattened) else { return }
            exportDocument = ReaderPDFExport(data: bytes)
            exporting = true
        }
    }

    private func pdfCopyData(flattened: Bool = false) async -> Data? {
        guard let document, (protection == nil || (!flattened && protection == .calculatedForm)),
              !writingMarks, canStartPDFExport,
              await loadMarks(), self.document === document, !writingMarks, canStartPDFExport else { return nil }
        let options: [PDFDocumentWriteOption: Any] = flattened ? [.burnInAnnotationsOption: true] : [:]
        guard let representation = committedPDFData(document, options: options) else {
            operationError = String(appLocalized: "Could not prepare a valid PDF copy.")
            return nil
        }
        let bytes = ReaderPDFExportData.normalized(representation)
        guard PDFDocument(data: bytes)?.pageCount == document.pageCount else {
            operationError = String(appLocalized: "Could not prepare a valid PDF copy.")
            return nil
        }
        return bytes
    }

    private func committedPDFData(_ document: PDFDocument, options: [PDFDocumentWriteOption: Any] = [:]) -> Data? {
        finishFormEditing()
        #if os(macOS)
        let visibleMarks = marks.map(previewingAnnotationStyle)
        #else
        let visibleMarks = marks
        #endif
        let markup = visibleMarks.compactMap { mark -> (PDFAnnotation, String)? in
            guard mark.kind.isTextMarkup, let annotation = renderedMarks[mark.id] else { return nil }
            return (annotation, mark.contents)
        }
        // Restore editable PDF metadata for serialization. The reader keeps the quote in its sidebar.
        for (annotation, quote) in markup {
            annotation.contents = quote.isEmpty ? nil : quote
            ReaderPDFAnnotations.setMarkupReadOnly(false, in: annotation)
        }
        defer {
            for (annotation, _) in markup {
                annotation.contents = nil
                ReaderPDFAnnotations.setMarkupReadOnly(true, in: annotation)
            }
        }
        let provisional = (revision?.embeddedAnnotations ?? []).filter { pendingSnapshotAnnotations.contains($0.id) }
        let exportMarks = marks + committedWhileWaiting
        let reviews = ReaderPDFAnnotations.reviewsForExport(exportMarks, order: pageOrder,
                                                            defaults: originalReviewStates)
        let authoredNotes = exportMarks.filter { $0.isStickyNote && $0.nativeOriginID != nil }
        let originalNotes = authoredNotes.isEmpty ? nil : ReaderPDFOriginalNotes(
            file: file, pages: pageIDs, scope: book.generation,
            editedStyles: authoredNotes.reduce(into: [:]) { $0[$1.id] = $1.noteStyle },
            editedBounds: authoredNotes.reduce(into: [:]) { $0[$1.id] = $1.bounds })
        let representation = {
            try ReaderPDFAnnotations.committedRepresentation(of: document, order: self.pageOrder, provisional: provisional,
                                                               replacingWith: self.committedWhileWaiting, options: options,
                                                               formSource: document.documentURL, originalNotes: originalNotes,
                                                               authoredStamps: self.authoredStamps, reviews: reviews)
        }
        #if os(macOS)
        return try? pdfView.withVisiblePDFAnnotations(representation)
        #else
        return try? pdfView.artwork.withVisibleAnnotations(representation)
        #endif
    }

    private func printPDF() {
        guard canPrint, let document else { return }
        finishFormEditing()
        preparingPrint = Task {
            defer { preparingPrint = nil }
            do {
                if !document.isEncrypted {
                    guard await loadMarks() else { return }
                }
                try Task.checkCancellation()
                guard self.document === document, isTabActive else { throw ReaderFailure.pdfRevisionChanged }
                let printable: any ReaderPrintSource
                #if os(macOS)
                let needsEditingCopy = pdfView.hasSurfaceAnnotations
                #else
                let needsEditingCopy = pdfView.artwork.hasPreview
                #endif
                if document.isEncrypted || (pendingSnapshotAnnotations.isEmpty && !needsEditingCopy) {
                    printable = document
                } else {
                    guard let data = committedPDFData(document), let committed = PDFCore.PDFDocument(data: data),
                          committed.pageCount == document.pageCount else { throw ReaderFailure.unsupportedPDFEdit }
                    printable = committed
                }
                let job = try ReaderPDFPrintJob(title: book.title)
                try await job.prepare(printable)
                guard self.document === document, isTabActive, !revisionIsBusy, !writingMarks else {
                    throw ReaderFailure.pdfRevisionChanged
                }
                try Task.checkCancellation()
                presentingPrint = true
                try job.present(from: pdfView) { error in
                    presentingPrint = false
                    if let error { operationError = error.localizedDescription }
                }
            } catch is CancellationError {
                return
            } catch {
                presentingPrint = false
                operationError = error.localizedDescription
            }
        }
    }

    private func exportOriginal() {
        guard canStartPDFExport else { return }
        do {
            exportDocument = ReaderPDFExport(data: try Data(contentsOf: file, options: .mappedIfSafe))
            exporting = true
        } catch { operationError = error.localizedDescription }
    }

    private func exportNotes(_ format: ReaderMarkdownNotes.Format) {
        guard !writingMarks else { return }
        let entries = (marks + committedWhileWaiting).map { mark in
            (mark, pageOrder.index(for: mark))
        }.sorted {
            ($0.1 ?? Int.max, $0.0.createdAt, $0.0.id) < ($1.1 ?? Int.max, $1.0.createdAt, $1.0.id)
        }.map { mark, index in
            let reference = if let index {
                String(appLocalized: "Page \(index + 1) · \(mark.kind.name)")
            } else {
                String(appLocalized: "Page Removed · \(mark.kind.name)")
            }
            let quote = mark.kind.isTextMarkup ? annotationListExcerpt(mark) : nil
            let note = !mark.kind.isTextMarkup || mark.nativeOriginID != nil ? mark.contents : nil
            return ReaderMarkdownNotes.Entry(reference: reference, quote: quote, note: note)
        }
        notesExportFormat = format
        notesExport = ReaderMarkdownNotes(title: book.title, entries: entries, format: format)
        exportingNotes = true
    }

    private func prepareSearchableExport() {
        guard canRecognize, protection == nil, !latestRecognition.isEmpty,
              !preparingSearchablePDF, let document else { return }
        let pageCount = document.pageCount
        let fingerprint = documentFingerprint
        let batch = latestRecognition
        preparingSearchablePDF = true
        Task {
            defer { preparingSearchablePDF = false }
            do {
                guard !writingMarks, await loadMarks(), self.document === document, !writingMarks,
                      let input = committedPDFData(document) else { return }
                let bytes = try await Task.detached(priority: .userInitiated) {
                    let output = try ReaderPDFTextLayer.write(into: input, lines: batch)
                    guard PDFDocument(data: output)?.pageCount == pageCount else {
                        throw ReaderFailure.unsupportedPDFEdit
                    }
                    return output
                }.value
                guard fingerprint == documentFingerprint else { return }
                exportDocument = ReaderPDFExport(data: bytes)
                exporting = true
            } catch { operationError = error.localizedDescription }
        }
    }

    private func prepareRedactedExport(_ regions: [ReaderPDFPageContent.Region], _ style: ReaderPDFPageContent.Redaction,
                                       searchable: Bool = false, precise: Bool = false) {
        guard canEditBodyText, canStartPDFExport, let document, !regions.isEmpty else { return }
        let pages = pageIDs
        let resolution = redactionResolution
        redacting = true
        Task {
            defer { redacting = false }
            do {
                guard await loadMarks(), self.document === document, !revisionIsBusy, !writingMarks,
                      let source = committedPDFData(document) else { throw ReaderFailure.unsupportedPDFEdit }
                let bytes: Data
                if precise {
                    bytes = try await Task.detached(priority: .userInitiated) {
                        try ReaderPDFPageContent.preciseCopy(of: source, pages: pages, regions: regions, style: style)
                    }.value
                } else {
                    bytes = try await ReaderPDFPageContent.redactedCopy(of: source, pages: pages, regions: regions,
                                                                        style: style, searchable: searchable, resolution: resolution)
                }
                guard self.document === document, isTabActive else { return }
                exportDocument = ReaderPDFExport(data: bytes, filename: String(appLocalized: "\(book.title) - Redacted.pdf"))
                exporting = true
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    private func currentLocation() -> ReaderLocation {
        ReaderLocation(pageIndex: pageIndex, pdfPageID: activePageID)
    }

    private func refreshPendingPDFEdit() async {
        guard !readOnly else { return }
        do {
            pendingEdit = try await library.pendingPDFEdits(for: book.id).first
        }
        catch { operationError = error.localizedDescription }
    }

    private struct AutomaticReload: Equatable {
        let revisionID: String?
        let annotationVersion: Int?
        let drawingsAdopted: Bool
        let inkGeometryAdopted: Bool
        let shapeGeometryAdopted: Bool
        let retry: UUID
    }

    private var automaticReload: AutomaticReload? {
        guard !readOnly, document != nil, !locked, !savingRevision else { return nil }
        return .init(revisionID: book.pdfRevisionID, annotationVersion: book.nativePDFAnnotationVersion,
                     drawingsAdopted: book.nativePDFDrawingAnnotationsAdopted == true,
                     inkGeometryAdopted: book.nativePDFInkGeometryAdopted == true,
                     shapeGeometryAdopted: book.nativePDFShapeGeometryAdopted == true, retry: revisionRetry)
    }

    private var needsRevisionReload: Bool {
        revision?.id != book.pdfRevisionID
            || (book.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion
                && displayedAnnotationVersion != book.nativePDFAnnotationVersion)
            || (book.nativePDFDrawingAnnotationsAdopted == true && !displayedOriginalDrawingAdoption)
            || (book.nativePDFInkGeometryAdopted == true && !displayedOriginalInkAdoption)
            || (book.nativePDFShapeGeometryAdopted == true && !displayedOriginalGeometryAdoption)
    }

    private func reloadRevision(_ id: String?, keeping location: ReaderLocation? = nil,
                                keepingViewport: Bool = false, bodyTextPreviewPageID: String? = nil,
                                repairingFontLengths: Bool = false) async {
        let request = UUID()
        revisionLoad = request
        defer { if revisionLoad == request { revisionLoad = nil } }
        let cloud = ReaderCloudController.shared
        let account = cloud.libraryRevision
        let library = library
        do {
            guard let source = try await library.preparePDFReadingRevision(
                id, for: book.generation, originalForRepair: repairingFontLengths ? file : nil, obtain: { revision in
                if library.opensExternalFile { _ = try await library.file(for: revision) }
                else { _ = try await cloud.file(for: revision, library: library, account: account) }
            }), revisionLoad == request, cloud.libraryRevision == account else { return }
            try Task.checkCancellation()
            if let issue = source.repairIssue { operationError = issue }
            if repairingFontLengths, id == nil, source.revision == nil { return }
            guard let document = PDFDocument(url: source.file), !document.isLocked else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            if let revision = source.revision {
                guard document.pageCount == revision.pages.count, !document.isEncrypted else {
                    throw ReaderFailure.invalidCloudData
                }
            }
            let preferred = preferredPageLocation ?? location ?? displayedLocation()
            showDocument(document, source: source.file, revision: source.revision, preferred: preferred,
                         selectedBook: source.book, keepingViewport: keepingViewport, bodyTextPreviewPageID: bodyTextPreviewPageID)
            if source.revision?.id != id { announceRevision() }
            await loadMarks()
            await loadRecognition()
        } catch is CancellationError {
            return
        } catch {
            if revisionLoad == request, cloud.libraryRevision == account, !Task.isCancelled {
                operationError = error.localizedDescription
            }
        }
    }

    private func finishFormEditing() {
        #if os(macOS)
        _ = pdfView.window?.makeFirstResponder(pdfView)
        #else
        pdfView.endEditing(true)
        #endif
        pdfView.updateFormCalculation()
    }

    private func writePDFEditInput(_ document: PDFDocument, to url: URL,
                                   fallback: [ReaderPDFEmbeddedAnnotation]) throws {
        // The edit transaction captures committed marks from SQLite. Keep any provisional objects for that transaction.
        let detached = renderedMarks.values.compactMap { annotation in annotation.page.map { ($0, annotation) } }
        for (page, annotation) in detached { page.removeAnnotation(annotation) }
        defer {
            for (page, annotation) in detached { page.addAnnotation(annotation) }
        }
        try ReaderPDFAnnotations.writeSnapshot(document, to: url, order: pageOrder, manifest: fallback,
                                               formSource: document.documentURL)
    }

    private func performEdit(_ change: ReaderPDFEditing.Change?, onSuccess: (() -> Void)? = nil,
                             onFinish: (() -> Void)? = nil) {
        guard !revisionIsBusy, let document, pageIDs.count == document.pageCount,
              change != nil ? canManagePages : canSaveForm else { onFinish?(); return }
        let writes = revisionWrites
        guard writes?.begin(book.id) != false else { onFinish?(); return }
        finishFormEditing()
        let expected = revision?.id
        let pageIDs = self.pageIDs
        let location = currentLocation()
        let (command, inserted) = ReaderPDFEditing.command(for: change)
        savingRevision = true
        Task {
            var succeeded = false
            defer {
                savingRevision = false
                writes?.end(book.id)
                if succeeded { onSuccess?() }
                onFinish?()
            }
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                guard await loadMarks(), self.document === document else { return }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                let input = directory.appending(path: ReaderPendingPDFEdit.inputName)
                var fallback = (revision?.embeddedAnnotations ?? []).filter {
                    pendingSnapshotAnnotations.contains($0.id)
                }
                // Reuse the verified source when no unsaved widget or annotation needs serialization.
                let useSource: Bool = switch change {
                case .outline, .link, .rotate, .reorder, .move, .retain, .delete, .blank, .insert: true
                default: false
                }
                let editInput: URL
                let identity: ReaderFileIdentity?
                // Imported marks can be reconciled against the immutable first revision.
                // A later revision may have detached entries absent from its manifest.
                let canAdoptSource = revision == nil && book.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion
                    && book.nativePDFDrawingAnnotationsAdopted == true && book.nativePDFInkGeometryAdopted == true
                    && book.nativePDFShapeGeometryAdopted == true
                if useSource, !hasForms, !removedOriginalAnnotations || canAdoptSource, let source = document.documentURL {
                    // The disk copy still contains marks detached from the live view.
                    fallback = revision?.embeddedAnnotations ?? []
                    editInput = source
                    identity = revision?.file ?? ReaderFileIdentity(fingerprint: book.id, bytes: book.bytes)
                } else if case .saveForm = command, !removedOriginalAnnotations, fallback.isEmpty,
                          revision?.embeddedAnnotations?.isEmpty != false, let source = document.documentURL,
                          let values = ReaderPDFEditing.textFormValues(in: document) {
                    let written = try await ReaderLibrary.writeTextForm(values, from: source,
                        expected: revision?.file ?? ReaderFileIdentity(fingerprint: book.id, bytes: book.bytes),
                        to: input)
                    guard self.document === document, revision?.id == expected,
                          ReaderPDFEditing.textFormValues(in: document) == values else {
                        throw ReaderFailure.pdfRevisionChanged
                    }
                    if !written {
                        try writePDFEditInput(document, to: input, fallback: fallback)
                    }
                    editInput = input
                    identity = nil
                } else {
                    try writePDFEditInput(document, to: input, fallback: fallback)
                    editInput = input
                    identity = nil
                }
                let insertion = try inserted.map { source in
                    let file = directory.appending(path: ReaderPendingPDFEdit.insertedName)
                    guard !ReaderPDFEditing.isProtected(source), source.allowsDocumentAssembly else {
                        throw ReaderFailure.unsupportedPDFEdit
                    }
                    try ReaderPDFExportData.writeSnapshot(of: source, to: file)
                    return file
                }
                let edit = try await library.queuePDFEdit(command, input: editInput, inserted: insertion, scope: book.generation,
                                                          expectedParent: expected, pages: pageIDs, fallback: fallback,
                                                          expectedInput: identity)
                pendingEdit = edit
                NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
                try await savePendingEdit(edit, at: location)
                succeeded = true
            } catch ReaderFailure.pdfRevisionChanged {
                if let latest = (try? await library.snapshot())?.books.first(where: { $0.id == book.id }) {
                    await reloadRevision(latest.pdfRevisionID)
                }
                operationError = ReaderFailure.pdfRevisionChanged.localizedDescription
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    private func retryPendingEdit(_ edit: ReaderPendingPDFEdit, automatic: Bool = false) {
        guard !revisionIsBusy, edit.scope == book.generation else { return }
        let writes = revisionWrites
        guard writes?.begin(book.id) != false else { return }
        let location = currentLocation()
        savingRevision = true
        Task {
            defer { savingRevision = false; writes?.end(book.id) }
            do { try await savePendingEdit(edit, at: location) }
            catch ReaderFailure.unsupportedPDFEdit where automatic && edit.editsOutline {
                // Recovery already cancelled the unsupported operation.
                return
            } catch { operationError = error.localizedDescription }
        }
    }

    private func savePendingEdit(_ edit: ReaderPendingPDFEdit, at location: ReaderLocation) async throws {
        let saved: ReaderPDFEditResult
        do {
            saved = try await library.commitPDFEdit(edit)
        } catch ReaderFailure.unsupportedPDFEdit where edit.editsOutline {
            if pendingEdit?.id == edit.id { pendingEdit = nil }
            NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
            throw ReaderFailure.unsupportedPDFEdit
        }
        pendingEdit = nil
        if saved.selected {
            editHistory.record(.revision(edit.parentID))
            #if os(macOS)
            if hasPageImageTool, case .image(let image) = edit.command {
                if image.removesTarget == true {
                    setPageImageSelection(nil)
                } else if let name = image.name {
                    pageImageSelection = .init(pageID: image.region.pageID, imageID: .init(name: name, occurrence: 0))
                }
            }
            #endif
            let bodyTextPreviewPageID: String? = if case .bodyText(let text) = edit.command { text.pageID } else { nil }
            await reloadRevision(saved.revision.id, keeping: location, keepingViewport: edit.command.preservesViewport,
                                 bodyTextPreviewPageID: bodyTextPreviewPageID)
        } else {
            let latest = try await library.snapshot()
            if let current = latest.books.first(where: { $0.generation == book.generation && $0.removedAt == nil }) {
                await reloadRevision(current.pdfRevisionID, keeping: location)
            }
            operationError = String(appLocalized: "The pending PDF edit was saved as a separate revision.")
        }
        announceRevision()
        await refreshPendingPDFEdit()
    }

    private func discardPendingEdit(_ edit: ReaderPendingPDFEdit) {
        let writes = revisionWrites
        guard !revisionIsBusy, writes?.begin(book.id) != false else { return }
        savingRevision = true
        Task {
            defer { savingRevision = false; writes?.end(book.id) }
            do {
                try await library.discardPDFEdit(edit)
                await refreshPendingPDFEdit()
                NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
            } catch { operationError = error.localizedDescription }
        }
    }

    private func canSelectHistory(undo: Bool) -> Bool {
        guard !revisionIsBusy, !writingMarks, let entry = editHistory.next(undoing: undo) else { return false }
        #if os(macOS)
        guard textBoxDraft == nil, (!editsBodyText || bodyTextDraft == nil), !stickyNoteFocused else { return false }
        #endif
        switch entry {
        case .revision: return canManagePages
        case .annotationDeletion: return canAnnotate
        }
    }

    @discardableResult
    private func selectHistory(undo: Bool) -> Bool {
        guard canSelectHistory(undo: undo), let entry = editHistory.next(undoing: undo) else { return false }
        if let edits = entry.annotationEdits(undo: undo) {
            commitMarkEdits(edits, historyDirection: undo)
        } else if case .revision(let target) = entry {
            selectRevision(target, historyDirection: undo)
        }
        return true
    }

    private func selectRevision(_ id: String?, historyDirection: Bool) {
        guard !revisionIsBusy else { return }
        let writes = revisionWrites
        guard writes?.begin(book.id) != false else { return }
        let previous = revision?.id ?? book.pdfRevisionID
        savingRevision = true
        Task {
            defer { savingRevision = false; writes?.end(book.id) }
            do {
                if let id {
                    guard let item = try await library.pdfRevision(id, for: book.id) else {
                        throw ReaderFailure.missingBook
                    }
                    if library.opensExternalFile { _ = try await library.file(for: item) }
                    else { _ = try await ReaderCloudController.shared.file(for: item, library: library) }
                }
                try await library.choosePDFRevision(id, for: book.id, expected: previous,
                                                    expectedGeneration: book.generation.number)
                editHistory.complete(undoing: historyDirection, reverse: .revision(previous))
                await reloadRevision(id)
                announceRevision()
            } catch { operationError = error.localizedDescription }
        }
    }

    private func announceRevision() {
        #if os(macOS)
        pdfChangeNumber &+= 1
        #endif
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
        if !library.opensExternalFile { ReaderCloudController.shared.requestSync() }
    }

    private func splitAtCurrentPage() {
        guard let document, pdfView.document === document, let page = pdfView.readingCurrentPage else { return }
        let index = document.index(for: page)
        guard index > 0, pageIDs.indices.contains(index) else { return }
        preparePageExport(.split(before: pageIDs[index]))
    }

    private func preparePageExport(_ request: ReaderPDFEditing.PageExport,
                                   destination: ReaderPDFPageExportDestination = .file) {
        guard canExportPages, let document else { return }
        let sourcePages = pageIDs
        preparingPageExport = Task {
            defer { preparingPageExport = nil }
            do {
                guard await loadMarks(), self.document === document, self.pageIDs == sourcePages,
                      canManagePages, !revisionIsBusy, !writingMarks else { return }
                try Task.checkCancellation()
                guard let source = committedPDFData(document) else { throw ReaderFailure.unsupportedPDFEdit }
                let result = try await ReaderPDFEditing.exportPages(request, source: source, pageIDs: sourcePages)
                try Task.checkCancellation()
                guard self.document === document, self.pageIDs == sourcePages, !revisionIsBusy else {
                    throw ReaderFailure.pdfRevisionChanged
                }
                switch result {
                case .extracted(let data):
                    switch destination {
                    case .file:
                        exportDocument = ReaderPDFExport(data: data)
                        exporting = true
                    case .clipboard:
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setData(data, forType: .pdf)
                        #else
                        UIPasteboard.general.setItems([[UTType.pdf.identifier: data]], options: [.localOnly: true])
                        #endif
                    }
                case .split(let index, let earlier, let later):
                    splitExports = [
                        ReaderPDFExport(data: earlier, filename: "Pages 1-\(index).pdf"),
                        ReaderPDFExport(data: later, filename: "Pages \(index + 1)-\(sourcePages.count).pdf"),
                    ]
                    exportingSplit = true
                }
            } catch is CancellationError {
                return
            } catch {
                operationError = error.localizedDescription
            }
        }
    }
}

private struct ReaderPDFNewStamp: View {
    let existingNames: Set<String>
    let save: (ReaderPDFStamp) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var usesImage = false
    @State private var name = ""
    @State private var includesDate = false
    @State private var includesTime = false
    @State private var ink = ReaderPDFStamp.Standard.draft.color
    @State private var appearance: ReaderPDFSignatureAppearance?
    @State private var importing = false
    @State private var preparingImage = false
    @State private var error: String?

    private let inks: [(LocalizedStringKey, ReaderPDFAnnotationStyle.Color)] = [
        ("Black", .init(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)),
        ("Green", ReaderPDFStamp.Standard.approved.color),
        ("Red", ReaderPDFStamp.Standard.rejected.color),
        ("Blue", ReaderPDFStamp.Standard.draft.color)
    ]

    private var timestamp: ReaderPDFStamp.Timestamp? {
        switch (includesDate, includesTime) {
        case (true, true): .dateAndTime
        case (true, false): .date
        case (false, true): .time
        case (false, false): nil
        }
    }

    private var draft: ReaderPDFStamp {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let timestamp = usesImage ? nil : timestamp
        let timestampOnly = text.isEmpty && timestamp != nil
        let label = if timestampOnly, let timestamp { String(appLocalized: timestamp.title) } else { text }
        return .init(text: label, standard: nil, color: ink, image: usesImage ? appearance : nil,
                     timestamp: timestamp, hidesLabel: timestampOnly ? true : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Custom Stamp").font(.headline)
            Picker("Stamp Source", selection: $usesImage) {
                Text("Text").tag(false)
                Text("Image").tag(true)
            }
            .pickerStyle(.segmented)
            if usesImage {
                TextField("Stamp Name", text: $name).textFieldStyle(.roundedBorder)
                VStack(spacing: 8) {
                    if appearance != nil { ReaderPDFStampPreview(stamp: draft, height: 112) }
                    if preparingImage { ProgressView() }
                    Button("Choose Image…", systemImage: "photo") { importing = true }.disabled(preparingImage)
                    if let error { Text(error).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 80)
                .padding(.vertical, 8)
                .background(.quaternary, in: .rect(cornerRadius: 9))
            } else {
                VStack(spacing: 8) {
                    ZStack {
                        if draft.isValid { ReaderPDFStampPreview(stamp: draft, height: 74) }
                        ReaderPDFArtworkTextField(label: "Stamp Text", text: $name, font: .system(size: 25, weight: .bold),
                                                   showsPrompt: timestamp == nil)
                            .offset(y: timestamp != nil && draft.hidesLabel != true ? -16 : 0)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 96)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            timestampControls.fixedSize()
                            Spacer(minLength: 2)
                            inkControls.fixedSize()
                        }
                        VStack(spacing: 10) {
                            timestampControls
                            inkControls
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.quaternary, in: .rect(cornerRadius: 9))
            }
            if existingNames.contains(draft.id) {
                Text("A custom stamp already uses this name.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    save(draft)
                    dismiss()
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(preparingImage || !draft.isValid || (usesImage && appearance == nil) || existingNames.contains(draft.id))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(idealWidth: 480)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], onCompletion: importImage)
    }

    private var timestampControls: some View {
        HStack(spacing: 12) {
            Toggle("Date", isOn: $includesDate)
            Toggle("Time", isOn: $includesTime)
        }
        #if os(macOS)
        .toggleStyle(.checkbox)
        #endif
    }

    private var inkControls: some View {
        HStack(spacing: 9) {
            ForEach(inks.indices, id: \.self) { index in
                let (title, color) = inks[index]
                Button { ink = color } label: {
                    Circle().fill(Color(cgColor: color.cgColor)).frame(width: 20, height: 20)
                        .padding(3)
                        .background { if ink == color { Circle().strokeBorder(Color.accentColor) } }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityAddTraits(ink == color ? .isSelected : [])
            }
        }
    }

    private func importImage(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else { return }
        preparingImage = true
        error = nil
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      (1...ReaderPDFSignatureAppearance.maximumInputBytes).contains(size),
                      let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil as ReaderPDFSignatureAppearance? }
                return ReaderPDFSignatureAppearance.importingImage(data)
            }.value
            preparingImage = false
            if let image {
                appearance = image
                if name.isEmpty { name = String(url.deletingPathExtension().lastPathComponent.prefix(64)) }
            } else {
                error = String(appLocalized: "Could not open this image.")
            }
        }
    }
}

struct ReaderPDFExport: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data
    let filename: String?

    init(data: Data, filename: String? = nil) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
        filename = nil
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        if let filename { wrapper.preferredFilename = filename }
        return wrapper
    }
}

extension Notification.Name {
    static let readerPDFMarksChanged = Self("Synomancer.readerPDFMarksChanged")
}

#if os(macOS)
private struct ReaderOutlineFrames: PreferenceKey {
    static let defaultValue: [[Int]: CGRect] = [:]
    static func reduce(value: inout [[Int]: CGRect], nextValue: () -> [[Int]: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct ReaderOutlineDrag: ViewModifier {
    let root: PDFOutline?
    let enabled: Bool
    let commit: (ReaderPDFEditing.OutlineMove) -> Void
    @State private var frames: [[Int]: CGRect] = [:]
    @GestureState private var drag: DragGesture.Value?

    private struct Drop {
        let move: ReaderPDFEditing.OutlineMove
        let origin: CGPoint
    }

    private func drop(_ value: DragGesture.Value) -> Drop? {
        guard let root, let source = frames.first(where: { $0.value.contains(value.startLocation) })?.key,
              let hovered = frames.min(by: { abs($0.value.midY - value.location.y) < abs($1.value.midY - value.location.y) }),
              let item = source.reduce(Optional(root), { $0?.child(at: $1) }) else { return nil }
        var anchor = hovered.key
        var after = value.location.y >= hovered.value.midY
        let step = ReaderPDFOutlineItem.indentation
        let shift = Int(value.translation.width / step)
        if shift < 0, anchor.count > 1 {
            anchor.removeLast(min(-shift, anchor.count - 1))
            after = true
        }
        guard var slot = anchor.last else { return nil }
        var parent = Array(anchor.dropLast())
        var x = frames[anchor]?.minX ?? hovered.value.minX
        if shift > 0 {
            // A horizontal drag on the source nests it under its preceding sibling.
            if anchor == source {
                guard slot > 0 else { return nil }
                anchor = parent + [slot - 1]
            }
            guard let node = anchor.reduce(Optional(root), { $0?.child(at: $1) }) else { return nil }
            parent = anchor
            slot = node.numberOfChildren
            after = true
            x += step
        } else if after {
            slot += 1
        }
        let move = ReaderPDFEditing.OutlineMove(path: source, expected: item.label, parent: parent, index: slot)
        guard move.resultPath != nil else { return nil }
        let y = after ? frames.filter { $0.key.starts(with: anchor) }.values.map(\.maxY).max() : frames[anchor]?.minY
        return Drop(move: move, origin: CGPoint(x: x, y: y ?? hovered.value.maxY))
    }

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: "PDFOutline")
            .onPreferenceChange(ReaderOutlineFrames.self) { frames = $0 }
            .highPriorityGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("PDFOutline"))
                .updating($drag) { value, state, _ in state = value }
                .onEnded { value in
                    if let target = drop(value) { commit(target.move) }
                }, isEnabled: enabled)
            .overlay(alignment: .topLeading) {
                if let drag, let target = drop(drag) {
                    GeometryReader { geometry in
                        Rectangle().fill(Color.accentColor).frame(width: max(0, geometry.size.width - target.origin.x - 8), height: 2)
                            .offset(x: target.origin.x, y: target.origin.y - 1)
                        Text(target.move.expected ?? String(appLocalized: "Section"))
                            .lineLimit(1).padding(5).background(.regularMaterial, in: .rect(cornerRadius: 5))
                            .offset(x: drag.location.x + 6, y: drag.location.y + 6)
                    }
                    .allowsHitTesting(false)
                }
            }
    }
}
#endif

// Project just the two affected child lists while the revision is being written.
// Never mutate the live PDFOutline: it is still the source for the edit snapshot.
private struct ReaderOutlinePreview {
    let document: PDFDocument
    let source: PDFOutline
    let destination: PDFOutline
    let moved: PDFOutline
    let oldIndex: Int
    let newIndex: Int

    init?(document: PDFDocument, move: ReaderPDFEditing.OutlineMove) {
        guard let root = document.outlineRoot,
              let oldIndex = move.path.last, let newIndex = move.resultPath?.last,
              let source = move.path.dropLast().reduce(Optional(root), { $0?.child(at: $1) }),
              let moved = source.child(at: oldIndex),
              let destination = move.parent.reduce(Optional(root), { $0?.child(at: $1) }) else { return nil }
        self.document = document
        self.source = source
        self.destination = destination
        self.moved = moved
        self.oldIndex = oldIndex
        self.newIndex = newIndex
    }

    func count(_ parent: PDFOutline) -> Int {
        parent.numberOfChildren + (parent === destination ? 1 : 0) - (parent === source ? 1 : 0)
    }

    func child(_ parent: PDFOutline, at index: Int) -> PDFOutline? {
        var original = index
        if parent === destination {
            if index == newIndex { return moved }
            if index > newIndex { original -= 1 }
        }
        if parent === source && original >= oldIndex { original += 1 }
        return parent.child(at: original)
    }
}

private struct ReaderPDFOutlineItem: View {
    static let indentation: CGFloat = 18
    let item: PDFOutline
    let path: [Int]
    let preview: ReaderOutlinePreview?
    let insertionAfter: [Int]?
    var depth = 1
    @Binding var selection: [Int]?
    @Binding var expanded: Set<[Int]>
    let focus: FocusState<[Int]?>.Binding
    let titleEditor: ([Int]) -> ReaderSidebarTitleEditor?
    let rename: (PDFOutline, [Int]) -> Void
    let edit: ((PDFOutline, [Int]) -> AnyView)?
    let navigate: (PDFOutline, PDFDestination) -> Void

    #if os(macOS)
    private func moveSelection(down: Bool) {
        guard preview == nil, var index = path.last else { return }
        var next = path
        var node = item
        if down {
            if expanded.contains(path), item.numberOfChildren > 0 {
                guard let child = item.child(at: 0) else { return }
                node = child
                next.append(0)
            } else {
                // Climb until a following sibling exists.
                while true {
                    guard let parent = node.parent else { return }
                    if index + 1 < parent.numberOfChildren {
                        guard let sibling = parent.child(at: index + 1) else { return }
                        node = sibling
                        next[next.count - 1] = index + 1
                        break
                    }
                    next.removeLast()
                    guard let ancestorIndex = next.last else { return }
                    node = parent
                    index = ancestorIndex
                }
            }
        } else if index == 0 {
            guard next.count > 1, let parent = node.parent else { return }
            node = parent
            next.removeLast()
        } else {
            guard let previous = node.parent?.child(at: index - 1) else { return }
            node = previous
            next[next.count - 1] = index - 1
            while expanded.contains(next), node.numberOfChildren > 0 {
                let last = node.numberOfChildren - 1
                guard let child = node.child(at: last) else { return }
                next.append(last)
                node = child
            }
        }
        select(node, at: next)
    }
    #endif

    private func select(_ node: PDFOutline, at path: [Int]) {
        selection = path
        #if os(macOS)
        focus.wrappedValue = path
        #endif
        guard let destination = node.destination, let page = destination.page,
              let document = node.document, page.document === document,
              (0..<document.pageCount).contains(document.index(for: page)) else { return }
        navigate(node, destination)
    }

    var body: some View {
        let destination = item.destination
        let page = destination?.page
        let document = item.document
        let index = page.flatMap { target in
            document.flatMap { target.document === $0 ? $0.index(for: target) : nil }
        }
        let number = index.flatMap { (0..<(document?.pageCount ?? 0)).contains($0) ? $0 + 1 : nil }
        let label = page?.label.flatMap { $0.isEmpty ? nil : $0 } ?? number.map(String.init)
        let title = item.label ?? String(appLocalized: "Section")
        let value: Text = if let number, let document, let label, label != String(number) {
            Text("Level \(depth), page label \(label), page \(number) of \(document.pageCount)")
        } else if let number, let document {
            Text("Level \(depth), page \(number) of \(document.pageCount)")
        } else {
            Text("Level \(depth)")
        }
        let row = HStack {
            Text(title)
            Spacer()
            if let label { Text(label).monospacedDigit().foregroundStyle(.secondary) }
        }
        let entry = Group {
            if let field = titleEditor(path) {
                field
            } else {
                Button {
                    if selection == path, edit != nil {
                        rename(item, path)
                    } else {
                        select(item, at: path)
                    }
                } label: {
                    row.contentShape(.rect)
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .focusable()
                .focused(focus, equals: path)
                .focusEffectDisabled()
                .task {
                    // Let AppKit release the field editor without stealing focus from another input.
                    guard selection == path else { return }
                    await Task.yield()
                    guard !Task.isCancelled, let window = NSApp.keyWindow,
                          window.firstResponder == nil || window.firstResponder === window else { return }
                    focus.wrappedValue = path
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                    guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                        return .ignored
                    }
                    switch press.key {
                    case .leftArrow:
                        if item.numberOfChildren > 0, expanded.contains(path) {
                            expanded.remove(path)
                        } else if preview == nil, path.count > 1, let parent = item.parent {
                            select(parent, at: Array(path.dropLast()))
                        }
                    case .rightArrow:
                        guard item.numberOfChildren > 0 else { return .handled }
                        if expanded.contains(path) {
                            moveSelection(down: true)
                        } else {
                            expanded.insert(path)
                        }
                    default: moveSelection(down: press.key == .downArrow)
                    }
                    return .handled
                }
                .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) { press in
                    guard selection == path, edit != nil,
                          press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                        return .ignored
                    }
                    rename(item, path)
                    return .handled
                }
                #endif
                .accessibilityLabel(Text(title))
                .accessibilityValue(value)
                .accessibilityAddTraits(selection == path ? .isSelected : [])
                .disabled(number == nil && edit == nil)
                .contextMenu { if let edit { edit(item, path) } }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(selection == path ? Color.accentColor.opacity(0.19) : Color.clear, in: .rect(cornerRadius: 5))
        #if os(macOS)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: ReaderOutlineFrames.self, value: [path: geometry.frame(in: .named("PDFOutline"))])
            }
        }
        #endif
        let count = preview?.count(item) ?? item.numberOfChildren
        let open = expanded.contains(path)
        HStack(spacing: 0) {
            if count > 0 {
                Button {
                    if open { expanded.remove(path) } else { expanded.insert(path) }
                } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.forward")
                        .font(.caption.bold())
                        .frame(width: Self.indentation, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? Text("Collapse") : Text("Expand"))
            } else {
                Color.clear.frame(width: Self.indentation, height: 1)
            }
            entry.id(path)
        }
        .padding(.leading, CGFloat(depth - 1) * Self.indentation)
        if open && count > 0 {
            ForEach(0..<count, id: \.self) { index in
                if let child = preview?.child(item, at: index) ?? item.child(at: index) {
                    ReaderPDFOutlineItem(item: child, path: path + [index], preview: preview,
                                         insertionAfter: insertionAfter, depth: depth + 1,
                                         selection: $selection, expanded: $expanded, focus: focus,
                                         titleEditor: titleEditor, rename: rename,
                                         edit: edit, navigate: navigate)
                }
            }
        }
        if insertionAfter == path, let field = titleEditor([]) {
            field.padding(.horizontal, 6)
                .padding(.leading, CGFloat(depth) * Self.indentation)
                .id("ReaderNewOutlineEntry")
        }
    }
}

#if os(iOS)
private extension PDFView {
    func canToggleReadingControls(at point: CGPoint) -> Bool {
        if UIDevice.current.userInterfaceIdiom == .pad, ReaderPageEdgeControls.containsHorizontalEdge(point, in: bounds) {
            return false
        }
        guard currentSelection?.string?.isEmpty != false else { return false }
        if let page = page(for: point, nearest: false), page.annotation(at: convert(point, to: page)) != nil { return false }
        return true
    }
}
#endif

#if os(macOS)
private struct ReaderPDFImageCropSheet: View {
    let preview: CGImage
    let onCrop: (CGRect) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var crop: CGRect?

    var body: some View {
        let scale = min(520 / CGFloat(preview.width), 320 / CGFloat(preview.height))
        let width = CGFloat(preview.width) * scale
        let height = CGFloat(preview.height) * scale
        return VStack(alignment: .leading, spacing: 12) {
            Text("Crop Image").font(.headline)
            Text("Drag over the part of the image you want to keep.").foregroundStyle(.secondary)
            Image(decorative: preview, scale: 1)
                .resizable()
                .frame(width: width, height: height)
                .overlay(alignment: .topLeading) {
                    if let crop {
                        Rectangle()
                            .strokeBorder(.blue, lineWidth: 2)
                            .background(.blue.opacity(0.12))
                            .frame(width: crop.width * width, height: crop.height * height)
                            .position(x: crop.midX * width, y: crop.midY * height)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(.rect)
                .pointerStyle(.rectSelection)
                .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                    let start = value.startLocation
                    let end = value.location
                    let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                      width: abs(end.x - start.x), height: abs(end.y - start.y))
                        .intersection(CGRect(x: 0, y: 0, width: width, height: height))
                    if !rect.isNull {
                        crop = CGRect(x: rect.minX / width, y: rect.minY / height,
                                      width: rect.width / width, height: rect.height / height)
                    }
                })
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Crop") {
                    guard let crop else { return }
                    onCrop(crop)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(crop.map { $0.width * width < 2 || $0.height * height < 2 } ?? true)
            }
        }
        .padding(20)
        .frame(minWidth: 340)
    }
}

private struct ReaderPDFBodyTextEditor: NSViewRepresentable {
    @Binding var text: String
    let pdfView: PDFView
    let font: NSFont
    let color: NSColor
    let alignment: NSTextAlignment
    let showsSource: Bool
    let sourceLayout: ReaderPDFBodyText.SourceLayout?
    let scale: CGFloat
    let click: CGPoint
    let insertionOffset: Int?
    let save: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Editor {
        let editor = Editor(frame: .zero)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.focusRingType = .none
        // The host sizes this view from the original paragraph or edited text.
        editor.isVerticallyResizable = false
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.heightTracksTextView = false
        editor.selectedTextAttributes = [.backgroundColor: NSColor.clear]
        editor.setAccessibilityLabel(String(appLocalized: "Page Text"))
        editor.delegate = context.coordinator
        editor.initialClick = click
        editor.initialInsertionOffset = insertionOffset
        return editor
    }

    func updateNSView(_ editor: Editor, context: Context) {
        context.coordinator.text = $text
        editor.pdfView = pdfView
        editor.save = save
        editor.cancel = cancel
        if editor.string != text, !editor.hasMarkedText() { editor.string = text }
        if editor.font != font { editor.font = font }
        if editor.textColor != color { editor.textColor = color }
        if editor.alignment != alignment { editor.alignment = alignment }
        editor.sourceLayout = showsSource ? sourceLayout : nil
        editor.sourceScale = scale
        editor.showsSource = showsSource
        editor.caretColor = color
        editor.updateSourceFeedback()
        editor.needsDisplay = true
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>?

        func textViewDidChangeSelection(_ notification: Notification) {
            (notification.object as? Editor)?.updateSourceFeedback()
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? Editor else { return }
            text?.wrappedValue = editor.string
            editor.updateSourceFeedback()
        }
    }

    final class SourceFeedback: ReaderPDFRasterOverlay {
        var rects: [CGRect] = []
        var ink: ReaderPDFToolArtwork.Color?

        override func renderOverlay() {
            guard let ink else { present([]); return }
            var artwork = ReaderPDFToolArtwork()
            for rect in rects { artwork.fill(ReaderPDFToolArtwork.boxPath(rect), ink) }
            present((try? artwork.raster(in: bounds, scale: rasterScale)).map { [$0] } ?? [])
        }
    }

    final class Editor: NSTextView {
        weak var pdfView: PDFView?
        var showsSource = false
        var sourceLayout: ReaderPDFBodyText.SourceLayout?
        var sourceScale: CGFloat = 1
        var caretColor = NSColor.textColor
        private var anchor: Int?
        private lazy var sourceFeedback = SourceFeedback(frame: .zero)
        private var usesSource: Bool { showsSource && sourceLayout != nil && !hasMarkedText() }

        override func scrollWheel(with event: NSEvent) {
            // This editor overlays PDFKit outside its scroll view's responder chain.
            // Forward the original gesture, including momentum, without moving focus.
            guard let window, let pdfView, pdfView.window === window,
                  let scrollView = pdfView.documentView?.enclosingScrollView else {
                super.scrollWheel(with: event)
                return
            }
            scrollView.scrollWheel(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            // The unedited glyphs stay on the PDF page. AppKit still owns the
            // editor whenever text changes or an input method is composing.
            if !usesSource { super.draw(dirtyRect) }
        }

        func updateSourceFeedback() {
            let insertionColor = usesSource ? NSColor.clear : caretColor
            if insertionPointColor != insertionColor { insertionPointColor = insertionColor }
            guard usesSource, let sourceLayout, window?.firstResponder === self, !bounds.isEmpty
            else { sourceFeedback.removeFromSuperview(); return }

            if sourceFeedback.superview !== self { addSubview(sourceFeedback) }
            sourceFeedback.frame = bounds
            let transform = CGAffineTransform(scaleX: sourceScale, y: sourceScale)
            let range = selectedRange()
            if range.length == 0 {
                var caret = sourceLayout.caret(at: range.location).applying(transform)
                caret.size.width = 1
                sourceFeedback.rects = [caret]
                sourceFeedback.ink = ReaderPDFAnnotations.components(caretColor)
            } else {
                sourceFeedback.rects = sourceLayout.selection(range).map { $0.applying(transform) }
                sourceFeedback.ink = ReaderPDFAnnotations.components(NSColor.selectedTextBackgroundColor.withAlphaComponent(0.35))
            }
            sourceFeedback.invalidateRaster()
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { DispatchQueue.main.async { [weak self] in self?.updateSourceFeedback() } }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { sourceFeedback.removeFromSuperview() }
            return accepted
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            updateSourceFeedback()
            needsDisplay = true
        }

        override func unmarkText() {
            super.unmarkText()
            updateSourceFeedback()
            needsDisplay = true
        }

        override func characterIndexForInsertion(at point: NSPoint) -> Int {
            guard let sourceLayout, !hasMarkedText() else { return super.characterIndexForInsertion(at: point) }
            return min(string.utf16.count, sourceLayout.offset(at: CGPoint(x: point.x / sourceScale, y: point.y / sourceScale)))
        }

        override func mouseDown(with event: NSEvent) {
            anchor = nil
            guard sourceLayout != nil, !hasMarkedText(), event.clickCount == 1,
                  !event.modifierFlags.contains(.shift) else { super.mouseDown(with: event); return }
            window?.makeFirstResponder(self)
            let offset = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            anchor = offset
            setSelectedRange(NSRange(location: offset, length: 0))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let anchor else { super.mouseDragged(with: event); return }
            let offset = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            setSelectedRange(NSRange(location: min(offset, anchor), length: abs(offset - anchor)))
        }

        override func mouseUp(with event: NSEvent) {
            if anchor == nil { super.mouseUp(with: event) }
            anchor = nil
        }

        var initialClick: CGPoint?
        var initialInsertionOffset: Int?
        var save: (() -> Void)?
        var cancel: (() -> Void)?

        override func layout() {
            super.layout()
            if sourceFeedback.frame != bounds || (usesSource && sourceFeedback.superview == nil) {
                updateSourceFeedback()
            }
            guard let click = initialClick, !bounds.isEmpty, let window else { return }
            initialClick = nil
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, window.makeFirstResponder(self) else { return }
                if let textContainer { layoutManager?.ensureLayout(for: textContainer) }
                let offset = initialInsertionOffset ?? characterIndexForInsertion(at: click)
                setSelectedRange(NSRange(location: min(offset, (string as NSString).length), length: 0))
                updateSourceFeedback()
            }
        }

        override func keyDown(with event: NSEvent) {
            if !hasMarkedText() {
                let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
                if modifiers == .command, event.charactersIgnoringModifiers == "\r" {
                    save?()
                    return
                }
                if modifiers.isEmpty, event.keyCode == 53 {
                    cancel?()
                    return
                }
            }
            super.keyDown(with: event)
        }
    }
}

private enum ReaderPDFObjectKey {
    case cut, copy, paste, delete, undo, redo
}

@MainActor
private final class ReaderPDFObjectMenu: NSObject {
    enum Action: Int {
        case cut, copy, replace, delete
        case markCompleted, markIncomplete
        case front, back, flipArrow, rotateLeft, rotateRight, rotateHalf

        var title: String {
            switch self {
            case .cut: String(appLocalized: "Cut")
            case .copy: String(appLocalized: "Copy")
            case .replace: String(appLocalized: "Replace…")
            case .delete: String(appLocalized: "Delete")
            case .markCompleted: String(appLocalized: "Mark as Completed")
            case .markIncomplete: String(appLocalized: "Mark as Incomplete")
            case .front: String(appLocalized: "Bring to Front")
            case .back: String(appLocalized: "Send to Back")
            case .flipArrow: String(appLocalized: "Flip Arrow")
            case .rotateLeft: String(appLocalized: "90° Left")
            case .rotateRight: String(appLocalized: "90° Right")
            case .rotateHalf: String(appLocalized: "180°")
            }
        }
    }

    struct Item {
        let action: Action
        let enabled: Bool

        init(_ action: Action, enabled: Bool) {
            self.action = action
            self.enabled = enabled
        }
    }

    private let groups: [[Item]]
    private let transforms: [Item]
    private let rotate: Bool?
    private let colors: ((ReaderPDFAnnotations.MarkupColor) -> Void)?
    private let perform: (Action) -> Void

    init(groups: [[Item]], transforms: [Item] = [], rotate: Bool? = nil,
         colors: ((ReaderPDFAnnotations.MarkupColor) -> Void)? = nil,
         perform: @escaping (Action) -> Void) {
        self.groups = groups
        self.transforms = transforms
        self.rotate = rotate
        self.colors = colors
        self.perform = perform
    }

    func popUp(with event: NSEvent, in view: ReaderPDFNavigationView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for group in groups where !group.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in group { add(item, to: menu) }
        }
        if !transforms.isEmpty || colors != nil || rotate != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in transforms { add(item, to: menu) }
        }
        if colors != nil {
            let submenu = NSMenu()
            for color in ReaderPDFAnnotations.MarkupColor.allCases {
                let item = submenu.addItem(withTitle: color.title, action: #selector(chooseColor(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = color.rawValue
            }
            menu.addItem(withTitle: String(appLocalized: "Color"), action: nil, keyEquivalent: "").submenu = submenu
        }
        if let rotate {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for action in [Action.rotateLeft, .rotateRight, .rotateHalf] {
                add(.init(action, enabled: rotate), to: submenu)
            }
            let item = menu.addItem(withTitle: String(appLocalized: "Rotate"), action: nil, keyEquivalent: "")
            item.submenu = submenu
            item.isEnabled = rotate
        }
        view.appendPagePaste(to: menu, at: view.convert(event.locationInWindow, from: nil))
        withExtendedLifetime(self) {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    private func add(_ entry: Item, to menu: NSMenu) {
        let key: String = switch entry.action {
        case .copy: "c"
        case .cut: "x"
        case .delete: String(KeyEquivalent.delete.character)
        default: ""
        }
        let item = menu.addItem(withTitle: entry.action.title, action: #selector(choose(_:)), keyEquivalent: key)
        item.target = self
        item.tag = entry.action.rawValue
        item.isEnabled = entry.enabled
        item.keyEquivalentModifierMask = entry.action == .delete ? [] : .command
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let action = Action(rawValue: item.tag) { perform(action) }
    }

    @objc private func chooseColor(_ item: NSMenuItem) {
        if let name = item.representedObject as? String, let color = ReaderPDFAnnotations.MarkupColor(rawValue: name) {
            colors?(color)
        }
    }
}

private struct ReaderPDFNoteDrag {
    let click: () -> Void
    let preview: (CGPoint?) -> Void
    let commit: (CGPoint) -> Void
    var resizeCursor: NSCursor? = nil
}

private struct ReaderPDFPlatformView: NSViewRepresentable {
    struct TextMarkup {
        let makeMarks: (PDFSelection?, ReaderPDFOCRSelection?) -> [ReaderPDFMark]
        let save: ([ReaderPDFMark]) -> Void
    }

    let view: ReaderPDFNavigationView
    let followLink: (PDFDestination) -> Void
    let openWebLink: (URL) -> Void
    let translateSelection: (() -> Void)?
    let readAloud: ((ReaderPDFSpeech.Origin) -> Void)?
    let placedCursor: () -> Void
    let addSelectionToNote: (() -> Void)?
    let canFindRecognizedWord: (PDFPage, CGPoint) -> Bool
    let findRecognizedWord: ReaderPDFNavigationView.RecognizedWordFinder?
    let annotateSelection: ((ReaderPDFMark.Kind) -> Void)?
    let highlightSelection: (ReaderTextMark.Color) -> Void
    let textMarkup: TextMarkup?
    let pickOutline: ((CGPoint) -> Void)?
    let selectAnnotation: ((CGPoint, Int) -> Bool)?
    let dragNote: ((CGPoint) -> ReaderPDFNoteDrag?)?
    let annotationCursor: ((CGPoint) -> NSCursor?)?
    let eraserCursor: NSCursor?
    let suppressDetectedDataHover: Bool
    let exitTool: (() -> Void)?
    let hoverBodyText: ((CGPoint?) -> Void)?
    let editingOverlayOwnsPointer: (CGPoint) -> Bool
    let forwardsEditorScroll: Bool
    let inlineTextDragCursor: () -> NSCursor?
    let editObject: ((ReaderPDFObjectKey) -> Bool)?
    let objectMenu: ((CGPoint) -> ReaderPDFObjectMenu?)?
    let pagePasteAction: (CGPoint) -> (() -> Void)?
    let ocrSelectionPage: (Int) -> ReaderPDFOCRSelection.Page?
    let loadOCRSelectionPages: ([Int]) async throws -> Void
    let selectsReaderWords: Bool
    let pane: ReaderPDFPaneContext?
    let turnWithArrow: ((Bool, Bool) -> Void)?
    let pansPDF: Bool
    let bookmarkGeometry: ReaderPDFScrollGeometry?
    let zoomBook: ReaderBookGeneration?
    let didNavigate: (Bool) -> Void

    @MainActor
    final class Coordinator {
        weak var view: ReaderPDFNavigationView?
        var pane: ReaderPDFPaneContext?
        var zoomBook: ReaderBookGeneration?
        var didNavigate: ((Bool) -> Void)?
        var turnWithArrow: ((Bool, Bool) -> Void)?
        private var pansPDF = false
        private var bookmarkGeometry: ReaderPDFScrollGeometry?
        private var panPoint: CGPoint?
        private var positionMouseDown = false
        private var cursorMouseDown: CGPoint?
        private var monitor: Any?
        private var ocrMouseDown: (point: CGPoint, anchor: ReaderPDFOCRSelection.Endpoint)?
        private struct MarkupDrag {
            let document: PDFDocument
            let page: PDFPage
            let origin: CGPoint
            let anchor: CGPoint
            var point: CGPoint
            var moved = false
            var marks: [ReaderPDFMark] = []
        }
        private var markupDrag: MarkupDrag?
        private var markupEdgeScroll: Task<Void, Never>?
        var textMarkup: TextMarkup?
        var pickOutline: ((CGPoint) -> Void)?
        var selectAnnotation: ((CGPoint, Int) -> Bool)?
        var dragNote: ((CGPoint) -> ReaderPDFNoteDrag?)?
        var annotationCursor: ((CGPoint) -> NSCursor?)?
        var eraserCursor: NSCursor?
        var suppressDetectedDataHover = false
        var exitTool: (() -> Void)?
        var hoverBodyText: ((CGPoint?) -> Void)?
        var editingOverlayOwnsPointer: ((CGPoint) -> Bool)?
        var forwardsEditorScroll = false
        var inlineTextDragCursor: (() -> NSCursor?)?
        var editObject: ((ReaderPDFObjectKey) -> Bool)?
        var objectMenu: ((CGPoint) -> ReaderPDFObjectMenu?)?
        private var appliedAnnotationCursor: NSCursor?
        private var annotationTrackingArea: NSTrackingArea?
        private var noteDrag: (origin: CGPoint, interaction: ReaderPDFNoteDrag, moved: Bool)?

        func update(view: ReaderPDFNavigationView, pane: ReaderPDFPaneContext?, didNavigate: @escaping (Bool) -> Void,
                    turnWithArrow: ((Bool, Bool) -> Void)?,
                    pansPDF: Bool, bookmarkGeometry: ReaderPDFScrollGeometry?) {
            self.view = view
            self.pane = pane
            self.didNavigate = didNavigate
            self.turnWithArrow = turnWithArrow
            self.pansPDF = pansPDF
            self.bookmarkGeometry = bookmarkGeometry
            if !pansPDF { endPan() }
            if pansPDF { endNoteDrag() }
            view.updateViewportCursor = { [weak self, weak view] point in
                guard let self, let view else { return false }
                return refreshViewportCursor(at: point, in: view)
            }
            view.refreshViewportHover = { [weak self] in
                guard let self, hoverBodyText != nil else { return }
                // The clip view also moves during inertial scrolling without a new pointer event.
                refreshAnnotationCursor()
            }
            if textMarkup == nil {
                endMarkupDrag()
                if view.previewOCRMarkup != nil { view.clearOCRSelection() }
                view.previewOCRMarkup = nil
            } else {
                view.previewOCRMarkup = { [weak self, weak view] selection in
                    guard let self, let view, let textMarkup else { return }
                    view.previewTextMarkup(textMarkup.makeMarks(nil, selection))
                }
            }
            if !view.selectsReaderWords { ocrMouseDown = nil }
            if pane?.isVisible != true && turnWithArrow == nil && !view.selectsReaderWords
                && selectAnnotation == nil && dragNote == nil && annotationCursor == nil && eraserCursor == nil
                && !suppressDetectedDataHover && exitTool == nil && editObject == nil && objectMenu == nil {
                stop()
                return
            }
            if annotationTrackingArea == nil {
                let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited,
                                                                .mouseMoved, .cursorUpdate, .enabledDuringMouseDrag],
                                          owner: view, userInfo: nil)
                view.addTrackingArea(area)
                annotationTrackingArea = area
            }
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown,
                                                                      .scrollWheel, .keyDown, .magnify, .mouseMoved,
                                                                      .mouseEntered, .mouseExited, .cursorUpdate]) { [weak self] event in
                    guard let self else { return event }
                    switch event.type {
                    case .leftMouseUp, .leftMouseDragged: self.view?.dictionaryPress.update(event)
                    case .leftMouseDown, .rightMouseDown, .scrollWheel, .magnify, .keyDown: self.view?.dictionaryPress.cancel()
                    default: break
                    }
                    if handleAnnotationHover(event) { return nil }
                    if event.window === self.view?.window {
                        // PDFKit and SwiftUI can set their own cursors while dispatching these events.
                        switch event.type {
                        case .mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate,
                             .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown, .scrollWheel, .magnify:
                            DispatchQueue.main.async { [weak self] in self?.refreshAnnotationCursor() }
                        default: break
                        }
                    }
                    switch event.type {
                    case .mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate:
                        return event
                    default: break
                    }
                    if event.window === self.view?.window {
                        switch event.type {
                        case .leftMouseDown, .leftMouseUp, .keyDown: self.view?.scheduleFormCalculation()
                        default: break
                        }
                    }
                    if event.type == .leftMouseDown, let pickOutline, let pdf = self.view,
                       let point = textClickPoint(event, view: pdf) {
                        if event.clickCount == 2 { pickOutline(point) }
                        return nil
                    }
                    if event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
                       !pansPDF, let pdf = self.view, let location = textClickPoint(event, view: pdf),
                       editingOverlayOwnsPointer?(location) == true {
                        // The overlay owns the press until it resolves the tap or drag.
                        ocrMouseDown = nil
                        positionMouseDown = false
                        cursorMouseDown = nil
                        pane?.activate()
                        return event
                    }
                    if event.type == .leftMouseDown, !pansPDF, eraserCursor == nil, clicksEditableFormField(event) {
                        // Let PDFKit end the previous field and focus the clicked one in the same event.
                        ocrMouseDown = nil
                        endMarkupDrag()
                        positionMouseDown = false
                        pane?.activate()
                        return event
                    }
                    if handleToolEscape(event) || handleObjectMenu(event) || handlePan(event)
                        || handleMarkupDrag(event) || handleNoteDrag(event) || handleMagnification(event) {
                        return nil
                    }
                    if let pdf = self.view, event.window === pdf.window {
                        if event.type == .leftMouseDown, textMarkup == nil, (1...2).contains(event.clickCount),
                           let location = textClickPoint(event, view: pdf), selectAnnotation?(location, event.clickCount) == true {
                            ocrMouseDown = nil
                            pane?.activate()
                            return nil
                        }
                    }
                    if handlePageKey(event) { return nil }
                    if event.type == .scrollWheel { return handleWheel(event) ? nil : event }
                    if event.type == .leftMouseDown {
                        receive(event)
                        if handleWord(event) || handleOCRDrag(event) { return nil }
                    } else {
                        if handleOCRDrag(event) { return nil }
                        receive(event)
                    }
                    return event
                }
            }
            refreshAnnotationCursor(updatesHover: false)
        }

        private func handleAnnotationHover(_ event: NSEvent) -> Bool {
            guard pickOutline != nil || eraserCursor != nil || suppressDetectedDataHover,
                  let view, let window = view.window, event.window === window, window.isKeyWindow,
                  !view.isHiddenOrHasHiddenAncestor else { return false }
            switch event.type {
            case .mouseEntered, .mouseMoved, .cursorUpdate:
                let point = view.convert(event.locationInWindow, from: nil)
                if pickOutline != nil || eraserCursor != nil { return refreshViewportCursor(at: point, in: view) }
                guard view.bounds.contains(point), acceptsPagePointer(at: point, in: view) else { return false }
                // Resolve the annotation cursor before PDFKit can present a detected time or date.
                refreshAnnotationCursor(at: event.locationInWindow)
                return true
            default:
                return false
            }
        }

        private func refreshAnnotationCursor(at location: CGPoint? = nil, updatesHover: Bool = true) {
            guard let view, let window = view.window, window.isKeyWindow, !view.isHiddenOrHasHiddenAncestor else {
                if updatesHover { hoverBodyText?(nil) }
                restoreAnnotationCursor()
                return
            }
            let pointInWindow = location ?? window.mouseLocationOutsideOfEventStream
            let point = view.convert(pointInWindow, from: nil)
            let dragCursor = inlineTextDragCursor?()
            // This refresh follows PDFKit's event dispatch, including its own cursor updates.
            if panPoint == nil, noteDrag == nil, dragCursor == nil,
               ReaderSidebarResizeInput.Handle.claimCursor(at: pointInWindow, in: window) {
                if updatesHover { hoverBodyText?(nil) }
                appliedAnnotationCursor = nil
                return
            }
            if refreshViewportCursor(at: point, in: view) { return }
            let onPage = acceptsPagePointer(at: point, in: view)
            if updatesHover { hoverBodyText?(onPage ? point : nil) }
            if let drag = noteDrag, let cursor = drag.interaction.resizeCursor ?? (drag.moved ? .closedHand : nil) {
                applyAnnotationCursor(cursor)
                return
            }
            if let cursor = dragCursor {
                applyAnnotationCursor(cursor)
                return
            }
            guard onPage else {
                restoreAnnotationCursor()
                return
            }
            if let cursor = annotationCursor?(point) {
                applyAnnotationCursor(cursor)
            } else if suppressDetectedDataHover {
                let overText = view.selectsReaderWords && view.page(for: point, nearest: false).map { page in
                    page.characterIndex(at: view.convert(point, to: page)) != NSNotFound
                } == true
                applyAnnotationCursor(overText ? .iBeam : .arrow)
            } else {
                restoreAnnotationCursor()
            }
        }

        private func refreshViewportCursor(at point: CGPoint, in view: ReaderPDFNavigationView) -> Bool {
            guard view.window?.isKeyWindow == true, !view.isHiddenOrHasHiddenAncestor else { return false }
            if panPoint != nil {
                applyAnnotationCursor(.closedHand)
                return true
            }
            if pickOutline != nil, acceptsPagePointer(at: point, in: view) {
                applyAnnotationCursor(ReaderPDFToolCursor.outlineDestination)
                return true
            }
            guard let cursor = eraserCursor ?? (pansPDF ? .openHand : nil),
                  view.bounds.contains(point), isPagePointer(at: point, in: view) else { return false }
            applyAnnotationCursor(cursor)
            return true
        }

        private func applyAnnotationCursor(_ cursor: NSCursor) {
            cursor.set()
            appliedAnnotationCursor = cursor
        }

        private func restoreAnnotationCursor() {
            if let appliedAnnotationCursor, NSCursor.current === appliedAnnotationCursor { NSCursor.arrow.set() }
            appliedAnnotationCursor = nil
        }

        private func handleToolEscape(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let view, let window = view.window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil, !view.isHiddenOrHasHiddenAncestor, let exitTool else { return false }
            // Escape first dismisses any active input-method composition.
            if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
            if !event.isARepeat {
                endMarkupDrag()
                if textMarkup != nil {
                    ocrMouseDown = nil
                    view.clearOCRSelection()
                    view.previewTextMarkup([])
                }
                endNoteDrag()
                endPan()
                exitTool()
            }
            return true
        }

        private func handleMagnification(_ event: NSEvent) -> Bool {
            guard event.type == .magnify, let view, event.window === view.window,
                  view.document?.isLocked == false, !view.isHiddenOrHasHiddenAncestor,
                  acceptsPagePointer(at: view.convert(event.locationInWindow, from: nil), in: view) else { return false }
            pane?.activate()
            if event.magnification != 0 {
                view.setReadingZoom(view.scaleFactor * (1 + event.magnification))
                if let zoomBook { view.saveReadingZoom(for: zoomBook) }
            }
            return true
        }

        private func handleNoteDrag(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window else { return false }
            switch event.type {
            case .leftMouseDown:
                guard event.clickCount == 1, let point = textClickPoint(event, view: view),
                      let interaction = dragNote?(point) else { return false }
                ocrMouseDown = nil
                pane?.activate()
                noteDrag = (point, interaction, false)
            case .leftMouseDragged:
                guard var drag = noteDrag else { return false }
                let point = view.convert(event.locationInWindow, from: nil)
                if !drag.moved { drag.moved = hypot(point.x - drag.origin.x, point.y - drag.origin.y) >= 4 }
                noteDrag = drag
                if drag.moved { drag.interaction.preview(point) }
                refreshAnnotationCursor()
            case .leftMouseUp:
                guard let drag = noteDrag else { return false }
                if drag.moved { drag.interaction.commit(view.convert(event.locationInWindow, from: nil)) }
                else { drag.interaction.click() }
                endNoteDrag()
                refreshAnnotationCursor()
            case .keyDown:
                guard event.keyCode == 53, noteDrag != nil else { return false }
                endNoteDrag()
            default: return false
            }
            return true
        }

        private func endNoteDrag() {
            guard let drag = noteDrag else { return }
            noteDrag = nil
            drag.interaction.preview(nil)
        }

        private func handlePan(_ event: NSEvent) -> Bool {
            guard (pansPDF || panPoint != nil), let view, let window = view.window, event.window === window else { return false }
            switch event.type {
            case .leftMouseDown:
                guard window.contentLayoutRect.contains(event.locationInWindow),
                      textClickPoint(event, view: view) != nil else { return false }
                ocrMouseDown = nil
                endMarkupDrag()
                panPoint = event.locationInWindow
                endFieldEditing(in: window, focusing: view)
                applyAnnotationCursor(.closedHand)
                pane?.activate()
                return true
            case .leftMouseDragged:
                guard let origin = panPoint else { return false }
                let point = event.locationInWindow
                view.panReadingViewport(from: origin, to: point) { [weak self] in self?.didNavigate?(false) }
                panPoint = point
                return true
            case .leftMouseUp:
                guard panPoint != nil else { return false }
                endPan()
                return true
            case .keyDown where event.keyCode == 53 && pansPDF:
                endPan()
                return false
            default: return false
            }
        }

        private func endPan() {
            guard panPoint != nil else { return }
            panPoint = nil
            restoreAnnotationCursor()
        }

        private func endFieldEditing(in window: NSWindow, focusing view: PDFView) {
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
                window.makeFirstResponder(view)
            }
        }

        private func handleWord(_ event: NSEvent) -> Bool {
            guard textMarkup == nil, event.type == .leftMouseDown, event.clickCount == 2, let view,
                  let point = textClickPoint(event, view: view) else { return false }
            ocrMouseDown = nil
            return view.selectReaderWord(at: point)
        }

        private func textClickPoint(_ event: NSEvent, view: ReaderPDFNavigationView) -> CGPoint? {
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let window = view.window, event.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
            let point = view.convert(event.locationInWindow, from: nil)
            return acceptsPagePointer(at: point, in: view) ? point : nil
        }

        private func clicksEditableFormField(_ event: NSEvent) -> Bool {
            guard !event.modifierFlags.contains(.control), let view, let window = view.window,
                  event.window === window, !view.isHiddenOrHasHiddenAncestor,
                  window.contentLayoutRect.contains(event.locationInWindow) else { return false }
            let point = view.convert(event.locationInWindow, from: nil)
            guard isPagePointer(at: point, in: view), let page = view.page(for: point, nearest: false) else { return false }
            let pagePoint = view.convert(point, to: page)
            return page.annotations.contains {
                $0.type == "Widget" && !$0.isReadOnly && $0.shouldDisplay && $0.bounds.contains(pagePoint)
            }
        }

        private func acceptsPagePointer(at point: CGPoint, in view: ReaderPDFNavigationView) -> Bool {
            guard isPagePointer(at: point, in: view),
                  let parent = view.superview, let hit = view.hitTest(view.convert(point, to: parent)),
                  !(hit is NSTextView), !(hit is NSControl), !(hit is NSScroller) else { return false }
            return true
        }

        private func isPagePointer(at point: CGPoint, in view: ReaderPDFNavigationView) -> Bool {
            view.visibleRect.contains(point) && !isOverlaidControl(at: point, in: view)
        }

        private func handleMarkupDrag(_ event: NSEvent) -> Bool {
            guard let textMarkup, let view, let window = view.window, event.window === window,
                  window.isKeyWindow, !view.isHiddenOrHasHiddenAncestor else { return false }
            switch event.type {
            case .leftMouseDown:
                endMarkupDrag()
                guard let origin = textClickPoint(event, view: view), let document = view.document,
                      let page = view.page(for: origin, nearest: false) else { return false }
                let anchor = view.convert(origin, to: page)
                if let annotation = page.annotation(at: anchor), annotation.type == "Link" || annotation.type == "Widget" {
                    return false
                }
                if view.ocrDragOrigin(at: origin) != nil { return false }
                guard page.numberOfCharacters > 0 else { return false }
                ocrMouseDown = nil
                view.clearSelection()
                view.clearOCRSelection()
                view.clearPassageHighlights()
                window.makeFirstResponder(view)
                pane?.activate()
                if event.clickCount == 2, let word = page.selectionForWord(at: anchor) {
                    textMarkup.save(textMarkup.makeMarks(word, nil))
                } else if event.clickCount == 1 {
                    markupDrag = .init(document: document, page: page, origin: origin, anchor: anchor, point: origin)
                }
            case .leftMouseDragged:
                guard let drag = markupDrag else { return false }
                let point = view.convert(event.locationInWindow, from: nil)
                if drag.moved || hypot(point.x - drag.origin.x, point.y - drag.origin.y) >= 4 {
                    updateMarkupDrag(to: point)
                    if !drag.moved { didNavigate?(false) }
                    if markupEdgeScroll == nil { scrollMarkupDragAtEdge() }
                }
            case .leftMouseUp:
                guard let drag = markupDrag else { return false }
                let point = view.convert(event.locationInWindow, from: nil)
                if drag.moved || hypot(point.x - drag.origin.x, point.y - drag.origin.y) >= 4 {
                    if point != drag.point || !drag.moved { updateMarkupDrag(to: point) }
                    if let marks = markupDrag?.marks, !marks.isEmpty { textMarkup.save(marks) }
                } else if let location = textClickPoint(event, view: view) {
                    _ = selectAnnotation?(location, 1)
                }
                endMarkupDrag()
            default:
                return false
            }
            return true
        }

        private func updateMarkupDrag(to point: CGPoint) {
            guard var drag = markupDrag, let view, let textMarkup, view.document === drag.document else {
                endMarkupDrag()
                return
            }
            let bounds = view.bounds
            let endpoint = CGPoint(x: min(max(point.x, bounds.minX + 1), bounds.maxX - 1),
                                   y: min(max(point.y, bounds.minY + 1), bounds.maxY - 1))
            let selection = view.page(for: endpoint, nearest: true).flatMap { page in
                drag.document.selection(from: drag.page, at: drag.anchor, to: page, at: view.convert(endpoint, to: page))
            }
            drag.point = point
            drag.moved = true
            drag.marks = textMarkup.makeMarks(selection, nil)
            markupDrag = drag
            view.previewTextMarkup(drag.marks)
        }

        private func scrollMarkupDragAtEdge() {
            markupEdgeScroll = Task { [weak self] in
                var lastTurn = ContinuousClock.now
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    guard let self, let drag = markupDrag, let view else { return }
                    guard view.window?.isKeyWindow == true, view.document === drag.document else {
                        endMarkupDrag()
                        return
                    }
                    if view.scrollTextSelectionAtEdge(drag.point, lastTurn: &lastTurn) {
                        updateMarkupDrag(to: drag.point)
                    }
                }
            }
        }

        private func endMarkupDrag() {
            guard markupDrag != nil else { return }
            markupDrag = nil
            markupEdgeScroll?.cancel()
            markupEdgeScroll = nil
            view?.previewTextMarkup([])
        }

        private func handleOCRDrag(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
            let point = view.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown:
                ocrMouseDown = nil
                guard (event.clickCount == 1 || (textMarkup != nil && event.clickCount == 2)),
                      pane?.isReading != false, let point = textClickPoint(event, view: view),
                      let anchor = view.ocrDragOrigin(at: point) else { return false }
                ocrMouseDown = (point, anchor)
            case .leftMouseDragged:
                guard let down = ocrMouseDown else { return false }
                if view.isSelectingOCR {
                    view.moveOCRDrag(to: point)
                } else if hypot(point.x - down.point.x, point.y - down.point.y) >= 4 {
                    window.makeFirstResponder(view)
                    view.beginOCRDrag(anchor: down.anchor, at: point)
                    didNavigate?(false)
                }
            case .leftMouseUp:
                guard ocrMouseDown != nil else { return false }
                ocrMouseDown = nil
                if view.isSelectingOCR {
                    view.moveOCRDrag(to: point)
                    if let textMarkup {
                        view.endOCRDrag { [weak view] selection in
                            textMarkup.save(textMarkup.makeMarks(nil, selection))
                            view?.clearOCRSelection()
                            view?.previewTextMarkup([])
                        }
                    } else {
                        view.endOCRDrag()
                    }
                } else {
                    if textMarkup != nil, let location = textClickPoint(event, view: view) {
                        _ = selectAnnotation?(location, 1)
                    }
                    receive(event)
                }
            case .keyDown:
                guard event.keyCode == 53, ocrMouseDown != nil || view.isSelectingOCR else { return false }
                ocrMouseDown = nil
                view.clearOCRSelection()
            default:
                return false
            }
            return true
        }

        private func handlePageKey(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, let view, let window = view.window, event.window === window,
                  !view.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil,
                  let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                  !(responder is NSTextView) else { return false }
            let key = event.charactersIgnoringModifiers
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers == .option, event.keyCode == 123 || event.keyCode == 124 {
                return view.moveReadingCursor(forward: event.keyCode == 124)
            }
            if key?.lowercased() == "z", !event.isARepeat {
                if modifiers == .command { return editObject?(.undo) == true }
                if modifiers == [.command, .shift] { return editObject?(.redo) == true }
            }
            if modifiers == .command, !event.isARepeat {
                switch key?.lowercased() {
                case "c": return editObject?(.copy) == true || view.copySelectedReaderText()
                case "x": return editObject?(.cut) == true
                case "v": return editObject?(.paste) == true
                default: return false
                }
            }
            guard modifiers.isEmpty else { return false }
            if ReaderPDFDeleteShortcut.matches(event), editObject?(.delete) == true {
                return true
            }
            guard let turnWithArrow, let key, key.count == 1, let character = key.first else { return false }
            let directions = ReaderPageArrowKeys.directions(includesVerticalKeys: true,
                                                           spaceTurnsRight: responder is NSControl ? nil : true)
            guard let forward = directions[KeyEquivalent(character)] else { return false }
            pane?.activate()
            turnWithArrow(forward, event.isARepeat)
            return true
        }

        private func handleObjectMenu(_ event: NSEvent) -> Bool {
            let controlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
            guard event.type == .rightMouseDown || controlClick, let objectMenu, let view, let window = view.window,
                  event.window === window, !view.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil,
                  window.contentLayoutRect.contains(event.locationInWindow) else { return false }
            let point = view.convert(event.locationInWindow, from: nil)
            guard isPagePointer(at: point, in: view) else { return false }
            // The Metal surface can receive the mouse event before the PDF responder.
            if view.presentSelectionActions(at: point) {
                pane?.activate()
                return true
            }
            // An annotation or image has priority over the word underneath it.
            guard let menu = objectMenu(point) else {
                if view.presentWordActions(at: point) {
                    pane?.activate()
                    return true
                }
                guard view.pagePasteAction?(point) != nil, let menu = view.defaultPageMenu(for: event, at: point) else {
                    return false
                }
                pane?.activate()
                window.makeFirstResponder(view)
                NSMenu.popUpContextMenu(menu, with: event, for: view)
                return true
            }
            pane?.activate()
            window.makeFirstResponder(view)
            menu.popUp(with: event, in: view)
            return true
        }

        func stop() {
            view?.dictionaryPress.cancel()
            endPan()
            endNoteDrag()
            restoreAnnotationCursor()
            view?.updateViewportCursor = nil
            view?.refreshViewportHover = nil
            positionMouseDown = false
            endMarkupDrag()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if let annotationTrackingArea {
                view?.removeTrackingArea(annotationTrackingArea)
                self.annotationTrackingArea = nil
            }
        }

        private func isOverlaidControl(at point: CGPoint, in view: PDFView) -> Bool {
            if let content = view.window?.contentView,
               ReaderPDFOverlayRegion.Region.contains(view.convert(point, to: nil), in: content) { return true }
            let bottom = view.isFlipped ? view.bounds.maxY - point.y : point.y - view.bounds.minY
            let top = view.bounds.height - bottom
            return bookmarkGeometry?.corners.values.contains { $0.contains(CGPoint(x: point.x, y: top)) } == true
        }

        private func handleWheel(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window,
                  !view.isHiddenOrHasHiddenAncestor,
                  view.visibleRect.contains(view.convert(event.locationInWindow, from: nil)) else { return false }
            if let content = window.contentView,
               ReaderPDFOverlayRegion.Region.contains(event.locationInWindow, in: content) { return false }
            if event.momentumPhase.isEmpty { pane?.activate() }
            guard pane?.isReading != false, !event.modifierFlags.contains(.command) else { return false }
            if view.ignoresScrollMomentum(event) { return true }
            guard event.scrollingDeltaY != 0 || event.scrollingDeltaX != 0 else { return false }
            didNavigate?(true)
            if forwardsEditorScroll, let scrollView = view.documentView?.enclosingScrollView {
                scrollView.scrollWheel(with: event)
                return true
            }
            return false // Let the native view handle the original wheel event.
        }

        private func receive(_ event: NSEvent) {
            guard let view, let window = view.window, event.window === window,
                  !view.isHiddenOrHasHiddenAncestor else { return }
            if event.type == .keyDown {
                let keys: [KeyEquivalent] = [.space, .leftArrow, .rightArrow, .upArrow, .downArrow, .pageUp, .pageDown, .home, .end]
                guard let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                      keys.contains(where: { String($0.character) == event.charactersIgnoringModifiers }) else { return }
                pane?.activate()
                didNavigate?(false)
                return
            }
            if event.type == .leftMouseDown || event.type == .leftMouseDragged { cursorMouseDown = nil }
            defer { if event.type == .leftMouseUp { cursorMouseDown = nil } }
            if positionMouseDown && event.type == .leftMouseDragged { return }
            if event.type == .leftMouseUp && positionMouseDown {
                positionMouseDown = false
                return
            }
            let point = view.convert(event.locationInWindow, from: nil)
            guard view.visibleRect.contains(point) else { return }
            if event.type != .leftMouseDragged, let content = window.contentView,
               ReaderPDFOverlayRegion.Region.contains(event.locationInWindow, in: content) { return }
            switch event.type {
            case .leftMouseDown:
                positionMouseDown = isOverlaidControl(at: point, in: view)
                if positionMouseDown { return }
                let plainClick = event.clickCount == 1 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                if plainClick {
                    if textMarkup == nil, eraserCursor == nil, pane?.isReading != false, view.selectsReaderWords {
                        cursorMouseDown = textClickPoint(event, view: view)
                        if let down = cursorMouseDown, let page = view.page(for: down, nearest: false) {
                            let hit = view.convert(down, to: page)
                            view.dictionaryPress.begin(event) { [weak self, weak view, weak page] in
                                guard let self, let view, let page, view.window?.isKeyWindow == true,
                                      !view.isHiddenOrHasHiddenAncestor, view.document === page.document,
                                      view.page(for: down, nearest: false) === page,
                                      view.convert(down, to: page) == hit, textMarkup == nil,
                                      eraserCursor == nil, pane?.isReading != false, !pansPDF else { return }
                                if view.lookupAtPress(at: down) { cursorMouseDown = nil }
                            }
                        }
                    }
                    endFieldEditing(in: window, focusing: view)
                    view.clearOCRSelection()
                }
                pane?.activate()
                if let parent = view.superview, view.hitTest(parent.convert(event.locationInWindow, from: nil)) is NSScroller {
                    didNavigate?(false)
                }
            case .leftMouseUp:
                if let down = cursorMouseDown, hypot(point.x - down.x, point.y - down.y) < 4,
                   view.currentSelection?.string?.isEmpty != false {
                    view.placeReadingCursor(at: point)
                }
            case .leftMouseDragged:
                if pane?.isReading != false { didNavigate?(false) }
            case .rightMouseDown:
                pane?.activate()
            default: break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> ReaderPDFNavigationView {
        view.preservesSidebarViewport = true
        view.backgroundColor = ReaderPDFNavigationView.readingBackgroundColor
        return view
    }
    func updateNSView(_ view: ReaderPDFNavigationView, context: Context) {
        view.followInternalLink = followLink
        view.openExternalLink = openWebLink
        view.translateSelection = translateSelection
        view.readAloud = readAloud
        view.onReadingCursor = placedCursor
        view.addSelectionToNote = addSelectionToNote
        view.canFindRecognizedWord = canFindRecognizedWord
        view.findRecognizedWord = findRecognizedWord
        view.annotateSelection = annotateSelection
        view.highlightSelection = highlightSelection
        context.coordinator.textMarkup = textMarkup
        context.coordinator.pickOutline = pickOutline
        context.coordinator.selectAnnotation = selectAnnotation
        context.coordinator.dragNote = dragNote
        context.coordinator.annotationCursor = annotationCursor
        context.coordinator.eraserCursor = eraserCursor
        context.coordinator.suppressDetectedDataHover = suppressDetectedDataHover
        context.coordinator.exitTool = exitTool
        context.coordinator.hoverBodyText = hoverBodyText
        context.coordinator.editingOverlayOwnsPointer = editingOverlayOwnsPointer
        context.coordinator.forwardsEditorScroll = forwardsEditorScroll
        context.coordinator.inlineTextDragCursor = inlineTextDragCursor
        context.coordinator.editObject = editObject
        context.coordinator.objectMenu = objectMenu
        view.pagePasteAction = pagePasteAction
        view.ocrSelectionPage = ocrSelectionPage
        view.loadOCRSelectionPages = loadOCRSelectionPages
        view.selectsReaderWords = selectsReaderWords
        let erasing = eraserCursor != nil
        if view.isInMarkupMode != erasing { view.isInMarkupMode = erasing }
        context.coordinator.zoomBook = zoomBook
        context.coordinator.update(view: view, pane: pane, didNavigate: didNavigate,
                                   turnWithArrow: turnWithArrow, pansPDF: pansPDF, bookmarkGeometry: bookmarkGeometry)
    }

    static func dismantleNSView(_ view: ReaderPDFNavigationView, coordinator: Coordinator) {
        view.followInternalLink = nil
        view.openExternalLink = nil
        view.translateSelection = nil
        view.readAloud = nil
        view.onReadingCursor = nil
        view.addSelectionToNote = nil
        view.canFindRecognizedWord = nil
        view.findRecognizedWord = nil
        view.annotateSelection = nil
        view.highlightSelection = nil
        coordinator.textMarkup = nil
        view.previewOCRMarkup = nil
        coordinator.pickOutline = nil
        coordinator.selectAnnotation = nil
        coordinator.dragNote = nil
        coordinator.annotationCursor = nil
        coordinator.eraserCursor = nil
        coordinator.suppressDetectedDataHover = false
        coordinator.exitTool = nil
        coordinator.hoverBodyText = nil
        coordinator.editingOverlayOwnsPointer = nil
        coordinator.inlineTextDragCursor = nil
        coordinator.editObject = nil
        coordinator.objectMenu = nil
        view.pagePasteAction = nil
        view.ocrSelectionPage = nil
        view.loadOCRSelectionPages = nil
        view.selectsReaderWords = false
        view.isInMarkupMode = false
        coordinator.stop()
    }
}
#else
private final class ReaderPDFPencilCanvas: PKCanvasView {
    weak var page: PDFPage?
    var consumedStrokes = 0
    var isUsingTool = false
}

private final class ReaderPDFPencilPageOverlay: ReaderPDFArtworkPage {
    var canvas: ReaderPDFPencilCanvas?
}

@MainActor
private final class ReaderPDFPencilOverlay: NSObject, PKCanvasViewDelegate, PDFPageOverlayViewProvider {
    private weak var pencilView: PDFView?
    private var onPencil: (([[CGPoint]], PDFPage) -> Void)?
    private var pencilStyle = ReaderPDFPenStyle(width: 2)
    private let overlays = NSHashTable<ReaderPDFPencilPageOverlay>.weakObjects()

    func configure(in view: PDFView, style: ReaderPDFPenStyle, onStroke: (([[CGPoint]], PDFPage) -> Void)?) {
        let enabled = onStroke != nil
        let changed = (onPencil != nil) != enabled || pencilStyle != style
        onPencil = onStroke
        pencilView = enabled ? view : nil
        pencilStyle = style
        if changed {
            for overlay in overlays.allObjects { updateCanvas(in: overlay) }
        }
        if view.isInMarkupMode != enabled { view.isInMarkupMode = enabled }
    }

    private var pencilTool: PKInkingTool {
        let color = pencilStyle.color.map { UIColor(cgColor: $0.cgColor) } ?? .black
        return PKInkingTool(.pen, color: color.withAlphaComponent(color.cgColor.alpha * pencilStyle.opacity),
                            width: pencilStyle.width)
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        let overlay = ReaderPDFPencilPageOverlay(frame: .zero)
        guard let reader = view as? ReaderPDFNavigationView else { return nil }
        reader.artwork.attach(overlay, to: page, in: reader)
        overlay.accessibilityElementsHidden = true
        overlay.isUserInteractionEnabled = false
        return overlay
    }

    func pdfView(_ view: PDFView, willDisplayOverlayView overlay: UIView, for page: PDFPage) {
        guard let overlay = overlay as? ReaderPDFPencilPageOverlay else { return }
        overlays.add(overlay)
        updateCanvas(in: overlay)
    }

    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlay: UIView, for page: PDFPage) {
        guard let overlay = overlay as? ReaderPDFPencilPageOverlay else { return }
        if let canvas = overlay.canvas { canvasViewDrawingDidChange(canvas) }
        removeCanvas(from: overlay)
        overlays.remove(overlay)
    }

    private func updateCanvas(in overlay: ReaderPDFPencilPageOverlay) {
        guard onPencil != nil else { removeCanvas(from: overlay); return }
        if let canvas = overlay.canvas {
            canvas.tool = pencilTool
            return
        }
        let canvas = ReaderPDFPencilCanvas(frame: overlay.bounds)
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.page = overlay.page
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.pinchGestureRecognizer?.isEnabled = false
        canvas.drawingPolicy = .pencilOnly
        canvas.tool = pencilTool
        canvas.delegate = self
        overlay.isUserInteractionEnabled = true
        overlay.addSubview(canvas)
        overlay.canvas = canvas
    }

    private func removeCanvas(from overlay: ReaderPDFPencilPageOverlay) {
        overlay.isUserInteractionEnabled = false
        overlay.canvas?.delegate = nil
        overlay.canvas?.removeFromSuperview()
        overlay.canvas = nil
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        (canvasView as? ReaderPDFPencilCanvas)?.isUsingTool = true
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        (canvasView as? ReaderPDFPencilCanvas)?.isUsingTool = false
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard let canvas = canvasView as? ReaderPDFPencilCanvas, let page = canvas.page,
              let view = pencilView, canvas.isDescendant(of: view), page.document === view.document else { return }
        let strokes = canvas.drawing.strokes
        guard strokes.count > canvas.consumedStrokes else { return }
        let paths = strokes.dropFirst(canvas.consumedStrokes).compactMap { stroke -> [CGPoint]? in
            let last = CGFloat(stroke.path.count - 1)
            guard last > 0 else { return nil }
            let segments = min(Int(last) * 2, ReaderPDFMark.maximumPathPoints - 1)
            return (0...segments).map { index in
                let point = stroke.path.interpolatedLocation(at: CGFloat(index) * last / CGFloat(segments))
                    .applying(stroke.transform)
                return view.convert(canvas.convert(point, to: view), to: page)
            }
        }
        canvas.consumedStrokes = strokes.count
        if !canvas.isUsingTool {
            canvas.consumedStrokes = 0
            canvas.drawing = PKDrawing()
        }
        onPencil?(paths, page)
    }
}

private final class ReaderPDFMenuController: UIViewController {
    let pdf: ReaderPDFNavigationView
    let surface: ReaderPageKeySurface

    init(pdf: ReaderPDFNavigationView) {
        self.pdf = pdf
        pdf.extendsUnderSystemBars = UIDevice.current.userInterfaceIdiom == .pad
        surface = ReaderPageKeySurface(pdf)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() { view = surface }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        pdf.updateSelectionMenu(builder)
    }
}

private struct ReaderPDFPlatformView: UIViewControllerRepresentable {
    let view: ReaderPDFNavigationView
    let followLink: (PDFDestination) -> Void
    let openWebLink: (URL) -> Void
    let translateSelection: (() -> Void)?
    let readAloud: ((ReaderPDFSpeech.Origin) -> Void)?
    let placedCursor: (() -> Void)?
    let addSelectionToNote: (() -> Void)?
    let canFindRecognizedWord: (PDFPage, CGPoint) -> Bool
    let findRecognizedWord: ReaderPDFNavigationView.RecognizedWordFinder?
    let annotateSelection: ((ReaderPDFMark.Kind) -> Void)?
    let ocrSelectionPage: (Int) -> ReaderPDFOCRSelection.Page?
    let loadOCRSelectionPages: ([Int]) async throws -> Void
    let selectsReaderWords: Bool
    let markupColorAction: (CGPoint) -> ((ReaderPDFAnnotations.MarkupColor) -> Void)?
    let selectAnnotation: ((CGPoint) -> Bool)?
    let toggleControls: (() -> Void)?
    let pencilOverlay: ReaderPDFPencilOverlay
    let pencilStyle: ReaderPDFPenStyle
    let onPencil: (([[CGPoint]], PDFPage) -> Void)?
    let turnPage: ((Bool, PDFPageTurnViewport?) -> Void)?
    let slideDestination: (Bool) -> PDFPage?
    let usesVerticalPageKeys: Bool
    let didNavigate: (() -> Void)?

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let tap = UITapGestureRecognizer()
        let edgeTap = UITapGestureRecognizer()
        let pan = UIPanGestureRecognizer()
        let wordPress = UILongPressGestureRecognizer()
        let ocrHandlePan = UIPanGestureRecognizer()
        var toggleControls: (() -> Void)?
        var didNavigate: (() -> Void)?
        var turnPage: ((Bool, PDFPageTurnViewport?) -> Void)?
        var slideDestination: ((Bool) -> PDFPage?)?
        var markupColorAction: ((CGPoint) -> ((ReaderPDFAnnotations.MarkupColor) -> Void)?)?
        var selectAnnotation: ((CGPoint) -> Bool)?
        weak var surface: ReaderPageKeySurface?
        private var pagePan: (direction: PDFPanDirection, initialDistance: CGFloat)?
        private var pageSlide: (destination: PDFPage, distance: CGFloat)?
        private var wordOrigin: CGPoint?
        private var draggingCursor = false
        private var pressesRecognizedWord = false
        private var pressesNativeSelection = false
        private var pressesMarkup = false
        private var movingOCRHandle: Bool?

        override init() {
            super.init()
            tap.addTarget(self, action: #selector(didTap))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            edgeTap.addTarget(self, action: #selector(didTapEdge))
            edgeTap.delegate = self
            pan.addTarget(self, action: #selector(didPan))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            wordPress.addTarget(self, action: #selector(didPressWord))
            wordPress.delegate = self
            wordPress.minimumPressDuration = 0.45
            wordPress.cancelsTouchesInView = false
            tap.require(toFail: wordPress)
            ocrHandlePan.addTarget(self, action: #selector(didDragOCRHandle))
            ocrHandlePan.delegate = self
            ocrHandlePan.maximumNumberOfTouches = 1
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === wordPress {
                pressesRecognizedWord = false
                pressesNativeSelection = false
                pressesMarkup = false
            }
            guard touch.type != .pencil, let view = gestureRecognizer.view as? ReaderPDFNavigationView else { return false }
            let point = touch.location(in: view)
            if gestureRecognizer === ocrHandlePan {
                movingOCRHandle = view.ocrHandle(at: point)
                return movingOCRHandle != nil
            }
            if gestureRecognizer === edgeTap {
                return view.usesStablePageTurns && turnPage != nil
                    && ReaderPageEdgeControls.containsHorizontalEdge(point, in: view.bounds)
            }
            if gestureRecognizer === tap || gestureRecognizer === wordPress, view.ocrHandle(at: point) != nil { return false }
            if gestureRecognizer === tap {
                let clearsWord = view.selectedOCRText != nil || view.isSelectingOCR
                guard clearsWord || selectAnnotation != nil || ((toggleControls != nil || view.selectsReaderWords) && view.canToggleReadingControls(at: point))
                else { return false }
            }
            if gestureRecognizer === wordPress, !view.selectsReaderWords { return false }
            var target = touch.view
            while let node = target, node !== view {
                if node is UIControl || (node as? UITextView)?.isEditable == true { return false }
                target = node.superview
            }
            if gestureRecognizer === wordPress {
                draggingCursor = view.onReadingCursor != nil && view.isNearReadingCursor(at: point)
                pressesNativeSelection = view.containsNativeSelection(at: point)
                pressesMarkup = !pressesNativeSelection && view.selectedOCRText == nil && markupColorAction?(point) != nil
                pressesRecognizedWord = !pressesMarkup && view.canSelectRecognizedWord(at: point)
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === tap && ((otherGestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 1) > 1
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === edgeTap, otherGestureRecognizer is UITapGestureRecognizer,
               let view = edgeTap.view, let otherView = otherGestureRecognizer.view,
               otherView.isDescendant(of: view) {
                return true
            }
            if gestureRecognizer === ocrHandlePan {
                return movingOCRHandle != nil && !(otherGestureRecognizer is UIPinchGestureRecognizer)
            }
            return gestureRecognizer === wordPress && takesPriority(over: otherGestureRecognizer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === edgeTap || otherGestureRecognizer === edgeTap { return false }
            if gestureRecognizer === ocrHandlePan || otherGestureRecognizer === ocrHandlePan { return false }
            return gestureRecognizer !== wordPress || !takesPriority(over: otherGestureRecognizer)
        }

        private func takesPriority(over other: UIGestureRecognizer) -> Bool {
            guard pressesRecognizedWord || pressesMarkup || draggingCursor, other !== wordPress, let view = wordPress.view, let target = other.view,
                  target.isDescendant(of: view) else { return false }
            return !(other is UIPanGestureRecognizer) && !(other is UIPinchGestureRecognizer)
        }

        @objc private func didTap() {
            if let view = tap.view as? ReaderPDFNavigationView {
                let hadSelection = view.selectedOCRText != nil || view.isSelectingOCR
                view.clearOCRSelection()
                if hadSelection || view.currentSelection?.string?.isEmpty == false { return }
                let point = tap.location(in: view)
                if selectAnnotation?(point) == true { return }
                if view.onReadingCursor != nil, view.canToggleReadingControls(at: point),
                   view.placeReadingCursor(at: point) { return }
            }
            surface?.focusReader()
            toggleControls?()
        }

        @objc private func didTapEdge() {
            guard let view = edgeTap.view as? ReaderPDFNavigationView,
                  !view.isDraggingPageTurn, !view.isZoomingReadingViewport else { return }
            let point = edgeTap.location(in: view)
            guard ReaderPageEdgeControls.containsHorizontalEdge(point, in: view.bounds) else { return }
            let forward = point.x >= view.bounds.midX
            surface?.focusReader()
            turnPage?(forward, view.pageTurnViewport)
        }

        @objc private func didPressWord() {
            guard let view = wordPress.view as? ReaderPDFNavigationView else { return }
            let point = wordPress.location(in: view)
            if draggingCursor {
                if view.onReadingCursor != nil, wordPress.state == .changed || wordPress.state == .ended {
                    view.placeReadingCursor(at: point)
                }
                if wordPress.state != .changed && wordPress.state != .began { draggingCursor = false }
                return
            }
            switch wordPress.state {
            case .began:
                wordOrigin = point
                if !pressesNativeSelection && !pressesMarkup { _ = view.selectReaderWord(at: point, holding: true) }
            case .changed:
                if let wordOrigin, hypot(point.x - wordOrigin.x, point.y - wordOrigin.y) > wordPress.allowableMovement {
                    self.wordOrigin = nil
                    view.releaseReaderWord()
                }
            case .cancelled, .ended, .failed:
                view.releaseReaderWord()
                if pressesMarkup, wordPress.state == .ended, let wordOrigin, let action = markupColorAction?(wordOrigin) {
                    view.presentMarkupColorMenu(at: wordOrigin, choose: action)
                } else if !pressesMarkup, wordPress.state == .ended, !pressesRecognizedWord {
                    let existing = pressesNativeSelection || wordOrigin == nil
                    let anchor = wordOrigin ?? point
                    Task { @MainActor [weak view] in
                        await Task.yield()
                        view?.presentNativeReadingMenu(at: anchor, existingSelection: existing)
                    }
                } else if pressesRecognizedWord, wordPress.state != .ended {
                    view.clearOCRSelection()
                }
                pressesRecognizedWord = false
                pressesNativeSelection = false
                pressesMarkup = false
                wordOrigin = nil
            default: break
            }
        }

        @objc private func didDragOCRHandle() {
            guard let view = ocrHandlePan.view as? ReaderPDFNavigationView else { return }
            let point = ocrHandlePan.location(in: view)
            switch ocrHandlePan.state {
            case .began:
                if let movingOCRHandle { view.dragOCRHandle(end: movingOCRHandle, to: point) }
            case .changed:
                view.moveOCRDrag(to: point)
            case .ended:
                view.moveOCRDrag(to: point)
                view.endOCRDrag()
                movingOCRHandle = nil
            case .cancelled, .failed:
                if view.isSelectingOCR { view.clearOCRSelection() }
                movingOCRHandle = nil
            default: break
            }
        }

        @objc private func didPan() {
            guard let view = pan.view as? ReaderPDFNavigationView else { return }
            let coordinateSpace: UIView = surface ?? view
            let movement = pan.translation(in: coordinateSpace)
            switch pan.state {
            case .began:
                guard !view.isDraggingPageTurn else { return }
                view.beginPageDrag()
                let direction = PDFPanDirection(movement: pan.velocity(in: coordinateSpace))
                pagePan = direction.isHorizontal
                    ? view.distanceToPageGroupEdge(direction).map { (direction, $0) } : nil
                didNavigate?()
            case .changed:
                view.updatePageDrag()
                if !view.isDraggingPageTurn { didNavigate?() }
                updatePageSlide(movement, in: view)
            case .ended:
                view.updatePageDrag()
                if !view.isDraggingPageTurn { didNavigate?() }
                settlePageSlide(released: true, in: view)
                pagePan = nil
            case .cancelled, .failed:
                view.updatePageDrag()
                settlePageSlide(released: false, in: view)
                pagePan = nil
            default:
                break
            }
        }

        private func updatePageSlide(_ movement: CGPoint, in view: ReaderPDFNavigationView) {
            guard let pagePan else { return }
            let direction = pagePan.direction
            let translation = direction.distance(in: movement)
            let distance = translation >= 2 * abs(movement.y) ? max(0, translation - pagePan.initialDistance) : 0
            if pageSlide == nil {
                guard distance > 0, let remaining = view.distanceToPageGroupEdge(direction), remaining <= 1,
                      let destination = slideDestination?(direction.advances),
                      view.beginPageTurnDrag(to: destination, forward: direction.advances) else { return }
                pageSlide = (destination, distance)
            }
            pageSlide?.distance = distance
            view.movePageTurnDrag(distance: distance)
        }

        private func settlePageSlide(released: Bool, in view: ReaderPDFNavigationView) {
            guard let slide = pageSlide, let pagePan else { return }
            pageSlide = nil
            let forward = pagePan.direction.advances
            let action = ReaderPageTurnMotion.SlideThresholds().action(distance: slide.distance, width: view.bounds.width,
                                                                       movingRight: !forward, released: true)
            let completes = released && action == .complete && slideDestination?(forward) === slide.destination
            view.settlePageTurnDrag(completing: completes) { [weak self] viewport in
                self?.turnPage?(forward, viewport)
            }
        }

        func moveViewport(_ direction: PDFPanDirection, in view: ReaderPDFNavigationView) {
            guard !view.isDraggingPageTurn else { return }
            guard !view.isZoomingReadingViewport else { return }
            if direction.isHorizontal {
                turnPage?(direction.advances, view.viewportAfterHorizontalTurn(forward: direction.advances))
            } else if view.usesStablePageTurns {
                didNavigate?()
                _ = view.panWithinPageGroup(direction)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> ReaderPDFMenuController {
        let controller = ReaderPDFMenuController(pdf: view)
        context.coordinator.surface = controller.surface
        view.addGestureRecognizer(context.coordinator.tap)
        view.addGestureRecognizer(context.coordinator.edgeTap)
        view.addGestureRecognizer(context.coordinator.pan)
        view.addGestureRecognizer(context.coordinator.wordPress)
        view.addGestureRecognizer(context.coordinator.ocrHandlePan)
        view.prioritizeTextSelection(over: context.coordinator.pan)
        return controller
    }

    func updateUIViewController(_ controller: ReaderPDFMenuController, context: Context) {
        view.followInternalLink = followLink
        view.openExternalLink = openWebLink
        view.translateSelection = translateSelection
        view.readAloud = readAloud
        view.onReadingCursor = placedCursor
        view.addSelectionToNote = addSelectionToNote
        view.canFindRecognizedWord = canFindRecognizedWord
        view.findRecognizedWord = findRecognizedWord
        view.annotateSelection = annotateSelection
        view.ocrSelectionPage = ocrSelectionPage
        view.loadOCRSelectionPages = loadOCRSelectionPages
        view.selectsReaderWords = selectsReaderWords
        pencilOverlay.configure(in: view, style: pencilStyle, onStroke: onPencil)
        context.coordinator.toggleControls = toggleControls
        context.coordinator.didNavigate = didNavigate
        context.coordinator.turnPage = turnPage
        context.coordinator.slideDestination = slideDestination
        context.coordinator.markupColorAction = markupColorAction
        context.coordinator.selectAnnotation = selectAnnotation
        if turnPage == nil { view.cancelPageTurnDrag() }
        context.coordinator.edgeTap.isEnabled = turnPage != nil
        context.coordinator.pan.isEnabled = didNavigate != nil
        context.coordinator.wordPress.isEnabled = selectsReaderWords
        context.coordinator.ocrHandlePan.isEnabled = selectsReaderWords
        let coordinator = context.coordinator
        let horizontalKey: ((Bool) -> Void)? = if turnPage != nil {
            { [weak coordinator, weak view] forward in
                guard let view else { return }
                coordinator?.moveViewport(forward ? .right : .left, in: view)
            }
        } else { nil }
        let verticalKey: ((Bool) -> Void)? = if turnPage != nil && usesVerticalPageKeys {
            { [weak coordinator, weak view] forward in
                guard let view else { return }
                coordinator?.moveViewport(forward ? .down : .up, in: view)
            }
        } else { nil }
        controller.surface.configure(horizontalKey,
                                     spaceTurnsRight: UIDevice.current.userInterfaceIdiom == .pad ? true : nil,
                                     moveVertically: verticalKey,
                                     canCopy: { [weak view] in view?.canCopySelectedReaderText == true },
                                     copy: selectsReaderWords ? { [weak view] in _ = view?.copySelectedReaderText() } : nil)
    }

    static func dismantleUIViewController(_ controller: ReaderPDFMenuController, coordinator: Coordinator) {
        controller.surface.configure(nil)
        let view = controller.pdf
        view.cancelPageTurnDrag()
        view.followInternalLink = nil
        view.openExternalLink = nil
        view.translateSelection = nil
        view.readAloud = nil
        view.onReadingCursor = nil
        view.addSelectionToNote = nil
        view.canFindRecognizedWord = nil
        view.findRecognizedWord = nil
        view.annotateSelection = nil
        view.ocrSelectionPage = nil
        view.loadOCRSelectionPages = nil
        view.selectsReaderWords = false
        view.removeGestureRecognizer(coordinator.tap)
        view.removeGestureRecognizer(coordinator.edgeTap)
        view.removeGestureRecognizer(coordinator.pan)
        view.removeGestureRecognizer(coordinator.wordPress)
        view.removeGestureRecognizer(coordinator.ocrHandlePan)
        (view.pageOverlayViewProvider as? ReaderPDFPencilOverlay)?.configure(in: view, style: .init(width: 2), onStroke: nil)
    }
}
#endif
