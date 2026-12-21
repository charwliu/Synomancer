import Foundation
import Synchronization

struct ReaderEPUBChapter: Sendable {
    static let searchTextVersion = 19
    fileprivate static let svgDescriptionElements: Set<String> = ["title", "desc", "metadata"]

    enum Link: Equatable, Sendable {
        case book(ReaderEPUBReference)
        case web(URL)
    }

    enum Stylesheet: Equatable, Sendable {
        case embedded(String, media: String?)
        case resource(ReaderEPUBReference, media: String?)

        var isExternal: Bool {
            if case .resource = self { return true }
            return false
        }
    }

    struct Element: Sendable {
        static let urlAttributes: Set<String> = ["action", "data", "formaction", "href", "ping", "poster", "src", "srcdoc", "srcset"]

        let path: [Int]
        let name: String
        let namespace: String?
        let attributes: [String: String]
        let language: String?
        let direction: String?
        let link: Link?
        let image: ReaderEPUBReference?
        let auxiliaryText: ReaderEPUBText?
        var range: Range<Int>
        var svgDefinitionRange: Range<Int>? = nil
        var selectorURLAttributes: [String: String] = [:]
        var childElementCount = 0
        var typePosition: (index: Int, count: Int) = (1, 1)

        var id: String? { attributes["id"] ?? attributes["xml:id"] }
        var isBlock: Bool { ReaderEPUBChapterBuilder.isBlock(name) }
        var isFormula: Bool {
            name == "math" || (name == "img" && attributes["role"]?.split(whereSeparator: \.isWhitespace).contains("math") == true)
        }
    }

    struct RubyReading: Sendable {
        let path: [Int]
        let base: Range<Int>
        let text: ReaderEPUBText
    }

    private struct RubyPairing {
        private var start: Int
        var explicitBases: [Range<Int>] = []
        private var remainingBases: ArraySlice<Range<Int>> = []
        private var annotationParent: [Int]?

        init(start: Int) { self.start = start }

        mutating func nextBase(endingAt end: Int, parent: [Int], span: Int, in body: NSString) -> Range<Int>? {
            if start < end || !explicitBases.isEmpty {
                var units: [Range<Int>] = []
                var cursor = start
                func appendImplicit(through boundary: Int) {
                    if cursor < boundary, !body.substring(with: NSRange(cursor..<boundary)).allSatisfy(\.isWhitespace) {
                        units.append(cursor..<boundary)
                    }
                }
                for base in explicitBases {
                    appendImplicit(through: base.lowerBound)
                    units.append(base)
                    cursor = base.upperBound
                }
                appendImplicit(through: end)
                remainingBases = units[...]
                explicitBases.removeAll(keepingCapacity: true)
                annotationParent = parent
                start = end
            }
            guard annotationParent == parent else { return nil }
            let covered = remainingBases.prefix(min(span, remainingBases.count))
            guard let first = covered.first, let last = covered.last else { return nil }
            remainingBases = remainingBases.dropFirst(covered.count)
            return first.lowerBound..<last.upperBound
        }
    }

    struct RubySearchMatch: Equatable, Sendable {
        let path: [Int]
        let base: Range<Int>
        let range: Range<Int>
    }

    enum SearchTarget {
        case body(Range<Int>)
        case ruby(RubySearchMatch)
    }

    let spineIndex: Int
    let reference: ReaderEPUBReference
    let text: ReaderEPUBText
    let svgDefinitionText: ReaderEPUBText
    let formulas: [ReaderEPUBFormula]
    let elements: [Element]
    let rubyReadings: [RubyReading]
    let stylesheets: [Stylesheet]
    let imagePage: ReaderEPUBReference?
    let viewport: String?
    var fixedPageSize: CGSize?
    let fixedMarkup: Bool
    var isFixedPage: Bool { fixedMarkup || imagePage != nil }

    var standaloneIllustration: Element? {
        guard !isFixedPage, text.length == 0, formulas.isEmpty else { return nil }
        let illustrations = elements.filter { $0.image != nil }
        guard illustrations.count == 1, let image = illustrations.first, image.name == "img",
              !linkIndices.contains(where: { image.path.starts(with: elements[$0].path) }) else { return nil }
        return image
    }
    private let packageSteps: [ReaderEPUBCFI.Step]
    private let elementsByPath: [[Int]: Int]
    private let omittedSelectorElements: [[Int]: Element]
    private let fragments: [String: Int]
    private let linkIndices: [Int]
    private let hiddenSVGText: [Range<Int>]
    private let searchableBody: [Range<Int>]
    private let kindle: ReaderKF8Publication.Chapter?
    private let kindleText: ReaderKF8TextSource?
    private let cfiSource: ReaderEPUBCFI.SourceText.Loader?

    fileprivate init(spineIndex: Int, packageSteps: [ReaderEPUBCFI.Step], reference: ReaderEPUBReference,
                     text: ReaderEPUBText, svgDefinitionText: ReaderEPUBText, elements: [Element],
                     omittedSelectorElements: [[Int]: Element], formulas: [ReaderEPUBFormula],
                     stylesheets: [Stylesheet], imagePage: ReaderEPUBReference?, viewport: String?, fixedMarkup: Bool,
                     fixedPageSize: CGSize?, hiddenSVGTextPaths: Set<[Int]>,
                     kindle: ReaderKF8Publication.Chapter?, kindleText: ReaderKF8TextSource?,
                     cfiSource: ReaderEPUBCFI.SourceText.Loader?) {
        self.spineIndex = spineIndex
        self.packageSteps = packageSteps
        self.reference = reference
        self.text = text
        self.svgDefinitionText = svgDefinitionText
        self.formulas = formulas
        self.elements = elements
        self.omittedSelectorElements = omittedSelectorElements
        self.stylesheets = stylesheets
        self.imagePage = imagePage
        self.viewport = viewport
        self.fixedPageSize = fixedPageSize
        self.fixedMarkup = fixedMarkup
        self.kindle = kindle
        self.kindleText = kindleText
        self.cfiSource = cfiSource
        let hidden = Self.svgTextRanges(in: text, paths: hiddenSVGTextPaths)
        hiddenSVGText = hidden
        searchableBody = fixedMarkup ? Self.searchBodyRanges(in: text, elements: elements, hiddenSVGText: hidden) : text.paragraphs
        let elementsByPath = Dictionary(uniqueKeysWithValues: elements.enumerated().map { ($1.path, $0) })
        self.elementsByPath = elementsByPath
        var fragments: [String: Int] = [:]
        var linkIndices: [Int] = []
        let body = text.string as NSString
        var rubyPairings: [[Int]: RubyPairing] = [:]
        var readings: [RubyReading] = []
        for (index, element) in elements.enumerated() {
            if element.link != nil { linkIndices.append(index) }
            if let fragment = element.id ?? (element.name == "a" ? element.attributes["name"] : nil),
               fragments[fragment] == nil {
                fragments[fragment] = index
            }
            guard element.name == "rb" || element.name == "rt" else { continue }
            let parent = Array(element.path.dropLast())
            var path = element.path
            while !path.isEmpty {
                path.removeLast()
                if let index = elementsByPath[path], elements[index].name == "ruby" {
                    let ruby = elements[index]
                    var pairing = rubyPairings[path] ?? RubyPairing(start: ruby.range.lowerBound)
                    if element.name == "rb" {
                        if parent == path || (parent.dropLast().elementsEqual(path)
                            && elementsByPath[parent].map({ elements[$0].name }) == "rbc") {
                            pairing.explicitBases.append(element.range.clamped(to: ruby.range))
                        }
                    } else {
                        let span = max(1, element.attributes["rbspan"].flatMap(Int.init) ?? 1)
                        if let base = pairing.nextBase(endingAt: min(element.range.lowerBound, ruby.range.upperBound),
                                                       parent: parent, span: span, in: body),
                           !base.isEmpty, let reading = element.auxiliaryText, !reading.string.isEmpty,
                           !formulas.contains(where: { base.overlaps($0.range) }) {
                            readings.append(RubyReading(path: element.path, base: base, text: reading))
                        }
                    }
                    rubyPairings[path] = pairing
                    break
                }
            }
        }
        self.fragments = fragments
        self.linkIndices = linkIndices
        rubyReadings = readings
    }

