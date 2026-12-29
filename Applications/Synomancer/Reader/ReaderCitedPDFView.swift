import SwiftUI

/// A live selection is document-bound. The independent reader instead
/// presents verified, immutable page polygons from the cited edition.
@MainActor
protocol ReaderPDFCitationPresenter<Target> {
    associatedtype Target
    func present(_ target: Target)
}

/// Page numbers and polygons use the independent viewer's one-based, top-left geometry.
struct ReaderCitedPDF: Sendable {
    let data: Data
    let sizes: [CGSize]
    let page: Int
    let focus: CGRect?
    let highlights: [Int: [[CGPoint]]]
}

private struct CitedPDFNavigation: ReaderPDFCitationPresenter {
    let scroll: ScrollViewProxy

    func present(_ target: ReaderCitedPDF) {
        guard target.sizes.indices.contains(target.page - 1) else { return }
        let height = target.sizes[target.page - 1].height
        guard height.isFinite, height > 0 else { return }
        let y = min(1, max(0, (target.focus?.midY ?? 0) / height))
        scroll.scrollTo(target.page, anchor: UnitPoint(x: 0.5, y: y))
    }
}

struct ReaderCitedPDFView: View {
    let citation: ReaderCitedPDF
    let image: @Sendable (Int, CGFloat) async throws -> CGImage
    var onVisible: (CGRect) -> Void = { _ in }
    @State private var scope = UUID()
    @State private var confirmed = false
    @State private var failed = false
    @State private var loading = false

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 24)
            let viewport = CGRect(origin: .zero, size: proxy.size)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(1...citation.sizes.count, id: \.self) { number in
                            let size = citation.sizes[number - 1]
                            ReaderCitedPDFPage(number: number, size: size, width: width,
                                               highlights: citation.highlights[number] ?? [], image: image,
                                               scope: scope, target: number == citation.page)
                                .frame(width: width, height: width * size.height / size.width)
                                .id(number)
                        }
                    }.padding(12)
                }
                .coordinateSpace(name: scope)
                .opacity(confirmed ? 1 : 0)
                .allowsHitTesting(confirmed)
                .accessibilityHidden(!confirmed)
                .onPreferenceChange(CitedFrame.self) { status in
                    guard !confirmed, !failed else { return }
                    loading = status == .loading
                    if status == .failed { failed = true }
                    guard case .ready(let frame) = status, frame.width > 0 else { return }
                    let scale = frame.width / citation.sizes[citation.page - 1].width
                    let visible = viewport.intersection(frame).offsetBy(dx: -frame.minX, dy: -frame.minY)
                        .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
                    guard !visible.isEmpty, citation.focus.map(visible.intersects) ?? true else { return }
                    confirmed = true
                    onVisible(visible)
                }
                .task(id: proxy.size) { @MainActor in
                    guard !confirmed, !viewport.isEmpty else { return }
                    let navigation = CitedPDFNavigation(scroll: scroll)
                    // Bound failed layout retries, but let the GPU finish a complex page.
                    var attempts = 0
                    while attempts < 50 {
                        guard !confirmed, !failed, !Task.isCancelled else { return }
                        if !loading {
                            attempts += 1
                            navigation.present(citation)
                        }
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    }
                    if !confirmed { failed = true }
                }
                .overlay {
                    if failed {
                        ContentUnavailableView("Could Not Open Citation", systemImage: "book.closed",
                            description: Text("The original passage could not be verified in this version."))
                    } else if !confirmed {
                        ProgressView("Verifying Original Passage")
                    }
                }
            }
        }
    }
}

private struct CitedFrame: PreferenceKey {
    enum Status: Equatable {
        case absent, loading, ready(CGRect), failed
    }
    static let defaultValue = Status.absent
    static func reduce(value: inout Status, nextValue: () -> Status) {
        let next = nextValue()
        if next != .absent { value = next }
    }
}

private struct ReaderCitedPDFPage: View {
    let number: Int
    let size: CGSize
    let width: CGFloat
    let highlights: [[CGPoint]]
    let image: @Sendable (Int, CGFloat) async throws -> CGImage
    let scope: UUID
    let target: Bool
    @Environment(\.displayScale) private var scale
    @State private var bitmap: CGImage?
    @State private var error: String?

    var body: some View {
        ZStack {
            if let bitmap {
                Image(decorative: bitmap, scale: 1).resizable()
                Canvas { context, bounds in
                    context.scaleBy(x: bounds.width / size.width, y: bounds.height / size.height)
                    var path = Path()
                    for polygon in highlights {
                        path.addLines(polygon)
                        path.closeSubpath()
                    }
                    context.fill(path, with: .color(.yellow.opacity(0.42)))
                }
                if target {
                    GeometryReader { proxy in
                        Color.clear.preference(key: CitedFrame.self, value: .ready(proxy.frame(in: .named(scope))))
                    }
                }
            } else if let error {
                Text(verbatim: error).foregroundStyle(.red)
                    .preference(key: CitedFrame.self, value: target ? .failed : .absent)
            } else {
                ProgressView().preference(key: CitedFrame.self, value: target ? .loading : .absent)
            }
        }
        .clipped()
        .task(id: width * scale) {
            do {
                let result = try await image(number, width * scale)
                try Task.checkCancellation()
                bitmap = result
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}
