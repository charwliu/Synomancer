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

    static func text(_ name: String) -> String? {
        if name.count == 1, name.first?.isASCII == true, name.first?.isLetter == true { return name }
        if let text = byName[name] ?? CFFExpert.text[name] { return text }
        if name.hasPrefix("uni"), name.utf8.count == 7, let value = UInt32(name.dropFirst(3), radix: 16),
           let scalar = Unicode.Scalar(value) { return String(scalar) }
        return nil
    }
}
