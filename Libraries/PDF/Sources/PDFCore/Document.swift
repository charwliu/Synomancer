import CoreGraphics
import Foundation
#if os(macOS)
import AppKit
#endif
import PDFCatalogCore
import PDFLabelCore
import PDFObjectStore
import Security

extension Notification.Name {
    public static let PDFDocumentDidBeginWrite = Self("PDFDidBeginDocumentWrite")
    public static let PDFDocumentDidEndWrite = Self("PDFDidEndDocumentWrite")
    public static let PDFDocumentDidBeginPageWrite = Self("PDFDidBeginPageWrite")
    public static let PDFDocumentDidEndPageWrite = Self("PDFDidEndPageWrite")
}

/// A matching certificate and private key for one PDF public-key recipient.
/// PKCS#8 input is unencrypted DER for X25519, X448 or SM2.
public struct PDFRecipientIdentity {
    let credential: PDFRecipient

    public init?(certificate: SecCertificate, privateKeyPKCS8: Data) {
        guard let value = try? PDFRecipient(certificate: certificate, privateKeyPKCS8: privateKeyPKCS8) else { return nil }
        credential = value
    }

    public init?(certificate: SecCertificate, privateKey: SecKey) {
        guard let value = try? PDFRecipient(certificate: certificate, privateKey: privateKey) else { return nil }
        credential = value
    }
}

public enum PDFDocumentPermissions: Int, Sendable {
    case none, user, owner
}

/// The file's permission bits are separate from the editor's ability to
/// preserve encryption, signatures and form semantics when saving.
public struct PDFAccessPermissions: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt
    public init?(rawValue: UInt) { self.rawValue = rawValue }
    private init(_ bits: UInt) { rawValue = bits }

    public static let allowsLowQualityPrinting = Self(1 << 0)
    public static let allowsHighQualityPrinting = Self(1 << 1)
    public static let allowsDocumentChanges = Self(1 << 2)
    public static let allowsDocumentAssembly = Self(1 << 3)
    public static let allowsContentCopying = Self(1 << 4)
    public static let allowsContentAccessibility = Self(1 << 5)
    public static let allowsCommenting = Self(1 << 6)
    public static let allowsFormFieldEntry = Self(1 << 7)

    static let unrestricted = Self(0xff)
    static let locked = Self(0)
    init(protection: PDFProtection) {
        guard protection.readOnly else { self = .unrestricted; return }
        let flags = protection.permissions
        // PDFKit exposes both print capabilities when bit 3 is set. The
        // print pipeline checks bit 12 separately before allowing 300 dpi.
        let grants: [Int32] = [4, 4, 8, 1024, 16, 512, 32, 256]
        self.init(grants.enumerated().reduce(UInt(0)) { mask, entry in
            flags & entry.element == entry.element ? mask | (1 << entry.offset) : mask
        })
    }
    init(document: CGPDFDocument) {
        self.init(document.isUnlocked ? UInt(document.accessPermissions.rawValue & 0xff) : 0)
    }

    func includes(_ bit: Self) -> Bool { rawValue & bit.rawValue != 0 }
}

public struct PDFDocumentWriteOption: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let burnInAnnotationsOption = Self(rawValue: "PDFDocumentBurnInAnnotationsOption")
    public static let ownerPasswordOption = Self(rawValue: "PDFDocumentOwnerPasswordOption")
    public static let userPasswordOption = Self(rawValue: "PDFDocumentUserPasswordOption")
    public static let accessPermissionsOption = Self(rawValue: "PDFDocumentAccessPermissionsOption")
    public static let saveTextFromOCROption = Self(rawValue: "PDFDocumentSaveTextFromOCROption")
    public static let saveImagesAsJPEGOption = Self(rawValue: "PDFDocumentSaveImagesAsJPEGOption")
    public static let optimizeImagesForScreenOption = Self(rawValue: "PDFDocumentOptimizeImagesForScreenOption")
}

/// Synchronous PDF client for one isolation domain. Public indices are zero-based,
/// text ranges use UTF-16 and geometry is in unrotated PDF user space.
public final class PDFDocument: NSObject, NSCopying {
    public private(set) var documentURL: URL?
    let identity = UUID()
    private(set) var pageOrderVersion: UInt64 = 0
    // The synchronous reader can also be owned by a worker. Only enter the
    // UI delegate on its executor, without passing the live reader to a task.
    private var pageFactory: (@MainActor @Sendable () -> PDFPage.Type?)?
    private var annotationFactory: (@MainActor @Sendable (String, String?) -> PDFAnnotation.Type?)?
    var usesAnnotationFactory: Bool { annotationFactory != nil && Thread.isMainThread }

    func annotationClass(for kind: String, field: String?) -> PDFAnnotation.Type {
        guard let annotationFactory, Thread.isMainThread else { return PDFAnnotation.self }
        return MainActor.assumeIsolated { annotationFactory(kind, field) } ?? PDFAnnotation.self
    }

    private var unlocked: (@MainActor @Sendable () -> Void)?
    @MainActor public weak var delegate: PDFDocumentDelegate? {
        didSet {
            guard delegate != nil else {
                annotationFactory = nil
                pageFactory = nil
                unlocked = nil
                return
            }
            annotationFactory = nil
            if delegate?.responds(to: #selector(PDFDocumentDelegate.class(forAnnotationType:))) == true {
                annotationFactory = { [weak self] kind, _ in
                    self?.delegate?.class?(forAnnotationType: kind) as? PDFAnnotation.Type
                }
            }
            #if os(macOS)
            if delegate?.responds(to: #selector(PDFDocumentDelegate.class(forAnnotationClass:))) == true {
                let modern = annotationFactory
                annotationFactory = { [weak self] kind, field in
                    if let result = modern?(kind, field), result != PDFAnnotation.self { return result }
                    return self?.delegate?.class?(forAnnotationClass: PDFAnnotation.legacyClass(for: kind, field: field)) as? PDFAnnotation.Type
                }
            }
            #endif
            pageFactory = { [weak self] in self?.delegate?.classForPage?() as? PDFPage.Type }
            unlocked = { [weak self] in
                guard let self else { return }
                delegate?.documentDidUnlock?(Notification(name: .PDFDocumentDidUnlock, object: self))
            }
        }
    }
    @MainActor var findSession: DocumentFind?
    var findData: Data { source }
    var findSnapshot: PDFReadingSnapshot? { reader }
    private var root: PDFOutline?
    private var loadedOutline = false
    private var replacedOutline = false
    private var pendingAttributes: [AnyHashable: Any]?

