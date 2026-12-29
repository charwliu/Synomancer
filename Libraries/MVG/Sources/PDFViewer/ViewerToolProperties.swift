@_spi(PDFRendering) import PDFCore
import SwiftUI

struct ViewerToolStyle {
    var color: PDFInkColor?
    var width: CGFloat = 2
    var fontSize = 12
    var noteStyle = 0
    var tapered = false
    var rotation = 0
    var highlight = false
    var intensity: CGFloat = 2
    var cloud = false
    var noStroke = false
    var opacity: Double = 1
    var hatch = PDFAnnotationHatch()
    var filled = false
    var fill = PDFInkColor.yellow
    var fillOpacity: Double = 0.35
    var dash: [CGFloat] = []
}

extension ViewerTool {
    var isStraightLine: Bool { self == .line || self == .arrow || self == .doubleArrow }

    var isClosedShape: Bool {
        [.square, .ellipse, .polygon, .cloud, .freeformCloud].contains(self)
    }

    var defaultColor: PDFInkColor {
        switch self {
        case .note: .yellow
        case .freeText, .callout: .init(red: 0, green: 0, blue: 0)
        default: .red
        }
    }

    var hasProperties: Bool {
        switch self {
        case .scroll, .select, .move, .link: false
        default: true
        }
    }
}

extension PDFMarkupStyle {
    var defaultColor: PDFInkColor { self == .highlight ? .yellow : .red }
    var toolTitle: LocalizedStringKey {
        switch self {
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .squiggly: "Squiggly"
        case .strikeOut: "Strikeout"
        case .redact: "Pending redaction"
        }
    }
}

extension PDFInkColor {
    var panelColor: Color { Color(.sRGB, red: r, green: g, blue: b) }
}

// Keep definitions across inspector rebuilds without sharing them between documents.
@Observable final class ViewerCustomColors {
    enum Role: Hashable {
        case markup(PDFMarkupStyle), stroke(ViewerTool), fill(ViewerTool)
        case text(ViewerTool), paper(ViewerTool), border, bodyText
        case annotation, interior, signature
    }
    var values: [Role: PDFInkColor] = [:]
}

#if os(macOS)
private struct ReaderPDFColorWheel: NSViewRepresentable {
    let color: Color
    let onChange: @MainActor @Sendable (Color) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.openPanel(_:)))
        button.isBordered = false
        button.setAccessibilityLabel(String(localized: "Choose Custom Color"))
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
            well.supportsAlpha = false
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

struct ReaderPDFColorChoices: View {
    let role: ViewerCustomColors.Role
    @Environment(ViewerCustomColors.self) private var palette
    let title: LocalizedStringKey
    @Binding var selection: PDFInkColor?
    let defaultColor: Color
    let presets: [Color]
    var allowsClear = false
    var clearLabel: LocalizedStringKey = "No Background"
    var swatchColor: ((PDFInkColor?) -> Color)?
    @Environment(\.self) private var environment
    private func resolve(_ color: Color) -> PDFInkColor {
        let c = color.resolve(in: environment)
        return .init(red: Double(min(1, max(0, c.red))), green: Double(min(1, max(0, c.green))),
                     blue: Double(min(1, max(0, c.blue))))
    }
    @State private var activeRole: ViewerCustomColors.Role?

