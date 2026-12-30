import CoreGraphics
import Foundation
import PDFLabelCore
import PDFCatalogCore
import PDFObjectStore

public enum PDFOpenError: Error, Equatable {
    case passwordRequired, incorrectPassword
}

func authenticatePDF(_ document: CGPDFDocument, data: Data, password: String) -> PDFCredential? {
    guard !password.utf8.contains(0) else { return nil }
    let credential = PDFCredential(password)
    if password.withCString({ document.unlockWithPassword($0) }), document.isUnlocked { return credential }
    guard let legacy = credential.pdfDocEncoding(for: data),
          (legacy.bytes + [0]).withUnsafeBytes({ document.unlockWithPassword($0.bindMemory(to: CChar.self).baseAddress!) }),
          document.isUnlocked else { return nil }
    return legacy
}

@_spi(PDFRendering) public func openReadingSource(_ data: Data, password: String?) throws -> CGPDFDocument {
    let input: Data
    switch PDFProtection.specialMode(data) {
    case .certificate:
        throw PDFUnsupported("recipient identity required")
    case .packedPassword:
        let credential = password ?? ""
        guard !credential.utf8.contains(0),
              let opened = try? PDFProtection.openForEditing(data, ownerPassword: PDFCredential(credential))
        else { throw password == nil ? PDFOpenError.passwordRequired : PDFOpenError.incorrectPassword }
        input = opened.1
    case .authenticatedPassword,
         .embeddedPassword where password != nil:
        guard let password else { throw PDFOpenError.passwordRequired }
        guard !password.utf8.contains(0),
              let opened = try? PDFProtection.openForEditing(data, ownerPassword: PDFCredential(password))
        else { throw PDFOpenError.incorrectPassword }
        input = opened.1
    case .embeddedPassword, .embeddedCertificate:
        input = try PDFProtection.preview(data)
    case .standardPassword, nil: input = data
    }
    guard let provider = CGDataProvider(data: input as CFData), let source = CGPDFDocument(provider) else {
        throw PDFUnsupported("invalid document")
    }
    if !source.isUnlocked {
        guard let password else { throw PDFOpenError.passwordRequired }
        guard authenticatePDF(source, data: data, password: password) != nil else { throw PDFOpenError.incorrectPassword }
    }
    guard source.numberOfPages > 0 else { throw PDFUnsupported("empty document") }
    return source
}

/// A synchronous, non-Sendable reader for a single isolation domain, including
/// database transactions that cannot suspend. Page numbers are one-based.
public final class PDFReadingSnapshot {
    public let documentRef: PDFDocumentRef?
    private(set) var rendered: CGPDFDocument?
    private(set) var preparedSource = false
    var document: CGPDFDocument? {
        if let rendered { return rendered }
        guard let store = documentRef?.catalog.store else { return nil }
        // Materialize the permission-bound bridge only when a legacy resource
        // consumer actually needs it. Never retain an opening password.
        let input: Data
        if store.authenticatedProtection != nil, !preparedSource {
            guard let session = try? PDFProtection.session(for: store) else { return nil }
            input = session.1
        } else { input = store.source }
        guard let provider = CGDataProvider(data: input as CFData),
              let result = CGPDFDocument(provider), result.isUnlocked, result.numberOfPages == count else { return nil }
        rendered = result
        return result
    }

    public let count: Int
    let identity: UUID
    fileprivate let cache = PageFontCache()
    var namedTargets: [Data: List]?
    var pageNumbers: [Dict: Int]?
    private lazy var structure = documentRef.map(ReadingStructure.init) ?? document.map(ReadingStructure.init)
    private var recent = [PDFReadingPage]()
    fileprivate let usesZoom: Bool

    public let isEncrypted: Bool
    public let accessPermissions: PDFAccessPermissions
    public let allowsPrinting: Bool
    public let allowsCopying: Bool

    public convenience init(data: Data, password: String? = nil) throws {
        try self.init(data: data, password: password, identity: UUID())
    }

