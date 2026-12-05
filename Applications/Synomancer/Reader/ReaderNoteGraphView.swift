import SwiftUI

struct ReaderNoteGraphRequest: Identifiable {
    let id = UUID()
    let isPrivate: Bool
    var focus: UUID?
}

struct ReaderNoteGraphView: View {
    let library: ReaderLibrary
    let request: ReaderNoteGraphRequest
    let revision: UUID
    let openNote: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ReaderNoteGraph?
    @State private var failure: String?
    @State private var reload = UUID()
    @State private var depth = 2
    @State private var filters = ReaderNoteGraph.Filters()
    @State private var grouping = ReaderNoteGraph.Grouping.none
    @State private var selected: UUID?
    @State private var showsOptions = false
    @FocusState private var pathFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if let snapshot {
                    graph(snapshot)
                } else if let failure {
                    ContentUnavailableView {
                        Label("Could Not Load Note Graph", systemImage: "point.3.connected.trianglepath.dotted")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Retry") { reload = UUID() }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("CloseNoteGraph")
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if request.focus != nil {
                        Menu {
                            Picker("Relationship Depth", selection: $depth) {
                                ForEach(1...6, id: \.self) { Text($0, format: .number).tag($0) }
                            }
                        } label: {
                            Label("Depth \(depth)", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                        .accessibilityIdentifier("NoteGraphDepth")
                    }
                    Button("Graph Options", systemImage: "slider.horizontal.3") { showsOptions = true }
                        .accessibilityIdentifier("NoteGraphOptions")
                        .disabled(snapshot == nil)
                }
            }
            .sheet(isPresented: $showsOptions) {
                if let snapshot { options(snapshot) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 840, minHeight: 480, idealHeight: 620)
        #endif
        .task(id: [revision, reload]) { await load() }
    }

    private var title: LocalizedStringKey {
        if request.focus != nil { return "Local Note Graph" }
        return request.isPrivate ? "Private Note Graph" : "Note Graph"
    }

    private func graph(_ snapshot: ReaderNoteGraph) -> some View {
        let visible = snapshot.projected(depth: depth, filters: filters)
        let chosen = visible.nodes.first { $0.id == selected }
        let labels = sortedLabels(snapshot.nodes.compactMap { $0.group(by: grouping, activeTag: filters.tag) })
        let visibleGroups = Set(visible.nodes.compactMap { $0.group(by: grouping, activeTag: filters.tag)?.id })
        let colors = Dictionary(uniqueKeysWithValues: labels.enumerated().map { (index, label) in
            (label.id, Self.palette[index % Self.palette.count])
        })
        let nodeColors = Dictionary(uniqueKeysWithValues: visible.nodes.compactMap { node -> (UUID, Color)? in
            guard let group = node.group(by: grouping, activeTag: filters.tag), let color = colors[group.id] else { return nil }
            return (node.id, color)
        })
        return VStack(spacing: 0) {
            if visible.nodes.isEmpty {
                ContentUnavailableView(filters.isActive ? "No Matching Notes" : "No Notes", systemImage: "note.text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReaderNoteGraphSurface(graph: visible, colors: nodeColors, selected: $selected, openNote: openNote)
            }
            if !visibleGroups.isEmpty { legend(labels.filter { visibleGroups.contains($0.id) }, colors: colors) }
            Divider()
            HStack(spacing: 12) {
                if let chosen {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chosen.title).font(.callout.weight(.semibold))
                        Text(chosen.path ?? chosen.notebook.title).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Open Note", systemImage: "arrow.up.right") { openNote(chosen.id) }
                        .accessibilityIdentifier("OpenGraphNote")
                } else {
                    Text("\(visible.nodes.count) notes · \(visible.edges.count) links")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("NoteGraphCounts")
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
        }
        .onChange(of: visible.topology) { _, _ in
            if let selected, !visible.nodes.contains(where: { $0.id == selected }) { self.selected = nil }
        }
    }

    private static let palette: [Color] = [.blue, .teal, .orange, .pink, .indigo, .green, .purple, .cyan, .brown, .mint]

    private func legend(_ groups: [ReaderNoteGraph.Label], colors: [String: Color]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 14) {
                ForEach(groups) { group in
                    Label {
                        Text(group.title).lineLimit(1)
                    } icon: {
                        Circle().fill(colors[group.id] ?? .accentColor).frame(width: 8, height: 8)
                    }
                    .font(.caption)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .frame(height: 32)
    }

    private func options(_ snapshot: ReaderNoteGraph) -> some View {
        NavigationStack {
            Form {
                Section("Filter Notes") {
                    Picker("Tag", selection: $filters.tag) {
                        Text("All Tags").tag(nil as String?)
                        ForEach(sortedLabels(snapshot.nodes.flatMap(\.tags))) { Text($0.title).tag(Optional($0.id)) }
                    }
                    Picker("Notebook", selection: $filters.notebook) {
                        Text("All Notebooks").tag(nil as String?)
                        ForEach(sortedLabels(snapshot.nodes.map(\.notebook))) { Text($0.title).tag(Optional($0.id)) }
                    }
                    Picker("Folder", selection: $filters.folder) {
                        Text("All Folders").tag(nil as String?)
                        ForEach(sortedLabels(snapshot.nodes.map { $0.folderLabel() })) { Text($0.title).tag(Optional($0.id)) }
                    }
                    TextField("Markdown Path", text: $filters.path)
                        .accessibilityIdentifier("NoteGraphPathFilter")
                        .autocorrectionDisabled()
                        .focused($pathFocused)
                        .submitLabel(.done)
                        .onSubmit { pathFocused = false }
                    if filters.isActive { Button("Clear Filters") { filters = .init() } }
                }
                Picker("Group By", selection: $grouping) {
                    Text("None").tag(ReaderNoteGraph.Grouping.none)
                    Text("Tag").tag(ReaderNoteGraph.Grouping.tag)
                    Text("Notebook").tag(ReaderNoteGraph.Grouping.notebook)
                    Text("Folder").tag(ReaderNoteGraph.Grouping.folder)
                    Text("Markdown Path").tag(ReaderNoteGraph.Grouping.path)
                }
                .accessibilityIdentifier("NoteGraphGrouping")
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Graph Options")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsOptions = false }.accessibilityIdentifier("CloseNoteGraphOptions")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 370, minHeight: 300)
        #endif
    }

    private func sortedLabels(_ input: [ReaderNoteGraph.Label]) -> [ReaderNoteGraph.Label] {
        var seen: Set<String> = []
        return input.filter { seen.insert($0.id).inserted }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func load() async {
        failure = nil
        do {
            let graph = try await library.personalNoteGraph(isPrivate: request.isPrivate, focus: request.focus)
            guard !Task.isCancelled else { return }
            snapshot = graph
        } catch {
            guard !Task.isCancelled else { return }
            snapshot = nil
            failure = error.localizedDescription
        }
    }
}

private struct ReaderNoteGraphSurface: View {
    let graph: ReaderNoteGraph
    let colors: [UUID: Color]
    @Binding var selected: UUID?
    let openNote: (UUID) -> Void

    @State private var layout: ReaderNoteGraphLayout?
    @State private var pan: CGSize = .zero
    @State private var zoom: CGFloat = 1
    @GestureState private var dragging: CGSize = .zero
    @GestureState private var pinch: MagnifyGesture.Value?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            if let layout {
                let transform = frame(layout: layout, size: size)
                let connected = relatedNodes
                ZStack {
                    Rectangle().fill(.background).onTapGesture { selected = nil }
                    edges(transform)
                    ForEach(graph.nodes) { node in
                        if let point = transform.points[node.id], transform.visible.contains(point) {
                            nodeButton(node, at: point, frame: transform, isRelated: connected.contains(node.id))
                                .zIndex(node.id == selected ? 2 : node.id == graph.focus ? 1 : 0)
                        }
                    }
                }
                .clipped()
                .simultaneousGesture(DragGesture(minimumDistance: 5).updating($dragging) { value, current, _ in
                    current = value.translation
                }.onEnded { value in
                    pan.width += value.translation.width
                    pan.height += value.translation.height
                })
                .simultaneousGesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value }
                    .onEnded { zoomBy($0.magnification, anchor: $0.startAnchor, in: size) })
                .overlay(alignment: .bottomTrailing) { zoomControls(size: size) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: graph.topology) {
            let topology = graph.topology
            let work = Task.detached(priority: .userInitiated) { try ReaderNoteGraphLayout(topology) }
            let computed = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let computed else { return }
            layout = computed
            reset()
        }
    }

    private var relatedNodes: Set<UUID> {
        guard let selected else { return [] }
        return graph.edges.reduce(into: Set([selected])) { connected, edge in
            if edge.source == selected { connected.insert(edge.target) }
            if edge.target == selected { connected.insert(edge.source) }
        }
    }

    private struct Frame {
        let points: [UUID: CGPoint]
        let visible: CGRect
        let hitSize: CGFloat
    }

    private func frame(layout: ReaderNoteGraphLayout, size: CGSize) -> Frame {
        let fit = min(1.35, min(max(1, size.width - 100) / max(1, layout.bounds.width),
                                max(1, size.height - 88) / max(1, layout.bounds.height)))
        let scale = clampedZoom(zoom * (pinch?.magnification ?? 1))
        let offset = zoomedPan(factor: scale / zoom, anchor: pinch?.startAnchor ?? .center, in: size)
        let points = layout.locations.mapValues { point in
            CGPoint(x: size.width / 2 + (point.x - layout.bounds.midX) * fit * scale + offset.width + dragging.width,
                    y: size.height / 2 + (point.y - layout.bounds.midY) * fit * scale + offset.height + dragging.height)
        }
        return .init(points: points, visible: CGRect(origin: .zero, size: size).insetBy(dx: -12, dy: -12),
                     hitSize: min(44, max(18, fit * scale * 52)))
    }

    private func nodeButton(_ node: ReaderNoteGraph.Node, at point: CGPoint, frame: Frame, isRelated: Bool) -> some View {
        let active = node.id == selected || node.id == graph.focus
        let diameter: CGFloat = active ? 18 : 12
        let label = active || graph.nodes.count <= 24 || frame.hitSize >= 42 && graph.nodes.count <= 80
        return Button {
            selected = node.id
        } label: {
            Circle().fill(colors[node.id] ?? Color.accentColor)
                .overlay { Circle().strokeBorder(active ? Color.primary : .clear, lineWidth: 2) }
                .frame(width: diameter, height: diameter)
                .frame(width: frame.hitSize, height: frame.hitSize)
                .contentShape(Rectangle())
                .overlay(alignment: .top) {
                    if label {
                        Text(node.title)
                            .font(.caption.weight(active ? .semibold : .regular))
                            .lineLimit(1)
                            .frame(maxWidth: 185)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 3)
                            .background(.background.opacity(0.85), in: .rect(cornerRadius: 3))
                            .offset(y: (frame.hitSize - diameter) / 2 - 16)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .opacity(selected == nil || isRelated ? 1 : 0.32)
        .simultaneousGesture(TapGesture(count: 2).onEnded { openNote(node.id) })
        .accessibilityLabel(node.title)
        .accessibilityAddTraits(node.id == selected ? .isSelected : [])
        .accessibilityIdentifier("NoteGraphNode")
        .position(point)
    }

    private func edges(_ frame: Frame) -> some View {
        Canvas { context, _ in
            for edge in graph.edges {
                guard let start = frame.points[edge.source], let end = frame.points[edge.target] else { continue }
                let active = selected.map { edge.source == $0 || edge.target == $0 } ?? false
                let color: Color = active ? .accentColor : .secondary.opacity(selected == nil ? 0.52 : 0.17)
                if edge.source == edge.target {
                    let loop = CGRect(x: start.x - 10, y: start.y - 28, width: 20, height: 23)
                    context.stroke(Path(ellipseIn: loop), with: .color(color), lineWidth: active ? 2 : 1)
                } else {
                    let dx = end.x - start.x
                    let dy = end.y - start.y
                    let length = hypot(dx, dy)
                    guard length > 20 else { continue }
                    let ux = dx / length
                    let uy = dy / length
                    let separation: CGFloat = graph.edges.contains(.init(source: edge.target, target: edge.source)) ? 3 : 0
                    let from = CGPoint(x: start.x + 8 * ux - separation * uy, y: start.y + 8 * uy + separation * ux)
                    let to = CGPoint(x: end.x - 10 * ux - separation * uy, y: end.y - 10 * uy + separation * ux)
                    var arrow = Path()
                    arrow.move(to: from)
                    arrow.addLine(to: to)
                    arrow.move(to: CGPoint(x: to.x - 6 * ux - 3 * uy, y: to.y - 6 * uy + 3 * ux))
                    arrow.addLine(to: to)
                    arrow.addLine(to: CGPoint(x: to.x - 6 * ux + 3 * uy, y: to.y - 6 * uy - 3 * ux))
                    context.stroke(arrow, with: .color(color), lineWidth: active ? 2 : 1)
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func zoomControls(size: CGSize) -> some View {
        HStack(spacing: 14) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { zoomBy(0.8, in: size) }
                .accessibilityIdentifier("NoteGraphZoomOut")
                .disabled(zoom <= 0.35)
            Button("Fit Graph", systemImage: "arrow.up.left.and.arrow.down.right") { reset() }
                .accessibilityIdentifier("NoteGraphFit")
            Button("Zoom In", systemImage: "plus.magnifyingglass") { zoomBy(1.25, in: size) }
                .accessibilityIdentifier("NoteGraphZoomIn")
                .disabled(zoom >= 8)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(10)
        .background(.regularMaterial, in: .capsule)
        .padding(10)
    }

    private func reset() {
        zoom = 1
        pan = .zero
    }

    private func clampedZoom(_ value: CGFloat) -> CGFloat { min(8, max(0.35, value)) }

    private func zoomBy(_ factor: CGFloat, anchor: UnitPoint = .center, in size: CGSize) {
        let next = clampedZoom(zoom * factor)
        pan = zoomedPan(factor: next / zoom, anchor: anchor, in: size)
        zoom = next
    }

    private func zoomedPan(factor: CGFloat, anchor: UnitPoint, in size: CGSize) -> CGSize {
        let x = (anchor.x - 0.5) * size.width
        let y = (anchor.y - 0.5) * size.height
        return .init(width: x + (pan.width - x) * factor, height: y + (pan.height - y) * factor)
    }
}