    public var documentAttributes: [AnyHashable: Any]? {
        get {
            guard !isLocked else { return nil }
            return pendingAttributes ?? PDFInfo.read(documentRef)
        }
        set {
            guard allowsDocumentChanges else { return }
            pendingAttributes = newValue ?? [:]
        }
    }

    public var outlineRoot: PDFOutline? {
        get {
            if !loadedOutline, let reader {
                root = try? PDFOutline.read(reader, in: self)
                loadedOutline = true
            }
            return root
        }
        set {
            guard newValue?.parent == nil, newValue?.owner == nil || newValue?.owner === self else { return }
            root?.owner = nil
            root = newValue
            root?.owner = self
            loadedOutline = true
            replacedOutline = true
        }
    }

    fileprivate private(set) var source: Data
    private var reference: CGPDFDocument?
    // An authenticated owner edits an in-memory revision. Every document
    // export must reapply its protection unless new credentials are supplied.
    private var protection: PDFProtection?
    private var securityMode: PDFProtection.Mode?
    private var authenticatedAttachments = false

    /// A public wrapper page can be visible while its embedded files remain locked.
    public var areEmbeddedFilesLocked: Bool {
        (securityMode == .embeddedPassword || securityMode == .embeddedCertificate) && !authenticatedAttachments
    }
    fileprivate var reader: PDFReadingSnapshot?
    private var pages = [Int: PDFPage]()
    // A copied page keeps its single-page editing context alive until insertion.
    fileprivate weak var standalone: PDFPage?
    private var livePages: [PDFPage] {
        if let standalone { return [standalone] }
        return Array(pages.values)
    }
    // Rebuild pending page boxes and rotations from one base so repeatedly turning a page
    // does not accumulate incremental revisions or duplicate widget edits.
    private var geometryBase: Data?
    private var turns = [Int: Int]()

    private typealias PageBoxes = [Int: [PDFDisplayBox: CGRect]]
    private var boxes = PageBoxes()

