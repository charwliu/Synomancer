import CoreGraphics
import Foundation

/// PDF Differences refer to PostScript glyph names, not Unicode or glyph indices.
/// Keep the extraction mapping independent from the outline selected by name.
struct SimpleGlyphNames {
    var differences = [Int: String]()
    let base: String?

    subscript(code: Int) -> String? {
        differences[code] ?? (base == "MacExpertEncoding" ? CFFExpert.macNames[code] : nil)
    }

    init(_ font: Dict) throws {
        let encoding = dict(font, "Encoding")
        base = encoding.flatMap { name($0, "BaseEncoding") } ?? name(font, "Encoding")
        if let base, !["StandardEncoding", "WinAnsiEncoding", "MacRomanEncoding", "MacExpertEncoding"].contains(base) {
            throw PDFUnsupported("simple font encoding")
        }
        guard let encoding else {
            guard base != nil || !has(font, "Encoding") else { throw PDFUnsupported("simple font encoding value") }
            return
        }
        guard !has(encoding, "BaseEncoding") || base != nil else { throw PDFUnsupported("simple font base encoding") }
        guard has(encoding, "Differences") else { return }
        let items = try require(list(encoding, "Differences"))
        guard CGPDFArrayGetCount(items) <= 512 else { throw PDFUnsupported("simple font Differences size") }
        var code = -1
        for i in 0..<CGPDFArrayGetCount(items) {
            var number = 0
            var raw: UnsafePointer<CChar>?
            if CGPDFArrayGetInteger(items, i, &number) {
                guard (0...255).contains(number) else { throw PDFUnsupported("simple font Differences code") }
                code = number
            } else {
                guard (0...255).contains(code), differences[code] == nil,
                      CGPDFArrayGetName(items, i, &raw), let raw, strlen(raw) <= 255 else {
                    throw PDFUnsupported("simple font Differences name")
                }
                differences[code] = String(cString: raw)
                code += 1
            }
        }
    }

    private static let pairs: [(String, String)] = {
        let characters = """
        \u{20}!"#$%&'()*+,-./0123456789:;<=>?@[\u{5C}]^_\u{60}{|}~\
        ¡¢£¤¥¦§¨©ª«¬®¯°±²³´µ¶·¸¹º»¼½¾¿\
        ÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏÐÑÒÓÔÕÖ×ØÙÚÛÜÝÞß\
        àáâãäåæçèéêëìíîïðñòóôõö÷øùúûüýþÿ\
        €‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸﬁﬂıŁł⁄˘˙˚˝˛ˇ
        """
        let names = """
        space exclam quotedbl numbersign dollar percent ampersand quotesingle parenleft parenright asterisk plus comma hyphen period slash
        zero one two three four five six seven eight nine colon semicolon less equal greater question at
        bracketleft backslash bracketright asciicircum underscore grave braceleft bar braceright asciitilde
        exclamdown cent sterling currency yen brokenbar section dieresis copyright ordfeminine guillemotleft logicalnot registered macron
        degree plusminus twosuperior threesuperior acute mu paragraph periodcentered cedilla onesuperior ordmasculine guillemotright onequarter onehalf threequarters questiondown
        Agrave Aacute Acircumflex Atilde Adieresis Aring AE Ccedilla Egrave Eacute Ecircumflex Edieresis Igrave Iacute Icircumflex Idieresis
        Eth Ntilde Ograve Oacute Ocircumflex Otilde Odieresis multiply Oslash Ugrave Uacute Ucircumflex Udieresis Yacute Thorn germandbls
        agrave aacute acircumflex atilde adieresis aring ae ccedilla egrave eacute ecircumflex edieresis igrave iacute icircumflex idieresis
        eth ntilde ograve oacute ocircumflex otilde odieresis divide oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis
        Euro quotesinglbase florin quotedblbase ellipsis dagger daggerdbl circumflex perthousand Scaron guilsinglleft OE Zcaron
        quoteleft quoteright quotedblleft quotedblright bullet endash emdash tilde trademark scaron guilsinglright oe zcaron Ydieresis
        fi fl dotlessi Lslash lslash fraction breve dotaccent ring hungarumlaut ogonek caron
        """.split(whereSeparator: \.isWhitespace)
        return zip(characters, names).map { (String($0), String($1)) }
    }()

    private static let byText = Dictionary(uniqueKeysWithValues: pairs)
    private static let byName = Dictionary(uniqueKeysWithValues: pairs.map { ($1, $0) })

    static func glyph(_ text: String) -> String? {
        if text.count == 1, text.first?.isASCII == true, text.first?.isLetter == true { return text }
        if text == "\u{A0}" { return "space" }
        if text == "\u{AD}" { return "hyphen" }
        return byText[text]
    }

