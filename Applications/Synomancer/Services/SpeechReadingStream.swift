import Foundation

struct SpeechReadingStream {
    struct Position: Comparable, Sendable {
        let section: Int
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.section, lhs.offset) < (rhs.section, rhs.offset) }
    }

    struct Segment: Equatable, Sendable {
        let text: String
        let language: String?
        let start: Position
        let end: Position
        var pageRegions: [CGRect] = []
    }

    enum State {
        case idle, loading(UUID), ready(Segment?), speaking(Segment), failed
    }

    let load: @MainActor (Position) async throws -> Segment?
    private(set) var position: Position
    private(set) var state = State.idle
    private(set) var hasCompletedSegment = false
    private var lookahead = State.idle

    var nextSegment: Segment? {
        if case .ready(let segment) = lookahead { return segment }
        return nil
    }

    init(start: Position, load: @escaping @MainActor (Position) async throws -> Segment?) {
        self.position = start
        self.load = load
    }

    mutating func request() -> UUID? {
        guard case .idle = state else { return nil }
        let id = UUID()
        state = .loading(id)
        return id
    }

    mutating func prefetch() -> (UUID, Position)? {
        guard case .speaking(let current) = state, case .idle = lookahead else { return nil }
        let id = UUID()
        lookahead = .loading(id)
        return (id, current.end)
    }

    @discardableResult
    mutating func receive(_ segment: Segment?, for id: UUID) -> Bool {
        if case .loading(let request) = state, request == id {
            state = .ready(segment)
            return true
        }
        if case .loading(let request) = lookahead, request == id {
            lookahead = .ready(segment)
            return true
        }
        return false
    }

    @discardableResult
    mutating func fail(_ id: UUID) -> Bool {
        if case .loading(let request) = state, request == id {
            state = .failed
            return true
        }
        if case .loading(let request) = lookahead, request == id {
            lookahead = .failed
            return true
        }
        return false
    }

    mutating func retry() -> Bool {
        guard case .failed = state else { return false }
        state = .idle
        return true
    }

    mutating func startSegment() -> Segment? {
        guard case .ready(let segment?) = state else { return nil }
        state = .speaking(segment)
        return segment
    }

    mutating func completeSegment() {
        guard case .speaking(let segment) = state else { return }
        position = segment.end
        hasCompletedSegment = true
        state = lookahead
        lookahead = .idle
    }
}
