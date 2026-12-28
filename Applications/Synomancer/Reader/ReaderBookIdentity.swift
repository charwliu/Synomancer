import Foundation

struct ReaderBookGeneration: Codable, Equatable, Hashable, Sendable {
    let bookID: String
    let number: Int

    var key: String { "\(bookID):\(number)" }

    var isValid: Bool {
        Self.isFingerprint(bookID) && (0...Int(Int32.max)).contains(number)
    }

    var originalFilenameStem: String { number == 0 ? bookID : "\(bookID).\(number)" }

    static func isFingerprint(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
