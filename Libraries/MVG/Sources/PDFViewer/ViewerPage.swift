import PDFRenderer
@_spi(PDFRendering) import PDFCore
import SwiftUI

/// The same local path drives both the pointer target and the selection border.
struct ViewerAnnotationTarget {
    let box: CGRect
    let outline: Path

    init(_ item: PDFReadingAnnotation, factor: CGFloat) {
        let quads = item.markupQuadrilaterals
        let frame = quads.isEmpty ? item.bounds : item.markupRegions.reduce(CGRect.null) { $0.union($1) }
        box = frame
        outline = Path { path in
            if quads.isEmpty {
                path.addRect(CGRect(x: 0, y: 0, width: frame.width * factor, height: frame.height * factor))
                return
            }
            for quad in quads {
                for (i, vertex) in quad.vertices.enumerated() {
                    let point = CGPoint(x: (vertex.x - frame.minX) * factor, y: (vertex.y - frame.minY) * factor)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
            }
        }
    }
}

enum ViewerTool: String, CaseIterable {
    case scroll = "hand.draw"
    case select = "selection.pin.in.out"
    case move = "arrow.up.and.down.and.arrow.left.and.right"
    case ink = "pencil.tip.crop.circle"
    case eraser = "eraser"
    case square = "rectangle"
    case ellipse = "oval"
    case line = "line.diagonal"
    case doubleArrow = "arrow.up.right.and.arrow.down.left"
    case cloud = "cloud"
    case freeformCloud = "cloud.fill"
    case callout = "text.bubble"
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
        case .doubleArrow: "Double Arrow"
        case .cloud: "Cloud"
        case .freeformCloud: "Freeform Cloud"
        case .callout: "Callout"
        case .arrow: "Arrow"
        case .polyline: "Polyline"
        case .polygon: "Polygon"
        case .link: "Add or edit link"
        case .note: "Add note"
        case .freeText: "Text Tool"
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
    let inlineEnabled: Bool
    let canChangeAnnotation: Bool
    let paragraphLookup: PDFViewerParagraph.Lookup?
    let placement: ((Int, CGPoint, CGSize) -> Void)?
    let shapeStyle: ViewerToolStyle
    let penWidth: CGFloat
    let penColor: PDFInkColor
    let eraseTolerance: CGFloat
    let previewInk: PDFInkColor?
    private var tint: Color { Color(red: penColor.r, green: penColor.g, blue: penColor.b) }
    @State private var hoveredLine: CGRect?
    @State private var bodyLines = [CGRect]()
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

    private var vertexTool: Bool { tool == .polyline || tool == .polygon || tool == .freeformCloud }

    private func cloudPreview(_ points: [CGPoint]) -> Path {
        (try? PDFCloudBorder(points, width: penWidth, intensity: shapeStyle.intensity).preview(scale: factor)) ?? Path()
    }

    private func addShape(_ action: PDFPageEdit) {
        var edit = PDFEdit(page: page, action: action)
        var stroke = PDFAnnotationStroke(width: penWidth, dash: shapeStyle.dash)
        if shapeStyle.cloud || tool == .cloud || tool == .freeformCloud {
            stroke.cloudIntensity = shapeStyle.intensity
        }
        if tool.isClosedShape {
            stroke.hatch = shapeStyle.hatch
            stroke.hidden = shapeStyle.noStroke
        }
        if tool == .doubleArrow { stroke.start = .closedArrow }
        if tool == .doubleArrow || tool == .arrow { stroke.end = .closedArrow }
        if tool == .arrow || tool == .doubleArrow {
            edit.interior = .fill(color: penColor, opacity: shapeStyle.opacity)
        } else if shapeStyle.filled && tool != .line && tool != .polyline {
            edit.interior = .fill(color: shapeStyle.fill, opacity: shapeStyle.fillOpacity)
        }
        edit.annotationStroke = stroke
        edit.annotationOpacity = shapeStyle.opacity
        model.edit([edit], autosave: tool.isClosedShape || tool.isStraightLine)
    }

