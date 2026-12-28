// ExpertEncoding code/name pairs adapted from the vendored HarfBuzz
// hb-ot-cff1-table.cc and hb-ot-cff1-std-str.hh. Text is a fallback for
// PDFs without ToUnicode and never determines which glyph is drawn.
/*
 * Copyright © 2018 Adobe Inc.
 * Copyright © 2019  Adobe, Inc.
 *
 *  This is part of HarfBuzz, a text shaping library.
 *
 * Permission is hereby granted, without written agreement and without
 * license or royalty fees, to use, copy, modify, and distribute this
 * software and its documentation for any purpose, provided that the
 * above copyright notice and the following two paragraphs appear in
 * all copies of this software.
 *
 * IN NO EVENT SHALL THE COPYRIGHT HOLDER BE LIABLE TO ANY PARTY FOR
 * DIRECT, INDIRECT, SPECIAL, INCIDENTAL, OR CONSEQUENTIAL DAMAGES
 * ARISING OUT OF THE USE OF THIS SOFTWARE AND ITS DOCUMENTATION, EVEN
 * IF THE COPYRIGHT HOLDER HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH
 * DAMAGE.
 *
 * THE COPYRIGHT HOLDER SPECIFICALLY DISCLAIMS ANY WARRANTIES, INCLUDING,
 * BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND
 * FITNESS FOR A PARTICULAR PURPOSE.  THE SOFTWARE PROVIDED HEREUNDER IS
 * ON AN "AS IS" BASIS, AND THE COPYRIGHT HOLDER HAS NO OBLIGATION TO
 * PROVIDE MAINTENANCE, SUPPORT, UPDATES, ENHANCEMENTS, OR MODIFICATIONS.
 *
 * Adobe Author(s): Michiharu Ariza
 */

enum CFFExpert {
    static let names: [Int: String] = {
        var result = [Int: String]()
        for (first, labels, _) in groups {
            for (offset, label) in labels.split(separator: " ").enumerated() {
                result[first + offset] = String(label)
            }
        }
        return result
    }()

    static let text: [String: String] = {
        var result = [String: String]()
        for (_, labels, characters) in groups {
            for (label, character) in zip(labels.split(separator: " "), characters) {
                result[String(label)] = String(character)
            }
        }
        // No single Unicode scalar represents the rupiah abbreviation.
        result["rupiah"] = "Rp"
        return result
    }()

    private static let groups: [(Int, String, String)] = [
        (32, "space exclamsmall Hungarumlautsmall", " !˝"),
        (36, "dollaroldstyle dollarsuperior ampersandsmall Acutesmall", "$$&´"),
        (40, "parenleftsuperior parenrightsuperior twodotenleader onedotenleader comma hyphen period fraction", "⁽⁾‥․,-.⁄"),
        (48, "zerooldstyle oneoldstyle twooldstyle threeoldstyle fouroldstyle fiveoldstyle sixoldstyle sevenoldstyle eightoldstyle nineoldstyle", "0123456789"),
        (58, "colon semicolon commasuperior threequartersemdash periodsuperior questionsmall", ":;,—.?"),
        (65, "asuperior bsuperior centsuperior dsuperior esuperior", "ᵃᵇ¢ᵈᵉ"),
        (73, "isuperior", "ⁱ"),
        (76, "lsuperior msuperior nsuperior osuperior", "ˡᵐⁿᵒ"),
        (82, "rsuperior ssuperior tsuperior", "ʳˢᵗ"),
        (86, "ff fi fl ffi ffl parenleftinferior", "ﬀﬁﬂﬃﬄ₍"),
        (93, "parenrightinferior Circumflexsmall hyphensuperior", "₎ˆ⁻"),
        (96, "Gravesmall Asmall Bsmall Csmall Dsmall Esmall Fsmall Gsmall", "`ABCDEFG"),
        (104, "Hsmall Ismall Jsmall Ksmall Lsmall Msmall Nsmall Osmall", "HIJKLMNO"),
        (112, "Psmall Qsmall Rsmall Ssmall Tsmall Usmall Vsmall Wsmall", "PQRSTUVW"),
        (120, "Xsmall Ysmall Zsmall colonmonetary onefitted", "XYZ₡1"),
        (125, "rupiah", ""),
        (126, "Tildesmall", "˜"),
        (161, "exclamdownsmall centoldstyle Lslashsmall", "¡¢Ł"),
        (166, "Scaronsmall Zcaronsmall Dieresissmall Brevesmall Caronsmall", "ŠŽ¨˘ˇ"),
        (172, "Dotaccentsmall", "˙"),
        (175, "Macronsmall", "¯"),
        (178, "figuredash hypheninferior", "‒₋"),
        (182, "Ogoneksmall Ringsmall Cedillasmall", "˛˚¸"),
        (188, "onequarter onehalf threequarters questiondownsmall", "¼½¾¿"),
        (192, "oneeighth threeeighths fiveeighths seveneighths onethird twothirds", "⅛⅜⅝⅞⅓⅔"),
        (200, "zerosuperior onesuperior twosuperior threesuperior foursuperior fivesuperior sixsuperior sevensuperior eightsuperior ninesuperior", "⁰¹²³⁴⁵⁶⁷⁸⁹"),
        (210, "zeroinferior oneinferior twoinferior threeinferior fourinferior fiveinferior sixinferior seveninferior eightinferior nineinferior", "₀₁₂₃₄₅₆₇₈₉"),
        (220, "centinferior dollarinferior periodinferior commainferior", "¢$.,"),
        (224, "Agravesmall Aacutesmall Acircumflexsmall Atildesmall Adieresissmall Aringsmall AEsmall Ccedillasmall", "ÀÁÂÃÄÅÆÇ"),
        (232, "Egravesmall Eacutesmall Ecircumflexsmall Edieresissmall Igravesmall Iacutesmall Icircumflexsmall Idieresissmall", "ÈÉÊËÌÍÎÏ"),
        (240, "Ethsmall Ntildesmall Ogravesmall Oacutesmall Ocircumflexsmall Otildesmall Odieresissmall OEsmall", "ÐÑÒÓÔÕÖŒ"),
        (248, "Oslashsmall Ugravesmall Uacutesmall Ucircumflexsmall Udieresissmall Yacutesmall Thornsmall Ydieresissmall", "ØÙÚÛÜÝÞŸ"),
    ]
}
