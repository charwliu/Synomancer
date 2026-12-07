/// Page identity stays independent of the viewport's active chapter and the prefetch window.
struct ReaderEPUBContinuousPageID: Hashable, Sendable {
    let section: Int
    let page: Int
}

struct ReaderEPUBContinuousSpine {
    let linear: [Int]

    func insertionIndex(for section: Int) -> Int {
        var lower = 0
        var upper = linear.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if linear[middle] < section { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    func window(around section: Int, visible: Set<Int> = []) -> [Int] {
        let sections = visible.union([section])
        let leading = sections.min() ?? section
        let trailing = sections.max() ?? section
        let previous = linear.prefix { $0 < leading }.suffix(2)
        let exposed = linear.drop { $0 < leading }.prefix { $0 <= trailing }
        let following = linear.drop { $0 <= trailing }.prefix(2)
        return sections.union(previous).union(exposed).union(following).sorted()
    }

    /// Only publish loaded neighbors that connect directly to the current chapter.
    func contiguous(in window: [Int], around section: Int, available: Set<Int>, retaining mounted: [Int] = []) -> [Int] {
        let previous = window.prefix { $0 < section }.reversed().prefix(while: available.contains)
        let following = window.drop { $0 <= section }.prefix(while: available.contains)
        return Set(mounted).union(previous).union([section]).union(following).sorted()
    }
}
