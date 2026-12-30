import Foundation
import PDFKit
/// Object identities are scoped to the lifetime of the originating CGPDFDocument.
@_spi(PDFStructure) public enum PDFStructureOrder {
    public struct Key: Hashable {
        public let page: OpaquePointer
        public let stream: CGPDFStreamRef?
        public let mcid: Int

        public init(page: OpaquePointer, stream: CGPDFStreamRef?, mcid: Int) {
            self.page = page
            self.stream = stream
            self.mcid = mcid
        }
    }

    public struct Reference {
        public let key: Key
        public let paragraph: Int
        public let alternative: (group: Int, text: String)?
    }

    private static func dictionary(_ source: CGPDFDictionaryRef?, _ key: String) -> CGPDFDictionaryRef? {
        guard let source else { return nil }
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(source, key, &value) ? value : nil
    }

    private static func name(_ source: CGPDFDictionaryRef?, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard let source, CGPDFDictionaryGetName(source, key, &value), let value else { return nil }
        return String(validatingCString: value)
    }

    public final class Structure {
        let root: CGPDFDictionaryRef
        public private(set) var references: [Reference] = []
        private var seen: Set<Key> = []
        private var nextParagraph = 0
        private var remaining = 100_000
        private var textBudget = 8 << 20
        private var alternative: (group: Int, text: String)?

        private func description(_ node: CGPDFDictionaryRef) -> String? {
            for key in ["ActualText", "Alt"] {
                var value: CGPDFStringRef?
                guard CGPDFDictionaryGetString(node, key, &value), let value else { continue }
                let length = CGPDFStringGetLength(value)
                guard length <= textBudget, length <= 1 << 20 else { return nil }
                textBudget -= length
                if let text = CGPDFStringCopyTextString(value) { return text as String }
            }
            return nil
        }

        public init(root: CGPDFDictionaryRef) { self.root = root }

        public func read() -> Bool { children(of: root, page: nil, paragraph: nil, depth: 0) }

        private func children(of node: CGPDFDictionaryRef, page: OpaquePointer?, paragraph: Int?, depth: Int) -> Bool {
            var kids: CGPDFObjectRef?
            guard CGPDFDictionaryGetObject(node, "K", &kids), let kids else { return true }
            return visit(kids, page: page, paragraph: paragraph, depth: depth + 1)
        }

        private func visit(_ object: CGPDFObjectRef, page: OpaquePointer?, paragraph: Int?, depth: Int) -> Bool {
            remaining -= 1
            guard remaining >= 0, depth < 64 else { return false }
            switch CGPDFObjectGetType(object) {
            case .integer:
                var id: CGPDFInteger = 0
                return CGPDFObjectGetValue(object, .integer, &id) && record(id, page: page, paragraph: paragraph)
            case .array:
                var array: CGPDFArrayRef?
                guard CGPDFObjectGetValue(object, .array, &array), let array else { return false }
                for index in 0..<CGPDFArrayGetCount(array) {
                    var child: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(array, index, &child), let child,
                          visit(child, page: page, paragraph: paragraph, depth: depth + 1) else { return false }
                }
                return true
            case .dictionary:
                var node: CGPDFDictionaryRef?
                guard CGPDFObjectGetValue(object, .dictionary, &node), let node else { return false }
                let containingPage = dictionary(node, "Pg")?.rawValue ?? page
                let type = name(node, "Type")
                if type == "OBJR" { return true }
                if type == "MCR" {
                    var stream: CGPDFStreamRef?
                    var streamObject: CGPDFObjectRef?
                    if CGPDFDictionaryGetObject(node, "Stm", &streamObject),
                       !CGPDFDictionaryGetStream(node, "Stm", &stream) { return false }
                    var id: CGPDFInteger = 0
                    return CGPDFDictionaryGetInteger(node, "MCID", &id)
                        && record(id, page: containingPage, stream: stream, paragraph: paragraph)
                }
                var role = name(node, "S") ?? ""
                if let roles = dictionary(root, "RoleMap") {
                    var visited = Set<String>()
                    while let mapped = name(roles, role) {
                        guard visited.count < 64, visited.insert(role).inserted else { return false }
                        role = mapped
                    }
                }
                let enclosing = alternative
                defer { alternative = enclosing }
                if enclosing == nil, let text = description(node) {
                    alternative = (references.count, text)
                }
                let startsParagraph = Self.paragraphRoles.contains(role)
                return children(of: node, page: containingPage, paragraph: startsParagraph ? allocateParagraph() : paragraph, depth: depth)
            case .null: return true
            default: return false
            }
        }

