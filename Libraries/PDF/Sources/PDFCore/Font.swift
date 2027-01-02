import Foundation
import os
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

final class PageFont {
    let source: (fonts: HBFonts, face: FontID)?
    let darkened: HBFonts?
    let darkFace: FontID?
    let simple: Bool
    var widths = [Int: Double]()
    var defaultWidth = 1000.0
    private(set) var outlineTransform = Affine2D.identity
    private(set) var subfonts: CIDFont.Subfonts?
    private var cff2 = false
    private(set) var indexedSimpleCFF = false
    private(set) var simpleCFF2: Data?
    private(set) var compositeCFF2: Data?
    // Owned by the interpreter, resolved once per drawing instance.
    private lazy var regularBounds = source.flatMap { $0.fonts.pdfCFFBounds(in: $0.face) }
    private lazy var darkBounds = darkFace.flatMap { darkened?.pdfCFFBounds(in: $0) }
    fileprivate func boundsReader(darken: Bool) -> (@Sendable (GlyphID) -> Rect2D?)? {
        guard cffIDs != nil else { return nil }
        return darken ? darkBounds : regularBounds
    }
    private var cffIDs: [UInt16: UInt16]?
    private(set) var indexedCount: Int?
    private(set) var cidMap: Data?
    private(set) var repairIndexedDescendant = false
    var cidEncoding: CIDEncoding?
    var cidCollection: String?
    var verticalMetrics: VerticalMetrics?
    var inheritedUnicode = false
    var systemInfo = "<< /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>"
    var unicode: [Int: String]?
    var supplementalCIDs: [Int: String]?
    var encoding = String.Encoding.windowsCP1252
    var outlines = [Int: (GlyphID, [PathElement2D])]()
    let metrics: FontMetrics
    private(set) var readingFace: ReadingFace
    var outlineBytes = 0
    fileprivate static let windowBoundCost = 96
    fileprivate(set) var windowExtentRejects = 0
    // Same resolved CID and darkening bit as the outline cache. Bound both
    // caches together so a page of distinct glyphs cannot grow either forever.
    fileprivate var windowBounds = [Int: Rect2D]()
    let byteCount: Int
    private var standardEncoding = false
    private var symbolText: [Int: String]?
    private var expertEncoding = false
    private var builtInGlyphs = [Int: UInt32]()
    private var builtInText = [Int: String]()
    private(set) var type3: Type3Font?
    private(set) var simpleNames: SimpleGlyphNames?
    private var mappedOnly = false
    private var substituteCIDs: [Int: String]?
    var instance: SIMD2<UInt64> {
        guard let source else { return .zero }
        return byteCount == 0 || substituteCIDs != nil ? source.face.instance : source.fonts.scope
    }

    func decodedCharacter(_ code: Int) -> String? {
        if let symbolText { return symbolText[code] }
        if let custom = simpleNames?[code] { return SimpleGlyphNames.text(custom) }
        if expertEncoding { return CFFExpert.names[code].flatMap(SimpleGlyphNames.text) }
        if let text = builtInText[code] { return text }
        guard !mappedOnly, let byte = UInt8(exactly: code) else { return nil }
        if standardEncoding {
            switch code {
            case 39: return "’"
            case 96: return "‘"
            case 32...126: return String(Unicode.Scalar(byte))
            default: return Self.standardExtra[code]
            }
        }
        return String(bytes: [byte], encoding: encoding)
    }

    private static let standardExtra = [
        161:"¡",162:"¢",163:"£",164:"⁄",165:"¥",166:"ƒ",167:"§",168:"¤",169:"'",170:"“",171:"«",
        172:"‹",173:"›",174:"ﬁ",175:"ﬂ",177:"–",178:"†",179:"‡",180:"·",182:"¶",183:"•",184:"‚",
        185:"„",186:"”",187:"»",188:"…",189:"‰",191:"¿",193:"`",194:"´",195:"ˆ",196:"˜",197:"¯",
        198:"˘",199:"˙",200:"¨",202:"˚",203:"¸",205:"˝",206:"˛",207:"ˇ",208:"—",225:"Æ",227:"ª",
        232:"Ł",233:"Ø",234:"Œ",235:"º",241:"æ",245:"ı",248:"ł",249:"ø",250:"œ",251:"ß"
    ]

    private(set) var hasNamedOutlines = false

    private static func chineseSubstitutes(for face: ReadingFace) -> [String] {
        let family = face.postScriptName.split(separator: ",", maxSplits: 1).first?.lowercased()
        switch family {
        case "宋体", "simsun", "nsimsun":
            return face.bold ? ["SimSun-Bold", "STSongti-SC-Bold", "NotoSerifCJKsc-Bold", "STSong"]
                : ["SimSun", "STSongti-SC-Regular", "NotoSerifCJKsc-Regular", "STSong"]
        case "黑体", "simhei":
            return face.bold ? ["SimHei-Bold", "STHeitiSC-Medium", "PingFangSC-Semibold", "NotoSansCJKsc-Bold"]
                : ["SimHei", "STHeitiSC-Light", "PingFangSC-Regular", "NotoSansCJKsc-Regular"]
        default: return []
        }
    }

