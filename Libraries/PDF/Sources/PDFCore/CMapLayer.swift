import CoreGraphics
import Foundation

/// Resolve the PDF stream references locally, base first. A PostScript usecmap
/// operand may repeat the base name declared by the stream dictionary.
struct CMapLayer {
    let bytes: Data
    let writingMode: Int?
    let parentName: String?
    let hasParentStream: Bool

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
