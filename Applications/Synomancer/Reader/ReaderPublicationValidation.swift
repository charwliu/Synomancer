import Foundation
import WebKit

@MainActor
final class ReaderPublicationValidation: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private var browser: WKWebView?
    private var timeout: Task<Void, Never>?
    private var result: CheckedContinuation<ReaderPublicationMetadata, any Error>?
    private let format: ReaderFormat
    private let bytes: Int64

    static func read(file: URL, format: ReaderFormat, bytes: Int64) async throws -> ReaderPublicationMetadata {
        try Task.checkCancellation()
        if format == .epub { return try await ReaderEPUBImport.read(file: file) }
        if let metadata = try await ReaderKindleFile.validateForImport(file: file, format: format) { return metadata }
        guard let configuration = ReaderWebResources.configuration(file: file, size: bytes) else {
            throw ReaderFailure.storage(String(localized: "The bundled book renderer is unavailable."))
        }
        let validation = ReaderPublicationValidation(configuration: configuration, format: format, bytes: bytes)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                validation.start(result: continuation)
            }
        } onCancel: {
            Task { @MainActor in validation.finish(.failure(CancellationError())) }
        }
    }

    private init(configuration: WKWebViewConfiguration, format: ReaderFormat, bytes: Int64) {
        browser = WKWebView(frame: .zero, configuration: configuration)
        self.format = format
        self.bytes = bytes
        super.init()
    }

    private func start(result: CheckedContinuation<ReaderPublicationMetadata, any Error>) {
        self.result = result
        browser?.navigationDelegate = self
        browser?.configuration.userContentController.add(self, name: "reader")
        browser?.load(URLRequest(url: ReaderWebResources.page))
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) }
            catch { return }
            self?.finish(.failure(ReaderFailure.publicationValidationTimedOut))
        }
    }

    private func finish(_ outcome: Result<ReaderPublicationMetadata, any Error>) {
        guard let result else { return }
        self.result = nil
        timeout?.cancel()
        timeout = nil
        browser?.navigationDelegate = nil
        browser?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        browser?.stopLoading()
        browser = nil
        result.resume(with: outcome)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame == true && action.request.url == ReaderWebResources.page ? .allow : .cancel
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url == ReaderWebResources.page,
              message.body as? String == #"{"event":"ready"}"#, let browser else { return }
        controller.removeScriptMessageHandler(forName: "reader")
        browser.callAsyncJavaScript("return await window.reader.validatePublication(format, size)",
                                   arguments: ["format": format.rawValue, "size": bytes], in: nil, in: .page) { [weak self] result in
            self?.finish(result.flatMap { value in
                guard let fields = value as? [String: String] else { return .failure(ReaderFailure.invalidFormat) }
                switch fields["status"] {
                case "valid": return .success(.init(title: fields["title"], author: fields["author"],
                                                    language: fields["language"], encodedCover: fields["cover"]))
                case "protected": return .failure(ReaderFailure.protectedBook)
                case "oversized": return .failure(ReaderFailure.publicationResourceLimit)
                case "damagedKindle": return .failure(ReaderFailure.damagedKindleBook)
                case "kindleVersion": return .failure(ReaderFailure.unsupportedKindleVersion)
                case "kindleEncoding": return .failure(ReaderFailure.unsupportedKindleEncoding)
                case "kindleCompression": return .failure(ReaderFailure.unsupportedKindleCompression)
                default: return .failure(ReaderFailure.invalidFormat)
                }
            })
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(ReaderFailure.storage(String(localized: "The book renderer closed unexpectedly. Reopen the book to continue."))))
    }
}
