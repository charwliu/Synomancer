import CoreGraphics
import Foundation
import PDFObjectStore

extension PDFReadingLink {
    package static func allowed(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.host?.isEmpty == false && url.user == nil && url.password == nil
            && url.baseURL == nil && url.absoluteString.utf8.count <= 8192
    }

    private func destination(in store: PDFObjectStore) throws -> (String, String) {
        switch self {
        case .page(let number):
            guard (1...store.pages.count).contains(number) else { throw PDFUnsupported("link target page") }
            return ("Dest", "[\(store.pages[number - 1].token) /Fit]")
        case .web(let url):
            guard Self.allowed(url) else { throw PDFUnsupported("link address") }
            // URI actions contain ASCII bytes, not a UTF-16 PDF text string.
            let bytes = url.absoluteString.utf8
            guard bytes.allSatisfy({ (33...126).contains($0) }) else { throw PDFUnsupported("link encoding") }
            let hex = bytes.map { String(format: "%02X", $0) }.joined()
            return ("A", "<< /S /URI /URI <\(hex)> >>")
        }
    }

    func create(in store: PDFObjectStore, on page: PDFObjectReference, box: CGRect,
                geometry: PageGeometry) throws -> Data {
        guard !box.isEmpty, CGRect(origin: .zero, size: geometry.size).contains(box) else {
            throw PDFUnsupported("link rectangle")
        }
        let rect = box.applying(geometry.userToPage.inverted())
        let bounds = try pointString(rect.origin) + " " + pointString(CGPoint(x: rect.maxX, y: rect.maxY))
        let (key, target) = try destination(in: store)
        let id = try store.allocate()
        let body = """
            << /Type /Annot /Subtype /Link /P \(page.token) /NM (\(UUID().uuidString))
            /Rect [\(bounds)] /Border [0 0 0] /\(key) \(target) >>
            """
        try store.replace(id, with: Data(body.utf8))
        return Data(id.token.utf8)
    }

    func updating(_ fields: PDFDictionary, store: PDFObjectStore) throws -> Data {
        let (key, target) = try destination(in: store)
        let kept = fields.filter { $0.key != "A" && $0.key != "Dest" }
        return try PDFObjectStore.encode(kept, replacing: [key: Data(target.utf8)])
    }
}
