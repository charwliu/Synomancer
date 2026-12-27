import PDFPageProgram
import SwiftUI

enum ViewerTool: String, CaseIterable {
    case scroll = "hand.draw"
    case select = "selection.pin.in.out"
    case move = "arrow.up.and.down.and.arrow.left.and.right"
    case ink = "pencil"
    case square = "rectangle"
    case freeText = "textformat"
    case link = "link"
    case note = "note.text"
    var title: LocalizedStringKey {
        switch self {
        case .scroll: "Scroll"
        case .select: "Select text"
        case .move: "Move annotation"
        case .ink: "Draw"
        case .square: "Rectangle"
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
    @Environment(\.displayScale) var displayScale
    @State private var image: CGImage?
    @State private var error: String?
    @State private var text: PDFReadingPage?
    @State private var annotations = [PDFReadingAnnotation]()
    @State private var path = [CGPoint]()

    private func movement(_ start: CGPoint, _ end: CGPoint) -> (PDFReadingAnnotation, CGSize)? {
        let size = revision.sizes[page - 1]
        let hit = CGPoint(x: start.x / factor, y: start.y / factor)
        guard let item = annotations.last(where: {
            ["Ink", "Square", "Text", "FreeText", "Highlight", "Underline", "StrikeOut"].contains($0.kind)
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
    }
    var body: some View {
        ZStack {
            Color.white
            if let image {
                Image(decorative: image, scale: 1).resizable()
            } else if let error {
                Text(verbatim: error).foregroundStyle(.red)
            } else {
                ProgressView()
            }
            if let selected = model.selection.first(where: { $0.page == page }) {
                Path { shape in
                    for quad in selected.quads {
                        shape.addLines(quad.points.map { CGPoint(x: $0.x * factor, y: $0.y * factor) })
                        shape.closeSubpath()
                    }
                }.fill(Color.blue.opacity(0.28)).allowsHitTesting(false)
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
            } else if !path.isEmpty {
                Path { p in
                    if tool == .square || tool == .freeText || tool == .link, let a = path.first, let b = path.last {
                        p.addRect(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized)
                    } else {
                        p.addLines(path)
                    }
                }.stroke(.red, lineWidth: factor * 2).allowsHitTesting(false)
            }
            if tool == .scroll {
                ForEach(annotations) { item in
                    let r = item.bounds
                    Button {
                        if case .page(let target) = item.link {
                            model.jump = target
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
                case .ink:
                    if path.count > 1 {
                        model.edit([PDFEdit(page: page, action: .ink(paths: [path.map(local)], width: 2, color: .red))])
                    }
                case .square, .freeText, .link:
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
                        model.edit([PDFEdit(page: page, action: .square(box, width: 2, color: .red))])
                    }
                case .note:
                    model.draft = ""
                    model.note = (page, local(v.location))
                default: break
                }
            }, including: [.move, .ink, .square, .note, .freeText, .link].contains(tool) ? .gesture : .subviews
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Page \(page)"))
        .accessibilityValue(Text(text?.text ?? ""))
        .task(id: Key(id: revision.id, width: width * displayScale)) {
            error = nil
            if text?.size != revision.sizes[page - 1] { text = nil }
            do {
                let rendered = try await revision.image(page, width: width * displayScale)
                try Task.checkCancellation()
                image = rendered
            } catch is CancellationError { return } catch {
                self.error = String(describing: error)
                image = nil
            }
            let items = try? await revision.reader.annotations(page)
            let pageText = try? await revision.reader.text(page)
            if !Task.isCancelled {
                text = pageText
                annotations = items ?? []
            }
        }
        .onDisappear {
            image = nil
            text = nil
            annotations = []
            path = []
        }
    }
}