    private static func searchBodyRanges(in text: ReaderEPUBText, elements: [Element],
                                         hiddenSVGText: [Range<Int>]) -> [Range<Int>] {
        let descriptions = elements.compactMap { element -> Range<Int>? in
            guard element.namespace == ReaderEPUBMarkup.svgNamespace, svgDescriptionElements.contains(element.name),
                  !element.range.isEmpty else { return nil }
            return element.range
        }
        return paragraphs(in: text, omitting: descriptions + hiddenSVGText)
    }

    func narrationParagraphs() -> [Range<Int>] {
        Self.paragraphs(in: text, omitting: hiddenSVGText)
    }

    private static func paragraphs(in text: ReaderEPUBText, omitting rangesToOmit: [Range<Int>]) -> [Range<Int>] {
        guard !rangesToOmit.isEmpty else { return text.paragraphs }
        let excluded = rangesToOmit.sorted { $0.lowerBound < $1.lowerBound }

        // Keep the logical text and CFI offsets intact for accessibility and saved locations.
        // Split passages at unpainted text so a hit always maps back to a single range.
        var ranges: [Range<Int>] = []
        var next = 0
        for paragraph in text.paragraphs {
            var start = paragraph.lowerBound
            while next < excluded.count, excluded[next].lowerBound < paragraph.upperBound {
                let missing = excluded[next]
                if start < missing.lowerBound { ranges.append(start..<missing.lowerBound) }
                start = max(start, missing.upperBound)
                if start >= paragraph.upperBound { break }
                next += 1
            }
            if start < paragraph.upperBound { ranges.append(start..<paragraph.upperBound) }
        }
        return ranges
    }

    private static func svgTextRanges(in text: ReaderEPUBText, paths: Set<[Int]>) -> [Range<Int>] {
        guard !paths.isEmpty else { return [] }
        return text.plainTextRuns().compactMap { run in
            paths.contains(Array(run.path.dropLast())) ? run.range : nil
        }
    }

    func hiddenSVGTextRanges(using css: ReaderEPUBCSS) throws -> [Range<Int>] {
        guard elements.contains(where: {
            $0.namespace == ReaderEPUBMarkup.svgNamespace && ReaderEPUBMarkup.svgTextRoots.contains($0.name)
                && (!$0.range.isEmpty || $0.svgDefinitionRange != nil)
        }) else { return [] }
        return try Self.svgTextRanges(in: text, paths: fixedTextVisibility(using: css).hiddenSVG)
    }

    fileprivate func fixedTextVisibility(using css: ReaderEPUBCSS) throws
        -> (hiddenSVG: Set<[Int]>, omittedSVG: Set<[Int]>, omittedXHTML: Set<[Int]>) {
        guard css.hasDisplayOrVisibilityStyles else { return ([], [], []) }
        var displayNone: Set<[Int]> = []
        var visibilityHidden: Set<[Int]> = []
        var hiddenText: Set<[Int]> = []
        var textElements: Set<[Int]> = []
        var omittedText: Set<[Int]> = []
        var omittedXHTML: Set<[Int]> = []
        for element in elements {
            try Task.checkCancellation()
            let parent = Array(element.path.dropLast())
            let svg = element.namespace == ReaderEPUBMarkup.svgNamespace
            let style = svg ? css.svgDeclarations(for: element) : css.declarations(for: element)
            let display = style["display"] ?? (svg ? element.attributes["display"] : nil)
            let excluded = displayNone.contains(parent) || display?.lowercased() == "none"
            if excluded { displayNone.insert(element.path) }
            guard svg else {
                if excluded { omittedXHTML.insert(element.path) }
                continue
            }
            if textElements.contains(parent) {
                textElements.insert(element.path)
                if omittedText.contains(parent) || display?.lowercased() == "none" { omittedText.insert(element.path) }
            } else if ReaderEPUBMarkup.svgTextRoots.contains(element.name) {
                textElements.insert(element.path)
            }
            let visibility = style["visibility"] ?? element.attributes["visibility"]
            let visible = ReaderEPUBFixedPage.svgVisibility(visibility, inheriting: !visibilityHidden.contains(parent))
            if !visible { visibilityHidden.insert(element.path) }
            if (excluded || !visible), !element.range.isEmpty { hiddenText.insert(element.path) }
        }
        return (hiddenText, omittedText, omittedXHTML)
    }

    func searchPassages() -> [String] {
        let body = text.string as NSString
        return searchableBody.map { body.substring(with: NSRange($0)) } + rubyReadings.map(\.text.string)
    }

    func searchTarget(for hit: ReaderSearchHit) -> SearchTarget? {
        guard hit.passage >= 0, hit.range.location >= 0, hit.range.length > 0 else { return nil }
        func verifiedRange(in content: String, passage: Range<Int>) -> Range<Int>? {
            guard hit.range.location <= passage.count, hit.range.length <= passage.count - hit.range.location else { return nil }
            let start = passage.lowerBound + hit.range.location
            let range = start..<start + hit.range.length
            return (content as NSString).substring(with: NSRange(range)) == hit.match ? range : nil
        }
        if searchableBody.indices.contains(hit.passage) {
            return verifiedRange(in: text.string, passage: searchableBody[hit.passage]).map { .body(expandingFormulas(in: $0)) }
        }
        let index = hit.passage - searchableBody.count
        guard rubyReadings.indices.contains(index) else { return nil }
        let reading = rubyReadings[index]
        guard let range = verifiedRange(in: reading.text.string, passage: 0..<reading.text.length) else { return nil }
        return .ruby(.init(path: reading.path, base: reading.base, range: range))
    }

