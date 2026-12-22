import SwiftEBook

public enum EBookFallbackReason: Error, Sendable {
    case unsupported, missingResource, budget, gpu
}

public enum EBookRenderPath: Sendable {
    case system, mvg, fallback(EBookFallbackReason)
}

public typealias EBookDrawOperation<Output: Sendable> =
    @Sendable (any EBookPageSnapshot) async throws -> Output

public struct EBookRenderCoordinator<Output: Sendable>: Sendable {
    private let system: EBookDrawOperation<Output>
    private let mvg: EBookDrawOperation<Output>?

    public init(system: @escaping EBookDrawOperation<Output>,
                mvg: EBookDrawOperation<Output>? = nil) {
        self.system = system
        self.mvg = mvg
    }

    public func render(_ snapshot: any EBookPageSnapshot) async throws
        -> (output: Output, path: EBookRenderPath) {
        try Task.checkCancellation()
        var path = EBookRenderPath.system
        if let mvg {
            do {
                let result = try await mvg(snapshot)
                try Task.checkCancellation()
                return (result, .mvg)
            } catch let reason as EBookFallbackReason {
                try Task.checkCancellation()
                path = .fallback(reason)
            }
        }
        let result = try await system(snapshot)
        try Task.checkCancellation()
        return (result, path)
    }
}
