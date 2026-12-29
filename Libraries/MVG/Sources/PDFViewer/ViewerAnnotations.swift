@_spi(PDFRendering) import PDFCore
import SwiftUI

private struct ReaderPDFMarkupStyle: Hashable {
    let kind: PDFMarkupStyle
    let color: Color
}

@available(macOS 15, iOS 18, *)
struct ReaderPDFMarkupPreview: TextRenderer {
    private let style: ReaderPDFMarkupStyle?

    init(kind: PDFMarkupStyle, color: Color) { style = .init(kind: kind, color: color) }
    init() { style = nil }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                let styles = run[ReaderPDFParagraphMarkupStyles.self]?.values ?? (style.map { [$0] } ?? [])
                for style in styles where style.kind == .highlight {
                    context.fill(Path(run.typographicBounds.rect), with: .color(style.color))
                }
            }
            for run in line {
                context.draw(run)
                let styles = run[ReaderPDFParagraphMarkupStyles.self]?.values ?? (style.map { [$0] } ?? [])
                for style in styles where style.kind != .highlight {
                    stroke(style, in: run.typographicBounds.rect, context: &context)
                }
            }
        }
    }

    private func stroke(_ style: ReaderPDFMarkupStyle, in bounds: CGRect, context: inout GraphicsContext) {
        if style.kind == .redact {
            context.stroke(Path(bounds), with: .color(style.color), lineWidth: 1)
            return
        }
        let y = style.kind == .strikeOut ? bounds.midY : bounds.maxY - 1
        let path = Path { path in
            path.move(to: CGPoint(x: bounds.minX, y: y))
            if style.kind == .squiggly {
                for x in stride(from: bounds.minX + 1, to: bounds.maxX, by: 1) {
                    path.addLine(to: CGPoint(x: x, y: y + sin((x - bounds.minX) * .pi / 3)))
                }
            }
            path.addLine(to: CGPoint(x: bounds.maxX, y: y))
        }
        context.stroke(path, with: .color(style.color), lineWidth: 1.1)
    }
}

@available(macOS 15, iOS 18, *)
private struct ReaderPDFParagraphMarkupStyles: TextAttribute {
    let values: [ReaderPDFMarkupStyle]
}

private struct ReaderPDFGroupedMarkupIcon: View {
    var body: some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: 18, y: 7))
                path.addQuadCurve(to: CGPoint(x: 21, y: 10), control: CGPoint(x: 21, y: 7))
                path.addLine(to: CGPoint(x: 21, y: 18))
                path.addQuadCurve(to: CGPoint(x: 18, y: 21), control: CGPoint(x: 21, y: 21))
                path.addLine(to: CGPoint(x: 9, y: 21))
                path.addQuadCurve(to: CGPoint(x: 6, y: 18), control: CGPoint(x: 6, y: 21))
            }
            .stroke(.primary, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(.primary, lineWidth: 1.35)
                .frame(width: 16, height: 16)
                .overlay {
                    Text(verbatim: "A").font(.system(size: 12, weight: .medium))
                }
                .offset(x: -1, y: -1)
        }
        .frame(width: 23, height: 23)
    }
}