    func element(at path: [Int]) -> Element? {
        elementsByPath[path].map { elements[$0] }
    }

    func selectorElement(at path: [Int]) -> Element? {
        element(at: path) ?? omittedSelectorElements[path]
    }

    func word(at offset: Int, in bounds: Range<Int>? = nil) -> Range<Int>? {
        let limits = bounds ?? 0..<text.length
        guard limits.contains(offset) else { return nil }
        let paragraph = text.paragraphs.first { $0.contains(offset) }?.clamped(to: limits) ?? limits
        var language: String?
        if var path = text.sourcePoint(at: offset, affinity: .after)?.path {
            while language == nil {
                language = element(at: path)?.language
                if path.isEmpty { break }
                path.removeLast()
            }
        }
        return ReaderWordSelection.word(in: text.string, paragraph: paragraph, at: offset, language: language)
    }

    func element(withFragment fragment: String) -> Element? {
        fragments[fragment].map { elements[$0] }
    }

    func link(at offset: Int, affinity: ReaderEPUBAffinity) -> Link? {
        let character = affinity == .before ? offset - 1 : offset
        // Preserve document order so the last enclosing link still wins for nested markup.
        guard let index = linkIndices.last(where: { elements[$0].range.contains(character) }) else { return nil }
        return elements[index].link
    }

    func links(overlapping range: Range<Int>) -> [Element] {
        linkIndices.compactMap { elements[$0].range.overlaps(range) ? elements[$0] : nil }
    }

    func expandingFormulas(in range: Range<Int>) -> Range<Int> {
        if range.isEmpty {
            let offset = formulas.first { $0.range.contains(range.lowerBound) }?.range.lowerBound ?? range.lowerBound
            return offset..<offset
        }
        return formulas.reduce(range) { current, formula in
            guard range.overlaps(formula.range) else { return current }
            return min(current.lowerBound, formula.range.lowerBound)..<max(current.upperBound, formula.range.upperBound)
        }
    }

    func offset(for target: ReaderEPUBReference) -> Int? {
        if let fragment = target.fragment {
            return element(withFragment: fragment)?.range.lowerBound ?? logicalRange(for: fragment)?.lowerBound
        }
        guard let byte = target.sourceByte else { return 0 }
        guard let kindle, let markup = kindle.fragmentMarkup(from: byte) else { return nil }
        let raw = markup as NSString
        for match in Self.kindleMarker.matches(in: markup, range: NSRange(location: 0, length: raw.length)) {
            let attribute = raw.substring(with: match.range(at: 1)).lowercased()
            let quoted = match.range(at: 2)
            let value = raw.substring(with: quoted.location == NSNotFound ? match.range(at: 3) : quoted)
            if let element = elements.first(where: { element in
                attribute == "id" ? element.id == value : element.attributes[attribute] == value
            }) {
                return element.range.lowerBound
            }
        }
        return kindle.firstFragmentByte == byte ? 0 : nil
    }

    func navigationElement(for target: ReaderEPUBReference) -> Element? {
        guard let fragment = target.fragment else { return nil }
        if let element = element(withFragment: fragment) { return element }
        guard let cfi = ReaderEPUBCFI(fragment), cfi.end == nil, cfi.start.offset == nil,
              cfi.matchesPackage(packageSteps), logicalOffset(of: cfi.start, affinity: .after) != nil else { return nil }
        return element(at: cfi.start.steps.map(\.index))
    }