        private static let paragraphRoles: Set<String> = [
            "P", "H", "H1", "H2", "H3", "H4", "H5", "H6", "Title", "Caption", "BlockQuote", "LBody", "TD", "TH"
        ]

        private func record(_ id: Int, page: OpaquePointer?, stream: CGPDFStreamRef? = nil, paragraph: Int?) -> Bool {
            guard let page, id >= 0 else { return false }
            let key = Key(page: page, stream: stream, mcid: id)
            guard seen.insert(key).inserted else { return false }
            references.append(Reference(key: key, paragraph: paragraph ?? allocateParagraph(), alternative: alternative))
            return true
        }

        private func allocateParagraph() -> Int {
            defer { nextParagraph += 1 }
            return nextParagraph
        }
    }
}

public enum PDFTaggedSelection {
    private typealias Key = PDFStructureOrder.Key
    private typealias Reference = PDFStructureOrder.Reference
    private typealias Structure = PDFStructureOrder.Structure

    private enum TextDirection {
        case right, up, left, down

        init?(_ transform: CGAffineTransform) {
            if abs(transform.b) < 0.01, abs(transform.c) < 0.01 {
                if transform.a > 0, transform.d > 0 { self = .right }
                else if transform.a < 0, transform.d < 0 { self = .left }
                else { return nil }
            } else if abs(transform.a) < 0.01, abs(transform.d) < 0.01 {
                if transform.b > 0, transform.c < 0 { self = .up }
                else if transform.b < 0, transform.c > 0 { self = .down }
                else { return nil }
            } else {
                return nil
            }
        }

        var pageToText: CGAffineTransform {
            switch self {
            case .right: .identity
            case .up: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
            case .left: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
            case .down: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
            }
        }
    }

    private struct Piece {
        let text: String
        let range: Range<Int>
        let direction: TextDirection
        let baseline: CGFloat
        let order: Int
    }

    private struct OrderedPiece {
        let reference: Reference
        let page: Int
        let piece: Piece
    }

    public struct Passage {
        public var text: String
        public var ranges: [(page: Int, range: Range<Int>)]
    }

    public struct Content {
        public let passages: [Passage]
        public let first: (page: Int, offset: Int)
        public var text: String { passages.map(\.text).joined(separator: "\n") }
    }

    public static func paragraph(for selection: PDFSelection, page: Int, offset: Int) -> [(page: Int, range: Range<Int>)]? {
        guard let pieces = orderedPieces(for: selection),
              let hit = pieces.first(where: { $0.page == page && $0.piece.range.contains(offset) }) else { return nil }
        return pieces.filter { $0.reference.paragraph == hit.reference.paragraph }
            .map { ($0.page, $0.piece.range) }
    }

    public static func text(for selection: PDFSelection, joining join: (String, inout String) -> Void) -> String? {
        content(for: selection, joining: join)?.text
    }

    public static func content(for selection: PDFSelection, startingAt start: (page: Int, offset: Int)? = nil,
                        joining join: (String, inout String) -> Void) -> Content? {
        guard let ordered = orderedPieces(for: selection) else { return nil }
        return content(from: ordered, firstOffset: { page, range in
            guard let start else { return range.lowerBound }
            return page == start.page && range.contains(start.offset) ? start.offset : nil
        }, joining: join)
    }

    public static func visiblePassages(for selection: PDFSelection, firstOffset: (Range<Int>) -> Int?,
                                joining join: (String, inout String) -> Void) -> [Passage]? {
        guard let ordered = orderedPieces(for: selection) else { return nil }
        return content(from: ordered, firstOffset: { _, range in firstOffset(range) }, joining: join)?.passages ?? []
    }

