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
    var opacity: Double = 1
    var filled = false
    var fill = PDFInkColor.yellow
    var fillOpacity: Double = 0.35
    var dash: [CGFloat] = []
}

extension ViewerTool {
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
        }
    }
}

extension PDFInkColor {
    var panelColor: Color { Color(.sRGB, red: r, green: g, blue: b) }
}

struct ReaderPDFColorChoices: View {
    let title: LocalizedStringKey
    @Binding var selection: PDFInkColor?
    let defaultColor: Color
    let presets: [Color]
    var allowsClear = false
    var customColor: Binding<PDFInkColor?>?
    var swatchColor: ((PDFInkColor?) -> Color)?
    @Environment(\.self) private var environment
    private func resolve(_ color: Color) -> PDFInkColor {
        let c = color.resolve(in: environment)
        return .init(red: Double(min(1, max(0, c.red))), green: Double(min(1, max(0, c.green))),
                     blue: Double(min(1, max(0, c.blue))))
    }
    @State private var usesCustomColor = false

    private var isCustomColorSelected: Bool {
        usesCustomColor && selection != nil && selection == customColor?.wrappedValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if allowsClear {
                    Button { selection = nil } label: { Image(systemName: "nosign") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("No Background")
                        .accessibilityAddTraits(selection == nil ? .isSelected : [])
                }
                ForEach(presets.indices, id: \.self) { index in
                    let color = presets[index]
                    let value = resolve(color)
                    let isDefault = swatchColor != nil && selection == nil
                        && value == resolve(defaultColor)
                    let selected = !isCustomColorSelected && (value == selection || isDefault)
                    Button {
                        usesCustomColor = false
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
                if let customColor {
                    customColorControls(customColor)
                } else {
                    ColorPicker(title, selection: Binding(
                        get: { selection?.panelColor ?? defaultColor },
                        set: { selection = resolve($0) }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .help("Custom Color")
                }
            }
        }
    }

    private func customColorControls(_ customColor: Binding<PDFInkColor?>) -> some View {
        let saved = customColor.wrappedValue
        let fallback = resolve(defaultColor)
        return HStack(spacing: 3) {
            Button {
                let color = saved ?? fallback
                customColor.wrappedValue = color
                usesCustomColor = true
                selection = color
            } label: {
                Circle().fill(swatchColor?(saved ?? fallback) ?? saved?.panelColor ?? defaultColor)
                    .frame(width: 15, height: 15)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Use Custom Color")
            .accessibilityAddTraits(isCustomColorSelected ? .isSelected : [])
            .help("Use Custom Color")

            ColorPicker(title, selection: Binding(get: { saved?.panelColor ?? defaultColor }, set: { color in
                let value = resolve(color)
                customColor.wrappedValue = value
                usesCustomColor = true
                selection = value
            }), supportsOpacity: false).labelsHidden()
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

    private var initial: PDFInkColor { markup?.defaultColor ?? tool.defaultColor }
    private var tint: Color {
        let ink = color ?? initial
        return Color(red: ink.r, green: ink.g, blue: ink.b)
    }

    @State private var customColor: PDFInkColor?
    @ViewBuilder private var palette: some View {
        if let markup {
            ReaderPDFColorChoices(title: "Color", selection: $color, defaultColor: initial.panelColor,
                presets: [.yellow, .red, .orange, .green, .purple], customColor: $customColor,
                swatchColor: { ($0 ?? initial).panelColor.opacity(markup == .highlight ? 0.55 : 1) })
        } else if tool == .ink {
            ReaderPDFColorChoices(title: "Color", selection: $color, defaultColor: .red,
                                  presets: [.red, .black, .green, .orange, .purple])
        } else if tool == .note {
            ReaderPDFColorChoices(title: "Color", selection: $color, defaultColor: .yellow,
                                  presets: [Color.yellow.opacity(0.55), Color.red.opacity(0.35),
                                            Color.orange.opacity(0.35), Color.green.opacity(0.35),
                                            Color.blue.opacity(0.35), Color.purple.opacity(0.45)])
        } else {
            ReaderPDFColorChoices(title: tool == .polyline ? "Color" : "Stroke Color", selection: $color,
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
            let fill = style.filled ? Color(red: style.fill.r, green: style.fill.g, blue: style.fill.b)
                .opacity(style.fillOpacity) : .clear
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
            case .cloud, .freeformCloud:
                let corners = PDFCloudBorder.corners(CGRect(x: 12, y: 12, width: 84, height: 48))
                let vertices = tool == .cloud ? corners : [corners[0], corners[1], corners[2], CGPoint(x: 33, y: 52)]
                if let border = try? PDFCloudBorder(vertices, width: style.width, intensity: style.intensity) {
                    border.preview().fill(style.filled ? Color(red: style.fill.r, green: style.fill.g, blue: style.fill.b)
                        .opacity(style.fillOpacity) : .clear)
                        .overlay(border.preview().stroke(tint.opacity(style.opacity), lineWidth: style.width))
                        .frame(width: 108, height: 72)
                }
            case .ellipse: Ellipse().fill(fill).overlay(Ellipse().stroke(tint.opacity(style.opacity), style: stroke)).frame(width: 95, height: 48)
            case .square: Rectangle().fill(fill).overlay(Rectangle().stroke(tint.opacity(style.opacity), style: stroke)).frame(width: 95, height: 48)
            default:
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 24))
                    if tool == .ink {
                        path.addCurve(to: CGPoint(x: 120, y: 24), control1: CGPoint(x: 40, y: -40),
                                      control2: CGPoint(x: 80, y: 88))
                    } else {
                        if tool == .polyline || tool == .polygon { path.addLine(to: CGPoint(x: 65, y: 0)) }
                        path.addLine(to: CGPoint(x: 120, y: 24))
                        if tool == .polygon { path.closeSubpath() }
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

    @ViewBuilder private var shapeSettings: some View {
        let cloud = tool == .cloud || tool == .freeformCloud
        let choices: [ViewerTool] = cloud ? [.cloud, .freeformCloud] :
            [.square, .ellipse, .line, .arrow, .doubleArrow, .polyline, .polygon]
        if !editing {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 36))]) {
                ForEach(choices, id: \.self) { item in
                    Button { choose(item) } label: {
                        Image(systemName: item.rawValue).frame(width: 34, height: 32)
                            .background(item == tool ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
                    }.buttonStyle(.plain).help(item.title).accessibilityLabel(item.title)
                }
            }
        }
        lineWidth
        if cloud {
            Text("Cloud intensity")
            Slider(value: $style.intensity, in: 0...2, step: 0.1)
        } else {
            ReaderPDFBorderStyles(selection: $style.dash)
        }
        Text("Opacity").foregroundStyle(.secondary)
        HStack {
            Slider(value: $style.opacity, in: 0...1).accessibilityLabel("Opacity")
            Text(style.opacity, format: .percent.precision(.fractionLength(0))).monospacedDigit()
        }
        palette
        if cloud || [.square, .ellipse, .polygon].contains(tool) {
            ReaderPDFColorChoices(title: "Fill Color", selection: Binding(
                get: { style.filled ? style.fill : nil }, set: { value in
                    var next = style
                    next.filled = value != nil
                    if let value { next.fill = value }
                    style = next
                }), defaultColor: .clear,
                presets: [.white, .gray, Color(red: 0.74, green: 1, blue: 0.74)], allowsClear: true)
            if style.filled { Slider(value: $style.fillOpacity, in: 0...1) { Text("Fill opacity") } }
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
        if editing {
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

    private func option(_ line: [CGFloat], _ name: LocalizedStringKey) -> some View {
        Button { selection = line } label: {
            Canvas { context, size in
                var path = Path()
                path.move(to: CGPoint(x: 5, y: size.height - 5))
                path.addLine(to: CGPoint(x: size.width - 5, y: 5))
                context.stroke(path, with: .foreground,
                               style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: line))
            }
            .frame(height: 30)
            .background(selection == line ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 4))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selection == line ? .isSelected : [])
        .help(name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Border Style").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                option([], "Solid")
                option(dashed, "Dashed")
                option(dotted, "Dotted")
                if !selection.isEmpty && selection != dashed && selection != dotted {
                    option(selection, "Original pattern")
                }
            }
        }
    }
}
