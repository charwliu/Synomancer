import Foundation

/// Only known PDF resource names can reach Bundle.module. Never use an
/// arbitrary name from a document as a filesystem path.
enum PredefinedCMap {
    static let families = [
        "UniGB-UCS2": "GB1", "GB-EUC": "GB1", "GBK-EUC": "GB1",
        "UniCNS-UCS2": "CNS1", "B5pc": "CNS1", "ETen-B5": "CNS1",
        "UniJIS-UCS2": "Japan1", "90ms-RKSJ": "Japan1",
        "UniKS-UCS2": "Korea1", "KSC-EUC": "Korea1"
    ]

    // NSCache synchronizes lookups and eviction. Values contain only
    // immutable Swift tables, never pointers into document dictionaries.
    private final class Cache: @unchecked Sendable {
        let entries = NSCache<NSString, Entry>()
        init() { entries.totalCostLimit = 12 << 20 }
    }
    private final class Entry {
        let encoding: CIDEncoding?
        let unicode: [Int: String]?
        init(encoding: CIDEncoding? = nil, unicode: [Int: String]? = nil) {
            self.encoding = encoding
            self.unicode = unicode
        }
    }
    private static let cache = Cache()

    private static func bytes(_ key: String) throws -> Data {
        let url = try require(Bundle.module.url(forResource: key, withExtension: "deflate", subdirectory: "CMaps"),
                              "missing bundled Adobe CMap")
        return try (Data(contentsOf: url) as NSData).decompressed(using: .zlib) as Data
    }

    static func encoding(_ key: String) throws -> CIDEncoding {
        guard key.hasSuffix("-H") || key.hasSuffix("-V"),
              let collection = families[String(key.dropLast(2))] else {
            throw PDFUnsupported("unavailable encoding CMap")
        }
        if let hit = cache.entries.object(forKey: key as NSString)?.encoding { return hit }
        var map = try CIDEncoding(bytes(key))
        map.markPredefined()
        map.collection = collection
        map.ucs2 = key.contains("-UCS2-")
        cache.entries.setObject(Entry(encoding: map), forKey: key as NSString, cost: map.cids.count * 48)
        return map
    }

    static func unicode(_ collection: String) throws -> [Int: String] {
        guard families.values.contains(collection) else { throw PDFUnsupported("unknown CID collection") }
        let key = "Adobe-\(collection)-UCS2"
        if let hit = cache.entries.object(forKey: key as NSString)?.unicode { return hit }
        let values = try UnicodeMap(bytes(key), width: 2).values
        cache.entries.setObject(Entry(unicode: values), forKey: key as NSString, cost: values.count * 64)
        return values
    }
}