    private func applying(_ boxes: PageBoxes, to base: Data) throws -> Data {
        guard !boxes.isEmpty else { return base }
        let store = try PDFObjectStore(base)
        guard store.pages.count == pageCount else { throw PDFUnsupported("page count changed") }
        for (number, changes) in boxes {
            try Task.checkCancellation()
            let ref = store.pages[number - 1]
            var fields = try require(store.object(ref).dictionary)
            var patch = [String: Data]()
            for (box, rect) in changes {
                if rect == .zero {
                    fields.removeValue(forKey: box.key)
                } else {
                    let values = try [rect.minX, rect.minY, rect.maxX, rect.maxY].map(numberString)
                    patch[box.key] = Data("[\(values.joined(separator: " "))]".utf8)
                }
            }
            try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: patch))
        }
        return try store.export()
    }

    private func publish(_ base: Data, turns: [Int: Int], boxes: PageBoxes) throws {
        let boxed = try applying(boxes, to: base)
        let edits = turns.sorted { $0.key < $1.key }.map {
            PDFEdit(page: $0.key, action: .rotate(quarterTurns: $0.value))
        }
        let bytes = try edits.isEmpty ? boxed : PDFEditingDocument.applying(edits, to: boxed, calculation: nil)
        let snapshot = try PDFReadingSnapshot(data: bytes)
        guard snapshot.count == pageCount else { throw PDFUnsupported("page count changed") }
        // Resolve everything before updating live pages. Selections, links and
        // annotations retain the original Swift page objects in user space.
        let bindings = try livePages.map { ($0, try snapshot.binding($0.index + 1)) }
        try Task.checkCancellation()
        for number in boxes.keys { _ = try snapshot.geometry(number) }
        geometryBase = turns.isEmpty && boxes.isEmpty ? nil : base
        self.boxes = boxes
        self.turns = turns
        source = bytes
        reader = snapshot
        for (page, ref) in bindings {
            page.ref = ref
            page.reader = snapshot
            page.source = bytes
        }
    }

    fileprivate func rotate(_ page: PDFPage, to angle: Int) throws {
        guard angle.isMultiple(of: 90) else { throw PDFUnsupported("page rotation") }
        let delta = ((angle % 360 + 360) % 360 - page.rotation) / 90
        guard delta != 0 else { return }
        guard allowsDocumentAssembly else { throw PDFReadOnly() }
        let number = page.index + 1
        var pending = turns
        let value = (pending[number, default: 0] + delta + 4) % 4
        pending[number] = value == 0 ? nil : value
        try publish(geometryBase ?? source, turns: pending, boxes: boxes)
    }

    fileprivate func setBounds(_ rect: CGRect, for box: PDFDisplayBox, on page: PDFPage) throws {
        guard allowsDocumentAssembly else { throw PDFReadOnly() }
        if rect == .zero {
            guard box != .mediaBox else { throw PDFUnsupported("required media box") }
        } else {
            guard rect.width > 0, rect.height > 0, max(rect.width, rect.height) < 1e6,
                  box == .mediaBox || rect.intersects(page.bounds(for: .mediaBox))
            else { throw PDFUnsupported("page bounds") }
        }
        var pending = boxes
        pending[page.index + 1, default: [:]][box] = rect
        try publish(geometryBase ?? source, turns: turns, boxes: pending)
    }

    /// Restore selected form defaults atomically. The returned page indices are zero based.
    @discardableResult
    public func resetForm(_ action: PDFActionResetForm) throws -> IndexSet {
        guard permissionsStatus == .owner, accessPermissions.includes(.allowsFormFieldEntry), let reader,
              try reader.editAccess().allowsEditing else { throw PDFReadOnly() }
        let reset = try FormReset(action, document: require(reader.documentRef), live: livePages)
        try Task.checkCancellation()
        if !reset.edits.isEmpty {
            let bytes = try PDFEditingDocument.applying(reset.edits, to: geometryBase ?? source, calculation: nil)
            try publish(bytes, turns: turns, boxes: boxes)
        }
        for (mark, draft) in reset.drafts { mark.draft = draft }
        return reset.pages
    }

    func updateWidget(_ edit: PDFEdit) throws {
        guard permissionsStatus == .owner, accessPermissions.includes(.allowsFormFieldEntry), let reader else { throw PDFReadOnly() }
        let inspection = try reader.editAccess()
        guard inspection.allowsEditing || inspection.calculation != nil else { throw PDFReadOnly() }
        let bytes = try PDFEditingDocument.applying([edit], to: geometryBase ?? source,
                                                     calculation: inspection.calculation)
        try publish(bytes, turns: turns, boxes: boxes)
    }
    fileprivate lazy var labels = reader?.labels ?? []

    public override init() {
        source = Data()
        super.init()
    }

    /// Clone the live editing graph. Serializing first would lose incomplete
    /// drafts and turn an in-memory copy into a new file revision.
    public func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFDocument()
        result.source = source
        result.protection = protection
        result.securityMode = securityMode
        result.authenticatedAttachments = authenticatedAttachments
        result.documentURL = documentURL
        result.pendingAttributes = pendingAttributes?.mapValues { ($0 as? NSCopying)?.copy(with: zone) ?? $0 }
        result.geometryBase = geometryBase
        result.turns = turns
        result.boxes = boxes
        result.pageOrderVersion = pageOrderVersion
        if let reader {
            // Reuse immutable page bytes, with independent reader caches.
            // This also preserves an unlocked session without retaining a password.
            if let ref = reader.documentRef, !reader.isEncrypted || ref.catalog.store.authenticatedProtection != nil {
                result.reader = PDFReadingSnapshot(reference: ref, preparedSource: reader.preparedSource)
            } else if let native = reader.document {
                result.reference = native
                result.reader = PDFReadingSnapshot(document: native, reference: reader.documentRef)
            }
        } else if securityMode == nil, !empty, let provider = CGDataProvider(data: source as CFData) {
            result.reference = CGPDFDocument(provider)
        }
        for (index, page) in pages {
            guard let target = result.page(at: index) else { continue }
            target.displaysAnnotations = page.displaysAnnotations
            target.removed = page.removed.map { .init(index: $0.index) }
            target.marks = PDFAnnotation.duplicate(page.marks, on: target, from: self, into: result)
        }
        result.loadedOutline = loadedOutline
        result.replacedOutline = replacedOutline
        result.root = root?.duplicate(from: self, into: result)
        return result
    }

    private var empty: Bool { reference == nil && reader == nil && securityMode == nil }

    public convenience init?(url: URL) {
        guard url.isFileURL, let data = try? Data(contentsOf: url) else { return nil }
        self.init(data: data)
        documentURL = url
    }

    public init?(data: Data) {
        let bytes = data.startIndex == 0 ? data : Data(data)
        // Reject non-PDF drops before creating a native document. Allow
        // leading bytes before the header, as the native reader does.
        guard bytes.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else { return nil }
        if let store = try? PDFObjectStore.reading(bytes) {
            guard let ref = try? PDFDocumentRef(store: store) else { return nil }
            source = bytes
            reader = PDFReadingSnapshot(reference: ref)
            return
        }
        if let mode = PDFProtection.specialMode(bytes) {
            source = bytes
            securityMode = mode
            if mode == .packedPassword || mode == .standardPassword {
                if let ref = try? PDFDocumentRef(protected: bytes, password: ""),
                   ref.catalog.store.authenticatedProtection?.readOnly == true {
                    reader = PDFReadingSnapshot(reference: ref, preparedSource: mode == .standardPassword)
                }
            } else if mode == .embeddedCertificate || mode == .embeddedPassword {
                guard let preview = try? PDFProtection.preview(bytes),
                      let snapshot = try? PDFReadingSnapshot(data: preview) else { return nil }
                reader = snapshot
            }
            return
        }
        guard let provider = CGDataProvider(data: bytes as CFData), let ref = CGPDFDocument(provider),
              !ref.isUnlocked || ref.numberOfPages > 0 else { return nil }
        reference = ref
        source = bytes
        if ref.isUnlocked {
            guard let opened = try? PDFReadingSnapshot(data: bytes) else { return nil }
            reader = opened
        }
    }

    public var documentRef: PDFDocumentRef? { reader?.documentRef }
    @_spi(PDFRendering) public var renderingDocument: CGPDFDocument? { reader?.document ?? reference }
    private var version: (Int, Int) {
        // The locked document has no native reference and the restricted
        // reading copy has its own header. Report the original file version.
        if securityMode == .packedPassword || securityMode == .standardPassword, protection == nil, source.count >= 8,
           source[6] == UInt8(ascii: "."), (48...57).contains(source[5]), (48...57).contains(source[7]) {
            return (Int(source[5]) - 48, Int(source[7]) - 48)
        }
        var major: Int32 = 0, minor: Int32 = 0
        if let documentRef { return (documentRef.majorVersion, documentRef.minorVersion) }
        renderingDocument?.getVersion(majorVersion: &major, minorVersion: &minor)
        return (Int(major), Int(minor))
    }
    public var majorVersion: Int { version.0 }
    public var minorVersion: Int { version.1 }
    public var pageCount: Int { reader?.count ?? 0 }
    public var encryptionFilterNames: [String] { protection?.filterNames ?? [] }
    public var isLocked: Bool { !empty && reader == nil }
    public var isEncrypted: Bool { securityMode != nil || protection != nil || reference?.isEncrypted == true }
    public var permissionsStatus: PDFDocumentPermissions {
        if isLocked { return .none }
        // Core Graphics does not identify the credential used. An unrestricted
        // user password must not be interpreted as proof of ownership.
        return isEncrypted && protection == nil ? .user : .owner
    }
    public var accessPermissions: PDFAccessPermissions {
        empty ? .unrestricted : reader?.accessPermissions ?? .locked
    }
    public var allowsContentAccessibility: Bool { accessPermissions.includes(.allowsContentAccessibility) }
    public var allowsDocumentAssembly: Bool {
        accessPermissions.includes(.allowsDocumentAssembly) && allowsDocumentChanges
    }
    public var allowsCommenting: Bool {
        accessPermissions.includes(.allowsCommenting) && allowsDocumentChanges
    }
    public var allowsFormFieldEntry: Bool {
        if empty { return true }
        guard permissionsStatus == .owner, accessPermissions.includes(.allowsFormFieldEntry), let reader,
              let inspection = try? reader.editAccess() else { return false }
        return inspection.allowsEditing || inspection.calculation != nil
    }
    public var allowsCopying: Bool { empty || reader?.allowsCopying == true }
    public var allowsPrinting: Bool { empty || reader?.allowsPrinting == true }
    public var allowsDocumentChanges: Bool {
        if empty { return true }
        guard permissionsStatus == .owner, accessPermissions.includes(.allowsDocumentChanges), let reader else { return false }
        return (try? reader.editAccess().allowsEditing) == true
    }

    @discardableResult public func unlock(withIdentity identity: SecIdentity) -> Bool {
        unlock(withIdentities: [identity])
    }

    @discardableResult public func unlock(withIdentities identities: [SecIdentity]) -> Bool {
        guard (1...16).contains(identities.count) else { return false }
        var credentials = [PDFRecipientIdentity]()
        for identity in identities {
            var certificate: SecCertificate?
            var key: SecKey?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
                  SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess,
                  let certificate, let key, let credential = PDFRecipientIdentity(certificate: certificate, privateKey: key)
            else { return false }
            credentials.append(credential)
        }
        return unlock(withRecipientIdentities: credentials)
    }

    @discardableResult public func unlock(withCertificate certificate: SecCertificate, privateKey: SecKey) -> Bool {
        guard let identity = PDFRecipientIdentity(certificate: certificate, privateKey: privateKey) else { return false }
        return unlock(withRecipientIdentities: [identity])
    }

    @discardableResult public func unlock(withCertificate certificate: SecCertificate, privateKeyPKCS8: Data) -> Bool {
        guard let identity = PDFRecipientIdentity(certificate: certificate, privateKeyPKCS8: privateKeyPKCS8) else { return false }
        return unlock(withRecipientIdentities: [identity])
    }

    @discardableResult public func unlock(withRecipientIdentities credentials: [PDFRecipientIdentity]) -> Bool {
        guard (1...16).contains(credentials.count), securityMode == .certificate || securityMode == .embeddedCertificate,
              protection == nil, let session = try? PDFProtection.open(source, credentials: credentials.map(\.credential))
        else { return false }
        return install(session)
    }

    private func install(_ session: (PDFProtection, Data)) -> Bool {
        let (security, working) = session
        let wasLocked = isLocked
        guard let snapshot = try? PDFReadingSnapshot(data: working),
              wasLocked || snapshot.count == pageCount,
              let bindings = try? livePages.map({ ($0, try snapshot.binding($0.index + 1)) }) else { return false }
        if !security.readOnly {
            protection = security
            source = working
        }
        authenticatedAttachments = security.attachmentsOnly
        reader = snapshot
        reference = nil
        for (page, ref) in bindings {
            page.ref = ref
            page.reader = snapshot
            page.source = working
        }
        if wasLocked { notifyUnlocked() }
        return true
    }

    @discardableResult public func unlock(withPassword password: String) -> Bool {
        guard isEncrypted, protection == nil else { return !isLocked }
        guard !password.utf8.contains(0) else { return false }
        if securityMode == .standardPassword || securityMode == .packedPassword {
            do {
                let ref = try PDFDocumentRef(protected: source, password: password)
                let store = ref.catalog.store
                if store.authenticatedProtection?.readOnly == true {
                    if isLocked {
                        reader = PDFReadingSnapshot(reference: ref)
                        notifyUnlocked()
                    }
                    return true
                }
                if let session = try? PDFProtection.session(for: store) { return install(session) }
                // The credential was authenticated, but an unsupported stream may
                // prevent creating an editable copy. Preserve only the existing
                // restricted view, never the newly authenticated owner index.
                return reader?.documentRef?.catalog.store.authenticatedProtection?.readOnly == true
            } catch { return false }
        } else if let securityMode {
            guard securityMode == .embeddedPassword || securityMode == .authenticatedPassword,
                  let session = try? PDFProtection.openForEditing(source, ownerPassword: PDFCredential(password))
            else { return false }
            return install(session)
        }
        let wasLocked = isLocked
        // A document with an empty user password is already open. Authenticate
        // on a fresh reference so a failed owner upgrade cannot relock it.
        guard let provider = CGDataProvider(data: source as CFData),
              let candidate = CGPDFDocument(provider),
              let credential = authenticatePDF(candidate, data: source, password: password),
              candidate.numberOfPages > 0 else { return false }
        if candidate.accessPermissions.rawValue & 0xff == 0xff,
           let (security, working) = try? PDFProtection.openForEditing(source, ownerPassword: credential), !security.readOnly,
           let snapshot = try? PDFReadingSnapshot(data: working), snapshot.count == candidate.numberOfPages,
           let bindings = try? livePages.map({ ($0, try snapshot.binding($0.index + 1)) }) {
            protection = security
            source = working
            reader = snapshot
            for (page, ref) in bindings {
                page.ref = ref
                page.reader = snapshot
                page.source = working
            }
        } else if wasLocked {
            reader = PDFReadingSnapshot(document: candidate, reference: try? PDFDocumentRef(protected: source, password: password))
        }
        guard wasLocked else { return true }
        notifyUnlocked()
        return true
    }

    private func notifyUnlocked() {
        labels = reader?.labels ?? []
        let notification = Notification(name: .PDFDocumentDidUnlock, object: self)
        if let unlocked, Thread.isMainThread {
            MainActor.assumeIsolated { unlocked() }
        }
        NotificationCenter.default.post(notification)
    }

    public var pageClass: AnyClass { PDFPage.self }
    private var constructingPages = Set<Int>()

    public func page(at index: Int) -> PDFPage? {
        guard (0..<pageCount).contains(index), let reader else { return nil }
        if let standalone { return standalone }
        if let page = pages[index] { return page }
        let ref = reader.rendered?.page(at: index + 1)
        guard reader.documentRef != nil || ref != nil else { return nil }
        guard !constructingPages.contains(index) else { return nil }
        if let pageFactory, Thread.isMainThread {
            constructingPages.insert(index)
            defer { constructingPages.remove(index) }
            let subclass = MainActor.assumeIsolated { pageFactory() }
            guard reader === self.reader else { return nil }
            if let subclass, subclass != PDFPage.self {
                let page = subclass.init()
                // Both callbacks can change page order. Never attach a stale reference.
                guard reader === self.reader, page.document == nil else { return nil }
                page.context = nil
                page.document = self
                page.reader = reader
                page.ref = ref
                page.source = source
                page.index = index
                page.marks = nil
                page.removed = []
                pages[index] = page
                return page
            }
        }
        let page = PDFPage(document: self, reader: reader, ref: ref, index: index)
        pages[index] = page
        return page
    }

    public func index(for page: PDFPage) -> Int {
        page.document === self ? page.index : NSNotFound
    }

    /// Zero-based slot, including the end. A page still owned by a regular
    /// document is imported independently so both documents remain editable.
    public func insert(_ page: PDFPage, at index: Int) {
        try? insertPage(page, at: index)
    }

    public func insertPage(_ page: PDFPage, at index: Int) throws {
        guard standalone == nil, (0...pageCount).contains(index), allowsDocumentAssembly,
              !page.snapshotOnly, page.reader.allowsCopying, !page.reader.isEncrypted else { throw PDFReadOnly() }
        let incoming: Data
        if page.context != nil {
            // Keep pending edits on the same annotation objects, just like resident pages.
            incoming = page.source
        } else {
            guard let data = page.dataRepresentation else { throw PDFUnsupported("page export") }
            incoming = data
        }
        // Import through the same page-only graph copier even for the first
        // page. Never adopt another book's catalog, actions or file history.
        let imported = try PDFEditingDocument.inserting(incoming, into: empty ? PDFPage.blank : source,
                                                       at: index, group: nil, freshAnnotationNames: true,
                                                       intoEmptyDocument: empty)
        let bytes = try empty ? PDFEditingDocument.exportPages([1], from: imported) : imported
        var order = Array(0..<pageCount)
        order.insert(-1, at: index)
        try publishOrder(bytes, order: order, deleted: [:], inserted: page)
    }

    /// Import one complete page tree so that links between inserted pages,
    /// shared form fields and appearance resources retain their relationships.
    @_spi(PDFRendering) public func insertPages(from other: PDFDocument, at index: Int) throws {
        guard other !== self, standalone == nil, pageCount > 0, (0...pageCount).contains(index),
              allowsDocumentAssembly, other.allowsDocumentAssembly, other.allowsCopying,
              other.pageCount > 0 else { throw PDFReadOnly() }
        let bytes = try PDFEditingDocument.inserting(other.serialized(), into: source, at: index,
                                                     group: nil, freshAnnotationNames: true)
        var order = Array(0..<pageCount)
        // Negative slots have no corresponding live page in the host.
        order.insert(contentsOf: (1...other.pageCount).map { -$0 }, at: index)
        try publishOrder(bytes, order: order, deleted: [:])
    }

    @_spi(PDFRendering) public func applyPageOrder(_ order: [Int]) throws {
        guard standalone == nil, !order.isEmpty, Set(order).count == order.count,
              order.allSatisfy({ (0..<pageCount).contains($0) }),
              order.count == pageCount || order == order.sorted() else { throw PDFUnsupported("page order") }
        if !order.elementsEqual(0..<pageCount) { try organize(order) }
    }

    public func exchangePage(at indexA: Int, withPageAt indexB: Int) {
        guard indexA != indexB, (0..<pageCount).contains(indexA), (0..<pageCount).contains(indexB) else { return }
        var order = Array(0..<pageCount)
        order.swapAt(indexA, indexB)
        try? organize(order)
    }

    /// Incremental deletion preserves prior file revisions. Use redaction for sensitive content.
    public func removePage(at index: Int) {
        guard (0..<pageCount).contains(index) else { return }
        if pageCount == 1 {
            guard standalone == nil, allowsDocumentAssembly, !Task.isCancelled else { return }
            if pendingAttributes == nil { pendingAttributes = PDFInfo.read(documentRef) }
            pages[0]?.document = nil
            pages.removeAll()
            root?.owner = nil
            root = nil
            loadedOutline = false
            replacedOutline = false
            geometryBase = nil
            turns.removeAll()
            boxes.removeAll()
            labels = []
            source = Data()
            reference = nil
            reader = nil
            pageOrderVersion &+= 1
            return
        }
        try? organize((0..<pageCount).filter { $0 != index })
    }

    private func organize(_ order: [Int]) throws {
        guard allowsDocumentAssembly else { throw PDFReadOnly() }
        let removing = order.count < pageCount
        let bytes: Data
        let deleted: [Int: IndexSet]
        if removing {
            // Pruning can change outline ordinals. Apply any pending edits before
            // the writer removes obsolete destinations, then reload on demand.
            let dirty = try replacedOutline || root?.changed(in: self) == true
            let base = try dirty ? PDFEditingDocument.savingOutline(root, in: self, data: source) : source
            (bytes, deleted) = try PDFEditingDocument.retainingWithLinks(base, pages: order.map { $0 + 1 })
        } else {
            bytes = try PDFEditingDocument.reordering(source, pages: order.map { $0 + 1 })
            deleted = [:]
        }
        try publishOrder(bytes, order: order, deleted: deleted)
    }

    private func publishOrder(_ bytes: Data, order: [Int], deleted: [Int: IndexSet],
                              inserted: PDFPage? = nil) throws {
        let removing = order.count < pageCount
        let snapshot = try PDFReadingSnapshot(data: bytes)
        guard snapshot.count == order.count else { throw PDFUnsupported("page order") }
        let indices = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let bindings = try pages.compactMap { old, page -> (Int, PDFPage, CGPDFPage?)? in
            guard let index = indices[old] else { return nil }
            return (index, page, try snapshot.binding(index + 1))
        }
        let insertion = try indices[-1].map { ($0, try snapshot.binding($0 + 1)) }
        let newLabels = snapshot.labels
        try Task.checkCancellation()

        // Resolve all old destinations before changing the first page index.
        for (_, page, _) in bindings {
            page.remapAnnotations(indices, deleting: deleted[page.index] ?? [])
        }
        if removing {
            root?.owner = nil
            root = nil
            loadedOutline = false
            replacedOutline = false
            for (old, page) in pages where indices[old] == nil { page.document = nil }
        } else if let root {
            var pending = [root]
            while let node = pending.popLast() {
                node.navigation.remap(indices)
                pending.append(contentsOf: node.children)
            }
        }
        pages.removeAll(keepingCapacity: true)
        for (index, page, ref) in bindings {
            page.index = index
            page.ref = ref
            page.reader = snapshot
            page.source = bytes
            pages[index] = page
        }
        if let inserted, let (index, ref) = insertion, inserted.context != nil || inserted.document == nil {
            if let context = inserted.context {
                inserted.remapAnnotations([0: index], deleting: [])
                context.standalone = nil
                inserted.context = nil
            } else {
                // A detached page was serialized above, including draft edits.
                inserted.detachAnnotations()
            }
            inserted.document = self
            inserted.index = index
            inserted.ref = ref
            inserted.reader = snapshot
            inserted.source = bytes
            pages[index] = inserted
        }
        geometryBase = nil
        turns.removeAll()
        boxes.removeAll()
        pageOrderVersion &+= 1
        labels = newLabels
        source = bytes
        reader = snapshot
    }

    public var string: String? {
        guard allowsCopying else { return nil }
        var result = [String]()
        for i in 0..<pageCount {
            guard let value = page(at: i)?.string else { return nil }
            result.append(value)
        }
        return result.joined(separator: "\n")
    }

    public var selectionForEntireDocument: PDFSelection? {
        guard allowsCopying else { return nil }
        var parts = [PDFSelection.Part]()
        for index in 0..<pageCount {
            guard let page = page(at: index), let text = page.string else { return nil }
            if !text.isEmpty { parts.append(.init(page: page, range: NSRange(location: 0, length: text.utf16.count))) }
        }
        return parts.isEmpty ? nil : PDFSelection(parts)
    }

    public func findString(_ query: String, withOptions options: NSString.CompareOptions = []) -> [PDFSelection] {
        matches(query, from: nil, options: options, firstOnly: false)
    }

    public func findString(_ query: String, fromSelection selection: PDFSelection?,
                           withOptions options: NSString.CompareOptions = []) -> PDFSelection? {
        matches(query, from: selection, options: options, firstOnly: true).first
    }

    private func matches(_ query: String, from selection: PDFSelection?, options: NSString.CompareOptions,
                         firstOnly: Bool) -> [PDFSelection] {
        if let selection, selection.document !== self { return [] }
        guard allowsCopying, !query.isEmpty else { return [] }
        var result = [PDFSelection]()
        let reverse = options.contains(.backwards)
        let edge = reverse ? selection?.parts.first : selection?.parts.last
        let start = edge?.page.index ?? (reverse ? pageCount - 1 : 0)
        for i in stride(from: start, to: reverse ? -1 : pageCount, by: reverse ? -1 : 1) {
            guard let page = page(at: i), let string = page.string else { continue }
            let text = string as NSString
            var range = NSRange(location: 0, length: text.length)
            if let edge, page === edge.page {
                range = reverse ? NSRange(0..<edge.range.location) : NSRange(NSMaxRange(edge.range)..<text.length)
            }
            while range.length > 0 {
                let hit = text.range(of: query, options: options, range: range)
                guard hit.location != NSNotFound, hit.length > 0 else { break }
                if let match = page.selection(for: hit) {
                    result.append(match)
                    if firstOnly { return result }
                }
                range = reverse ? NSRange(location: 0, length: hit.location)
                    : NSRange(location: NSMaxRange(hit), length: text.length - NSMaxRange(hit))
                if options.contains(.anchored) { break }
            }
        }
        return result
    }

    public func selection(from first: PDFPage, at start: CGPoint, to last: PDFPage, at end: CGPoint) -> PDFSelection? {
        selection(from: first, at: start, to: last, at: end, with: .character)
    }

    public func selection(from first: PDFPage, at start: CGPoint, to last: PDFPage, at end: CGPoint,
                          with granularity: PDFSelectionGranularity) -> PDFSelection? {
        guard first.document === self, last.document === self,
              let a = first.selectionEndpoint(at: start, granularity: granularity),
              let b = last.selectionEndpoint(at: end, granularity: granularity) else { return nil }
        if (first.index, a.location, a.length) > (last.index, b.location, b.length) {
            return selection(first: last, lowerBound: b.location, last: first, upperBound: NSMaxRange(a))
        }
        return selection(first: first, lowerBound: a.location, last: last, upperBound: NSMaxRange(b))
    }

    public func selection(from first: PDFPage, atCharacterIndex start: Int,
                          to last: PDFPage, atCharacterIndex end: Int) -> PDFSelection? {
        guard first.document === self, last.document === self, start >= 0, end >= 0,
              start < first.numberOfCharacters, end < last.numberOfCharacters else { return nil }
        if (first.index, start) > (last.index, end) {
            return selection(from: last, atCharacterIndex: end, to: first, atCharacterIndex: start)
        }
        return selection(first: first, lowerBound: start, last: last, upperBound: end + 1)
    }

    private func selection(first: PDFPage, lowerBound: Int, last: PDFPage, upperBound: Int) -> PDFSelection? {
        var parts = [PDFSelection.Part]()
        for i in first.index...last.index {
            guard let page = page(at: i), let text = page.string else { return nil }
            let lower = i == first.index ? lowerBound : 0
            let upper = i == last.index ? upperBound : text.utf16.count
            if lower < upper { parts.append(.init(page: page, range: NSRange(location: lower, length: upper - lower))) }
        }
        return parts.isEmpty ? nil : PDFSelection(parts)
    }

    private var reportingWrite = false

    public func dataRepresentation() -> Data? { dataRepresentation(options: [:]) }

    // Only page assembly and burn-in traverse every page. Incremental writes
    // and internal snapshots do not publish document-write notifications.
    private func export(burn: Bool) throws -> Data {
        guard !reportingWrite else { throw PDFUnsupported("recursive document write") }
        let bytes = try workingRevision()
        guard burn || pageOrderVersion != 0 else { return bytes }
        let document = try PDFDocumentRef(data: bytes)
        guard document.numberOfPages == pageCount else { throw PDFUnsupported("export page count") }
        reportingWrite = true
        let center = NotificationCenter.default
        center.post(name: .PDFDocumentDidBeginWrite, object: self)
        defer {
            center.post(name: .PDFDocumentDidEndWrite, object: self)
            reportingWrite = false
        }
        func progress(_ index: Int, _ beginning: Bool) {
            center.post(name: beginning ? .PDFDocumentDidBeginPageWrite : .PDFDocumentDidEndPageWrite,
                        object: self, userInfo: [PDFDocumentPageIndexKey: index])
        }
        let range = 1...document.numberOfPages
        if burn {
            return try drawingSource(bytes, document: document, pages: range, printing: false,
                                     displayZoom: 1, burnIn: true, progress: progress) ?? bytes
        }
        // Page assembly is eager. Validate the final immutable page tree before
        // publication without populating the live document's page cache.
        for n in range {
            try Task.checkCancellation()
            progress(n - 1, true)
            defer { progress(n - 1, false) }
            guard document.page(at: n)?.dictionary != nil else { throw PDFUnsupported("export page") }
        }
        return bytes
    }

    /// Burn-in is a visual export. Earlier revisions can still contain editable
    /// annotations and original text. Use redaction to remove sensitive content.
    public func dataRepresentation(options: [AnyHashable: Any]) -> Data? {
        do {
            let request = try PDFWriteOptions(options)
            let security = try request.protection(reusing: protection)
            guard !request.burn || allowsDocumentChanges,
                  security == nil || permissionsStatus == .owner else { return nil }
            let bytes = try export(burn: request.burn)
            return try security?.seal(bytes) ?? bytes
        } catch { return nil }
    }

    public func serialized() throws -> Data {
        let bytes = try workingRevision()
        return try protection?.seal(bytes) ?? bytes
    }

    private func workingRevision() throws -> Data {
        guard !empty else { throw PDFUnsupported("empty document") }
        var edits = [PDFEdit]()
        var added = [PDFSnapshotAnnotation]()
        for page in livePages.sorted(by: { $0.index < $1.index }) {
            try page.collect(edits: &edits, added: &added)
        }
        let outlineChanged = try replacedOutline || root?.changed(in: self) == true
        let source = try WidgetDraft.adding(to: self.source, pages: livePages)
        if edits.isEmpty && added.isEmpty && !outlineChanged && pendingAttributes == nil { return source }
        guard allowsDocumentChanges, edits.count <= 4096 else { throw PDFReadOnly() }
        let base = try edits.isEmpty ? source : PDFEditingDocument.applying(edits, to: source, calculation: nil)
        let marked = try added.isEmpty ? base : PDFEditingDocument.snapshotting(base, removing: [:], adding: added)
        let outlined = try outlineChanged ? PDFEditingDocument.savingOutline(root, in: self, data: marked) : marked
        guard let pendingAttributes else { return outlined }
        return try PDFInfo.write(pendingAttributes, to: outlined)
    }

    @discardableResult public func write(to url: URL) -> Bool {
        write(to: url, withOptions: nil)
    }

    @discardableResult public func write(toFile path: String) -> Bool {
        write(toFile: path, withOptions: nil)
    }

    @discardableResult public func write(toFile path: String, withOptions options: [PDFDocumentWriteOption: Any]?) -> Bool {
        write(to: URL(fileURLWithPath: path), withOptions: options)
    }

    @discardableResult public func write(to url: URL, withOptions options: [PDFDocumentWriteOption: Any]?) -> Bool {
        guard url.isFileURL, !Task.isCancelled, let data = dataRepresentation(options: options ?? [:]) else { return false }
        do {
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }
}

