public struct TextHit: Sendable {
    public let caret: TextCaret
    public let sources: [TextRange]
    public let inside: Bool

    public init(caret: TextCaret, sources: [TextRange], inside: Bool) throws {
        try caret.validate()
        for source in sources { try caret.point.checkDomain(of: source) }
        self.caret = caret
        self.sources = sources
        self.inside = inside
    }
}

public struct TextSelectionGeometry: Sendable {
    public let range: TextRange
    public let contours: [[Point2D]]

    public init(range: TextRange, contours: [[Point2D]]) throws {
        guard !range.bounds.isEmpty, !contours.isEmpty,
              contours.allSatisfy({ $0.count >= 3 && $0.allSatisfy { $0.x.isFinite && $0.y.isFinite } })
        else { throw TextIndexError.invalidMapping }
        self.range = range
        self.contours = contours
    }
}

public protocol TextGeometry: Sendable {
    var mapping: TextMapping { get }
    func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit?
    func carets(at point: TextRange) throws -> [TextCaret]
    func selection(_ range: TextRange) throws -> [TextSelectionGeometry]
}