    private func finishShape() {
        let closed = tool != .polyline
        guard vertexTool, vertices.count >= (closed ? 3 : 2) else { return }
        addShape(.polyline(points: vertices, closed: closed, width: penWidth, color: penColor))
        vertices = []
    }

    private var shapeControls: some View {
        HStack {
            Button { vertices = [] } label: { Label("Cancel", systemImage: "xmark") }
            Button { if !vertices.isEmpty { vertices.removeLast() } } label: {
                Label("Remove last point", systemImage: "arrow.uturn.backward")
            }
            Button(action: finishShape) { Label("Finish shape", systemImage: "checkmark") }
                .disabled(vertices.count < (tool == .polyline ? 2 : 3))
        }
        .labelStyle(.iconOnly).buttonStyle(.bordered)
        .padding(6).background(.regularMaterial, in: Capsule())
    }

    @GestureState private var moving: (Int, CGSize)?

    private struct LiftKey: Hashable {
        let layer: Key
        let slot: Int
    }
    private struct Lift {
        let key: LiftKey
        let item: PDFReadingAnnotation
        let stationary: PDFMetalDocument.AnnotationLayer
        let floating: PDFMetalDocument.AnnotationLayer
    }
    @State private var lift: Lift?
    @State private var dropped: CGSize?
    private var liftKey: LiftKey? {
        guard let slot = moving?.0, hitKey == layerKey else { return nil }
        return LiftKey(layer: layerKey, slot: slot)
    }

    private func activate(_ item: PDFReadingAnnotation, inline: Bool = false) {
        guard model.current?.id == revision.id, !model.operation, hitKey == layerKey else { return }
        model.dragTask?.cancel()
        model.selection = []
        if item.field == nil && item.kind != "Link" { model.annotationTap &+= 1 }
        if inlineEnabled, item.textStyle != nil, item.supportsEditing, revision.canEditPages {
            model.active = nil
            model.inlineEdit.bodyMode = false
            model.inlineEdit.begin(page: page, size: revision.sizes[page - 1], at: .zero, end: .zero,
                                   callout: false, item: item, typing: inline)
        } else if case .page(let target) = item.link {
            model.navigate(to: target, point: item.destinationPoint)
        } else {
            model.inlineText = inline && item.kind == "FreeText" && item.supportsEditing && revision.canEditPages
            model.draft = item.field?.value ?? item.contents ?? ""
            model.active = (page, item)
        }
    }

    private func movement(_ item: PDFReadingAnnotation, _ translation: CGSize) -> CGSize {
        let size = revision.sizes[page - 1]
        let box = item.bounds
        guard box.width <= size.width, box.height <= size.height else { return .zero }
        return CGSize(width: min(size.width - box.maxX, max(-box.minX, translation.width / factor)),
                      height: min(size.height - box.maxY, max(-box.minY, translation.height / factor)))
    }

    private func canMove(_ item: PDFReadingAnnotation) -> Bool {
        // Markup stays anchored to the text even with the Move tool active.
        item.supportsEditing && revision.canEditPages && PDFMarkupStyle(rawValue: item.kind) == nil
    }

