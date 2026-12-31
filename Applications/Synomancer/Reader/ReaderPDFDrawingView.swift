import SwiftUI
import enum GraphicsCore.ImageDecoder
@_spi(PDFRendering) import PDFCore

extension GraphicsContext {
    func drawPDFTool(_ artwork: ReaderPDFToolArtwork, size: CGSize, yUp: Bool = false) {
        guard let (pixels, bounds) = try? artwork.raster(in: CGRect(origin: .zero, size: size),
                                                       scale: environment.displayScale, yUp: yUp),
              let image = try? PDFPlatformImage.make(pixels, interpolate: false) else { return }
        draw(Image(decorative: image, scale: 1), in: bounds)
    }

    func drawPDFSignature(_ appearance: ReaderPDFSignatureAppearance, color: ReaderPDFToolArtwork.Color,
                          in bounds: CGRect, size: CGSize) {
        guard !bounds.isEmpty else { return }
        switch appearance {
        case .typed(let name):
            drawPDFTool(.signature(name, in: bounds, color: color), size: size)
        case .image(let data):
            guard let pixels = ImageDecoder.decode(data, maxSize: 2048)?.pixels,
                  let image = try? PDFPlatformImage.make(pixels) else { return }
            let scale = min(bounds.width / Double(pixels.width), bounds.height / Double(pixels.height))
            let width = Double(pixels.width) * scale, height = Double(pixels.height) * scale
            let frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            draw(Image(decorative: image, scale: 1), in: frame)
        }
    }

    func pdfToolColor(_ color: Color) -> ReaderPDFToolArtwork.Color {
        let resolved = color.resolve(in: environment)
        func component(_ value: Float) -> CGFloat { value.isFinite ? CGFloat(min(1, max(0, value))) : 0 }
        return .init(red: component(resolved.red), green: component(resolved.green),
                     blue: component(resolved.blue), alpha: component(resolved.opacity))
    }
}

enum ReaderPDFDrawingTool: String, Identifiable {
    case pencil, freehand, rectangle, ellipse, line, arrow, doubleArrow, textBox, signature, callout, cloud, freeformCloud, polyline, polygon

    var id: Self { self }

    var kind: ReaderPDFMark.Kind {
        switch self {
        case .pencil, .freehand: .ink
        case .rectangle, .cloud, .freeformCloud, .polyline, .polygon: .rectangle
        case .ellipse: .ellipse
        case .line, .arrow, .doubleArrow: .arrow
        case .textBox, .callout: .textBox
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
        case .callout: "Callout"
        case .cloud, .freeformCloud: "Cloud"
        case .polyline: "Polyline"
        case .polygon: "Polygon"
        case .signature: "Handwritten Signature"
        }
    }

    var isCloud: Bool { self == .cloud || self == .freeformCloud }
    var closesVertices: Bool { self == .polygon || self == .freeformCloud }

    var placesVertices: Bool { self == .polyline || self == .polygon || self == .freeformCloud }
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
            Canvas { context, size in
                guard let start = samples.first, let end = samples.last else { return }
                let bounds = ReaderPDFStrokeGeometry.bounds(of: [[start, end]])
                let ink = context.pdfToolColor(color)
                let artwork: ReaderPDFToolArtwork
                if let penStyle {
                    artwork = ReaderPDFPenDrawing.artwork([samples], style: penStyle)
                } else if let shapeStyle {
                    artwork = ReaderPDFShapeDrawing.artwork(tool.kind, style: shapeStyle,
                                                             bounds: bounds.insetBy(dx: -1, dy: -1), endpoints: [start, end])
                } else {
                    artwork = switch tool {
                    case .pencil, .freehand: .polyline(samples, color: ink, width: 2)
                    case .rectangle, .textBox, .callout, .cloud, .signature: .rectangle(bounds, color: ink, width: 2)
                    case .ellipse: .rectangle(bounds, color: ink, width: 2, oval: true)
                    case .line, .arrow, .doubleArrow: .polyline([start, end], color: ink, width: 2)
                    case .polyline, .polygon, .freeformCloud:
                        .polyline(samples, closed: tool.closesVertices, color: ink, width: 2)
                    }
                }
                context.drawPDFTool(artwork, size: size)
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
}
