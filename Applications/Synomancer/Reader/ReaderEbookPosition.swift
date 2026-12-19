import Foundation

struct ReaderEbookPosition: Equatable {
    enum Label: Equatable {
        case section(title: String?, index: Int, count: Int)
        case pages(ClosedRange<Int>, count: Int)
    }

    let fraction: Double
    let label: Label
    var chapterTitle: String? = nil
    var renderedPage: Int? = nil
    var authoredPage: String? = nil
    var chapterPage: Int? = nil
    var countsPages = false

    var previewTitle: String? {
        switch label {
        case .section(let title, let index, let count):
            return title ?? String(appLocalized: "Section \(index + 1) of \(count)")
        case .pages: return chapterTitle
        }
    }

    var previewDetail: String {
        if let renderedPage { return String(appLocalized: "Page \(renderedPage)") }
        if let authoredPage { return String(appLocalized: "Print page \(authoredPage)") }
        if let chapterPage { return String(appLocalized: "Chapter page \(chapterPage)") }
        if countsPages { return String(appLocalized: "Calculating pages…") }
        if case .pages = label { return description }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    var description: String {
        switch label {
        case .section(let title, let index, let count):
            let heading = title ?? String(appLocalized: "Section \(index + 1) of \(count)")
            return String(appLocalized: "\(heading) · \(fraction, format: .percent.precision(.fractionLength(0)))")
        case .pages(let pages, let count):
            if pages.lowerBound == pages.upperBound {
                return String(appLocalized: "Page \(pages.lowerBound + 1) of \(count)")
            }
            return String(appLocalized: "Pages \(pages.lowerBound + 1)–\(pages.upperBound + 1) of \(count)")
        }
    }

    struct ChapterPages: Sendable {
        struct Table: Sendable {
            let page: Int
            let source: Range<Int>
            let visibleText: [Range<Int>]
        }

        let length: Int
        let pageEnds: [Int]
        let pageLeaves: [Range<Int>]
        let secondLeafStarts: [Int?]
        let tables: [Table]
        let titles: [ChapterTitle]
        var count: Int { pageEnds.count }
        var leafCount: Int { pageLeaves.last?.upperBound ?? 0 }

        func leafIndex(at offset: Int) -> Int? {
            guard let page = pageIndex(at: offset), pageLeaves.indices.contains(page) else { return nil }
            let first = pageLeaves[page].lowerBound
            if let threshold = secondLeafStarts[page], offset >= threshold { return first + 1 }
            return first
        }

        func sourceOffset(forLeaf leaf: Int) -> Int? {
            guard let page = pageLeaves.firstIndex(where: { $0.contains(leaf) }) else { return nil }
            if leaf > pageLeaves[page].lowerBound, let offset = secondLeafStarts[page] { return offset }
            if let ranges = tables.first(where: { $0.page == page })?.visibleText,
               let first = ranges.first(where: { !$0.isEmpty }) { return first.lowerBound }
            return page > 0 ? pageEnds[page - 1] : 0
        }

        func pageIndex(at offset: Int) -> Int? {
            guard !pageEnds.isEmpty else { return nil }
            var tablePage: Int?
            for table in tables where table.source.contains(offset) {
                if table.visibleText.contains(where: { $0.contains(offset) }) { return table.page }
                if tablePage == nil { tablePage = table.page }
            }
            if let tablePage { return tablePage }
            var low = 0
            var high = pageEnds.count
            while low < high {
                let middle = (low + high) / 2
                if pageEnds[middle] > offset { high = middle }
                else { low = middle + 1 }
            }
            return min(low, pageEnds.count - 1)
        }
    }

    struct ChapterTitle: Sendable {
        let offset: Int
        let title: String
        var navigationID: Int? = nil
    }

    struct SourcePosition: Equatable {
        let section: Int
        let fractionInSection: Double

        func textOffset(length: Int) -> Int { Int(fractionInSection * Double(length)) }

        func textOffset(in text: String) -> Int {
            let source = text as NSString
            let offset = textOffset(length: source.length)
            return offset == source.length ? offset : source.rangeOfComposedCharacterSequence(at: offset).location
        }
    }

    static func sourcePosition(at fraction: Double, sectionCount: Int, linear: [Int]) -> SourcePosition? {
        guard fraction.isFinite, sectionCount > 0, let first = linear.first, let last = linear.last else { return nil }
        if fraction <= 0 { return .init(section: first, fractionInSection: 0) }
        if fraction >= 1 { return .init(section: last, fractionInSection: 1) }
        let scaled = fraction * Double(sectionCount)
        let section = min(sectionCount - 1, Int(scaled))
        if let next = linear.first(where: { $0 >= section }) {
            return .init(section: next, fractionInSection: next == section ? scaled - Double(section) : 0)
        }
        return .init(section: last, fractionInSection: 1)
    }

    static func fixedPage(at fraction: Double, count: Int) -> Int? {
        guard fraction.isFinite, count > 0 else { return nil }
        return Int((min(1, max(0, fraction)) * Double(count - 1)).rounded())
    }

    static func fixedPosition(_ pages: ClosedRange<Int>, count: Int) -> Self {
        let fraction = pages.upperBound + 1 == count && count > 1 ? 1
            : Double(pages.lowerBound) / Double(max(1, count - 1))
        return .init(fraction: fraction, label: .pages(pages, count: count))
    }

    static func remainingPages(after page: Int, count: Int, starts: [Int]) -> Int? {
        guard let first = starts.first, first <= page else { return nil }
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= page { lower = middle + 1 }
            else { upper = middle }
        }
        return max(0, (lower < starts.count ? starts[lower] - 1 : count) - page)
    }

    static func webSection(at fraction: Double, starts: [Double?]) -> Int? {
        guard fraction.isFinite, starts.count > 1 else { return nil }
        // A zero-length section has the same progress as the following section.
        var low = 0
        var high = starts.count - 1
        let fraction = min(1 - .ulpOfOne, max(0, fraction))
        while low < high {
            let middle = (low + high) / 2
            if let start = starts[middle], start <= fraction { low = middle + 1 }
            else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }
}

struct ReaderEbookHistory<Address> {
    enum Direction { case back, forward }

    private(set) var back: [Address] = []
    private(set) var forward: [Address] = []
    private var requests: [Direction] = []

    var nextRequest: Direction? { requests.first }

    var destination: Address? {
        switch nextRequest {
        case .back: back.last
        case .forward: forward.last
        case nil: nil
        }
    }

    func canMove(_ direction: Direction) -> Bool {
        var remainingBack = back.count
        var remainingForward = forward.count
        for request in requests {
            switch request {
            case .back where remainingBack > 0:
                remainingBack -= 1
                remainingForward += 1
            case .forward where remainingForward > 0:
                remainingBack += 1
                remainingForward -= 1
            default:
                break
            }
        }
        return direction == .back ? remainingBack > 0 : remainingForward > 0
    }

    mutating func enqueue(_ direction: Direction) {
        requests.append(direction)
    }

    mutating func finishRequest(from previous: Address?) {
        guard let direction = nextRequest else { return }
        requests.removeFirst()
        guard let previous else { return }
        switch direction {
        case .back:
            if back.popLast() != nil { forward.append(previous) }
        case .forward:
            if forward.popLast() != nil { back.append(previous) }
        }
    }

    mutating func cancelRequests() {
        requests.removeAll()
    }

    mutating func recordJump(from previous: Address) {
        back.append(previous)
        if back.count > 100 { back.removeFirst() }
        forward.removeAll()
    }
}
