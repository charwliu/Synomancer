/// Page identity stays independent of the viewport's active chapter and the prefetch window.
struct ReaderEPUBContinuousPageID: Hashable, Sendable {
    let section: Int
    let page: Int
}

struct ReaderEPUBContinuousSpine {
    let linear: [Int]

    func window(around section: Int) -> [Int] {
        let previous = linear.prefix { $0 < section }.suffix(2)
        let following = linear.drop { $0 <= section }.prefix(2)
        return Array(previous) + [section] + Array(following)
    }

    /// A late chapter must not appear ahead of an earlier chapter that is still loading.
    func contiguous(in window: [Int], around section: Int, available: Set<Int>) -> [Int] {
        let previous = window.prefix { $0 < section }.reversed().prefix(while: available.contains).reversed()
        let following = window.drop { $0 <= section }.prefix(while: available.contains)
        return Array(previous) + [section] + Array(following)
    }
}
