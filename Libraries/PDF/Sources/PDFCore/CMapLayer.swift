import CoreGraphics
import Foundation
import PDFObjectStore

/// Resolve the PDF stream references locally, base first. A PostScript usecmap
/// operand may repeat the base name declared by the stream dictionary.
struct CMapLayer {
    let bytes: Data
    let writingMode: Int?
    private(set) var parentName: String?
    let hasParentStream: Bool

    // Some writers declare the name only inside the referenced stream.
    // Inspect literal definitions, never execute PostScript or infer a map
    // from its name. Strings, arrays, comments and dictionaries are opaque.
    private static func declaredName(_ bytes: Data) throws -> String? {
        try bytes.withUnsafeBytes { raw in
            var lexer = Lexer(data: raw)
            var key: Operand?, value: Operand?
            var result: String?
            while let token = try lexer.next() {
                try Task.checkCancellation()
                if case .op("def") = token, case .name("CMapName") = key, case .name(let name) = value {
                    guard result == nil || result == name else { throw PDFUnsupported("conflicting CMap names") }
                    result = name
                }
                key = value
                value = token
            }
            return result
        }
    }

    static func resolve(_ root: PDFObjectRef) throws -> [Self] {
        var current = root
        var layers = [Self]()
        var seen = Set<PDFObjectReference>()
        var remaining = 4 << 20
        while true {
            guard layers.count < 8, let id = current.reference, seen.insert(id).inserted else {
                throw PDFUnsupported("cyclic or deep CMap inheritance")
            }
            let bytes = try current.decodedResource(limit: remaining)
            remaining -= bytes.count
            if let child = layers.indices.last, layers[child].parentName == nil {
                layers[child].parentName = try declaredName(bytes)
            }
            let fields = try require(current.value.dictionary)
            let mode = fields["WMode"] == nil ? nil : try require(current["WMode"]?.integer)
            guard mode == nil || mode == 0 || mode == 1 else { throw PDFUnsupported("CMap writing mode") }
            let base = fields["UseCMap"] == nil ? nil : try require(current["UseCMap"], "invalid UseCMap")
            let parent = base?.name ?? base?["CMapName"]?.name
            let inherited = base != nil && base?.name == nil
            layers.append(Self(bytes: bytes, writingMode: mode, parentName: parent, hasParentStream: inherited))
            guard inherited, let base else { return layers.reversed() }
            current = base
        }
    }

    static func resolve(_ stream: Stream) throws -> [Self] {
        var current = stream
        var layers = [Self]()
        var seen = Set<Stream>()
        var remaining = 4 << 20
        while true {
            try Task.checkCancellation()
            guard layers.count < 8, seen.insert(current).inserted,
                  let fields = CGPDFStreamGetDictionary(current) else {
                throw PDFUnsupported("cyclic or deep CMap inheritance")
            }
            let bytes = try decoded(current)
            remaining -= bytes.count
            guard remaining >= 0 else { throw PDFUnsupported("inherited CMap byte limit") }
            if let child = layers.indices.last, layers[child].parentName == nil {
                layers[child].parentName = try declaredName(bytes)
            }
            let mode = try has(fields, "WMode") ? integer(fields, "WMode") : nil
            guard mode == nil || mode == 0 || mode == 1 else { throw PDFUnsupported("CMap writing mode") }
            let base = PDFCore.stream(fields, "UseCMap")
            let baseName = name(fields, "UseCMap") ?? base.flatMap { CGPDFStreamGetDictionary($0) }
                .flatMap { name($0, "CMapName") }
            guard !has(fields, "UseCMap") || base != nil || baseName != nil else {
                throw PDFUnsupported("invalid UseCMap")
            }
            layers.append(Self(bytes: bytes, writingMode: mode, parentName: baseName, hasParentStream: base != nil))
            guard let base else { return layers.reversed() }
            current = base
        }
    }
}