    private var isCustomColorSelected: Bool {
        activeRole == role && selection != nil && selection == palette.values[role]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if allowsClear {
                    Button { activeRole = nil; selection = nil } label: {
                        Image(systemName: "nosign")
                            .frame(width: 21, height: 21)
                            .foregroundStyle(selection == nil ? Color.accentColor : .secondary)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain).help(clearLabel)
                    .accessibilityLabel(clearLabel)
                    .accessibilityAddTraits(selection == nil ? .isSelected : [])
                }
                ForEach(presets.indices, id: \.self) { index in
                    let color = presets[index]
                    let value = resolve(color)
                    let isDefault = swatchColor != nil && selection == nil
                        && value == resolve(defaultColor)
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
                    .accessibilityLabel(color.description)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                customColorControls
            }
        }
    }

    private var customColorControls: some View {
        let saved = palette.values[role] ?? resolve(defaultColor)
        let define: @MainActor @Sendable (Color) -> Void = { color in
            let apply = isCustomColorSelected
            let value = resolve(color)
            palette.values[role] = value
            if apply { selection = value }
        }
        return HStack(spacing: 3) {
            Button {
                palette.values[role] = saved
                activeRole = role
                selection = saved
            } label: {
                Circle().fill(saved.panelColor)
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
                ReaderPDFColorWheel(color: saved.panelColor, onChange: define)
                #else
                ColorPicker("Choose Custom Color", selection: Binding(get: { saved.panelColor }, set: define),
                            supportsOpacity: false).labelsHidden().opacity(0.02)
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

struct ViewerToolProperties: View {
    let tool: ViewerTool
    let choose: (ViewerTool) -> Void
    @Binding var style: ViewerToolStyle
    @Binding var markup: PDFMarkupStyle?
    @Binding var color: PDFInkColor?
    @Binding var tolerance: CGFloat
    let close: () -> Void
    var editing = false
    var embedded = false
    var openNote: (() -> Void)?
    var canOpenNote = true

    private var initial: PDFInkColor { markup?.defaultColor ?? tool.defaultColor }
    private var tint: Color {
        let ink = color ?? initial
        return Color(red: ink.r, green: ink.g, blue: ink.b)
    }

    @ViewBuilder private var palette: some View {
        if let markup {
            ReaderPDFColorChoices(role: .markup(markup), title: "Color", selection: $color, defaultColor: initial.panelColor,
                presets: [.yellow, .red, .orange, .green, .purple],
                swatchColor: { ($0 ?? initial).panelColor.opacity(markup == .highlight ? 0.55 : 1) })
        } else if tool == .ink {
            ReaderPDFColorChoices(role: .stroke(tool), title: "Color", selection: $color, defaultColor: .red,
                                  presets: [.red, .black, .green, .orange, .purple])
        } else if tool == .note {
            ReaderPDFColorChoices(role: .stroke(tool), title: "Color", selection: $color, defaultColor: .yellow,
                                  presets: [Color.yellow.opacity(0.55), Color.red.opacity(0.35),
                                            Color.orange.opacity(0.35), Color.green.opacity(0.35),
                                            Color.blue.opacity(0.35), Color.purple.opacity(0.45)])
        } else if tool.isClosedShape {
            ReaderPDFColorChoices(role: .stroke(tool), title: "Stroke Color", selection: Binding(get: {
                style.noStroke ? nil : color ?? initial
            }, set: { ink in
                var next = style
                next.noStroke = ink == nil
                if next.noStroke && (next.hatch.pattern == .none || next.opacity == 0) && (!next.filled || next.fillOpacity == 0) {
                    next.filled = true
                    next.fill = color ?? initial
                    next.fillOpacity = 0.35
                }
                style = next
                if let ink { color = ink }
            }), defaultColor: initial.panelColor, presets: [.red, .black, .green], allowsClear: true, clearLabel: "No Stroke")
        } else {
            ReaderPDFColorChoices(role: .stroke(tool), title: tool == .polyline ? "Color" : "Stroke Color", selection: $color,
                                  defaultColor: initial.panelColor, presets: tool == .polyline ? [.red, .black, .blue, .green] : [.red, .black, .green])
        }
    }

    private func underlineStyleButton(_ style: PDFMarkupStyle, title: LocalizedStringKey) -> some View {
        let selected = markup == style
        return Button {
            markup = style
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

    private static func shapeSamplePoints(_ tool: ViewerTool, in rect: CGRect) -> [CGPoint] {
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

    @ViewBuilder private var preview: some View {
        if let markup {
            let sample = Text("Sample").font(.title2)
            if #available(macOS 15, iOS 18, *) {
                sample.foregroundStyle(markup == .highlight ? Color.black : .primary)
                    .textRenderer(ReaderPDFMarkupPreview(kind: markup,
                        color: tint.opacity(editing ? style.opacity : (markup == .highlight ? 0.32 : 1))))
            } else {
                sample.foregroundStyle(.black).background(markup == .highlight ? tint.opacity(0.32) : .clear)
                    .underline(markup == .underline || markup == .squiggly, color: tint)
                    .strikethrough(markup == .strikeOut, color: tint)
            }
        } else {
            let stroke = StrokeStyle(lineWidth: style.width, lineCap: .round, lineJoin: .round, dash: style.dash)
            switch tool {
            case .freeText, .callout:
                Text("Sample").font(.system(size: CGFloat(style.fontSize))).minimumScaleFactor(0.2)
                    .foregroundStyle(tint).background(style.highlight ? Color.yellow.opacity(0.35) : .clear)
                    .rotationEffect(.degrees(Double(style.rotation))).frame(maxWidth: 180, maxHeight: 72).clipped()
            case .note:
                RoundedRectangle(cornerRadius: 3).fill(tint)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.black))
                    .overlay(Image(systemName: "bubble.left.fill").font(.title).foregroundStyle(.white))
                    .frame(width: 44, height: 44).accessibilityLabel("Note Preview")
            case .cloud, .freeformCloud, .square, .ellipse, .polygon:
                let rect = CGRect(x: 18, y: 14, width: 84, height: 64)
                let points = Self.shapeSamplePoints(tool, in: rect)
                let outline = Path { path in
                    if style.cloud || tool == .cloud || tool == .freeformCloud {
                        let border: PDFCloudBorder?
                        if tool == .polygon || tool == .freeformCloud {
                            border = try? PDFCloudBorder(points, width: style.width, intensity: style.intensity)
                        } else {
                            border = try? PDFCloudBorder(box: rect, ellipse: tool == .ellipse, width: style.width, intensity: style.intensity)
                        }
                        if let border { path.addPath(border.preview()) }
                        return
                    }
                    switch tool {
                    case .ellipse: path.addEllipse(in: rect)
                    case .polygon:
                        path.addLines(points)
                        path.closeSubpath()
                    default: path.addRect(rect)
                    }
                }
                style.preview(outline, tint: tint).frame(width: 120, height: 92)
                    .accessibilityLabel("Shape Preview")
            default:
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 24))
                    if tool == .ink {
                        path.addCurve(to: CGPoint(x: 120, y: 24), control1: CGPoint(x: 40, y: -40),
                                      control2: CGPoint(x: 80, y: 88))
                    } else {
                        if tool == .polyline { path.addLine(to: CGPoint(x: 65, y: 0)) }
                        path.addLine(to: CGPoint(x: 120, y: 24))
                        if tool == .doubleArrow {
                            path.addLines([CGPoint(x: 16, y: 9), CGPoint(x: 0, y: 24), CGPoint(x: 16, y: 39)])
                        }
                        if tool == .arrow || tool == .doubleArrow {
                            path.addLines([CGPoint(x: 104, y: 9), CGPoint(x: 120, y: 24), CGPoint(x: 104, y: 39)])
                        }
                    }
                }.stroke(tint.opacity(style.opacity), style: stroke)
                    .frame(width: 120, height: 48)
            }
        }
    }

    private func shapeChoices(_ choices: [ViewerTool]) -> some View {
        HStack {
            ForEach(choices, id: \.self) { item in
                Button { choose(item) } label: {
                    Image(systemName: item.rawValue).frame(maxWidth: .infinity, minHeight: 28)
                        .background(.quaternary, in: .rect(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(item == tool ? Color.accentColor : .secondary.opacity(0.3))
                        }
                }.buttonStyle(.plain).help(item.title).accessibilityLabel(item.title)
                    .accessibilityAddTraits(item == tool ? .isSelected : [])
                    .disabled(editing && tool.isStraightLine != item.isStraightLine)
            }
        }
    }

    @ViewBuilder private var shapeSettings: some View {
        let cloud = tool == .cloud || tool == .freeformCloud
        if cloud {
            shapeChoices([.cloud, .freeformCloud])
        } else if !editing || tool.isStraightLine || tool == .square || tool == .ellipse {
            shapeChoices([.square, .ellipse, .line, .arrow, .doubleArrow])
            if !editing { shapeChoices([.polyline, .polygon]) }
        }
        lineWidth
        if !cloud {
            ReaderPDFBorderStyles(selection: Binding(get: { style.dash }, set: { dash in
                var next = style
                next.cloud = false
                next.dash = dash
                style = next
            }), cloud: tool.isClosedShape ? Binding(get: { style.cloud }, set: { enabled in
                var next = style
                next.cloud = enabled
                next.dash = []
                style = next
            }) : nil)
        }
        if cloud || style.cloud {
            Text("Cloud intensity")
            Slider(value: $style.intensity, in: 0...2, step: 0.1)
        }
        if tool.isClosedShape {
            ReaderPDFHatchChoices(hatch: Binding(get: { style.hatch }, set: { hatch in
                var next = style
                next.hatch = hatch
                if hatch.pattern == .none && (!next.filled || next.fillOpacity == 0) {
                    next.noStroke = false
                    if next.opacity == 0 { next.opacity = 1 }
                }
                style = next
            }))
        }
        Text("Opacity").foregroundStyle(.secondary)
        HStack {
            let hatchOnly = style.noStroke && (!style.filled || style.fillOpacity == 0)
            Slider(value: $style.opacity, in: (hatchOnly ? 0.01 : 0.0)...1).accessibilityLabel("Opacity")
                .disabled(style.noStroke && style.hatch.pattern == .none)
            Text(style.opacity, format: .percent.precision(.fractionLength(0))).monospacedDigit()
        }
        palette
        if tool.isClosedShape {
            ReaderPDFColorChoices(role: .fill(tool), title: "Fill Color", selection: Binding(
                get: { style.filled ? style.fill : nil }, set: { value in
                    var next = style
                    next.filled = value != nil
                    if !next.filled && (next.hatch.pattern == .none || next.opacity == 0) {
                        next.noStroke = false
                        if next.opacity == 0 { next.opacity = 1 }
                    }
                    if let value { next.fill = value }
                    style = next
                }), defaultColor: .clear,
                presets: [.white, .gray, Color(red: 0.74, green: 1, blue: 0.74)], allowsClear: true)
            if style.filled {
                let minimum = style.noStroke && (style.hatch.pattern == .none || style.opacity == 0) ? 0.01 : 0.0
                Slider(value: $style.fillOpacity, in: minimum...1) { Text("Fill opacity") }
            }
        }
    }

    private var title: LocalizedStringKey {
        if let markup { return markup.toolTitle }
        switch tool {
        case .ink: return "Pen Tool"
        case .eraser: return "Eraser Tool"
        case .note: return "Note Tool"
        case .freeText: return "Text Tool"
        case .callout: return "Callout Tool"
        case .cloud, .freeformCloud: return "Cloud Tool"
        default: return tool.title
        }
    }

    private var lineWidth: some View {
        VStack(alignment: .leading) {
            Text("Line Width").foregroundStyle(.secondary)
            HStack {
                Slider(value: $style.width, in: 0.5...24, step: 0.5).accessibilityLabel("Line Width")
                Text("\(style.width, format: .number) pt").monospacedDigit()
            }
        }
    }

    private var penProperties: some View {
        Group {
            Canvas { context, size in
                var path = Path()
                for index in 0...90 {
                    let t = CGFloat(index) / 90
                    let pt = CGPoint(x: 22 + (size.width - 44) * t, y: size.height / 2 + 18 * sin(t * 2 * .pi))
                    if index == 0 { path.move(to: pt); continue }
                    path.addLine(to: pt)
                    let width = style.tapered ? style.width * (0.5 + 0.5 * sin(t * .pi)) : style.width
                    context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: width, lineCap: .round))
                    path = Path()
                    path.move(to: pt)
                }
            }
            .opacity(style.opacity)
            .frame(height: 86).background(.quaternary, in: .rect(cornerRadius: 8))
            .accessibilityLabel("Pen Preview")
            lineWidth
            Picker("Pen Sensitivity", selection: $style.tapered) {
                Text("Uniform").tag(false)
                Text("Tapered").tag(true)
            }.pickerStyle(.segmented)
            Text("Opacity").foregroundStyle(.secondary)
            HStack {
                Slider(value: $style.opacity, in: 0...1).accessibilityLabel("Opacity")
                Text(style.opacity, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
            palette
        }
    }

    private var eraserProperties: some View {
        Group {
            Rectangle().strokeBorder(.secondary, lineWidth: 1.5)
                .frame(width: tolerance * 2, height: tolerance * 2)
                .frame(maxWidth: .infinity, minHeight: 86)
                .background(.quaternary, in: .rect(cornerRadius: 8))
                .accessibilityLabel("Eraser Preview")
            Text("Size").foregroundStyle(.secondary)
            HStack {
                Slider(value: $tolerance, in: 1...40, step: 1).accessibilityLabel("Eraser Size")
                Text("\(Int(tolerance)) px").monospacedDigit()
            }
        }
    }

    var body: some View {
        if embedded {
            controls
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(title).font(.headline)
                        Spacer()
                        Button("Close Properties", systemImage: "xmark", action: close)
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    controls
                    if tool == .note, let openNote {
                        Button("Open Note", action: openNote).disabled(!canOpenNote)
                    }
                }.padding(14)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if tool == .eraser {
            eraserProperties
        } else if tool == .ink {
            penProperties
        } else {
            preview.frame(maxWidth: .infinity, minHeight: markup == nil ? 92 : 85)
                .background {
                    if markup == .highlight { RoundedRectangle(cornerRadius: 8).fill(.white) }
                    else { RoundedRectangle(cornerRadius: 8).fill(.quaternary) }
                }
            if markup != nil || tool == .note || tool == .freeText || tool == .callout { palette }
            if markup == .underline || markup == .squiggly {
                Text("Style").foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    underlineStyleButton(.underline, title: "Straight underline")
                    underlineStyleButton(.squiggly, title: "Wavy underline")
                }
            } else if tool == .freeText || tool == .callout {
                Stepper("Size \(style.fontSize) pt", value: $style.fontSize, in: 4...144)
                Picker("Rotation", selection: $style.rotation) {
                    ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
                }.pickerStyle(.segmented)
                Toggle("Yellow background", isOn: $style.highlight)
            } else if tool == .note {
                Picker("Font Style", selection: $style.noteStyle) {
                    Text("Regular").tag(0)
                    Text("Medium").tag(1)
                    Text("Bold").tag(2)
                    Text("Italic").tag(3)
                }
                Stepper("Size  \(style.fontSize) pt", value: $style.fontSize, in: 6...48)
            } else if markup == nil {
                shapeSettings
            }
        }
    }
}

