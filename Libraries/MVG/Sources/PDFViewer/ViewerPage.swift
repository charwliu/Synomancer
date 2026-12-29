import PDFRenderer
@_spi(PDFRendering) import PDFCore
import SwiftUI

enum ViewerTool: String, CaseIterable {
    case scroll = "hand.draw"
    case select = "selection.pin.in.out"
    case move = "arrow.up.and.down.and.arrow.left.and.right"
    case ink = "pencil.tip.crop.circle"
    case eraser = "eraser"
    case square = "rectangle"
    case ellipse = "oval"
    case line = "line.diagonal"
    case arrow = "arrow.up.right"
    case polyline = "point.topleft.down.to.point.bottomright.curvepath"
    case polygon = "pentagon"
    case freeText = "textformat"
    case link = "link"
    case note = "note.text"
    var title: LocalizedStringKey {
        switch self {
        case .scroll: "Scroll"
        case .select: "Select text"
        case .move: "Move annotation"
        case .ink: "Draw"
        case .eraser: "Eraser"
        case .square: "Rectangle"
        case .ellipse: "Ellipse"
        case .line: "Line"
        case .arrow: "Arrow"
        case .polyline: "Polyline"
        case .polygon: "Polygon"
        case .link: "Add or edit link"
        case .note: "Add note"
        case .freeText: "Text box"
        }
    }
}

struct ViewerFrames: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ViewerPage: View {
    let model: ViewerModel
    let revision: ViewerRevision
    let page: Int
    let width: CGFloat
    let tool: ViewerTool
    let scope: UUID
    let penWidth: CGFloat
    let penColor: PDFInkColor
    let eraseTolerance: CGFloat
    private var tint: Color { Color(red: penColor.r, green: penColor.g, blue: penColor.b) }
    @State private var eraseTarget: PDFReadingAnnotation?
    var spoken: [CGRect] = []
    @Environment(\.displayScale) var displayScale
    @State private var frame: PDFMetalDocument.DisplayFrame?
    @State private var error: String?
    @State private var text: PDFReadingPage?
    @State private var overlay: PDFMetalDocument.AnnotationLayer?
    @State private var overlayKey: Key?
    @State private var overlayError: String?
    @State private var hitItems = [PDFReadingAnnotation]()
    @State private var hitKey: Key?
    // Annots slots are revision-local. Never hit-test an old slot while a
    // deletion, undo or zoom is rebuilding the interactive layer.
    private var annotations: [PDFReadingAnnotation] { hitKey == layerKey ? hitItems : [] }
    @State private var path = [CGPoint]()
    @State private var vertices = [CGPoint]()

    private var vertexTool: Bool { tool == .polyline || tool == .polygon }

    private func finishShape() {
        let closed = tool == .polygon
        guard vertexTool, vertices.count >= (closed ? 3 : 2) else { return }
        model.edit([.init(page: page, action: .polyline(points: vertices, closed: closed, width: penWidth, color: penColor))])
        vertices = []
    }

    private var shapeControls: some View {
        HStack {
            Button { vertices = [] } label: { Label("Cancel", systemImage: "xmark") }
            Button { if !vertices.isEmpty { vertices.removeLast() } } label: {
                Label("Remove last point", systemImage: "arrow.uturn.backward")
            }
            Button(action: finishShape) { Label("Finish shape", systemImage: "checkmark") }
                .disabled(vertices.count < (tool == .polygon ? 3 : 2))
        }
        .labelStyle(.iconOnly).buttonStyle(.bordered)
        .padding(6).background(.regularMaterial, in: Capsule())
    }

    private func movement(_ start: CGPoint, _ end: CGPoint) -> (PDFReadingAnnotation, CGSize)? {
        let size = revision.sizes[page - 1]
        let hit = CGPoint(x: start.x / factor, y: start.y / factor)
        guard let item = annotations.last(where: {
            $0.supportsEditing
                && $0.bounds.contains(hit)
        }), item.bounds.width <= size.width, item.bounds.height <= size.height else { return nil }
        let dx = min(size.width - item.bounds.maxX, max(-item.bounds.minX, (end.x - start.x) / factor))
        let dy = min(size.height - item.bounds.maxY, max(-item.bounds.minY, (end.y - start.y) / factor))
        return (item, CGSize(width: dx, height: dy))
    }

    private var factor: CGFloat { width / revision.sizes[page - 1].width }
    private struct Key: Hashable {
        let id: UUID
        let width: CGFloat
        let scale: CGFloat
    }
    private var layerKey: Key {
        Key(id: revision.overlays[page]?.current ?? revision.bodyID, width: width, scale: displayScale)
    }

