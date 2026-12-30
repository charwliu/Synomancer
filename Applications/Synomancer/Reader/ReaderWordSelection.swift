import Foundation
import NaturalLanguage

enum ReaderWordSelection {
    static let version = 1

    static func dictionaryTerm(_ selection: String) -> String? {
        let term = selection.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !term.isEmpty, term.utf16.count <= 128, term.contains(where: { $0.isLetter || $0.isNumber }) else {
            return nil
        }
        let bounds = 0..<term.utf16.count
        return word(in: term, paragraph: bounds, at: 0) == bounds ? term : nil
    }

    static func word(in text: String, paragraph: Range<Int>, at offset: Int, language: String? = nil) -> Range<Int>? {
        if let word = chineseWord(in: text, paragraph: paragraph, at: offset, language: language) { return word }
        let body = text as NSString
        guard paragraph.lowerBound >= 0, paragraph.upperBound <= body.length, paragraph.contains(offset) else { return nil }
        let cluster = body.rangeOfComposedCharacterSequence(at: offset)
        let character = body.substring(with: cluster)
        guard !character.allSatisfy({ $0.isWhitespace || $0.isPunctuation }) else { return nil }

        let context = body.substring(with: NSRange(paragraph))
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = context
        if let language { tokenizer.setLanguage(NLLanguage(rawValue: language)) }
        let index = String.Index(utf16Offset: cluster.location - paragraph.lowerBound, in: context)
        let range = NSRange(tokenizer.tokenRange(at: index), in: context)
        if range.location != NSNotFound, range.length > 0 {
            let word = (paragraph.lowerBound + range.location)..<(paragraph.lowerBound + NSMaxRange(range))
            if word.contains(offset) { return word }
        }
        return cluster.location..<NSMaxRange(cluster)
    }

    static func chineseWord(in text: String, paragraph: Range<Int>, at offset: Int, language: String? = nil) -> Range<Int>? {
        let body = text as NSString
        guard paragraph.lowerBound >= 0, paragraph.upperBound <= body.length, paragraph.contains(offset) else { return nil }
        let languageCode = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        guard languageCode != "ja", languageCode != "ko" else { return nil }
        let hit = body.rangeOfComposedCharacterSequence(at: offset)
        guard let scalar = han(in: hit, text: body) else { return nil }
        guard let lexicon = ChineseLexicon.shared else { return hit.location..<NSMaxRange(hit) }

        var lower = hit.location
        while lower > paragraph.lowerBound {
            let previous = body.rangeOfComposedCharacterSequence(at: lower - 1)
            guard canJoin(previous, text: body) else { break }
            lower = previous.location
        }

        var bytes: [UInt8] = []
        var boundaries = [0]
        var ranges: [NSRange] = []
        var selected = 0
        var cursor = lower
        while cursor < paragraph.upperBound {
            let cluster = body.rangeOfComposedCharacterSequence(at: cursor)
            if let current = cluster == hit ? scalar : han(in: cluster, text: body) {
                if cluster == hit { selected = ranges.count }
                bytes.append(contentsOf: String(current).utf8)
                boundaries.append(bytes.count)
                ranges.append(cluster)
            } else if !canJoin(cluster, text: body) {
                break
            }
            cursor = NSMaxRange(cluster)
        }

        let word = lexicon.word(containing: selected, in: bytes, boundaries: boundaries)
        return ranges[word.lowerBound].location..<NSMaxRange(ranges[word.upperBound - 1])
    }

    private static func canJoin(_ range: NSRange, text: NSString) -> Bool {
        let value = text.substring(with: range)
        return value.allSatisfy(\.isNewline) || value == "\u{00AD}" || value == "\u{200B}" || han(in: range, text: text) != nil
    }

    private static func han(in range: NSRange, text: NSString) -> Unicode.Scalar? {
        guard let scalar = text.substring(with: range).unicodeScalars.first else { return nil }
        switch scalar.value {
        case 0x3007, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x2ee5f,
             0x2f800...0x2fa1f, 0x30000...0x323af:
            return scalar
        default:
            return nil
        }
    }
}

private struct ChineseLexicon: Sendable {
    private let data: Data
    private let count: Int
    private let maxLength: Int
    private let unknownCost: Int
    private let wordsOffset: Int

    static let shared: Self? = {
        guard let bundle = Bundle.main.url(forResource: "ReaderChineseLexicon", withExtension: "bundle"),
              let data = try? Data(contentsOf: bundle.appending(path: "Words.v1"), options: .mappedIfSafe)
        else { return nil }
        return Self(data)
    }()

    private init?(_ data: Data) {
        guard data.count >= 16, data.prefix(4).elementsEqual("RCW1".utf8) else { return nil }
        let count = data.withUnsafeBytes { Self.read(4, in: $0) }
        let length = data.withUnsafeBytes { Self.read(8, in: $0) }
        let unknownCost = data.withUnsafeBytes { Self.read(12, in: $0) }
        guard count > 0, count <= (data.count - 16) / 8, length > 0, unknownCost > 0 else { return nil }
        self.data = data
        self.count = count
        maxLength = length
        self.unknownCost = unknownCost
        wordsOffset = 16 + count * 8
    }

