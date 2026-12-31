import CoreGraphics
import Foundation
@_spi(Rendering) import GraphicsCore
import PDFObjectStore

public enum PDFAnnotationAppearance: Sendable, Equatable {
    case automatic
    case image(PDFStampImage)
    case vector(PDFVectorAppearance)
    case imported(PDFImportedAppearance)

    var overridesDefault: Bool {
        if case .automatic = self { return false }
        return true
    }
}

/// An immutable normal Form XObject and its resource graph, retained independently of the page.
public final class PDFImportedAppearance: Sendable, Equatable {
    private let source: Data
    private let page: Int
    private let index: Int

    let selector: PDFValue?

    init(source: Data, page: Int, index: Int, selector: PDFValue? = nil) {
        self.selector = selector
        self.source = source
        self.page = page
        self.index = index
    }

    func selectingStampState(_ name: String) throws -> PDFImportedAppearance {
        let value = try PDFObjectStore(source).stampSelector(page: page, index: index, name: name)
        return PDFImportedAppearance(source: source, page: page, index: index, selector: value)
    }

    public static func == (lhs: PDFImportedAppearance, rhs: PDFImportedAppearance) -> Bool {
        lhs === rhs
    }

    /// Apply pending edits to an isolated source revision. Only the resulting
    /// normal Form and its dependencies enter the destination object store.
    func stampArtwork(bounds: CGRect, degrees: Int, tint: PDFInkColor?) throws -> PDFImportedAppearance {
        guard degrees != 0 || tint != nil else { return self }
        var edit = PDFEdit(page: page + 1, action: .comment(index: index, text: ""))
        if degrees != 0 {
            let document = try PDFDocumentRef(data: source)
            guard let original = document.page(at: page + 1) else { throw PDFUnsupported("stamp source page") }
            edit.stampTurn = (Rect2D(bounds).applying(try PageGeometry(original).pageTransform), degrees)
        }
        edit.metadata.stampState = selector
        edit.signatureTint = tint
        let updated = try PDFEditingDocument.applying([edit], to: source, calculation: nil)
        return PDFImportedAppearance(source: updated, page: page, index: index)
    }

    func write(to destination: PDFObjectStore, preserveStates: Bool = false) throws
        -> (ref: PDFObjectReference, state: Data?, states: Data?) {
        let input = try source == destination.source ? destination : PDFObjectStore(source)
        return try destination.normalAppearance(from: input, page: page, index: index,
                                                preserveStates: preserveStates, selector: selector)
    }
}

/// Local, bottom-left origin. The canvas is fitted to the annotation rectangle on each axis.
public struct PDFVectorAppearance: Sendable, Equatable {
    public enum Command: Sendable, Equatable {
        case fill([PathElement2D], color: PDFInkColor)
        case stroke([PathElement2D], color: PDFInkColor, width: Double)
        case text(String, in: Rect2D, size: Double, color: PDFInkColor)
    }

    public let size: Size2D
    public let commands: [Command]
    let body: String

    public init(size: Size2D, commands: [Command]) throws {
        guard (0.001...1e6).contains(size.width), (0.001...1e6).contains(size.height),
              (1...4096).contains(commands.count) else { throw PDFUnsupported("appearance canvas") }
        var pathBudget = 65536, textBudget = 8192
        var output = ""
        func paint(_ color: PDFInkColor) throws -> String {
            try color.checkedComponents().map { try numberString($0) }.joined(separator: " ")
        }
        func path(_ elements: [PathElement2D]) throws -> String {
            guard elements.count >= 2, elements.count <= pathBudget else { throw PDFUnsupported("appearance path") }
            pathBudget -= elements.count
            return try PDFSnapshotDrawing.encode(elements)
        }
        for command in commands {
            try Task.checkCancellation()
            switch command {
            case .fill(let elements, let color):
                output += try paint(color) + " rg " + path(elements) + "f\n"
            case .stroke(let elements, let color, let width):
                guard (0.01...1000).contains(width) else { throw PDFUnsupported("appearance line width") }
                output += try paint(color) + " RG " + numberString(width) + " w " + path(elements) + "S\n"
            case .text(let string, let frame, let fontSize, let color):
                guard !string.isEmpty, string.utf8.count <= textBudget else { throw PDFUnsupported("appearance text") }
                textBudget -= string.utf8.count
                let box = try Geometry64.checked(frame)
                let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.minY + box.maxY)
                let text = try TextAppearance(text: string, box: box, pageToUser: flip, requested: fontSize, shrink: true)
                output += try paint(color) + " rg\n" + text.paths
            }
            guard output.utf8.count <= 8 << 20 else { throw PDFUnsupported("appearance size") }
        }
        self.size = size
        self.commands = commands
        body = output
    }
}


