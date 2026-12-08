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

    var body: some View {
        let preview = stamp.applied()
        let nominalSize = preview.nominalSize
        Canvas { context, size in
            let scale = min(size.width / nominalSize.width, size.height / nominalSize.height)
            let width = nominalSize.width * scale
            let height = nominalSize.height * scale
            context.withCGContext { graphics in
                graphics.saveGState()
                graphics.translateBy(x: (size.width - width) / 2, y: (size.height + height) / 2)
                graphics.scaleBy(x: 1, y: -1)
                ReaderPDFAnnotations.drawStamp(preview, in: CGRect(x: 0, y: 0, width: width, height: height),
                                              context: graphics)
                graphics.restoreGState()
            }
        }
        .accessibilityHidden(true)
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
        var errorDescription: String? { String(localized: "Unable to access saved signatures (\(status)).") }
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
                context.withCGContext { graphics in
                    graphics.translateBy(x: 0, y: size.height)
                    graphics.scaleBy(x: 1, y: -1)
                    appearance.draw(in: bounds, color: preset.color.cgColor, context: graphics)
                }
            } else if let fitted = ReaderPDFStrokeGeometry.fit(preset.paths, inside: bounds) {
                context.stroke(ReaderPDFDrawingView.path(for: fitted), with: .color(Color(cgColor: preset.color.cgColor)),
                               style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

#if os(macOS)
import AppKit

class ReaderPDFCursorSurface: NSView {
    var cursor = NSCursor.arrow {
        didSet { if cursor !== oldValue { updateCursor() } }
    }
    var keepsCursorDuringDrag = false
    private var tracking: NSTrackingArea?
    private var appliedCursor: NSCursor?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .cursorUpdate,
                                                       .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        tracking = area
        updateCursor()
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }
    override func mouseEntered(with event: NSEvent) { updateCursor() }
    override func mouseMoved(with event: NSEvent) { updateCursor() }
    override func mouseExited(with event: NSEvent) { updateCursor() }

    func updateCursor() {
        guard let window, window.isKeyWindow,
              keepsCursorDuringDrag || visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else {
            restoreCursor()
            return
        }
        cursor.set()
        appliedCursor = cursor
    }

    func restoreCursor() {
        if let appliedCursor, NSCursor.current === appliedCursor { NSCursor.arrow.set() }
        appliedCursor = nil
    }
}

struct ReaderPDFAnnotationHandCursor: NSViewRepresentable {
    let grabbing: Bool
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.keepsCursorDuringDrag = grabbing
        view.cursor = grabbing ? .closedHand : .openHand
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.restoreCursor() }

    final class Surface: ReaderPDFCursorSurface {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct ReaderPDFStampPlacementSurface: NSViewRepresentable {
    let place: (CGPoint) -> Void

    func makeNSView(context: Context) -> Surface {
        let surface = Surface()
        surface.cursor = Surface.stampCursor
        surface.setAccessibilityLabel("Place Stamp")
        return surface
    }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.place = place
    }
    static func dismantleNSView(_ surface: Surface, coordinator: ()) { surface.restoreCursor() }

    final class Surface: ReaderPDFCursorSurface {
        var place: ((CGPoint) -> Void)?
        private var down: CGPoint?
        override var isFlipped: Bool { true }

        override func mouseDown(with event: NSEvent) {
            down = convert(event.locationInWindow, from: nil)
        }

        override func mouseUp(with event: NSEvent) {
            defer { down = nil }
            let point = convert(event.locationInWindow, from: nil)
            if let down, bounds.contains(point), hypot(down.x - point.x, down.y - point.y) < 5 { place?(point) }
        }

        fileprivate static let stampCursor: NSCursor = {
            let size = NSSize(width: 22, height: 22)
            let image = NSImage(size: size, flipped: true) { _ in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                let outline = CGMutablePath()
                outline.addPath(ReaderPDFStampToolIcon.handle.cgPath)
                outline.addPath(ReaderPDFStampToolIcon.base.cgPath)
                context.setLineJoin(.round)
                context.setLineWidth(2.7)
                context.setStrokeColor(CGColor(gray: 0.12, alpha: 1))
                context.addPath(outline)
                context.strokePath()
                context.setLineWidth(1.35)
                context.setStrokeColor(CGColor(gray: 1, alpha: 1))
                context.addPath(outline)
                context.strokePath()
                return true
            }
            return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
        }()
    }
}
#endif
