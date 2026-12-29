import CoreGraphics
import Foundation
import PDFObjectStore
import PDFCatalogCore

public struct PDFBodyRun: Identifiable, Sendable {
    public let id: Int
    public let text: String
    public let bounds: CGRect
    fileprivate let page: Int
    fileprivate let revision: UUID
}

/// Both quote operators advance the line before showing their string.
/// Preserve the original numeric operands, including their full precision.
struct QuotedText {
    let stringStart: Int
    let spacing: (word: Range<Int>, character: Range<Int>)?

    func appendState(to output: inout Data, source: Data) {
        if let spacing {
            output.append(source[spacing.word])
            output.append(contentsOf: " Tw ".utf8)
            output.append(source[spacing.character])
            output.append(contentsOf: " Tc".utf8)
        }
        output.append(contentsOf: "\nT*\n".utf8)
    }
}

/// Only top-level text operators can be changed. A Form may be shared
/// by other pages and ActualText overrides the meaning of the glyphs.
final class CorrectionIndex {
    struct Image {
        let bytes: Range<Int>
        let matrix: CGAffineTransform
    }
    var images = [Image]()

    struct Run {
        let bytes: Range<Int>
        let start: Int
        let quote: QuotedText?
        let mirrored: Bool
        let resource: FontResource
        let font: PageFont
        let operand: Operand
        let codes: [Int]
        let characters: [Character]
        let size, spacing, word, horizontal: CGFloat
    }
    // A large face may be evicted and reloaded under another alias.
    // Skip optional CFF declaration repairs for the whole page if any
    // affected font uses bytes outside its declared width range.
    var allowsCFFRepair = true
    var runs = [Run]()
    var source = Data()

    func record(_ operand: Operand, resource: FontResource, font: PageFont, bytes: Range<Int>, start: Int,
                quote: QuotedText?, mirrored: Bool = false, size: CGFloat, spacing: CGFloat, word: CGFloat, horizontal: CGFloat) {
        let items: [Operand]
        if case .array(let parts) = operand { items = parts } else { items = [operand] }
        var codes = [Int]()
        var characters = [Character]()
        for item in items {
            if case .value = item { continue }
            guard case .bytes(let data) = item else { return }
            var i = 0
            while i < data.count {
                guard let code = try? font.nextCode(data, at: &i) else { return }
                guard codes.count < 1024, let text = font.text(code), text.unicodeScalars.count == 1,
                    let c = text.first, !c.isNewline else { return }
                codes.append(code)
                characters.append(c)
            }
        }
        guard !codes.isEmpty, String(characters).count == codes.count else { return }
        runs.append(.init(bytes: bytes, start: start, quote: quote, mirrored: mirrored, resource: resource, font: font, operand: operand, codes: codes, characters: characters,
                          size: size, spacing: spacing, word: word, horizontal: horizontal))
    }

    // A flattened map applies to all uses of the edited font. Keep the
    // original Tj/TJ bytes for adjacent runs, including comments and kerning.
    func rewriting(_ replacements: [Int: Data]) throws -> Data {
        let resources = Set(replacements.keys.map { runs[$0].resource })
        let fonts = Set(replacements.keys.map { ObjectIdentifier(runs[$0].font) })
        var content = Data()
        var cursor = 0
        for (id, run) in runs.enumerated() {
            if id.isMultiple(of: 256) { try Task.checkCancellation() }
            let replacement = replacements[id]
            if replacement == nil {
                guard !run.mirrored, resources.contains(run.resource) || fonts.contains(ObjectIdentifier(run.font)),
                      run.needsMirror(run.codes) else { continue }
            }
            content.append(source[cursor..<run.bytes.lowerBound])
            if let replacement {
                run.quote?.appendState(to: &content, source: source)
                content.append(replacement)
            } else {
                content.append(contentsOf: run.mirrorStart(String(run.characters)).utf8)
                content.append(source[run.bytes])
                content.append(contentsOf: "\nEMC\n".utf8)
            }
            cursor = run.bytes.upperBound
            guard content.count <= 32 << 20 else { throw PDFUnsupported("content budget") }
        }
        content.append(source[cursor...])
        return content
    }