    convenience init(data: Data, password: String?, identity: UUID) throws {
        if let store = try? PDFObjectStore.reading(data) {
            self.init(reference: try PDFDocumentRef(store: store), identity: identity)
        } else if let mode = PDFProtection.specialMode(data) {
            if mode == .certificate { throw PDFUnsupported("recipient identity required") }
            if mode == .embeddedCertificate || (mode == .embeddedPassword && password == nil) {
                let preview = try PDFProtection.preview(data)
                self.init(reference: try PDFDocumentRef(data: preview), identity: identity)
                return
            }
            if mode == .authenticatedPassword && password == nil { throw PDFOpenError.passwordRequired }
            let secret = password ?? ""
            guard !secret.utf8.contains(0) else { throw PDFOpenError.incorrectPassword }
            do {
                let ref = try PDFDocumentRef(protected: data, password: secret)
                let prepared = mode == .standardPassword && secret.isEmpty &&
                    ref.catalog.store.authenticatedProtection?.readOnly == true
                self.init(reference: ref, identity: identity, preparedSource: prepared)
            } catch PDFObjectError.protectedDocument {
                throw password == nil ? PDFOpenError.passwordRequired : PDFOpenError.incorrectPassword
            }
        } else {
            try self.init(document: openReadingSource(data, password: password), identity: identity)
        }
    }

    // Validate a live page against its new revision without eagerly creating
    // the compatibility document. A previous borrowed page must be cleared.
    func binding(_ number: Int) throws -> CGPDFPage? {
        if let documentRef {
            guard documentRef.page(at: number) != nil else { throw PDFUnsupported("page index") }
            return rendered?.page(at: number)
        }
        return try source(number)
    }

    init(reference: PDFDocumentRef, identity: UUID = UUID(), preparedSource: Bool = false) {
        self.preparedSource = preparedSource
        self.identity = identity
        documentRef = reference
        count = reference.numberOfPages
        let protection = reference.catalog.store.authenticatedProtection
        isEncrypted = protection != nil
        accessPermissions = protection.map(PDFAccessPermissions.init(protection:)) ?? .unrestricted
        allowsPrinting = accessPermissions.includes(.allowsLowQualityPrinting)
        allowsCopying = accessPermissions.includes(.allowsContentCopying)
        usesZoom = reference.usesZoom
    }

    init(document source: CGPDFDocument, identity: UUID = UUID(), reference: PDFDocumentRef? = nil) {
        documentRef = reference
        self.identity = identity
        isEncrypted = source.isEncrypted
        accessPermissions = PDFAccessPermissions(document: source)
        allowsPrinting = source.allowsPrinting
        allowsCopying = source.allowsCopying
        rendered = source
        usesZoom = OptionalContent.usesZoom(source)
        count = source.numberOfPages
    }

    func source(_ number: Int) throws -> CGPDFPage {
        guard (1...count).contains(number), let page = document?.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        return page
    }

    private var fieldAccess: Bool?
    private var fieldCalculation: PDFFormCalculation?
    func editAccess() throws -> (allowsEditing: Bool, calculation: PDFFormCalculation?) {
        try Task.checkCancellation()
        guard !isEncrypted else { return (false, nil) }
        if let documentRef {
            if fieldAccess == nil { fieldAccess = try documentRef.inspectFields(calculation: &fieldCalculation) }
            if let fieldAccess { return (fieldAccess, fieldCalculation) }
        }
        let result = try PDFCatalogInspection(require(document))
        return (result.allowsEditing, result.calculation)
    }

    public func geometry(_ number: Int) throws -> PageGeometry {
        if let documentRef { return try PageGeometry(require(documentRef.page(at: number), "page index")) }
        return try PageGeometry(source(number))
    }

    var labels: [String] {
        if let documentRef { return documentRef.pageLabels }
        return document.flatMap { try? PDFPageLabels.display(in: $0) } ?? []
    }

    public func text(_ number: Int) throws -> PDFReadingPage { try text(number, displayWidth: nil) }

