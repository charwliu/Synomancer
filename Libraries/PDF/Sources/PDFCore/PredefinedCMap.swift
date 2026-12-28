import Foundation

/// Only known PDF resource names can reach Bundle.module. Never use an
/// arbitrary name from a document as a filesystem path.
enum PredefinedCMap {
    static let encodings: [String: String] = {
        guard let url = Bundle.module.url(forResource: "Encodings", withExtension: "json", subdirectory: "CMaps"),
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return index
    }()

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
        guard let collection = encodings[key] else {
            throw PDFUnsupported("unavailable encoding CMap")
        }
        if let hit = cache.entries.object(forKey: key as NSString)?.encoding { return hit }
        var map = try CIDEncoding(bytes(key))
        map.markPredefined()
        map.collection = collection
        switch key.split(separator: "-").dropLast().last {
        case "UCS2": map.sourceEncoding = .ucs2
        case "HW" where key.hasPrefix("UniJIS-UCS2-"): map.sourceEncoding = .ucs2
        case "UTF8": map.sourceEncoding = .utf8
        case "UTF16": map.sourceEncoding = .utf16
        case "UTF32": map.sourceEncoding = .utf32
        default: break
        }
        cache.entries.setObject(Entry(encoding: map), forKey: key as NSString, cost: map.mappingCost + map.cids.count * 8)
        return map
    }

    static func unicode(_ collection: String) throws -> [Int: String] {
        guard encodings.values.contains(collection) else { throw PDFUnsupported("unknown CID collection") }
        let key = "Adobe-\(collection)-UCS2"
        if let hit = cache.entries.object(forKey: key as NSString)?.unicode { return hit }
        let values = try UnicodeMap(bytes(key), width: 2).values
        cache.entries.setObject(Entry(unicode: values), forKey: key as NSString, cost: values.count * 64)
        return values
    }
}
