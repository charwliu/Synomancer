import Foundation
import Synchronization

/// The mutex models the provider's version comparison and write as one transaction.
final class BookVersionFixture: BookVersionProvider {
    private let state = Mutex((version: UInt8(1), package: BookPublication?.none))
    var saved: BookPublication? { state.withLock { $0.package } }
    func editElsewhere() { state.withLock { $0.version += 1 } }

    func preview(_ target: URL, kind: BookPublication.Kind) -> BookPublication.Version? {
        state.withLock { .init(token: Data([$0.version]), summary: target.lastPathComponent) }
    }

    func replace(_ target: URL, ifCurrent version: BookPublication.Version, package: BookPublication) -> Bool {
        state.withLock { current in
            guard version.token == Data([current.version]) else { return false }
            current.package = package
            current.version += 1
            return true
        }
    }
}