struct ReaderPDFBorderStyles: View {
    @Binding var selection: [CGFloat]
    var dashed: [CGFloat] = [6, 3]
    var dotted: [CGFloat] = [0.1, 3]
    var cloud: Binding<Bool>?

    private func option(_ line: [CGFloat], _ name: LocalizedStringKey) -> some View {
        let selected = cloud?.wrappedValue != true && selection == line
        return Button {
            selection = line
        } label: {
            Canvas { context, size in
                var path = Path()
                path.move(to: CGPoint(x: 5, y: size.height - 5))
                path.addLine(to: CGPoint(x: size.width - 5, y: 5))
                context.stroke(path, with: .foreground,
                               style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: line))
            }
            .frame(height: 30)
            .background(selected ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Border Style").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                option([], "Solid")
                option(dashed, "Dashed")
                option(dotted, "Dotted")
                if let cloud {
                    Button {
                        cloud.wrappedValue = true
                    } label: {
                        Canvas { context, size in
                            var path = Path()
                            let dx = (size.width - 10) / 3, dy = (10 - size.height) / 3
                            path.move(to: CGPoint(x: 5, y: size.height - 5))
                            for index in 0..<3 {
                                let x = 5 + CGFloat(index) * dx, y = size.height - 5 + CGFloat(index) * dy
                                path.addCurve(to: CGPoint(x: x + dx, y: y + dy),
                                    control1: CGPoint(x: x + dy * 0.67, y: y - dx * 0.67),
                                    control2: CGPoint(x: x + dx + dy * 0.67, y: y + dy - dx * 0.67))
                            }
                            context.stroke(path, with: .foreground, lineWidth: 1.5)
                        }.frame(height: 30).contentShape(.rect)
                            .background(cloud.wrappedValue ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
                    }.buttonStyle(.plain).accessibilityLabel("Cloud").help("Cloud")
                        .accessibilityAddTraits(cloud.wrappedValue ? .isSelected : [])
                }
                if !selection.isEmpty && selection != dashed && selection != dotted {
                    option(selection, "Original pattern")
                }
            }
        }
    }
}