public enum PDFDisplayBox: Int, Sendable {
    case mediaBox, cropBox, bleedBox, trimBox, artBox
    fileprivate var key: String {
        switch self {
        case .mediaBox: "MediaBox"
        case .cropBox: "CropBox"
        case .bleedBox: "BleedBox"
        case .trimBox: "TrimBox"
        case .artBox: "ArtBox"
        }
    }
    var box: CGPDFBox {
        switch self {
        case .mediaBox: .mediaBox
        case .cropBox: .cropBox
        case .bleedBox: .bleedBox
        case .trimBox: .trimBox
        case .artBox: .artBox
        }
    }
}

open class PDFPage: NSObject, NSCopying {
    #if os(macOS)
    open func draw(with box: PDFDisplayBox) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawContents(with: box, to: context)
    }

    open func transformContext(for box: PDFDisplayBox) {
        NSGraphicsContext.current?.cgContext.concatenate(transform(for: box))
    }
    #endif

    open func transform(_ context: CGContext, for box: PDFDisplayBox) {
        #if os(macOS)
        if type(of: self) != PDFPage.self {
            return PDFPageDrawing.withCurrentContext(context) { transformContext(for: box) }
        }
        #endif
        context.concatenate(transform(for: box))
    }

    open func draw(with box: PDFDisplayBox, to context: CGContext) {
        #if os(macOS)
        if type(of: self) != PDFPage.self {
            return PDFPageDrawing.withCurrentContext(context) { draw(with: box) }
        }
        #endif
        drawContents(with: box, to: context)
    }

    // Generate the single immutable US Letter template without a drawing
    // context. Each page receives its own reader and mutable editing state.
    static let blank: Data = {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources <<>> /Contents 4 0 R >>",
            // Some readers cannot copy zero-length streams on a subsequent save.
            "<< /Length 3 >>\nstream\nq Q\nendstream"
        ]
        var data = Data("%PDF-1.7\n".utf8)
        let size = objects.count + 1
        var xref = "xref\n0 \(size)\n0000000000 65535 f \n"
        for (i, body) in objects.enumerated() {
            xref += String(format: "%010lld 00000 n \n", Int64(data.count))
            data.append(Data("\(i + 1) 0 obj\n\(body)\nendobj\n".utf8))
        }
        data.append(Data("\(xref)trailer\n<< /Root 1 0 R /Size \(size) >>\nstartxref\n\(data.count)\n%%EOF\n".utf8))
        return data
    }()

    public required override init() {
        let owner = PDFDocument(data: Self.blank)!
        reader = owner.reader!
        ref = nil
        source = owner.source
        index = 0
        context = owner
        super.init()
        owner.standalone = self
    }

    public convenience init?(image: PDFThumbnailImage) {
        // The one-argument SDK initializer uses the platform image's point size.
        self.init(image: image, options: [.mediaBox: CGRect(origin: .zero, size: image.size), .upscaleIfSmaller: true])
    }

    public init?(image: PDFThumbnailImage, options: [ImageInitializationOption: Any] = [:]) {
        guard let data = try? ImagePage.make(image, options: options),
              let owner = PDFDocument(data: data), let snapshot = owner.reader,
              let page = snapshot.document?.page(at: 1) else { return nil }
        reader = snapshot
        ref = page
        source = data
        index = 0
        context = owner
        super.init()
        owner.standalone = self
    }

    fileprivate var context: PDFDocument?
    var editingDocument: PDFDocument? { document ?? context }

    public func copy(with zone: NSZone? = nil) -> Any {
        guard let data = dataRepresentation, let owner = PDFDocument(data: data),
              let snapshot = owner.reader, let page = snapshot.document?.page(at: 1) else {
            return PDFPage(readOnly: self)
        }
        let copy = PDFPage(document: owner, reader: snapshot, ref: page, index: 0)
        copy.displaysAnnotations = displaysAnnotations
        copy.context = owner
        owner.standalone = copy
        return copy
    }

    // NSCopying cannot throw. An unavailable export is a read-only view of
    // the committed revision and must never be imported with drafts missing.
    fileprivate private(set) var snapshotOnly = false
    private init(readOnly other: PDFPage) {
        snapshotOnly = true
        reader = other.reader
        ref = other.ref
        source = other.source
        index = other.index
        displaysAnnotations = other.displaysAnnotations
    }

    public fileprivate(set) weak var document: PDFDocument?
    fileprivate(set) var reader: PDFReadingSnapshot
    fileprivate var ref: CGPDFPage?
    fileprivate(set) var source: Data
    public var displaysAnnotations = true
    fileprivate(set) var index: Int
    var loadingAnnotations = false
    var marks: [PDFAnnotation]?
    struct RemovedAnnotation {
        var index: Int
        weak var instance: PDFAnnotation?
    }
    var removed = [RemovedAnnotation]()

    fileprivate init(document: PDFDocument, reader: PDFReadingSnapshot, ref: CGPDFPage?, index: Int) {
        self.document = document
        self.reader = reader
        self.ref = ref
        source = document.source
        self.index = index
    }

    public var pageRef: PDFPageRef? { reader.documentRef?.page(at: index + 1) }
    @_spi(PDFRendering) public var renderingPage: CGPDFPage? {
        if ref == nil { ref = reader.document?.page(at: index + 1) }
        return ref
    }
    public var rotation: Int {
        get { (Int(pageRef?.rotationAngle ?? renderingPage?.rotationAngle ?? 0) % 360 + 360) % 360 }
        set { try? setRotation(newValue) }
    }

    /// Use this form to distinguish an invalid angle or a read-only document.
    public func setRotation(_ angle: Int) throws {
        guard let document = editingDocument else { throw PDFReadOnly() }
        try document.rotate(self, to: angle)
    }

    public var label: String? {
        guard let labels = document?.labels, labels.indices.contains(index) else { return nil }
        return labels[index]
    }
    public func bounds(for box: PDFDisplayBox) -> CGRect {
        if let pageRef { return pageRef.getBoxRect(box).intersection(pageRef.getBoxRect(.mediaBox)) }
        guard let renderingPage else { return .zero }
        return renderingPage.getBoxRect(box.box).intersection(renderingPage.getBoxRect(.mediaBox))
    }

    /// Unrotated PDF user coordinates. A zero rectangle removes an optional page box.
    public func setBounds(_ bounds: CGRect, for box: PDFDisplayBox) {
        try? editingDocument?.setBounds(bounds, for: box, on: self)
    }

    public func readingPage() throws -> PDFReadingPage { try reader.text(index + 1) }
    public var string: String? { try? readingPage().text }
    public var numberOfCharacters: Int { (try? readingPage().utf16Count) ?? 0 }
}