    fileprivate func text(_ number: Int, displayWidth width: CGFloat?) throws -> PDFReadingPage {
        try Task.checkCancellation()
        let displayWidth = usesZoom ? width : nil
        if let displayWidth, !displayWidth.isFinite || displayWidth <= 0 { throw PDFUnsupported("layer display width") }
        guard allowsCopying else { throw PDFUnsupported("copy denied") }
        if let page = recent.first(where: { $0.number == number && $0.displayWidth == displayWidth }) { return page }
        let native = documentRef?.page(at: number)
        let page = try native.map(ResourcePage.stored) ?? .borrowed(source(number))
        let geometry = try geometry(number)
        let index = try autoreleasepool {
            let engine = try PageProgram.interpret(page, geometry, cache, nil, reading: true,
                                                   displayZoom: displayWidth.map { $0 / geometry.size.width })
            return try PDFReadingPage(
                number: number, size: geometry.size, identity: identity,
                records: engine.records, spans: engine.spans, order: structure?.order(page, engine),
                displayWidth: displayWidth, imageAreas: engine.imageAreas)
        }
        try Task.checkCancellation()
        remember(index)
        return index
    }

    // Search may have decoded this page in a separate snapshot of the same revision.
    func remember(_ index: PDFReadingPage) {
        guard index.identity == identity else { return }
        recent.removeAll { $0.number == index.number && $0.displayWidth == index.displayWidth }
        if recent.count == 4 { recent.removeFirst() }
        recent.append(index)
    }
}

/// One immutable source revision. Indices are one-based and positions are
/// scoped to this instance. No display driver is created for text operations.
public actor PDFReadingDocument {
    public nonisolated let count: Int
    let snapshot: PDFReadingSnapshot
    private var identity: UUID { snapshot.identity }

    @_spi(PDFRendering) public nonisolated let usesZoomLayers: Bool
    public nonisolated let isEncrypted: Bool
    public nonisolated let accessPermissions: PDFAccessPermissions
    public nonisolated let allowsPrinting: Bool
    public nonisolated let allowsCopying: Bool

    public init(data: Data, password: String? = nil) throws {
        let snapshot = try PDFReadingSnapshot(data: data, password: password)
        usesZoomLayers = snapshot.usesZoom
        isEncrypted = snapshot.isEncrypted
        accessPermissions = snapshot.accessPermissions
        allowsPrinting = snapshot.allowsPrinting
        allowsCopying = snapshot.allowsCopying
        count = snapshot.count
        self.snapshot = snapshot
    }

    func source(_ number: Int) throws -> CGPDFPage { try snapshot.source(number) }
    public func geometry(_ number: Int) throws -> PageGeometry { try snapshot.geometry(number) }
    public func text(_ number: Int) throws -> PDFReadingPage { try snapshot.text(number) }

    @_spi(PDFRendering) public func text(_ number: Int, displayWidth: CGFloat?) throws -> PDFReadingPage {
        try snapshot.text(number, displayWidth: displayWidth)
    }

    /// Invalid optional numbering must not prevent reading the document.
    public func pageLabels() -> [String] {
        snapshot.labels
    }

    public func selection(from a: PDFTextPosition, to b: PDFTextPosition) throws -> [PDFTextFragment] {
        guard a.identity == identity, b.identity == identity else { throw PDFUnsupported("foreign text position") }
        guard a.displayWidth == b.displayWidth else { throw PDFUnsupported("mixed layer views") }
        guard abs(a.page - b.page) <= 4096 else { throw PDFUnsupported("selection page limit") }
        let (first, last) = (a.page, a.offset) <= (b.page, b.offset) ? (a, b) : (b, a)
        var result = [PDFTextFragment]()
        var budget = 250_000
        var bytesLeft = 16 << 20
        for number in first.page...last.page {
            let page = try text(number, displayWidth: first.displayWidth)
            let start = number == first.page ? first.offset : 0
            let end = number == last.page ? last.offset + 1 : page.text.utf8.count
            if let item = page.fragment(start..<end) {
                bytesLeft -= item.text.utf8.count
                guard bytesLeft >= 0 else { throw PDFUnsupported("selection text limit") }
                budget -= item.quads.count
                guard budget >= 0 else { throw PDFUnsupported("selection limit") }
                result.append(item)
            }
        }
        return result
    }

    public func word(at position: PDFTextPosition) throws -> PDFTextFragment? {
        try snapshot.word(at: position)
    }

    /// Streaming search keeps only a pattern-sized window of source positions.
    /// Treat line/page breaks as soft wraps; literal spaces are optional by policy.
    public func find(
        _ query: String, caseSensitive: Bool = false, ignoreSpaces: Bool = false,
        limit: Int = 500
    ) throws -> [PDFTextMatch] {
        try find(query, caseSensitive: caseSensitive, ignoreSpaces: ignoreSpaces, limit: limit, displayWidth: nil)
    }

    @_spi(PDFRendering) public func find(
        _ query: String, caseSensitive: Bool = false, ignoreSpaces: Bool = false,
        limit: Int = 500, displayWidth: CGFloat?
    ) throws -> [PDFTextMatch] {
        func fold(_ c: Character) -> String {
            if c.isNewline || (ignoreSpaces && c.isWhitespace) { return "" }
            let s = String(c).precomposedStringWithCompatibilityMapping
            return caseSensitive ? s : s.folding(options: .caseInsensitive, locale: nil)
        }
        guard query.utf8.count <= 4096, (1...10000).contains(limit) else { throw PDFUnsupported("search limit") }
        let needle = query.flatMap { Array(fold($0)) }
        if needle.isEmpty { return [] }
        var jump = Array(repeating: 0, count: needle.count)
        var j = 0
        for i in 1..<needle.count {
            while j > 0 && needle[i] != needle[j] { j = jump[j - 1] }
            if needle[i] == needle[j] { j += 1 }
            jump[i] = j
        }
        var matches = [PDFTextMatch]()
        var window = Array(repeating: PDFTextPosition(identity: identity, page: 1, offset: 0), count: needle.count)
        var cursor = 0
        j = 0
        for number in 1...count {
            let page = try text(number, displayWidth: displayWidth)
            if page.clusters.isEmpty {
                j = 0
                continue
            }
            var index = 0
            for i in page.text.indices {
                let offset = page.text.utf8.distance(from: page.text.startIndex, to: i)
                while index < page.clusters.count && page.clusters[index].utf8.upperBound <= offset { index += 1 }
                guard index < page.clusters.count else { break }
                let position = PDFTextPosition(
                    identity: identity, page: number, offset: page.clusters[index].utf8.lowerBound,
                    displayWidth: page.displayWidth)
                for character in fold(page.text[i]) {
                    window[cursor] = position
                    cursor = (cursor + 1) % needle.count
                    while j > 0 && needle[j] != character { j = jump[j - 1] }
                    if needle[j] == character { j += 1 }
                    if j == needle.count {
                        let hit = PDFTextMatch(start: window[cursor], end: position)
                        if matches.last != hit { matches.append(hit) }
                        if matches.count == limit { return matches }
                        j = jump[j - 1]
                    }
                }
            }
            try Task.checkCancellation()
        }
        return matches
    }
}