    private static func content(from ordered: [OrderedPiece], firstOffset: (Int, Range<Int>) -> Int?,
                                joining join: (String, inout String) -> Void) -> Content? {
        var result: [Passage] = []
        var first: (page: Int, offset: Int)?
        var previous: OrderedPiece?
        for current in ordered {
            let piece = current.piece
            var raw = piece.text
            var offset = piece.range.lowerBound
            if first == nil {
                guard let start = firstOffset(current.page, piece.range), piece.range.contains(start) else { continue }
                raw = (raw as NSString).substring(from: start - offset)
                offset = start
            }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if first == nil { first = (current.page, offset) }
            let range = (page: current.page, range: offset..<piece.range.upperBound)
            if let previous, previous.reference.paragraph == current.reference.paragraph {
                let adjacent = previous.reference.key.page == current.reference.key.page
                    && previous.piece.range.upperBound == piece.range.lowerBound
                    && previous.piece.direction == piece.direction && abs(previous.piece.baseline - piece.baseline) < 1
                if adjacent, previous.piece.text.last?.isWhitespace == false, piece.text.first?.isWhitespace == false {
                    result[result.count - 1].text.append(text)
                } else {
                    join(text, &result[result.count - 1].text)
                }
                result[result.count - 1].ranges.append(range)
            } else {
                result.append(Passage(text: text, ranges: [range]))
            }
            previous = current
        }
        guard let first else { return nil }
        return Content(passages: result, first: first)
    }

