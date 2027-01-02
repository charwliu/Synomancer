import SwiftUI
import UniformTypeIdentifiers
import GraphicsCoreHB

struct ReaderPDFSignatureView: View {
    let save: (ReaderPDFSignaturePreset) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var source = Source.keyboard
    @State private var name = ""
    @State private var strokes: [[CGPoint]] = []
    @State private var current: [CGPoint] = []
    @State private var drawing = false
    @State private var importing = false
    @State private var image: ReaderPDFSignatureAppearance?
    @State private var deviceImage: ReaderPDFSignatureAppearance?
    @State private var imageWork: Task<Void, Never>?
    @State private var importFailed = false
    @State private var width: CGFloat = 1.5
    @State private var ink = Ink.black
    @State private var selectedFont: SignatureFont?

    private enum Source: CaseIterable {
        case keyboard, drawing, image
        #if os(macOS)
        case device
        #endif

        var name: LocalizedStringKey {
            switch self {
            case .keyboard: "Keyboard"
            case .drawing:
                #if os(macOS)
                "Trackpad"
                #else
                "Draw"
                #endif
            case .image: "Image"
            #if os(macOS)
            case .device: "iPhone or iPad"
            #endif
            }
        }
    }

    private enum Ink: CaseIterable {
        case black, blue, purple

        var name: LocalizedStringKey {
            switch self {
            case .black: "Black"
            case .blue: "Blue"
            case .purple: "Purple"
            }
        }

        var color: ReaderPDFAnnotationStyle.Color {
            switch self {
            case .black: .init(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
            case .blue: .init(red: 0.13, green: 0.25, blue: 0.68, alpha: 1)
            case .purple: .init(red: 0.43, green: 0.20, blue: 0.59, alpha: 1)
            }
        }
    }

    private enum SignatureFont: String, CaseIterable {
        case snell = "SnellRoundhand"
        case lingWaiSC = "MLingWaiMedium-SC"
        case lingWaiTC = "MLingWaiMedium-TC"

        var title: String {
            switch self {
            case .snell: "Snell Roundhand"
            case .lingWaiSC: "LingWai SC"
            case .lingWaiTC: "LingWai TC"
            }
        }

        static let available: [Self] = allCases.filter { font in
            font == .snell || !HBSystemFonts.shared.matches(font.rawValue).isEmpty
        }
    }

    private var signatureFont: SignatureFont {
        if let selectedFont { return selectedFont }
        guard name.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { return .snell }
        let preferred: SignatureFont = locale.language.script?.identifier == "Hant" ? .lingWaiTC : .lingWaiSC
        if SignatureFont.available.contains(preferred) { return preferred }
        return SignatureFont.available.first { $0 != .snell } ?? .snell
    }

