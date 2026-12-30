import Foundation
import PDFObjectStore

/// SDK keys and their raw strings address the same entry in a heterogeneous dictionary.
public struct PDFDocumentAttribute: RawRepresentable, Hashable, Sendable, _HasCustomAnyHashableRepresentation {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public func _toCustomAnyHashable() -> AnyHashable? { AnyHashable(rawValue) }

    public static let titleAttribute = Self(rawValue: "Title")
    public static let authorAttribute = Self(rawValue: "Author")
    public static let subjectAttribute = Self(rawValue: "Subject")
    public static let creatorAttribute = Self(rawValue: "Creator")
    public static let producerAttribute = Self(rawValue: "Producer")
    public static let creationDateAttribute = Self(rawValue: "CreationDate")
    public static let modificationDateAttribute = Self(rawValue: "ModDate")
    public static let keywordsAttribute = Self(rawValue: "Keywords")
}

enum PDFInfo {
    private static let dates: Set<String> = ["CreationDate", "ModDate"]
    private static let standard: Set<String> = [
        "Title", "Author", "Subject", "Creator", "Producer", "CreationDate", "ModDate", "Keywords", "AAPL:Keywords"
    ]

    static func read(_ document: PDFDocumentRef?) -> [AnyHashable: Any] {
        var result = [AnyHashable: Any]()
        guard let document else { return result }
        if let info = document.info {
            for key in standard.subtracting(dates) where key != "Keywords" && key != "AAPL:Keywords" {
                result[key] = info[key]?.text
            }
            for key in dates {
                if let raw = try? info[key]?.stringBytes(limit: 260), raw.count <= 128 {
                    result[key] = date(String(decoding: raw, as: UTF8.self))
                }
            }
            if let items = keywords(info["AAPL:Keywords"]) ?? keywords(info["Keywords"]) {
                result["Keywords"] = items
            } else if let text = info["Keywords"]?.text {
                result["Keywords"] = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        if let packet = try? DocumentXMP.load(document.catalog.store) { packet.supplement(&result) }
        return result
    }

    private static func keywords(_ array: PDFObjectRef?) -> [String]? {
        guard let array, let count = array.value.array?.count, count <= 4096 else { return nil }
        var strings = [String]()
        var remaining = 1 << 20
        for i in 0..<count {
            guard let bytes = try? array[i]?.stringBytes(limit: remaining * 4 + 2), bytes.count <= remaining,
                  let text = try? PageSpan.decodePDFString(bytes) else { return nil }
            remaining -= bytes.count
            strings.append(text)
        }
        return strings
    }

    private static func date(_ text: String) -> Date? {
        var input = text.hasPrefix("D:") ? text.dropFirst(2) : text[...]
        func digits(_ count: Int) -> Int? {
            let part = input.prefix(count)
            guard part.count == count, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            input = input.dropFirst(count)
            return Int(part)
        }
        guard let year = digits(4) else { return nil }
        let month = digits(2) ?? 1, day = digits(2) ?? 1
        let hour = digits(2) ?? 0, minute = digits(2) ?? 0, second = digits(2) ?? 0
        var offset = 0
        if let sign = input.first, sign == "+" || sign == "-" {
            input.removeFirst()
            guard let hours = digits(2) else { return nil }
            if input.first == "'" { input.removeFirst() }
            let minutes = digits(2) ?? 0
            guard minutes < 60 else { return nil }
            if input.first == "'" { input.removeFirst() }
            offset = (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
        } else if input.first == "Z" { input.removeFirst() }
        guard input.isEmpty, let zone = TimeZone(secondsFromGMT: offset) else { return nil }
        let fields = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: zone,
                                    year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        return fields.isValidDate ? fields.date : nil
    }

    static func write(_ attributes: [AnyHashable: Any], to data: Data) throws -> Data {
        var updates = [String: Data]()
        for (key, value) in attributes {
            guard let name = key.base as? String, standard.contains(name), name != "AAPL:Keywords" else {
                throw PDFUnsupported("document attribute key")
            }
            if dates.contains(name) {
                guard let date = value as? Date, date.timeIntervalSince1970.isFinite,
                      (-62135596800..<253402300800).contains(date.timeIntervalSince1970)
                else { throw PDFUnsupported("document date") }
                updates[name] = Data("(\(snapshotDate(date)))".utf8)
            } else if name == "Keywords" {
                guard let words = value as? [String], words.count <= 4096,
                      words.reduce(0, { $0 + $1.utf8.count }) <= 65536 else { throw PDFUnsupported("document keywords") }
                let items = try words.map(stringToken).joined(separator: " ")
                let array = Data("[\(items)]".utf8)
                // PDFKit splits text on every comma, even inside quotes. Match
                // its existing-file writer when a text list would lose data.
                let needsArray = words.contains {
                    $0.isEmpty || $0.contains(",") || $0.trimmingCharacters(in: .whitespacesAndNewlines) != $0
                }
                updates[name] = try needsArray ? array : Data(stringToken(words.joined(separator: ", ")).utf8)
                updates["AAPL:Keywords"] = array
            } else {
                guard let text = value as? String else { throw PDFUnsupported("document text attribute") }
                updates[name] = Data(try stringToken(text).utf8)
            }
        }
        let store = try PDFObjectStore(data)
        let packet = try DocumentXMP.load(store)
        try packet?.write(attributes, to: store)
        return try store.replacingInfo(updates, removing: standard)
    }
}
