import CoreGraphics
import Foundation
import PDFObjectStore

// One source per interpretation. Borrowed handles are accepted only by the
// compatibility entry points. A stored resource keeps its revision alive.
enum ResourcePage {
    case stored(PDFPageRef)
    case borrowed(CGPDFPage)

    var dictionary: ResourceDict? {
        switch self {
        case .stored(let page): .stored(page.dictionary)
        case .borrowed(let page): page.dictionary.map(ResourceDict.borrowed)
        }
    }

    var catalog: ResourceDict? {
        switch self {
        case .stored(let page): .stored(page.document.catalog)
        case .borrowed(let page): page.document?.catalog.map(ResourceDict.borrowed)
        }
    }
}

typealias ResourceDict = PDFResource<Dict>
typealias ResourceList = PDFResource<List>
typealias ResourceStream = PDFResource<Stream>

enum PDFResource<Handle: Hashable>: Hashable {
    case stored(PDFObjectRef)
    case borrowed(Handle)

    var borrowedValue: Handle? {
        if case .borrowed(let value) = self { return value }
        return nil
    }

    var storedValue: PDFObjectRef? {
        if case .stored(let value) = self { return value }
        return nil
    }

    // A direct value's byte range is relative to its containing object.
    // Compressed objects in different streams may start at the same offset.
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.stored(let a), .stored(let b)):
            a.store === b.store && a.owner == b.owner && a.value.range == b.value.range
        case (.borrowed(let a), .borrowed(let b)): a == b
        default: false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case .stored(let node):
            hasher.combine(ObjectIdentifier(node.store))
            hasher.combine(node.owner)
            hasher.combine(node.value.range)
        case .borrowed(let handle): hasher.combine(handle)
        }
    }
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

    fileprivate var boolean: Bool? {
        guard case .scalar = value.kind else { return nil }
        switch String(decoding: value.raw, as: UTF8.self) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }
}

func resourceDictionary(_ stream: ResourceStream) -> ResourceDict? {
    switch stream {
    case .stored(let node): .stored(node)
    case .borrowed(let raw): CGPDFStreamGetDictionary(raw).map(ResourceDict.borrowed)
    }
}

func decoded(_ stream: ResourceStream, limit: Int = 32 << 20) throws -> Data {
    switch stream {
    case .stored(let node): return try node.decodedResource(limit: limit)
    case .borrowed(let raw):
        let data = try decoded(raw)
        guard data.count <= limit else { throw PDFUnsupported("resource byte limit") }
        return data
    }
}

func resourceCount(_ array: ResourceList) -> Int {
    switch array {
    case .stored(let node): node.value.array?.count ?? 0
    case .borrowed(let raw): CGPDFArrayGetCount(raw)
    }
}

func resourceCount(_ dictionary: ResourceDict) -> Int {
    switch dictionary {
    case .stored(let node): node.value.dictionary?.count ?? 0
    case .borrowed(let raw): CGPDFDictionaryGetCount(raw)
    }
}

func has(_ d: ResourceDict, _ key: String) -> Bool {
    switch d {
    case .stored(let node): node.value.dictionary?[key] != nil
    case .borrowed(let raw): has(raw, key)
    }
}

func name(_ d: ResourceDict, _ key: String) -> String? {
    switch d {
    case .stored(let node): node[key]?.name
    case .borrowed(let raw): name(raw, key)
    }
}

func string(_ d: ResourceDict, _ key: String, limit: Int = 1 << 20) -> String? {
    switch d {
    case .stored(let node): node[key]?.text(limit: limit)
    case .borrowed(let raw): string(raw, key, limit: limit)
    }
}

func integer(_ d: ResourceDict, _ key: String) throws -> Int {
    var n = 0
    guard resourceInteger(d, key, &n), (0...1_000_000).contains(n) else { throw PDFUnsupported(key) }
    return n
}

func number(_ a: ResourceList, _ i: Int) throws -> Double {
    switch a {
    case .stored(let node):
        guard let value = node[i]?.number, abs(value) < 1e8 else { throw PDFUnsupported("array number") }
        return value
    case .borrowed(let raw): return try number(raw, i)
    }
}

func numbers(_ a: ResourceList?, _ count: Int) throws -> [Double] {
    guard let a, resourceCount(a) == count else { throw PDFUnsupported("array length") }
    return try (0..<count).map { try number(a, $0) }
}

func resourceName(_ a: ResourceList, _ i: Int, _ result: inout String?) -> Bool {
    switch a {
    case .stored(let node): result = node[i]?.name
    case .borrowed(let raw):
        var p: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(raw, i, &p), let p else { return false }
        result = String(cString: p)
    }
    return result != nil
}

private func bytes(_ string: CGPDFStringRef?, limit: Int) -> Data? {
    guard let string, CGPDFStringGetLength(string) <= limit, let p = CGPDFStringGetBytePtr(string) else { return nil }
    return Data(bytes: p, count: CGPDFStringGetLength(string))
}

func resourceBytes(_ d: ResourceDict, _ key: String, limit: Int) -> Data? {
    switch d {
    case .stored(let node): return node[key]?.resourceString(limit: limit)
    case .borrowed(let raw):
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(raw, key, &string) else { return nil }
        return bytes(string, limit: limit)
    }
}

func resourceBytes(_ a: ResourceList, _ index: Int, limit: Int) -> Data? {
    switch a {
    case .stored(let node): return node[index]?.resourceString(limit: limit)
    case .borrowed(let raw):
        var string: CGPDFStringRef?
        guard CGPDFArrayGetString(raw, index, &string) else { return nil }
        return bytes(string, limit: limit)
    }
}

