import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

/// Paths and insertion slots describe the tree before the edit. Pages are one-based.
public enum PDFOutlineEdit: Sendable {
    public enum Direction: Sendable { case up, down, indent, outdent }
    case add(title: String, page: Int, after: [Int]?)
    case rename(path: [Int], expected: String?, title: String)
    case delete(path: [Int], expected: String?)
    case retarget(path: [Int], expected: String?, page: Int, point: CGPoint?)
    case relocate(path: [Int], expected: String?, parent: [Int], index: Int)
    case move(path: [Int], expected: String?, direction: Direction)
}

private final class OutlineNode {
    let id: PDFObjectReference
    var fields: PDFDictionary
    var title: String?
    var children = [OutlineNode]()
    var patch = [String: Data]()
    var closed: Bool

    init(_ id: PDFObjectReference, fields: PDFDictionary = [:], title: String? = nil, closed: Bool = false) {
        self.id = id
        self.fields = fields
        self.title = title
        self.closed = closed
    }

    func node(_ path: [Int]) throws -> OutlineNode {
        guard path.count <= 128 else { throw PDFUnsupported("outline depth") }
        var current = self
        for i in path {
            guard current.children.indices.contains(i) else { throw PDFUnsupported("outline path") }
            current = current.children[i]
        }
        return current
    }

    func rename(_ label: String) throws {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1024,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw PDFUnsupported("outline title")
        }
        title = text
        patch["Title"] = try Data(stringToken(text).utf8)
    }

    func link(_ key: String, _ other: OutlineNode?) {
        if let other {
            if fields[key]?.reference != other.id { patch[key] = Data(other.id.token.utf8) }
        } else if fields.removeValue(forKey: key) != nil {
            dirty = true
        }
    }

    var dirty = false

    /// Count visible descendants, keeping collapsed subtrees closed.
    func write(_ store: PDFObjectStore, depth: Int = 0) throws -> Int {
        try Task.checkCancellation()
        guard depth <= 128 else { throw PDFUnsupported("outline depth") }
        link("First", children.first)
        link("Last", children.last)
        var count = 0
        for (i, child) in children.enumerated() {
            child.link("Parent", self)
            child.link("Prev", i > 0 ? children[i - 1] : nil)
            child.link("Next", i + 1 < children.count ? children[i + 1] : nil)
            let nested = try child.write(store, depth: depth + 1)
            count += 1 + (child.closed ? 0 : nested)
        }
        let signed = closed && depth > 0 ? -count : count
        if count > 0 || fields["Count"] != nil {
            if fields["Count"]?.integer != signed { patch["Count"] = Data(String(signed).utf8) }
        }
        if dirty || !patch.isEmpty {
            try store.replace(id, with: PDFObjectStore.encode(fields, replacing: patch))
        }
        return count
    }
}

private func readOutline(_ store: PDFObjectStore, catalog: PDFDictionary, document: CGPDFDocument) throws -> OutlineNode? {
    guard let tree = catalog["Outlines"] else { return nil }
    let native = try require(dict(require(document.catalog), "Outlines"))
    // Inline dictionaries need stable references before a Parent or Prev link can point to them.
    let root = try OutlineNode(tree.reference ?? store.allocate(), fields: store.dictionary(tree))
    root.dirty = tree.reference == nil
    var seen: Set<PDFObjectReference> = [root.id]
    var budget = 8 << 20
    func read(_ parent: OutlineNode, _ dictionary: Dict, depth: Int) throws {
        var next = parent.fields["First"]
        var item = dict(dictionary, "First")
        while let ref = next {
            try Task.checkCancellation()
            let id = try ref.reference ?? store.allocate()
            guard depth <= 128, seen.count <= 50_000, seen.insert(id).inserted,
                  let entry = item, let title = string(entry, "Title", limit: 16384) else {
                throw PDFUnsupported("outline tree")
            }
            budget -= title.utf8.count
            guard budget >= 0 else { throw PDFUnsupported("outline size") }
            let fields = try store.dictionary(ref)
            let closed = try fields["Count"].map { try require(store.resolve($0).integer) < 0 } ?? false
            let node = OutlineNode(id, fields: fields, title: title, closed: closed)
            node.dirty = ref.reference == nil
            parent.children.append(node)
            try read(node, entry, depth: depth + 1)
            next = node.fields["Next"]
            item = dict(entry, "Next")
        }
        guard item == nil else { throw PDFUnsupported("outline chain") }
    }
    try read(root, native, depth: 1)
    return root
}