extension ViewerToolStyle {
    func preview(_ outline: Path, tint: Color, scale: CGFloat = 1) -> some View {
        Canvas { context, _ in
            if filled {
                let color = Color(red: fill.r, green: fill.g, blue: fill.b).opacity(fillOpacity)
                context.fill(outline, with: .color(color))
            }
            if hatch.pattern != .none && scale > 0 {
                var clipped = context
                clipped.clip(to: outline)
                let box = outline.boundingRect
                // Mirror PDF's upward y-axis without rotating the enclosing shape.
                let rect = CGRect(x: 0, y: 0, width: box.width / scale, height: box.height / scale)
                clipped.translateBy(x: box.minX, y: box.maxY)
                clipped.scaleBy(x: scale, y: -scale)
                hatch.draw(in: rect, context: &clipped, color: tint.opacity(PDFAnnotationHatch.opacity * opacity))
            }
            guard !noStroke else { return }
            let stroke = StrokeStyle(lineWidth: width * scale, lineCap: .round, lineJoin: .round,
                                     dash: dash.map { $0 * scale })
            context.stroke(outline, with: .color(tint.opacity(opacity)), style: stroke)
        }
    }
}

private extension PDFAnnotationHatch {
    func draw(in rect: CGRect, context: inout GraphicsContext, color: Color) {
        let marks = Path(path(in: rect))
        if filled { context.fill(marks, with: .color(color)) }
        else { context.stroke(marks, with: .color(color), lineWidth: width) }
    }
}