    private static func orderedPieces(for selection: PDFSelection) -> [OrderedPiece]? {
        let pages = selection.pages
        guard let pdf = pages.first?.document, let document = pdf.documentRef, let catalog = document.catalog,
              let root = dictionary(catalog, "StructTreeRoot") else { return nil }
        defer { withExtendedLifetime(document) {} }
        let tree = Structure(root: root)
        guard tree.read(), !tree.references.isEmpty else { return nil }
        var byKey: [Key: [Piece]] = [:]
        var pageIndices: [OpaquePointer: Int] = [:]
        for page in pages {
            guard let pageRef = page.pageRef, let source = page.string as NSString?,
                  let pageID = pageRef.dictionary?.rawValue else { return nil }
            pageIndices[pageID] = pdf.index(for: page)
            let ranges = (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
            guard !ranges.isEmpty, ranges.allSatisfy({
                $0.location >= 0 && $0.location <= source.length && $0.length <= source.length - $0.location
            }), let atoms = TextAnchors.scan(pageRef) else { return nil }
            var positioned: [(anchor: TextAnchors.Anchor, offset: Int, order: Int)] = []
            for (order, anchor) in atoms.enumerated() {
                guard let offset = offset(for: anchor, on: page, source: source) else { return nil }
                positioned.append((anchor, offset, order))
            }
            positioned.sort { $0.offset < $1.offset }
            guard let first = positioned.first,
                  source.substring(to: first.offset).allSatisfy(\.isWhitespace) else { return nil }
            for i in positioned.indices {
                let current = positioned[i]
                let end = i + 1 < positioned.count ? positioned[i + 1].offset : source.length
                guard current.offset < end else { return nil }
                let extent = NSRange(current.offset..<end)
                for range in ranges {
                    let clipped = NSIntersectionRange(range, extent)
                    guard clipped.length > 0 else { continue }
                    let text = source.substring(with: clipped)
                    guard !text.allSatisfy(\.isWhitespace) else { continue }
                    switch current.anchor.owner {
                    case .artifact: continue
                    case .unmarked: return nil
                    case .marked(let mcid, let stream):
                        let key = Key(page: pageID, stream: stream, mcid: mcid)
                        byKey[key, default: []].append(Piece(text: text, range: clipped.location..<NSMaxRange(clipped),
                                                            direction: current.anchor.direction,
                                                            baseline: current.anchor.textOrigin.y, order: current.order))
                    }
                }
            }
        }
        var result: [OrderedPiece] = []
        for reference in tree.references {
            guard let pieces = byKey.removeValue(forKey: reference.key), let page = pageIndices[reference.key.page] else { continue }
            for piece in pieces.sorted(by: { ($0.order, $0.range.lowerBound) < ($1.order, $1.range.lowerBound) }) {
                result.append(OrderedPiece(reference: reference, page: page, piece: piece))
            }
        }
        // Incomplete mappings must not omit selected characters or reorder only part of a selection.
        return byKey.isEmpty ? result : nil
    }

    private static func offset(for anchor: TextAnchors.Anchor, on page: PDFPage, source: NSString) -> Int? {
        // Measure the probe and candidate glyph in the same baseline coordinates.
        let pageToText = anchor.direction.pageToText
        let point = anchor.textOrigin
        let em = anchor.em
        let probe = CGRect(x: point.x - em * 0.15, y: point.y - em * 0.4, width: em * 1.25, height: em * 1.4)
        guard let selection = page.selection(for: probe.applying(pageToText.inverted())) else { return nil }
        var nearest: (offset: Int, distance: CGFloat)?
        for i in 0..<selection.numberOfTextRanges(on: page) {
            let range = selection.range(at: i, on: page)
            guard range.location >= 0, range.location < source.length, range.length <= source.length - range.location else { return nil }
            let first = source.rangeOfComposedCharacterSequence(at: range.location)
            guard let glyph = page.selection(for: first), glyph.string == source.substring(with: first) else { continue }
            let bounds = glyph.bounds(for: page).applying(pageToText)
            let distance = abs(bounds.minX - point.x)
            guard distance < em * 0.2, bounds.minY <= point.y + em * 0.12, bounds.maxY >= point.y else { continue }
            if distance < (nearest?.distance ?? .infinity) { nearest = (first.location, distance) }
        }
        return nearest?.offset
    }

    private static func dictionary(_ source: CGPDFDictionaryRef?, _ key: String) -> CGPDFDictionaryRef? {
        guard let source else { return nil }
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(source, key, &value) ? value : nil
    }

    private static func name(_ source: CGPDFDictionaryRef?, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard let source, CGPDFDictionaryGetName(source, key, &value), let value else { return nil }
        return String(validatingCString: value)
    }

    private final class TextAnchors {
        enum Owner: Equatable { case unmarked, artifact, marked(Int, CGPDFStreamRef?) }

        struct Anchor {
            let owner: Owner
            let direction: TextDirection
            let textOrigin: CGPoint
            let em: CGFloat
        }

        private struct Graphics {
            var transform = CGAffineTransform.identity
            var fontSize: CGFloat = 0
            var leading: CGFloat = 0
            var rise: CGFloat = 0
        }

        private var graphics = Graphics()
        private var saved: [Graphics] = []
        private var line = CGAffineTransform.identity
        private var fresh = false
        private var valid = true
        private var owners: [Owner] = []
        private var ownerFloor = 0
        private var anchors: [Anchor] = []
        private let operators: CGPDFOperatorTableRef
        private var resources: CGPDFDictionaryRef?
        private var forms: [CGPDFStreamRef] = []
        private var remainingForms = 50_000
        private var formMarks: [CGPDFStreamRef: Set<Int>] = [:]

        private init(_ operators: CGPDFOperatorTableRef, resources: CGPDFDictionaryRef?) {
            self.operators = operators
            self.resources = resources
        }

        static func scan(_ page: CGPDFPage) -> [Anchor]? {
            guard let table = CGPDFOperatorTableCreate() else { return nil }
            defer { CGPDFOperatorTableRelease(table) }
            let state = TextAnchors(table, resources: pageResources(page))
            CGPDFOperatorTableSetCallback(table, "q") { _, info in TextAnchors.stateAt(info).save() }
            CGPDFOperatorTableSetCallback(table, "Q") { _, info in TextAnchors.stateAt(info).restore() }
            CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in TextAnchors.stateAt(info).matrix(scanner, text: false) }
            CGPDFOperatorTableSetCallback(table, "BT") { _, info in TextAnchors.stateAt(info).beginText() }
            CGPDFOperatorTableSetCallback(table, "Tf") { scanner, info in TextAnchors.stateAt(info).font(scanner) }
            CGPDFOperatorTableSetCallback(table, "Tm") { scanner, info in TextAnchors.stateAt(info).matrix(scanner, text: true) }
            CGPDFOperatorTableSetCallback(table, "Td") { scanner, info in TextAnchors.stateAt(info).move(scanner, setsLeading: false) }
            CGPDFOperatorTableSetCallback(table, "TD") { scanner, info in TextAnchors.stateAt(info).move(scanner, setsLeading: true) }
            CGPDFOperatorTableSetCallback(table, "TL") { scanner, info in TextAnchors.stateAt(info).setVertical(scanner, rise: false) }
            CGPDFOperatorTableSetCallback(table, "Ts") { scanner, info in TextAnchors.stateAt(info).setVertical(scanner, rise: true) }
            CGPDFOperatorTableSetCallback(table, "T*") { _, info in TextAnchors.stateAt(info).nextLine() }
            CGPDFOperatorTableSetCallback(table, "BMC") { scanner, info in TextAnchors.stateAt(info).mark(scanner, properties: false) }
            CGPDFOperatorTableSetCallback(table, "BDC") { scanner, info in TextAnchors.stateAt(info).mark(scanner, properties: true) }
            CGPDFOperatorTableSetCallback(table, "EMC") { _, info in TextAnchors.stateAt(info).endMark() }
            CGPDFOperatorTableSetCallback(table, "Tj") { scanner, info in TextAnchors.stateAt(info).showString(scanner) }
            CGPDFOperatorTableSetCallback(table, "TJ") { scanner, info in TextAnchors.stateAt(info).showArray(scanner) }
            CGPDFOperatorTableSetCallback(table, "'") { scanner, info in
                let state = TextAnchors.stateAt(info)
                state.nextLine()
                state.showString(scanner)
            }
            CGPDFOperatorTableSetCallback(table, "\"") { scanner, info in
                let state = TextAnchors.stateAt(info)
                state.nextLine()
                state.showString(scanner)
            }
            CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in TextAnchors.stateAt(info).externalObject(scanner) }
            let stream = CGPDFContentStreamCreateWithPage(page)
            defer { CGPDFContentStreamRelease(stream) }
            guard state.scan(stream) else { return nil }
            return state.anchors
        }

