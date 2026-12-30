import CoreGraphics
import Foundation
import PDFCatalogCore
import GraphicsCoreCG
import struct GraphicsCore.Point2D

/// Swift PDFKit boundary for an omitted XYZ operand. Never write this as a PDF number.
public let kPDFDestinationUnspecifiedValue = CGFloat(Float.greatestFiniteMagnitude)

func destinationCoordinate(_ array: List, _ index: Int) throws -> Double {
    if CGPDFArrayGetNull(array, index) { return Double(kPDFDestinationUnspecifiedValue) }
    return try number(array, index)
}

func destinationOperand(_ value: CGFloat) throws -> String {
    try value == kPDFDestinationUnspecifiedValue ? "null" : numberString(value)
}

public final class PDFDestination: NSObject, NSCopying {
    public private(set) weak var page: PDFPage?
    public let point: CGPoint
    public var zoom: CGFloat = kPDFDestinationUnspecifiedValue

    public init(page: PDFPage, at point: CGPoint) {
        self.page = page
        self.point = point
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        PDFDestination(copying: self, remapping: nil)
    }

    public func compare(_ destination: PDFDestination) -> ComparisonResult {
        guard let page, let other = destination.page, let document = page.document,
              other.document === document else {
            NSException(name: .invalidArgumentException, reason: "Destinations must belong to the same document",
                        userInfo: nil).raise()
            return .orderedSame
        }
        if page !== other {
            return document.index(for: page) < document.index(for: other) ? .orderedAscending : .orderedDescending
        }
        func height(_ y: CGFloat) -> CGFloat {
            y == kPDFDestinationUnspecifiedValue ? page.bounds(for: .mediaBox).maxY : y
        }
        let a = height(point.y), b = height(destination.point.y)
        if a == b { return .orderedSame }
        return a > b ? .orderedAscending : .orderedDescending
    }

    fileprivate init(copying other: PDFDestination, remapping documents: (PDFDocument, PDFDocument)?) {
        point = other.point
        zoom = other.zoom
        if let (source, target) = documents {
            if let old = other.page, old.document === source { page = target.page(at: old.index) }
        } else {
            page = other.page
        }
    }
}

public class PDFAction: NSObject {
    public let type: String
    fileprivate init(_ type: String) { self.type = type }
}

public final class PDFActionGoTo: PDFAction {
    public var destination: PDFDestination

    public init(destination: PDFDestination) {
        self.destination = destination
        super.init("GoTo")
    }
}

public final class PDFActionResetForm: PDFAction, NSCopying {
    public var fields: [String]?
    public var fieldsIncludedAreCleared = true

    public init() { super.init("ResetForm") }

    public func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFActionResetForm()
        result.fields = fields
        result.fieldsIncludedAreCleared = fieldsIncludedAreCleared
        return result
    }
}

public final class PDFActionRemoteGoTo: PDFAction, NSCopying {
    public var pageIndex: Int
    public var point: CGPoint
    public var url: URL

    public init(pageIndex: Int, at point: CGPoint, fileURL url: URL) {
        self.pageIndex = pageIndex
        self.point = point
        self.url = url
        super.init("GoToR")
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        PDFActionRemoteGoTo(pageIndex: pageIndex, at: point, fileURL: url)
    }
}

/// Data only. Loading a document never opens a second file or clears a field.
public enum PDFLinkAction: Equatable, Sendable {
    case resetForm(fields: [String]?, included: Bool)
    case remote(pageIndex: Int, point: Point2D, fileURL: URL)

    static func read(_ item: Dict, base: URL?) throws -> Self? {
        guard let a = dict(item, "A") else { return nil }
        switch name(a, "S") {
        case "ResetForm":
            guard let reset = PDFCatalogInspection.resetFields(a) else { return nil }
            return .resetForm(fields: reset.fields, included: reset.included)
        case "GoToR":
            let spec = dict(a, "F") ?? a
            guard !has(spec, "FS"), !has(spec, "EF"),
                  let path = string(spec, "UF", limit: 16386) ?? string(spec, "F", limit: 16386),
                  !path.isEmpty, !path.contains("\0"), !path.contains("://"),
                  let d = list(a, "D"), CGPDFArrayGetCount(d) == 5 else { return nil }
            var index = 0
            var mode: UnsafePointer<CChar>?
            guard CGPDFArrayGetInteger(d, 0, &index), CGPDFArrayGetName(d, 1, &mode),
                  let mode, String(cString: mode) == "XYZ" else { return nil }
            let url: URL
            if path.hasPrefix("/") {
                url = URL(fileURLWithPath: path, isDirectory: false)
            } else {
                guard let base, base.isFileURL else { return nil }
                url = base.deletingLastPathComponent().appendingPathComponent(path, isDirectory: false)
            }
            return try .remote(pageIndex: index, point: Point2D(x: destinationCoordinate(d, 2), y: destinationCoordinate(d, 3)), fileURL: url)
        default: return nil
        }
    }

