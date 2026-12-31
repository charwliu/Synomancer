@_spi(PDFRendering) import PDFCore
import class GraphicsCore.RasterPixels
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

    private var symbol: String {
        switch self {
        case .highlight: "highlighter"
        case .underline: "underline"
        case .squiggly: "waveform.path"
        case .strikeOut: "strikethrough"
        case .pen: "pencil.tip"
        case .text: "textformat"
        case .note: "note.text"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .doubleArrow: "arrow.up.right.and.arrow.down.left"
        case .stamp: "seal"
        case .signature: "signature"
        case .editText: "text.cursor"
        case .image: "photo"
        case .link: "link"
        case .redact: "rectangle.fill"
        case .linkDestination: "scope"
        }
    }

    private var isTextSelection: Bool {
        self == .highlight || self == .underline || self == .squiggly || self == .strikeOut || self == .text || self == .editText
    }

    private static let cursors = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.makeCursor()) })
    private static var eraserCursors: [CGFloat: NSCursor] = [:]

    var cursor: NSCursor { Self.cursors[self] ?? .crosshair }

    static let outlineDestination: NSCursor = {
        let style = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            .applying(.init(paletteColors: [.white]))
        guard let scope = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)?
            .withSymbolConfiguration(style) else { return .crosshair }
        let size = scope.size
        let image = NSImage(size: size, flipped: true) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Keep the white reticle visible on light PDF pages.
            context.setShadow(offset: .zero, blur: 1.5, color: NSColor.black.withAlphaComponent(0.85).cgColor)
            scope.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return true
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: size.width / 2, y: size.height / 2))
    }()

    static func eraser(diameter: CGFloat) -> NSCursor {
        if diameter <= 1 { return .crosshair }
        if let cursor = eraserCursors[diameter] { return cursor }
        let padding: CGFloat = 2
        let imageSide = diameter + 2 * padding
        let outline = CGRect(x: padding, y: padding, width: diameter, height: diameter)
        let image = NSImage(size: CGSize(width: imageSide, height: imageSide), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Keep the border outside the brush footprint so the smallest square stays hollow.
            context.setFillColor(NSColor.white.cgColor)
            context.addRect(outline.insetBy(dx: -padding, dy: -padding))
            context.addRect(outline)
            context.drawPath(using: .eoFill)
            context.setFillColor(NSColor.black.cgColor)
            context.addRect(outline.insetBy(dx: -1, dy: -1))
            context.addRect(outline)
            context.drawPath(using: .eoFill)
            return true
        }
        let cursor = NSCursor(image: image, hotSpot: CGPoint(x: imageSide / 2, y: imageSide / 2))
        eraserCursors[diameter] = cursor
        return cursor
    }

    private func makeCursor() -> NSCursor {
        if self == .stamp { return ReaderPDFStampToolIcon.placementCursor }
        let hotspot = CGPoint(x: 8, y: 9)
        let symbol = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [.black])))
        let textSelection = isTextSelection
        let image = NSImage(size: CGSize(width: 26, height: 26), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let pointer = CGMutablePath()
            pointer.move(to: CGPoint(x: 8, y: 2))
            pointer.addLine(to: CGPoint(x: 8, y: 16))
            if textSelection {
                for y in [2, 16] {
                    pointer.move(to: CGPoint(x: 4, y: y))
                    pointer.addLine(to: CGPoint(x: 12, y: y))
                }
            } else {
                pointer.move(to: CGPoint(x: 1, y: 9))
                pointer.addLine(to: CGPoint(x: 15, y: 9))
            }
            context.setLineCap(.round)
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(3)
            context.addPath(pointer)
            context.strokePath()
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1)
            context.addPath(pointer)
            context.strokePath()
            if let symbol {
                let badge = CGRect(x: 11, y: 11, width: 14, height: 14)
                let background = CGPath(roundedRect: badge, cornerWidth: 3, cornerHeight: 3, transform: nil)
                context.setFillColor(NSColor.white.cgColor)
                context.addPath(background)
                context.drawPath(using: .fillStroke)
                symbol.draw(in: badge.insetBy(dx: 1.5, dy: 1.5), from: .zero, operation: .sourceOver,
                            fraction: 1, respectFlipped: true, hints: nil)
            }
            return true
        }
        return NSCursor(image: image, hotSpot: hotspot)
    }
}

extension ReaderPDFStampToolIcon {
    static let placementCursor: NSCursor = {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let outline = CGMutablePath()
            outline.addPath(handle.cgPath)
            outline.addPath(base.cgPath)
            context.setLineJoin(.round)
        context.setLineWidth(1.65)
        context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.addPath(outline)
            context.strokePath()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()
}
#endif