public struct PDFTextMatch: Equatable, Sendable {
    public let start, end: PDFTextPosition
}

#if os(macOS)
extension PDFPage {
    @_spi(PDFRendering) public func lookupFont(range: NSRange) -> (face: CGFont, size: CGFloat, baseline: CGFloat)? {
        guard range.location != NSNotFound, range.length > 0, let reading = try? readingPage(),
              let run = reading.styles.first(where: { NSIntersectionRange($0.range, range) == range }),
              let scope = run.style.face.lookupScope, let (face, baseline) = reader.cache.lookupFace(scope) else { return nil }
        return (face, run.style.size, baseline)
    }
}
#endif

extension PDFReadingSnapshot {
    public func word(at position: PDFTextPosition) throws -> PDFTextFragment? {
        guard position.identity == identity else { throw PDFUnsupported("foreign text position") }
        let page = try text(position.page, displayWidth: position.displayWidth)
        let bytes = page.text.utf8
        let index = bytes.index(bytes.startIndex, offsetBy: position.offset)
        var range = position.offset..<(position.offset + 1)
        page.text.enumerateSubstrings(
            in: page.text.startIndex..<page.text.endIndex, options: [.byWords, .substringNotRequired]
        ) {
            _, word, _, stop in
            if word.contains(index) {
                range =
                    bytes.distance(
                        from: bytes.startIndex, to: word.lowerBound)..<bytes.distance(
                        from: bytes.startIndex, to: word.upperBound)
                stop = true
            }
        }
        return page.fragment(range)
    }
}
