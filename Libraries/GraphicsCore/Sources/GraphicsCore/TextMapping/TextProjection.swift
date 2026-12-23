public struct ProjectionSegment: Sendable {
    public let source, target: TextRange

    public init(source: TextRange, target: TextRange) throws {
        guard !source.bounds.isEmpty || !target.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        self.source = source
        self.target = target
    }
}

public struct TextProjection: Sendable {
    public let segments: [ProjectionSegment]

    public init(_ segments: [ProjectionSegment]) throws {
        if let first = segments.first {
            for item in segments.dropFirst() {
                try first.source.checkDomain(of: item.source)
                try first.target.checkDomain(of: item.target)
            }
        }
        self.segments = segments
    }

    public func forward(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] {
        try project(input, affinity, from: \.source, to: \.target)
    }

    public func reverse(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] {
        try project(input, affinity, from: \.target, to: \.source)
    }

    private func project(_ input: TextRange, _ affinity: TextAffinity,
                         from: KeyPath<ProjectionSegment, TextRange>,
                         to: KeyPath<ProjectionSegment, TextRange>) throws -> [TextRange] {
        guard let domain = segments.first?[keyPath: from] else { return [] }
        let query = try domain.source.convert(input, to: domain.unit).bounds
        var results = [TextRange]()
        for segment in segments {
            let span = segment[keyPath: from].bounds
            let output = segment[keyPath: to]
            if !query.isEmpty {
                if !span.isEmpty && span.overlaps(query) { results.append(output) }
                continue
            }
            let point = query.lowerBound
            guard point >= span.lowerBound, point <= span.upperBound else { continue }
            if !span.isEmpty {
                if affinity == .upstream && point == span.lowerBound { continue }
                if affinity == .downstream && point == span.upperBound { continue }
            }
            let useStart = span.isEmpty ? affinity == .upstream :
                point == span.lowerBound || (point < span.upperBound && affinity == .upstream)
            let offset = useStart ? output.bounds.lowerBound : output.bounds.upperBound
            results.append(try output.source.range(offset..<offset, in: output.unit))
        }
        return results.logicalOrder()
    }
}