extension PDFEditingDocument {
    static func mergeOutline(host: CGPDFDocument, store: PDFObjectStore, first: String?,
                             incoming: CGPDFDocument, source: PDFObjectStore, title: String,
                             added: [PDFObjectReference], copy: (PDFValue, Bool) throws -> Data) throws -> PDFObjectReference {
        func read(_ store: PDFObjectStore, _ document: CGPDFDocument) throws -> OutlineNode? {
            let catalog = try require(store.object(require(store.catalogReference)).dictionary)
            return try readOutline(store, catalog: catalog, document: document)
        }
        func group(_ title: String, page: PDFObjectReference) throws -> OutlineNode {
            let node = try OutlineNode(store.allocate())
            try node.rename(title)
            node.patch["Dest"] = Data("[\(page.token) /Fit]".utf8)
            return node
        }
        // Rebuild tree links in the destination. Copy authored view parameters,
        // styling and actions through the same importer as page annotations.
        func transplant(_ node: OutlineNode) throws -> OutlineNode {
            try Task.checkCancellation()
            let result = try OutlineNode(store.allocate(), title: node.title, closed: node.closed)
            for (key, value) in node.fields {
                switch key {
                case "Parent", "Prev", "Next", "First", "Last", "Count": continue
                default: result.patch[key] = try copy(value, key == "Dest")
                }
            }
            result.children = try node.children.map(transplant)
            return result
        }
        let resident = try read(store, host)
        let root = try resident ?? OutlineNode(store.allocate())
        if resident == nil { root.patch["Type"] = Data("/Outlines".utf8) }
        if let first {
            let cover = try group(first, page: require(store.pages.first))
            cover.children = root.children
            root.children = [cover]
        }
        let book = try group(title, page: require(added.first))
        if let outline = try read(source, incoming) {
            book.children = try outline.children.map(transplant)
        }
        root.children.append(book)
        _ = try root.write(store)
        return root.id
    }

    public static func editingOutline(_ data: Data, edit: PDFOutlineEdit) throws -> Data {
        let doc = try open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("outline page tree") }
        let catalogID = try require(store.catalogReference)
        let catalog = try require(store.object(catalogID).dictionary)
        let existing = try readOutline(store, catalog: catalog, document: doc)
        let root = try existing ?? OutlineNode(store.allocate())
        if existing == nil { root.patch["Type"] = Data("/Outlines".utf8) }