    func alphabet(_ run: Run) -> ([Character: Int], Set<Character>) {
        let font = run.font
        var reverse = [Character: Int]()
        var ambiguous = Set<Character>()
        for other in runs where other.font === font {
            for (c, code) in zip(other.characters, other.codes) {
                if let old = reverse.updateValue(code, forKey: c), old != code { ambiguous.insert(c) }
            }
        }
        if font.simple {
            for code in 32...255 where font.widths[code] != nil {
                if let text = font.text(code), let c = text.first, text.unicodeScalars.count == 1,
                    font.decodedCharacter(code) == text, reverse[c] == nil { reverse[c] = code }
            }
        } else if let unicode = font.unicode {
            // Collection tables can contain unused aliases. Prefer the codes
            // observed for this font, retaining any ambiguity between them.
            let observed = Set(reverse.keys)
            for (code, text) in unicode where code > 0 && text.unicodeScalars.count == 1 {
                guard let c = text.first, !observed.contains(c) else { continue }
                if let old = reverse.updateValue(code, forKey: c), old != code { ambiguous.insert(c) }
            }
        }
        return (reverse, ambiguous)
    }

    /// Preserve text advances, spacing and all TJ positioning adjustments.
    func fixedCommand(_ run: Run, with text: String, alphabet: ([Character: Int], Set<Character>)) throws -> Data {
        let chars = Array(text)
        guard chars.count == run.codes.count, text.unicodeScalars.count == chars.count else {
            throw PDFUnsupported("replacement must have the same character count")
        }
        let font = run.font
        let (reverse, ambiguous) = alphabet
        var encoded = [Int]()
        for (i, c) in chars.enumerated() {
            let old = run.codes[i]
            if c == run.characters[i] { encoded.append(old); continue }
            guard let new = reverse[c], !ambiguous.contains(c), font.isWordSpace(new) == font.isWordSpace(old),
                font.displacement(for: old) == font.displacement(for: new),
                font.canReplace(new)
            else { throw PDFUnsupported("unavailable or different-width glyph") }
            encoded.append(new)
        }
        var offset = 0
        func emit(_ item: Operand) throws -> String {
            if case .value(let value) = item { return try numberString(value) }
            guard case .bytes(let data) = item else { throw PDFUnsupported("text item") }
            var count = 0, i = 0
            while i < data.count {
                _ = try font.nextCode(data, at: &i)
                count += 1
            }
            defer { offset += count }
            return "<" + encoded[offset..<(offset + count)].map {
                font.encodedHex($0)
            }.joined() + ">"
        }
        let body: String
        if case .array(let items) = run.operand {
            body = try "[" + items.map(emit).joined(separator: " ") + "] TJ"
        } else {
            body = try emit(run.operand) + " Tj"
        }
        return Data(run.display(body, text: text, codes: encoded).utf8)
    }
}

extension PDFEditingDocument {
    func indexed(_ doc: CGPDFDocument, _ number: Int) throws -> (CorrectionIndex, [ReadingGlyph]) {
        guard doc.allowsCopying, (1...doc.numberOfPages).contains(number), let page = doc.page(at: number) else {
            throw PDFUnsupported("body page")
        }
        let index = CorrectionIndex()
        let engine = try PageProgram.interpret(page, PageGeometry(page), PageFontCache(), nil,
                                               reading: true, corrections: index)
        return (index, engine.records)
    }

    public func bodyRuns(page: Int) throws -> [PDFBodyRun] {
        let doc = try Self.open(data)
        let (index, glyphs) = try indexed(doc, page)
        return index.runs.enumerated().map { id, run in
            let range = run.start..<(run.start + run.codes.count)
            var box = CGRect.null
            for glyph in glyphs[range] {
                for point in glyph.quad.points { box = box.union(CGRect(origin: point, size: .zero)) }
            }
            return PDFBodyRun(id: id, text: String(run.characters), bounds: box, page: page, revision: revision)
        }
    }

    private func verifyProcedures(_ doc: CGPDFDocument, _ number: Int) throws {
        let page = try require(doc.page(at: number))
        _ = try PageProgram(page: page, geometry: PageGeometry(page), cache: PageFontCache(), annotations: .omitted)
    }