    static func read(_ item: PDFObjectRef, base: URL?) -> Self? {
        guard let action = item["A"] else { return nil }
        switch action["S"]?.name {
        case "ResetForm":
            guard let keys = action.value.dictionary,
                  keys["Flags"] == nil || action["Flags"]?.integer != nil else { return nil }
            let flags = action["Flags"]?.integer ?? 0
            guard flags == 0 || flags == 1 else { return nil }
            if keys["Fields"] == nil { return .resetForm(fields: nil, included: flags == 0) }
            guard let fields = action["Fields"], let count = fields.value.array?.count, count <= 4096 else { return nil }
            var names = [String](), remaining = 65536
            for index in 0..<count {
                guard let bytes = try? fields[index]?.stringBytes(limit: 32778), bytes.count <= 8194,
                      let name = try? PageSpan.decodePDFString(bytes), !name.isEmpty,
                      name.utf8.count <= 4096, !name.contains("\0") else { return nil }
                remaining -= name.utf8.count
                guard remaining >= 0 else { return nil }
                names.append(name)
            }
            return .resetForm(fields: names, included: flags == 0)
        case "GoToR":
            guard let spec = action["F"], spec.value.dictionary?["FS"] == nil, spec.value.dictionary?["EF"] == nil,
                  let path = spec["UF"]?.text ?? spec["F"]?.text ?? spec.text,
                  !path.isEmpty, !path.contains("\0"), !path.contains("://"), path.utf8.count <= 8192,
                  let d = action["D"], d.count == 5, let index = d[0]?.integer, d[1]?.name == "XYZ",
                  let x = d.coordinate(2), let y = d.coordinate(3) else { return nil }
            let url: URL
            if path.hasPrefix("/") { url = URL(fileURLWithPath: path, isDirectory: false) }
            else if let base, base.isFileURL {
                url = base.deletingLastPathComponent().appendingPathComponent(path, isDirectory: false)
            } else { return nil }
            return .remote(pageIndex: index, point: Point2D(x: x, y: y), fileURL: url)
        default: return nil
        }
    }

    func encodedAction() throws -> String {
        switch self {
        case .resetForm(let fields, let included):
            var body = "<< /S /ResetForm /Flags \(included ? 0 : 1)"
            if let fields {
                guard fields.count <= 4096, fields.allSatisfy({ !$0.isEmpty && !$0.contains("\0") && $0.utf8.count <= 4096 }),
                      fields.reduce(0, { $0 + $1.utf8.count }) <= 65536 else { throw PDFUnsupported("reset fields") }
                body += try " /Fields [" + fields.map(stringToken).joined(separator: " ") + "]"
            }
            return body + " >>"
        case .remote(let page, let point, let url):
            // Explicitly relative file URLs travel with the document.
            let path = url.baseURL == nil ? url.path(percentEncoded: false) : url.relativePath
            guard (0...Int(Int32.max)).contains(page), url.isFileURL, url.host?.isEmpty != false,
                  url.query == nil, url.fragment == nil, !path.isEmpty, !path.contains("\0"), !path.contains("://"),
                  path.utf8.count <= 8192 else { throw PDFUnsupported("remote destination") }
            let unicode = try stringToken(path)
            let file = "<" + path.utf8.map { String(format: "%02X", $0) }.joined() + ">"
            let xy = try destinationOperand(point.x) + " " + destinationOperand(point.y)
            return "<< /S /GoToR /F << /Type /Filespec /F \(file) /UF \(unicode) >> /D [\(page) /XYZ \(xy) 0] >>"
        }
    }
}

extension PDFAction {
    func linkAction() throws -> PDFLinkAction {
        if let reset = self as? PDFActionResetForm {
            return .resetForm(fields: reset.fields, included: reset.fieldsIncludedAreCleared)
        }
        if let remote = self as? PDFActionRemoteGoTo {
            return try .remote(pageIndex: remote.pageIndex, point: GraphicsCG.point(remote.point), fileURL: remote.url)
        }
        throw PDFUnsupported("unsupported widget action")
    }
}

public enum PDFActionNamedName: Int, Sendable {
    case none = 0, nextPage, previousPage, firstPage, lastPage, goBack, goForward
    case goToPage, find, print, zoomIn, zoomOut

    // The PDF names differ from the Swift cases, notably PrevPage and ZoomViewIn.
    private static let tokens = ["", "NextPage", "PrevPage", "FirstPage", "LastPage", "GoBack",
                                 "GoForward", "GoToPage", "Find", "Print", "ZoomViewIn", "ZoomViewOut"]