private struct ReaderPDFAnnotationStatusButton: View {
    let completed: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    var body: some View {
        let highlighted = hovered && enabled
        let color: Color = completed ? .green : highlighted ? .primary : .secondary
        let shape = RoundedRectangle(cornerRadius: 4)
        let actionLabel: LocalizedStringKey = completed ? "Mark as Incomplete" : "Mark as Completed"
        let stateLabel: LocalizedStringKey = completed ? "Completed" : "Incomplete"
        Button(action: action) {
            Text("COMPLETED")
                .font(.caption2.weight(.medium))
                .tracking(0.5)
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(highlighted ? color.opacity(0.12) : .clear, in: shape)
                .overlay { shape.strokeBorder(color.opacity(completed || highlighted ? 0.85 : 0.55)) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(actionLabel)
        .accessibilityLabel(Text(actionLabel))
        .accessibilityValue(Text(stateLabel))
        .accessibilityIdentifier("ReaderPDFAnnotationStatus")
    }
}

struct ViewerAnnotations: View {
    let model: ViewerModel
    let revision: ViewerRevision
    let groupMarkup: PDFViewer.MarkupParagraphs?
    private typealias Paragraph = [(text: String, slots: [Int])]
    let didNavigate: () -> Void
    let inlineEnabled: Bool
    let canSwitch: Bool
    let prepareSelection: () -> Void

    private struct Mark: Identifiable {
        let page: Int
        let item: PDFReadingAnnotation
        let excerpt: String
        let parent: String?
        var id: String { "\(page):\(item.id)" }
        var category: String {
            if item.isHandwrittenSignature { return "Signature" }
            if item.kind == "FreeText", item.textStyle?.points.isEmpty == false { return "Callout" }
            guard let stroke = item.annotationStroke else { return item.kind }
            if stroke.cloudIntensity != nil { return item.kind == "Square" ? "Cloud" : "Freeform Cloud" }
            let arrows: [PDFLineStyle] = [.closedArrow, .openArrow]
            if item.kind == "Line", arrows.contains(stroke.start), arrows.contains(stroke.end) {
                return "Double Arrow"
            }
            return item.kind
        }
        var displayAuthor: String? { item.author?.isEmpty == false ? item.author : nil }
        var completed: Bool { item.review?.state == .completed }
        var rgb: Int? {
            guard let color = item.stampColor ?? item.annotationColor else { return nil }
            func byte(_ value: Double) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
            return byte(color.r) << 16 | byte(color.g) << 8 | byte(color.b)
        }
    }

    private struct PageMarks: Identifiable {
        let id: Int
        let generation: UUID
        let entries: [Mark]
        var paragraphs: [Paragraph] = []
    }

    private struct Key: Equatable {
        let revision: UUID
        let width: CGFloat?
    }

    private struct Reveal: Equatable {
        let id: String
        let tap: Int
    }

    private var reveal: Reveal? {
        guard !isSelectingAnnotations, let id = model.selectedAnnotationID else { return nil }
        return Reveal(id: id, tap: model.annotationTap)
    }

    // A page selection can reveal one filtered-out item without clearing the
    // search. As soon as the user edits a filter, respect the new results.
    @State private var filteredSelection: Reveal?

    private struct Deletion {
        let request: Key
        let marks: [Mark]
        let isEntireDocument: Bool
    }

    @State private var pages = [PageMarks]()
    @State private var loaded: Key?
    @State private var unavailable = Set<Int>()
    @State private var annotationQuery = ""
    @State private var markFilter: String?
    @State private var annotationColorFilter: Int?
    @State private var annotationAuthorFilter: String?
    @State private var annotationStatusFilter: Bool?
    @State private var showsAnnotationFilters = false
    @State private var isSelectingAnnotations = false
    @State private var selectedAnnotationIDs = Set<String>()
    @State private var annotationDeletion: Deletion?
    @AppStorage("reader.pdf.showAnnotationMetadata") private var showsAnnotationMetadata = true
    @AppStorage("reader.pdf.showAnnotationStatus") private var showsAnnotationStatus = true
    private var key: Key { Key(revision: revision.id, width: model.layerWidth) }
    private var marks: [Mark] { pages.flatMap(\.entries) }

    private func load(_ request: Key) async {
        selectedAnnotationIDs.removeAll()
        annotationDeletion = nil
        isSelectingAnnotations = false
        var result = [PageMarks]()
        var failures = Set<Int>()
        do {
            for index in revision.sizes.indices {
                try Task.checkCancellation()
                let page = index + 1
                let generation = revision.overlays[page]?.current ?? revision.bodyID
                if loaded?.width == request.width, !unavailable.contains(page), pages.indices.contains(index),
                   pages[index].generation == generation {
                    result.append(pages[index])
                    continue
                }
                let items: [PDFReadingAnnotation]
                do {
                    items = try await revision.reader.annotations(page, displayWidth: request.width)
                        .filter { $0.link == nil && $0.field == nil && !["Widget", "Link", "Popup"].contains($0.kind) }
                } catch {
                    try Task.checkCancellation()
                    failures.insert(page)
                    result.append(PageMarks(id: page, generation: generation, entries: []))
                    continue
                }
                let slots = Set(items.filter { PDFMarkupStyle(rawValue: $0.kind) != nil }.map(\.id))
                var excerpts = [Int: String]()
                var paragraphs = [Paragraph]()
                if !slots.isEmpty, let coverage = try? await revision.reader.markupCoverage(
                    page, displayWidth: request.width, slots: slots) {
                    excerpts = coverage.excerpts
                    if let groupMarkup, !coverage.ranges.isEmpty,
                       let text = try? await revision.reader.text(page, displayWidth: request.width) {
                        let geometry = revision.geometries[index]
                        paragraphs = await withTaskGroup(of: [Paragraph].self) { group in
                            group.addTask { (try? groupMarkup(text, geometry, coverage.ranges)) ?? [] }
                            return await group.next() ?? []
                        }
                    }
                }
                let parents = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.contents ?? $0.kind) })
                let entries = items.map { item in
                    Mark(page: page, item: item, excerpt: excerpts[item.id] ?? "", parent: item.replyTo.flatMap { parents[$0] })
                }
                result.append(PageMarks(id: page, generation: generation, entries: entries, paragraphs: paragraphs))
            }
            guard !Task.isCancelled, request == key else { return }
            pages = result
            unavailable = failures
            loaded = request
        } catch {
            if !Task.isCancelled { model.error = String(describing: error) }
        }
    }

    private func matches(_ mark: Mark) -> Bool {
        if let markFilter, markFilter != mark.category { return false }
        if let annotationColorFilter, annotationColorFilter != mark.rgb { return false }
        if let annotationAuthorFilter, annotationAuthorFilter != mark.displayAuthor { return false }
        if let annotationStatusFilter, annotationStatusFilter != mark.completed { return false }
        let term = annotationSearchTerm
        return term.isEmpty || [mark.excerpt, mark.item.contents ?? "", mark.displayAuthor ?? "", mark.category]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }

    private func kindName(_ kind: String) -> LocalizedStringKey {
        switch kind {
        case "Text": "Note"
        case "FreeText": "Text Tool"
        case "Callout": "Callout Tool"
        case "Ink": "Pen"
        case "Square": "Rectangle"
        case "Circle": "Ellipse"
        case "StrikeOut": "Strikeout"
        case "PolyLine": "Polyline"
        default: LocalizedStringKey(kind)
        }
    }

    private var annotationTypeOptions: some View {
        Picker("Type", selection: $markFilter) {
            Text("All Types").tag(nil as String?)
            ForEach(Set(marks.map(\.category)).sorted(), id: \.self) { kind in
                Text(kindName(kind)).tag(Optional(kind))
            }
        }
    }

    var body: some View {
        let request = key
        VStack(spacing: 0) {
            annotationFilters.padding(10)
            Divider()
            if loaded == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !unavailable.isEmpty {
                    Label("Could not read annotations on \(unavailable.count) pages.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary).padding(8)
                }
                annotationList
            }
        }
        .task(id: request) { await load(request) }
        .confirmationDialog("Remove Annotations?", isPresented: Binding(
            get: { annotationDeletion != nil }, set: { if !$0 { annotationDeletion = nil } }
        ), presenting: annotationDeletion) { deletion in
            Button("Remove \(deletion.marks.count) Annotations", role: .destructive) {
                guard deletion.request == key, canManageAnnotations, !deletion.marks.isEmpty else { return }
                model.edit(deletion.marks.map { PDFEdit(page: $0.page, action: .remove(index: $0.item.id)) })
            }
            Button("Cancel", role: .cancel) {}
        } message: { deletion in
            if deletion.isEntireDocument { Text("Remove all editable annotations in this document?") }
            else { Text("Remove the selected annotations?") }
        }
    }

    private struct Row: Identifiable {
        let id: String
        let pageIndex: Int
        let members: [Mark]
        let paragraph: Paragraph?
        let headingCount: Int?
    }

    private func visibleRows(in snapshot: [PageMarks], revealing exception: String?) -> [Row] {
        var result = [Row]()
        let grouped = annotationSearchTerm.isEmpty
        for (pageIndex, page) in snapshot.enumerated() {
            let marks = page.entries.filter { $0.id == exception || matches($0) }
            guard !marks.isEmpty else { continue }
            var count: Int? = marks.count
            var represented = Set<Int>()
            if grouped && !page.paragraphs.isEmpty {
                let bySlot = Dictionary(uniqueKeysWithValues: marks.map { ($0.item.id, $0) })
                for (index, paragraph) in page.paragraphs.enumerated() {
                    var seen = Set<Int>()
                    let members = paragraph.flatMap(\.slots).compactMap { slot in
                        seen.insert(slot).inserted ? bySlot[slot] : nil
                    }
                    guard !members.isEmpty else { continue }
                    represented.formUnion(seen)
                    result.append(Row(id: "paragraph:\(page.id):\(index)", pageIndex: pageIndex,
                                      members: members, paragraph: paragraph, headingCount: count))
                    count = nil
                }
            }
            for mark in marks where !represented.contains(mark.item.id) {
                result.append(Row(id: mark.id, pageIndex: pageIndex, members: [mark], paragraph: nil, headingCount: count))
                count = nil
            }
        }
        return result
    }

    @ViewBuilder private func card(_ entry: Row, page: PageMarks) -> some View {
        let mark = entry.members.first { $0.id == model.selectedAnnotationID } ?? entry.members[0]
        VStack(alignment: .leading, spacing: 5) {
            if let count = entry.headingCount {
                HStack {
                    Text(verbatim: revision.numbering.title(mark.page))
                    Spacer()
                    Text("\(count) items")
                }.font(.caption.bold()).foregroundStyle(.secondary)
            }
            if let paragraph = entry.paragraph {
                paragraphCard(paragraph, members: entry.members, target: mark)
            } else { row(mark) }
            if inlineEnabled && !isSelectingAnnotations &&
                (entry.paragraph == nil || model.selectedAnnotationID == mark.id) &&
                (mark.item.supportsEditing || !mark.item.reviewHistory.isEmpty) {
                AnnotationDiscussion(item: mark.item, writable: mark.item.supportsEditing && revision.canEditPages) { action in
                    guard canManageAnnotations else { return }
                    model.edit([PDFEdit(page: mark.page, action: action)], autosave: true)
                }
                .id("\(page.generation):\(mark.id)")
                .disabled(!canManageAnnotations && revision.canEditPages)
                .padding(.horizontal, 8)
            }
        }
    }

    private var annotationList: some View {
        let target = reveal
        let exception = target == filteredSelection ? nil : target?.id
        let snapshot = pages
        let visible = visibleRows(in: snapshot, revealing: exception)
        let scrollRow = target.flatMap { request in
            visible.first { row in row.members.contains { $0.id == request.id } }?.id
        }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if visible.isEmpty {
                        Text("No annotations").font(.callout).foregroundStyle(.secondary).padding()
                    }
                    ForEach(visible) { entry in
                        card(entry, page: snapshot[entry.pageIndex]).id(entry.id)
                    }
                }.padding(10)
            }
            .task(id: scrollRow == nil ? nil : target) {
                guard let target, let scrollRow else { return }
                await Task.yield()
                guard !Task.isCancelled, reveal == target else { return }
                proxy.scrollTo(scrollRow)
            }
            .onChange(of: annotationQuery) { filteredSelection = target }
            .onChange(of: markFilter) { filteredSelection = target }
            .onChange(of: annotationColorFilter) { filteredSelection = target }
            .onChange(of: annotationAuthorFilter) { filteredSelection = target }
            .onChange(of: annotationStatusFilter) { filteredSelection = target }
        }
    }

    private func open(_ mark: Mark) {
        guard loaded == key, model.current?.id == revision.id, !model.operation else { return }
        if isSelectingAnnotations {
            guard mark.item.supportsEditing else { return }
            if !selectedAnnotationIDs.insert(mark.id).inserted { selectedAnnotationIDs.remove(mark.id) }
            return
        }
        guard canSwitch else { return }
        prepareSelection()
        model.dragTask?.cancel()
        model.selection = []
        let box = mark.item.bounds
        let point = CGPoint(x: box.midX, y: box.midY)
            .applying(revision.geometries[mark.page - 1].userToPage.inverted())
        model.navigate(to: mark.page, point: point)
        if inlineEnabled, mark.item.textStyle != nil, mark.item.supportsEditing, revision.canEditPages {
            model.active = nil
            model.inlineEdit.bodyMode = false
            model.inlineEdit.begin(page: mark.page, size: revision.sizes[mark.page - 1], at: .zero, end: .zero,
                                   callout: false, item: mark.item, typing: false)
        } else {
            model.draft = mark.item.contents ?? ""
            model.active = (mark.page, mark.item)
        }
        didNavigate()
    }

    @available(macOS 15, iOS 18, *)
    private func styledParagraph(_ spans: Paragraph, members: [Mark]) -> Text {
        var styles = [Int: ReaderPDFMarkupStyle]()
        for mark in members {
            guard let kind = PDFMarkupStyle(rawValue: mark.item.kind) else { continue }
            let ink = mark.rgb.map(annotationFilterColor) ?? .accentColor
            styles[mark.item.id] = .init(kind: kind, color: ink.opacity(kind == .highlight ? 0.38 : 1))
        }
        return spans.reduce(Text("")) { text, span in
            let applied = span.slots.compactMap { styles[$0] }
            let part = Text(verbatim: span.text)
            let styled = applied.isEmpty ? part : part.customAttribute(ReaderPDFParagraphMarkupStyles(values: applied))
            return Text("\(text)\(styled)")
        }
    }

    private func paragraphCard(_ spans: Paragraph, members: [Mark], target: Mark) -> some View {
        let ids = Set(members.filter(\.item.supportsEditing).map(\.id))
        let all = !ids.isEmpty && ids.isSubset(of: selectedAnnotationIDs)
        let selected = isSelectingAnnotations ? all : target.id == model.selectedAnnotationID
        let completed = members.allSatisfy(\.completed)
        let navigate = {
            if !isSelectingAnnotations { open(target) }
            else if all { selectedAnnotationIDs.subtract(ids) }
            else { selectedAnnotationIDs.formUnion(ids) }
        }
        return annotationCard {
            HStack {
                if isSelectingAnnotations {
                    Image(systemName: all ? "checkmark.circle.fill" :
                            ids.isDisjoint(with: selectedAnnotationIDs) ? "circle" : "minus.circle.fill")
                }
                if members.count > 1 { ReaderPDFGroupedMarkupIcon() }
                else if let kind = PDFMarkupStyle(rawValue: target.item.kind) {
                    let ink = target.rgb.map(annotationFilterColor) ?? .accentColor
                    if #available(macOS 15, iOS 18, *) {
                        Text(verbatim: "A").font(.title3.bold())
                            .textRenderer(ReaderPDFMarkupPreview(kind: kind, color: ink.opacity(kind == .highlight ? 0.38 : 1)))
                    } else { Text(kindName(target.category)) }
                }
                Spacer()
                if showsAnnotationStatus && !isSelectingAnnotations {
                    ReaderPDFAnnotationStatusButton(completed: completed) {
                        guard canManageAnnotations, ids.count == members.count else { return }
                        model.edit(members.filter { $0.completed == completed }.map {
                            PDFEdit(page: $0.page, action: .review(index: $0.item.id,
                                state: completed ? .reset : .completed, author: nil))
                        }, autosave: true)
                    }.disabled(!canManageAnnotations || ids.count != members.count)
                }
            }
            if #available(macOS 15, iOS 18, *) {
                styledParagraph(spans, members: members).textRenderer(ReaderPDFMarkupPreview())
            } else {
                Text(verbatim: spans.map(\.text).joined())
            }
            ForEach(members) { mark in
                if let note = mark.item.contents, !note.isEmpty, note != mark.excerpt {
                    Text(verbatim: note).font(.caption).lineLimit(3)
                }
            }
            if showsAnnotationMetadata {
                HStack {
                    annotationListAuthor(Set(members.compactMap(\.displayAuthor)).sorted()).lineLimit(1)
                    Spacer(minLength: 0)
                    annotationListDate(members.compactMap(\.item.modificationDate).max())
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .background {
            if selected { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.15)) }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onTapGesture(perform: navigate)
        .accessibilityAction { navigate() }
        .contextMenu {
            if !isSelectingAnnotations {
                ForEach(members) { mark in
                    Menu {
                        annotationMenu(mark)
                    } label: {
                        Text("\(Text(kindName(mark.category))) · \(mark.excerpt.prefix(48))")
                    }
                }
            }
        }
    }

    private func row(_ mark: Mark) -> some View {
        let item = mark.item
        let color = mark.rgb.map(annotationFilterColor) ?? Color.accentColor
        let selected = isSelectingAnnotations ? selectedAnnotationIDs.contains(mark.id) : model.selectedAnnotationID == mark.id
        return annotationCard {
            HStack {
                if isSelectingAnnotations {
                    Image(systemName: selectedAnnotationIDs.contains(mark.id) ? "checkmark.circle.fill" : "circle")
                }
                Circle().fill(color).frame(width: 10, height: 10)
                Text(kindName(mark.category)).font(.subheadline.bold())
                Spacer(minLength: 0)
                if showsAnnotationStatus && !isSelectingAnnotations {
                    ReaderPDFAnnotationStatusButton(completed: mark.completed) {
                        guard canManageAnnotations, item.supportsEditing else { return }
                        model.edit([PDFEdit(page: mark.page, action: .review(index: item.id,
                            state: mark.completed ? .reset : .completed, author: nil))])
                    }.disabled(!canManageAnnotations || !item.supportsEditing)
                }
            }
            if let parent = mark.parent {
                Label(parent, systemImage: "arrowshape.turn.up.left").font(.caption).lineLimit(1)
            }
            if !mark.excerpt.isEmpty {
                let text = Text(verbatim: mark.excerpt)
                if #available(macOS 15, iOS 18, *), let style = PDFMarkupStyle(rawValue: item.kind) {
                    text.textRenderer(ReaderPDFMarkupPreview(kind: style, color: color.opacity(style == .highlight ? 0.38 : 1)))
                } else { text }
            }
            if let contents = item.contents, !contents.isEmpty, contents != mark.excerpt {
                Text(verbatim: contents)
            }
            if showsAnnotationMetadata {
                HStack {
                    annotationListAuthor(mark.displayAuthor.map { [$0] } ?? []).lineLimit(1)
                    Spacer(minLength: 0)
                    annotationListDate(item.modificationDate)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .background {
            if !isSelectingAnnotations && selected {
                RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.15))
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onTapGesture { open(mark) }
        .accessibilityAction { open(mark) }
        .contextMenu {
            if !isSelectingAnnotations {
                annotationMenu(mark)
            }
        }
    }

    @ViewBuilder private func annotationMenu(_ mark: Mark) -> some View {
        Button("Go to Annotation") { open(mark) }.disabled(!canSwitch)
        if mark.item.field == nil && mark.item.kind != "Link" {
            ViewerAnnotationMenu(model: model, revision: revision, page: mark.page, item: mark.item,
                                 available: canManageAnnotations, displayWidth: model.layerWidth, delete: {
                annotationDeletion = Deletion(request: key, marks: [mark], isEntireDocument: false)
            })
        } else if mark.item.supportsEditing && canManageAnnotations {
            Button("Remove Annotation", role: .destructive) {
                annotationDeletion = Deletion(request: key, marks: [mark], isEntireDocument: false)
            }
        }
    }

    private var annotationFiltersAreActive: Bool {
        hasAnnotationFilters || !annotationSearchTerm.isEmpty
    }

    private var hasAnnotationFilters: Bool {
        #if os(macOS)
        if annotationAuthorFilter != nil || annotationStatusFilter != nil { return true }
        #endif
        return markFilter != nil || annotationColorFilter != nil
    }

    private var annotationSearchTerm: String { annotationQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var annotationFilterColors: [Int] { Set(marks.compactMap(\.rgb)).sorted() }
    private var canManageAnnotations: Bool { canSwitch && revision.canEditPages && !model.operation && loaded == key && model.current?.id == revision.id }

    private func clearAnnotationFilters() {
        markFilter = nil
        annotationColorFilter = nil
        annotationQuery = ""
        #if os(macOS)
        annotationAuthorFilter = nil
        annotationStatusFilter = nil
        #endif
    }

    private func annotationFilterColor(_ rgb: Int) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255,
              green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private var annotationFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Start searching…", text: $annotationQuery)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search Annotations")
                        .accessibilityIdentifier("ReaderPDFAnnotationSearch")
                    if !annotationQuery.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { annotationQuery = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .background(.quaternary, in: .rect(cornerRadius: 5))
                Button {
                    showsAnnotationFilters.toggle()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(hasAnnotationFilters ? Color(nsColor: .systemBlue) : Color.primary)
                        .frame(width: 28, height: 28)
                        .background(.quaternary, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Filter Annotations")
                .accessibilityAddTraits(hasAnnotationFilters ? .isSelected : [])
                .help("Filter Annotations")
                .accessibilityIdentifier("ReaderPDFAnnotationFilters")
                .popover(isPresented: $showsAnnotationFilters, arrowEdge: .bottom) {
                    annotationFilterPopover
                }
                Menu("Manage Annotations", systemImage: "ellipsis.circle") {
                    annotationManagementActions
                    Divider()
                    Toggle("Show Date and Author", isOn: $showsAnnotationMetadata)
                    Toggle("Show Status", isOn: $showsAnnotationStatus)
                }.labelStyle(.iconOnly).menuIndicator(.hidden)
            }
            if isSelectingAnnotations { annotationSelectionControls }
            #else
            TextField("Search Annotations", text: $annotationQuery)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("ReaderPDFAnnotationSearch")
            HStack(spacing: 8) {
                Menu("Filter Annotations", systemImage: "line.3.horizontal.decrease") {
                    annotationTypeOptions
                    Picker("Annotation Color", selection: $annotationColorFilter) {
                        Text("All Colors").tag(nil as Int?)
                        ForEach(annotationFilterColors, id: \.self) { rgb in
                            Label {
                                Text(verbatim: String(format: "#%06X", rgb))
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(annotationFilterColor(rgb))
                            }
                            .tag(Optional(rgb))
                        }
                    }
                    Button("Clear Filters", action: clearAnnotationFilters).disabled(!annotationFiltersAreActive)
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .accessibilityIdentifier("ReaderPDFAnnotationFilters")
                if isSelectingAnnotations {
                    annotationSelectionControls
                } else {
                    Spacer(minLength: 0)
                    Menu("Manage Annotations", systemImage: "ellipsis.circle") { annotationManagementActions }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .disabled(!canManageAnnotations || marks.isEmpty)
                        .accessibilityIdentifier("ReaderPDFManageAnnotations")
                }
            }
            #endif
        }
    }

    private var annotationSelectionControls: some View {
        HStack(spacing: 8) {
            Text("\(selectedAnnotationIDs.count) selected").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Remove Selected Annotations", systemImage: "trash") {
                annotationDeletion = .init(request: key, marks: marks.filter { selectedAnnotationIDs.contains($0.id) },
                                           isEntireDocument: false)
            }
            .labelStyle(.iconOnly)
            .disabled(!canManageAnnotations || selectedAnnotationIDs.isEmpty)
            Button("Done") {
                isSelectingAnnotations = false
                selectedAnnotationIDs.removeAll()
            }
        }
    }

    @ViewBuilder
    private var annotationManagementActions: some View {
        Button("Select Annotations", systemImage: "checkmark.circle") { isSelectingAnnotations = true }
            .disabled(!canManageAnnotations || marks.isEmpty)
        Button("Remove All Editable Annotations", systemImage: "trash", role: .destructive) {
            annotationDeletion = .init(request: key, marks: marks.filter { $0.item.supportsEditing }, isEntireDocument: true)
        }
        .disabled(!canManageAnnotations || !unavailable.isEmpty || !marks.contains { $0.item.supportsEditing })
    }

    #if os(macOS)
    private var annotationFilterPopover: some View {
        let authors = Set(marks.compactMap(\.displayAuthor)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Author").font(.caption).foregroundStyle(.secondary)
            Picker("Author", selection: $annotationAuthorFilter) {
                Text("All Authors").tag(nil as String?)
                ForEach(authors, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
            }
            .labelsHidden()
            if !annotationFilterColors.isEmpty {
                Divider()
                Text("Color").font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 27), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(annotationFilterColors, id: \.self) { rgb in
                        let selected = annotationColorFilter == rgb
                        Button {
                            annotationColorFilter = selected ? nil : rgb
                        } label: {
                            Circle().fill(annotationFilterColor(rgb)).frame(width: 17, height: 17)
                                .padding(4)
                                .background { Circle().strokeBorder(selected ? Color.accentColor : .clear) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(format: "#%06X", rgb))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            Divider()
            Text("Status").font(.caption).foregroundStyle(.secondary)
            Picker("Status", selection: $annotationStatusFilter) {
                Text("All Statuses").tag(nil as Bool?)
                Text("Completed").tag(Optional(true))
                Text("None").tag(Optional(false))
            }
            .labelsHidden()
            Divider()
            annotationTypeOptions
            Divider()
            Button("Clear All", action: clearAnnotationFilters)
                .disabled(!annotationFiltersAreActive)
        }
        .padding(12)
        .frame(width: 210)
    }
    #endif

    private func annotationCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 8))
            .contentShape(.rect)
    }

    private func annotationListAuthor(_ authors: [String]) -> Text {
        if !authors.isEmpty { return Text("by \(authors.formatted(.list(type: .and)))") }
        return Text("Unknown Author")
    }

    private func annotationListDate(_ date: Date?) -> Text {
        if let date { return Text(date, format: .dateTime.month(.abbreviated).day().hour().minute()) }
        return Text("Unknown Date")
    }
}

// Discussion drafts belong to the card, not the selected tool's live style draft.
private struct AnnotationDiscussion: View {
    let item: PDFReadingAnnotation
    let writable: Bool
    let apply: (PDFPageEdit) -> Void
    private enum Mode { case comment, reply, review }
    @State private var mode = Mode.comment
    @State private var expanded = false
    @State private var comment = ""
    @State private var reply = ""
    @State private var status: PDFReviewState?
    @State private var author = ""

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    if let review = item.review {
                        Label(review.state.label, systemImage: "clock.arrow.circlepath")
                        ForEach(item.reviewHistory.indices.reversed(), id: \.self) { index in
                            let record = item.reviewHistory[index]
                            VStack(alignment: .leading) {
                                Text(record.state.label)
                                if let author = record.author { Text(author) }
                                if let date = record.date { Text(date, format: .dateTime.year().month().day().hour().minute()) }
                            }.font(.caption)
                        }
                    }
                    if writable {
                        Picker("Review", selection: $mode) {
                            if item.textStyle == nil { Text("Comment").tag(Mode.comment) }
                            Text("Reply").tag(Mode.reply)
                            Text("Review").tag(Mode.review)
                        }.pickerStyle(.segmented)
                        switch mode {
                        case .comment:
                            TextField("Comment", text: $comment, axis: .vertical).lineLimit(2...8)
                            Button("Save") { apply(.comment(index: item.id, text: comment)) }
                                .disabled(comment == (item.contents ?? "") || comment.utf8.count > 32768)
                        case .reply:
                            TextField("Reply", text: $reply, axis: .vertical).lineLimit(1...8)
                            Button("Add reply") { apply(.reply(index: item.id, text: reply, author: "")) }
                                .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reply.utf8.count > 32768)
                        case .review:
                            Picker("Review status", selection: $status) {
                                Text("No change").tag(nil as PDFReviewState?)
                                ForEach(PDFReviewState.allCases, id: \.self) { state in
                                    Text(state.label).tag(Optional(state))
                                }
                            }.pickerStyle(.menu)
                            if let status {
                                TextField("Reviewer (optional)", text: $author)
                                Button("Add Review") {
                                    let name = author.trimmingCharacters(in: .whitespacesAndNewlines)
                                    apply(.review(index: item.id, state: status, author: name.isEmpty ? nil : name))
                                }.disabled(author.utf8.count > 512)
                            }
                        }
                    }
                }.textFieldStyle(.roundedBorder)
            }
        } label: {
            Label("Review", systemImage: "text.bubble").font(.caption)
        }.onAppear {
            if !expanded {
                comment = item.contents ?? ""
                if item.textStyle != nil { mode = .reply }
            }
        }
    }
}
