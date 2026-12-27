import CoreGraphics
import Foundation
import os
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

final class PageFont {
    let fonts: HBFonts
    let face: FontID
    let darkened: HBFonts?
    let darkFace: FontID?
    let simple: Bool
    var widths = [Int: Double]()
    var defaultWidth = 1000.0
    private var cffIDs: [UInt16: UInt16]?
    private var cidMap: Data?
    var unicode: [Int: String]?
    var encoding = String.Encoding.windowsCP1252
    var outlines = [Int: (GlyphID, [PathElement2D])]()
    let metrics: FontMetrics
    var outlineBytes = 0
    let byteCount: Int

    init(_ root: Dict) throws {
        simple = name(root, "Subtype") == "TrueType"
        let font: Dict
        if simple {
            font = root
            switch name(root, "Encoding") {
            case "MacRomanEncoding": encoding = .macOSRoman
            case "WinAnsiEncoding": break
            default: throw PDFUnsupported("simple font encoding")
            }
            let first = try integer(root, "FirstChar")
            let a = try require(list(root, "Widths"))
            guard CGPDFArrayGetCount(a) <= 256 else { throw PDFUnsupported("Widths") }
            for i in 0..<CGPDFArrayGetCount(a) { widths[first + i] = try number(a, i) }
        } else {
            var descendant: Dict?
            guard name(root, "Subtype") == "Type0", name(root, "Encoding") == "Identity-H",
                let a = list(root, "DescendantFonts"), CGPDFArrayGetDictionary(a, 0, &descendant)
            else { throw PDFUnsupported("font subtype or CMap") }
            font = try require(descendant)
            var dw: CGFloat = 1000
            if CGPDFDictionaryGetNumber(font, "DW", &dw) { defaultWidth = dw }
            if let w = list(font, "W") {
                var i = 0
                var entries = 0
                while i < CGPDFArrayGetCount(w) {
                    let start = try require(Int(exactly: number(w, i)))
                    i += 1
                    var array: List?
                    guard (0...65535).contains(start), i < CGPDFArrayGetCount(w) else { throw PDFUnsupported("W") }
                    if CGPDFArrayGetArray(w, i, &array), let array {
                        let count = CGPDFArrayGetCount(array)
                        entries += count
                        guard count + start <= 65536, entries <= 65536 else { throw PDFUnsupported("W length") }
                        for j in 0..<count { widths[start + j] = try number(array, j) }
                    } else {
                        let end = try require(Int(exactly: number(w, i)))
                        i += 1
                        entries += end - start + 1
                        guard end >= start, end <= 65535, entries <= 65536 else { throw PDFUnsupported("W range") }
                        let width = try number(w, i)
                        for code in start...end { widths[code] = width }
                    }
                    i += 1
                }
            }
        }
        let descriptor = try require(dict(font, "FontDescriptor"), "font descriptor")
        let bytes: Data
        if name(font, "Subtype") == "CIDFontType0", let s = stream(descriptor, "FontFile3"),
            let d = CGPDFStreamGetDictionary(s), name(d, "Subtype") == "CIDFontType0C"
        {
            var cff = CIDFont(data: try decoded(s))
            (bytes, cffIDs) = try cff.unpack()
        } else {
            guard simple || name(font, "Subtype") == "CIDFontType2" else { throw PDFUnsupported("CID font format") }
            bytes = try decoded(require(stream(descriptor, "FontFile2"), "embedded TrueType"))
            if let s = stream(font, "CIDToGIDMap") {
                let m = try decoded(s)
                guard m.count <= 131072, m.count % 2 == 0 else { throw PDFUnsupported("CIDToGIDMap length") }
                // A dense CID map already is a big-endian lookup table.
                cidMap = m
            } else if has(font, "CIDToGIDMap"), name(font, "CIDToGIDMap") != "Identity" {
                throw PDFUnsupported("CIDToGIDMap")
            }
        }
        byteCount = bytes.count + (cidMap?.count ?? 0)
        fonts = try HBFonts(files: [], embedded: [bytes])
        // CID CFF body fonts benefit from symmetric stem darkening.
        // Use a separate face so the original instance and PDF metrics stay intact.
        darkened = name(font, "Subtype") == "CIDFontType0" ? try fonts.darkenedPDFOutlines(strength: 0.013) : nil
        darkFace = darkened?.fonts.first
        face = try require(fonts.fonts.first, "embedded face")
        if let native = try? fonts.face(face) {
            metrics = native.metrics
        } else {
            // A bare CID CFF stream has no hhea. PDF descriptor metrics are in thousandths.
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CGPDFDictionaryGetNumber(descriptor, "Ascent", &ascent)
            CGPDFDictionaryGetNumber(descriptor, "Descent", &descent)
            metrics = try FontMetrics(
                unitsPerEm: 1000, ascent: max(0, ascent / 1000), descent: max(0, -descent / 1000), leading: 0,
                capHeight: nil, xHeight: nil)
        }
    }