        func target(_ path: [Int], _ expected: String?) throws -> OutlineNode {
            let item = try root.node(path)
            guard !path.isEmpty, item.title == expected else { throw PDFUnsupported("stale outline") }
            return item
        }
        func setDestination(_ item: OutlineNode, page: Int, point: CGPoint?) throws {
            guard (1...doc.numberOfPages).contains(page), let native = doc.page(at: page) else {
                throw PDFUnsupported("outline page")
            }
            let geometry = try PageGeometry(native)
            let p = point ?? CGPoint.zero.applying(geometry.userToPage.inverted())
            guard geometry.userBounds.insetBy(dx: -0.01, dy: -0.01).contains(p) else {
                throw PDFUnsupported("outline position")
            }
            item.fields.removeValue(forKey: "A")
            item.patch["Dest"] = try Data("[\(store.pages[page - 1].token) /XYZ \(pointString(p)) null]".utf8)
        }
        switch edit {
        case .add(let label, let page, let after):
            let item = try OutlineNode(store.allocate())
            try item.rename(label)
            try setDestination(item, page: page, point: nil)
            if let after {
                _ = try root.node(after)
                let index = try require(after.last)
                try root.node(Array(after.dropLast())).children.insert(item, at: index + 1)
            } else { root.children.append(item) }
        case .rename(let path, let expected, let label):
            try target(path, expected).rename(label)
        case .delete(let path, let expected):
            _ = try target(path, expected)
            try root.node(Array(path.dropLast())).children.remove(at: require(path.last))
        case .retarget(let path, let expected, let page, let point):
            try setDestination(target(path, expected), page: page, point: point)
        case .relocate(let path, let expected, let destination, let slot):
            let item = try target(path, expected)
            let from = try root.node(Array(path.dropLast()))
            let to = try root.node(destination)
            let index = try require(path.last)
            guard !destination.starts(with: path), (0...to.children.count).contains(slot) else {
                throw PDFUnsupported("outline drop")
            }
            let position = from === to && slot > index ? slot - 1 : slot
            guard from !== to || position != index else { throw PDFUnsupported("unchanged outline") }
            from.children.remove(at: index)
            to.children.insert(item, at: position)
        case .move(let path, let expected, let direction):
            let item = try target(path, expected)
            let parent = try root.node(Array(path.dropLast()))
            let index = try require(path.last)
            switch direction {
            case .up, .down:
                let other = index + (direction == .up ? -1 : 1)
                guard parent.children.indices.contains(other) else { throw PDFUnsupported("outline sibling") }
                parent.children.swapAt(index, other)
            case .indent:
                guard index > 0 else { throw PDFUnsupported("outline indent") }
                parent.children.remove(at: index)
                parent.children[index - 1].children.append(item)
            case .outdent:
                guard path.count > 1 else { throw PDFUnsupported("outline outdent") }
                let grandparent = try root.node(Array(path.dropLast(2)))
                parent.children.remove(at: index)
                grandparent.children.insert(item, at: path[path.count - 2] + 1)
            }
        }
        return try finishOutline(root, store: store, document: doc)
    }

    static func savingOutline(_ tree: PDFOutline?, in document: PDFDocument, data: Data) throws -> Data {
        let doc = try open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("outline page tree") }
        let catalog = try require(store.object(require(store.catalogReference)).dictionary)
        let existing = try readOutline(store, catalog: catalog, document: doc)
        let root = try existing ?? OutlineNode(store.allocate())
        if existing == nil { root.patch["Type"] = Data("/Outlines".utf8) }

        // Both readers visit the original tree in preorder. Retain the original
        // object and its unmodified fields even when moving an entire subtree.
        var originals = [OutlineNode]()
        func collect(_ node: OutlineNode) {
            for child in node.children {
                originals.append(child)
                collect(child)
            }
        }
        collect(root)
        var seen = Set<ObjectIdentifier>()
        func build(_ item: PDFOutline, depth: Int) throws -> OutlineNode {
            guard depth <= 128, seen.count < 50_000, seen.insert(ObjectIdentifier(item)).inserted else {
                throw PDFUnsupported("outline tree")
            }
            let node: OutlineNode
            if let origin = item.origin {
                guard origin.document == document.identity, originals.indices.contains(origin.ordinal) else {
                    throw PDFUnsupported("foreign outline")
                }
                node = originals[origin.ordinal]
                node.closed = !item.isOpen
            } else {
                node = try OutlineNode(store.allocate(), closed: !item.isOpen)
            }
            let label = try require(item.label)
            if node.title != label { try node.rename(label) }
            let target = try item.navigation.value(in: document)
            if target != item.navigation.original {
                node.fields.removeValue(forKey: "Dest")
                node.fields.removeValue(forKey: "A")
                node.dirty = true
                switch target {
                case .link(let link, let point, let zoom):
                    let (key, action) = try link.destination(in: store, landing: point, zoom: zoom)
                    node.patch[key] = Data(action.utf8)
                case .extra(let action):
                    node.patch["A"] = try Data(action.encodedAction().utf8)
                case .named(let name):
                    node.patch["A"] = try Data(name.encodedAction().utf8)
                case nil: break
                }
            }
            node.children = try item.children.map { try build($0, depth: depth + 1) }
            return node
        }
        root.children = try (tree?.children ?? []).map { try build($0, depth: 1) }
        return try finishOutline(root, store: store, document: doc)
    }

    private static func finishOutline(_ root: OutlineNode, store: PDFObjectStore, document doc: CGPDFDocument) throws -> Data {
        let catalogID = try require(store.catalogReference)
        var catalog = try require(store.object(catalogID).dictionary)
        if root.children.isEmpty {
            catalog.removeValue(forKey: "Outlines")
            try store.replace(catalogID, with: PDFObjectStore.encode(catalog, replacing: [:]))
        } else {
            _ = try root.write(store)
            if catalog["Outlines"]?.reference != root.id {
                try store.replace(catalogID, with: PDFObjectStore.encode(catalog, replacing: ["Outlines": Data(root.id.token.utf8)]))
            }
        }
        let result = try store.export()
        let reopened = try open(result)
        let check = try PDFObjectStore(result)
        let saved = try readOutline(check, catalog: require(check.object(catalogID).dictionary), document: reopened)
        func same(_ a: OutlineNode, _ b: OutlineNode) -> Bool {
            guard a.id == b.id, a.title == b.title, a.children.count == b.children.count else { return false }
            for key in ["First", "Last", "Parent", "Prev", "Next", "Count", "Dest", "A"] {
                if (a.patch[key] ?? a.fields[key]?.raw) != b.fields[key]?.raw { return false }
            }
            return zip(a.children, b.children).allSatisfy { same($0, $1) }
        }
        guard check.pages == store.pages, reopened.numberOfPages == doc.numberOfPages,
              saved.map({ same(root, $0) }) ?? root.children.isEmpty else { throw PDFUnsupported("outline reopen") }
        return result
    }
}
