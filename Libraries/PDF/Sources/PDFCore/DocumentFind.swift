import Foundation

public let PDFDocumentFoundSelectionKey = "PDFDocumentFoundSelection"
public let PDFDocumentPageIndexKey = "PDFDocumentPageIndex"

extension Notification.Name {
    public static let PDFDocumentDidUnlock = Self("PDFDocumentDidUnlock")
    public static let PDFDocumentDidBeginFind = Self("PDFDidBeginDocumentFind")
    public static let PDFDocumentDidEndFind = Self("PDFDidEndDocumentFind")
    public static let PDFDocumentDidBeginPageFind = Self("PDFDidBeginPageFind")
    public static let PDFDocumentDidEndPageFind = Self("PDFDidEndPageFind")
    public static let PDFDocumentDidFindMatch = Self("PDFDidFindMatch")
}

@MainActor @objc public protocol PDFDocumentDelegate: NSObjectProtocol {
    @objc optional func documentDidUnlock(_ notification: Notification)
    @objc optional func `class`(forAnnotationType annotationType: String) -> AnyClass
    #if os(macOS)
    @objc(classForAnnotationClass:) optional func `class`(forAnnotationClass annotationClass: AnyClass) -> AnyClass
    #endif
    @objc optional func classForPage() -> AnyClass
    @objc optional func documentDidBeginDocumentFind(_ notification: Notification)
    @objc optional func documentDidEndDocumentFind(_ notification: Notification)
    @objc optional func documentDidBeginPageFind(_ notification: Notification)
    @objc optional func documentDidEndPageFind(_ notification: Notification)
    @objc optional func documentDidFindMatch(_ notification: Notification)
    @objc optional func didMatchString(_ instance: PDFSelection)
}

// Never share the mutable page/font caches of the live document with a worker.
private actor FindReader {
    private let data: Data
    private let identity: UUID
    private lazy var snapshot = try? PDFReadingSnapshot(document: openReadingSource(data, password: nil), identity: identity)

    init(data: Data, identity: UUID) {
        self.data = data
        self.identity = identity
    }

    func text(_ index: Int) -> PDFReadingPage? {
        guard !Task.isCancelled else { return nil }
        return try? snapshot?.text(index + 1)
    }
}

@MainActor final class DocumentFind {
    private weak var document: PDFDocument?
    private let source: PDFReadingSnapshot?
    private let worker: FindReader?
    private var task: Task<Void, Never>?

    init(document: PDFDocument, data: Data, reader: PDFReadingSnapshot?) {
        self.document = document
        source = reader
        // Passwords are not retained. Use the unlocked session one page at a time.
        worker = document.isEncrypted ? nil : reader.map { FindReader(data: data, identity: $0.identity) }
    }

    private var active: Bool {
        guard let document else { return false }
        return document.findSession === self && document.findSnapshot === source
    }

    private func emit(_ name: Notification.Name, _ info: [String: Any]? = nil) {
        guard let document else { return }
        let event = Notification(name: name, object: document, userInfo: info)
        let delegate = document.delegate
        switch name {
        case .PDFDocumentDidBeginFind: delegate?.documentDidBeginDocumentFind?(event)
        case .PDFDocumentDidEndFind: delegate?.documentDidEndDocumentFind?(event)
        case .PDFDocumentDidBeginPageFind: delegate?.documentDidBeginPageFind?(event)
        case .PDFDocumentDidEndPageFind: delegate?.documentDidEndPageFind?(event)
        case .PDFDocumentDidFindMatch: delegate?.documentDidFindMatch?(event)
        default: return
        }
        // A delegate may cancel or replace this session synchronously.
        if name == .PDFDocumentDidEndFind ? document.findSession == nil : active {
            NotificationCenter.default.post(event)
        }
    }

    func cancel() {
        task?.cancel()
        finish()
    }

    private func finish() {
        guard let document, document.findSession === self else { return }
        document.findSession = nil
        task = nil
        emit(.PDFDocumentDidEndFind)
    }

    func start(_ queries: [String], options: NSString.CompareOptions) {
        emit(.PDFDocumentDidBeginFind)
        guard active else { finish(); return }
        task = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            guard active, document?.allowsCopying == true, let count = document?.pageCount else { return }
            let terms = queries.filter { !$0.isEmpty }
            guard !terms.isEmpty else { return }
            let backwards = options.contains(.backwards)
            for index in stride(from: backwards ? count - 1 : 0, to: backwards ? -1 : count, by: backwards ? -1 : 1) {
                await Task.yield()
                guard active else { return }
                let info = [PDFDocumentPageIndexKey: NSNumber(value: index)]
                emit(.PDFDocumentDidBeginPageFind, info)
                guard active else { return }
                let decoded: PDFReadingPage?
                if let worker { decoded = await worker.text(index) }
                else { decoded = try? source?.text(index + 1) }
                guard active else { return }
                if let decoded {
                    let text = decoded.text as NSString
                    var prepared = false
                    var work = 0
                    for term in terms {
                        var range = NSRange(location: 0, length: text.length)
                        while range.length > 0 {
                            work += 1
                            if work.isMultiple(of: 64) { await Task.yield() }
                            guard active else { return }
                            let hit = text.range(of: term, options: options, range: range)
                            guard hit.location != NSNotFound, hit.length > 0 else { break }
                            guard let page = document?.page(at: index) else { return }
                            if !prepared {
                                source?.remember(decoded)
                                prepared = true
                            }
                            let match = PDFSelection([.init(page: page, range: hit)])
                            if let callback = document?.delegate?.didMatchString {
                                callback(match)
                            } else {
                                emit(.PDFDocumentDidFindMatch, [PDFDocumentFoundSelectionKey: match])
                            }
                            guard active else { return }
                            range = backwards ? NSRange(0..<hit.location) : NSRange(NSMaxRange(hit)..<text.length)
                        }
                    }
                }
                emit(.PDFDocumentDidEndPageFind, info)
                guard active else { return }
            }
        }
    }
}

@MainActor extension PDFDocument {
    public var isFinding: Bool { findSession != nil }

    public func cancelFindString() { findSession?.cancel() }

    public func beginFindString(_ string: String, withOptions options: NSString.CompareOptions = []) {
        beginFindStrings([string], withOptions: options)
    }

    public func beginFindStrings(_ strings: [String], withOptions options: NSString.CompareOptions = []) {
        cancelFindString()
        // An end observer may already have started a newer search.
        guard findSession == nil else { return }
        let session = DocumentFind(document: self, data: findData, reader: findSnapshot)
        findSession = session
        session.start(strings, options: options.intersection([.caseInsensitive, .literal, .backwards]))
    }
}
