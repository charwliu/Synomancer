import Foundation
import PDFObjectStore

struct ResourcePage {
    let page: PDFPageRef
    static func stored(_ page: PDFPageRef) -> Self { Self(page: page) }
    var dictionary: ResourceDict? { .stored(page.dictionary) }
    var catalog: ResourceDict? { .stored(page.document.catalog) }
}

enum DictionaryKind {}
enum ArrayKind {}
enum StreamKind {}

typealias ResourceDict = PDFResource<DictionaryKind>
typealias ResourceList = PDFResource<ArrayKind>
typealias ResourceStream = PDFResource<StreamKind>

/// Keep dictionary, array and stream operations distinct at compile time.
struct PDFResource<Kind>: Hashable {
    let storedValue: PDFObjectRef
    static func stored(_ node: PDFObjectRef) -> Self { Self(storedValue: node) }
}

extension PDFObjectRef {
    fileprivate var isStream: Bool {
        reference != nil && value.dictionary != nil && value.isStream
    }

    fileprivate func resourceString(limit: Int) -> Data? {
        // Escaped literal strings can use four source bytes per decoded byte.
        guard case .scalar = value.kind, let data = try? stringBytes(limit: limit * 4 + 2),
              data.count <= limit else { return nil }
        return data
    }

    var boolean: Bool? {
        guard case .scalar = value.kind else { return nil }
        switch String(decoding: value.raw, as: UTF8.self) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }
}

func resourceDictionary(_ stream: ResourceStream) -> ResourceDict? {
    .stored(stream.storedValue)
}

func decoded(_ stream: ResourceStream, limit: Int = 32 << 20) throws -> Data {
    return try stream.storedValue.decodedResource(limit: limit)
}

func resourceCount(_ array: ResourceList) -> Int {
    array.storedValue.value.array?.count ?? 0
}

func resourceCount(_ dictionary: ResourceDict) -> Int {
    dictionary.storedValue.value.dictionary?.count ?? 0
}

func has(_ d: ResourceDict, _ key: String) -> Bool {
    d.storedValue.value.dictionary?[key] != nil
}

func name(_ d: ResourceDict, _ key: String) -> String? {
    d.storedValue[key]?.name
}

func string(_ d: ResourceDict, _ key: String, limit: Int = 1 << 20) -> String? {
    d.storedValue[key]?.text(limit: limit)
}

func integer(_ d: ResourceDict, _ key: String) throws -> Int {
    var n = 0
    guard resourceInteger(d, key, &n), (0...1_000_000).contains(n) else { throw PDFUnsupported(key) }
    return n
}

func number(_ a: ResourceList, _ i: Int) throws -> Double {
    guard let value = a.storedValue[i]?.number, abs(value) < 1e8 else { throw PDFUnsupported("array number") }
    return value
}

func numbers(_ a: ResourceList?, _ count: Int) throws -> [Double] {
    guard let a, resourceCount(a) == count else { throw PDFUnsupported("array length") }
    return try (0..<count).map { try number(a, $0) }
}

func resourceName(_ a: ResourceList, _ i: Int, _ result: inout String?) -> Bool {
    result = a.storedValue[i]?.name
    return result != nil
}

func resourceBytes(_ d: ResourceDict, _ key: String, limit: Int) -> Data? {
    return d.storedValue[key]?.resourceString(limit: limit)
}

func resourceBytes(_ a: ResourceList, _ index: Int, limit: Int) -> Data? {
    return a.storedValue[index]?.resourceString(limit: limit)
}

func dict(_ d: ResourceDict, _ key: String) -> ResourceDict? {
    guard let child = d.storedValue[key], child.value.dictionary != nil, !child.isStream else { return nil }
    return .stored(child)
}

@discardableResult
func resourceDictionary(_ array: ResourceList, _ index: Int, _ result: inout ResourceDict?) -> Bool {
    guard let child = array.storedValue[index], child.value.dictionary != nil, !child.isStream else { return false }
    result = .stored(child)
    return true
}

func list(_ d: ResourceDict, _ key: String) -> ResourceList? {
    guard let child = d.storedValue[key], child.value.array != nil else { return nil }
    return .stored(child)
}

@discardableResult
func resourceArray(_ array: ResourceList, _ index: Int, _ result: inout ResourceList?) -> Bool {
    guard let child = array.storedValue[index], child.value.array != nil else { return false }
    result = .stored(child)
    return true
}

func stream(_ d: ResourceDict, _ key: String) -> ResourceStream? {
    guard let child = d.storedValue[key], child.isStream else { return nil }
    return .stored(child)
}

@discardableResult
func resourceStream(_ array: ResourceList, _ index: Int, _ result: inout ResourceStream?) -> Bool {
    guard let child = array.storedValue[index], child.isStream else { return false }
    result = .stored(child)
    return true
}

@discardableResult
func resourceInteger(_ source: ResourceDict, _ key: String, _ result: inout Int) -> Bool {
    guard let value = source.storedValue[key]?.integer else { return false }
    result = value
    return true
}

@discardableResult
func resourceInteger(_ source: ResourceList, _ key: Int, _ result: inout Int) -> Bool {
    guard let value = source.storedValue[key]?.integer else { return false }
    result = value
    return true
}

func resourceNumber(_ source: ResourceDict, _ key: String) -> Double? {
    return source.storedValue[key]?.number
}

@discardableResult
func resourceNumber(_ source: ResourceDict, _ key: String, _ result: inout Double) -> Bool {
    guard let value = resourceNumber(source, key) else { return false }
    result = Double(value)
    return true
}

@discardableResult
func resourceBoolean(_ source: ResourceDict, _ key: String, _ result: inout Bool) -> Bool {
    guard let value = source.storedValue[key]?.boolean else { return false }
    result = value
    return true
}

@discardableResult
func resourceBoolean(_ source: ResourceList, _ key: Int, _ result: inout Bool) -> Bool {
    guard let value = source.storedValue[key]?.boolean else { return false }
    result = value
    return true
}

@_spi(PDFRendering) public enum ImagePayloadFormat { case raw, jpegEncoded, jpeg2000 }

extension ResourceStream {
    func imagePayload(format: inout ImagePayloadFormat) throws -> Data {
        return try self.storedValue.imagePayload(format: &format)
    }

    func flateSamples(width: Int, height: Int, channels: Int,
                      output: (width: Int, height: Int), lowerTies: Bool) throws -> Data? {
        let node = storedValue
        guard let ref = node.reference,
              node["Filter"]?.name == "FlateDecode" else { return nil }
        if node.value.dictionary?["DecodeParms"] != nil {
            guard let params = node["DecodeParms"], let fields = params.value.dictionary,
                  fields["Predictor"] == nil || params["Predictor"]?.integer == 1 else { return nil }
        }
        let (bytes, _) = try node.store.streamPayload(ref, value: node.value)
        return try PageImageSource.inflate(bytes, width: width, height: height, channels: channels,
                                           output: output, lowerTies: lowerTies)
    }
}