    func glyph(_ code: Int, darken: Bool, batch: OutlineBatch?) throws -> (GlyphID, [PathElement2D]?) {
        // Both simple codes and Identity-H CIDs fit in the low 16 bits.
        let key = darken ? code | (1 << 16) : code
        if let result = outlines[key] { return result }
        if let batch, let slot = batch.slots[key] {
            batch.entries[slot].uses += 1
            return (batch.entries[slot].glyph, nil)
        }
        var scalar: Unicode.Scalar?
        if simple {
            guard widths[code] != nil else { throw PDFUnsupported("missing width") }
            scalar = try require(
                String(data: Data([UInt8(code)]), encoding: encoding)?.unicodeScalars.first, "encoding")
        }
        let index: Int
        if let cidMap {
            let offset = code * 2
            guard offset + 1 < cidMap.count else { throw PDFUnsupported("unmapped CID") }
            index = Int(cidMap[offset]) * 256 + Int(cidMap[offset + 1])
        } else if let cffIDs {
            index = Int(try require(cffIDs[UInt16(code)], "unmapped CID"))
        } else {
            index = code
        }
        let glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: UInt32(index))
        if let batch {
            batch.slots[key] = batch.entries.count
            batch.entries.append(.init(key: key, glyph: glyph))
            return (glyph, nil)
        }
        let source = darken ? try require(darkened) : fonts
        let id = darken ? try require(darkFace) : face
        let outline = try require(source.outline(glyph, in: id), "glyph outline")
        store(key, glyph, outline)
        return (glyph, outline)
    }

    func store(_ key: Int, _ glyph: GlyphID, _ outline: [PathElement2D]) {
        let cost = outline.capacity * MemoryLayout<PathElement2D>.stride + 64
        if outlineBytes + cost <= 1 << 20, outlines[key] == nil {
            outlineBytes += cost
            outlines[key] = (glyph, outline)
        }
    }
}

/// Deduplicate misses within a page, even when the cross-page cache is full.
/// Workers share only an immutable HB face and glyph IDs. The interpreter
/// owns all cache mutations and charges repeated glyphs individually.
final class OutlineBatch {
    struct Entry: Sendable {
        let key: Int
        let glyph: GlyphID
        var uses = 1
    }

    let font: PageFont
    let darken: Bool
    var slots = [Int: Int]()
    var entries = [Entry]()

    init(_ font: PageFont, darken: Bool) {
        self.font = font
        self.darken = darken
    }

    func resolve(into paths: inout [GlyphID: [PathElement2D]], segments: inout Int) throws {
        guard !entries.isEmpty else { return }
        let source = darken ? try require(font.darkened) : font.fonts
        let face = darken ? try require(font.darkFace) : font.face
        let jobs = entries
        typealias Chunk = Result<[[PathElement2D]], Error>
        for start in stride(from: 0, to: jobs.count, by: 256) {
            try Task.checkCancellation()
            let count = min(256, jobs.count - start)
            let lanes = min(8, max(1, count / 12))
            let chunks = OSAllocatedUnfairLock(initialState: [Int: Chunk]())
            DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                let lo = start + lane * count / lanes
                let hi = start + (lane + 1) * count / lanes
                let result = Chunk {
                    try jobs[lo..<hi].map { try require(source.outline($0.glyph, in: face), "glyph outline") }
                }
                chunks.withLock { $0[lane] = result }
            }
            let results = chunks.withLock { $0 }
            var index = start
            for lane in 0..<lanes {
                for outline in try require(results[lane]).get() {
                    let entry = jobs[index]
                    index += 1
                    segments += outline.count * entry.uses
                    guard segments <= 1_500_000 else { throw PDFUnsupported("outline budget") }
                    paths[entry.glyph] = outline
                    font.store(entry.key, entry.glyph, outline)
                }
            }
        }
    }
}

/// Owned by a single document actor. CGPDF dictionary identities must never
/// escape to a different document or outlive their backing page resources.
package final class PageFontCache {
    private var entries = [Dict: (PageFont, CGPDFPage)]()
    private var recency = [Dict]()
    private var bytes = 0
    package init() {}

    func load(_ d: Dict, page: CGPDFPage) throws -> PageFont {
        if let entry = entries[d] {
            recency.removeAll { $0 == d }
            recency.append(d)
            return entry.0
        }
        let entry = try PageFont(d)
        // Small embedded subsets should not flush the book's body fonts.
        // Evict only the oldest faces needed to admit this one.
        if entry.byteCount <= 16 << 20 {
            while entries.count >= 8 || bytes + entry.byteCount > 16 << 20 {
                let oldest = recency.removeFirst()
                if let old = entries.removeValue(forKey: oldest) { bytes -= old.0.byteCount }
            }
            recency.append(d)
            bytes += entry.byteCount
            entries[d] = (entry, page)
        }
        return entry
    }
}

/// Only immutable outlines actually used on this page enter a compiled scene.
struct PageOutlines: FontResources {
    var faces = [FontID: FontFace]()
    var paths = [FontID: [GlyphID: [PathElement2D]]]()
    var fonts: Set<FontID> { Set(faces.keys) }
    func face(_ id: FontID) throws -> FontFace { try require(faces[id], "PDF face") }
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try require(paths[font]?[glyph], "PDF glyph")
    }
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        throw PDFUnsupported("bitmap font")
    }
}
