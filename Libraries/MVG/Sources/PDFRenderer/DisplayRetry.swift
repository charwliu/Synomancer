import MVG

extension PDFMetalDocument {
    // Cancelled zoom renders can still own resources until GPU completion.
    // Retry outside the document's snapshot lock and only for pool contention.
    @MainActor
    package static func retryDisplay<T: Sendable>(_ render: @MainActor () async throws -> T) async throws -> T {
        for delay in [30, 80, 160] {
            try Task.checkCancellation()
            do { return try await render() }
            catch MVGError.busy { try await Task.sleep(for: .milliseconds(delay)) }
        }
        try Task.checkCancellation()
        return try await render()
    }
}
