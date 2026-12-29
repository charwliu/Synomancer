@_spi(PDFRendering) import PDFCore
import PDFViewer
import SwiftUI
import UniformTypeIdentifiers

extension PDFViewer.Workspace {
    func applyStamp(_ stamp: ReaderPDFStamp, page: Int, rect: CGRect, replacing: Int? = nil) throws {
        if let image = stamp.image {
            guard let pixels = image.image() else { throw PDFUnsupported("stamp image") }
            place(.imageStamp(in: rect, image: try PDFStampImage(pixels), signature: false, rotation: stamp.rotation ?? 0),
                  page: page, replacing: replacing)
        } else {
            let name = stamp.timestamp == nil ? stamp.standard?.rawValue ?? "Custom" : "Revised"
            let design = try PDFVectorStamp(name: name, label: stamp.text, detail: stamp.revisionLine,
                                            rotation: stamp.rotation ?? 0, color: stamp.color.placementInk)
            place(.vectorStamp(in: rect, stamp: design), page: page, replacing: replacing)
        }
    }

    func applySignature(_ preset: ReaderPDFSignaturePreset, page: Int, rect: CGRect, replacing: Int? = nil) throws {
        let color = preset.color.placementInk
        switch preset.appearance {
        case .typed(let label):
            let design = try PDFVectorStamp(name: "Signature", label: label, color: color)
            place(.vectorStamp(in: rect, stamp: design), page: page, replacing: replacing)
        case .image:
            guard let image = preset.appearance?.image() else { throw PDFUnsupported("signature image") }
            place(.imageStamp(in: rect, image: try PDFStampImage(image), signature: true, rotation: 0),
                  page: page, replacing: replacing)
        case nil:
            let inset = min(3, min(rect.width, rect.height) / 6)
            guard let paths = ReaderPDFStrokeGeometry.fit(preset.paths, inside: rect.insetBy(dx: inset, dy: inset))
            else { throw PDFUnsupported("empty signature") }
            place(.ink(paths: paths, width: preset.inkWidth, color: color), page: page,
                  replacing: replacing, signatureInk: true)
        }
    }
}

private extension ReaderPDFAnnotationStyle.Color {
    var placementInk: PDFInkColor { .init(red: red, green: green, blue: blue) }
}

struct ReaderPDFPlacementPanel: View {
    typealias PlacementPanel = PDFViewer.Placement
    let content: PDFViewer.Workspace
    @Binding var selectedStamp: ReaderPDFStamp
    @Binding var signature: ReaderPDFSignaturePreset?
    @Binding var operationError: String?
    @State private var showingCustomStamps = false
    @AppStorage("readerPDFCustomStamps") private var customStampData = Data()
    @State private var showingNewStamp = false
    @State private var savedSignatures: [ReaderPDFSignaturePreset] = []
    @AppStorage("readerPDFSelectedSignatureID") private var selectedSignatureID = ""
    @State private var showingSignature = false
    @State private var croppingStamp = false
    @State private var selectedImage: (SelectionKey, CGImage)?
    private var image: CGImage? {
        guard let target = content.activeStamp, let selectedImage,
              selectedImage.0 == SelectionKey(document: ObjectIdentifier(content.readingDocument),
                                               page: target.page, slot: target.item.id) else { return nil }
        return selectedImage.1
    }
    private var writingMarks: Bool { content.busy }

