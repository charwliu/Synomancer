// Standalone Release host. Build PDFViewer with ENABLE_TESTABILITY=YES.
// Generate pdf-cid-window with Tests/create-pdf-cid-window-fixture.py.
// Run from .build on Mac or bundle that directory in the iPad test app.
// Use separate launches with argument "bitmap" or "direct".
import Foundation
import MetalKit
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer

@testable import PDFViewer

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
func footprint() -> UInt64 {
    var t = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: t) / 4)
    let r = withUnsafeMutablePointer(to: &t) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(r == KERN_SUCCESS)
    return UInt64(t.ledger_phys_footprint_peak)
}
func prepare() throws -> Data {
    #if os(macOS)
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
            "pdf-cid-window")
    #else
        let dir = Bundle.main.resourceURL!.appendingPathComponent("pdf-cid-window")
    #endif
    let font = try Data(contentsOf: dir.appendingPathComponent("subset.otf"))
    let codes = try Data(contentsOf: dir.appendingPathComponent("codes.txt"))
    precondition(codes.count == 8192)
    var bodies = [String]()
    for p in 0..<12 {
        var ops = "BT /F 28 Tf 4 Tc\n"
        for r in 0..<32 {
            let i = ((p * 7 + r) % 64) * 128
            ops += "1 0 0 1 0 \(998-32*r) Tm <\(String(decoding:codes[i..<i+128],as:UTF8.self))> Tj\n"
        }
        bodies.append(ops + "ET")
    }
    let kids = bodies.indices.map { "\(5 + 2 * $0) 0 R" }.joined(separator: " ")
    var objects = [
        Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
        Data(
            "<< /Type /Pages /Count 12 /Kids [\(kids)] /MediaBox [0 0 1024 1024] /Resources << /Font << /F 3 0 R >> >> >>"
                .utf8),
        Data(
            "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType0 /DW 1000 /FontDescriptor << /FontFile3 4 0 R >> >>] >>"
                .utf8),
        Data("<< /Subtype /OpenType /Length \(font.count) >>\nstream\n".utf8) + font + Data("\nendstream".utf8),
    ]
    for body in bodies {
        objects.append(Data("<< /Type /Page /Parent 2 0 R /Contents \(objects.count + 2) 0 R >>".utf8))
        objects.append(Data("<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream".utf8))
    }
    var data = Data("%PDF-1.7\n".utf8)
    var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for (i, object) in objects.enumerated() {
        xref += String(format: "%010d 00000 n \n", data.count)
        data += Data("\(i+1) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
    }
    data += Data(
        "\(xref)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(data.count)\n%%EOF\n".utf8)
    return data
}
@MainActor final class QAView: PDFView {
    override var supportsMetalPages: Bool { true }
    var draws = 0
    var cost = 0.0
    override func draw(_ page: PDFPage, to context: CGContext) {
        let t = CACurrentMediaTime()
        super.draw(page, to: context)
        cost += (CACurrentMediaTime() - t) * 1000
        draws += 1
    }
}
@MainActor func runView(_ view: QAView) async throws {
    let bitmap = CommandLine.arguments.contains("bitmap")
    let tracing = CommandLine.arguments.contains("trace")
    #if os(macOS)
        // AppKit's update notification is a host boundary, not proof of scanout.
        let updates = tracing ? NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: view.window, queue: .main
        ) { _ in print("WINDOW", CACurrentMediaTime()) } : nil
        defer { if let updates { NotificationCenter.default.removeObserver(updates) } }
    #endif
    view.pageDisplayBackend = bitmap ? .bitmap : .automatic
    view.displayMode = .singlePage
    PDFMetalDocument.installPageDrawing()
    let bytes = try prepare()
    let doc = PDFDocument(data: bytes)!
    func step(_ tag: String, _ change: () -> Void) async throws {
        let draws = view.draws
        view.cost = 0
        let before = view.metalSurface?.presented ?? 0
        let start = CACurrentMediaTime()
        change()
        let changed = CACurrentMediaTime()
        #if os(macOS)
            view.window?.displayIfNeeded()
        #else
            view.window?.layoutIfNeeded()
            view.documentView?.subviews.forEach { $0.layer.displayIfNeeded() }
        #endif
        let cpu = CACurrentMediaTime()
        if tracing { print("LAYOUT", tag, start, changed, cpu) }
        if bitmap {
            while view.draws == draws && CACurrentMediaTime() - start < 2 {
                try await Task.sleep(for: .milliseconds(1))
            }
        } else {
            while (view.metalSurface?.presented ?? 0) <= before && CACurrentMediaTime() - start < 3 {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let elapsed = (CACurrentMediaTime() - start) * 1000
        print(
            "STEP", tag, (cpu - start) * 1000, elapsed, footprint(), view.metalSurface?.active.sorted() ?? [],
            view.metalSurface?.submitted ?? 0, view.metalSurface?.presented ?? 0, view.draws - draws, view.cost,
            view.scaleFactor)
        if bitmap && view.draws == draws { exit(5) }
        if !bitmap && (view.metalSurface?.presented ?? 0) <= before { exit(4) }
    }
    try await step("first") { view.document = doc }
    // Join GPU and SHOW by serial. A zero presentedTime is a skipped drawable.
    // GPU end to nonzero presentedTime includes compositor and refresh waits.
    if tracing {
        view.metalSurface?.observe = { event in
            switch event {
            case let .gpu(id, request, ready, draw, commit, start, end, completed):
                print("GPU", id, request, ready, draw, commit, start, end, completed)
            case let .display(id, presented, callback, main):
                print("SHOW", id, presented, callback, main)
            }
        }
    }
    for i in [1, 2, 3, 2, 1] { try await step("page") { view.go(to: doc.page(at: i)!) } }
    try await step("double") {
        view.displayMode = .twoUpContinuous
        view.scaleFactor = 0.24
    }
    try await step("scroll") { view.go(to: doc.page(at: 8)!) }
    try await step("reverse") { view.go(to: doc.page(at: 2)!) }
    for z in [0.5, 1.25, 3.5, 0.4] { try await step("zoom") { view.scaleFactor = z } }
    try await step("burst") { for i in 1...15 { view.scaleFactor = 0.35 + CGFloat(i) * 0.02 } }
    if !bitmap {
        let prior = view.metalSurface!.submitted
        view.highlightedSelections = []
        view.clearSelection()
        guard view.metalSurface!.submitted == prior else { exit(8) }
        let p = view.visiblePages.first!
        let a = PDFAnnotation(bounds: CGRect(x: 50, y: 50, width: 40, height: 40), forType: .square)
        p.addAnnotation(a)
        view.annotationsChanged(on: p)
        guard !view.metalSurface!.active.contains(doc.index(for: p) + 1) else { exit(6) }
        p.removeAnnotation(a)
        view.annotationsChanged(on: p)
        let old = view.draws
        view.pageDisplayBackend = .bitmap
        let start = CACurrentMediaTime()
        while view.draws == old && CACurrentMediaTime() - start < 2 {
            try await Task.sleep(for: .milliseconds(1))
        }
        guard view.draws > old else { exit(9) }
        print("MVG_BITMAP", view.draws - old)
        guard view.metalSurface!.isHidden else { exit(7) }
    }
    print("PASS", footprint())
}
#if os(macOS)
    @main struct Host {
        @MainActor static func main() {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let w = NSPanel(
                    contentRect: CGRect(x: 90, y: 30, width: 640, height: 512),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                w.level = .floating
                let v = QAView(frame: w.contentView!.bounds)
                w.contentView = v
                w.orderFrontRegardless()
                do {
                    try await runView(v)
                    withExtendedLifetime(w) {}
                    exit(0)
                } catch {
                    print(error)
                    exit(1)
                }
            }
            app.run()
        }
    }
#else
    @main final class App: UIResponder, UIApplicationDelegate {
        func application(
            _ application: UIApplication, configurationForConnecting session: UISceneSession,
            options: UIScene.ConnectionOptions
        ) -> UISceneConfiguration {
            let cfg = UISceneConfiguration(name: "QA", sessionRole: session.role)
            cfg.delegateClass = Scene.self
            return cfg
        }
    }
    final class Scene: UIResponder, UIWindowSceneDelegate {
        var window: UIWindow?
        func scene(
            _ scene: UIScene, willConnectTo session: UISceneSession,
            options connectionOptions: UIScene.ConnectionOptions
        ) {
            UIApplication.shared.isIdleTimerDisabled = true
            let w = UIWindow(windowScene: scene as! UIWindowScene)
            window = w
            let c = UIViewController()
            c.view.backgroundColor = .white
            let v = QAView(frame: CGRect(x: 0, y: 0, width: 640, height: 512))
            c.view.addSubview(v)
            w.rootViewController = c
            w.makeKeyAndVisible()
            Task { @MainActor in
                do {
                    try await runView(v)
                    exit(0)
                } catch {
                    print(error)
                    exit(1)
                }
            }
        }
    }
#endif