    @ViewBuilder private var appearanceLayer: some View {
        if let overlay {
            let scaleX = width / overlay.pixels.width
            let scaleY = revision.sizes[page - 1].height * factor / overlay.pixels.height
            ForEach(overlay.patches) { patch in
                ViewerPageSurface(frame: patch.frame, transparent: true) { [id = patch.frame.id] in
                    guard self.overlay?.patches.contains(where: { $0.frame.id == id }) == true else { return }
                    overlayError = String(localized: "Unable to display PDF annotations.")
                }
                .frame(width: patch.region.width * scaleX, height: patch.region.height * scaleY)
                .position(x: patch.region.midX * scaleX, y: patch.region.midY * scaleY)
                .allowsHitTesting(false)
            }
        }
        if let overlayError { Text(verbatim: overlayError).foregroundStyle(.red) }
    }

    var body: some View {
        ZStack {
            Color.white
            if let frame {
                ViewerPageSurface(frame: frame) { [id = frame.id] in
                    guard self.frame?.id == id else { return }
                    self.frame = nil
                    error = String(localized: "Unable to display PDF page.")
                }
                .allowsHitTesting(false)
            } else if let error {
                Text(verbatim: error).foregroundStyle(.red)
            } else {
                ProgressView()
            }
            appearanceLayer
            if !spoken.isEmpty {
                Path { shape in
                    let transform = CGAffineTransform(scaleX: factor, y: factor)
                    for bounds in spoken { shape.addRect(bounds.applying(transform)) }
                }.fill(Color.orange.opacity(0.35)).allowsHitTesting(false)
            }
            if let selected = model.selection.first(where: { $0.page == page }) {
                ViewerSelectionOverlay(quads: selected.quads, factor: factor)
            }
            if tool == .link {
                ForEach(annotations.filter { $0.kind == "Link" }) { item in
                    let r = item.bounds
                    Rectangle().stroke(.blue, lineWidth: 1)
                        .frame(width: r.width * factor, height: r.height * factor)
                        .position(x: r.midX * factor, y: r.midY * factor)
                }.allowsHitTesting(false)
            }
            if tool == .move {
                if let first = path.first, let last = path.last, let (item, delta) = movement(first, last) {
                    let box = item.bounds.offsetBy(dx: delta.width, dy: delta.height)
                    Rectangle().stroke(.blue, lineWidth: 2)
                        .frame(width: box.width * factor, height: box.height * factor)
                        .position(x: box.midX * factor, y: box.midY * factor)
                        .allowsHitTesting(false)
                }
            } else if vertexTool {
                let points = vertices.map { CGPoint(x: $0.x * factor, y: $0.y * factor) }
                Path { p in
                    p.addLines(points)
                    if let last = path.last, !points.isEmpty { p.addLine(to: last) }
                    if tool == .polygon && points.count >= 3 { p.closeSubpath() }
                }.stroke(tint, lineWidth: factor * penWidth).allowsHitTesting(false)
                Path { p in
                    for point in points {
                        p.addEllipse(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
                    }
                }.fill(tint).allowsHitTesting(false)
            } else if tool == .ink, path.count > 1 {
                ViewerInkOverlay(points: path, width: factor * penWidth,
                                 color: tint)
            } else if tool != .eraser, let a = path.first, let b = path.last {
                Path { p in
                    let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
                    switch tool {
                    case .square, .freeText, .link: p.addRect(box)
                    case .ellipse: p.addEllipse(in: box)
                    case .line, .arrow:
                        p.addLines([a, b])
                        if tool == .arrow {
                            let wings = arrowWings(from: a, to: b, width: penWidth * factor)
                            if wings.count == 2 { p.addLines([wings[0], b, wings[1]]) }
                        }
                    default: p.addLines(path)
                    }
                }.stroke(tint, style: StrokeStyle(lineWidth: factor * penWidth, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
            }
            if tool == .scroll {
                ForEach(annotations) { item in
                    let r = item.bounds
                    Button {
                        if case .page(let target) = item.link {
                            model.navigate(to: target, point: item.destinationPoint)
                        } else {
                            model.draft = item.field?.value ?? item.contents ?? ""
                            model.active = (page, item)
                        }
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(item.field?.name ?? item.contents ?? item.kind))
                    .frame(width: max(1, r.width * factor), height: max(1, r.height * factor))
                    .position(x: r.midX * factor, y: r.midY * factor)
                }
            }
        }
        .frame(width: width, height: revision.sizes[page - 1].height * factor)
        .clipped()
        .contentShape(Rectangle())
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: ViewerFrames.self, value: [page: proxy.frame(in: .named(scope))])
            }
        )
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { v in
                if path.isEmpty { path.append(v.startLocation) }
                if tool != .ink && path.count > 1 { path.removeLast() }
                if path.count < 65536 { path.append(v.location) }
            }.onEnded { v in
                defer { path = [] }
                let scale = factor
                func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / scale, y: p.y / scale) }
                switch tool {
                case .move:
                    if let (item, delta) = movement(v.startLocation, v.location), delta != .zero {
                        model.edit([.init(page: page, action: .move(index: item.id, by: delta))])
                    }
                case .eraser:
                    eraseTarget = annotations.last {
                        $0.kind == "Ink" && $0.supportsEditing && $0.bounds.insetBy(dx: -eraseTolerance, dy: -eraseTolerance).contains(local(v.location))
                    }
                case .ink:
                    if path.count > 1 {
                        model.edit([PDFEdit(page: page, action: .ink(paths: [path.map(local)], width: penWidth, color: penColor))])
                    }
                case .polyline, .polygon:
                    let point = local(v.location)
                    guard vertices.count < 8192, !vertices.contains(point),
                          CGRect(origin: .zero, size: revision.sizes[page - 1]).contains(point) else { return }
                    vertices.append(point)
                case .line, .arrow:
                    let a = local(v.startLocation), b = local(v.location)
                    guard hypot(b.x - a.x, b.y - a.y) >= 2 else { return }
                    model.edit([.init(page: page, action: .line(from: a, to: b, arrow: tool == .arrow,
                                                                width: penWidth, color: penColor))])
                case .square, .ellipse, .freeText, .link:
                    let a = local(v.startLocation)
                    let b = local(v.location)
                    let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
                    if tool == .link {
                        if box.width >= 4, box.height >= 4 {
                            model.linkBox = (page, box)
                        } else if let item = annotations.last(where: { $0.kind == "Link" && $0.bounds.contains(a) }) {
                            model.active = (page, item)
                        }
                    } else if tool == .freeText {
                        guard box.width >= 16, box.height >= 20 else {
                            model.error = String(localized: "Drag to create a larger text box.")
                            return
                        }
                        model.draft = ""
                        model.textBox = (page, box)
                    } else if !box.isEmpty {
                        let action: PDFPageEdit = tool == .ellipse
                            ? .ellipse(box, width: penWidth, color: penColor) : .square(box, width: penWidth, color: penColor)
                        model.edit([.init(page: page, action: action)])
                    }
                case .note:
                    model.draft = ""
                    model.note = (page, local(v.location))
                default: break
                }
            }, including: tool == .scroll || tool == .select ? .subviews : .gesture
        )
        .overlay {
            if vertexTool, let last = vertices.last {
                shapeControls.position(x: min(max(75, last.x * factor), max(75, width - 75)),
                                       y: last.y * factor + (last.y * factor > 64 ? -42 : 42))
            }
        }
        .confirmationDialog("Delete annotation?", isPresented: Binding(
            get: { eraseTarget != nil }, set: { if !$0 { eraseTarget = nil } }
        ), presenting: eraseTarget) { item in
            Button("Delete", role: .destructive) {
                guard model.current?.id == revision.id, revision.canEditPages else { return }
                model.edit([.init(page: page, action: .remove(index: item.id))])
            }
        }
        .onChange(of: tool) { path = []; vertices = []; eraseTarget = nil }
        .onChange(of: revision.id) { path = []; vertices = []; eraseTarget = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Page \(page)"))
        .accessibilityValue(Text(text?.text ?? ""))
        .task(id: Key(id: revision.bodyID, width: width, scale: displayScale)) {
            error = nil
            if frame == nil, let preview = model.previews.first(where: { $0.page == page }) {
                frame = preview.body
                if overlay == nil { overlay = preview.annotations }
            }
            if revision.reader.usesZoomLayers {
                text = nil
            } else if text?.size != revision.sizes[page - 1] { text = nil }
            do {
                let rendered = try await revision.renderer.displayFrame(
                    page: page, width: width * displayScale, size: revision.sizes[page - 1], displayScale: displayScale)
                try Task.checkCancellation()
                frame = rendered
                if overlayKey == layerKey, let overlay {
                    model.remember(.init(page: page, body: rendered, annotations: overlay), revision: revision.id)
                }
            } catch is CancellationError { return } catch {
                guard !Task.isCancelled else { return }
                self.error = String(describing: error)
                frame = nil
            }
            let pageText = try? await revision.reader.text(page, displayWidth: width)
            if !Task.isCancelled { text = pageText }
        }
        .task(id: layerKey) {
            let update = revision.overlays[page]
            let prior = overlayKey == Key(id: update?.previous ?? revision.bodyID, width: width, scale: displayScale)
                ? overlay : nil
            overlayError = nil
            do {
                let next = try await revision.renderer.annotationLayer(
                    page: page, width: width * displayScale, size: revision.sizes[page - 1], displayScale: displayScale,
                    previous: prior, changedSlots: update?.slots ?? [])
                try Task.checkCancellation()
                overlay = next
                overlayKey = layerKey
                if let frame, frame.pixels == next.pixels {
                    model.remember(.init(page: page, body: frame, annotations: next), revision: revision.id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                overlay = nil
                overlayKey = nil
                overlayError = String(describing: error)
            }
            let items = try? await revision.reader.annotations(page, displayWidth: width)
            if !Task.isCancelled {
                hitItems = items ?? []
                hitKey = layerKey
            }
        }
        .onDisappear {
            frame = nil
            overlay = nil
            overlayKey = nil
            text = nil
            hitItems = []
            hitKey = nil
            vertices = []
            path = []
        }
    }
}