    static func read(_ item: PDFObjectRef) -> Self? {
        guard let action = item["A"], action["S"]?.name == "Named",
              let token = action["N"]?.name, let index = tokens.firstIndex(of: token), index > 0 else { return nil }
        return Self(rawValue: index)
    }

    static func read(_ dictionary: Dict) -> Self? {
        guard let action = dict(dictionary, "A"), name(action, "S") == "Named",
              let token = name(action, "N"), let index = tokens.firstIndex(of: token), index > 0 else { return nil }
        return Self(rawValue: index)
    }

    func encodedAction() throws -> String {
        guard self != .none else { throw PDFUnsupported("empty named action") }
        return "<< /S /Named /N /\(Self.tokens[rawValue]) >>"
    }
}

/// Inert navigation data. Copying or reading an action never follows /Next.
public final class PDFActionNamed: PDFAction, NSCopying {
    public var name: PDFActionNamedName

    public init(name: PDFActionNamedName) {
        self.name = name
        super.init("Named")
    }

    public func copy(with zone: NSZone? = nil) -> Any { PDFActionNamed(name: name) }
}

public final class PDFActionURL: PDFAction {
    public var url: URL?

    public init(url: URL) {
        self.url = url
        super.init("URI")
    }

    fileprivate init(copying other: PDFActionURL) {
        url = other.url
        super.init("URI")
    }
}

/// Keep the original PDF action bytes when the caller has not changed the
/// target. This also preserves named destinations and non-XYZ fit modes.
enum NavigationValue: Equatable {
    case link(PDFReadingLink, point: CGPoint?, zoom: CGFloat)
    case named(PDFActionNamedName)
    case extra(PDFLinkAction)
}

final class NavigationAction {
    var action: PDFAction?
    private(set) var original: NavigationValue?

    func duplicate(_ other: NavigationAction, remapping documents: (PDFDocument, PDFDocument)?) {
        if documents != nil { original = other.original }
        if let dest = other.destination {
            destination = PDFDestination(copying: dest, remapping: documents)
        } else if let url = other.action as? PDFActionURL {
            action = PDFActionURL(copying: url)
        } else if let named = other.action as? PDFActionNamed {
            action = PDFActionNamed(name: named.name)
        } else if let copyable = other.action as? NSCopying {
            action = copyable.copy(with: nil) as? PDFAction
        }
    }

    var destination: PDFDestination? {
        get { (action as? PDFActionGoTo)?.destination }
        set { action = newValue.map(PDFActionGoTo.init(destination:)) }
    }

    func load(_ target: ResolvedTarget?, from dictionary: Dict, in document: PDFDocument) throws {
        try load(target, named: PDFActionNamedName.read(dictionary),
                 extra: try? PDFLinkAction.read(dictionary, base: document.documentURL), in: document)
    }

    func load(_ target: ResolvedTarget?, named name: PDFActionNamedName?, extra: PDFLinkAction?,
              in document: PDFDocument) throws {
        if let name {
            action = PDFActionNamed(name: name)
            original = .named(name)
            return
        }
        if let extra,
           (try? extra.encodedAction()) != nil {
            switch extra {
            case .resetForm(let fields, let included):
                let reset = PDFActionResetForm()
                reset.fields = fields
                reset.fieldsIncludedAreCleared = included
                action = reset
            case .remote(let index, let point, let url):
                action = try PDFActionRemoteGoTo(pageIndex: index, at: GraphicsCG.point(point), fileURL: url)
            }
            original = .extra(extra)
            return
        }
        guard let target else { return }
        switch target.link {
        case .web(let url): action = PDFActionURL(url: url)
        case .page(let number):
            let page = try require(document.page(at: number - 1))
            let point = try target.xyz.map(GraphicsCG.point) ?? target.point
                ?? CGPoint.zero.applying(page.reader.geometry(number).userToPage.inverted())
            let dest = PDFDestination(page: page, at: point)
            dest.zoom = target.zoom
            destination = dest
        }
        original = try value(in: document)
    }

    // Compare edited links against the new page numbers without rewriting
    // untouched named destinations or changing their fit mode.
    func remap(_ indices: [Int: Int]) {
        guard case .link(.page(let number), let point, let zoom) = original else { return }
        original = indices[number - 1].map { .link(.page($0 + 1), point: point, zoom: zoom) }
    }

    func value(in document: PDFDocument) throws -> NavigationValue? {
        guard let action else { return nil }
        if let destination {
            guard let page = destination.page, page.document === document,
                  destination.point.x.isFinite, destination.point.y.isFinite,
                  destination.zoom.isFinite, destination.zoom >= 0 else { throw PDFUnsupported("invalid destination") }
            return .link(.page(page.index + 1), point: destination.point, zoom: destination.zoom)
        }
        if let named = action as? PDFActionNamed {
            guard named.name != .none else { throw PDFUnsupported("empty named action") }
            return .named(named.name)
        }
        if action is PDFActionResetForm || action is PDFActionRemoteGoTo {
            return .extra(try action.linkAction())
        }
        guard let url = (action as? PDFActionURL)?.url, PDFReadingLink.allowed(url) else {
            throw PDFUnsupported("unsupported URL action")
        }
        return .link(.web(url), point: nil, zoom: 0)
    }
}