    private static let kindleMarker = try! NSRegularExpression(
        pattern: #"\s(id|name|aid)\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)

    func sourceRange(for range: Range<Int>, spineID: String) -> ReaderKF8SourceRange? {
        guard let start = kf8SourcePoint(at: range.lowerBound, affinity: .after, spineID: spineID) else { return nil }
        let end = range.isEmpty ? nil : kf8SourcePoint(at: range.upperBound, affinity: .before, spineID: spineID)
        guard range.isEmpty || end != nil else { return nil }
        return ReaderKF8SourceRange(start: start, end: end)
    }

    func logicalRange(for source: ReaderKF8SourceRange, spineID: String?) -> Range<Int>? {
        guard source.version == 1, let start = logicalPoint(for: source.start, affinity: .after, spineID: spineID) else { return nil }
        guard let end = source.end else { return start..<start }
        guard let finish = logicalPoint(for: end, affinity: .before, spineID: spineID), start < finish else { return nil }
        return start..<finish
    }

    func kf8SourcePoint(at offset: Int, affinity: ReaderEPUBAffinity, spineID: String) -> ReaderKF8SourcePoint? {
        guard let kindle, kindle.spineID == spineID, let kindleText,
              text.isScalarBoundary(offset), let point = text.sourcePoint(at: offset, affinity: affinity),
              let byte = kindleText.byte(at: point, affinity: affinity),
              let source = kindle.source(at: byte, affinity: affinity),
              logicalPoint(for: source, affinity: affinity, spineID: spineID) == offset else { return nil }
        return source
    }

    func logicalPoint(for source: ReaderKF8SourcePoint, affinity: ReaderEPUBAffinity, spineID: String?) -> Int? {
        guard let kindle, kindle.spineID == spineID, let kindleText,
              let byte = kindle.reconstructedByte(at: source, affinity: affinity),
              let point = kindleText.point(at: byte, affinity: affinity),
              let offset = text.logicalOffset(of: point, affinity: affinity), text.isScalarBoundary(offset),
              let boundary = text.sourcePoint(at: offset, affinity: affinity),
              kindleText.byte(at: boundary, affinity: affinity) == byte else { return nil }
        return offset
    }

    func selector(for range: Range<Int>) -> String? {
        let range = expandingFormulas(in: range)
        guard text.isScalarBoundary(range.lowerBound), text.isScalarBoundary(range.upperBound),
              let lower = text.sourcePoint(at: range.lowerBound, affinity: .after) else { return nil }
        let start = endpoint(lower)
        if range.isEmpty { return ReaderEPUBCFI(package: packageSteps, start: start).selector }
        guard let upper = text.sourcePoint(at: range.upperBound, affinity: .before), lower != upper else { return nil }
        return ReaderEPUBCFI(package: packageSteps, start: start, end: endpoint(upper)).selector
    }

    func pointSelector(at offset: Int, affinity: ReaderEPUBAffinity) -> String? {
        guard text.isScalarBoundary(offset), let point = text.sourcePoint(at: offset, affinity: affinity) else { return nil }
        let cfi = ReaderEPUBCFI(package: packageSteps, start: endpoint(point)).selector
        return logicalPoint(for: cfi, affinity: affinity) == offset ? cfi : nil
    }

    func logicalPoint(for selector: String, affinity: ReaderEPUBAffinity) -> Int? {
        guard let cfi = ReaderEPUBCFI(selector), cfi.end == nil, cfi.matchesPackage(packageSteps) else { return nil }
        return logicalOffset(of: cfi.start, affinity: affinity, source: assertionSource(for: cfi))
    }

    func logicalRange(for selector: String) -> Range<Int>? {
        guard let cfi = ReaderEPUBCFI(selector), cfi.matchesPackage(packageSteps) else { return nil }
        let source = assertionSource(for: cfi)
        guard let start = logicalOffset(of: cfi.start, affinity: .after, source: source) else { return nil }
        guard let end = cfi.end else { return start..<start }
        guard let finish = logicalOffset(of: end, affinity: .before, source: source), start < finish else { return nil }
        return start..<finish
    }

    private func assertionSource(for cfi: ReaderEPUBCFI) -> ReaderEPUBCFI.SourceText? {
        guard cfi.start.textAssertion != nil || cfi.end?.textAssertion != nil else { return nil }
        return try? cfiSource?.source()
    }

    private func endpoint(_ point: ReaderEPUBPoint) -> ReaderEPUBCFI.Endpoint {
        var path: [Int] = []
        let steps = point.path.map { index in
            path.append(index)
            return ReaderEPUBCFI.Step(index: index, id: element(at: path)?.id)
        }
        return ReaderEPUBCFI.Endpoint(steps: steps, offset: point.offset)
    }

    private func logicalOffset(of endpoint: ReaderEPUBCFI.Endpoint, affinity: ReaderEPUBAffinity,
                               source: ReaderEPUBCFI.SourceText? = nil) -> Int? {
        var path: [Int] = []
        var matchesPath = true
        for step in endpoint.steps {
            path.append(step.index)
            if let id = step.id, element(at: path)?.id != id {
                matchesPath = false
                break
            }
        }
        let affinity = endpoint.affinity ?? affinity
        func translated(_ point: ReaderEPUBPoint) -> Int? {
            guard let offset = text.logicalOffset(of: point, affinity: affinity), text.isScalarBoundary(offset) else { return nil }
            return offset
        }
        let point = ReaderEPUBPoint(path: path, offset: endpoint.offset ?? 0)
        if let assertion = endpoint.textAssertion {
            return source?.resolve(assertion, at: matchesPath ? point : nil, affinity: affinity, logicalOffset: translated)
        }
        guard matchesPath else { return nil }
        if path.last?.isMultiple(of: 2) == true, endpoint.offset == nil {
            return element(at: path)?.range.lowerBound
        }
        return translated(point)
    }
}

/// Pagination and illustration lookahead also read chapters outside the interactive loader.
/// Keep a small working set per open publication, without holding the lock during I/O or parsing.
final class ReaderEPUBParsedChapters: Sendable {
    private let entries = Mutex<[ReaderEPUBChapter]>([])

    func chapter(at index: Int) -> ReaderEPUBChapter? {
        entries.withLock { chapters in
            guard let position = chapters.firstIndex(where: { $0.spineIndex == index }) else { return nil }
            let chapter = chapters.remove(at: position)
            chapters.append(chapter)
            return chapter
        }
    }

    func insert(_ chapter: ReaderEPUBChapter, sourceBytes: Int) {
        // Skip very large documents and markup with unusually dense element trees.
        guard sourceBytes <= 512 * 1024, chapter.elements.count <= 4096 else { return }
        entries.withLock { chapters in
            guard !chapters.contains(where: { $0.spineIndex == chapter.spineIndex }) else { return }
            if chapters.count == 4 { chapters.removeFirst() }
            chapters.append(chapter)
        }
    }
}

extension ReaderEPUBPackage {
    func chapter(at spineIndex: Int) throws -> ReaderEPUBChapter {
        guard spine.indices.contains(spineIndex), let resource = contentResource(for: spine[spineIndex]) else {
            throw ReaderEPUBError.invalidPackage
        }
        try Task.checkCancellation()
        if let chapter = parsedChapters.chapter(at: spineIndex) { return chapter }
        return try chapter(at: spineIndex, using: resource, cache: parsedChapters)
    }

    // Probing fallback candidates must not populate the cache for the resolved spine.
    func chapter(at spineIndex: Int, using resource: Resource,
                 cache: ReaderEPUBParsedChapters? = nil) throws -> ReaderEPUBChapter {
        try Task.checkCancellation()
        guard let reference = resource.reference, let data = try data(for: reference) else {
            throw ReaderEPUBError.invalidPackage
        }
        var builder = ReaderEPUBChapterBuilder(reference: reference)
        let item = spine[spineIndex]
        let packageSteps = item.cfiSteps
        if resource.mediaType.hasPrefix("image/"), resource.mediaType != "image/svg+xml" {
            return builder.finish(spineIndex: spineIndex, packageSteps: packageSteps, imagePage: reference)
        }
        let mediaType = resource.mediaType
        let root = try ReaderEPUBMarkup.readChapter(data, mediaType: mediaType)
        if mediaType == "image/svg+xml",
           root.name != "svg" || (root.namespace != nil && root.namespace != ReaderEPUBMarkup.svgNamespace) {
            throw ReaderEPUBError.invalidPackage
        }
        let fixed = isFixedLayout(item, using: resource)
        let fixedPageSize = fixed ? fixedViewportFallback(for: item) : nil
        try builder.read(root, publicationLanguage: language, fixedMarkup: fixed,
                         stylesheetPublication: self, fixedPageSize: fixedPageSize)
        let chapter = builder.finish(spineIndex: spineIndex, packageSteps: packageSteps, imagePage: nil,
                                     fixedMarkup: fixed, fixedPageSize: fixedPageSize,
                                     cfiSource: sourceTextLoader(for: reference, mediaType: mediaType))
        try Task.checkCancellation()
        cache?.insert(chapter, sourceBytes: data.count)
        return chapter
    }
}

struct ReaderEPUBChapterBuilder {
    static let preferredSVGLanguages = Locale.preferredLanguages.map(normalizedLanguage)

    private struct ElementType: Hashable {
        let name: String
        let namespace: String?

        init(_ node: ReaderEPUBMarkup.Node) {
            name = node.name
            namespace = node.namespace
        }
    }

    struct Context {
        var language: String?
        var direction: String?
        var preservingWhitespace = false
        var inSVG = false
        var inSVGText = false
        var inSVGTextPath = false
        var inSVGDefinitions = false
        var inSVGFlow = false
        var inSVGFlowRegion = false
        var fixedMarkup = false
    }