    private var appearance: ReaderPDFSignatureAppearance? {
        switch source {
        case .keyboard:
            let typed = ReaderPDFSignatureAppearance.typed(name.trimmingCharacters(in: .whitespacesAndNewlines))
            return typed.isValid ? typed : nil
        case .drawing: return nil
        case .image: return image
        #if os(macOS)
        case .device: return deviceImage
        #endif
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Signature").font(.title2.weight(.semibold))
            Picker("Signature Source", selection: $source) {
                ForEach(Source.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: source) { _, _ in finishStroke(); drawing = false }

            input
                .frame(maxWidth: .infinity)
                .frame(height: source == .drawing ? 208 : 174)
                .background(.background, in: .rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.28)).allowsHitTesting(false) }

            if source == .keyboard || source == .drawing {
                HStack(spacing: 12) {
                    if source == .keyboard {
                        Picker("Signature Font", selection: Binding(get: { signatureFont }, set: { selectedFont = $0 })) {
                            ForEach(SignatureFont.available, id: \.self) { font in
                                Text(verbatim: font.title).lineLimit(1).tag(font)
                            }
                        }
                        .pickerStyle(.menu)
                        #if os(iOS)
                        .labelsHidden()
                        #endif
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Picker("Line Width", selection: $width) {
                            ForEach([1, 1.5, 2, 3, 4] as [CGFloat], id: \.self) { size in
                                Text("\(size, format: .number) pt").tag(size)
                            }
                        }.labelsHidden()
                    }
                    Spacer(minLength: 6)
                    ForEach(Ink.allCases, id: \.self) { choice in
                        Button {
                            ink = choice
                        } label: {
                            Circle().fill(Color(cgColor: choice.color.cgColor)).frame(width: 20, height: 20)
                                .padding(3)
                                .background { if ink == choice { Circle().strokeBorder(Color.accentColor) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.name)
                        .accessibilityAddTraits(ink == choice ? .isSelected : [])
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create", action: create)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(drawing || imageWork != nil || (appearance == nil && (source != .drawing || strokes.isEmpty)))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 520)
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result { importFile(url) }
            if case .failure = result { importFailed = true }
        }
        .alert("Could Not Import Signature Image", isPresented: $importFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose a supported image under 16 MB.")
        }
        .onDisappear { imageWork?.cancel(); imageWork = nil }
    }

    @ViewBuilder
    private var input: some View {
        switch source {
        case .keyboard:
            ZStack {
                if case .typed(let label)? = appearance {
                    ReaderPDFTypedSignaturePreview(name: label, font: signatureFont.rawValue,
                                                   color: ink.color, height: 130)
                }
                ReaderPDFArtworkTextField(label: "Type your name", text: $name,
                                           font: .custom(signatureFont.rawValue, size: 40))
                    .frame(height: 74)
                    .onChange(of: name) { _, value in
                        if value.count > ReaderPDFSignatureAppearance.maximumNameLength {
                            name = String(value.prefix(ReaderPDFSignatureAppearance.maximumNameLength))
                        }
                    }
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.white, in: .rect(cornerRadius: 9))
            .environment(\.colorScheme, .light)
        case .drawing:
            drawingPad
        case .image:
            VStack(spacing: 12) {
                if let image {
                    appearancePreview(image)
                } else {
                    Label("Drop a signature image here", systemImage: "photo")
                        .foregroundStyle(.secondary)
                }
                Button("Choose Image…") { importing = true }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.isFileURL else { return false }
                importFile(url)
                return true
            }
        #if os(macOS)
        case .device:
            VStack(spacing: 12) {
                if let deviceImage { appearancePreview(deviceImage) }
                ReaderSignatureContinuityButton { data in
                    importImage(for: .device) { data }
                }.fixedSize()
            }.padding(16)
        #endif
        }
    }

    private func appearancePreview(_ appearance: ReaderPDFSignatureAppearance) -> some View {
        Canvas { context, size in
            context.drawPDFSignatureImage(appearance, in: CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 16))
        }
        .background(.white, in: .rect(cornerRadius: 6))
        .accessibilityLabel("Signature Preview")
    }

    private var drawingPad: some View {
        ZStack {
            Canvas { context, size in
                let style = ReaderPDFPenStyle(width: width * 1.4, color: ink.color)
                context.drawPDFTool(ReaderPDFPenDrawing.artwork(strokes + [current], style: style, smooth: false), size: size)
            }
            .background(.white, in: .rect(cornerRadius: 10))
            .allowsHitTesting(false)

            if drawing {
                #if os(macOS)
                ReaderSignatureTrackpad(point: appendPoint, end: finishStroke, done: stopDrawing)
                #else
                Color.clear.contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { appendPoint($0.location) }
                        .onEnded { appendPoint($0.location); finishStroke() })
                    .accessibilityLabel("Signature drawing area")
                #endif
            } else if strokes.isEmpty {
                Button("Start Drawing") { drawing = true }.buttonStyle(.borderedProminent)
            }

            if drawing || !strokes.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Button("Clear") { strokes.removeAll(); current.removeAll() }.disabled(strokes.isEmpty)
                        Spacer()
                        if drawing {
                            #if os(macOS)
                            Text("Press a key when finished").font(.caption).foregroundStyle(.black.opacity(0.6))
                            #endif
                            Button("Done Drawing", action: stopDrawing)
                        } else {
                            Button("Continue Drawing") { drawing = true }
                        }
                    }.padding(10)
                }
            }
        }
    }

    private func appendPoint(_ point: CGPoint) {
        if current.count >= 2_048 { current = ReaderPDFStrokeGeometry.sampled(current, maximum: 1_024) }
        if current.last != point { current.append(point) }
    }

    private func finishStroke() {
        if current.count > 1, strokes.count < 32 { strokes.append(current) }
        current.removeAll(keepingCapacity: true)
    }

    private func stopDrawing() {
        finishStroke()
        drawing = false
    }