    public func correct(_ target: PDFBodyRun, text: String) throws {
        guard calculation == nil else { throw PDFUnsupported("calculated form") }
        guard target.revision == revision, text != target.text, text.utf8.count <= 4096 else {
            throw PDFUnsupported("unchanged or stale body text")
        }
        let store = try PDFObjectStore(data)
        let doc = try Self.open(data)
        let (index, before) = try indexed(doc, target.page)
        guard doc.numberOfPages == store.pages.count, index.runs.indices.contains(target.id) else {
            throw PDFUnsupported("body target")
        }
        let run = index.runs[target.id]
        let command = try index.fixedCommand(run, with: text, alphabet: index.alphabet(run))
        let content = try index.rewriting([target.id: command])
        let patch = try store.editedFontResources(target.page, repairCFF: index.allowsCFFRepair, runs: [run])
        let candidate = try store.replacingPageStream(target.page, content: content, patch: patch)
        let reopened = try Self.open(candidate)
        if run.font.type3 != nil { try verifyProcedures(reopened, target.page) }
        let (_, after) = try indexed(reopened, target.page)
        let expected = Array(text).map(String.init)
        guard try PDFObjectStore(candidate).pages == store.pages, reopened.numberOfPages == doc.numberOfPages,
            before.count == after.count else { throw PDFUnsupported("reopen corrected page") }
        for i in before.indices {
            let pos = i - run.start
            let value = expected.indices.contains(pos) ? expected[pos] : before[i].text
            let changedInk = value != before[i].text && run.font.type3?.glyphBounds == .zero
            guard after[i].text == value,
                  changedInk ? before[i].samePlacement(as: after[i]) : before[i].quad == after[i].quad else {
                throw PDFUnsupported("correction changed placement")
            }
        }
        try publish(candidate)
    }
}

private extension ReadingGlyph {
    // With no font-wide cell, d1 bounds describe the individual letter.
    // A fixed edit must still preserve the entire baseline and advance.
    func samePlacement(as other: ReadingGlyph) -> Bool {
        matrix == other.matrix && start == other.start && end == other.end && quad.visible == other.quad.visible
    }
}

extension CorrectionIndex.Run {
    func needsMirror(_ codes: [Int]) -> Bool {
        guard let encoding = font.cidEncoding, encoding.collection == nil || encoding.inherited || font.inheritedUnicode
        else { return false }
        return codes.contains { code in
            CIDEncoding.width(code) > 2 || CIDEncoding.ambiguous(code, in: font.unicode ?? [:])
        }
    }

    func mirrorStart(_ text: String) -> String {
        let hex = text.utf16.map { String(format: "%04X", $0) }.joined()
        return "\n/Span << /SynomancerText 1 /ActualText <FEFF\(hex)> >> BDC\n"
    }

    func display(_ command: String, text: String, codes: [Int]) -> String {
        guard needsMirror(codes) else { return "\n\(command)\n" }
        return mirrorStart(text) + command + "\nEMC\n"
    }

    /// Distances are in thousandths of an em, before the horizontal scale.
    private func width(_ code: Int) -> CGFloat {
        let extra = spacing + (font.isWordSpace(code) ? word : 0)
        return font.displacement(for: code) + extra * 1000 / size
    }

    func replacement(_ value: String, alphabet: ([Character: Int], Set<Character>)) throws -> Data {
        func number(_ n: CGFloat) throws -> String {
            guard n.isFinite, abs(n) < 1e7 else { throw PDFUnsupported("text advance") }
            return String(format: "%.12f", Double(n))
        }
        var original = codes.reduce(CGFloat.zero) { $0 + width($1) }
        var leading: CGFloat = 0
        if case .array(let parts) = operand {
            var started = false
            for part in parts {
                if case .value(let shift) = part {
                    original -= shift
                    if !started { leading -= shift }
                } else if case .bytes(let bytes) = part, !bytes.isEmpty {
                    started = true
                }
            }
        }
        if value.isEmpty {
            // Leave the text matrix where the removed operator would have ended.
            return try Data("\n[\(number(-original))] TJ\n".utf8)
        }
        let (reverse, ambiguous) = alphabet
        var encoded = ""
        var replacementCodes = [Int]()
        var advance: CGFloat = 0
        guard value.count <= 1024, value.unicodeScalars.count == value.count else {
            throw PDFUnsupported("complex or oversized replacement")
        }
        for character in value {
            guard !character.isNewline, let code = reverse[character], !ambiguous.contains(character),
                  font.canReplace(code) else {
                throw PDFUnsupported("replacement glyph unavailable in this font")
            }
            advance += width(code)
            replacementCodes.append(code)
            encoded += font.encodedHex(code)
        }
        let available = original - leading
        if font.verticalMetrics != nil {
            // Tz scales the cross-axis in a vertical font. Keep the original size and
            // compensate unused column length before the following operator.
            guard advance * available > 0, abs(advance) <= abs(available) + 0.00001 else {
                throw PDFUnsupported("replacement exceeds vertical run")
            }
            let body = try "[\(number(-leading)) <\(encoded)> \(number(advance - available))] TJ"
            return Data(display(body, text: value, codes: replacementCodes).utf8)
        }
        let reflected = font.type3 != nil && advance < 0 && available < 0
        guard reflected || (advance > 0 && available > 0) else { throw PDFUnsupported("nonpositive text width") }
        let scale = min(1, available / advance)
        guard scale >= 0.5 else { throw PDFUnsupported("replacement exceeds twice the original width") }
        var command = try "\n[\(number(-leading))] TJ\n"
        if scale < 1 { command += try "\(number(horizontal * scale * 100)) Tz\n" }
        command += display("<\(encoded)> Tj", text: value, codes: replacementCodes)
        if scale < 1 { command += try "\(number(horizontal * 100)) Tz\n" }
        command += try "[\(number(advance * scale - available))] TJ\n"
        return Data(command.utf8)
    }
}

