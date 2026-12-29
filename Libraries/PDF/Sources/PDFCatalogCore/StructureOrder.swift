import CoreGraphics
import Foundation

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
            references.append(Reference(key: key, paragraph: paragraph ?? allocateParagraph()))
            return true
        }

        private func allocateParagraph() -> Int {
            defer { nextParagraph += 1 }
            return nextParagraph
        }
    }
}
