import Foundation

enum ReaderCollectionOrder {
    enum Placement: Sendable {
        case before(String), after(String), end

        init?(dragging sourceID: String, onto targetID: String, displayed: [String]) {
            guard sourceID != targetID, let source = displayed.firstIndex(of: sourceID),
                  let target = displayed.firstIndex(of: targetID) else { return nil }
            self = source < target ? .after(targetID) : .before(targetID)
        }

        func insertionIndex(in members: [ReaderCollectionEntry]) -> Int? {
            switch self {
            case .before(let id): members.firstIndex { $0.bookID == id }
            case .after(let id): members.firstIndex { $0.bookID == id }.map { $0 + 1 }
            case .end: members.endIndex
            }
        }
    }

    static func legacyKey(for entry: ReaderCollectionEntry) -> Data {
        let bits = entry.order == 0 ? UInt64(0) : entry.order.bitPattern
        let sign: UInt64 = 1 << 63
        // Convert IEEE 754 order to lexicographic order and use the book ID to break old ties.
        let sortable = (bits & sign == 0 ? bits ^ sign : ~bits).bigEndian
        var key = withUnsafeBytes(of: sortable) { Data($0) }
        key.append(contentsOf: entry.bookID.utf8)
        key.append(128)
        return key
    }

    static func key(between lower: Data?, and upper: Data?, bookID: String) -> Data {
        let lower = Array(lower ?? Data())
        let upper = upper.map(Array.init)
        var keepUpperBound = upper != nil
        var prefix = Data()
        var index = 0
        // The absent lower suffix behaves as zeros. Once the key is below the upper bound,
        // the remaining suffix can use the full byte range.
        while true {
            let low = index < lower.count ? Int(lower[index]) : 0
            let high = if keepUpperBound, let upper, index < upper.count { Int(upper[index]) } else { 256 }
            if high - low > 1 {
                prefix.append(UInt8((low + high) / 2))
                prefix.append(contentsOf: bookID.utf8)
                prefix.append(128)
                return prefix
            }
            prefix.append(UInt8(low))
            if high > low { keepUpperBound = false }
            index += 1
        }
    }

    static func legacyOrder(between lower: Double?, and upper: Double?) -> Double {
        switch (lower, upper) {
        case (let lower?, let upper?): lower / 2 + upper / 2
        case (let lower?, nil): lower + 1
        case (nil, let upper?): upper - 1
        case (nil, nil): 1
        }
    }
}

struct ReaderCollectionVersion {
    let epoch: UInt64
    let sequence: UInt64
    static let prefix = "c:"

    // An even epoch is a live record. An odd epoch is its removal. A later explicit
    // addition starts another live epoch, irrespective of the old ordering sequence.
    static func decode(_ version: String) -> Self? {
        let parts = version.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[0].count == 18, parts[0].hasPrefix(prefix), parts[1].count == 16,
              let epoch = UInt64(parts[0].dropFirst(prefix.count), radix: 16),
              let sequence = UInt64(parts[1], radix: 16), sequence > 0,
              UUID(uuidString: String(parts[2])) != nil else { return nil }
        return Self(epoch: epoch, sequence: sequence)
    }

    static func epoch(of change: ReaderPendingChange) -> UInt64 {
        decode(change.version)?.epoch ?? (change.payload == nil ? 1 : 0)
    }

    static func next(present: Bool, after versions: [ReaderPendingChange], serverVersion: String?) throws -> String {
        let clocks = versions.compactMap { decode($0.version) } + (serverVersion.flatMap(decode).map { [$0] } ?? [])
        var epoch = max(versions.map { Self.epoch(of: $0) }.max() ?? 0, clocks.map(\.epoch).max() ?? 0)
        if epoch.isMultiple(of: 2) != present {
            guard epoch < UInt64.max else { throw ReaderFailure.invalidCloudData }
            epoch += 1
        }
        let sequence = clocks.filter { $0.epoch == epoch }.map(\.sequence).max() ?? 0
        guard sequence < UInt64.max else { throw ReaderFailure.invalidCloudData }
        return prefix + String(format: "%016llx-%016llx-", epoch, sequence + 1) + UUID().uuidString
    }
}