extension PDFEditingDocument {
    /// Change several text operators on one page in a single undo step.
    /// An empty replacement deletes a run. Earlier revisions remain in the PDF.
    public func replaceBodyText(_ edits: [(run: PDFBodyRun, text: String)]) throws {
        guard let page = edits.first?.run.page, edits.count <= 1024, formInputs == nil,
              edits.allSatisfy({ $0.run.revision == revision && $0.run.page == page && $0.run.text != $0.text }),
              Set(edits.map { $0.run.id }).count == edits.count else {
            throw PDFUnsupported("invalid or stale text edits")
        }
        let doc = try Self.open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        let (index, before) = try indexed(doc, page)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("page count") }
        var alphabets = [ObjectIdentifier: ([Character: Int], Set<Character>)]()
        var expected = [(text: String?, original: Int?)]()
        var changedInk = Set<Int>()
        var replacements = [Int: Data]()
        var glyph = 0
        func preserve(to end: Int) {
            for i in glyph..<end { expected.append((before[i].text, i)) }
        }
        for edit in edits.sorted(by: { $0.run.id < $1.run.id }) {
            try Task.checkCancellation()
            guard index.runs.indices.contains(edit.run.id), edit.text.utf8.count <= 4096 else {
                throw PDFUnsupported("text edit size or index")
            }
            let run = index.runs[edit.run.id]
            let key = ObjectIdentifier(run.font)
            if alphabets[key] == nil { alphabets[key] = index.alphabet(run) }
            let alphabet = try require(alphabets[key])
            let fixed = try? index.fixedCommand(run, with: edit.text, alphabet: alphabet)
            replacements[edit.run.id] = try fixed ?? run.replacement(edit.text, alphabet: alphabet)
            preserve(to: run.start)
            for (i, character) in edit.text.enumerated() {
                if fixed != nil, run.font.type3?.glyphBounds == .zero, run.characters[i] != character {
                    changedInk.insert(run.start + i)
                }
                expected.append((String(character), fixed == nil ? nil : run.start + i))
            }
            glyph = run.start + run.codes.count
            guard expected.count <= 50_000 else { throw PDFUnsupported("text edit glyph budget") }
        }
        let content = try index.rewriting(replacements)
        preserve(to: before.count)
        let patch = try store.editedFontResources(page, repairCFF: index.allowsCFFRepair,
                                                  runs: edits.map { index.runs[$0.run.id] })
        let candidate = try store.replacingPageStream(page, content: content, patch: patch)
        let reopened = try Self.open(candidate)
        if edits.contains(where: { index.runs[$0.run.id].font.type3 != nil }) {
            try verifyProcedures(reopened, page)
        }
        let (_, after) = try indexed(reopened, page)
        guard try PDFObjectStore(candidate).pages == store.pages, reopened.numberOfPages == doc.numberOfPages,
              expected.count == after.count else { throw PDFUnsupported("text edit verification") }
        for (target, actual) in zip(expected, after) {
            guard target.text == actual.text else { throw PDFUnsupported("text mapping changed") }
            if let i = target.original {
                if changedInk.contains(i) {
                    guard before[i].samePlacement(as: actual) else { throw PDFUnsupported("glyph moved") }
                    continue
                }
                guard zip(before[i].quad.points, actual.quad.points).allSatisfy({
                    abs($0.x - $1.x) < 0.0001 && abs($0.y - $1.y) < 0.0001
                }) else { throw PDFUnsupported("adjacent glyph moved") }
            }
        }
        try publish(candidate)
    }
}
