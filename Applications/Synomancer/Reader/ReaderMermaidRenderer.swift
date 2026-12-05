import ImageIO
import WebKit

/// Renders note diagrams in a private WebKit context and returns native attachment images.
@MainActor
final class ReaderMermaidRenderer: NSObject, WKNavigationDelegate {
    private let page: URL
    private let view: WKWebView
    private var loading: CheckedContinuation<Void, any Error>?
    private var ready = false

    init?(resources: URL? = Bundle.main.url(forResource: "ReaderMermaid", withExtension: "bundle")) {
        guard let resources else { return nil }
        page = resources.appending(path: "index.html")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        super.init()
        view.navigationDelegate = self
    }

    func image(for source: Data, dark: Bool) async -> CGImage? {
        guard source.count <= 50_000, !Task.isCancelled else { return nil }
        do {
            if !ready {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    loading = continuation
                    view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
                }
            }
            try Task.checkCancellation()
            let result = try await view.callAsyncJavaScript(
                "return await renderNoteMermaid(source, dark);",
                arguments: ["source": String(decoding: source, as: UTF8.self), "dark": dark],
                contentWorld: .page
            )
            guard let base64 = result as? String, let png = Data(base64Encoded: base64),
                  let image = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(image, 0, nil)
        } catch {
            return nil
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigation.request.url == page ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        finishLoading(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finishLoading(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finishLoading(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        finishLoading(.failure(URLError(.cannotLoadFromNetwork)))
    }

    private func finishLoading(_ result: Result<Void, any Error>) {
        let continuation = loading
        loading = nil
        continuation?.resume(with: result)
    }
}