    var body: some View {
        Group {
            if let panel = content.placement {
                placementProperties(panel)
            } else if let selected = content.activeStamp {
                selectedProperties(page: selected.page, item: selected.item)
                    .id(SelectionKey(document: ObjectIdentifier(content.readingDocument), page: selected.page, slot: selected.item.id))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: content.placement, initial: true) { _, panel in
            guard panel == .signature else { return }
            do {
                savedSignatures = try ReaderPDFSignaturePreset.load()
                if selectedSignature == nil { selectedSignatureID = savedSignatures.first?.id.uuidString ?? "" }
                signature = selectedSignature
            } catch {
                savedSignatures = []
                signature = nil
                operationError = error.localizedDescription
            }
        }
        .onChange(of: selectedSignatureID) { _, _ in signature = selectedSignature }
        .sheet(isPresented: $showingSignature) { ReaderPDFSignatureView(save: addSignature) }
        .sheet(isPresented: $showingNewStamp) {
            ReaderPDFNewStamp(existingNames: Set(customStamps.map(\.id)), save: addCustomStamp)
        }
    }

    private struct SelectionKey: Hashable {
        let document: ObjectIdentifier
        let page: Int
        let slot: Int
    }

    private func design(_ item: PDFReadingAnnotation) -> ReaderPDFStamp? {
        guard item.kind == "Stamp", let name = item.stampName, name != "Signature" else { return nil }
        let standard = ReaderPDFStamp.Standard(rawValue: name)
        guard standard != nil || name == "Custom" && item.stampRotation != nil else { return nil }
        let lines = (item.contents ?? "").components(separatedBy: "\n")
        let label = lines.first.flatMap { $0.isEmpty ? nil : $0 } ?? standard?.label ?? ""
        guard !label.isEmpty else { return nil }
        return ReaderPDFStamp(text: label, standard: standard, color: color(item),
            revisionLine: lines.count > 1 ? lines[1] : nil, rotation: item.stampRotation ?? 0)
    }

    private func color(_ item: PDFReadingAnnotation) -> ReaderPDFAnnotationStyle.Color {
        let ink = item.stampColor ?? item.annotationColor ?? .init(red: 0, green: 0, blue: 0)
        return .init(red: ink.r, green: ink.g, blue: ink.b, alpha: 1)
    }

    private func selectedProperties(page: Int, item: PDFReadingAnnotation) -> some View {
        let signed = item.stampName == "Signature"
        let design = design(item)
        let angle = item.stampRotation ?? 0
        return propertyScroll(spacing: 12) {
            placementHeader(signed ? "Signature" : "Stamp", dismiss: closePlacementPanel)
            if signed {
                Group {
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                            .rotationEffect(.degrees(-Double(angle)))
                    } else if item.kind == "Ink" {
                        ReaderPDFSignaturePreview(preset: .init(paths: item.signaturePaths, color: color(item)))
                    } else if let text = item.contents, !text.isEmpty {
                        ReaderPDFSignaturePreview(preset: .init(paths: [], color: color(item), appearance: .typed(text)))
                    } else {
                        Image(systemName: "signature").font(.largeTitle)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 88, maxHeight: 108)
                .padding(10).background(.quaternary, in: .rect(cornerRadius: 8))
                if item.kind == "Ink" || (item.stampRotation != nil && item.contents?.isEmpty == false && image == nil) {
                    toolColorChoices(selection: Binding(get: { color(item) }, set: { newValue in
                        guard let newValue else { return }
                        if item.kind == "Ink" {
                            content.recolorSignature(newValue.placementInk)
                        } else if let label = item.contents {
                            do {
                                let stamp = try PDFVectorStamp(name: "Signature", label: label, rotation: angle,
                                                               color: newValue.placementInk)
                                content.place(.vectorStamp(in: item.bounds, stamp: stamp), page: page, replacing: item.id)
                            } catch { operationError = error.localizedDescription }
                        }
                    }))
                }
                Button("Replace Signature", systemImage: "arrow.triangle.2.circlepath") {
                    content.replacePlacement(.signature)
                }
            } else if !item.bounds.isEmpty {
                Group {
                    if item.hasStampAppearance {
                        content.stampPreview(page: page, item: item)
                    } else if let design {
                        ReaderPDFStampPreview(stamp: design)
                            .aspectRatio(item.bounds.width / item.bounds.height, contentMode: .fit)
                    } else {
                        Image(systemName: "seal").font(.largeTitle)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 108)
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 100)
                .background(.quaternary, in: .rect(cornerRadius: 8))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Stamp Preview")

                HStack {
                    Button("Rotate Left", systemImage: "rotate.left") { rotate(item, page: page, by: 90) }
                    Button("Rotate Right", systemImage: "rotate.right") { rotate(item, page: page, by: -90) }
                }
                .disabled(!item.hasStampAppearance && design == nil)
                if let image {
                    Button("Crop…", systemImage: "crop") { croppingStamp = true }
                        .sheet(isPresented: $croppingStamp) {
                            ReaderPDFImageCropSheet(preview: image) { crop in
                                cropStamp(item, page: page, source: image, region: crop)
                            }
                        }
                }
            }
        }
        .disabled(writingMarks)
        .accessibilityIdentifier(signed ? "ReaderPDFSignatureProperties" : "ReaderPDFStampProperties")
        .task {
            selectedImage = nil
            guard item.kind == "Stamp" else { return }
            do {
                let pixels = try await content.readingDocument.stampImage(page: page, index: item.id)
                if let pixels, !Task.isCancelled {
                    let key = SelectionKey(document: ObjectIdentifier(content.readingDocument), page: page, slot: item.id)
                    selectedImage = (key, pixels)
                }
            } catch { if !Task.isCancelled { operationError = error.localizedDescription } }
        }
    }

    private func rotate(_ item: PDFReadingAnnotation, page: Int, by degrees: Int) {
        let size = content.pageSize(page)
        let bounds = item.bounds
        guard !bounds.isEmpty else { return }
        let scale = min(1, size.width / bounds.height, size.height / bounds.width)
        let w = bounds.height * scale, h = bounds.width * scale
        let rect = CGRect(x: min(max(0, bounds.midX - w / 2), size.width - w),
                          y: min(max(0, bounds.midY - h / 2), size.height - h), width: w, height: h)
        if item.hasStampAppearance {
            content.rotateStamp(page: page, slot: item.id, box: rect, degrees: degrees)
            return
        }
        let angle = ((item.stampRotation ?? 0) + degrees + 360) % 360
        do {
            if var stamp = design(item) {
                stamp.rotation = angle
                try content.applyStamp(stamp, page: page, rect: rect, replacing: item.id)
            }
        } catch { operationError = error.localizedDescription }
    }

    private func cropStamp(_ item: PDFReadingAnnotation, page: Int, source: CGImage, region: CGRect) {
        let pixels = region.applying(CGAffineTransform(scaleX: CGFloat(source.width), y: CGFloat(source.height)))
        guard let cropped = source.cropping(to: pixels.integral) else { return }
        let angle = item.stampRotation ?? 0
        let transform = CGAffineTransform(translationX: item.bounds.midX, y: item.bounds.midY)
            .rotated(by: -CGFloat(angle) * .pi / 180)
            .scaledBy(x: angle.isMultiple(of: 180) ? item.bounds.width : item.bounds.height,
                      y: angle.isMultiple(of: 180) ? item.bounds.height : item.bounds.width)
            .translatedBy(x: -0.5, y: -0.5)
        do {
            content.place(.imageStamp(in: region.applying(transform), image: try PDFStampImage(cropped),
                                      signature: false, rotation: angle), page: page, replacing: item.id)
        } catch { operationError = error.localizedDescription }
    }

    private func closePlacementPanel() { content.closePlacement() }

    private func selectStamp(_ stamp: ReaderPDFStamp) {
        selectedStamp = stamp
        guard let target = content.activeStamp else { return }
        do {
            try content.applyStamp(stamp.applied(), page: target.page, rect: target.item.bounds, replacing: target.item.id)
        } catch { operationError = error.localizedDescription }
    }

    private func selectSignature(_ preset: ReaderPDFSignaturePreset) {
        selectedSignatureID = preset.id.uuidString
        signature = preset
        guard let target = content.activeStamp else { return }
        do {
            try content.applySignature(preset, page: target.page, rect: target.item.bounds, replacing: target.item.id)
        } catch { operationError = error.localizedDescription }
    }

    private func propertyScroll<Content: View>(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing, content: content)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func placementHeader(_ title: LocalizedStringKey, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button("Close Properties", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private func toolColorChoices(selection: Binding<ReaderPDFAnnotationStyle.Color?>) -> some View {
        let colors: [(LocalizedStringKey, ReaderPDFAnnotationStyle.Color)] = [
            ("Black", .init(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)),
            ("Yellow", .init(red: 1, green: 0.96, blue: 0.65, alpha: 1)),
            ("Red", .init(red: 0.73, green: 0.18, blue: 0.16, alpha: 1)),
            ("Green", .init(red: 0.14, green: 0.48, blue: 0.30, alpha: 1)),
            ("Blue", .init(red: 0.19, green: 0.32, blue: 0.72, alpha: 1)),
            ("Purple", .init(red: 0.47, green: 0.23, blue: 0.62, alpha: 1))
        ]
        return HStack(spacing: 6) {
            ForEach(colors.indices, id: \.self) { index in
                let (name, color) = colors[index]
                let selected = selection.wrappedValue == color
                Button {
                    selection.wrappedValue = color
                } label: {
                    Circle().fill(Color(cgColor: color.cgColor)).frame(width: 20, height: 20)
                        .padding(3)
                        .background {
                            if selected { Circle().strokeBorder(Color.accentColor, lineWidth: 1.5) }
                        }
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityLabel(name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func placementProperties(_ panel: PlacementPanel) -> some View {
        propertyScroll {
            placementHeader(panel == .stamp ? "Stamps" : "Signatures", dismiss: closePlacementPanel)
            if panel == .stamp {
                stampChoices
            } else {
                signatureChoices
            }
        }
        .accessibilityIdentifier(panel == .stamp ? "ReaderPDFStamps" : "ReaderPDFSignatures")
    }

    private var stampChoices: some View {
        Group {
            Picker("Stamp Library", selection: $showingCustomStamps) {
                Text("Standard").tag(false)
                Text("Custom").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if showingCustomStamps {
                Button("New Stamp", systemImage: "plus") {
                    showingNewStamp = true
                }.disabled(customStamps.count >= 32)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 8) {
                ForEach(showingCustomStamps ? customStamps : ReaderPDFStamp.standardStamps) { stamp in
                    Button {
                        selectStamp(stamp)
                    } label: {
                        ReaderPDFStampPreview(stamp: stamp).frame(height: 40)
                            .padding(6)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(.quaternary, in: .rect(cornerRadius: 6))
                            .overlay {
                                if selectedStamp == stamp {
                                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(stamp.accessibleName)
                    .accessibilityAddTraits(selectedStamp == stamp ? .isSelected : [])
                    .contextMenu {
                        if stamp.standard == nil {
                            Button("Delete Custom Stamp", role: .destructive) { removeCustomStamp(stamp) }
                        }
                    }
                }
            }
        }.disabled(writingMarks)
    }

    private var signatureChoices: some View {
        Group {
            Button("New Signature", systemImage: "plus") { showingSignature = true }
                .disabled(savedSignatures.count >= ReaderPDFSignaturePreset.maximumCount)
            ForEach(Array(savedSignatures.enumerated()), id: \.element.id) { index, preset in
                Button {
                    selectSignature(preset)
                } label: {
                    ReaderPDFSignaturePreview(preset: preset, lineWidth: 2.5)
                        .frame(height: 52)
                        .padding(7)
                        .background(.quaternary, in: .rect(cornerRadius: 6))
                        .overlay {
                            if selectedSignatureID == preset.id.uuidString {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Signature \(index + 1)")
                .accessibilityAddTraits(selectedSignatureID == preset.id.uuidString ? .isSelected : [])
                .contextMenu {
                    Button("Delete Saved Signature", role: .destructive) { removeSignature(preset) }
                }
            }
            if let selectedSignature, selectedSignature.supportsInkColor {
                toolColorChoices(selection: Binding(get: { selectedSignature.color }, set: { color in
                    if let color { changeSignatureColor(color, for: selectedSignature) }
                }))
            }
        }.disabled(writingMarks)
    }

    private var customStamps: [ReaderPDFStamp] {
        (try? JSONDecoder().decode([ReaderPDFStamp].self, from: customStampData)) ?? []
    }

    private func addCustomStamp(_ stamp: ReaderPDFStamp) {
        guard stamp.isValid, customStamps.count < 32, !customStamps.contains(where: { $0.id == stamp.id }),
              let data = try? JSONEncoder().encode(customStamps + [stamp]) else { return }
        customStampData = data
        selectStamp(stamp)
    }

    private func removeCustomStamp(_ stamp: ReaderPDFStamp) {
        guard let data = try? JSONEncoder().encode(customStamps.filter { $0.id != stamp.id }) else { return }
        customStampData = data
        if selectedStamp == stamp { selectedStamp = ReaderPDFStamp.standardStamps[0] }
    }

    private var selectedSignature: ReaderPDFSignaturePreset? {
        savedSignatures.first { $0.id.uuidString == selectedSignatureID }
    }

    private func addSignature(_ preset: ReaderPDFSignaturePreset) {
        do {
            var presets = try ReaderPDFSignaturePreset.load()
            guard presets.count < ReaderPDFSignaturePreset.maximumCount else { return }
            presets.append(preset)
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
            selectSignature(preset)
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func removeSignature(_ preset: ReaderPDFSignaturePreset) {
        do {
            let presets = try ReaderPDFSignaturePreset.load().filter { $0.id != preset.id }
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
            signature = selectedSignature
            if selectedSignatureID == preset.id.uuidString { selectedSignatureID = presets.first?.id.uuidString ?? "" }
        } catch { operationError = error.localizedDescription }
    }

    private func changeSignatureColor(_ color: ReaderPDFAnnotationStyle.Color, for preset: ReaderPDFSignaturePreset) {
        do {
            var presets = try ReaderPDFSignaturePreset.load()
            guard let index = presets.firstIndex(where: { $0.id == preset.id }) else { return }
            presets[index].color = color
            try ReaderPDFSignaturePreset.store(presets)
            savedSignatures = presets
            signature = selectedSignature
        } catch { operationError = error.localizedDescription }
    }

}

private struct ReaderPDFNewStamp: View {
    let existingNames: Set<String>
    let save: (ReaderPDFStamp) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var usesImage = false
    @State private var name = ""
    @State private var timestamp: ReaderPDFStamp.Timestamp?
    @State private var appearance: ReaderPDFSignatureAppearance?
    @State private var importing = false
    @State private var preparingImage = false
    @State private var error: String?

    private var draft: ReaderPDFStamp {
        .init(text: name.trimmingCharacters(in: .whitespacesAndNewlines), standard: nil,
              color: ReaderPDFStamp.Standard.draft.color, image: usesImage ? appearance : nil,
              timestamp: usesImage ? nil : timestamp)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Custom Stamp").font(.headline)
            Picker("Stamp Source", selection: $usesImage) {
                Text("Text").tag(false)
                Text("Image").tag(true)
            }
            .pickerStyle(.segmented)
            TextField(usesImage ? "Stamp Name" : "Stamp Text", text: $name).textFieldStyle(.roundedBorder)
            if usesImage {
                Button("Choose Image…", systemImage: "photo") { importing = true }.disabled(preparingImage)
                if preparingImage { ProgressView() }
                if let error { Text(error).foregroundStyle(.secondary) }
            } else {
                Picker("Include Timestamp", selection: $timestamp) {
                    Text("None").tag(nil as ReaderPDFStamp.Timestamp?)
                    ForEach(ReaderPDFStamp.Timestamp.allCases) { option in
                        Text(option.title).tag(Optional(option))
                    }
                }
            }
            if draft.isValid, !usesImage || appearance != nil {
                ReaderPDFStampPreview(stamp: draft.applied()).frame(height: 72)
            }
            if existingNames.contains(draft.id) {
                Text("A custom stamp already uses this name.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    save(draft)
                    dismiss()
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(preparingImage || !draft.isValid || (usesImage && appearance == nil) || existingNames.contains(draft.id))
            }
        }
        .padding(20)
        .frame(idealWidth: 380)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], onCompletion: importImage)
    }

    private func importImage(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else { return }
        preparingImage = true
        error = nil
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      (1...ReaderPDFSignatureAppearance.maximumInputBytes).contains(size),
                      let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil as ReaderPDFSignatureAppearance? }
                return ReaderPDFSignatureAppearance.importingImage(data)
            }.value
            preparingImage = false
            if let image {
                appearance = image
                if name.isEmpty { name = String(url.deletingPathExtension().lastPathComponent.prefix(64)) }
            } else {
                error = String(appLocalized: "Could not open this image.")
            }
        }
    }
}

private struct ReaderPDFImageCropSheet: View {
    let preview: CGImage
    let onCrop: (CGRect) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var crop: CGRect?

    var body: some View {
        let scale = min(520 / CGFloat(preview.width), 320 / CGFloat(preview.height))
        let width = CGFloat(preview.width) * scale
        let height = CGFloat(preview.height) * scale
        return VStack(alignment: .leading, spacing: 12) {
            Text("Crop Image").font(.headline)
            Text("Drag over the part of the image you want to keep.").foregroundStyle(.secondary)
            Image(decorative: preview, scale: 1)
                .resizable()
                .frame(width: width, height: height)
                .overlay(alignment: .topLeading) {
                    if let crop {
                        Rectangle()
                            .strokeBorder(.blue, lineWidth: 2)
                            .background(.blue.opacity(0.12))
                            .frame(width: crop.width * width, height: crop.height * height)
                            .position(x: crop.midX * width, y: crop.midY * height)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                    let start = value.startLocation
                    let end = value.location
                    let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                      width: abs(end.x - start.x), height: abs(end.y - start.y))
                        .intersection(CGRect(x: 0, y: 0, width: width, height: height))
                    if !rect.isNull {
                        crop = CGRect(x: rect.minX / width, y: rect.minY / height,
                                      width: rect.width / width, height: rect.height / height)
                    }
                })
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Crop") {
                    guard let crop else { return }
                    onCrop(crop)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(crop.map { $0.width * width < 2 || $0.height * height < 2 } ?? true)
            }
        }
        .padding(20)
        .frame(minWidth: 340)
    }
}
