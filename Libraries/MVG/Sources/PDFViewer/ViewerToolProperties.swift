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

    private var palette: some View {
        VStack(alignment: .leading, spacing: 10) {
            PDFViewer.AnnotationColorPicker(title: "Color", initial: initial, draft: $color)
            let presets: [PDFInkColor] = [.yellow, .red, .init(red: 0, green: 0.6, blue: 0.3),
                .init(red: 0, green: 0.35, blue: 0.9), .init(red: 0.6, green: 0.2, blue: 0.8),
                .init(red: 0, green: 0, blue: 0)]
            let names: [LocalizedStringKey] = ["Yellow", "Red", "Green", "Blue", "Purple", "Black"]
            HStack(spacing: 5) {
                ForEach(presets.indices, id: \.self) { index in
                    let item = presets[index]
                    Button {
                        color = item == initial ? nil : item
                    } label: {
                        Circle().fill(Color(red: item.r, green: item.g, blue: item.b))
                            .frame(width: 22, height: 22)
                            .overlay {
                                if item == (color ?? initial) {
                                    Circle().stroke(.primary, lineWidth: 1.5).padding(-3)
                                }
                            }.padding(4)
                    }.buttonStyle(.plain).accessibilityLabel(Text(names[index]))
                }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let markup {
            Text("Sample").font(.title2).foregroundStyle(.black)
                .background(markup == .highlight ? tint.opacity(0.32) : .clear)
                .overlay(alignment: markup == .strikeOut ? .center : .bottom) {
                    if markup != .highlight {
                        Path { path in
                            path.move(to: .zero)
                            for x in 1...100 {
                                path.addLine(to: CGPoint(x: CGFloat(x), y: markup == .squiggly ? sin(CGFloat(x) * 0.7) * 2 : 0))
                            }
                        }.stroke(tint, lineWidth: 1.5).frame(width: 100, height: 1)
                    }
                }
        } else {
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
            case .ellipse: Ellipse().stroke(tint, lineWidth: style.width).frame(width: 95, height: 48)
            case .square: Rectangle().stroke(tint, lineWidth: style.width).frame(width: 95, height: 48)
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
                }.stroke(tint, style: StrokeStyle(lineWidth: style.width, lineCap: .round, lineJoin: .round))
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
        if cloud {
            Text("Cloud intensity")
            Slider(value: $style.intensity, in: 0...2, step: 0.1)
        } else {
            Picker("Line style", selection: $style.dash) {
                if !style.dash.isEmpty && style.dash != [6, 3] && style.dash != [0.1, 3] {
                    Text("Original pattern").tag(style.dash)
                }
                Text("Solid").tag([CGFloat]())
                Text("Dashed").tag([CGFloat(6), 3])
                Text("Dotted").tag([CGFloat(0.1), 3])
            }.pickerStyle(.segmented)
        }
        Text("Opacity")
        Slider(value: $style.opacity, in: 0...1)
        if cloud || [.square, .ellipse, .polygon].contains(tool) {
            Toggle("Fill", isOn: $style.filled)
            if style.filled {
                PDFViewer.AnnotationColorPicker(title: "Fill color", initial: .yellow, draft: Binding(
                    get: { style.fill }, set: { style.fill = $0 ?? .yellow }))
                Slider(value: $style.fillOpacity, in: 0...1) { Text("Fill opacity") }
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

    @ViewBuilder var controls: some View {
        if tool == .eraser {
            eraserProperties
        } else if tool == .ink {
            penProperties
        } else {
            preview.frame(maxWidth: .infinity, minHeight: 85)
                .background(.white, in: .rect(cornerRadius: 8))
            palette
            if editing, markup != nil {
                EmptyView()
            } else if markup == .underline || markup == .squiggly {
                Picker("Style", selection: $markup) {
                    Text("Underline").tag(Optional(PDFMarkupStyle.underline))
                    Text("Squiggly").tag(Optional(PDFMarkupStyle.squiggly))
                }.pickerStyle(.segmented)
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
                lineWidth
            }
        }
    }
}
