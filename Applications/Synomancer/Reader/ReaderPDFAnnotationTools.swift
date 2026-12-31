@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import Security
import SwiftUI

struct ReaderPDFAnnotationToolButton<Icon: View>: View {
    let title: LocalizedStringKey
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let icon: (Bool) -> Icon

    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            icon(selected || (hovered && enabled))
                .frame(minWidth: 36, minHeight: 34)
                .background {
                    if selected || (hovered && enabled) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.09))
                    }
                }
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ReaderPDFStampPreview: View {
    let stamp: ReaderPDFStamp

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private struct RenderKey: Equatable, Sendable {
        let stamp: ReaderPDFStamp
        let width, height: Int

        init(stamp: ReaderPDFStamp, size: CGSize, displayScale: Double) {
            let nominal = stamp.nominalSize
            let fit = min(size.width / nominal.width, size.height / nominal.height) * displayScale
            let scale = min(fit, 4096 / max(nominal.width, nominal.height))
            self.stamp = stamp
            width = scale.isFinite && scale > 0 ? Int(ceil(nominal.width * scale)) : 0
            height = scale.isFinite && scale > 0 ? Int(ceil(nominal.height * scale)) : 0
        }

        @concurrent
        func render() async throws -> RasterPixels? {
            try ReaderPDFAnnotations.stampPreviewPixels(stamp, width: width, height: height)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let key = RenderKey(stamp: stamp.applied(), size: geometry.size, displayScale: displayScale)
            Color.clear.overlay {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .scaledToFit()
                }
            }
            .task(id: key) {
                let pixels = try? await key.render()
                guard !Task.isCancelled else { return }
                image = pixels.flatMap { try? PDFPlatformImage.make($0) }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct ReaderPDFPenToolIcon: View {
    var color: Color?

    var body: some View {
        let nib = Path { path in
            path.move(to: CGPoint(x: 14, y: 2))
            path.addQuadCurve(to: CGPoint(x: 8, y: 11), control: CGPoint(x: 10, y: 5))
            path.addLine(to: CGPoint(x: 7, y: 16))
            path.addLine(to: CGPoint(x: 3, y: 20))
            path.addLine(to: CGPoint(x: 5, y: 22))
            path.addLine(to: CGPoint(x: 9, y: 18))
            path.addLine(to: CGPoint(x: 14, y: 17))
            path.addQuadCurve(to: CGPoint(x: 22, y: 11), control: CGPoint(x: 19, y: 15))
        }
        let ink = Path { path in
            path.move(to: CGPoint(x: 11.5, y: 5))
            path.addLine(to: CGPoint(x: 19.5, y: 13))
            path.addQuadCurve(to: CGPoint(x: 15, y: 16.5), control: CGPoint(x: 17.5, y: 15))
            path.addLine(to: CGPoint(x: 9.5, y: 11))
            path.closeSubpath()
        }
        ZStack {
            ink.fill(color ?? .secondary.opacity(0.65))
            nib.stroke(.primary, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

struct ReaderPDFEraserToolIcon: View {
    var color: Color?

    var body: some View {
        let outline = Path { path in
            path.move(to: CGPoint(x: 2.5, y: 15.5))
            path.addLine(to: CGPoint(x: 14.5, y: 3.5))
            path.addQuadCurve(to: CGPoint(x: 17, y: 3.5), control: CGPoint(x: 15.7, y: 2.2))
            path.addLine(to: CGPoint(x: 21.5, y: 8))
            path.addQuadCurve(to: CGPoint(x: 21.5, y: 10.5), control: CGPoint(x: 22.8, y: 9.3))
            path.addLine(to: CGPoint(x: 11.5, y: 20.5))
            path.addLine(to: CGPoint(x: 7.5, y: 20.5))
            path.closeSubpath()
        }
        let cap = Path { path in
            path.move(to: CGPoint(x: 9, y: 9))
            path.addLine(to: CGPoint(x: 15.8, y: 2.7))
            path.addLine(to: CGPoint(x: 22.3, y: 9.2))
            path.addLine(to: CGPoint(x: 15.5, y: 15.5))
            path.closeSubpath()
        }
        ZStack {
            cap.fill(color ?? .secondary.opacity(0.65)).clipShape(outline)
            outline.stroke(.primary, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
            Path { path in
                path.move(to: CGPoint(x: 9, y: 9))
                path.addLine(to: CGPoint(x: 15.5, y: 15.5))
            }
            .stroke(.primary, lineWidth: 1.2)
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

struct ReaderPDFStampToolIcon: View {
    var color: Color?

    static var handle: Path {
        Path { path in
            path.move(to: CGPoint(x: 8, y: 14))
            path.addLine(to: CGPoint(x: 9, y: 10))
            path.addQuadCurve(to: CGPoint(x: 7, y: 5), control: CGPoint(x: 7, y: 8))
            path.addQuadCurve(to: CGPoint(x: 11, y: 1.5), control: CGPoint(x: 7, y: 1.5))
            path.addQuadCurve(to: CGPoint(x: 15, y: 5), control: CGPoint(x: 15, y: 1.5))
            path.addQuadCurve(to: CGPoint(x: 13, y: 10), control: CGPoint(x: 15, y: 8))
            path.addLine(to: CGPoint(x: 14, y: 14))
            path.closeSubpath()
        }
    }

    static var base: Path { Path(roundedRect: CGRect(x: 2, y: 14, width: 18, height: 6), cornerRadius: 2) }

    var body: some View {
        let handle = Self.handle
        let base = Self.base
        ZStack {
            if let color {
                handle.fill(color.opacity(0.68))
                base.fill(color.opacity(0.68))
            }
            handle.stroke(.primary, lineWidth: 1.4)
            base.stroke(.primary, lineWidth: 1.4)
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

struct ReaderPDFSignaturePreset: Codable, Identifiable {
    var id = UUID()
    let paths: [[CGPoint]]
    var color = ReaderPDFAnnotationStyle.Color(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    var appearance: ReaderPDFSignatureAppearance?
    var strokeWidth: CGFloat?
    var inkWidth: CGFloat { strokeWidth ?? 1.8 }
    var supportsInkColor: Bool {
        if case .image? = appearance { return false }
        return true
    }

    static let maximumCount = 12
    private static let query: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "Synomancer.PDFSignatures",
        kSecAttrAccount as String: "HandwrittenSignatures"
    ]

    private struct StoreError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { String(appLocalized: "Unable to access saved signatures (\(status)).") }
    }

    @MainActor static func load() throws -> [Self] {
        var item = query as [String: Any]
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw StoreError(status: status) }
        return try PropertyListDecoder().decode([Self].self, from: data)
    }

    @MainActor static func store(_ presets: [Self]) throws {
        if presets.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw StoreError(status: status) }
            return
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let attributes = [kSecValueData as String: try encoder.encode(presets)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insertion = query as [String: Any]
            insertion[kSecValueData as String] = attributes[kSecValueData as String]
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insertion as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StoreError(status: status) }
    }
}

struct ReaderPDFSignaturePreview: View {
    let preset: ReaderPDFSignaturePreset
    var lineWidth: CGFloat = 2

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: lineWidth, dy: lineWidth)
            if let appearance = preset.appearance {
                context.drawPDFSignature(appearance, color: preset.color, in: bounds, size: size)
            } else if let fitted = ReaderPDFStrokeGeometry.fit(preset.paths, inside: bounds) {
                let style = ReaderPDFPenStyle(width: lineWidth, color: preset.color)
                context.drawPDFTool(ReaderPDFPenDrawing.artwork(fitted, style: style, smooth: false), size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

#if os(macOS)
import AppKit

@MainActor
enum ReaderPDFToolCursor: String, CaseIterable {
    case highlight, underline, squiggly, strikeOut, pen, text, note
    case rectangle, ellipse, line, arrow, doubleArrow, stamp, signature
    case editText, image, link, redact, linkDestination

    private var isTextSelection: Bool {
        self == .highlight || self == .underline || self == .squiggly || self == .strikeOut || self == .text || self == .editText
    }

    private static var cursors: [Self: NSCursor] = [:]
    private static var eraserCursors: [CGFloat: NSCursor] = [:]
    private static let black = ReaderPDFToolArtwork.Color(red: 0, green: 0, blue: 0, alpha: 1)
    private static let white = ReaderPDFToolArtwork.Color(red: 1, green: 1, blue: 1, alpha: 1)

    var cursor: NSCursor {
        if let cached = Self.cursors[self] { return cached }
        let cursor = makeCursor()
        Self.cursors[self] = cursor
        return cursor
    }

    static let outlineDestination: NSCursor = {
        let size = CGSize(width: 20, height: 20)
        let center = CGPoint(x: 10, y: 10)
        var artwork = ReaderPDFToolArtwork()
        let circle = ReaderPDFToolArtwork.boxPath(CGRect(x: 4, y: 4, width: 12, height: 12), round: true)
        let axes = path([(2, 10), (7, 10)]) + path([(13, 10), (18, 10)])
            + path([(10, 2), (10, 7)]) + path([(10, 13), (10, 18)])
        artwork.stroke(circle + axes, black, width: 3)
        artwork.stroke(circle + axes, white, width: 1.25)
        return cursor(for: artwork, size: size, hotSpot: center)
    }()

    static func eraser(diameter: CGFloat) -> NSCursor {
        guard diameter.isFinite, diameter > 1 else { return .crosshair }
        if let cursor = eraserCursors[diameter] { return cursor }
        let side = diameter + 4
        let outline = CGRect(x: 2, y: 2, width: diameter, height: diameter)
        var artwork = ReaderPDFToolArtwork()
        // The interior stays transparent, including at the smallest brush size.
        for (width, ink) in [(2.0, white), (1.0, black)] {
            let outer = outline.insetBy(dx: -width, dy: -width)
            for strip in [CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: width),
                          CGRect(x: outer.minX, y: outline.maxY, width: outer.width, height: width),
                          CGRect(x: outer.minX, y: outline.minY, width: width, height: outline.height),
                          CGRect(x: outline.maxX, y: outline.minY, width: width, height: outline.height)] {
                artwork.fill(ReaderPDFToolArtwork.boxPath(strip), ink)
            }
        }
        let result = cursor(for: artwork, size: CGSize(width: side, height: side),
                            hotSpot: CGPoint(x: side / 2, y: side / 2))
        eraserCursors[diameter] = result
        return result
    }

    private func makeCursor() -> NSCursor {
        if self == .stamp { return Self.stampCursor }
        let hotspot = CGPoint(x: 8, y: 9)
        var pointer = Self.path([(8, 2), (8, 16)])
        if isTextSelection {
            pointer += Self.path([(4, 2), (12, 2)]) + Self.path([(4, 16), (12, 16)])
        } else {
            pointer += Self.path([(1, 9), (15, 9)])
        }
        var artwork = ReaderPDFToolArtwork()
        artwork.stroke(pointer, Self.white, width: 3)
        artwork.stroke(pointer, Self.black, width: 1)
        let badge = PathBuffer2D()
        badge.rectangle(Rect2D(origin: .init(x: 11, y: 11), size: .init(width: 14, height: 14)), radius: 3)
        artwork.fill(badge.elements, Self.white)
        artwork.stroke(badgePath, Self.black, width: 1.15)
        return Self.cursor(for: artwork, size: CGSize(width: 26, height: 26), hotSpot: hotspot)
    }

    private var badgePath: [PathElement2D] {
        func line(_ points: [(Double, Double)], closed: Bool = false) -> [PathElement2D] {
            Self.path(points.map { ($0.0 + 13, $0.1 + 13) }, closed: closed)
        }
        func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, round: Bool = false) -> [PathElement2D] {
            ReaderPDFToolArtwork.boxPath(CGRect(x: x + 13, y: y + 13, width: w, height: h), round: round)
        }
        let glyph: [PathElement2D]
        switch self {
        case .highlight: glyph = line([(1, 9), (2, 6), (7, 1), (9, 3), (4, 8)], closed: true)
        case .underline: glyph = line([(2, 1), (2, 5), (4, 7), (6, 7), (8, 5), (8, 1)]) + line([(1, 9), (9, 9)])
        case .squiggly: glyph = line([(0, 6), (2, 3), (4, 6), (6, 3), (8, 6), (10, 3)])
        case .strikeOut: glyph = line([(8, 2), (6, 1), (2, 2), (2, 4), (8, 6), (8, 8), (4, 9), (2, 8)])
            + line([(0, 5), (10, 5)])
        case .pen: glyph = line([(1, 9), (2, 6), (7, 1), (9, 3), (4, 8)], closed: true) + line([(6, 2), (8, 4)])
        case .text: glyph = line([(1, 2), (9, 2)]) + line([(5, 2), (5, 9)])
        case .editText: glyph = line([(2, 1), (8, 1)]) + line([(5, 1), (5, 9)]) + line([(2, 9), (8, 9)])
        case .note: glyph = line([(1, 1), (9, 1), (9, 6), (6, 9), (1, 9)], closed: true)
            + line([(6, 9), (6, 6), (9, 6)]) + line([(3, 3), (7, 3)])
        case .rectangle: glyph = box(1, 2, 8, 6)
        case .ellipse: glyph = box(1, 2, 8, 6, round: true)
        case .line: glyph = line([(1, 9), (9, 1)])
        case .arrow: glyph = line([(1, 9), (9, 1), (9, 5)]) + line([(9, 1), (5, 1)])
        case .doubleArrow: glyph = line([(1, 5), (1, 9), (9, 1), (9, 5)]) + line([(9, 1), (5, 1)]) + line([(1, 9), (5, 9)])
        case .stamp: glyph = []
        case .signature: glyph = line([(0, 7), (3, 1), (5, 2), (2, 9), (7, 5), (9, 7), (10, 6)])
        case .image: glyph = box(0, 1, 10, 8) + line([(1, 7), (4, 4), (6, 6), (8, 4), (9, 6)])
        case .link: glyph = line([(4, 3), (5, 1), (8, 1), (9, 2), (9, 4), (7, 6)])
            + line([(6, 7), (5, 9), (2, 9), (1, 8), (1, 6), (3, 4)]) + line([(3, 7), (7, 3)])
        case .redact: glyph = line([(1, 3), (9, 3)]) + line([(1, 5), (9, 5)]) + line([(1, 7), (9, 7)])
        case .linkDestination: glyph = box(2, 2, 6, 6, round: true) + line([(0, 5), (3, 5)])
            + line([(7, 5), (10, 5)]) + line([(5, 0), (5, 3)]) + line([(5, 7), (5, 10)])
        }
        return glyph
    }

    private static func path(_ points: [(Double, Double)], closed: Bool = false) -> [PathElement2D] {
        guard let first = points.first else { return [] }
        var path: [PathElement2D] = [.move(.init(x: first.0, y: first.1))]
        path += points.dropFirst().map { .line(.init(x: $0.0, y: $0.1)) }
        if closed { path.append(.close) }
        return path
    }

    private static let stampCursor: NSCursor = {
        let size = CGSize(width: 22, height: 22)
        let handle = (try? PDFGeometry.path(ReaderPDFStampToolIcon.handle.cgPath)) ?? []
        let base = (try? PDFGeometry.path(ReaderPDFStampToolIcon.base.cgPath)) ?? []
        var artwork = ReaderPDFToolArtwork()
        artwork.stroke(handle + base, black, width: 1.65)
        return cursor(for: artwork, size: size, hotSpot: CGPoint(x: 11, y: 11))
    }()

    private static func cursor(for artwork: ReaderPDFToolArtwork, size: CGSize, hotSpot: CGPoint) -> NSCursor {
        let image = NSImage(size: size)
        let bounds = CGRect(origin: .zero, size: size)
        for scale in [1.0, 2.0] {
            let width = ceil(size.width * scale), height = ceil(size.height * scale)
            guard width <= 4096, height <= 4096,
                  let (tile, frame) = try? artwork.raster(in: bounds, scale: scale),
                  var canvas = try? RasterCanvas(width: Int(width), height: Int(height)) else { continue }
            do {
                try canvas.draw(tile, x: Int((frame.minX * scale).rounded()), y: Int((frame.minY * scale).rounded()))
                let representation = NSBitmapImageRep(cgImage: try PDFPlatformImage.make(canvas.pixels()))
                representation.size = size
                image.addRepresentation(representation)
            } catch { continue }
        }
        return image.representations.isEmpty ? .crosshair : NSCursor(image: image, hotSpot: hotSpot)
    }
}

#endif
