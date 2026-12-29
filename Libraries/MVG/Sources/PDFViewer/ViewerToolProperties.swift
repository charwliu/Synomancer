import PDFCore
import SwiftUI

struct ViewerToolStyle {
    var color: PDFInkColor?
    var width: CGFloat = 2
    var fontSize = 12
    var rotation = 0
    var highlight = false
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
    @Binding var style: ViewerToolStyle
    @Binding var markup: PDFMarkupStyle?
    @Binding var color: PDFInkColor?
    @Binding var tolerance: CGFloat
    let close: () -> Void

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
            HStack {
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
            case .note: Image(systemName: "note.text").font(.largeTitle).foregroundStyle(tint)
            case .cloud, .freeformCloud: Image(systemName: "cloud").font(.largeTitle).foregroundStyle(tint)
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(markup?.toolTitle ?? tool.title).font(.headline)
                    Spacer()
                    Button("Close Properties", systemImage: "xmark", action: close)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                if tool == .eraser {
                    Stepper("Tolerance: \(Int(tolerance)) pt", value: $tolerance, in: 0...20)
                } else {
                    preview.frame(maxWidth: .infinity, minHeight: 85)
                        .background(.white, in: .rect(cornerRadius: 8))
                    palette
                    if markup == .underline || markup == .squiggly {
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
                    } else if markup == nil && tool != .note {
                        Stepper("Line width: \(style.width, format: .number) pt", value: $style.width, in: 0.5...20, step: 0.5)
                        Slider(value: $style.width, in: 0.5...20, step: 0.5) { Text("Width") }
                    }
                }
            }.padding(14)
        }
    }
}