        private static func pageResources(_ page: CGPDFPage) -> CGPDFDictionaryRef? {
            var node = page.dictionary
            for _ in 0..<64 {
                guard let current = node else { return nil }
                if let resources = dictionary(current, "Resources") { return resources }
                node = dictionary(current, "Parent")
            }
            return nil
        }

        private func scan(_ stream: CGPDFContentStreamRef) -> Bool {
            let scanner = CGPDFScannerCreate(stream, operators, Unmanaged.passUnretained(self).toOpaque())
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner) && valid && owners.count == ownerFloor && saved.isEmpty
        }

        private static func stateAt(_ info: UnsafeMutableRawPointer?) -> TextAnchors {
            Unmanaged<TextAnchors>.fromOpaque(info!).takeUnretainedValue()
        }

        private func save() {
            guard saved.count < 64 else { valid = false; return }
            saved.append(graphics)
        }

        private func restore() {
            if let previous = saved.popLast() { graphics = previous }
            else { valid = false }
        }

        private func beginText() { line = .identity; fresh = true }

        private func font(_ scanner: CGPDFScannerRef) {
            var font: UnsafePointer<CChar>?
            if !CGPDFScannerPopNumber(scanner, &graphics.fontSize) || !CGPDFScannerPopName(scanner, &font) { valid = false }
        }

        private func matrix(_ scanner: CGPDFScannerRef, text: Bool) {
            var values = [CGFloat](repeating: 0, count: 6)
            for index in values.indices.reversed() {
                guard CGPDFScannerPopNumber(scanner, &values[index]) else { valid = false; return }
            }
            let matrix = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            if text { line = matrix; fresh = true }
            else { graphics.transform = matrix.concatenating(graphics.transform) }
        }

        private func move(_ scanner: CGPDFScannerRef, setsLeading: Bool) {
            var x: CGFloat = 0
            var y: CGFloat = 0
            guard CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { valid = false; return }
            if setsLeading { graphics.leading = -y }
            translate(x, y)
        }

        private func translate(_ x: CGFloat, _ y: CGFloat) {
            line = CGAffineTransform(translationX: x, y: y).concatenating(line)
            fresh = true
        }

        private func nextLine() { translate(0, -graphics.leading) }

        private func setVertical(_ scanner: CGPDFScannerRef, rise: Bool) {
            var value: CGFloat = 0
            guard CGPDFScannerPopNumber(scanner, &value) else { valid = false; return }
            if rise { graphics.rise = value } else { graphics.leading = value }
        }

        private func mark(_ scanner: CGPDFScannerRef, properties: Bool) {
            var values: CGPDFDictionaryRef?
            if properties {
                var object: CGPDFObjectRef?
                guard CGPDFScannerPopObject(scanner, &object), let object else { valid = false; return }
                var property: UnsafePointer<CChar>?
                if CGPDFObjectGetValue(object, .name, &property), let property,
                   let resource = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "Properties", property) {
                    _ = CGPDFObjectGetValue(resource, .dictionary, &values)
                } else {
                    _ = CGPDFObjectGetValue(object, .dictionary, &values)
                }
                guard values != nil else { valid = false; return }
            }
            var tag: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &tag), let tag, owners.count < 64 else { valid = false; return }
            var id: CGPDFInteger = 0
            if owners.last == .artifact || String(validatingCString: tag) == "Artifact" {
                owners.append(.artifact)
            } else if let values, CGPDFDictionaryGetInteger(values, "MCID", &id), id >= 0 {
                let stream = forms.last
                if let stream, !formMarks[stream, default: []].insert(id).inserted { valid = false }
                owners.append(.marked(id, stream))
            } else {
                owners.append(owners.last ?? .unmarked)
            }
        }

        private func endMark() {
            if owners.count > ownerFloor { owners.removeLast() }
            else { valid = false }
        }

        private func externalObject(_ scanner: CGPDFScannerRef) {
            guard valid else { return }
            let parent = CGPDFScannerGetContentStream(scanner)
            var key: UnsafePointer<CChar>?
            var stream: CGPDFStreamRef?
            guard CGPDFScannerPopName(scanner, &key), let key,
                  let object = CGPDFContentStreamGetResource(parent, "XObject", key),
                  CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let definition = CGPDFStreamGetDictionary(stream),
                  let subtype = name(definition, "Subtype") else { valid = false; return }
            if subtype == "Image" { return }
            guard subtype == "Form", remainingForms > 0, forms.count < 32, !forms.contains(stream),
                  let formResources = dictionary(definition, "Resources") ?? resources,
                  let matrix = Self.formMatrix(definition) else { valid = false; return }
            remainingForms -= 1
            let child = CGPDFContentStreamCreateWithStream(stream, formResources, parent)
            defer { CGPDFContentStreamRelease(child) }

            let previousGraphics = graphics
            let previousSaved = saved
            let previousLine = line
            let previousFresh = fresh
            let previousFloor = ownerFloor
            let previousResources = resources
            ownerFloor = owners.count
            saved = []
            line = .identity
            fresh = true
            graphics.transform = matrix.concatenating(graphics.transform)
            resources = formResources
            forms.append(stream)
            if !scan(child) { valid = false }
            owners.removeSubrange(ownerFloor..<owners.count)
            forms.removeLast()
            graphics = previousGraphics
            saved = previousSaved
            line = previousLine
            fresh = previousFresh
            ownerFloor = previousFloor
            resources = previousResources
        }

        private static func formMatrix(_ definition: CGPDFDictionaryRef) -> CGAffineTransform? {
            var object: CGPDFObjectRef?
            if !CGPDFDictionaryGetObject(definition, "Matrix", &object) { return .identity }
            var array: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(definition, "Matrix", &array), let array, CGPDFArrayGetCount(array) == 6 else { return nil }
            var values = [CGFloat](repeating: 0, count: 6)
            for index in values.indices {
                guard CGPDFArrayGetNumber(array, index, &values[index]), values[index].isFinite else { return nil }
            }
            return CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
        }

        private func showString(_ scanner: CGPDFScannerRef) {
            var string: CGPDFStringRef?
            guard CGPDFScannerPopString(scanner, &string), let string else { valid = false; return }
            if CGPDFStringGetLength(string) > 0 { show() }
        }

        private func showArray(_ scanner: CGPDFScannerRef) {
            var array: CGPDFArrayRef?
            guard CGPDFScannerPopArray(scanner, &array), let array else { valid = false; return }
            for index in 0..<CGPDFArrayGetCount(array) {
                var string: CGPDFStringRef?
                if CGPDFArrayGetString(array, index, &string), let string, CGPDFStringGetLength(string) > 0 {
                    show()
                    return
                }
                var shift: CGFloat = 0
                if fresh, CGPDFArrayGetNumber(array, index, &shift), shift != 0 { valid = false; return }
            }
        }

        private func show() {
            guard valid else { return }
            let owner = owners.last ?? .unmarked
            if !fresh {
                // An implicit text advance can extend the same run. A new owner
                // needs a fresh position before we can assign its characters.
                if anchors.last?.owner != owner { valid = false }
                return
            }
            let transform = line.concatenating(graphics.transform)
            guard let direction = TextDirection(transform) else { valid = false; return }
            let point = CGPoint(x: 0, y: graphics.rise).applying(transform)
            let em = graphics.fontSize * hypot(transform.c, transform.d)
            guard anchors.count < 50_000, point.x.isFinite, point.y.isFinite, (1...500).contains(em),
                  graphics.fontSize > 0 else { valid = false; return }
            anchors.append(Anchor(owner: owner, direction: direction, textOrigin: point.applying(direction.pageToText), em: em))
            fresh = false
        }
    }
}
