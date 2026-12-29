import CoreGraphics
import Foundation

public final class PDFDestination: NSObject {
    public private(set) weak var page: PDFPage?
    public let point: CGPoint
    public var zoom: CGFloat = 0

    public init(page: PDFPage, at point: CGPoint) {
        self.page = page
        self.point = point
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
struct NavigationValue: Equatable {
    let link: PDFReadingLink
    let point: CGPoint?
    let zoom: CGFloat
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
        }
    }

    var destination: PDFDestination? {
        get { (action as? PDFActionGoTo)?.destination }
        set { action = newValue.map(PDFActionGoTo.init(destination:)) }
    }

    func load(_ target: ResolvedTarget?, in document: PDFDocument) throws {
        guard let target else { return }
        switch target.link {
        case .web(let url): action = PDFActionURL(url: url)
        case .page(let number):
            let page = try require(document.page(at: number - 1))
            let point = try target.point ?? CGPoint.zero.applying(page.reader.geometry(number).userToPage.inverted())
            let dest = PDFDestination(page: page, at: point)
            dest.zoom = target.zoom
            destination = dest
        }
        original = try value(in: document)
    }

    // Compare edited links against the new page numbers without rewriting
    // untouched named destinations or changing their fit mode.
    func remap(_ indices: [Int: Int]) {
        guard let prior = original, case .page(let number) = prior.link else { return }
        original = indices[number - 1].map { NavigationValue(link: .page($0 + 1), point: prior.point, zoom: prior.zoom) }
    }

    func value(in document: PDFDocument) throws -> NavigationValue? {
        guard let action else { return nil }
        if let destination {
            guard let page = destination.page, page.document === document,
                  destination.point.x.isFinite, destination.point.y.isFinite,
                  destination.zoom.isFinite, destination.zoom >= 0 else { throw PDFUnsupported("invalid destination") }
            return NavigationValue(link: .page(page.index + 1), point: destination.point, zoom: destination.zoom)
        }
        guard let url = (action as? PDFActionURL)?.url, PDFReadingLink.allowed(url) else {
            throw PDFUnsupported("unsupported URL action")
        }
        return NavigationValue(link: .web(url), point: nil, zoom: 0)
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
        guard let catalog = reader.document.catalog, dict(catalog, "Outlines") != nil else { return nil }
        let root = PDFOutline()
        var parents = [root]
        var ordinal = 0
        _ = try reader.outline { dictionary, level, target in
            guard parents.indices.contains(level) else { throw PDFUnsupported("outline level") }
            parents.removeLast(parents.count - level - 1)
            let parent = parents[level]
            let child = PDFOutline()
            child.label = string(dictionary, "Title", limit: 16384)
            // Outline counts are signed. A negative count denotes a collapsed node.
            var count = 0
            child.isOpen = !CGPDFDictionaryGetInteger(dictionary, "Count", &count) || count >= 0
            child.origin = (document.identity, ordinal)
            ordinal += 1
            try child.navigation.load(target, in: document)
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