    init(_ root: ResourceDict, page: ResourcePage, metricsOnly: Bool = false) throws {
        let subtype = name(root, "Subtype")
        simple = subtype == "TrueType" || subtype == "Type1" || subtype == "Type3"
        // Simple font codes outside FirstChar...LastChar use MissingWidth
        // (zero when omitted). DW and its 1000-unit default are CID-only.
        if simple, subtype != "Type3" {
            var missing: Double = 0
            if let descriptor = dict(root, "FontDescriptor"), has(descriptor, "MissingWidth") {
                guard resourceNumber(descriptor, "MissingWidth", &missing), abs(missing) < 1e8 else {
                    throw PDFUnsupported("MissingWidth")
                }
            }
            defaultWidth = missing
        }
        // Embedded Type 1 fonts can provide all the text metrics and
        // mappings without a drawable outline. Never guess a custom encoding.
        let mappedType1 = subtype == "Type1" && has(root, "Widths") && stream(root, "ToUnicode") != nil
            && dict(root, "FontDescriptor").map { has($0, "FontFile") || has($0, "FontFile3") } == true
        let file3 = dict(root, "FontDescriptor").flatMap { stream($0, "FontFile3") }
        let format = file3.flatMap { resourceDictionary($0) }.flatMap { name($0, "Subtype") }
        let compact = !metricsOnly && subtype == "Type1" && (format == "Type1C" || format == "OpenType")
        let descriptorForSimple = simple ? dict(root, "FontDescriptor") : nil
        let external = descriptorForSimple.map {
            !has($0, "FontFile") && !has($0, "FontFile2") && !has($0, "FontFile3")
        } ?? false
        if subtype == "Type1" && !mappedType1 && !compact || subtype == "TrueType" && external && !metricsOnly {
            let base = try require(name(root, "BaseFont"))
            let standard = subtype == "Type1" && ["Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
                "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic",
                "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique",
                "Symbol", "ZapfDingbats"].contains(base)
            guard external || (standard && !has(root, "FontDescriptor")) else { throw PDFUnsupported("Type1 base font") }
            readingFace = ReadingFace(base, descriptor: descriptorForSimple)
            simpleNames = try SimpleGlyphNames(root)
            // An installed face supplies outlines only. Never guess a symbolic
            // encoding, substitute a family match or bypass an embedded file.
            if !standard {
                guard simpleNames?.base != nil, has(root, "Widths"),
                      let descriptorForSimple,
                      !has(descriptorForSimple, "FontName") || name(descriptorForSimple, "FontName") == base
                else { throw PDFUnsupported("external simple font") }
            }
            switch simpleNames?.base {
            case "MacExpertEncoding": mappedOnly = true
            case "MacRomanEncoding": encoding = .macOSRoman
            case "WinAnsiEncoding": break
            case "StandardEncoding": standardEncoding = true
            case nil where base == "Symbol": symbolText = StandardSymbols.symbol
            case nil where base == "ZapfDingbats": symbolText = StandardSymbols.dingbats
            case nil: standardEncoding = true
            default: throw PDFUnsupported("Type1 encoding")
            }
            var candidates = [base]
            if standard && base == "ZapfDingbats" { candidates.append("ZapfDingbatsITC") }
            if subtype == "TrueType" {
                switch base.lowercased() {
                case "timesnewroman": candidates.append("TimesNewRomanPSMT")
                case "timesnewroman,bold": candidates.append("TimesNewRomanPS-BoldMT")
                case "timesnewroman,italic": candidates.append("TimesNewRomanPS-ItalicMT")
                case "timesnewroman,bolditalic": candidates.append("TimesNewRomanPS-BoldItalicMT")
                default: break
                }
            }
            let local = try HBSystemFonts.pdfFonts(postScriptNames: candidates)
            let matched = try require(candidates.compactMap { local.pdfFace(postScriptName: $0) }.first, "base font")
            if var table = symbolText, let overrides = simpleNames?.differences, !overrides.isEmpty {
                // Resolve glyph names against the unmodified table so swapped
                // names and duplicate assignments are order independent.
                var names = [String: String]()
                for text in table.values {
                    guard let scalar = text.unicodeScalars.first,
                          let id = try? local.embeddedGlyph(matched, scalar: scalar, index: 0),
                          let name = local.embeddedGlyphName(matched, index: id.value) else { continue }
                    names[name] = text
                }
                for (code, name) in overrides { table[code] = names[name] ?? SimpleGlyphNames.text(name) }
                symbolText = table
            }
            source = (local, matched)
            metrics = try local.face(matched).metrics
            darkened = nil
            darkFace = nil
            byteCount = 0
            if has(root, "Widths") {
                let first = try integer(root, "FirstChar")
                let values = try require(list(root, "Widths"))
                let count = resourceCount(values)
                guard (0...255).contains(first), (1...(256 - first)).contains(count) else { throw PDFUnsupported("simple widths") }
                if !standard, try (integer(root, "LastChar")) != first + count - 1 { throw PDFUnsupported("external widths") }
                for i in 0..<resourceCount(values) { widths[first + i] = try number(values, i) }
            } else {
                for code in 0...255 where code >= 32 || simpleNames?[code] != nil {
                    guard let scalar = decodedCharacter(code)?.unicodeScalars.first,
                        let advance = try? local.nominalPDFAdvance(matched, scalar: scalar) else { continue }
                    widths[code] = base.hasPrefix("Courier") ? 600 : (advance * 1000).rounded()
                }
            }
            return
        }
        let font: ResourceDict
        var symbolic = false
        var builtIn = false
        var namedEncoding = false
        if simple {
            font = root
            if subtype == "Type3" {
                guard has(root, "Encoding") else { throw PDFUnsupported("Type 3 encoding") }
                type3 = try Type3Font(root, page: page)
            }
            hasNamedOutlines = compact || type3 != nil
            if hasNamedOutlines || name(root, "Encoding") == "MacExpertEncoding"
                || subtype == "TrueType" && dict(root, "Encoding") != nil {
                simpleNames = try SimpleGlyphNames(root)
            }
            if subtype == "TrueType" {
                var flags = 0
                if let descriptor = descriptorForSimple {
                    resourceInteger(descriptor, "Flags", &flags)
                }
                symbolic = flags & 0x24 == 4
                builtIn = !has(root, "Encoding")
                namedEncoding = (simpleNames?.base ?? name(root, "Encoding")) != nil
            }
            switch simpleNames?.base ?? name(root, "Encoding") {
            case "StandardEncoding": standardEncoding = true
            case nil where compact: standardEncoding = true
            case nil where subtype == "TrueType" && (!has(root, "Encoding") || simpleNames != nil):
                mappedOnly = true
            case nil where simpleNames != nil: mappedOnly = true
            case "MacExpertEncoding": mappedOnly = true
            case "MacRomanEncoding": encoding = .macOSRoman
            case "WinAnsiEncoding": break
            default:
                guard mappedType1 else { throw PDFUnsupported("simple font encoding") }
                mappedOnly = true
            }
            let first = try integer(root, "FirstChar")
            let a = try require(list(root, "Widths"))
            guard (0...255).contains(first), (1...(256 - first)).contains(resourceCount(a)) else { throw PDFUnsupported("Widths") }
            for i in 0..<resourceCount(a) { widths[first + i] = try number(a, i) }
            if let type3 {
                guard try (integer(root, "LastChar")) == first + resourceCount(a) - 1 else {
                    throw PDFUnsupported("Type 3 widths")
                }
                source = nil
                darkened = nil
                darkFace = nil
                byteCount = widths.count * 40
                readingFace = ReadingFace(name(root, "Name"), descriptor: dict(root, "FontDescriptor"))
                metrics = try FontMetrics(unitsPerEm: 1000, ascent: max(0, type3.bounds.maxY),
                    descent: max(0, -type3.bounds.minY), leading: 0, capHeight: nil, xHeight: nil)
                return
            }
        } else {
            var descendant: ResourceDict?
            guard name(root, "Subtype") == "Type0",
                let a = list(root, "DescendantFonts"), resourceDictionary(a, 0, &descendant)
            else { throw PDFUnsupported("font subtype or CMap") }
            font = try require(descendant)
            switch name(root, "Encoding") {
            case "Identity-H": break
            case "Identity-V": verticalMetrics = try VerticalMetrics(font)
            default:
                let mapping: CIDEncoding
                if let key = name(root, "Encoding") {
                    mapping = try PredefinedCMap.encoding(key)
                } else {
                    let encoding = try require(stream(root, "Encoding"), "font encoding CMap")
                    mapping = try CIDEncoding(layers: CMapLayer.resolve(encoding))
                }
                cidEncoding = mapping
                if mapping.inherited, let info = dict(font, "CIDSystemInfo") {
                    func field(_ key: String) throws -> String {
                        let value = try require(string(info, key, limit: 256))
                        return value.utf8.map { String(format: "%02X", $0) }.joined()
                    }
                    systemInfo = try "<< /Registry <\(field("Registry"))> /Ordering <\(field("Ordering"))> /Supplement \(integer(info, "Supplement")) >>"
                }
                if mapping.vertical { verticalMetrics = try VerticalMetrics(font) }
            }
            cidCollection = cidEncoding?.collection
            if let info = dict(font, "CIDSystemInfo"), string(info, "Registry", limit: 256) == "Adobe",
               let ordering = string(info, "Ordering", limit: 256), PredefinedCMap.encodings.values.contains(ordering) {
                guard cidCollection == nil || cidCollection == ordering else { throw PDFUnsupported("CID collection mismatch") }
                cidCollection = ordering
            }
            var dw: Double = 1000
            if resourceNumber(font, "DW", &dw) { defaultWidth = dw }
            if let w = list(font, "W") {
                var i = 0
                var entries = 0
                while i < resourceCount(w) {
                    let start = try require(Int(exactly: number(w, i)))
                    i += 1
                    guard (0...65535).contains(start), i < resourceCount(w) else { throw PDFUnsupported("W") }
                    var array: ResourceList?
                    if resourceArray(w, i, &array), let array {
                        let count = resourceCount(array)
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
        readingFace = ReadingFace(name(root, "BaseFont"), descriptor: descriptor)
        func descriptorMetrics() throws -> FontMetrics {
            var ascent: Double = 0
            var descent: Double = 0
            resourceNumber(descriptor, "Ascent", &ascent)
            resourceNumber(descriptor, "Descent", &descent)
            return try FontMetrics(
                unitsPerEm: 1000, ascent: max(0, ascent / 1000), descent: max(0, -descent / 1000), leading: 0,
                capHeight: nil, xHeight: nil)
        }
        let mappingCost = (cidEncoding?.mappingCost ?? 0) + (verticalMetrics?.cost ?? 0)
        let hasEmbeddedFont = has(descriptor, "FontFile") || has(descriptor, "FontFile2") || has(descriptor, "FontFile3")
        if !metricsOnly, !hasEmbeddedFont, name(font, "Subtype") == "CIDFontType2", cidCollection == "GB1" {
            let candidates = Self.chineseSubstitutes(for: readingFace)
            if !candidates.isEmpty {
                let local = try HBSystemFonts.pdfFonts(postScriptNames: candidates)
                if let face = candidates.lazy.compactMap({ local.pdfFace(postScriptName: $0) }).first {
                    // The replacement's glyph IDs are unrelated to the original font.
                    // Resolve the Adobe CIDs through Unicode and use the PDF's W/DW advances.
                    substituteCIDs = try PredefinedCMap.unicode("GB1")
                    source = (local, face)
                    darkened = nil
                    darkFace = nil
                    byteCount = mappingCost
                    metrics = try local.face(face).metrics
                    return
                }
            }
        }
        let classic = mappedType1 && !compact && !metricsOnly && !has(root, "Encoding")
            ? stream(descriptor, "FontFile").flatMap { try? ClassicType1($0) } : nil
        if (mappedType1 && !compact && classic == nil) || (subtype == "TrueType" && metricsOnly) {
            source = nil
            darkened = nil
            darkFace = nil
            byteCount = mappingCost
            metrics = try descriptorMetrics()
            return
        }
        // Both CID descendants can describe OCR text without a usable face.
        // Keep the CMap, W/W2 and descriptor metrics. The interpreter rejects
        // painting and clipping with a metrics-only font.
        if !simple, let kind = name(font, "Subtype"), kind == "CIDFontType0" || kind == "CIDFontType2",
           stream(root, "ToUnicode") != nil || cidCollection != nil ||
           name(root, "ToUnicode").flatMap(UnicodeMap.collection(for:)) != nil,
           metricsOnly || !hasEmbeddedFont,
           !has(font, "CIDToGIDMap") || name(font, "CIDToGIDMap") == "Identity" || stream(font, "CIDToGIDMap") != nil {
            source = nil
            darkened = nil
            darkFace = nil
            byteCount = mappingCost
            metrics = try descriptorMetrics()
            return
        }
        let bytes: Data
        if let classic {
            bytes = classic.bytes
            builtInGlyphs = classic.glyphs
        } else if compact || name(font, "Subtype") == "CIDFontType0" {
            let file = try require(stream(descriptor, "FontFile3"), "embedded CFF")
            let fields = try require(resourceDictionary(file))
            let type = name(fields, "Subtype")
            guard type == "OpenType" || type == (simple ? "Type1C" : "CIDFontType0C") else {
                throw PDFUnsupported("CFF stream subtype")
            }
            let data = try decoded(file)
            let container = type == "OpenType" ? data : nil
            var cff = try container.map { try CIDFont.openType($0) } ?? CIDFont(data: data)
            if let container, cff.data.first == 2 {
                cff2 = true
                if simple { simpleCFF2 = container }
                else { indexedCount = cff.indexedCount }
                bytes = container
            } else {
                (bytes, cffIDs) = try cff.unpack(simple: simple, container: container)
                indexedCount = cff.indexedCount
                outlineTransform = cff.outlineTransform
                subfonts = cff.subfonts
                if simple, simpleNames?.base == nil, cff.encoding != 0 {
                    expertEncoding = cff.encoding == 1
                    if !expertEncoding { builtInGlyphs = try cff.customEncoding() }
                    mappedOnly = true
                }
            }
        } else {
            guard simple || name(font, "Subtype") == "CIDFontType2" else { throw PDFUnsupported("CID font format") }
            if let openType = stream(descriptor, "FontFile3"), let fields = resourceDictionary(openType),
               name(fields, "Subtype") == "OpenType" {
                bytes = try decoded(openType)
                if bytes.starts(with: "OTTO".utf8) {
                    var cff = try CIDFont.openType(bytes, indexed: true)
                    cff2 = cff.data.first == 2
                    if !simple { indexedCount = cff.indexedCount }
                    if simple, !cff2, !symbolic, namedEncoding {
                        // CID-keyed CFF can be read by index but cannot be
                        // rebound as a simple name-keyed Type1 font.
                        indexedSimpleCFF = (try? cff.unpack(simple: true, container: bytes)) != nil
                    }
                } else if !bytes.starts(with: [0, 1, 0, 0]) && !bytes.starts(with: "true".utf8) {
                    throw PDFUnsupported("OpenType without TrueType outlines")
                }
            } else {
                let file = try require(stream(descriptor, "FontFile2"), "embedded TrueType")
                bytes = try file.storedValue.trueTypeBytes()
            }
        }
        if !simple, cff2 || indexedCount != nil || name(font, "Subtype") == "CIDFontType2" {
            if let s = stream(font, "CIDToGIDMap") {
                let m = try decoded(s)
                guard m.count <= 131072, m.count % 2 == 0 else { throw PDFUnsupported("CIDToGIDMap length") }
                // A dense CID map already is a big-endian lookup table.
                cidMap = m
            } else if has(font, "CIDToGIDMap"), name(font, "CIDToGIDMap") != "Identity" {
                throw PDFUnsupported("CIDToGIDMap")
            }
        }
        if cff2 && !simple { compositeCFF2 = bytes }
        if indexedCount != nil {
            if cidMap == nil {
                repairIndexedDescendant = cff2 || name(font, "Subtype") == "CIDFontType2"
            } else if name(root, "Encoding") == "Identity-H", let info = dict(font, "CIDSystemInfo") {
                repairIndexedDescendant = string(info, "Registry", limit: 256) == "Adobe"
                    && string(info, "Ordering", limit: 256) == "Identity" && (try? integer(info, "Supplement")) == 0
            }
        }
        byteCount = bytes.count + (cidMap?.count ?? 0) + mappingCost + (subfonts?.byteCount ?? 0)
        let fonts = try HBFonts(files: [], embedded: [bytes])
        // CID CFF body fonts benefit from symmetric stem darkening.
        // Use a separate face so the original instance and PDF metrics stay intact.
        darkened = name(font, "Subtype") == "CIDFontType0" && indexedCount == nil
            ? try fonts.darkenedPDFOutlines(strength: 0.013) : nil
        darkFace = darkened?.fonts.first
        let face = try require(fonts.fonts.first, "embedded face")
        source = (fonts, face)
        #if os(macOS)
        readingFace.lookupScope = fonts.scope
        #endif
        let cmap = symbolic || builtIn ? try TrueTypeEncoding(bytes) : nil
        if builtIn && !symbolic && cmap == nil { throw PDFUnsupported("TrueType built-in encoding") }
        if cmap != nil || (symbolic && !namedEncoding) {
            // A symbolic TrueType face with a byte cmap selects glyphs by
            // code, even if a producer also supplied Encoding/Differences.
            if symbolic, cmap != nil {
                simpleNames = nil
                mappedOnly = true
            }
            // Use a single symbol block for the whole font. Only fall back
            // to the face's nominal map for existing symbolic subsets without
            // either PDF byte subtable. ToUnicode never selects outlines.
            // Prefer the block covering the most declared widths, but retain
            // out-of-range glyphs from that same block for MissingWidth.
            let codes = (0...255).filter { [simpleNames] in simpleNames?[$0] == nil }
            var bestCoverage = -1
            for base in cmap?.symbol == false ? [0] : [0, 0xf000, 0xf100, 0xf200] {
                var glyphs = [Int: UInt32]()
                var coverage = 0
                for code in codes {
                    if let cmap {
                        guard let gid = try cmap.glyph(base + code) else { continue }
                        glyphs[code] = gid
                    } else {
                        guard let scalar = Unicode.Scalar(base + code),
                              let glyph = try? fonts.embeddedGlyph(face, scalar: scalar, index: 0) else { continue }
                        glyphs[code] = glyph.value
                    }
                    if widths[code] != nil { coverage += 1 }
                }
                if coverage > bestCoverage || (coverage == bestCoverage && glyphs.count > builtInGlyphs.count) {
                    builtInGlyphs = glyphs
                    bestCoverage = coverage
                }
                if glyphs.count == codes.count { break }
            }
        }
        for (code, gid) in builtInGlyphs {
            builtInText[code] = fonts.embeddedGlyphName(face, index: gid).flatMap(SimpleGlyphNames.text)
        }
        if let native = try? fonts.face(face) {
            metrics = native.metrics
        } else {
            // A bare CID CFF stream has no hhea. PDF descriptor metrics are in thousandths.
            metrics = try descriptorMetrics()
        }
    }

    // Check every declared slot, including unused Differences. A glyph
    // name can point at a different outline than the nominal Unicode cmap.
    // Batch lookup resolves IDs without materializing any extra paths.
    func canBindAsType1() -> Bool {
        guard indexedSimpleCFF, let (fonts, face) = source else { return false }
        let batch = OutlineBatch(self, darken: false)
        let codes = Set(widths.keys).union(simpleNames?.differences.keys.map { $0 } ?? [])
        for code in codes {
            guard let label = simpleNames?[code] ?? decodedCharacter(code).flatMap(SimpleGlyphNames.glyph),
                  let named = try? fonts.embeddedGlyph(face, name: label), named.value != 0,
                  let indexed = try? glyph(code, darken: false, batch: batch).0, indexed == named else { return false }
        }
        return true
    }

    func glyph(_ code: Int, darken: Bool, batch: OutlineBatch?, cache: Bool = true) throws -> (GlyphID, [PathElement2D]?) {
        let code = try cidEncoding.map { try require($0.cid(code), "unmapped CMap code") } ?? code
        // Cache outlines by resolved CID, independently of source code length.
        let key = darken ? code | (1 << 16) : code
        if let result = outlines[key] { return result }
        if let batch, let slot = batch.slots[key] {
            batch.entries[slot].uses += 1
            return (batch.entries[slot].glyph, nil)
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
        if let indexedCount, index >= indexedCount { throw PDFUnsupported("CFF glyph index") }
        let (fonts, face) = try require(self.source, "missing glyph outlines")
        let glyph: GlyphID
        if let substituteCIDs {
            let scalar: Unicode.Scalar?
            if code == 0 {
                scalar = nil
            } else if let text = substituteCIDs[code], text.unicodeScalars.count == 1,
                      let mapped = text.unicodeScalars.first {
                // GBK's single-byte space maps to U+2002. System fonts may
                // omit that glyph, but the PDF already supplies its advance.
                scalar = mapped.properties.isWhitespace ? " " : mapped
            } else {
                throw PDFUnsupported("unmapped substitute CID")
            }
            do {
                glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: 0)
            } catch {
                throw PDFUnsupported("missing substitute glyph U+\(String(scalar?.value ?? 0, radix: 16))")
            }
        } else if let gid = builtInGlyphs[code], simpleNames?[code] == nil {
            glyph = try fonts.embeddedGlyph(face, scalar: nil, index: gid)
        } else if hasNamedOutlines, let simpleNames {
            let label = simpleNames[code] ?? (expertEncoding ? CFFExpert.names[code]
                : decodedCharacter(code).flatMap(SimpleGlyphNames.glyph))
            if let label, let named = try? fonts.embeddedGlyph(face, name: label) {
                glyph = named
            } else if cff2, let text = decodedCharacter(code), text.unicodeScalars.count == 1,
                      let scalar = text.unicodeScalars.first {
                // A format 3 post table carries no glyph names.
                glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: 0)
            } else {
                throw PDFUnsupported("CFF glyph name")
            }
        } else if let label = simpleNames?[code] {
            // TrueType subsets can omit post names. Resolve standard names
            // through the Unicode cmap, never through the PDF ToUnicode map.
            // An alternate or ligature can have a different outline from its
            // decoded text. Prefer its exact post name when available.
            if simpleNames?.base == "MacExpertEncoding" || label.contains(".") || label.contains("_"),
               let named = try? fonts.embeddedGlyph(face, name: label) {
                glyph = named
            } else if !label.prefix(while: { $0 != "." }).contains("_"),
                      let text = decodedCharacter(code), text.unicodeScalars.count == 1,
                      let scalar = text.unicodeScalars.first,
                      let mapped = try? fonts.embeddedGlyph(face, scalar: scalar, index: 0) {
                glyph = mapped
            } else {
                glyph = try fonts.embeddedGlyph(face, name: label)
            }
        } else {
            let scalar = simple ? try require(decodedCharacter(code)?.unicodeScalars.first, "encoding") : nil
            glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: UInt32(index))
        }
        if let batch {
            batch.slots[key] = batch.entries.count
            batch.entries.append(.init(key: key, glyph: glyph))
            return (glyph, nil)
        }
        let source = darken ? try require(darkened) : fonts
        let id = darken ? try require(darkFace) : face
        guard let outline = try source.outline(glyph, in: id) else { return (glyph, nil) }
        if cache { store(key, glyph, outline) }
        return (glyph, outline)
    }

    func store(_ key: Int, _ glyph: GlyphID, _ outline: [PathElement2D]) {
        let cost = outline.capacity * MemoryLayout<PathElement2D>.stride + 64
        // A fitted page can fill the cache with paths before the first zoom.
        // Leave room for cheap rejection of offscreen CIDs at later scales.
        // The reservation shrinks as bounds enter the same 1 MiB budget.
        let reserve = simple || subfonts != nil || type3 != nil ? 0
            : max(0, 4096 - windowBounds.count) * Self.windowBoundCost
        if outlineBytes + cost <= (1 << 20) - reserve, outlines[key] == nil {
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

    func resolve(into paths: inout [GlyphID: [PathElement2D]], bitmaps: inout Set<GlyphID>,
                 segments: inout Int) throws {
        // Avoid repeated growth of the page dictionary on the first pass.
        // Bound speculative capacity for runs containing aliases or strikes.
        paths.reserveCapacity(paths.count + min(entries.count, 2048))
        try visit { entry, outline, _ in
            guard let outline else {
                bitmaps.insert(entry.glyph)
                return
            }
            segments += outline.count * entry.uses
            guard segments <= 1_500_000 else { throw PDFUnsupported("outline budget") }
            paths[entry.glyph] = outline
            font.store(entry.key, entry.glyph, outline)
        }
    }

    fileprivate func visit(parallel: Bool = true, boundsFirst: Bool = false,
                           _ body: (Entry, [PathElement2D]?, Rect2D?) throws -> Void) throws {
        guard !entries.isEmpty else { return }
        let (fonts, original) = try require(font.source, "missing glyph outlines")
        let source = darken ? try require(font.darkened) : fonts
        let face = darken ? try require(font.darkFace) : original
        let bounds = boundsFirst ? font.boundsReader(darken: darken) : nil
        typealias Sample = (path: [PathElement2D]?, bounds: Rect2D?)
        @Sendable func read(_ glyph: GlyphID) throws -> Sample {
            if let box = bounds?(glyph) {
                return (nil, Rect2D(x: box.origin.x, y: box.origin.y,
                                    width: box.size.width, height: box.size.height))
            }
            return (try source.outline(glyph, in: face), nil)
        }
        if !parallel {
            try Task.checkCancellation()
            for entry in entries {
                let sample = try read(entry.glyph)
                try body(entry, sample.path, sample.bounds)
            }
            return
        }
        let jobs = entries
        typealias Chunk = Result<[Sample], Error>
        for start in stride(from: 0, to: jobs.count, by: 256) {
            try Task.checkCancellation()
            let count = min(256, jobs.count - start)
            // Complex CID outlines vary in cost. Give workers smaller
            // contiguous ranges while keeping the same 256-sample bound.
            let lanes = min(boundsFirst ? 8 : 16, max(1, count / 12))
            let chunks = OSAllocatedUnfairLock(initialState: [Int: Chunk]())
            DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                let lo = start + lane * count / lanes
                let hi = start + (lane + 1) * count / lanes
                let result = Chunk {
                    try jobs[lo..<hi].map { try read($0.glyph) }
                }
                chunks.withLock { $0[lane] = result }
            }
            let results = chunks.withLock { $0 }
            var index = start
            for lane in 0..<lanes {
                for outline in try require(results[lane]).get() {
                    let entry = jobs[index]
                    index += 1
                    try body(entry, outline.path, outline.bounds)
                }
            }
        }
    }
}

/// Short lookahead on a single Tj/TJ byte string. Only resolved visible
/// outlines enter the page cache. Neither the text cursor nor advances are
/// touched here. Subfont transforms and bitmap glyphs use the normal path.
final class WindowCID {
    private let batch: OutlineBatch
    private var pending = [Int: (GlyphID, [PathElement2D]?)]()
    private var estimates = [Int: Rect2D]()

    init(_ font: PageFont, darken: Bool) {
        batch = OutlineBatch(font, darken: darken)
    }

    private func key(_ code: Int) throws -> Int {
        let cid = try batch.font.cidEncoding.map { try require($0.cid(code), "unmapped CMap code") } ?? code
        return batch.darken ? cid | (1 << 16) : cid
    }

    private func prefetch(_ code: Int, bytes: [UInt8], after offset: Int) throws {
        let font = batch.font
        pending.removeAll(keepingCapacity: true)
        estimates.removeAll(keepingCapacity: true)
        batch.slots.removeAll(keepingCapacity: true)
        batch.entries.removeAll(keepingCapacity: true)
        var i = offset
        var next = code
        for index in 0..<64 {
            if index != 0 {
                if i == bytes.count { break }
                next = try font.nextCode(bytes, at: &i)
            }
            let k = try key(next)
            if font.windowBounds[k] == nil && font.outlines[k] == nil {
                _ = try font.glyph(next, darken: batch.darken, batch: batch)
            }
        }
        #if os(iOS)
        // Short strings require a barrier per row. On iOS keep these small
        // batches on the caller; whole-page batches still run in parallel.
        let parallel = false
        #else
        let parallel = true
        #endif
        try batch.visit(parallel: parallel, boundsFirst: true) { entry, path, box in
            if let box { estimates[entry.key] = box }
            else { pending[entry.key] = (entry.glyph, path) }
        }
    }

    func lookup(_ code: Int, bytes: [UInt8], after offset: Int, transform: Affine2D,
                window: Rect2D) throws -> (GlyphID, [PathElement2D]?)? {
        let font = batch.font
        let k = try key(code)
        if let box = font.windowBounds[k] {
            guard box.applying(transform).intersects(window) else { return nil }
            if let cached = font.outlines[k] { return cached }
        } else if estimates[k] == nil && pending[k] == nil && font.outlines[k] == nil {
            try prefetch(code, bytes: bytes, after: offset)
        }
        let result: (GlyphID, [PathElement2D]?)
        if let cached = font.outlines[k] ?? pending[k] {
            result = cached
        } else {
            if let box = estimates[k], font.windowBounds[k] == nil,
               !box.applying(transform).intersects(window) {
                font.windowExtentRejects += 1
                remember(box, for: k)
                return nil
            }
            // A conservative hit must still pass the original control-point test.
            result = try font.glyph(code, darken: batch.darken, batch: nil, cache: false)
        }
        guard let path = result.1, !path.isEmpty else { return result }
        let box = Self.controlBounds(path)
        remember(box, for: k)
        guard box.applying(transform).intersects(window) else { return nil }
        font.store(k, result.0, path)
        return result
    }

    private func remember(_ box: Rect2D, for key: Int) {
        let font = batch.font
        if font.windowBounds[key] == nil {
            guard font.outlineBytes + PageFont.windowBoundCost <= 1 << 20 else { return }
            font.outlineBytes += PageFont.windowBoundCost
        }
        font.windowBounds[key] = box
    }

    private static func controlBounds(_ path: [PathElement2D]) -> Rect2D {
        var x0 = Double.infinity, y0 = Double.infinity
        var x1 = -Double.infinity, y1 = -Double.infinity
        func add(_ p: Point2D) {
            x0 = min(x0, p.x)
            x1 = max(x1, p.x)
            y0 = min(y0, p.y)
            y1 = max(y1, p.y)
        }
        for element in path {
            switch element {
            case .move(let p), .line(let p): add(p)
            case .quad(let a, let b): add(a); add(b)
            case .cubic(let a, let b, let c): add(a); add(b); add(c)
            case .close: break
            }
        }
        return Rect2D(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

/// Scope cached fonts to the source revision and keep each backing page alive.
@_spi(PDFRendering) public final class PageFontCache {
    private var entries = [ResourceDict: (PageFont, ResourcePage)]()
    private var recency = [ResourceDict]()
    private var bytes = 0
    public init() {}

    #if os(macOS)
    // Keep only an identity on reading runs. Never pin font data in search results.
    func lookupFace(_ scope: SIMD2<UInt64>) -> (Data, Double)? {
        guard let entry = entries.values.first(where: { $0.0.readingFace.lookupScope == scope })?.0,
              let src = entry.source, let file = src.fonts.fontFile(src.face) else { return nil }
        let ascent = entry.metrics.ascent > 0 ? entry.metrics.ascent : 0.8
        let descent = entry.metrics.descent > 0 ? entry.metrics.descent : 0.2
        return (file.data, ascent / (ascent + descent))
    }
    #endif

    func load(_ d: ResourceDict, page: ResourcePage) throws -> PageFont {
        if let entry = entries[d] {
            recency.removeAll { $0 == d }
            recency.append(d)
            return entry.0
        }
        let entry: PageFont
        do {
            entry = try PageFont(d, page: page)
        } catch {
            // An unsupported embedded outline must not hide a valid OCR layer.
            // A metrics-only face still rejects every visible drawing operation.
            try Task.checkCancellation()
            switch name(d, "Subtype") {
            case "TrueType":
                guard stream(d, "ToUnicode") != nil, has(d, "Widths"), dict(d, "FontDescriptor") != nil
                else { throw error }
            case "Type1":
                guard stream(d, "ToUnicode") != nil, has(d, "Widths"),
                      let descriptor = dict(d, "FontDescriptor"),
                      stream(descriptor, "FontFile3") != nil else { throw error }
            case "Type0":
                var descendant: ResourceDict?
                guard let list = list(d, "DescendantFonts"), resourceDictionary(list, 0, &descendant),
                      let descendant, let descriptor = dict(descendant, "FontDescriptor"),
                      stream(descriptor, "FontFile2") != nil || stream(descriptor, "FontFile3") != nil,
                      stream(d, "ToUnicode") != nil || name(d, "ToUnicode").flatMap(UnicodeMap.collection(for:)) != nil
                else { throw error }
            default: throw error
            }
            entry = try PageFont(d, page: page, metricsOnly: true)
        }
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
    struct BitmapFace: Sendable {
        let source: (fonts: HBFonts, face: FontID)
        var glyphs: Set<GlyphID>
    }
    var strikes = [FontID: BitmapFace]()
    var fonts: Set<FontID> { Set(faces.keys) }
    func face(_ id: FontID) throws -> FontFace { try require(faces[id], "PDF face") }
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        if strikes[font]?.glyphs.contains(glyph) == true { return nil }
        return try require(paths[font]?[glyph], "PDF glyph")
    }
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        guard let strike = strikes[font], strike.glyphs.contains(glyph) else {
            throw PDFUnsupported("missing PDF bitmap glyph")
        }
        return try strike.source.fonts.bitmap(glyph, in: strike.source.face, pixelsPerEm: pixelsPerEm)
    }
}
