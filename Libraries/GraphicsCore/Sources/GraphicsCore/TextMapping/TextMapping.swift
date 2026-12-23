public struct GlyphCluster: Sendable {
    public let source: TextRange
    public let runIndex: Int
    public let glyphRange: Range<Int>

    public init(source: TextRange, runIndex: Int, glyphRange: Range<Int>) {
        self.source = source
        self.runIndex = runIndex
        self.glyphRange = glyphRange
    }
}

public struct TextCaret: Sendable {
    public let point: TextRange
    public let affinity: TextAffinity
    public let position: Point2D

    public init(point: TextRange, affinity: TextAffinity, position: Point2D) {
        self.point = point
        self.affinity = affinity
        self.position = position
    }

    func validate() throws {
        guard position.x.isFinite, position.y.isFinite else { throw TextIndexError.invalidMapping }
        guard try point.source.caret(at: point, affinity: affinity) == point else {
            throw TextIndexError.splitGrapheme
        }
    }
}

extension Sequence where Element == TextRange {
    func logicalOrder() -> [TextRange] {
        Set(self).sorted {
            ($0.bounds.lowerBound, $0.bounds.upperBound) < ($1.bounds.lowerBound, $1.bounds.upperBound)
        }
    }
}

public struct TextMapping: Sendable {
    public let runs: [GlyphRun]
    public let coverage: TextRange
    public let clusters: [GlyphCluster]
    public let carets: [TextCaret]

    private static func check(_ range: TextRange, within coverage: TextRange) throws {
        try coverage.checkDomain(of: range)
        guard range.bounds.lowerBound >= coverage.bounds.lowerBound,
              range.bounds.upperBound <= coverage.bounds.upperBound else { throw TextIndexError.outOfBounds }
    }

    public init(runs: [GlyphRun], coverage: TextRange, clusters: [GlyphCluster], carets: [TextCaret]) throws {
        for cluster in clusters {
            try Self.check(cluster.source, within: coverage)
            guard !cluster.glyphRange.isEmpty else { throw TextIndexError.invalidMapping }
            guard runs.indices.contains(cluster.runIndex), cluster.glyphRange.lowerBound >= 0,
                  cluster.glyphRange.upperBound <= runs[cluster.runIndex].glyphs.count else {
                throw TextIndexError.outOfBounds
            }
        }
        for caret in carets {
            try Self.check(caret.point, within: coverage)
            try caret.validate()
        }
        self.runs = runs
        self.coverage = coverage
        self.clusters = clusters
        self.carets = carets
    }

    public func clusters(overlapping range: TextRange) throws -> [GlyphCluster] {
        let query = try coverage.source.convert(range, to: coverage.unit)
        try Self.check(query, within: coverage)
        guard !query.bounds.isEmpty else { return [] }
        return clusters.filter { !$0.source.bounds.isEmpty && $0.source.bounds.overlaps(query.bounds) }
            .sorted { ($0.runIndex, $0.glyphRange.lowerBound) < ($1.runIndex, $1.glyphRange.lowerBound) }
    }

    public func sources(runIndex: Int, glyphIndex: Int) throws -> [TextRange] {
        guard runs.indices.contains(runIndex), runs[runIndex].glyphs.indices.contains(glyphIndex) else {
            throw TextIndexError.outOfBounds
        }
        return clusters.lazy.filter { $0.runIndex == runIndex && $0.glyphRange.contains(glyphIndex) }
            .map(\.source).logicalOrder()
    }
}