    let reference: ReaderEPUBReference
    private let resolveReference: (String) -> ReaderEPUBReference?
    private let usesMobipocketAttributes: Bool
    private let svgLanguages: [String]
    private var text = ReaderEPUBTextBuilder()
    private var svgDefinitionText = ReaderEPUBTextBuilder()
    private var elements: [ReaderEPUBChapter.Element] = []
    private var formulas: [ReaderEPUBFormula] = []
    private var stylesheets: [ReaderEPUBChapter.Stylesheet] = []
    private var omittedSelectorElements: [[Int]: ReaderEPUBChapter.Element] = [:]
    private var viewport: String?
    private var hasViewport = false
    private var whitespaceModes: [[Int]: ReaderEPUBTextBuilder.Whitespace] = [:]
    private var usesFixedXHTMLWhitespace = false
    private var hiddenSVGTextPaths: Set<[Int]> = []
    private var omittedSVGTextPaths: Set<[Int]> = []
    private var omittedXHTMLTextPaths: Set<[Int]> = []
    private var objectImages: ReaderEPUBSVGResources?

    init(reference: ReaderEPUBReference, usesMobipocketAttributes: Bool = false,
         preferredSVGLanguages: [String] = ReaderEPUBChapterBuilder.preferredSVGLanguages,
         resolveReference: ((String) -> ReaderEPUBReference?)? = nil) {
        self.reference = reference
        self.usesMobipocketAttributes = usesMobipocketAttributes
        self.svgLanguages = preferredSVGLanguages.map(Self.normalizedLanguage)
        self.resolveReference = resolveReference ?? { ReaderEPUBReference(href: $0, from: reference.path) }
    }

    mutating func read(_ root: ReaderEPUBMarkup.Node, publicationLanguage: String?, fixedMarkup: Bool = false,
                       stylesheetPublication: (any ReaderReflowPublication)? = nil,
                       fixedPageSize: CGSize? = nil,
                       sharedStyles: [ReaderEPUBChapter.Stylesheet] = []) throws {
        let prologStylesheets: [ReaderEPUBChapter.Stylesheet] = root.name == "svg"
            ? root.prologStylesheets.compactMap { link in
                guard let target = resolveReference(link.href), target.fragment == nil else { return nil }
                return .resource(target, media: link.media)
            } : []
        stylesheets.append(contentsOf: prologStylesheets)
        text.tracksInlineWhitespace = fixedMarkup
        svgDefinitionText.tracksInlineWhitespace = fixedMarkup
        let context = Context(language: publicationLanguage, fixedMarkup: fixedMarkup)
        let objectImages = fixedMarkup ? stylesheetPublication.map(ReaderEPUBSVGResources.init(publication:)) : nil
        self.objectImages = objectImages
        try visit(root, path: [], inherited: context)
        guard fixedMarkup else { return }
        let hasSVGText = elements.contains {
            $0.namespace == ReaderEPUBMarkup.svgNamespace && ReaderEPUBMarkup.svgTextRoots.contains($0.name)
        }
        let hasXHTML = elements.contains { $0.namespace != ReaderEPUBMarkup.svgNamespace }
        guard hasSVGText || hasXHTML else { return }
        guard !stylesheets.isEmpty || !sharedStyles.isEmpty || elements.contains(where: { element in
            let inline = element.attributes["style"]
            if inline?.localizedCaseInsensitiveContains("white-space") == true
                || (hasXHTML && inline?.localizedCaseInsensitiveContains("display") == true) { return true }
            guard hasSVGText else { return false }
            // The containing XHTML may suppress an entire embedded SVG.
            return element.attributes["xml:space"] != nil || element.attributes["{http://www.w3.org/XML/1998/namespace}space"] != nil
                || element.attributes["white-space"] != nil || ["display", "visibility"].contains { property in
                    element.attributes[property] != nil || inline?.localizedCaseInsensitiveContains(property) == true
                }
        }) else { return }
        // Stylesheet selectors depend on the complete tree, including sheets following the text.
        // Rebuild source spans when fixed-page rules affect whitespace or suppress source content.
        var preview = self
        let chapter = preview.finish(spineIndex: 0, packageSteps: [], imagePage: nil, fixedMarkup: true,
                                     fixedPageSize: fixedPageSize, sharedStyles: sharedStyles)
        let css = if let stylesheetPublication { ReaderEPUBCSS(chapter: chapter, publication: stylesheetPublication) }
                  else { ReaderEPUBCSS(embeddedSVG: chapter) }
        let visibility = try chapter.fixedTextVisibility(using: css)
        let resolvesXHTML = hasXHTML && css.hasWhitespaceStyles
        guard resolvesXHTML || hasSVGText || !visibility.omittedXHTML.isEmpty else { return }
        var modes: [[Int]: ReaderEPUBTextBuilder.Whitespace] = [:]
        if resolvesXHTML || hasSVGText {
            for element in elements {
                try Task.checkCancellation()
                let svg = element.namespace == ReaderEPUBMarkup.svgNamespace
                let declarations = svg ? css.svgDeclarations(for: element) : css.declarations(for: element)
                let xml = svg ? element.attributes["xml:space"] ?? element.attributes["{http://www.w3.org/XML/1998/namespace}space"] : nil
                let inherited = modes[Array(element.path.dropLast())] ?? .normal
                let fallback: ReaderEPUBTextBuilder.Whitespace? = !svg && element.name == "pre" ? .preformatted : nil
                let mode = ReaderEPUBTextBuilder.Whitespace.resolve(css: declarations["white-space"], xml: xml,
                                                                   inherited: inherited, fallback: fallback)
                if mode != .normal { modes[element.path] = mode }
            }
        }
        guard resolvesXHTML || !visibility.omittedSVG.isEmpty || !visibility.omittedXHTML.isEmpty || elements.contains(where: {
            $0.namespace == ReaderEPUBMarkup.svgNamespace
                && (["tspan", "textpath", "a"].contains($0.name) || ReaderEPUBMarkup.svgTextRoots.contains($0.name)
                    || ReaderEPUBMarkup.svgFlowBlocks.contains($0.name) || ReaderEPUBMarkup.svgFlowSpans.contains($0.name))
                && modes[$0.path] != nil
        }) else {
            hiddenSVGTextPaths = visibility.hiddenSVG
            return
        }
        self = .init(reference: reference, usesMobipocketAttributes: usesMobipocketAttributes,
                     preferredSVGLanguages: svgLanguages, resolveReference: resolveReference)
        stylesheets = prologStylesheets
        text.tracksInlineWhitespace = fixedMarkup
        svgDefinitionText.tracksInlineWhitespace = fixedMarkup
        whitespaceModes = modes
        usesFixedXHTMLWhitespace = resolvesXHTML
        hiddenSVGTextPaths = visibility.hiddenSVG
        omittedSVGTextPaths = visibility.omittedSVG
        omittedXHTMLTextPaths = visibility.omittedXHTML
        self.objectImages = objectImages
        try visit(root, path: [], inherited: context)
    }

