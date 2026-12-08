import SwiftUI

enum ReaderPDFDrawingTool: String, Identifiable {
    case pencil, freehand, rectangle, ellipse, line, arrow, doubleArrow, textBox, signature

    var id: Self { self }

    var kind: ReaderPDFMark.Kind {
        switch self {
        case .pencil, .freehand: .ink
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .line, .arrow, .doubleArrow: .arrow
        case .textBox: .textBox
        case .signature: .signature
        }
    }

    var lineEnds: ReaderPDFShapeStyle.Ends? {
        switch self {
        case .line: .some(.none)
        case .arrow: .arrow
        case .doubleArrow: .doubleArrow
        default: nil
        }
    }

    var name: LocalizedStringKey {
        switch self {
        case .pencil: "Draw with Apple Pencil"
        case .freehand:
            #if os(macOS)
            "Freehand"
            #else
            "Draw with Touch"
            #endif
        case .rectangle: "Rectangle"
        case .ellipse: "Oval"
        case .line: "Line Tool"
        case .arrow: "Arrow Tool"
        case .doubleArrow: "Double Arrow Tool"
        case .textBox: "Text Box"
        case .signature: "Handwritten Signature"
        }
    }
}

struct ReaderPDFDrawingView: View {
    let tool: ReaderPDFDrawingTool
    let color: Color
    let samples: [CGPoint]
    var shapeStyle: ReaderPDFShapeStyle? = nil
    var penStyle: ReaderPDFPenStyle? = nil
    let update: (CGPoint) -> Void
    let finish: (CGPoint) -> Void
    let cancel: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if tool != .pencil {
                Color.clear.contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { update($0.location) }
                        .onEnded { finish($0.location) })
            }
            Canvas { context, _ in
                guard let start = samples.first, let end = samples.last else { return }
                if let penStyle {
                    context.withCGContext { ReaderPDFPenDrawing.draw([samples], style: penStyle, in: $0) }
                    return
                }
                let bounds = ReaderPDFStrokeGeometry.bounds(of: [[start, end]])
                if let shapeStyle {
                    context.withCGContext {
                        ReaderPDFShapeDrawing.draw(tool.kind, style: shapeStyle,
                                                   bounds: bounds.insetBy(dx: -1, dy: -1), endpoints: [start, end], in: $0)
                    }
                    return
                }
                let path: Path = switch tool {
                case .pencil, .freehand: Self.path(for: [samples])
                case .rectangle, .textBox, .signature: Path(bounds)
                case .ellipse: Path(ellipseIn: bounds)
                case .line, .arrow, .doubleArrow: Self.path(for: [[start, end]])
                }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }.allowsHitTesting(false)

            HStack {
                Button(tool == .signature ? "Cancel Signature Placement" : "Done Drawing",
                       systemImage: tool == .signature ? "xmark" : "checkmark", action: cancel)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                if tool == .signature {
                    Text("Drag to place the signature")
                        .padding(8)
                        .background(.regularMaterial, in: .rect(cornerRadius: 6))
                        .allowsHitTesting(false)
                }
            }.padding()
        }
    }

    static func path(for strokes: [[CGPoint]]) -> Path {
        Path { path in
            for stroke in strokes {
                guard let first = stroke.first else { continue }
                path.move(to: first)
                for point in stroke.dropFirst() { path.addLine(to: point) }
            }
        }
    }
}
