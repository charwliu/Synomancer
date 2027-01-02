@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import Security
import CryptoKit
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
    let height: CGFloat
    var selected = false

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private struct RenderKey: Equatable, Sendable {
        let stamp: ReaderPDFStamp
        let width, height: Int

        init(stamp: ReaderPDFStamp, height: CGFloat, displayScale: Double) {
            let nominal = stamp.nominalSize
            let fit = height / nominal.height * displayScale
            let scale = min(fit, 4096 / max(nominal.width, nominal.height))
            self.stamp = stamp
            width = scale.isFinite && scale > 0 ? Int(ceil(nominal.width * scale)) : 0
            self.height = scale.isFinite && scale > 0 ? Int(ceil(nominal.height * scale)) : 0
        }

        func render() async -> CGImage? {
            if let appearance = stamp.image {
                guard let source = appearance.pixels(),
                      let pixels = try? source.rotated(quarterTurns: -(stamp.rotation ?? 0) / 90) else { return nil }
                return try? PDFPlatformImage.make(pixels)
            }
            guard let pixels = try? await ReaderPDFAnnotations.stampPreviewPixels(stamp, width: width, height: height) else { return nil }
            return try? PDFPlatformImage.make(pixels)
        }
    }

    @MainActor
    private enum StandardArtwork {
        private static var jobs: [(RenderKey, Task<CGImage?, Never>)] = []
        private static var tail: Task<CGImage?, Never>?

        static func image(for key: RenderKey) async -> CGImage? {
            if let existing = jobs.first(where: { $0.0 == key }) { return await existing.1.value }
            let previous = tail
            let job = Task<CGImage?, Never> {
                // A popup layout can cancel its view tasks. Finish each shared
                // rendering job so the next visible cell can use its result.
                _ = await previous?.value
                if let image = await key.render() { return image }
                let image = await key.render()
                if image == nil { jobs.removeAll { $0.0 == key } }
                return image
            }
            tail = job
            jobs.append((key, job))
            if jobs.count > 60 { jobs.removeFirst() }
            return await job.value
        }
    }

    private var boxedLabel: Bool {
        guard let standard = stamp.standard else { return stamp.image == nil }
        switch standard {
        case .check, .cross, .blackCheck, .blackCross, .witness, .initialHere, .signHere: return false
        default: return true
        }
    }

    var body: some View {
        let key = RenderKey(stamp: stamp.applied(), height: height, displayScale: displayScale)
        Color.clear
            .frame(height: height)
            .overlay {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .scaledToFit()
                        .overlay {
                            if stamp.image != nil, selected {
                                Rectangle().strokeBorder(Color.accentColor, lineWidth: 1)
                            }
                        }
                } else {
                    Text(verbatim: key.stamp.annotationContents)
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .foregroundStyle(Color(cgColor: stamp.color.cgColor))
                        .overlay {
                            if boxedLabel {
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(Color(cgColor: stamp.color.cgColor), lineWidth: 1)
                            }
                        }
                }
            }
            .task(id: key) {
                let rendered = if let standard = stamp.standard, standard != .revised {
                    await StandardArtwork.image(for: key)
                } else { await key.render() }
                guard !Task.isCancelled else { return }
                image = rendered
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

struct ReaderPDFArtworkTextField: View {
    let label: LocalizedStringKey
    @Binding var text: String
    let font: Font
    var showsPrompt = true

    var body: some View {
        TextField("", text: $text, prompt: showsPrompt ? Text(label).foregroundStyle(.secondary) : nil)
            .textFieldStyle(.plain)
            .font(font)
            .foregroundStyle(.clear)
            .tint(.accentColor)
            .multilineTextAlignment(.center)
            .accessibilityLabel(label)
    }
}

struct ReaderPDFTypedSignaturePreview: View {
    let name: String
    let font: String?
    let color: ReaderPDFAnnotationStyle.Color
    let height: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var rendered: (key: RenderKey, image: CGImage)?

    private struct RenderKey: Equatable {
        let name: String
        let font: String?
        let color: ReaderPDFAnnotationStyle.Color
        let height: Int
    }

    var body: some View {
        let key = RenderKey(name: name, font: font, color: color, height: max(1, Int(min(960, height * displayScale).rounded(.up))))
        Color.clear.frame(height: height)
            .overlay {
                if let rendered, rendered.key == key {
                    Image(decorative: rendered.image, scale: displayScale).resizable().scaledToFit()
                }
            }
            .task(id: key) {
                let size = ReaderPDFAnnotations.typedSignatureSize
                let width = Int((Double(key.height) * size.width / size.height).rounded(.up))
                guard !key.name.isEmpty,
                      let pixels = try? await ReaderPDFAnnotations.typedSignaturePreview(key.name, font: key.font,
                          color: key.color, width: width, height: key.height),
                      !Task.isCancelled, let image = try? PDFPlatformImage.make(pixels) else { return }
                rendered = (key, image)
            }
            .allowsHitTesting(false)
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

@MainActor
enum ReaderPDFPresetSync {
    static let preference = "readerPDFSyncPresets"
    static let stampStorage = "readerPDFCustomStamps"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }

    enum Collection: String {
        case signatures = "Synomancer.PDFSignatures.Sync"
        case stamps = "Synomancer.PDFStamps.Sync"
    }

    private struct Record<Value: Codable>: Codable {
        let createdAt: Date
        let value: Value?
    }

    private struct StoreError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { String(appLocalized: "Unable to sync PDF signatures and stamps (\(status)).") }
    }

    static func merge<Value: Codable>(_ local: [Value], collection: Collection,
                                      id: (Value) -> String) throws -> [Value] {
        var received: [String: Record<Value>] = try records(in: collection)
        let now = Date.now
        for (index, value) in local.enumerated() {
            let key = account(for: id(value))
            guard received[key] == nil else { continue }
            let record = Record(createdAt: now.addingTimeInterval(Double(index) / 1000), value: value)
            if try insert(record, as: key, in: collection) { received[key] = record }
            else { received = try records(in: collection) }
        }
        return received.sorted {
            if $0.value.createdAt == $1.value.createdAt { return $0.key < $1.key }
            return $0.value.createdAt < $1.value.createdAt
        }.compactMap(\.value.value)
    }

    static func save<Value: Codable & Equatable>(_ values: [Value], replacing previous: [Value],
                                                  collection: Collection, id: (Value) -> String) throws {
        let received: [String: Record<Value>] = try records(in: collection)
        let previousByID = Dictionary(previous.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        let currentIDs = Set(values.map(id))
        for value in values where previousByID[id(value)] != value {
            let key = account(for: id(value))
            try upsert(Record(createdAt: received[key]?.createdAt ?? .now, value: value), as: key, in: collection)
        }
        // Keep deletion markers so a device that enables sync later cannot
        // upload a deleted copy from its original local collection.
        for key in previousByID.keys where !currentIDs.contains(key) {
            let key = account(for: key)
            let removed = Record<Value>(createdAt: received[key]?.createdAt ?? .now, value: nil)
            try upsert(removed, as: key, in: collection)
        }
    }

    static func refreshStamps() throws {
        guard enabled else { return }
        let local = localStamps()
        let merged = try merge(local, collection: .stamps, id: \.id)
        if merged != local { try writeStamps(merged) }
    }

    static func storeStamps(_ stamps: [ReaderPDFStamp]) throws {
        if enabled { try save(stamps, replacing: localStamps(), collection: .stamps, id: \.id) }
        try writeStamps(stamps)
    }

    private static func localStamps() -> [ReaderPDFStamp] {
        guard let data = UserDefaults.standard.data(forKey: stampStorage) else { return [] }
        return (try? JSONDecoder().decode([ReaderPDFStamp].self, from: data)) ?? []
    }

    private static func writeStamps(_ stamps: [ReaderPDFStamp]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(stamps), forKey: stampStorage)
    }

    private static func account(for id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func query(in collection: Collection, account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: collection.rawValue,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: true
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private static func records<Value: Codable>(in collection: Collection) throws -> [String: Record<Value>] {
        var query = query(in: collection)
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = value as? [[String: Any]] else { throw StoreError(status: status) }
        var records: [String: Record<Value>] = [:]
        let decoder = PropertyListDecoder()
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data else { throw StoreError(status: errSecDecode) }
            records[account] = try decoder.decode(Record<Value>.self, from: data)
        }
        return records
    }

    private static func encode<Value: Codable>(_ record: Record<Value>) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(record)
    }

    private static func insert<Value: Codable>(_ record: Record<Value>, as key: String,
                                                in collection: Collection) throws -> Bool {
        var item = query(in: collection, account: key)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecValueData as String] = try encode(record)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw StoreError(status: status) }
        return true
    }

    private static func upsert<Value: Codable>(_ record: Record<Value>, as key: String,
                                                in collection: Collection) throws {
        let query = query(in: collection, account: key)
        let attributes = [kSecValueData as String: try encode(record)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            if try insert(record, as: key, in: collection) { return }
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw StoreError(status: status) }
    }
}