    mutating func finish(spineIndex: Int, packageSteps: [ReaderEPUBCFI.Step], imagePage: ReaderEPUBReference?,
                         fixedMarkup: Bool = false, fixedPageSize: CGSize? = nil, kindle: ReaderKF8Publication.Chapter? = nil,
                         kindleText: ReaderKF8TextSource? = nil, sharedStyles: [ReaderEPUBChapter.Stylesheet] = [],
                         sharedViewport: String? = nil,
                         cfiSource: ReaderEPUBCFI.SourceText.Loader? = nil) -> ReaderEPUBChapter {
        ReaderEPUBChapter(spineIndex: spineIndex, packageSteps: packageSteps, reference: reference, text: text.finish(),
                          svgDefinitionText: svgDefinitionText.finish(), elements: elements,
                          omittedSelectorElements: omittedSelectorElements, formulas: formulas,
                          stylesheets: sharedStyles + stylesheets, imagePage: imagePage, viewport: viewport ?? sharedViewport, fixedMarkup: fixedMarkup,
                          fixedPageSize: fixedPageSize, hiddenSVGTextPaths: hiddenSVGTextPaths,
                          kindle: kindle, kindleText: kindleText, cfiSource: cfiSource)
    }

    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption", "figure", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section",
        "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]
    fileprivate static func isBlock(_ name: String) -> Bool { blocks.contains(name) }
    private static let ignored: Set<String> = [
        "applet", "audio", "base", "button", "embed", "form", "frame", "frameset", "iframe", "input",
        "noscript", "param", "rp", "script", "select", "template", "textarea", "video"
    ]

    private static let svgAnimationElements: Set<String> = [
        "animate", "animatecolor", "animatemotion", "animatetransform", "discard", "set"
    ]
    private static let nonGraphicSVGChildren = svgAnimationElements.union(["defs", "desc", "metadata", "script", "style", "title", "view"])
    private static let svgExtensions: Set<String> = ["http://www.w3.org/1999/xhtml", "http://www.w3.org/1998/Math/MathML"]