    func word(containing selected: Int, in bytes: [UInt8], boundaries: [Int]) -> Range<Int> {
        let length = boundaries.count - 1
        var cost = Array(repeating: 0, count: length + 1)
        var next = Array(repeating: length, count: length)
        data.withUnsafeBytes { dictionary in
            for start in (0..<length).reversed() {
                let single = start + 1
                let singleCost = self.cost(of: bytes[boundaries[start]..<boundaries[single]], in: dictionary) ?? unknownCost
                cost[start] = singleCost + cost[single]
                next[start] = single
                for end in single..<min(length, start + maxLength) {
                    let after = end + 1
                    guard let wordCost = self.cost(of: bytes[boundaries[start]..<boundaries[after]], in: dictionary)
                    else { continue }
                    let candidate = wordCost + cost[after]
                    if candidate <= cost[start] {
                        cost[start] = candidate
                        next[start] = after
                    }
                }
            }
        }
        var start = 0
        while next[start] <= selected { start = next[start] }
        return start..<next[start]
    }

    private func cost(of key: ArraySlice<UInt8>, in dictionary: UnsafeRawBufferPointer) -> Int? {
        var lower = 0
        var upper = count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let row = 16 + middle * 8
            let start = wordsOffset + Self.read(row, in: dictionary)
            let end = middle + 1 < count ? wordsOffset + Self.read(row + 8, in: dictionary) : dictionary.count
            guard start < end, end <= dictionary.count else { return nil }
            let word = dictionary[start..<end]
            if word.lexicographicallyPrecedes(key) {
                lower = middle + 1
            } else if word.elementsEqual(key) {
                return Self.read(row + 4, in: dictionary)
            } else {
                upper = middle
            }
        }
        return nil
    }

    private static func read(_ offset: Int, in bytes: UnsafeRawBufferPointer) -> Int {
        Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }
}

#if os(macOS)
import AppKit

/// AppKit redraws the query on its yellow indicator. Supply only native attributes
/// and fit the advance in view points, independent of the backing pixel scale.
@MainActor
struct ReaderDictionaryPresentation {
    let query: NSAttributedString
    let origin: CGPoint

    init(word: String, font: NSFont, rect: CGRect, flipped: Bool, baseline: CGPoint? = nil,
         original: (CGFont, CGFloat)? = nil, ascentRatio: CGFloat? = nil) {
        // Keep the document face local. Registering it by name would let two
        // books with different subsets of the same face interfere.
        if let (graphics, size) = original, size.isFinite, size > 0, size <= rect.height * 2,
           let exact = Self.originalQuery(word, graphics: graphics, size: size, width: rect.width) {
            query = exact
            let fraction = ascentRatio ?? 0.5
            origin = baseline ?? CGPoint(x: rect.minX, y: rect.minY + (flipped ? fraction : 1 - fraction) * rect.height)
            return
        }
        func styled(_ face: NSFont) -> NSAttributedString {
            NSAttributedString(string: word, attributes: [.font: face, .foregroundColor: NSColor.black])
        }
        let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(styled(font)), nil, nil, nil)
        let size = font.pointSize * rect.width / max(width, 0.01)
        let face = NSFont(descriptor: font.fontDescriptor, size: min(max(size, 1), rect.height * 1.25)) ?? font
        query = styled(face)
        let advance = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(query), nil, nil, nil)
        origin = baseline ?? CGPoint(x: rect.midX - advance / 2,
                                     y: rect.midY + (flipped ? 1 : -1) * (face.ascender + face.descender) / 2)
    }

    private static func originalQuery(_ word: String, graphics: CGFont, size: CGFloat, width: CGFloat) -> NSAttributedString? {
        let face = CTFontCreateWithGraphicsFont(graphics, size, nil, nil)
        let units = Array(word.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        // PDF subsets may encode only CIDs, with no Unicode mapping for Look Up.
        guard !units.isEmpty, CTFontGetGlyphsForCharacters(face, units, &glyphs, units.count) else { return nil }
        let result = NSMutableAttributedString(string: word, attributes: [.font: face as NSFont, .foregroundColor: NSColor.black])
        func advance() -> CGFloat {
            CTLineGetTypographicBounds(CTLineCreateWithAttributedString(result), nil, nil, nil)
        }
        let delta = width - advance()
        if abs(delta) > 0.25, word.count > 1 {
            let spacing = delta / CGFloat(word.count - 1)
            guard abs(spacing) <= size * 0.25 else { return nil }
            result.addAttribute(.kern, value: spacing, range: NSRange(word.startIndex..<word.index(before: word.endIndex), in: word))
        }
        return abs(width - advance()) <= 0.75 ? result : nil
    }

    func show(in view: NSView) {
        let point = origin
        view.showDefinition(for: query, range: NSRange(location: 0, length: query.length),
                            options: [.presentationType: NSView.DefinitionPresentationType.overlay.rawValue]) { _ in point }
    }
}

/// A stationary primary press can outlast the AppKit mouse tracking loop.
/// Also check the event timestamps on release if the timer was deferred.
@MainActor
final class ReaderDictionaryPress {
    private var timer: Timer?
    private var start: (point: CGPoint, time: TimeInterval)?
    private var action: (() -> Void)?
    private let delay: TimeInterval = 0.5

    func begin(_ event: NSEvent, action: @escaping () -> Void) {
        cancel()
        guard event.clickCount == 1,
              event.modifierFlags.intersection([.control, .command, .shift, .option]).isEmpty else { return }
        start = (event.locationInWindow, event.timestamp)
        self.action = action
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if NSEvent.pressedMouseButtons & 1 != 0 { self?.fire() }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func update(_ event: NSEvent) {
        guard let start else { return }
        let point = event.locationInWindow
        if hypot(point.x - start.point.x, point.y - start.point.y) >= 3 { cancel() }
        else if event.type == .leftMouseUp {
            if event.timestamp - start.time >= delay { fire() }
            else { cancel() }
        }
    }

    private func fire() {
        let callback = action
        cancel()
        callback?()
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        start = nil
        action = nil
    }
}
#endif