struct ReaderPDFSignaturePreset: Codable, Equatable, Identifiable {
    var id = UUID()
    let paths: [[CGPoint]]
    var color = ReaderPDFAnnotationStyle.Color(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    var appearance: ReaderPDFSignatureAppearance?
    var strokeWidth: CGFloat?
    var fontName: String? = nil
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
        let local = try loadLocal()
        guard ReaderPDFPresetSync.enabled else { return local }
        let merged = try ReaderPDFPresetSync.merge(local, collection: .signatures) { $0.id.uuidString }
        if merged != local { try storeLocal(merged) }
        return merged
    }

    @MainActor private static func loadLocal() throws -> [Self] {
        var item = query as [String: Any]
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw StoreError(status: status) }
        return try PropertyListDecoder().decode([Self].self, from: data)
    }

    @MainActor static func store(_ presets: [Self]) throws {
        if ReaderPDFPresetSync.enabled {
            try ReaderPDFPresetSync.save(presets, replacing: loadLocal(), collection: .signatures) { $0.id.uuidString }
        }
        try storeLocal(presets)
    }

    @MainActor private static func storeLocal(_ presets: [Self]) throws {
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
        Group {
            if case .typed(let name)? = preset.appearance {
                GeometryReader { proxy in
                    ReaderPDFTypedSignaturePreview(name: name, font: preset.fontName, color: preset.color, height: proxy.size.height)
                }
            } else {
                Canvas { context, size in
                    let bounds = CGRect(origin: .zero, size: size).insetBy(dx: lineWidth, dy: lineWidth)
                    if let appearance = preset.appearance {
                        context.drawPDFSignatureImage(appearance, in: bounds)
                    } else if let fitted = ReaderPDFStrokeGeometry.fit(preset.paths, inside: bounds) {
                        let style = ReaderPDFPenStyle(width: lineWidth, color: preset.color)
                        context.drawPDFTool(ReaderPDFPenDrawing.artwork(fitted, style: style, smooth: false), size: size)
                    }
                }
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