    private static func normalizedLanguage(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private func matchesSVGConditions(_ node: ReaderEPUBMarkup.Node, supportsEmbeddedMarkup: Bool) -> Bool {
        if let required = node.attributes["requiredExtensions"] ?? node.attributes["requiredextensions"] {
            let extensions = required.split(whereSeparator: \.isWhitespace)
            guard supportsEmbeddedMarkup, !extensions.isEmpty,
                  extensions.allSatisfy({ Self.svgExtensions.contains(String($0)) }) else { return false }
        }
        if let required = node.attributes["systemLanguage"] ?? node.attributes["systemlanguage"] {
            return required.split(separator: ",").contains { entry in
                let tag = Self.normalizedLanguage(String(entry))
                return !tag.isEmpty && svgLanguages.contains { $0 == tag || $0.hasPrefix(tag + "-") }
            }
        }
        return true
    }

    private mutating func readBypassedSVGStyles(_ node: ReaderEPUBMarkup.Node) throws {
        try Task.checkCancellation()
        let name = node.name.lowercased()
        guard !Self.ignored.contains(name) else { return }
        if Self.svgAnimationElements.contains(name),
           node.namespace == nil || node.namespace == ReaderEPUBMarkup.svgNamespace { return }
        if name == "style" || name == "link" {
            readHeadContent(node)
        } else {
            for child in node.children { try readBypassedSVGStyles(child) }
        }
    }

    private static func selectorAttributes(of node: ReaderEPUBMarkup.Node)
        -> (attributes: [String: String], urls: [String: String]) {
        var attributes: [String: String] = [:]
        var urls: [String: String] = [:]
        for (key, value) in node.attributes {
            let local = key.split(whereSeparator: { $0 == ":" || $0 == "}" }).last?.lowercased() ?? key.lowercased()
            if ReaderEPUBChapter.Element.urlAttributes.contains(local) {
                // Match authored URLs as strings without exposing them to the drawing attributes.
                urls[key] = value
            } else if !local.hasPrefix("on") {
                attributes[key] = value
            }
        }
        return (attributes, urls)
    }

    private mutating func visit(_ node: ReaderEPUBMarkup.Node, path: [Int], inherited: Context,
                                surroundingText: (before: ReaderEPUBPoint, after: ReaderEPUBPoint)? = nil) throws {
        try Task.checkCancellation()
        let name = node.name.lowercased()
        if name == "head" {
            for child in node.children { readHeadContent(child) }
            return
        }
        if name == "style" || name == "link" || name == "meta" {
            readHeadContent(node)
            return
        }
        guard !Self.ignored.contains(name), node.attributes["hidden"] == nil else { return }

        let isSVG = node.namespace == ReaderEPUBMarkup.svgNamespace || (node.namespace == nil && (name == "svg" || inherited.inSVG))
        // Draw the authored base state. The parent still counts animation elements for source CFIs.
        if isSVG, Self.svgAnimationElements.contains(name) { return }
        let embedsMarkup = name == "foreignobject"
        if embedsMarkup, !isSVG || !inherited.fixedMarkup || inherited.inSVGDefinitions { return }
        let evaluatesSVGConditions = isSVG && inherited.fixedMarkup
        let supportsEmbeddedMarkup = !inherited.inSVGDefinitions
        let includeSVGContent = !evaluatesSVGConditions || matchesSVGConditions(node, supportsEmbeddedMarkup: supportsEmbeddedMarkup)
        if !includeSVGContent {
            try readBypassedSVGStyles(node)
            // Keep an empty SVG page's root for dimensions and viewport resolution.
            if !path.isEmpty { return }
        }
        let switchesArtwork = evaluatesSVGConditions && name == "switch"
        let selectedBranch = switchesArtwork && includeSVGContent ? node.children.first { child in
            (child.namespace == nil || child.namespace == ReaderEPUBMarkup.svgNamespace)
                && !Self.nonGraphicSVGChildren.contains(child.name.lowercased())
                && matchesSVGConditions(child, supportsEmbeddedMarkup: supportsEmbeddedMarkup)
        } : nil
        let svgText = isSVG && ReaderEPUBMarkup.svgTextRoots.contains(name)
        if inherited.inSVGText, ReaderEPUBChapter.svgDescriptionElements.contains(name) { return }
        var context = inherited
        context.inSVG = isSVG && !embedsMarkup
        context.inSVGFlow = isSVG && inherited.fixedMarkup && (inherited.inSVGFlow || name == "flowroot")
        context.inSVGFlowRegion = context.inSVGFlow && (inherited.inSVGFlowRegion || ReaderEPUBMarkup.svgFlowRegions.contains(name))
        context.inSVGText = isSVG && (inherited.inSVGText || svgText)
        context.inSVGTextPath = context.inSVGText && (inherited.inSVGTextPath || name == "textpath")
        context.inSVGDefinitions = isSVG && (inherited.inSVGDefinitions || name == "defs" || name == "symbol" || name == "clippath" || name == "mask" || name == "filter" || name == "pattern" || name == "marker" || name == "view"
                                             || ReaderEPUBSVGGradients.elementNames.contains(name))
        context.language = node.attributes["xml:lang"] ?? node.attributes["lang"] ?? inherited.language
        context.direction = node.attributes["dir"] ?? inherited.direction
        context.preservingWhitespace = whitespaceMode(of: node, inherited: inherited.preservingWhitespace)
        let math = name == "math" && (node.namespace == nil || node.namespace == "http://www.w3.org/1998/Math/MathML")
        let formulaImage = name == "img" && node.attributes["role"]?.split(whereSeparator: \.isWhitespace).contains("math") == true
        let omitsText = omittedSVGTextPaths.contains(path)
        let omitsXHTML = omittedXHTMLTextPaths.contains(path)
        let flowBlock = !omitsText && context.inSVGFlow && !context.inSVGFlowRegion && ReaderEPUBMarkup.svgFlowBlocks.contains(name)
        let block = !omitsXHTML && (Self.isBlock(name) || svgText || flowBlock || embedsMarkup
            || (math && node.attributes["display"] == "block"))
        if (svgText || flowBlock) && context.inSVGDefinitions { svgDefinitionText.finishParagraph() }
        if block && !context.inSVGDefinitions { text.finishParagraph() }
        let start = text.length
        let definitionStart = svgDefinitionText.length
        let elementIndex = elements.count
        let isAuxiliary = name == "rt" || name == "annotation" || name == "annotation-xml"
        var auxiliaryText: ReaderEPUBText?
        if isAuxiliary && !omitsXHTML {
            var builder = ReaderEPUBTextBuilder()
            try appendAuxiliary(node, path: path, to: &builder)
            auxiliaryText = builder.finish()
        }
        let selectors = Self.selectorAttributes(of: node)
        var attributes = selectors.attributes
        if isSVG, let href = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"] {
            let local = ReaderEPUBReference(href: href, from: reference.path)
            let textPath = name == "textpath" && local?.fragment != nil
            if textPath || name == "filter" || name == "feimage" || name == "pattern" || ReaderEPUBSVGGradients.elementNames.contains(name)
                || (name == "use" && local != nil) {
                attributes["href"] = href
            }
        }
        let artwork = name == "object" && !isSVG ? objectImage(for: node) : image(for: node)
        var childElementCount = 0
        var childTypeCounts: [ElementType: Int] = [:]
        for case .element(let child) in node.content {
            childElementCount += 1
            childTypeCounts[ElementType(child), default: 0] += 1
        }
        elements.append(.init(path: path, name: name, namespace: isSVG ? ReaderEPUBMarkup.svgNamespace : node.namespace,
                              attributes: attributes,
                              language: context.language, direction: context.direction, link: link(for: node),
                              image: artwork, auxiliaryText: auxiliaryText, range: start..<start,
                              selectorURLAttributes: selectors.urls, childElementCount: childElementCount))
        guard includeSVGContent else { return }
        // The children address the case where the embedded artwork cannot be displayed.
        if name == "object", artwork != nil { return }
        if math || formulaImage {
            guard !omitsXHTML else { return }
            let formula = try readFormula(node, path: path, display: block, surroundingText: surroundingText)
            formulas.append(formula)
            elements[elementIndex].range = formula.range
            if block { text.finishParagraph() }
            return
        } else if name == "br" {
            if !omitsXHTML { text.breakLine() }
        } else if !isAuxiliary {
            var childIndex = 0
            var childTypeIndexes: [ElementType: Int] = [:]
            var previousChunkLength = 0
            let ignoresRubySpacing = name == "rbc" || name == "rtc"
                || (name == "ruby" && node.children.contains { $0.name.lowercased() == "rb" || $0.name.lowercased() == "rbc" })
            for item in node.content {
                switch item {
                case .element(let child):
                    childIndex += 1
                    let type = ElementType(child)
                    childTypeIndexes[type, default: 0] += 1
                    let typePosition = (index: childTypeIndexes[type] ?? 1, count: childTypeCounts[type] ?? 1)
                    let step = childIndex * 2
                    let childPath = path + [step]
                    let elementCount = elements.count
                    if switchesArtwork, child !== selectedBranch, child.name.lowercased() != "defs" {
                        try readBypassedSVGStyles(child)
                    } else {
                        let before = ReaderEPUBPoint(path: path + [step - 1], offset: previousChunkLength)
                        let after = ReaderEPUBPoint(path: path + [step + 1], offset: 0)
                        try visit(child, path: childPath, inherited: context, surroundingText: (before, after))
                    }
                    if elements.count == elementCount {
                        // An authored sibling can influence CSS even when it contributes no layout or text.
                        let selectors = Self.selectorAttributes(of: child)
                        omittedSelectorElements[childPath] = .init(path: childPath, name: child.name.lowercased(),
                            namespace: child.namespace, attributes: selectors.attributes,
                            language: child.attributes["xml:lang"] ?? child.attributes["lang"] ?? context.language, direction: nil,
                            link: nil, image: nil, auxiliaryText: nil, range: 0..<0, selectorURLAttributes: selectors.urls,
                            typePosition: typePosition)
                    } else {
                        elements[elementCount].typePosition = typePosition
                    }
                    previousChunkLength = 0
                case .text(let value):
                    // CFI counts only element siblings. Character data lies between two even steps.
                    previousChunkLength += value.utf16.count
                    // Skipped text still counts toward its authored CFI offsets.
                    guard !switchesArtwork, !context.inSVGFlowRegion, !omitsText, !omitsXHTML else { continue }
                    if ignoresRubySpacing, value.allSatisfy(\.isWhitespace) { continue }
                    if context.inSVGFlow, ["flowroot", "flowdiv"].contains(name), value.allSatisfy(\.isWhitespace) { continue }
                    let sourcePath = path + [childIndex * 2 + 1]
                    if context.inSVGText, context.fixedMarkup {
                        let mode = whitespaceModes[path] ?? .normal
                        if context.inSVGDefinitions {
                            try svgDefinitionText.appendSVG(value, at: sourcePath, mode: mode, onPath: context.inSVGTextPath)
                        } else {
                            try text.appendSVG(value, at: sourcePath, mode: mode, onPath: context.inSVGTextPath)
                        }
                    } else if !context.inSVGDefinitions, !isSVG, usesFixedXHTMLWhitespace {
                        try text.appendFixedXHTML(value, at: sourcePath, mode: whitespaceModes[path] ?? .normal)
                    } else if !context.inSVGDefinitions {
                        try text.append(value, at: sourcePath, preservingWhitespace: context.preservingWhitespace)
                    } else if context.inSVGText {
                        try svgDefinitionText.append(value, at: sourcePath, preservingWhitespace: context.preservingWhitespace)
                    }
                }
            }
        }
        if context.inSVGFlow, !context.inSVGFlowRegion, !omitsText {
            if name == "flowline" {
                if context.inSVGDefinitions { svgDefinitionText.finishFlowLine() }
                else { text.finishFlowLine() }
            } else if name == "flowpara" {
                if context.inSVGDefinitions, definitionStart == svgDefinitionText.length {
                    svgDefinitionText.appendEmptyFlowParagraph()
                } else if !context.inSVGDefinitions, start == text.length {
                    text.appendEmptyFlowParagraph()
                }
            }
        }
        elements[elementIndex].range = text.contentRange(from: start)
        if context.inSVGDefinitions {
            let range = svgDefinitionText.contentRange(from: definitionStart)
            if !range.isEmpty || (context.inSVGFlow && name == "flowregionbreak") {
                elements[elementIndex].svgDefinitionRange = range
            }
            if svgText || flowBlock { svgDefinitionText.finishParagraph() }
        } else if block { text.finishParagraph() }
    }