    private func importFile(_ url: URL) {
        importImage(for: .image) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            return try? file.read(upToCount: ReaderPDFSignatureAppearance.maximumInputBytes + 1)
        }
    }

    private func importImage(for source: Source, read: @escaping @Sendable () -> Data?) {
        imageWork?.cancel()
        imageWork = Task {
            let worker = Task.detached(priority: .userInitiated) { read().flatMap(ReaderPDFSignatureAppearance.importingImage) }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            imageWork = nil
            guard let result else { importFailed = true; return }
            #if os(macOS)
            if source == .device { deviceImage = result; return }
            #endif
            image = result
        }
    }

    private func create() {
        if let appearance {
            let fontName = source == .keyboard ? signatureFont.rawValue : nil
            save(ReaderPDFSignaturePreset(paths: [], color: ink.color, appearance: appearance, fontName: fontName))
        } else {
            guard source == .drawing,
                  let normalized = ReaderPDFStrokeGeometry.fit(strokes, inside: CGRect(x: 0, y: 0, width: 160, height: 60))
            else { return }
            let maximum = 512 / normalized.count
            let paths = normalized.map { ReaderPDFStrokeGeometry.sampled($0, maximum: maximum) }
            save(ReaderPDFSignaturePreset(paths: paths, color: ink.color, strokeWidth: width))
        }
        dismiss()
    }
}

#if os(macOS)
import AppKit

private struct ReaderSignatureTrackpad: NSViewRepresentable {
    let point: (CGPoint) -> Void
    let end: () -> Void
    let done: () -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.allowedTouchTypes = [.indirect]
        view.setAccessibilityLabel("Signature drawing area")
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.point = point
        view.end = end
        view.done = done
    }

    final class Surface: NSView {
        var point: ((CGPoint) -> Void)?
        var end: (() -> Void)?
        var done: (() -> Void)?
        private var finger: (any NSObjectProtocol)?
        private var dragging = false

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func touchesBegan(with event: NSEvent) {
            guard !dragging, finger == nil, let touch = event.touches(matching: .began, in: self).first else { return }
            finger = touch.identity
            append(touch)
        }

        override func touchesMoved(with event: NSEvent) {
            if let touch = touch(in: event, phase: .moved) { append(touch) }
        }

        override func touchesEnded(with event: NSEvent) {
            guard let touch = touch(in: event, phase: .ended) else { return }
            append(touch)
            finger = nil
            end?()
        }

        override func touchesCancelled(with event: NSEvent) {
            if touch(in: event, phase: .cancelled) != nil { finger = nil; end?() }
        }

        override func mouseDown(with event: NSEvent) {
            guard finger == nil else { return }
            dragging = true
            point?(convert(event.locationInWindow, from: nil))
        }

        override func mouseDragged(with event: NSEvent) {
            if dragging { point?(convert(event.locationInWindow, from: nil)) }
        }

        override func mouseUp(with event: NSEvent) {
            guard dragging else { return }
            dragging = false
            point?(convert(event.locationInWindow, from: nil))
            end?()
        }

        override func keyDown(with event: NSEvent) { done?() }

        private func touch(in event: NSEvent, phase: NSTouch.Phase) -> NSTouch? {
            guard let finger else { return nil }
            return event.touches(matching: phase, in: self).first { $0.identity.isEqual(finger) }
        }

        private func append(_ touch: NSTouch) {
            let device = touch.deviceSize
            guard device.width > 0, device.height > 0 else { return }
            let scale = min(bounds.width / device.width, bounds.height / device.height) * 0.92
            let position = touch.normalizedPosition
            point?(CGPoint(x: bounds.midX + (position.x - 0.5) * device.width * scale,
                           y: bounds.midY + (0.5 - position.y) * device.height * scale))
        }
    }
}

private struct ReaderSignatureContinuityButton: NSViewRepresentable {
    let receive: (Data) -> Void

    func makeNSView(context: Context) -> DeviceButton {
        let button = DeviceButton()
        button.title = String(appLocalized: "Import from iPhone or iPad…")
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(DeviceButton.showDevices)
        NSApp.registerServicesMenuSendTypes([], returnTypes: DeviceButton.imageTypes)
        return button
    }

    func updateNSView(_ button: DeviceButton, context: Context) {
        button.receive = receive
    }

    final class DeviceButton: NSButton, @MainActor NSServicesMenuRequestor {
        static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)]
        var receive: ((Data) -> Void)?
        override var acceptsFirstResponder: Bool { true }

        @objc func showDevices() {
            window?.makeFirstResponder(self)
            guard let event = NSApp.currentEvent else { return }
            let menu = NSMenu()
            menu.addItem(withTitle: String(appLocalized: "Continuity Camera"), action: nil, keyEquivalent: "")
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }

        override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                     returnType: NSPasteboard.PasteboardType?) -> Any? {
            if sendType == nil, let returnType, Self.imageTypes.contains(returnType) { return self }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        func readSelection(from pboard: NSPasteboard) -> Bool {
            guard let data = Self.imageTypes.lazy.compactMap({ pboard.data(forType: $0) }).first else { return false }
            receive?(data)
            return true
        }
    }
}
#endif