extension PDFAnnotation {
    @_spi(PDFRendering) public func reusingStampAppearance(rotation: Int, tint: PDFInkColor?) throws -> PDFAnnotationAppearance? {
        guard let importedAppearance else { return nil }
        return .imported(try importedAppearance.stampArtwork(bounds: bounds, degrees: rotation, tint: tint))
    }
}

extension PDFEditingDocument {
    /// Restore a named pattern from an explicitly matched stamp in another
    /// revision. Page numbers are one-based and annotation slots are zero-based.
    /// The caller identifies the matching artwork and resource name.
    @_spi(PDFRendering) public static func restoringStampPattern(
        _ name: String, in data: Data, page: Int, annotation: Int,
        from original: Data, sourcePage: Int, sourceAnnotation: Int
    ) throws -> Data {
        guard !name.isEmpty, name.utf8.count <= 1024, !name.utf8.contains(0) else {
            throw PDFUnsupported("stamp pattern name")
        }
        let target = try editableReference(data)
        let donor = try PDFDocumentRef(data: original)
        guard !target.isEncrypted, !donor.isEncrypted, donor.allowsCopying else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data)
        let source = try PDFObjectStore(original)
        let mark = try require(target.page(at: page)?.dictionary["Annots"]?[annotation])
        let reference = try require(mark.reference)
        let donorMark = try require(donor.page(at: sourcePage)?.dictionary["Annots"]?[sourceAnnotation])
        func stampName(_ item: PDFObjectRef) -> String? {
            let entry = item["Name"]
            return entry?.name ?? entry?.text.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
        }
        guard mark["Subtype"]?.name == "Stamp", donorMark["Subtype"]?.name == "Stamp",
              let label = stampName(mark), label == stampName(donorMark) else {
            throw PDFUnsupported("stamp pattern source")
        }

        let fields = try require(mark.value.dictionary)
        let selected = try store.normalForm(in: fields)
        let appearance = try store.object(selected.ref)
        let form = try require(appearance.dictionary)
        let resources = try store.dictionary(require(form["Resources"]))
        let patterns = try resources["Pattern"].map(store.dictionary) ?? [:]
        guard patterns[name] == nil else { return data }

        let donorForm = try source.normalForm(in: require(donorMark.value.dictionary))
        let localForm = try PDFObjectRef(store, selected.ref.value)
        let originalForm = try PDFObjectRef(source, donorForm.ref.value)
        let identity = [1.0, 0, 0, 1, 0, 0]
        let matrix = try localForm["Matrix"] == nil ? identity : localForm.coordinates("Matrix", count: 6)
        let originalMatrix = try originalForm["Matrix"] == nil ? identity : originalForm.coordinates("Matrix", count: 6)
        guard try localForm.coordinates("BBox", count: 4) == originalForm.coordinates("BBox", count: 4),
              matrix == originalMatrix,
              let resource = originalForm["Resources"]?["Pattern"]?[name],
              resource["PatternType"]?.integer == 1 || resource["PatternType"]?.integer == 2 else {
            throw PDFUnsupported("stamp pattern geometry or resource")
        }

        // Keep the target Form's encoded stream, filters and existing resources.
        // Clone it so other annotations sharing the Form keep their own artwork.
        let originalResources = try source.dictionary(require(originalForm.value.dictionary?["Resources"]))
        let originalPatterns = try source.dictionary(require(originalResources["Pattern"]))
        let pattern = try store.copyAppearanceResource(require(originalPatterns[name]), from: source)
        let bindings = try PDFObjectStore.encode(patterns, replacing: [name: pattern])
        let updated = try PDFObjectStore.encode(resources, replacing: ["Pattern": bindings])
        let body = try require(store.encodedStream(selected.ref, value: appearance))
        let copy = try store.allocate()
        var stream = try PDFObjectStore.encode(form, replacing: ["Resources": updated, "Length": Data(String(body.count).utf8)])
        stream.append(Data("\nstream\n".utf8))
        stream.append(body)
        stream.append(Data("\nendstream".utf8))
        try store.replace(copy, with: stream)

        let normal = Data(copy.token.utf8)
        let selection = try selected.states.map {
            try PDFObjectStore.encode($0, replacing: [require(selected.state?.name): normal])
        } ?? normal
        let appearances = try store.dictionary(require(fields["AP"]))
        let ap = try PDFObjectStore.encode(appearances, replacing: ["N": selection])
        try store.replace(reference, with: PDFObjectStore.encode(fields, replacing: ["AP": ap]))
        return try store.export()
    }
}