func dict(_ d: ResourceDict, _ key: String) -> ResourceDict? {
    switch d {
    case .stored(let node):
        guard let child = node[key], child.value.dictionary != nil, !child.isStream else { return nil }
        return .stored(child)
    case .borrowed(let raw): return dict(raw, key).map(ResourceDict.borrowed)
    }
}

@discardableResult
func resourceDictionary(_ array: ResourceList, _ index: Int, _ result: inout ResourceDict?) -> Bool {
    switch array {
    case .stored(let node):
        guard let child = node[index], child.value.dictionary != nil, !child.isStream else { return false }
        result = .stored(child)
    case .borrowed(let raw):
        var item: Dict?
        guard CGPDFArrayGetDictionary(raw, index, &item), let item else { return false }
        result = .borrowed(item)
    }
    return true
}

func list(_ d: ResourceDict, _ key: String) -> ResourceList? {
    switch d {
    case .stored(let node):
        guard let child = node[key], child.value.array != nil else { return nil }
        return .stored(child)
    case .borrowed(let raw): return list(raw, key).map(ResourceList.borrowed)
    }
}

@discardableResult
func resourceArray(_ array: ResourceList, _ index: Int, _ result: inout ResourceList?) -> Bool {
    switch array {
    case .stored(let node):
        guard let child = node[index], child.value.array != nil else { return false }
        result = .stored(child)
    case .borrowed(let raw):
        var item: List?
        guard CGPDFArrayGetArray(raw, index, &item), let item else { return false }
        result = .borrowed(item)
    }
    return true
}

func stream(_ d: ResourceDict, _ key: String) -> ResourceStream? {
    switch d {
    case .stored(let node):
        guard let child = node[key], child.isStream else { return nil }
        return .stored(child)
    case .borrowed(let raw): return stream(raw, key).map(ResourceStream.borrowed)
    }
}

@discardableResult
func resourceStream(_ array: ResourceList, _ index: Int, _ result: inout ResourceStream?) -> Bool {
    switch array {
    case .stored(let node):
        guard let child = node[index], child.isStream else { return false }
        result = .stored(child)
    case .borrowed(let raw):
        var item: Stream?
        guard CGPDFArrayGetStream(raw, index, &item), let item else { return false }
        result = .borrowed(item)
    }
    return true
}

@discardableResult
func resourceInteger(_ source: ResourceDict, _ key: String, _ result: inout Int) -> Bool {
    switch source {
    case .stored(let node):
        guard let value = node[key]?.integer else { return false }
        result = value
        return true
    case .borrowed(let raw): return CGPDFDictionaryGetInteger(raw, key, &result)
    }
}

@discardableResult
func resourceInteger(_ source: ResourceList, _ key: Int, _ result: inout Int) -> Bool {
    switch source {
    case .stored(let node):
        guard let value = node[key]?.integer else { return false }
        result = value
        return true
    case .borrowed(let raw): return CGPDFArrayGetInteger(raw, key, &result)
    }
}

func resourceNumber(_ source: ResourceDict, _ key: String) -> Double? {
    switch source {
    case .stored(let node): return node[key]?.number
    case .borrowed(let raw):
        var value: CGFloat = 0
        return CGPDFDictionaryGetNumber(raw, key, &value) ? Double(value) : nil
    }
}

@discardableResult
func resourceNumber(_ source: ResourceDict, _ key: String, _ result: inout CGFloat) -> Bool {
    guard let value = resourceNumber(source, key) else { return false }
    result = CGFloat(value)
    return true
}

@discardableResult
func resourceBoolean(_ source: ResourceDict, _ key: String, _ result: inout Bool) -> Bool {
    switch source {
    case .stored(let node):
        guard let value = node[key]?.boolean else { return false }
        result = value
        return true
    case .borrowed(let raw):
        var value: CGPDFBoolean = 0
        guard CGPDFDictionaryGetBoolean(raw, key, &value) else { return false }
        result = value != 0
        return true
    }
}

@discardableResult
func resourceBoolean(_ source: ResourceList, _ key: Int, _ result: inout Bool) -> Bool {
    switch source {
    case .stored(let node):
        guard let value = node[key]?.boolean else { return false }
        result = value
        return true
    case .borrowed(let raw):
        var value: CGPDFBoolean = 0
        guard CGPDFArrayGetBoolean(raw, key, &value) else { return false }
        result = value != 0
        return true
    }
}

enum ImagePayloadFormat { case raw, jpegEncoded, jpeg2000 }

extension ResourceStream {
    func imagePayload(format: inout ImagePayloadFormat) throws -> Data {
        switch self {
        case .stored(let node): return try node.imagePayload(format: &format)
        case .borrowed(let stream):
            var encoding = CGPDFDataFormat.raw
            let data = try require(CGPDFStreamCopyData(stream, &encoding), "image filter") as Data
            switch encoding {
            case .raw: format = .raw
            case .jpegEncoded: format = .jpegEncoded
            case .JPEG2000: format = .jpeg2000
            default: throw PDFUnsupported("image encoding")
            }
            return data
        }
    }

    func flateSamples(width: Int, height: Int, channels: Int,
                      output: (width: Int, height: Int), lowerTies: Bool) throws -> Data? {
        guard case .stored(let node) = self, let ref = node.reference,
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