public final class PDFOutline: NSObject {
    weak var owner: PDFDocument?
    public var document: PDFDocument? { parent?.document ?? owner }
    public private(set) weak var parent: PDFOutline?
    public var numberOfChildren: Int { children.count }
    public var index: Int { parent?.children.firstIndex(where: { $0 === self }) ?? NSNotFound }
    public var label: String? { didSet { if oldValue != label { dirty = true } } }
    public var isOpen = true { didSet { if oldValue != isOpen { dirty = true } } }
    public var action: PDFAction? {
        get { navigation.action }
        set { navigation.action = newValue }
    }
    public var destination: PDFDestination? {
        get { navigation.destination }
        set { navigation.destination = newValue }
    }

    let navigation = NavigationAction()
    private(set) var children = [PDFOutline]()
    var dirty = false
    var origin: (document: UUID, ordinal: Int)?

    func duplicate(from source: PDFDocument, into target: PDFDocument) -> PDFOutline {
        let root = PDFOutline()
        root.owner = target
        var pending = [(self, root)]
        while let (node, copy) = pending.popLast() {
            copy.label = node.label
            copy.isOpen = node.isOpen
            copy.dirty = node.dirty
            copy.navigation.duplicate(node.navigation, remapping: (source, target))
            if let origin = node.origin {
                copy.origin = (origin.document == source.identity ? target.identity : origin.document, origin.ordinal)
            }
            for child in node.children {
                let next = PDFOutline()
                next.parent = copy
                copy.children.append(next)
                pending.append((child, next))
            }
        }
        return root
    }

    public func child(at index: Int) -> PDFOutline? {
        children.indices.contains(index) ? children[index] : nil
    }

    public func insertChild(_ child: PDFOutline, at index: Int) {
        guard (0...children.count).contains(index), child.parent == nil, child.owner == nil else { return }
        var ancestor: PDFOutline? = self
        while let item = ancestor {
            if child === item { return }
            ancestor = item.parent
        }
        child.parent = self
        children.insert(child, at: index)
        dirty = true
    }

    public func removeFromParent() {
        guard let parent, let position = parent.children.firstIndex(where: { $0 === self }) else { return }
        parent.children.remove(at: position)
        parent.dirty = true
        self.parent = nil
    }

    static func read(_ reader: PDFReadingSnapshot, in document: PDFDocument) throws -> PDFOutline? {
        guard reader.documentRef?.catalog["Outlines"] != nil else { return nil }
        let root = PDFOutline()
        var parents = [root]
        var ordinal = 0
        _ = try reader.outline { dictionary, level, target in
            guard parents.indices.contains(level) else { throw PDFUnsupported("outline level") }
            parents.removeLast(parents.count - level - 1)
            let parent = parents[level]
            let child = PDFOutline()
            child.label = dictionary["Title"]?.text
            // Outline counts are signed. A negative count denotes a collapsed node.
            child.isOpen = (dictionary["Count"]?.integer ?? 0) >= 0
            child.origin = (document.identity, ordinal)
            ordinal += 1
            try child.navigation.load(target, named: PDFActionNamedName.read(dictionary),
                                      extra: PDFLinkAction.read(dictionary, base: document.documentURL), in: document)
            child.parent = parent
            parent.children.append(child)
            child.dirty = false
            parents.append(child)
        }
        root.owner = document
        return root
    }

    func changed(in document: PDFDocument, depth: Int = 0) throws -> Bool {
        guard depth <= 128 else { throw PDFUnsupported("outline depth") }
        if dirty { return true }
        if try navigation.value(in: document) != navigation.original { return true }
        for child in children where try child.changed(in: document, depth: depth + 1) { return true }
        return false
    }
}

extension PDFDocument {
    /// Resolve against the live tree so moving a page or editing the outline
    /// immediately changes the result, even before the next save.
    public func outlineItem(for selection: PDFSelection) -> PDFOutline? {
        guard selection.document === self, let first = selection.parts.first?.page,
              first.document === self, let root = outlineRoot else { return nil }
        var best = root
        var bestPage = -1
        var stack = Array(root.children.reversed())
        while let item = stack.popLast() {
            if let page = item.destination?.page, page.document === self,
               page.index <= first.index, page.index >= bestPage {
                best = item
                bestPage = page.index
            }
            stack.append(contentsOf: item.children.reversed())
        }
        return best
    }
}