private struct ReaderPDFHatchChoices: View {
    @Binding var hatch: PDFAnnotationHatch

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Hatch Patterns").foregroundStyle(.secondary)
                Spacer()
                if hatch.pattern != .none {
                    Button("Rotate") { hatch.rotate() }
                        .buttonStyle(.borderless)
                        .accessibilityValue("\(hatch.angle)°")
                }
            }
            HStack(spacing: 6) {
                ForEach(PDFAnnotationHatch.Pattern.allCases, id: \.self) { pattern in
                    Button { hatch.pattern = pattern } label: {
                        Canvas { context, size in
                            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
                            if pattern == .none {
                                context.stroke(Path(ellipseIn: rect), with: .color(.secondary), lineWidth: 1)
                                var slash = Path()
                                slash.move(to: CGPoint(x: rect.minX + 2, y: rect.maxY - 2))
                                slash.addLine(to: CGPoint(x: rect.maxX - 2, y: rect.minY + 2))
                                context.stroke(slash, with: .color(.red), lineWidth: 1)
                            } else {
                                context.clip(to: Path(rect))
                                PDFAnnotationHatch(pattern).draw(in: rect, context: &context, color: .primary)
                            }
                        }
                        .frame(width: 25, height: 25)
                        .background(hatch.pattern == pattern ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pattern.rawValue)
                    .accessibilityAddTraits(hatch.pattern == pattern ? .isSelected : [])
                    .help(pattern.rawValue)
                }
            }
        }
    }
}