    // Adobe Glyph List 2.0 is bundled with PDFCore. Keep the reader's
    // existing expert digit/small-cap semantics ahead of AGL private codes.
    static let adobe: [String: String] = {
        guard let url = Bundle.module.url(forResource: "glyphlist", withExtension: "txt", subdirectory: "CMaps"),
              let data = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var table = [String: String]()
        for line in data.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let pair = line.split(separator: ";")
            guard pair.count == 2 else { return [:] }
            var text = ""
            for hex in pair[1].split(separator: " ") {
                guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else { return [:] }
                text.unicodeScalars.append(scalar)
            }
            table[String(pair[0])] = text
        }
        return table
    }()

    private static func component(_ name: String) -> String? {
        if name.count == 1, name.first?.isASCII == true, name.first?.isLetter == true { return name }
        if let text = byName[name] ?? CFFExpert.text[name] ?? adobe[name] { return text }
        let grouped = name.hasPrefix("uni")
        guard grouped || name.hasPrefix("u") else { return nil }
        var digits = name.utf8.dropFirst(grouped ? 3 : 1)
        // Preserve existing support for lowercase hex in single uniXXXX names.
        guard !digits.isEmpty, grouped ? digits.count.isMultiple(of: 4) : (4...6).contains(digits.count),
              digits.allSatisfy({ (48...57).contains($0) || (65...70).contains($0)
                  || (grouped && digits.count == 4 && (97...102).contains($0)) }) else { return nil }
        var text = ""
        while !digits.isEmpty {
            let hex = digits.prefix(grouped ? 4 : digits.count)
            guard let value = UInt32(String(decoding: hex, as: UTF8.self), radix: 16),
                  let scalar = Unicode.Scalar(value) else { return nil }
            text.unicodeScalars.append(scalar)
            digits = digits.dropFirst(hex.count)
        }
        return text
    }

    static func text(_ name: String) -> String? {
        guard !name.isEmpty, name.utf8.count <= 255 else { return nil }
        if !name.contains("."), !name.contains("_") { return component(name) }
        let base = name.prefix { $0 != "." }
        let result = base.split(separator: "_").compactMap { component(String($0)) }.joined()
        return result.isEmpty ? nil : result
    }
}

/// The two symbolic Standard 14 faces have their own byte encodings.
/// Use scalar positions, including the private-use pieces of large operators.
enum StandardSymbols {
    private static func table(_ rows: [(Int, String)]) -> [Int: String] {
        var result = [Int: String]()
        for (start, row) in rows {
            for (offset, scalar) in row.unicodeScalars.enumerated() {
                result[start + offset] = String(scalar)
            }
        }
        return result
    }

    static let symbol = table([
        (0x20, " !∀#∃%&∍()∗+,−./"), (0x30, "0123456789:;<=>?"),
        (0x40, "≅ΑΒΧΔΕΦΓΗΙϑΚΛΜΝΟ"), (0x50, "ΠΘΡΣΤΥςΩΞΨΖ[∴]⊥_"),
        (0x60, "\u{F8E5}αβχδεφγηιϕκλμνο"), (0x70, "πθρστυϖωξψζ{|}∼"),
        (0xA0, "€ϒ′≤⁄∞ƒ♣♦♥♠↔←↑→↓"), (0xB0, "°±″≥×∝∂•÷≠≡≈…\u{F8E6}\u{F8E7}↵"),
        (0xC0, "ℵℑℜ℘⊗⊕∅∩∪⊃⊇⊄⊂⊆∈∉"), (0xD0, "∠∇\u{F8E8}\u{F8E9}\u{F8EA}∏√⋅¬∧∨⇔⇐⇑⇒⇓"),
        (0xE0, "◊〈®©™∑\u{F8EB}\u{F8EC}\u{F8ED}\u{F8EE}\u{F8EF}\u{F8F0}\u{F8F1}\u{F8F2}\u{F8F3}\u{F8F4}"),
        (0xF1, "〉∫⌠\u{F8F5}⌡\u{F8F6}\u{F8F7}\u{F8F8}\u{F8F9}\u{F8FA}\u{F8FB}\u{F8FC}\u{F8FD}\u{F8FE}")
    ])

    static let dingbats = table([
        (0x20, " ✁✂✃✄☎✆✇✈✉☛☞✌✍✎✏"), (0x30, "✐✑✒✓✔✕✖✗✘✙✚✛✜✝✞✟"),
        (0x40, "✠✡✢✣✤✥✦✧★✩✪✫✬✭✮✯"), (0x50, "✰✱✲✳✴✵✶✷✸✹✺✻✼✽✾✿"),
        (0x60, "❀❁❂❃❄❅❆❇❈❉❊❋●❍■❏"), (0x70, "❐❑❒▲▼◆❖◗❘❙❚❛❜❝❞"),
        (0x80, "❨❩❪❫〈〉❮❯❰❱〔〕❴❵"), (0xA1, "❡❢❣❤❥❦❧♣♦♥♠①②③④"),
        (0xB0, "⑤⑥⑦⑧⑨⑩❶❷❸❹❺❻❼❽❾❿"), (0xC0, "➀➁➂➃➄➅➆➇➈➉➊➋➌➍➎➏"),
        (0xD0, "➐➑➒➓➔→↔↕➘➙➚➛➜➝➞➟"), (0xE0, "➠➡➢➣➤➥➦➧➨➩➪➫➬➭➮➯"),
        (0xF1, "➱➲➳➴➵➶➷➸➹➺➻➼➽➾")
    ])
}
