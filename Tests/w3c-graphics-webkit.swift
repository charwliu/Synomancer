// Render the same local image/canvas probe used by headless Chromium.
import AppKit
import WebKit

let app = NSApplication.shared
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360), configuration: config)
Task { @MainActor in
    do {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let script = try String(contentsOf: root.appendingPathComponent("probe.js"), encoding: .utf8)
        let inputs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: root.appendingPathComponent("inputs.json")))
        for (name, xml) in inputs.sorted(by: { $0.key < $1.key }) {
            let result = try await view.callAsyncJavaScript("return (\(script))(xml)", arguments: ["xml": xml],
                                                           in: nil, contentWorld: .page)
            guard let text = result as? String, let data = Data(base64Encoded: text) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try data.write(to: root.appendingPathComponent(name + ".webkit.png"))
        }
        print(try await view.evaluateJavaScript("navigator.userAgent") ?? "")
        exit(0)
    } catch {
        print(error)
        exit(1)
    }
}
app.run()
