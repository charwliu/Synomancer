// Built only into an isolated QA copy of the iPad app.
import SwiftUI
import UIKit
import Darwin
struct FormulaReader: App {
    var body: some Scene { WindowGroup { FormulaRoot() } }
}

@MainActor private struct FormulaRoot: View {
    @State private var session: EBookSession?
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let session {
                    session.readingSurface(acceptsArrows: true, pageMode: true)
                } else { Color.white }
            }
            .task {
                do { try await run(size: geometry.size); exit(0) }
                catch { print("FORMULA failure \(error)"); exit(1) }
            }
        }
        .ignoresSafeArea()
    }

    func run(size: CGSize) async throws {
        UIApplication.shared.isIdleTimerDisabled = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ReaderLibrary(root: root.appendingPathComponent("Library"))
        guard let file = Bundle.main.url(forResource: "PBRT4", withExtension: "epub") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let book = try await library.importBook(from: file)
        let reader = EBookSession(library: library, readingLease: nil)
        var settings = ReaderWebAppearance(flow: .paginated, columns: .single)
        settings.epubDrawingBackend = .coreGraphics // Deliberately supply an obsolete preference.
        reader.setViewport(size)
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: settings,
                          location: { _, _, _ in }, restored: nil, external: { _ in })
        guard reader.ready, reader.requiresMetal else { throw CocoaError(.fileReadCorruptFile) }
        // The isolated test app intentionally has no CloudKit entitlements.
        UserDefaults.standard.set(false, forKey: "readerCloudSyncEnabled")
        let highlighting = CommandLine.arguments.contains("highlight")
        let target = highlighting ? "The GetCommandLineArguments() function" : "x2 + y2 + z2"
        try await reader.showPassage(target)
        session = reader
        try await Task.sleep(for: .seconds(1))
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { throw CocoaError(.fileNoSuchFile) }
        try await Task.sleep(for: .seconds(2))
        guard let layout = reader.layout, let page = FormulaProbe.page, page.layout === layout else { throw CocoaError(.fileReadCorruptFile) }
        let index = reader.pageIndex
        let source = layout.chapter.text.string as NSString
        let start = source.range(of: target).location
        let end = highlighting ? NSMaxRange(source.range(of: "preceding few pages.)", options: [],
                                                         range: NSRange(location: start, length: source.length - start))) : start + 100
        guard end > start, end <= source.length else { throw CocoaError(.fileReadCorruptFile) }
        func point(_ offset: Int) throws -> CGPoint {
            guard let rect = layout.selectionRects(for: offset..<(offset+1), onPage: index).first else { throw CocoaError(.fileReadCorruptFile) }
            return CGPoint(x: rect.minX + rect.width / 2, y: rect.minY + rect.height / 2)
        }
        let origin = try point(start)
        let name = highlighting ? "highlight" : "metal"
        let dir = URL.cachesDirectory.appending(path: "Formula")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let initialDraws = FormulaProbe.draws
        let initialPresents = FormulaProbe.presented
        func capture(_ phase: String) throws {
            guard FormulaProbe.covered, FormulaProbe.page?.hasMetalSurface == true,
                  FormulaProbe.draws == initialDraws, initialPresents > 0,
                  (phase == "saved" || phase == "underline" ? FormulaProbe.presented > initialPresents : FormulaProbe.presented == initialPresents) else { throw CocoaError(.fileReadCorruptFile) }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try image.pngData()?.write(to: dir.appending(path: name + "-" + phase + ".png"))
            print("FORMULA stage=\(phase) page=\(index) origin=\(origin) cursor=\(String(describing:reader.readingCursor?.offset)) selection=\(String(describing:reader.selection)) draws=\(FormulaProbe.draws) metal=\(FormulaProbe.page?.hasMetalSurface == true) covered=\(FormulaProbe.covered) presented=\(FormulaProbe.presented)")
        }
        try capture("initial")
        page.formulaTap(origin)
        try await Task.sleep(for: .milliseconds(800))
        guard reader.readingCursor != nil else { throw CocoaError(.fileReadCorruptFile) }
        try capture("tap")
        let probe = FormulaProbe()
        probe.points = (start..<end).compactMap { try? point($0) }
        guard probe.points.count > 20 else { throw CocoaError(.fileReadCorruptFile) }
        let link = CADisplayLink(target: probe, selector: #selector(FormulaProbe.tick))
        link.preferredFrameRateRange = .init(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        for _ in 0..<250 {
            if probe.i == probe.points.count { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard probe.i == probe.points.count else { throw CocoaError(.fileReadCorruptFile) }
        link.invalidate()
        FormulaProbe.page?.onPadSelectionEnd?(false, false)
        try await Task.sleep(for: .milliseconds(700))
        print("FORMULA steps=\(probe.i) callbacks=\(FormulaProbe.callbacks) frames=\(probe.gaps.sorted())")
        try capture("selected")
        guard reader.hasCompletedSelection else { throw CocoaError(.fileReadCorruptFile) }
        reader.dismissSelection()
        try await Task.sleep(for: .milliseconds(500))
        try capture("clear")
        if highlighting {
            let range = start..<end
            let bands = layout.highlightBands(for: range, onPage: index)
            print("FORMULA bands=\(bands)")
            guard bands.count >= 2, bands.allSatisfy({ $0.radius > 0 }) else { throw CocoaError(.fileReadCorruptFile) }
            reader.select(range, on: layout)
            reader.addTextMark(color: .green)
            reader.dismissSelection()
            try await Task.sleep(for: .seconds(1))
            guard reader.displayedHighlights(in: layout).contains(where: { $0.markID != nil && $0.range == range })
            else { throw CocoaError(.fileReadCorruptFile) }
            try capture("saved")
            guard let mark = reader.marks.first else { throw CocoaError(.fileReadCorruptFile) }
            let savedPresents = FormulaProbe.presented
            reader.updateTextMark(mark.id, note: nil, color: nil, style: .underline)
            try await Task.sleep(for: .seconds(1))
            guard reader.marks.first?.style == .underline, FormulaProbe.presented > savedPresents
            else { throw CocoaError(.fileReadCorruptFile) }
            try capture("underline")
        }
        print("FORMULA done")
    }
}

@MainActor final class FormulaProbe: NSObject {
    static var page: EBookPageView?
    static var covered = false
    static var draws = 0
    static var callbacks = 0
    static var presented = 0
    var i = 0
    var points: [CGPoint] = []
    var gaps: [Double] = []
    var last = 0.0
    @objc func tick() {
        guard i < points.count else { return }
        let now = CACurrentMediaTime()
        if last > 0 { gaps.append((now-last)*1000) }
        last = now
        Self.page?.onPadSelectionDrag?(points[0], points[i], false, false)
        i += 1
    }
}
