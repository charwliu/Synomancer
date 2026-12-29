import CoreGraphics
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

    static func read(_ document: CGPDFDocument?, source: Data) -> [AnyHashable: Any] {
        var result = [AnyHashable: Any]()
        defer { withExtendedLifetime(document) {} }
        if let info = document?.info { readInfo(info, into: &result) }
        if let packet = try? DocumentXMP.load(document, source: source) { packet.supplement(&result) }
        return result
    }

    private static func readInfo(_ info: Dict, into result: inout [AnyHashable: Any]) {
        for key in standard.subtracting(dates) where key != "Keywords" && key != "AAPL:Keywords" {
            result[key] = string(info, key)
        }
        for key in dates {
            var item: CGPDFStringRef?
            if CGPDFDictionaryGetString(info, key, &item), let item, CGPDFStringGetLength(item) <= 128 {
                result[key] = CGPDFStringCopyDate(item) as Date?
            }
        }
        if let array = list(info, "AAPL:Keywords") ?? list(info, "Keywords"), let items = keywords(array) {
            result["Keywords"] = items
        } else if let text = string(info, "Keywords") {
            result["Keywords"] = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }

    private static func keywords(_ array: List) -> [String]? {
        let count = CGPDFArrayGetCount(array)
        guard count <= 4096 else { return nil }
        var strings = [String]()
        var remaining = 1 << 20
        for i in 0..<count {
            var item: CGPDFStringRef?
            guard CGPDFArrayGetString(array, i, &item), let item,
                  CGPDFStringGetLength(item) <= remaining, let text = CGPDFStringCopyTextString(item) else { return nil }
            remaining -= CGPDFStringGetLength(item)
            strings.append(text as String)
        }
        return strings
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
        let packet = try DocumentXMP.load(PDFEditingDocument.open(data), source: data, store: store)
        try packet?.write(attributes, to: store)
        return try store.replacingInfo(updates, removing: standard)
    }
}