    private static let xlinkHref = "{http://www.w3.org/1999/xlink}href"

    private mutating func readFormula(_ node: ReaderEPUBMarkup.Node, path: [Int], display: Bool,
                                     surroundingText: (before: ReaderEPUBPoint, after: ReaderEPUBPoint)?) throws -> ReaderEPUBFormula {
        let expression = try ReaderEPUBMathExpression.parse(node)
        let staticImage = node.firstDescendant { $0.name.lowercased() == "annotation-xml" }?
            .firstDescendant { ["img", "image"].contains($0.name.lowercased()) }
        let fallback = image(for: node) ?? node.attributes["altimg"].flatMap(resolveImage) ?? staticImage.flatMap(image(for:))
        let descriptions = [node.attributes["alttext"], node.attributes["alt"], node.attributes["aria-label"],
                            staticImage?.attributes["alt"], expression?.linearText]
        let description = descriptions.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.utf16.count <= 16_384 } ?? String(appLocalized: "Formula")
        let trailingLength: Int
        if case .text(let value) = node.content.last { trailingLength = value.utf16.count }
        else { trailingLength = 0 }
        // Generated descriptions have no source character offsets of their own.
        let first = ReaderEPUBPoint(path: path + [1], offset: 0)
        let last = ReaderEPUBPoint(path: path + [node.children.count * 2 + 1], offset: trailingLength)
        let boundaries = first == last ? surroundingText ?? (first, last) : (first, last)
        let range = text.appendAtomic(description, from: boundaries.0, to: boundaries.1)
        return ReaderEPUBFormula(range: range, display: display, expression: expression, fallbackImage: fallback, description: description)
    }

    private func whitespaceMode(of node: ReaderEPUBMarkup.Node, inherited: Bool) -> Bool {
        let declaration = node.attributes["style"]?.split(separator: ";").last { entry in
            entry.split(separator: ":", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == "white-space"
        }
        let value = declaration?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "pre", "pre-wrap", "break-spaces": return true
        case "normal", "nowrap", "pre-line": return false
        default: return node.name.lowercased() == "pre" || inherited
        }
    }

    private func appendAuxiliary(_ node: ReaderEPUBMarkup.Node, path: [Int], to builder: inout ReaderEPUBTextBuilder) throws {
        try Task.checkCancellation()
        var childIndex = 0
        for item in node.content {
            switch item {
            case .element(let child):
                childIndex += 1
                if !Self.ignored.contains(child.name.lowercased()) {
                    try appendAuxiliary(child, path: path + [childIndex * 2], to: &builder)
                }
            case .text(let value):
                try builder.append(value, at: path + [childIndex * 2 + 1], preservingWhitespace: false)
            }
        }
    }

    private mutating func readHeadContent(_ node: ReaderEPUBMarkup.Node) {
        let attributes = node.attributes
        let media = attributes["media"]
        switch node.name.lowercased() {
        case "style":
            stylesheets.append(.embedded(node.rawText, media: media))
        case "link":
            if attributes["rel"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("stylesheet") == true,
               let href = attributes["href"], let target = resolveReference(href) {
                stylesheets.append(.resource(target, media: media))
            }
        case "meta":
            if !hasViewport, attributes["name"]?.lowercased() == "viewport" {
                hasViewport = true
                viewport = attributes["content"]
            }
        default: break
        }
    }

    private func link(for node: ReaderEPUBMarkup.Node) -> ReaderEPUBChapter.Link? {
        guard node.name.lowercased() == "a" else { return nil }
        if usesMobipocketAttributes, let filepos = node.attributes["filepos"] {
            return resolveReference("filepos:\(filepos)").map(ReaderEPUBChapter.Link.book)
        }
        guard let href = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"],
              !href.isEmpty else { return nil }
        if let target = resolveReference(href) { return .book(target) }
        if let url = URL(string: href), ReaderExternalLink.isWebURL(url) { return .web(url) }
        return nil
    }

    private func objectImage(for node: ReaderEPUBMarkup.Node) -> ReaderEPUBReference? {
        guard let objectImages, let source = node.attributes["data"], !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let artwork = resolveImage(source), artwork.path != reference.path else { return nil }
        if let type = node.attributes["type"]?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !type.isEmpty, type != "application/octet-stream", !type.hasPrefix("image/") {
            return nil
        }
        return objectImages.supportsObjectImage(artwork) ? artwork : nil
    }

    private func image(for node: ReaderEPUBMarkup.Node) -> ReaderEPUBReference? {
        let target: String?
        switch node.name.lowercased() {
        case "img":
            if usesMobipocketAttributes, let index = node.attributes["recindex"] {
                target = "recindex:\(index)"
            } else { target = node.attributes["src"] }
        case "image": target = node.attributes["href"] ?? node.attributes[Self.xlinkHref] ?? node.attributes["xlink:href"]
        default: return nil
        }
        guard let target, !target.isEmpty else { return nil }
        return resolveImage(target)
    }

    private func resolveImage(_ target: String) -> ReaderEPUBReference? {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if ReaderEPUBReference.isDataURL(target) { return ReaderEPUBReference(inlineImageURL: target) }
        return resolveReference(target)
    }
}