    private func moveGesture(_ item: PDFReadingAnnotation) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(scope))
            .updating($moving) { value, state, _ in state = (item.id, value.translation) }
            .onChanged { _ in
                model.dragTask?.cancel()
                model.selection = []
                model.movingAnnotation = true
            }
            .onEnded { value in
                defer { model.movingAnnotation = false }
                guard model.current?.id == revision.id, hitKey == layerKey, !model.operation,
                      canMove(item) else { return }
                let delta = movement(item, value.translation)
                if delta != .zero {
                    if lift?.key.slot == item.id { dropped = delta }
                    model.edit([.init(page: page, action: .move(index: item.id, by: delta))])
                }
            }
    }

    @ViewBuilder private func hitTarget(_ item: PDFReadingAnnotation) -> some View {
        let geometry = ViewerAnnotationTarget(item, factor: factor)
        let box = geometry.box, outline = geometry.outline
        let selected = model.active?.0 == page && model.active?.1.id == item.id
        let editable = item.supportsEditing && revision.canEditPages
        #if os(iOS)
        let draggable = canMove(item) && (selected || tool == .move)
        #else
        let draggable = canMove(item) && (tool != .select || selected)
        #endif
        let double = TapGesture(count: 2).onEnded { activate(item, inline: true) }
        let single = TapGesture().onEnded { activate(item) }
        let target = Color.clear.contentShape(outline)
            .frame(width: max(1, box.width * factor), height: max(1, box.height * factor))
            .accessibilityElement()
            .accessibilityLabel(Text(item.field?.name ?? item.contents ?? item.kind))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activate(item) }
        Group {
            if editable && item.kind == "FreeText" {
                target.gesture(double.exclusively(before: single))
            } else {
                target.gesture(single)
            }
        }
        .contextMenu {
            if item.field == nil && item.kind != "Link" {
                ViewerAnnotationMenu(model: model, revision: revision, page: page, item: item,
                                     available: canChangeAnnotation, displayWidth: width)
            }
        }
        .highPriorityGesture(moveGesture(item), including: draggable ? .all : .subviews)
        .position(x: box.midX * factor, y: box.midY * factor)
        if selected && moving == nil && dropped == nil {
            outline.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: box.width * factor, height: box.height * factor)
                .position(x: box.midX * factor, y: box.midY * factor)
                .allowsHitTesting(false)
        }
    }

    private var annotationTargets: some View {
        ZStack {
            Color.clear.contentShape(Rectangle()).onTapGesture {
                model.dragTask?.cancel()
                model.selection = []
                model.active = nil
            }
            ForEach(annotations) { item in hitTarget(item) }
            if moving == nil, dropped == nil, let (number, item) = model.active, number == page, item.supportsEditing, revision.canEditPages,
               hitKey == layerKey, let pen = item.annotationStroke, (2...256).contains(item.shapePoints.count) {
                ViewerShapeHandles(item: item, pen: pen, size: revision.sizes[page - 1], scope: scope, scale: factor) { points in
                    guard model.current?.id == revision.id, model.active?.1.id == item.id,
                          model.active?.0 == page, !model.operation else { return }
                    var edit = PDFEdit(page: page, action: .comment(index: item.id, text: item.contents ?? ""))
                    edit.annotationStroke = pen
                    edit.shapePoints = points
                    model.edit([edit])
                }
            }
        }
        .onDisappear { if moving != nil { model.movingAnnotation = false } }
    }

    private var factor: CGFloat { width / revision.sizes[page - 1].width }
    private struct Key: Hashable {
        let id: UUID
        let width: CGFloat
        let scale: CGFloat
        var excluding: Int? = nil
        var preview: UUID? = nil
    }
    private var stylePreview: ViewerModel.StylePreview? {
        guard let preview = model.stylePreview, preview.page == page, preview.revision == revision.id else { return nil }
        return preview
    }

    private var layerKey: Key {
        let draft = model.inlineEdit.draft
        return Key(id: revision.overlays[page]?.current ?? revision.bodyID, width: width, scale: displayScale,
                   excluding: draft?.page == page ? draft?.original?.id : nil, preview: stylePreview?.id)
    }

    @ViewBuilder private var appearanceLayer: some View {
        if let lift, lift.key.layer == overlayKey, lift.key.slot == moving?.0 || dropped != nil {
            let delta = dropped ?? movement(lift.item, moving?.1 ?? .zero)
            surfaces(lift.stationary)
            surfaces(lift.floating, offset: delta)
        } else if let overlay {
            surfaces(overlay)
        }
        if let overlayError { Text(verbatim: overlayError).foregroundStyle(.red) }
    }

    private func surfaces(_ overlay: PDFMetalDocument.AnnotationLayer, offset: CGSize = .zero) -> some View {
        let scaleX = width / overlay.pixels.width
        let scaleY = revision.sizes[page - 1].height * factor / overlay.pixels.height
        return ForEach(overlay.patches) { patch in
            ViewerPageSurface(frame: patch.frame, transparent: true) { [id = patch.frame.id] in
                guard [self.overlay, lift?.stationary, lift?.floating].contains(where: { layer in
                    layer?.patches.contains(where: { $0.frame.id == id }) == true
                }) else { return }
                overlayError = String(localized: "Unable to display PDF annotations.")
            }
            .frame(width: patch.region.width * scaleX, height: patch.region.height * scaleY)
            .position(x: patch.region.midX * scaleX + offset.width * factor,
                      y: patch.region.midY * scaleY + offset.height * factor)
            .allowsHitTesting(false)
        }
    }

    // Prepare once per gesture. Pointer updates only translate the Metal surfaces.
    private func prepareLift() async {
        guard let key = liftKey, let item = annotations.first(where: { $0.id == key.slot }),
              let overlay, overlayKey == key.layer else { return }
        do {
            let size = revision.sizes[page - 1]
            let floating = try await revision.renderer.annotationLayer(
                page: page, width: width * displayScale, size: size, displayScale: displayScale,
                previous: nil, changedSlots: [], lifting: key.slot)
            guard !floating.patches.isEmpty else { return }
            try Task.checkCancellation()
            let stationary = try await revision.renderer.annotationLayer(
                page: page, width: width * displayScale, size: size, displayScale: displayScale,
                previous: overlay, changedSlots: [key.slot], excluding: key.slot)
            guard !Task.isCancelled, liftKey == key else { return }
            lift = Lift(key: key, item: item, stationary: stationary, floating: floating)
        } catch {
            if !Task.isCancelled { overlayError = String(describing: error) }
        }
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
                ViewerSelectionOverlay(quads: selected.highlightBands, factor: factor,
                    color: previewInk.map { Color(red: $0.r, green: $0.g, blue: $0.b) } ?? .blue)
            }
            if tool == .link {
                ForEach(annotations.filter { $0.kind == "Link" }) { item in
                    let r = item.bounds
                    Rectangle().stroke(.blue, lineWidth: 1)
                        .frame(width: r.width * factor, height: r.height * factor)
                        .position(x: r.midX * factor, y: r.midY * factor)
                }.allowsHitTesting(false)
            }
            if let placement {
                Color.clear.contentShape(Rectangle()).onTapGesture(coordinateSpace: .local) { location in
                    guard model.current?.id == revision.id, !model.operation, hitKey == layerKey else { return }
                    let point = CGPoint(x: location.x / factor, y: location.y / factor)
                    if let item = annotations.last(where: {
                        ($0.kind == "Stamp" || $0.isHandwrittenSignature) && $0.bounds.contains(point)
                    }) {
                        activate(item)
                    } else {
                        placement(page, point, revision.sizes[page - 1])
                    }
                }
            } else if tool == .scroll || tool == .move {
                annotationTargets
            } else if inlineEnabled && tool == .select {
                // Allow taps on existing markup while a drag still selects text.
                if model.active != nil {
                    Color.clear.contentShape(Rectangle()).onTapGesture { model.active = nil }
                }
                ForEach(annotations.filter { $0.kind == "Text" || $0.kind == "FreeText" || $0.kind == "Stamp" || $0.isHandwrittenSignature || PDFMarkupStyle(rawValue: $0.kind) != nil }) { item in
                    hitTarget(item)
                }
            } else if vertexTool {
                let points = vertices.map { CGPoint(x: $0.x * factor, y: $0.y * factor) }
                let outline = Path { p in
                    if (tool == .freeformCloud || shapeStyle.cloud) && vertices.count >= 3 {
                        p.addPath(cloudPreview(vertices))
                    } else { p.addLines(points) }
                    if let last = path.last, !points.isEmpty { p.addLine(to: last) }
                    if tool != .polyline && points.count >= 3 { p.closeSubpath() }
                }
                if tool.isClosedShape && points.count >= 3 {
                    shapeStyle.preview(outline, tint: tint, scale: factor).allowsHitTesting(false)
                } else {
                    outline.stroke(tint, lineWidth: factor * penWidth).allowsHitTesting(false)
                }
                Path { p in
                    for point in points {
                        p.addEllipse(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
                    }
                }.fill(tint).allowsHitTesting(false)
            } else if tool == .ink, path.count > 1 {
                ViewerInkOverlay(points: path, width: factor * penWidth,
                                 color: tint).opacity(shapeStyle.opacity)
            } else if tool != .eraser, let a = path.first, let b = path.last {
                let outline = Path { p in
                    let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
                    switch tool {
                    case .freeText, .callout, .link: p.addRect(box)
                    case .square, .ellipse, .cloud:
                        if tool == .cloud || shapeStyle.cloud {
                            let scaled = box.applying(CGAffineTransform(scaleX: 1 / factor, y: 1 / factor))
                            let pad = min(penWidth * 3 + 2, min(scaled.width, scaled.height) / 3)
                            if let cloud = try? PDFCloudBorder(box: scaled.insetBy(dx: pad, dy: pad),
                                ellipse: tool == .ellipse, width: penWidth, intensity: shapeStyle.intensity) {
                                p.addPath(cloud.preview(scale: factor))
                            }
                        } else if tool == .ellipse { p.addEllipse(in: box) }
                        else { p.addRect(box) }
                    case .line, .arrow, .doubleArrow:
                        p.addLines([a, b])
                        if tool == .doubleArrow {
                            let reverse = arrowWings(from: b, to: a, width: penWidth * factor)
                            if reverse.count == 2 { p.addLines([reverse[0], a, reverse[1]]) }
                        }
                        if tool != .line {
                            let wings = arrowWings(from: a, to: b, width: penWidth * factor)
                            if wings.count == 2 { p.addLines([wings[0], b, wings[1]]) }
                        }
                    default: p.addLines(path)
                    }
                }
                if tool.isClosedShape {
                    shapeStyle.preview(outline, tint: tint, scale: factor).allowsHitTesting(false)
                } else {
                    outline.stroke(tint, style: StrokeStyle(lineWidth: factor * penWidth, lineCap: .round, lineJoin: .round))
                        .allowsHitTesting(false)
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
        #if os(macOS)
        // Keep the lazy stack's row extent stable across backing pixel rounding.
        .frame(height: ceil(revision.sizes[page - 1].height * factor * displayScale) / displayScale, alignment: .top)
        #endif
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { v in
                if path.isEmpty { path.append(v.startLocation) }
                if tool != .ink && path.count > 1 { path.removeLast() }
                if path.count < 65536 { path.append(v.location) }
            }.onEnded { v in
                defer { path = [] }
                guard model.current?.id == revision.id, !model.operation else { return }
                let scale = factor
                func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / scale, y: p.y / scale) }
                switch tool {
                case .eraser:
                    eraseTarget = annotations.last {
                        $0.kind == "Ink" && $0.supportsEditing && $0.bounds.insetBy(dx: -eraseTolerance, dy: -eraseTolerance).contains(local(v.location))
                    }
                case .ink:
                    if path.count > 1 {
                        var edit = PDFEdit(page: page, action: .ink(paths: [path.map(local)], width: penWidth, color: penColor))
                        edit.taperedInk = shapeStyle.tapered
                        edit.annotationOpacity = shapeStyle.opacity
                        model.edit([edit])
                    }
                case .polyline, .polygon, .freeformCloud:
                    let point = local(v.location)
                    guard vertices.count < (tool == .freeformCloud ? 256 : 8192), !vertices.contains(point),
                          CGRect(origin: .zero, size: revision.sizes[page - 1]).contains(point) else { return }
                    vertices.append(point)
                case .line, .arrow, .doubleArrow:
                    let a = local(v.startLocation), b = local(v.location)
                    guard hypot(b.x - a.x, b.y - a.y) >= 2 else { return }
                    addShape(.line(from: a, to: b, arrow: tool != .line, width: penWidth, color: penColor))
                case .square, .ellipse, .freeText, .callout, .cloud, .link:
                    let a = local(v.startLocation)
                    let b = local(v.location)
                    let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
                    if tool == .link {
                        if box.width >= 4, box.height >= 4 {
                            model.linkBox = (page, box)
                        } else if let item = annotations.last(where: { $0.kind == "Link" && $0.bounds.contains(a) }) {
                            model.active = (page, item)
                        }
                    } else if tool == .cloud {
                        guard box.width > 2, box.height > 2 else { return }
                        addShape(.square(box, width: penWidth, color: penColor))
                    } else if tool == .freeText || tool == .callout {
                        if inlineEnabled {
                            // A click on an existing box edits it. A drag still creates a new box.
                            if tool == .freeText, box.width < 4, box.height < 4,
                               let item = annotations.last(where: { $0.kind == "FreeText" && $0.bounds.contains(a) }) {
                                activate(item)
                                return
                            }
                            model.inlineEdit.begin(page: page, size: revision.sizes[page - 1], at: a, end: b,
                                                   callout: tool == .callout)
                            return
                        }
                        guard box.width >= 16, box.height >= 20 else {
                            model.error = String(localized: "Drag to create a larger text box.")
                            return
                        }
                        model.draft = ""
                        model.textBox = (page, box)
                    } else if !box.isEmpty {
                        let action: PDFPageEdit = tool == .ellipse
                            ? .ellipse(box, width: penWidth, color: penColor) : .square(box, width: penWidth, color: penColor)
                        addShape(action)
                    }
                case .note:
                    guard hitKey == layerKey else { return }
                    let point = local(v.location)
                    if let note = annotations.last(where: { $0.kind == "Text" && $0.bounds.contains(point) }) {
                        activate(note)
                    } else {
                        model.draft = ""
                        model.note = (page, point)
                    }
                default: break
                }
            }, including: model.inlineEdit.draft != nil || tool == .scroll || tool == .move || tool == .select ? .subviews : .gesture
        )
        .overlay {
            if vertexTool, let last = vertices.last {
                shapeControls.position(x: min(max(75, last.x * factor), max(75, width - 75)),
                                       y: last.y * factor + (last.y * factor > 64 ? -42 : 42))
            }
        }
        .overlay {
            let edit = model.inlineEdit
            if let draft = edit.draft {
                ZStack {
                    Color.clear.contentShape(Rectangle()).onTapGesture { edit.save(model) }
                    if page == draft.page {
                        ViewerTextCanvas(model: model, edit: edit, size: revision.sizes[page - 1],
                                         scale: factor, scope: scope)
                    }
                }
            } else if edit.bodyMode, let paragraphLookup, let editor = revision.editor {
                if let line = hoveredLine {
                    Rectangle().stroke(.blue.opacity(0.7), lineWidth: 1)
                        .frame(width: line.width * factor, height: line.height * factor)
                        .position(x: line.midX * factor, y: line.midY * factor).allowsHitTesting(false)
                }
                Color.clear.contentShape(Rectangle())
                    .task(id: revision.bodyID) {
                        let lines = try? await revision.reader.lines(page)
                        guard !Task.isCancelled else { return }
                        let map = revision.geometries[page - 1].userToPage
                        bodyLines = lines?.map { $0.bounds.applying(map) } ?? []
                    }
                    .onContinuousHover { phase in
                        if case .active(let location) = phase {
                            let point = CGPoint(x: location.x / factor, y: location.y / factor)
                            hoveredLine = bodyLines.first { $0.contains(point) }
                        } else { hoveredLine = nil }
                    }
                    .onDisappear { hoveredLine = nil; bodyLines = [] }
                    .onTapGesture(coordinateSpace: .local) { location in
                        guard !model.operation, !edit.loading, model.current?.id == revision.id else { return }
                        let point = CGPoint(x: location.x / factor, y: location.y / factor)
                        edit.loading = true
                        let index = page - 1
                        Task {
                            defer { edit.loading = false }
                            do {
                                let paragraph = try await Task.detached(priority: .userInitiated) {
                                    try paragraphLookup(await editor.data, index, point)
                                }.value
                                guard edit.bodyMode, model.current?.id == revision.id, !model.operation else { return }
                                edit.begin(page: page, size: revision.sizes[index], at: point, end: point,
                                           callout: false, paragraph: paragraph)
                            } catch { model.error = String(describing: error) }
                        }
                    }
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
                let rendered = try await PDFMetalDocument.retryDisplay {
                    try await revision.renderer.displayFrame(
                        page: page, width: width * displayScale, size: revision.sizes[page - 1], displayScale: displayScale)
                }
                try Task.checkCancellation()
                frame = rendered
                if stylePreview == nil, layerKey.excluding == nil, overlayKey == layerKey, let overlay {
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
        .task(id: liftKey) { await prepareLift() }
        .onChange(of: moving?.0) { _, slot in
            if slot == nil && dropped == nil { lift = nil }
            if slot == nil { model.movingAnnotation = false }
        }
        .onChange(of: model.operation) { _, busy in
            if !busy && dropped != nil && overlayKey == layerKey {
                dropped = nil
                lift = nil
            }
        }
        .onChange(of: overlayKey) { _, _ in
            dropped = nil
            lift = nil
        }
        .task(id: layerKey) {
            let key = layerKey
            let update = revision.overlays[page]
            let preview = stylePreview
            let reusable = overlayKey == Key(id: update?.previous ?? revision.bodyID, width: width, scale: displayScale)
            let sameBase = overlayKey?.id == key.id && overlayKey?.excluding == nil && key.excluding == nil
            let prior = (preview == nil ? reusable : sameBase) ? overlay : nil
            overlayError = nil
            do {
                let next = try await PDFMetalDocument.retryDisplay {
                    try await (preview?.renderer ?? revision.renderer).annotationLayer(
                        page: page, width: width * displayScale, size: revision.sizes[page - 1], displayScale: displayScale,
                        previous: prior, changedSlots: preview.map { [$0.slot] } ?? update?.slots ?? [], excluding: key.excluding)
                }
                try Task.checkCancellation()
                overlay = next
                overlayKey = key
                if preview != nil { return }
                if key.excluding == nil, let frame, frame.pixels == next.pixels {
                    model.remember(.init(page: page, body: frame, annotations: next), revision: revision.id)
                }
            } catch {
                guard !Task.isCancelled, preview == nil else { return }
                overlay = nil
                overlayKey = nil
                overlayError = String(describing: error)
            }
            let items = try? await revision.reader.annotations(page, displayWidth: width)
            if !Task.isCancelled {
                hitItems = items ?? []
                hitKey = key
            }
        }
        .onDisappear {
            dropped = nil
            lift = nil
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

// Render just the selected appearance, with no page content or neighboring marks.
struct ViewerStampPreview: View {
    let revision: ViewerRevision
    let page: Int
    let item: PDFReadingAnnotation
    let preview: ViewerModel.StylePreview?
    @State private var layer: PDFMetalDocument.AnnotationLayer?
    @State private var failed = false

    var body: some View {
        GeometryReader { proxy in
            if failed {
                Image(systemName: "seal").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let layer {
                let size = revision.sizes[page - 1]
                let bounds = item.bounds.applying(CGAffineTransform(
                    scaleX: layer.pixels.width / size.width, y: layer.pixels.height / size.height))
                let sx = proxy.size.width / bounds.width
                let sy = proxy.size.height / bounds.height
                ForEach(layer.patches) { patch in
                    ViewerPageSurface(frame: patch.frame, transparent: true) { failed = true }
                        .frame(width: patch.region.width * sx, height: patch.region.height * sy)
                        .position(x: (patch.region.midX - bounds.minX) * sx,
                                  y: (patch.region.midY - bounds.minY) * sy)
                }
            }
        }
        .clipped()
        .aspectRatio(item.bounds.width / item.bounds.height, contentMode: .fit)
        .allowsHitTesting(false)
        .task(id: preview?.id) {
            let size = revision.sizes[page - 1]
            let scale = 460 / max(item.bounds.width, item.bounds.height)
            do {
                let result = try await (preview?.renderer ?? revision.renderer).annotationLayer(
                    page: page, width: size.width * scale, size: size, displayScale: 2,
                    previous: nil, changedSlots: [], lifting: item.id)
                try Task.checkCancellation()
                failed = result.patches.isEmpty
                layer = result
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}
