import AppKit
import ImageIO
import zlib
#if REFERENCE_PDFKIT
import PDFKit
#elseif METAL_PDF_CLIENT
import PDFRenderer
@_spi(PDFRendering) import PDFCore
#else
@_spi(PDFRendering) import PDFCore
#endif

#if !REFERENCE_PDFKIT
import PDFCatalogCore
import struct GraphicsCore.Point2D
import GraphicsCoreCG
#endif

// Keep all calls below identical for the system and independent clients.
@main struct PDFAPIClient {
    static func fixture(rotation: Int = 90, entries: String = "", xmp: String? = nil, flateLayers: Int? = nil,
                        stamp: String? = nil, tagged: Bool = false, sharedStamps: Bool = false,
                        stampSelector: String? = nil) -> Data {
        let text = tagged ? """
        /Artifact BMC BT /F 10 Tf 20 115 Td (Header) Tj ET EMC
        /P << /MCID 0 >> BDC BT /F 12 Tf 20 90 Td (Caption) Tj ET EMC
        /P << /MCID 1 >> BDC BT /F 12 Tf 20 65 Td (Alpha beta) Tj ET EMC
        """ : "0 0 5 5 re f 30 27 8 8 re f BT /F 13 Tf 30 90 Td (Alpha beta) Tj 0 -26 Td (Gamma) Tj ET"
        let other = tagged ? "/P << /MCID 0 >> BDC BT /F 12 Tf 20 80 Td (Delta) Tj ET EMC" : "BT /F 13 Tf 30 90 Td (Delta) Tj ET"
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 200 150] /Resources << /Font << /F 5 0 R >> >> >>",
            "<< /Type /Page /Parent 2 0 R /CropBox [10 15 190 130] /Rotate \(rotation) /Contents 6 0 R \(entries) >>",
            "<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(text.utf8.count) >>\nstream\n\(text)\nendstream",
            "<< /Length \(other.utf8.count) >>\nstream\n\(other)\nendstream"
        ]
        if tagged {
            objects[0] = "<< /Type /Catalog /Pages 2 0 R /StructTreeRoot 8 0 R /MarkInfo << /Marked true >> >>"
            objects += [
                "<< /Type /StructTreeRoot /K [9 0 R 10 0 R] >>",
                "<< /Type /StructElem /S /P /P 8 0 R /Pg 3 0 R /K [1 << /Type /MCR /Pg 4 0 R /MCID 0 >>] >>",
                "<< /Type /StructElem /S /P /P 8 0 R /Pg 3 0 R /K 0 >>"
            ]
        }
        if let stamp {
            objects.append("<< /Subtype /Form /BBox [0 0 40 40] /Resources <<>> /Length \(stamp.utf8.count) >>\nstream\n\(stamp)\nendstream")
        }
        if let stampSelector {
            let off = "0 0 1 rg 0 0 10 40 re f"
            objects.append("<< /Subtype /Form /BBox [0 0 25 50] /Resources <<>> /Length \(off.utf8.count) >>\nstream\n\(off)\nendstream")
            objects.append("<< /Review#20OK 8 0 R /Off 9 0 R >>")
            for x in [25, 95] {
                objects.append("<< /Type /Annot /Subtype /Stamp /ReaddleSignType 1 /Rect [\(x) 30 \(x + 55) 60] \(stampSelector) /AP << /N 10 0 R >> >>")
            }
        }
        if sharedStamps {
            for x in [25, 95] {
                objects.append("<< /Type /Annot /Subtype /Stamp /ReaddleSignType 1 /Rect [\(x) 30 \(x + 55) 60] /AP << /N 8 0 R >> >>")
            }
        }
        var metadata: Data?
        if let xmp {
            objects[0] = "<< /Type /Catalog /Pages 2 0 R /Metadata 8 0 R >>"
            var bytes = Data(xmp.utf8)
            for _ in 0..<(flateLayers ?? 0) {
                var length = compressBound(uLong(bytes.count))
                var output = Data(count: Int(length))
                let status = output.withUnsafeMutableBytes { dest in
                    bytes.withUnsafeBytes { src in
                        compress(dest.bindMemory(to: UInt8.self).baseAddress, &length,
                                 src.bindMemory(to: UInt8.self).baseAddress, uLong(bytes.count))
                    }
                }
                precondition(status == Z_OK)
                output.count = Int(length)
                bytes = output
            }
            let filter = flateLayers == nil ? "" : "/Filter /FlateDecode"
            metadata = Data("<< /Type /Metadata /Subtype /XML \(filter) /Length \(bytes.count) >>\nstream\n".utf8)
            metadata!.append(bytes)
            metadata!.append(Data("\nendstream".utf8))
        }
        let size = objects.count + (metadata == nil ? 1 : 2)
        var data = Data("%PDF-1.7\n".utf8)
        var xref = "xref\n0 \(size)\n0000000000 65535 f \n"
        for (i, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", data.count)
            data.append(Data("\(i + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        if let metadata {
            xref += String(format: "%010d 00000 n \n", data.count)
            data.append(Data("8 0 obj\n".utf8))
            data.append(metadata)
            data.append(Data("\nendobj\n".utf8))
        }
        data.append(Data("\(xref)trailer\n<< /Size \(size) /Root 1 0 R >>\nstartxref\n\(data.count)\n%%EOF\n".utf8))
        return data
    }

    static func pixels(_ page: PDFPage, box: PDFDisplayBox = .cropBox) -> Data {
        let context = CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 960,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 20, y: 20)
        let initial = context.ctm
        let clip = context.boundingBoxOfClipPath
        page.draw(with: box, to: context)
        precondition(context.ctm == initial && context.boundingBoxOfClipPath == clip)
        return Data(bytes: context.data!, count: 960 * 240)
    }

    #if !REFERENCE_PDFKIT
    static func checkXMP(_ url: URL) throws {
        let xml = """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <r:Description r:about="" xmlns:d="http://purl.org/dc/elements/1.1/"
            xmlns:ext="https://example.org/ext/" xmlns:p="http://ns.adobe.com/pdf/1.3/"
            xmlns:time="http://ns.adobe.com/xap/1.0/" time:CreateDate="2024-02-03T04:05:06Z"
            ext:custom="a &amp; b" p:Producer="Old tool">
          <d:title><r:Alt><r:li xml:lang="x-default">Old title</r:li>
            <r:li xml:lang="fr">Livre français</r:li></r:Alt></d:title>
          <d:creator><r:Seq><r:li>Ada</r:li><r:li>Bob</r:li></r:Seq></d:creator>
          <d:subject><r:Bag><r:li>old tag</r:li></r:Bag></d:subject>
        </r:Description></r:RDF></x:xmpmeta>
        <?xpacket end="w"?>
        """
        let input = fixture(xmp: xml)
        let doc = PDFDocument(data: input)!
        precondition(doc.documentAttributes?["Title"] as? String == "Old title")
        precondition(doc.documentAttributes?["Author"] as? String == "Ada; Bob")
        precondition(doc.documentAttributes?["CreationDate"] is Date)
        precondition(doc.documentAttributes?["Keywords"] as? [String] == ["old tag"])
        precondition(doc.dataRepresentation() == input)
        doc.documentAttributes?["Title"] = "更新 & <编辑>"
        doc.documentAttributes?["Producer"] = "New tool"
        doc.documentAttributes?["Subject"] = "Summary"
        doc.documentAttributes?["Keywords"] = ["A, B", "数学"]
        let page = doc.page(at: 0)!
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 44, width: 18, height: 18), forType: .square, withProperties: nil)
        mark.contents = "XMP test"
        page.addAnnotation(mark)
        let saved = try doc.serialized()
        try saved.write(to: url)
        let reopened = PDFDocument(url: url)!
        precondition(reopened.page(at: 0)?.annotations.first?.contents == "XMP test")
        func packet(_ document: PDFDocument) -> String {
            let native = document.documentRef!
            defer { withExtendedLifetime(native) {} }
            var stream: CGPDFStreamRef?
            precondition(CGPDFDictionaryGetStream(native.catalog!, "Metadata", &stream))
            var format = CGPDFDataFormat.raw
            let bytes = CGPDFStreamCopyData(stream!, &format)! as Data
            let imageInfo = CGImageMetadataCreateFromXMPData(bytes as CFData)!
            let producer = CGImageMetadataCopyStringValueWithPath(imageInfo, nil, "pdf:Producer" as CFString)
            precondition(producer as String? == document.documentAttributes?["Producer"] as? String)
            return String(decoding: bytes, as: UTF8.self)
        }
        let output = packet(reopened)
        precondition(output.hasPrefix("<?xpacket") && output.hasSuffix("?>"))
        for expected in ["更新 &amp; &lt;编辑&gt;", "Livre français", "a &amp; b", "New tool", "数学", "Summary", ">Ada<", ">Bob<"] {
            precondition(output.contains(expected))
        }
        for old in ["Old title", "Old tool", "old tag"] { precondition(!output.contains(old)) }
        reopened.documentAttributes = nil
        let cleared = packet(PDFDocument(data: try reopened.serialized())!)
        precondition(cleared.contains("a &amp; b") && !cleared.contains("New tool") && !cleared.contains("更新"))
        for layers in 0...2 {
            let compressed = PDFDocument(data: fixture(xmp: xml, flateLayers: layers))!
            precondition(compressed.documentAttributes?["Title"] as? String == "Old title")
            compressed.documentAttributes?["Title"] = "Rewritten"
            let changed = packet(PDFDocument(data: try compressed.serialized())!)
            precondition(changed.contains("Rewritten") && changed.contains("Livre français"))
        }
        let invalid = PDFDocument(data: fixture(xmp: "<invalid>"))!
        invalid.documentAttributes = ["Title": "Blocked"]
        precondition(!invalid.write(to: url))
        precondition((try! Data(contentsOf: url)) == saved)
    }
    #endif

    static func checkAttributes(_ url: URL, verify: Bool) {
        let created = Date(timeIntervalSince1970: 1234567890)
        let modified = Date(timeIntervalSince1970: 1734567890)
        let words = ["one, two", "中文", "space here"]
        let attributes: [AnyHashable: Any] = [
            PDFDocumentAttribute.titleAttribute: "阅读 (1) 📚",
            PDFDocumentAttribute.authorAttribute: "Ada 陈",
            PDFDocumentAttribute.subjectAttribute: "Subject",
            PDFDocumentAttribute.creatorAttribute: "Creator",
            PDFDocumentAttribute.producerAttribute: "Producer",
            PDFDocumentAttribute.creationDateAttribute: created,
            PDFDocumentAttribute.modificationDateAttribute: modified,
            PDFDocumentAttribute.keywordsAttribute: words
        ]
        if !verify {
            let doc = PDFDocument(data: fixture(rotation: 0))!
            doc.documentAttributes = attributes
            let page = doc.page(at: 0)!
            let note = PDFAnnotation(bounds: CGRect(x: 30, y: 40, width: 22, height: 18),
                                     forType: .square, withProperties: nil)
            note.contents = "Check"
            page.addAnnotation(note)
            precondition(doc.write(to: url))
            #if REFERENCE_PDFKIT
            // On a fixture without /Info the SDK generates a Producer-only
            // dictionary on first save. Exercise its existing-file writer.
            let again = PDFDocument(url: url)!
            again.documentAttributes = attributes
            precondition(again.write(to: url))
            #endif
        }
        let doc = PDFDocument(url: url)!
        let info = doc.documentAttributes!
        precondition(info[PDFDocumentAttribute.titleAttribute] as? String == "阅读 (1) 📚")
        precondition(info["Author"] as? String == "Ada 陈")
        precondition(info[PDFDocumentAttribute.subjectAttribute] as? String == "Subject")
        precondition(info[PDFDocumentAttribute.creatorAttribute] as? String == "Creator")
        precondition(info[PDFDocumentAttribute.producerAttribute] as? String == "Producer")
        precondition(info[PDFDocumentAttribute.creationDateAttribute] as? Date == created)
        precondition(info[PDFDocumentAttribute.modificationDateAttribute] as? Date == modified)
        precondition(info[PDFDocumentAttribute.keywordsAttribute] as? [String] == words)
        precondition(doc.page(at: 0)?.annotations.first?.contents == "Check")
        #if !REFERENCE_PDFKIT
        doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] = "Updated"
        doc.documentAttributes?.removeValue(forKey: "Author")
        doc.exchangePage(at: 0, withPageAt: 1)
        doc.page(at: 1)?.rotation = 90
        let saved = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(saved.documentAttributes?["Author"] == nil && saved.documentAttributes?["Title"] as? String == "Updated")
        precondition(saved.page(at: 1)?.rotation == 90 && saved.page(at: 1)?.annotations.first?.contents == "Check")
        saved.documentAttributes = nil
        let cleared = PDFDocument(data: saved.dataRepresentation()!)!
        precondition(cleared.documentAttributes?.isEmpty == true)
        let blank = PDFDocument()
        blank.documentAttributes = attributes
        blank.insert(PDFPage(), at: 0)
        precondition(PDFDocument(data: blank.dataRepresentation()!)?.documentAttributes?["Keywords"] as? [String] == words)
        var custom = fixture()
        let marker = custom.range(of: Data("/Root 1 0 R".utf8), options: .backwards)!
        custom.insert(contentsOf: Data(" /Info << /Vendor (Keep) /Keywords (red, blue) >>".utf8), at: marker.upperBound)
        let vendor = PDFDocument(data: custom)!
        precondition(vendor.documentAttributes?["Keywords"] as? [String] == ["red", "blue"])
        vendor.documentAttributes?["Title"] = "New title"
        let updated = PDFDocument(data: vendor.dataRepresentation()!)!
        var item: CGPDFStringRef?
        precondition(CGPDFDictionaryGetString(updated.documentRef!.info!, "Vendor", &item))
        precondition(CGPDFStringCopyTextString(item!) as String? == "Keep")
        let before = try! Data(contentsOf: url)
        doc.documentAttributes = ["CreationDate": "invalid"]
        precondition(!doc.write(to: url))
        precondition((try! Data(contentsOf: url)) == before)
        #endif
    }

    static func checkNewDocument(_ url: URL, verify: Bool) {
        let box = CGRect(x: 0, y: 0, width: 321, height: 500)
        #if !REFERENCE_PDFKIT
        let empty = PDFDocument()
        let sheet = PDFPage()
        let shifted = CGRect(x: 15, y: 23, width: 321, height: 500)
        sheet.setBounds(shifted, for: .mediaBox)
        empty.insert(sheet, at: 1)
        precondition(empty.pageCount == 0 && sheet.document == nil)
        empty.insert(sheet, at: 0)
        let rebuilt = PDFDocument(data: empty.dataRepresentation()!)!
        precondition(rebuilt.page(at: 0)?.bounds(for: .mediaBox) == shifted)
        empty.removePage(at: 0)
        precondition(!empty.write(to: url) && empty.pageCount == 0)
        #endif
        if !verify {
            let doc = PDFDocument()
            precondition(doc.pageCount == 0 && doc.page(at: 0) == nil && !doc.isLocked)
            precondition(doc.allowsDocumentChanges && doc.allowsPrinting && doc.allowsCopying)
            precondition(doc.dataRepresentation() == nil)
            let page = PDFPage()
            precondition(page.document == nil && page.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 612, height: 792))
            page.setBounds(box, for: .mediaBox)
            page.rotation = 90
            let mark = PDFAnnotation(bounds: CGRect(x: 32, y: 54, width: 24, height: 20),
                                     forType: .square, withProperties: nil)
            mark.contents = "New page"
            page.addAnnotation(mark)
            doc.insert(page, at: 0)
            precondition(doc.page(at: 0) === page && page.document === doc)
            mark.contents = "After insertion"
            doc.insert(PDFPage(), at: 1)
            precondition(doc.write(to: url))
        }
        let saved = PDFDocument(url: url)!
        precondition(saved.pageCount == 2)
        let first = saved.page(at: 0)!
        precondition(first.bounds(for: .mediaBox) == box && first.rotation == 90)
        precondition(first.annotations.first?.contents == "After insertion")
        precondition(saved.page(at: 1)?.annotations.isEmpty == true)
        saved.removePage(at: 1)
        saved.removePage(at: 0)
        precondition(saved.pageCount == 0 && first.document == nil && saved.allowsDocumentChanges)
        saved.insert(first, at: 0)
        precondition(saved.page(at: 0) === first)
        let restored = PDFDocument(data: saved.dataRepresentation()!)!
        precondition(restored.pageCount == 1 && restored.page(at: 0)?.annotations.first?.contents == "After insertion")
    }

    static func checkSelectionUnits() {
        guard #available(macOS 15, *) else { return }
        let document = PDFDocument(data: fixture(rotation: 0))!
        let p = document.page(at: 0)!, q = document.page(at: 1)!
        let start = CGPoint(x: 44, y: 93), end = CGPoint(x: 72, y: 93)
        let across = CGPoint(x: 49, y: 93)
        let units: [PDFSelectionGranularity] = [.character, .word, .line]
        precondition(units.map(\.rawValue) == [0, 1, 2])
        precondition(p.selection(from: start, to: end)?.string == "pha b")
        precondition(p.selection(from: end, to: start)?.string == "pha b")
        for unit in units {
            let expected = unit == .character ? "pha b" : "Alpha beta"
            precondition(document.selection(from: p, at: start, to: p, at: end, with: unit)?.string == expected)
            precondition(document.selection(from: p, at: end, to: p, at: start, with: unit)?.string == expected)
        }
        precondition(document.selection(from: p, at: start, to: p, at: start, with: .word)?.string == "Alpha")
        precondition(document.selection(from: p, at: start, to: p, at: start, with: .line)?.string == "Alpha beta")
        let expected = "Alpha beta\nGamma\nDelta"
        let forward = document.selection(from: p, at: start, to: q, at: across, with: .word)!
        let backward = document.selection(from: q, at: across, to: p, at: start, with: .line)!
        precondition(forward.string == expected && backward.string == expected)
        let root = PDFOutline(), chapter = PDFOutline(), child = PDFOutline(), next = PDFOutline()
        document.outlineRoot = root
        chapter.label = "Chapter"
        chapter.destination = PDFDestination(page: p, at: CGPoint(x: 20, y: 120))
        root.insertChild(chapter, at: 0)
        child.label = "Section"
        child.destination = PDFDestination(page: p, at: CGPoint(x: 20, y: 105))
        chapter.insertChild(child, at: 0)
        next.label = "Next"
        next.destination = PDFDestination(page: q, at: CGPoint(x: 20, y: 110))
        root.insertChild(next, at: 1)
        precondition(document.outlineItem(for: forward) === child)
        precondition(document.outlineItem(for: backward) === child)
        precondition(document.outlineItem(for: q.selection(for: NSRange(0..<1))!) === next)
    }

    static func checkSelectionDrawing() {
        for angle in [0, 90, 180, 270] {
            let document = PDFDocument(data: fixture(rotation: angle))!
            let page = document.page(at: 0)!
            let selection = page.selection(for: NSRange(0..<5))!
            selection.color = NSColor.red.withAlphaComponent(0.5)
            for box: PDFDisplayBox in [.cropBox, .mediaBox] {
                let ctx = CGContext(data: nil, width: 220, height: 220, bitsPerComponent: 8, bytesPerRow: 880,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                if box == .cropBox { selection.draw(for: page, active: true) }
                else { selection.draw(for: page, with: box, active: false) }
                NSGraphicsContext.restoreGraphicsState()
                precondition(ctx.ctm == .identity)
                let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
                var painted = CGRect.null
                var alpha: UInt8 = 0
                for i in 0..<(220 * 220) where pixels[i * 4 + 3] > 0 {
                    painted = painted.union(CGRect(x: i % 220, y: 219 - i / 220, width: 1, height: 1))
                    alpha = max(alpha, pixels[i * 4 + 3])
                }
                let origin = page.bounds(for: box).origin
                let expected = selection.bounds(for: page).offsetBy(dx: -origin.x, dy: -origin.y).integral
                precondition(painted == expected && alpha == 128, "\(angle) \(box) \(painted) \(expected) \(alpha)")
            }
        }
    }

    static func checkDestinations(_ directory: URL, verify: Bool) {
        let u = kPDFDestinationUnspecifiedValue
        precondition(u == CGFloat(Float.greatestFiniteMagnitude))
        let file = directory.appendingPathComponent("xyz.pdf")
        let points = [CGPoint(x: u, y: 150), CGPoint(x: 35, y: u), CGPoint(x: u, y: u)]
        if !verify {
            let source = PDFDocument()
            for i in 0..<2 { source.insert(PDFPage(), at: i) }
            #if REFERENCE_PDFKIT
            // The SDK incremental writer omits the new outline and drops null operands.
            let doc = source
            #else
            let doc = PDFDocument(data: source.dataRepresentation()!)!
            #endif
            let page = doc.page(at: 0)!, target = doc.page(at: 1)!
            let root = PDFOutline()
            for (i, point) in points.enumerated() {
                let destination = PDFDestination(page: target, at: point)
                precondition(destination.zoom == u)
                if i == 1 { destination.zoom = 1.75 }
                let copy = destination.copy() as! PDFDestination
                precondition(copy !== destination && copy.page === target && copy.point == point)
                precondition(copy.zoom == destination.zoom)
                copy.zoom = 2.5
                precondition(destination.zoom != copy.zoom)
                precondition(destination.compare(PDFDestination(page: page, at: .zero)) == .orderedDescending)
                let y = point.y == u ? target.bounds(for: .mediaBox).maxY : point.y
                precondition(destination.compare(PDFDestination(page: target, at: CGPoint(x: 51, y: y))) == .orderedSame)
                precondition(destination.compare(PDFDestination(page: target, at: CGPoint(x: 28, y: y - 1))) == .orderedAscending)
                let item = PDFOutline()
                item.label = "XYZ \(i)"
                item.destination = destination
                root.insertChild(item, at: i)
                let link = PDFAnnotation(bounds: CGRect(x: 20, y: 30 + 40 * i, width: 60, height: 25),
                                         forType: .link, withProperties: nil)
                link.action = PDFActionGoTo(destination: destination)
                page.addAnnotation(link)
            }
            doc.outlineRoot = root
            precondition(doc.write(to: file))
        }
        let saved = PDFDocument(url: file)!
        let target = saved.page(at: 1)!
        let links = saved.page(at: 0)!.annotations.sorted { $0.bounds.minY < $1.bounds.minY }
        precondition(links.count == points.count)
        for (i, point) in points.enumerated() {
            let outline = saved.outlineRoot!.child(at: i)!.destination!
            let link = (links[i].action as? PDFActionGoTo)?.destination ?? links[i].destination!
            for dest in [outline, link] {
                precondition(dest.page === target && dest.point == point, "XYZ \(i) \(dest.point)")
                precondition(dest.zoom == (i == 1 ? 1.75 : u), "XYZ zoom \(i) \(dest.zoom)")
            }
        }
    }

    final class WriteEvents: NSObject {
        var events = [String]()
        weak var expected: PDFDocument?

        @objc func record(_ note: Notification) {
            guard let doc = note.object as? PDFDocument, doc === expected else { return }
            let index = note.userInfo?[PDFDocumentPageIndexKey] as? Int
            precondition(note.userInfo?.count ?? 0 == (index == nil ? 0 : 1))
            events.append(note.name.rawValue + (index.map { ":\($0)" } ?? ""))
            #if !REFERENCE_PDFKIT
            if note.name == .PDFDocumentDidBeginWrite { precondition(doc.dataRepresentation() == nil) }
            #endif
        }

        func check(_ count: Int) {
            var order = [String]()
            if count > 0 {
                order.append("PDFDidBeginDocumentWrite")
                for i in 0..<count {
                    order += ["PDFDidBeginPageWrite:\(i)", "PDFDidEndPageWrite:\(i)"]
                }
                order.append("PDFDidEndDocumentWrite")
            }
            precondition(events == order, "\(events)")
            events.removeAll()
        }
    }

    static func checkWriteNotifications(_ output: URL) {
        let observer = WriteEvents()
        let center = NotificationCenter.default
        for name: Notification.Name in [.PDFDocumentDidBeginWrite, .PDFDocumentDidEndWrite,
                                        .PDFDocumentDidBeginPageWrite, .PDFDocumentDidEndPageWrite] {
            center.addObserver(observer, selector: #selector(WriteEvents.record(_:)), name: name, object: nil)
        }
        defer { center.removeObserver(observer) }
        let source = PDFDocument()
        observer.expected = source
        for i in 0..<3 { source.insert(PDFPage(), at: i) }
        let data = source.dataRepresentation()!
        observer.check(3)
        let doc = PDFDocument(data: data)!
        observer.expected = doc
        let file = output.appendingPathComponent("write-progress.pdf")
        precondition(doc.write(to: file))
        observer.check(0)
        let note = PDFAnnotation(bounds: CGRect(x: 10, y: 20, width: 30, height: 30), forType: .text, withProperties: nil)
        note.contents = "Progress"
        doc.page(at: 1)!.addAnnotation(note)
        precondition(doc.write(toFile: file.path))
        observer.check(0)
        precondition(PDFDocument(url: file)?.page(at: 1)?.annotations.first?.contents == "Progress")
        let burned = doc.dataRepresentation(options: [PDFDocumentWriteOption.burnInAnnotationsOption: true])!
        observer.check(3)
        precondition(PDFDocument(data: burned)?.pageCount == 3)
        let changed = PDFDocument(data: data)!
        observer.expected = changed
        changed.removePage(at: 1)
        precondition(changed.write(to: file))
        observer.check(2)
        precondition(PDFDocument(url: file)?.pageCount == 2)
        changed.exchangePage(at: 0, withPageAt: 1)
        precondition(changed.dataRepresentation() != nil)
        observer.check(2)
    }

    final class FindEvents: NSObject {
        var events = [String]()
        var onMatch: ((PDFSelection) -> Void)?

        @MainActor @objc func record(_ notification: Notification) {
            let doc = notification.object as! PDFDocument
            precondition(Thread.isMainThread)
            switch notification.name {
            case .PDFDocumentDidBeginFind:
                precondition(doc.isFinding)
                events.append("begin")
            case .PDFDocumentDidEndFind:
                precondition(!doc.isFinding)
                events.append("end")
            case .PDFDocumentDidBeginPageFind, .PDFDocumentDidEndPageFind:
                let page = notification.userInfo![PDFDocumentPageIndexKey] as! NSNumber
                let prefix = notification.name == .PDFDocumentDidBeginPageFind ? "+" : "-"
                events.append(prefix + page.stringValue)
            case .PDFDocumentDidFindMatch:
                let match = notification.userInfo![PDFDocumentFoundSelectionKey] as! PDFSelection
                let page = match.pages.first!
                precondition(page.document === doc && match.numberOfTextRanges(on: page) == 1)
                let range = match.range(at: 0, on: page)
                let selected = (page.string! as NSString).substring(with: range)
                #if REFERENCE_PDFKIT
                // The SDK includes the line separator in the range of a line-final word.
                precondition(selected == match.string || selected == match.string! + "\n")
                #else
                precondition(selected == match.string)
                #endif
                events.append(match.string!)
                onMatch?(match)
            default: preconditionFailure()
            }
        }
    }

    final class FindDelegate: NSObject, PDFDocumentDelegate {
        var events = [String]()
        func documentDidBeginDocumentFind(_ notification: Notification) { events.append("begin") }
        func documentDidEndDocumentFind(_ notification: Notification) { events.append("end") }
        func didMatchString(_ instance: PDFSelection) { events.append(instance.string!) }
    }

    @MainActor static func checkFind() async {
        let doc = PDFDocument(data: fixture())!
        let observer = FindEvents()
        let center = NotificationCenter.default
        for name: Notification.Name in [.PDFDocumentDidBeginFind, .PDFDocumentDidEndFind,
                                         .PDFDocumentDidBeginPageFind, .PDFDocumentDidEndPageFind, .PDFDocumentDidFindMatch] {
            center.addObserver(observer, selector: #selector(FindEvents.record(_:)), name: name, object: doc)
        }
        defer { center.removeObserver(observer) }
        func waitForEnd() async {
            for _ in 0..<500 where doc.isFinding { try! await Task.sleep(for: .milliseconds(10)) }
            precondition(!doc.isFinding)
        }
        doc.beginFindString("Alpha", withOptions: [])
        precondition(doc.isFinding && observer.events == ["begin"])
        doc.cancelFindString()
        precondition(!doc.isFinding && observer.events == ["begin", "end"])
        observer.events = []
        doc.beginFindStrings(["beta", "alpha", "Gamma", "Delta"], withOptions: [.caseInsensitive, .backwards])
        await waitForEnd()
        precondition(observer.events == ["begin", "+1", "Delta", "-1", "+0", "beta", "Alpha", "Gamma", "-0", "end"],
                     "\(observer.events)")
        observer.events = []
        let delegate = FindDelegate()
        doc.delegate = delegate
        doc.beginFindString("gamma", withOptions: .caseInsensitive)
        await waitForEnd()
        precondition(delegate.events == ["begin", "Gamma", "end"])
        precondition(observer.events == ["begin", "+0", "-0", "+1", "-1", "end"])
        doc.delegate = nil
        #if !REFERENCE_PDFKIT
        observer.events = []
        observer.onMatch = { [weak doc, weak observer] _ in
            observer?.onMatch = nil
            doc?.cancelFindString()
            doc?.beginFindString("Delta", withOptions: [])
        }
        doc.beginFindString("a", withOptions: .caseInsensitive)
        await waitForEnd()
        precondition(observer.events == ["begin", "+0", "A", "end", "begin", "+0", "-0", "+1", "Delta", "-1", "end"])
        observer.events = []
        doc.beginFindString("Alpha", withOptions: [])
        doc.beginFindString("Delta", withOptions: [])
        await waitForEnd()
        precondition(observer.events == ["begin", "end", "begin", "+0", "-0", "+1", "Delta", "-1", "end"])
        observer.events = []
        doc.beginFindString("Alpha", withOptions: [])
        doc.exchangePage(at: 0, withPageAt: 1)
        await waitForEnd()
        precondition(observer.events == ["begin", "end"])
        #endif
    }

    static func checkNamedActions(_ url: URL, verify: Bool) {
        let names: [PDFActionNamedName] = [.nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward,
                                           .goToPage, .find, .print, .zoomIn, .zoomOut]
        let doc = verify ? PDFDocument(url: url)! : PDFDocument(data: fixture())!
        let page = doc.page(at: 0)!
        if !verify {
            let root = PDFOutline()
            let anchor = PDFOutline()
            anchor.label = "Page"
            anchor.destination = PDFDestination(page: page, at: CGPoint(x: 40, y: 40))
            root.insertChild(anchor, at: 0)
            for (i, name) in names.enumerated() {
                let link = PDFAnnotation(bounds: CGRect(x: 20, y: 16 + i * 10, width: 60, height: 8),
                                         forType: .link, withProperties: nil)
                let action = PDFActionNamed(name: name)
                let copy = action.copy() as! PDFActionNamed
                copy.name = .none
                precondition(action.type == "Named" && action.name == name && name.rawValue == i + 1)
                link.action = action
                page.addAnnotation(link)
                let item = PDFOutline()
                item.label = "Action \(i)"
                item.action = PDFActionNamed(name: name)
                root.insertChild(item, at: i + 1)
            }
            doc.outlineRoot = root
            precondition(doc.write(to: url))
            return
        }
        let links = page.annotations.filter { $0.type == "Link" }.sorted { $0.bounds.minY < $1.bounds.minY }
        precondition(links.count == names.count)
        for (i, name) in names.enumerated() {
            precondition((links[i].action as? PDFActionNamed)?.name == name)
            if CommandLine.arguments.contains("--outline") {
                precondition((doc.outlineRoot?.child(at: i + 1)?.action as? PDFActionNamed)?.name == name)
            }
        }
        #if !REFERENCE_PDFKIT
        let clone = doc.copy() as! PDFDocument
        (clone.page(at: 0)!.annotations.first!.action as! PDFActionNamed).name = .find
        precondition((links[0].action as? PDFActionNamed)?.name == .nextPage)
        let chain = PDFDocument(data: fixture(entries: """
            /Annots [<< /Type /Annot /Subtype /Link /Rect [30 40 90 60]
            /A << /S /Named /N /NextPage /Next << /S /Named /N /Print >> >> >>]
            """))!
        let link = chain.page(at: 0)!.annotations[0]
        let action = link.action as! PDFActionNamed
        precondition(action.name == .nextPage)
        action.name = .none
        precondition(chain.dataRepresentation() == nil)
        action.name = .zoomOut
        let output = url.deletingPathExtension().appendingPathExtension("retargeted.pdf")
        precondition(chain.write(to: output))
        let saved = PDFDocument(url: output)!
        precondition((saved.page(at: 0)!.annotations[0].action as? PDFActionNamed)?.name == .zoomOut)
        #endif
    }

    static func checkImagePages(_ output: URL, verify: Bool) throws {
        typealias Key = PDFPage.ImageInitializationOption
        precondition([Key.mediaBox, .rotation, .upscaleIfSmaller, .compressionQuality].map(\.rawValue) ==
            ["MediaBox", "Rotation", "UpscaleIfSmaller", "CompressionQuality"].map { "PDFPageImageInitializationOption" + $0 })
        let context = CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 320,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        let image = NSImage(cgImage: context.makeImage()!, size: CGSize(width: 40, height: 20))
        let box = CGRect(x: 0, y: 0, width: 160, height: 120)
        let shifted = box.offsetBy(dx: 10, dy: 15)
        let natural = PDFPage(image: image, options: [:])!
        precondition(natural.bounds(for: .mediaBox).size == CGSize(width: 80, height: 40))
        let offsetPage = PDFPage(image: image, options: [.mediaBox: NSValue(rect: shifted)])!
        precondition(offsetPage.bounds(for: .mediaBox) == shifted)
        let doc = verify ? PDFDocument(url: output)! : PDFDocument()
        func red(_ data: Data, _ x: Int, _ y: Int) -> Bool {
            let i = 4 * ((219 - y) * 240 + 20 + x)
            return data[i] > 235 && data[i + 1] < 20 && data[i + 2] < 20 && data[i + 3] > 235
        }
        for i in 0..<7 {
            let angle = [0, 90, 180, 270, 0, 90, 0][i]
            let size = i == 0 ? image.size : i < 4 ? (i % 2 == 0 ? CGSize(width: 80, height: 40) : CGSize(width: 40, height: 80))
                : (i == 6 ? CGSize(width: 40, height: 60) : box.size)
            if !verify {
                var options: [Key: Any] = [.rotation: angle]
                if i >= 4 { options[.mediaBox] = NSValue(rect: CGRect(origin: .zero, size: size)) }
                if i == 5 { options[.upscaleIfSmaller] = true }
                if i == 6 { options[.compressionQuality] = 0.75 }
                let page = i == 0 ? PDFPage(image: image)! : PDFPage(image: image, options: options)!
                doc.insert(page, at: i)
            }
            let page = doc.page(at: i)!
            precondition(page.bounds(for: .mediaBox) == CGRect(origin: .zero, size: size) && page.rotation == 0)
            let bytes = pixels(page, box: .mediaBox)
            let (x, y) = [(10,10), (20,20), (60,20), (20,60), (60,60), (80,8), (10,30)][i]
            precondition(red(bytes, x, y))
            precondition(!red(bytes, Int(size.width) - x, Int(size.height) - y))
            if i == 4 { precondition(!red(bytes, 22, 60)) }
            if i == 6 { precondition(!red(bytes, 10, 10)) }
        }
        precondition(doc.pageCount == 7)
        if !verify { try doc.dataRepresentation()!.write(to: output) }
        #if !REFERENCE_PDFKIT
        precondition(PDFPage(image: image, options: [.rotation: 45]) == nil)
        precondition(PDFPage(image: image, options: [.mediaBox: CGRect.zero]) == nil)
        precondition(PDFPage(image: image, options: [.compressionQuality: 1.1]) == nil)
        precondition(PDFPage(image: image, options: [.compressionQuality: Double.nan]) == nil)
        let detached = PDFPage(image: image, options: [.rotation: -90])!
        precondition(detached.document == nil && detached.bounds(for: .mediaBox).size == CGSize(width: 40, height: 80))
        detached.rotation = 90
        let copy = detached.copy() as! PDFPage
        precondition(copy.rotation == 90 && copy.dataRepresentation != nil)
        let moved = PDFDocument(data: offsetPage.dataRepresentation!)!
        precondition(moved.page(at: 0)!.bounds(for: .mediaBox) == shifted)
        let note = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 18, height: 18), forType: .text)
        note.contents = "Image review"
        moved.page(at: 0)!.addAnnotation(note)
        let reviewed = PDFDocument(data: try moved.serialized())!
        let sheet = reviewed.page(at: 0)!
        precondition(sheet.annotations.first?.contents == "Image review")
        precondition(red(pixels(sheet, box: .mediaBox), 60, 60))
        let wide = CGContext(data: nil, width: 4097, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let panorama = NSImage(cgImage: wide.makeImage()!, size: CGSize(width: 4097, height: 4))
        let largePage = PDFPage(image: panorama, options: [.compressionQuality: 1])!
        precondition(largePage.bounds(for: .mediaBox).width == 4097 && largePage.dataRepresentation != nil)
        #endif
    }

    private final class LegacyCircle: PDFAnnotationCircle {}

    private final class LegacyFactory: NSObject, PDFDocumentDelegate {
        var calls = [String]()
        func `class`(forAnnotationType kind: String) -> AnyClass {
            calls.append(kind)
            return kind == "Circle" ? LegacyCircle.self : PDFAnnotation.self
        }
        func `class`(forAnnotationClass annotationClass: AnyClass) -> AnyClass {
            calls.append(String(describing: annotationClass))
            return annotationClass
        }
    }

    @MainActor static func checkWidgetText(_ file: URL, verify: Bool) throws {
        if verify {
            let doc = PDFDocument(url: file)!
            let fields = doc.page(at: 0)!.annotations
            let text = fields.first { $0.fieldName == "notes" }!
            precondition(text.widgetStringValue == "Revised" && text.alignment == .right)
            precondition(text.font?.pointSize == 14 && text.font?.fontName == "Courier")
            let color = text.fontColor!.usingColorSpace(.sRGB)!
            precondition(color.blueComponent > 0.95 && color.redComponent < 0.05)
            precondition(fields.first { $0.fieldName == "choice" }?.widgetStringValue == "Two")
            return
        }
        #if !REFERENCE_PDFKIT
        let inherited = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Widget /Rect [25 30 75 60]
            /Parent << /FT /Tx /T (inherited) /DA (/Cour 11 Tf 0 0 1 rg) /Q 1 >> >>]
            """))!
        let child = inherited.page(at: 0)!.annotations[0]
        precondition(child.font?.fontName == "Courier" && child.font?.pointSize == 11)
        precondition(child.fontColor?.usingColorSpace(.sRGB)?.blueComponent == 1 && child.alignment == .center)
        let doc = PDFDocument(data: fixture(rotation: 0))!
        let page = doc.page(at: 0)!
        let text = PDFAnnotationTextWidget(bounds: CGRect(x: 20, y: 30, width: 150, height: 24))
        text.setFieldName("notes")
        text.setFont(NSFont(name: "Courier", size: 14)!)
        text.setFontColor(.red)
        text.setAlignment(.right)
        text.setStringValue("Sample")
        page.addAnnotation(text)
        let choice = PDFAnnotationChoiceWidget(bounds: CGRect(x: 20, y: 100, width: 150, height: 24))
        choice.setFieldName("choice")
        choice.setIsListChoice(false)
        choice.setChoices(["One", "Two"])
        choice.setStringValue("Two")
        choice.setFont(NSFont(name: "Times-Roman", size: 11)!)
        page.addAnnotation(choice)
        let data = try doc.serialized()
        let read = PDFDocument(data: data)!
        let sheet = read.page(at: 0)!
        let field = sheet.annotations.first { $0.fieldName == "notes" }!
        let menu = sheet.annotations.first { $0.fieldName == "choice" }!
        precondition(field.font?.fontName == "Courier" && field.font?.pointSize == 14 && field.alignment == .right)
        precondition(menu.font?.fontName == "Times-Roman" && menu.font?.pointSize == 11)
        let original = field.fontColor!
        field.fontColor = .blue
        field.fontColor = original
        let unchanged = try read.serialized()
        precondition(unchanged == data)
        field.fontColor = .blue
        let changed = try read.serialized()
        let after = PDFDocument(data: changed)!
        let update = after.page(at: 0)!.annotations.first { $0.fieldName == "notes" }!
        precondition(update.font?.fontName == "Courier" && update.font?.pointSize == 14 && update.alignment == .right)
        #if METAL_PDF_CLIENT
        let before = PDFDocument(data: data)!
        func colored(_ page: PDFPage, _ channel: Int) -> [Int] {
            let image = pixels(page)
            return stride(from: 0, to: image.count, by: 4).filter {
                image[$0 + channel] > 120 && image[$0 + 2 - channel] < 50
            }
        }
        let red = colored(before.page(at: 0)!, 0)
        precondition(!red.isEmpty && red == colored(after.page(at: 0)!, 2))
        #endif
        update.widgetStringValue = "Revised"
        let revised = try after.serialized()
        try revised.write(to: file)
        let extended = PDFDocument(data: revised)!
        let extra = PDFAnnotation(bounds: CGRect(x: 20, y: 25, width: 110, height: 24), forType: .widget)
        extra.fieldName = "additional"
        extra.widgetFieldType = .text
        extra.font = NSFont(name: "Courier", size: 9)!
        extra.widgetStringValue = "More"
        extended.page(at: 1)!.addAnnotation(extra)
        let automatic = PDFAnnotation(bounds: CGRect(x: 20, y: 55, width: 110, height: 24), forType: .widget)
        automatic.fieldName = "automatic"
        automatic.widgetFieldType = .text
        automatic.widgetStringValue = "Auto"
        extended.page(at: 1)!.addAnnotation(automatic)
        let more = PDFDocument(data: try extended.serialized())!
        let newer = more.page(at: 1)!.annotations
        let duplicate = newer.first { $0.fieldName == "additional" }!
        precondition(duplicate.font?.fontName == "Courier" && duplicate.font?.pointSize == 9)
        let auto = newer.first { $0.fieldName == "automatic" }!
        auto.fontColor = .blue
        let reloaded = PDFDocument(data: try more.serialized())!
        let autoText = reloaded.page(at: 1)!.annotations.first { $0.fieldName == "automatic" }!
        precondition((autoText.value(forAnnotationKey: .defaultAppearance) as? String)?.contains(" 0.000000 Tf") == true)
        let first = reloaded.page(at: 0)!.annotations.first { $0.fieldName == "notes" }!
        precondition(first.font?.fontName == "Courier" && first.font?.pointSize == 14)
        let mixed = PDFDocument(data: revised)!
        let mixedPage = mixed.page(at: 0)!
        let remaining = mixedPage.annotations.first { $0.fieldName == "notes" }!
        mixedPage.removeAnnotation(mixedPage.annotations.first { $0.fieldName == "choice" }!)
        remaining.font = NSFont(name: "Helvetica-Bold", size: 12)!
        remaining.alignment = .center
        let final = PDFDocument(data: try mixed.serialized())!
        let marks = final.page(at: 0)!.annotations
        precondition(marks.count == 1 && marks[0].font?.fontName == "Helvetica-Bold")
        precondition(marks[0].alignment == .center && marks[0].widgetStringValue == "Revised")
        #endif
    }

    @MainActor static func checkLegacyWidgets(_ file: URL, verify: Bool) throws {
        if verify {
            let doc = PDFDocument(url: file)!
            let factory = LegacyFactory()
            doc.delegate = factory
            let marks = doc.page(at: 0)!.annotations
            let text = marks.first { $0.fieldName == "notes" }!
            let choice = marks.first { $0.fieldName == "menu" }!
            let button = marks.first { $0.fieldName == "check" }!
            precondition(text.widgetStringValue == "Hello" && text.isMultiline && text.maximumLength == 32)
            precondition(choice.choices == ["One", "Two"] && choice.widgetStringValue == "Two")
            precondition(button.buttonWidgetState == .onState)
            #if !REFERENCE_PDFKIT
            precondition(text is PDFAnnotationTextWidget && choice is PDFAnnotationChoiceWidget)
            precondition(button is PDFAnnotationButtonWidget)
            precondition(factory.calls.filter { $0 == "Widget" }.count == 3)
            #endif
            return
        }
        #if !REFERENCE_PDFKIT
        let input = fixture(entries: """
            /Annots [<< /Subtype /Widget /Rect [25 30 75 60] /Parent << /FT /Tx /T (parent) >> >>
                     << /Subtype /Widget /Rect [25 65 75 95] /FT /Sig /T (signature) >>]
            """)
        let inherited = PDFDocument(data: input)!
        let factory = LegacyFactory()
        inherited.delegate = factory
        let marks = inherited.page(at: 0)!.annotations
        precondition(marks.first is PDFAnnotationTextWidget && marks.first?.fieldName == "parent")
        precondition(type(of: marks[1]) == PDFAnnotation.self)
        #endif
        let doc = PDFDocument(data: fixture())!
        let page = doc.page(at: 0)!
        let box = CGRect(x: 25, y: 32, width: 90, height: 24)
        let text = PDFAnnotationTextWidget(bounds: box)
        text.setFieldName("notes")
        text.setMaximumLength(32)
        text.setIsMultiline(true)
        text.setAttributedStringValue(NSAttributedString(string: "Hello", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        precondition(text.attributedStringValue().string == "Hello" && text.stringValue() == "Hello")
        text.setRotation(90)
        precondition(text.rotation() == 90)
        text.setRotation(0)
        let choice = PDFAnnotationChoiceWidget(bounds: box.offsetBy(dx: 0, dy: 32))
        precondition(choice.isListChoice())
        choice.setFieldName("menu")
        choice.setChoices(["One", "Two"])
        choice.setStringValue("Two")
        let button = PDFAnnotationButtonWidget(bounds: CGRect(x: 25, y: 96, width: 18, height: 18))
        button.setFieldName("check")
        button.setControlType(.checkBoxControl)
        button.setOnStateValue("Yes")
        button.setState(1)
        precondition(button.state() == 1)
        for mark in [text, choice, button] as [PDFAnnotation] { page.addAnnotation(mark) }
        try doc.dataRepresentation()!.write(to: file)
    }

    @MainActor static func checkLegacyClasses(_ file: URL, verify: Bool) throws {
        if verify {
            let doc = PDFDocument(url: file)!
            let marks = doc.page(at: 0)!.annotations
            let types = Set(marks.compactMap { $0.type })
            precondition(types.isSuperset(of: ["Circle", "Square", "Ink", "Line", "Text", "FreeText",
                                                "Link", "Underline", "Stamp"]))
            precondition(marks.first { $0.type == "Link" }?.url?.host == "example.org")
            return
        }
        let input = fixture(entries: """
            /Annots [<< /Subtype /Square /Rect [25 30 75 60] >>
                     << /Subtype /Circle /Rect [80 30 130 60] >>]
            """)
        let read = PDFDocument(data: input)!
        let factory = LegacyFactory()
        read.delegate = factory
        let imported = read.page(at: 0)!.annotations
        precondition(imported[0] is PDFAnnotationSquare && imported[1] is LegacyCircle)
        precondition(factory.calls == ["Square", "PDFAnnotationSquare", "Circle"])
        let box = CGRect(x: 25, y: 30, width: 75, height: 45)
        let square = PDFAnnotationSquare(bounds: box)
        square.setInteriorColor(.red)
        let circle = LegacyCircle(bounds: box)
        circle.setInteriorColor(.green)
        precondition(square.interiorColor() == .red && circle.interiorColor() == .green)
        let line = PDFAnnotationLine(bounds: box)
        line.setStart(CGPoint(x: 3, y: 7))
        line.setEnd(CGPoint(x: 63, y: 37))
        line.setStart(PDFLineStyle.none)
        line.setEnd(PDFLineStyle.openArrow)
        precondition(line.startPoint().x == 3 && line.endPoint().y == 37 && line.endLineStyle() == .openArrow)
        let ink = PDFAnnotationInk(bounds: box)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 3, y: 5))
        path.line(to: CGPoint(x: 46, y: 25))
        ink.add(path)
        precondition(ink.paths().count == 1)
        ink.remove(path)
        precondition(ink.paths()?.isEmpty != false)
        ink.add(path)
        let markup = PDFAnnotationMarkup(bounds: box)
        precondition(markup.markupType() == .highlight && markup.quadrilateralPoints().count == 4)
        let inset = [CGPoint(x: 2, y: 40), CGPoint(x: 62, y: 40), CGPoint(x: 2, y: 5), CGPoint(x: 62, y: 5)]
        markup.setQuadrilateralPoints(inset.map { NSValue(point: $0) })
        precondition((markup.quadrilateralPoints() as? [NSValue])?.map(\.pointValue) == inset)
        markup.setMarkupType(.underline)
        let note = PDFAnnotationText(bounds: box)
        note.setIconType(.key)
        precondition(note.iconType() == .key)
        let popup = PDFAnnotationPopup(bounds: box)
        popup.setIsOpen(true)
        precondition(popup.isOpen())
        let free = PDFAnnotationFreeText(bounds: box)
        free.setFont(NSFont(name: "Helvetica", size: 11)!)
        free.setFontColor(.red)
        free.setAlignment(.center)
        free.contents = "Review"
        precondition(free.font().pointSize == 11 && free.fontColor() == .red && free.alignment() == .center)
        let link = PDFAnnotationLink(bounds: box)
        let location = PDFDestination(page: read.page(at: 1)!, at: CGPoint(x: 25, y: 55))
        link.setDestination(location)
        precondition(link.destination().point == location.point)
        link.setURL(URL(string: "https://example.org/"))
        precondition(link.url().host == "example.org")
        let stamp = PDFAnnotationStamp(bounds: box)
        stamp.setName("Approved")
        precondition(stamp.name() == "Approved")
        let doc = PDFDocument(data: fixture())!
        let page = doc.page(at: 0)!
        let items: [PDFAnnotation] = [square, circle, line, ink, markup, note, free, link, stamp]
        for item in items { page.addAnnotation(item) }
        try doc.dataRepresentation()!.write(to: file)
    }

    static func checkStreamRemoval(_ file: URL) throws {
        let source = fixture(rotation: 90, entries: """
            /Annots [<< /Type /Annot /Subtype /Square /Rect [25 30 80 60] /Contents (Review)
                       /C [1 0 0] /AP << /N 8 0 R /D 8 0 R /R 8 0 R >> >>
                     << /Type /Annot /Subtype /Link /Rect [25 70 80 95] /AP << /N 8 0 R >>
                       /A << /S /URI /URI (https://example.org/) >> >> 9 0 R]
            """, stamp: "0 0 1 rg 0 0 40 40 re f", sharedStamps: true)
        let doc = PDFDocument(data: source)!
        let marks = doc.page(at: 0)!.annotations
        precondition(marks.count == 3 && marks.allSatisfy(\.hasAppearanceStream))
        for mark in marks.prefix(2) {
            mark.removeAllAppearanceStreams()
            mark.removeAllAppearanceStreams()
            precondition(!mark.hasAppearanceStream)
        }
        precondition(marks[2].hasAppearanceStream && marks[0].contents == "Review")
        #if !REFERENCE_PDFKIT
        marks[2].removeAllAppearanceStreams()
        precondition(marks[2].hasAppearanceStream && marks[2].isHandwrittenSignature)
        precondition(marks[0].importedAppearance == nil && marks[1].importedAppearance == nil)
        marks[1].color = .blue
        let bytes = try doc.serialized()
        try bytes.write(to: file)
        let saved = PDFDocument(data: bytes)!
        let result = saved.page(at: 0)!.annotations
        precondition(result[0].hasAppearanceStream && result[0].contents == "Review")
        precondition(!result[1].hasAppearanceStream && result[1].url?.absoluteString == "https://example.org/")
        precondition(result[2].isHandwrittenSignature && result[2].hasAppearanceStream)
        let rollover = fixture(entries: """
            /Annots [<< /Type /Annot /Subtype /Link /Rect [25 70 80 95] /AP << /D 8 0 R /R 8 0 R >>
                       /A << /S /URI /URI (https://example.org/) >> >>
                     << /Type /Annot /Subtype /Square /F 128 /Rect [25 30 80 60] /AP << /N 8 0 R >> >>
                     << /Type /Annot /Subtype /Circle /Rect [100 30 155 60] >>]
            """, stamp: "1 0 0 rg 0 0 40 40 re f")
        let partial = PDFDocument(data: rollover)!
        let annotations = partial.page(at: 0)!.annotations
        precondition(!annotations[0].hasAppearanceStream && annotations[1].hasAppearanceStream)
        annotations[1].removeAllAppearanceStreams()
        annotations[2].removeAllAppearanceStreams()
        let unchanged = try partial.serialized()
        precondition(unchanged == rollover && annotations[1].hasAppearanceStream)
        annotations[0].removeAllAppearanceStreams()
        let cleaned = try partial.serialized()
        try cleaned.write(to: file.deletingLastPathComponent().appendingPathComponent("clear-rollover.pdf"))
        #endif
    }

    static func checkLegacyAnnotation(_ file: URL, verify: Bool) throws {
        let url = URL(string: "https://example.org/review")!
        let box = CGRect(x: 25, y: 32, width: 62, height: 37)
        if verify {
            let doc = PDFDocument(url: file)!
            let marks = doc.page(at: 0)!.annotations
            let link = marks.first { $0.type == "Link" }!
            precondition((link.mouseUpAction as? PDFActionURL)?.url == url && link.bounds == box)
            precondition(marks.contains { $0.type == "Square" && $0.contents == "Review" })
            return
        }
        let doc = PDFDocument(data: fixture())!
        let page = doc.page(at: 0)!
        let blank = PDFAnnotation(bounds: box)
        precondition(blank.type == nil && blank.bounds == box)
        precondition(blank.setValue("/Underline", forAnnotationKey: .subtype) && blank.type == "Underline")
        #if !REFERENCE_PDFKIT
        precondition(!blank.setValue("/Text", forAnnotationKey: .subtype))
        let destination = PDFDestination(page: doc.page(at: 1)!, at: CGPoint(x: 22, y: 38))
        let local = PDFAnnotation(dictionary: [PDFAnnotationKey.subtype: PDFAnnotationSubtype.link,
                                               PDFAnnotationKey.rect: NSValue(rect: box),
                                               PDFAnnotationKey.destination: destination], for: nil)
        precondition(local.destination === destination && local.mouseUpAction is PDFActionGoTo)
        precondition(local.page == nil && local.toolTip == destination.page?.label.map { "Go to page \($0)" })
        #endif
        for fields: [AnyHashable: Any] in [[:], ["/Rect": NSValue(rect: box)], ["/Subtype": "/Link"]] {
            let invalid = PDFAnnotation(dictionary: fields, for: page)
            precondition(invalid.type == nil && invalid.page == nil && page.annotations.isEmpty)
        }
        let target = PDFActionURL(url: url)
        let link = PDFAnnotation(dictionary: ["/Rect": NSValue(rect: box), "/Subtype": "/Link", "/A": target], for: page)
        precondition(link.page === page && link.action === target && link.mouseUpAction === target)
        precondition(link.toolTip == url.absoluteString)
        link.contents = ""
        precondition(link.toolTip == "")
        link.contents = nil
        link.mouseUpAction = PDFActionNamed(name: .nextPage)
        precondition((link.action as? PDFActionNamed)?.name == .nextPage && link.toolTip?.isEmpty == false)
        link.action = nil
        precondition(link.mouseUpAction == nil && link.toolTip == nil)
        link.mouseUpAction = target
        let square = PDFAnnotation(dictionary: [PDFAnnotationKey.rect: NSValue(rect: box.offsetBy(dx: 75, dy: 0)),
                                                PDFAnnotationKey.subtype: PDFAnnotationSubtype.square,
                                                PDFAnnotationKey.contents: "Review"], for: page)
        precondition(square.type == "Square" && square.toolTip == "Review" && page.annotations.count == 2)
        let detached = PDFAnnotation(dictionary: square.annotationKeyValues, for: nil)
        precondition(detached.page == nil && detached.bounds == square.bounds && detached.contents == "Review")
        try doc.dataRepresentation()!.write(to: file)
    }

    static func checkAnnotationCoding(_ directory: URL) throws {
        let box = CGRect(x: 25, y: 32, width: 62, height: 37)
        for kind in [PDFAnnotationSubtype.square, .circle, .text] {
            let file = directory.appendingPathComponent("archive-" + String(kind.rawValue.dropFirst()))
            #if REFERENCE_PDFKIT
            let mark = PDFAnnotation(bounds: box, forType: kind, withProperties: nil)
            mark.contents = "Review 中文"
            mark.userName = "Reviewer"
            mark.color = .red
            if kind != .text { mark.border?.lineWidth = 2.5 }
            try NSKeyedArchiver.archivedData(withRootObject: mark, requiringSecureCoding: false).write(to: file)
            #else
            let reader = try NSKeyedUnarchiver(forReadingFrom: Data(contentsOf: file))
            reader.requiresSecureCoding = true
            reader.setClass(PDFAnnotation.self, forClassName: "PDFAnnotation")
            reader.setClass(PDFBorder.self, forClassName: "PDFBorder")
            let decoded = reader.decodeObject(of: PDFAnnotation.self, forKey: NSKeyedArchiveRootObjectKey)!
            reader.finishDecoding()
            precondition(decoded.bounds == box && decoded.type == String(kind.rawValue.dropFirst()))
            precondition(decoded.userName == "Reviewer" && decoded.contents == "Review 中文")
            if kind != .text { precondition(decoded.border?.lineWidth == 2.5) }
            #endif
        }
        #if !REFERENCE_PDFKIT
        let original = PDFDocument(data: fixture())!
        let note = PDFAnnotation(bounds: box, forType: .text)
        note.contents = "Annotation only"
        note.userName = "Owner"
        precondition(note.setValue("note-archive", forAnnotationKey: .name))
        note.popup = PDFAnnotation(bounds: CGRect(x: 30, y: 45, width: 50, height: 45), forType: .popup)
        note.popup?.isOpen = true
        original.page(at: 0)!.addAnnotation(note)
        let neighbour = PDFAnnotation(bounds: box, forType: .text)
        neighbour.contents = "Other annotation"
        original.page(at: 0)!.addAnnotation(neighbour)
        let data = try NSKeyedArchiver.archivedData(withRootObject: note, requiringSecureCoding: true)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        let embedded = (plist["$objects"] as! [Any]).compactMap { $0 as? Data }.first { $0.starts(with: Data("%PDF".utf8)) }!
        let single = PDFDocument(data: embedded)!
        precondition(single.pageCount == 1 && single.page(at: 0)!.string?.isEmpty != false)
        precondition(single.page(at: 0)!.annotations.count == 2 && !embedded.contains(Data("Alpha beta".utf8)))
        let restored = try NSKeyedUnarchiver.unarchivedObject(ofClass: PDFAnnotation.self, from: data)!
        precondition(restored.page == nil && restored.popup?.page == nil && restored.popup?.isOpen == true)
        precondition(restored.value(forAnnotationKey: .name) as? String == "note-archive")
        precondition(restored.contents == note.contents && restored.userName == note.userName)
        let target = PDFDocument(data: fixture(rotation: 270))!
        target.page(at: 0)!.addAnnotation(restored)
        restored.contents = "Revised"
        let saved = PDFDocument(data: try target.serialized())!
        precondition(saved.page(at: 0)!.annotations.first?.contents == "Revised")
        precondition(note.page === original.page(at: 0) && note.contents == "Annotation only")
        #endif
    }

    #if !REFERENCE_PDFKIT
    static func roundTripArchive(_ mark: PDFAnnotation) throws -> PDFAnnotation {
        let bytes = try NSKeyedArchiver.archivedData(withRootObject: mark, requiringSecureCoding: true)
        let restored = try NSKeyedUnarchiver.unarchivedObject(ofClass: PDFAnnotation.self, from: bytes)!
        precondition(restored.page == nil && restored.type == mark.type && restored.bounds == mark.bounds)
        return restored
    }
    #endif

    static func checkBorders(_ directory: URL) throws {
        var pixels = Data()
        for style in [PDFBorderStyle.solid, .dashed, .beveled, .inset, .underline] {
            let border = PDFBorder()
            border.lineWidth = 2.375
            if style == .dashed { border.dashPattern = [3, 2.5] }
            border.style = style
            let archive = directory.appendingPathComponent("border-\(style.rawValue).archive")
            #if REFERENCE_PDFKIT
            try NSKeyedArchiver.archivedData(withRootObject: border, requiringSecureCoding: false).write(to: archive)
            #else
            let reader = try NSKeyedUnarchiver(forReadingFrom: Data(contentsOf: archive))
            reader.requiresSecureCoding = true
            reader.setClass(PDFBorder.self, forClassName: "PDFBorder")
            let imported = reader.decodeObject(of: PDFBorder.self, forKey: NSKeyedArchiveRootObjectKey)!
            reader.finishDecoding()
            let bytes = try NSKeyedArchiver.archivedData(withRootObject: imported, requiringSecureCoding: true)
            let restored = try NSKeyedUnarchiver.unarchivedObject(ofClass: PDFBorder.self, from: bytes)!
            for value in [imported, restored] {
                precondition(value.style == style && value.lineWidth == border.lineWidth)
                precondition(value.dashPattern as? [NSNumber] == border.dashPattern as? [NSNumber])
            }
            #endif
            for scale: CGFloat in [0.75, 1, 2] {
                for width: CGFloat in [0, 0.5, 1, 1.5, 2.375, 3] {
                    border.lineWidth = width
                    let context = CGContext(data: nil, width: 48, height: 36, bitsPerComponent: 8, bytesPerRow: 192,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    NSColor.red.setStroke()
                    NSColor.blue.setFill()
                    context.scaleBy(x: scale, y: scale)
                    let transform = context.ctm
                    border.draw(in: CGRect(x: 2.25, y: 1.875, width: 15.75, height: 10.5))
                    precondition(context.ctm == transform)
                    NSGraphicsContext.restoreGraphicsState()
                    let sample = Data(bytes: context.data!, count: 192 * 36)
                    precondition(sample.contains(where: { $0 != 0 }) == (width > 0))
                    pixels.append(sample)
                }
            }
        }
        let reference = directory.appendingPathComponent("border-samples.rgba")
        #if REFERENCE_PDFKIT
        try pixels.write(to: reference)
        #else
        let expected = try Data(contentsOf: reference)
        precondition(pixels == expected, "PDFBorder pixel mismatch")
        for (width, style, dash) in [(Double.nan, 0, [NSNumber(value: 1)]),
                                     (1, 99, [NSNumber(value: 1)]),
                                     (1, 1, [NSNumber(value: true)]),
                                     (1, 1, [NSNumber(value: -2)])] {
            let archive = NSKeyedArchiver(requiringSecureCoding: true)
            archive.encode(width, forKey: "PDFBorderLineWidth")
            archive.encode(style, forKey: "PDFBorderStyle")
            archive.encode(dash, forKey: "PDFBorderDashPattern")
            archive.finishEncoding()
            let reader = try NSKeyedUnarchiver(forReadingFrom: archive.encodedData)
            reader.requiresSecureCoding = true
            precondition(PDFBorder(coder: reader) == nil)
            reader.finishDecoding()
        }
        #endif
    }

    static func checkAnnotationNames() throws {
        let border = PDFBorder()
        border.lineWidth = 3
        border.dashPattern = [2, 4]
        let keys = border.borderKeyValues
        precondition(keys[PDFBorderKey.lineWidth] as? CGFloat == 3 && keys["W"] as? CGFloat == 3)
        precondition(keys[PDFBorderKey.style] as? Int == PDFBorderStyle.dashed.rawValue)
        precondition(keys[PDFBorderKey.dashPattern] as? [Int] == [2, 4])
        let frame = CGRect(x: 25, y: 45, width: 100, height: 50)
        let line = PDFAnnotation(bounds: frame, forType: .line, withProperties: nil)
        let endings: [PDFAnnotationLineEndingStyle] = [.none, .square, .circle, .diamond, .openArrow, .closedArrow]
        for (index, ending) in endings.enumerated() {
            let pair = [ending, PDFAnnotationLineEndingStyle.closedArrow]
            precondition(line.setValue(pair, forAnnotationKey: .lineEndingStyles))
            precondition(line.startLineStyle.rawValue == index && line.endLineStyle == .closedArrow)
            precondition(line.value(forAnnotationKey: .lineEndingStyles) as? [PDFAnnotationLineEndingStyle] == pair)
            precondition(line.annotationKeyValues["/LE"] as? [String] == pair.map(\.rawValue))
        }
        let modes: [PDFAnnotationHighlightingMode] = [.none, .invert, .outline, .push]
        precondition(modes.map(\.rawValue) == ["/N", "/I", "/O", "/P"])
        let link = PDFAnnotation(bounds: frame, forType: .link, withProperties: nil)
        for mode in modes {
            precondition(link.setValue(mode, forAnnotationKey: .highlightingMode))
            precondition(link.value(forAnnotationKey: .highlightingMode) as? PDFAnnotationHighlightingMode == mode)
            precondition(link.annotationKeyValues[PDFAnnotationKey.highlightingMode] as? String == mode.rawValue)
        }
        #if !REFERENCE_PDFKIT
        precondition(!link.setValue("/I /Invalid", forAnnotationKey: .highlightingMode))
        let doc = PDFDocument(data: fixture())!
        link.action = PDFActionNamed(name: .nextPage)
        doc.page(at: 0)!.addAnnotation(link)
        let bytes = try doc.serialized()
        let saved = PDFDocument(data: bytes)!
        let item = saved.page(at: 0)!.annotations[0]
        precondition(item.value(forAnnotationKey: .highlightingMode) as? String == "/P")
        precondition(item.setValue("/P", forAnnotationKey: .highlightingMode))
        precondition(saved.dataRepresentation() == bytes)
        precondition(item.setValue(PDFAnnotationHighlightingMode.outline, forAnnotationKey: .highlightingMode))
        let edited = PDFDocument(data: try saved.serialized())!
        let changed = edited.page(at: 0)!.annotations[0]
        precondition(changed.value(forAnnotationKey: .highlightingMode) as? String == "/O")
        changed.removeValue(forAnnotationKey: .highlightingMode)
        let cleared = PDFDocument(data: try edited.serialized())!
        precondition(cleared.page(at: 0)!.annotations[0].value(forAnnotationKey: .highlightingMode) == nil)
        #endif
    }

    static func checkWidgetAppearance(_ directory: URL) throws {
        try checkAnnotationNames()
        let look = PDFAppearanceCharacteristics()
        precondition(look.controlType == .unknownControl && look.rotation == 0)
        look.controlType = .pushButtonControl
        look.rotation = 90
        look.backgroundColor = .red
        look.borderColor = .blue
        look.caption = "Go"
        look.rolloverCaption = "Hover"
        look.downCaption = "Hold"
        let values: [AnyHashable: Any] = look.appearanceCharacteristicsKeyValues
        precondition(values["R"] as? Int == 90 && values["CA"] as? String == "Go")
        let push = PDFAnnotation(bounds: CGRect(x: 20, y: 30, width: 60, height: 80),
                                 forType: .widget, withProperties: nil)
        push.widgetFieldType = .button
        push.widgetControlType = .pushButtonControl
        push.fieldName = "Push"
        func style(_ item: PDFAnnotation) -> PDFAppearanceCharacteristics? {
            item.value(forAnnotationKey: .widgetAppearanceDictionary) as? PDFAppearanceCharacteristics
        }
        precondition(!push.isHighlighted && push.caption == nil && push.backgroundColor != nil)
        push.caption = "Submit"
        push.backgroundColor = .red
        precondition(style(push)?.caption == "Submit" && style(push)?.backgroundColor == .red)
        let initial = style(push)
        push.caption = nil
        push.backgroundColor = nil
        precondition(style(push) === initial && push.caption == nil && push.backgroundColor == nil)
        push.isHighlighted = true
        precondition((push.copy() as! PDFAnnotation).isHighlighted)
        push.isHighlighted = false
        precondition(push.setValue(look, forAnnotationKey: .widgetAppearanceDictionary))
        precondition(style(push) === look)
        precondition(push.setValue(PDFAnnotationHighlightingMode.push, forAnnotationKey: .highlightingMode))
        #if !REFERENCE_PDFKIT
        let doc = PDFDocument(data: fixture(rotation: 90))!
        let page = doc.page(at: 0)!
        page.addAnnotation(push)
        for button in [false, true] {
            let rect = CGRect(x: 90, y: button ? 85 : 30, width: button ? 25 : 80, height: 25)
            let item = PDFAnnotation(bounds: rect, forType: .widget, withProperties: nil)
            item.fieldName = button ? "Box" : "Label"
            item.widgetFieldType = button ? .button : .text
            if button {
                item.widgetControlType = .checkBoxControl
                item.buttonWidgetStateString = "Enabled"
                item.buttonWidgetState = .onState
            } else {
                item.widgetStringValue = "ABC"
            }
            let other = PDFAppearanceCharacteristics()
            other.backgroundColor = .yellow
            precondition(item.setValue(other, forAnnotationKey: .widgetAppearanceDictionary))
            page.addAnnotation(item)
        }
        let bytes = try doc.serialized()
        try bytes.write(to: directory.appendingPathComponent("widget-look.pdf"))
        let saved = PDFDocument(data: bytes)!
        let items = saved.page(at: 0)!.annotations
        let button = items.first { $0.fieldName == "Push" }!
        precondition(button.value(forAnnotationKey: .highlightingMode) as? String == "/P")
        let edited = style(button)!
        precondition(edited.controlType == .pushButtonControl && edited.rotation == 90)
        precondition(edited.caption == "Go" && edited.rolloverCaption == "Hover" && edited.downCaption == "Hold")
        button.caption = edited.caption
        button.backgroundColor = edited.backgroundColor
        #if METAL_PDF_CLIENT
        let sheet = saved.page(at: 0)!
        let normal = pixels(sheet)
        button.isHighlighted = true
        let down = pixels(sheet)
        precondition(down != normal)
        precondition(button.setValue(PDFAnnotationHighlightingMode.none, forAnnotationKey: .highlightingMode))
        precondition(pixels(sheet) == normal)
        precondition(button.setValue(PDFAnnotationHighlightingMode.invert, forAnnotationKey: .highlightingMode))
        let inverted = pixels(sheet)
        precondition(inverted != normal && inverted != down)
        precondition(button.setValue(PDFAnnotationHighlightingMode.outline, forAnnotationKey: .highlightingMode))
        let outline = pixels(sheet)
        precondition(outline != normal && outline != inverted && outline != down)
        func sample(_ bytes: Data, _ x: Int) -> [UInt8] {
            let pixel = CGPoint(x: x, y: 42).applying(sheet.transform(for: .cropBox))
            let i = 4 * ((219 - Int(pixel.y)) * 240 + 20 + Int(pixel.x))
            return Array(bytes[i..<i+4])
        }
        precondition(sample(normal, 35) == [255, 0, 0, 255])
        precondition(sample(inverted, 35) == [0, 255, 255, 255])
        precondition(sample(outline, 35) == sample(normal, 35))
        precondition(sample(normal, 21) == [0, 0, 255, 255])
        precondition(sample(outline, 21) == [255, 255, 0, 255])
        precondition(button.setValue(PDFAnnotationHighlightingMode.push, forAnnotationKey: .highlightingMode))
        precondition(saved.dataRepresentation() == bytes)
        button.isHighlighted = false
        precondition(pixels(sheet) == normal)
        #endif
        let unchanged = try saved.serialized()
        precondition(unchanged == bytes)
        let copy = button.copy() as! PDFAnnotation
        precondition(style(copy) !== edited && style(copy)?.caption == "Go")
        edited.rotation = 45
        precondition((try? saved.serialized()) == nil)
        edited.rotation = 270
        precondition(button.setValue(PDFAnnotationHighlightingMode.outline, forAnnotationKey: .highlightingMode))
        button.caption = "Next"
        button.backgroundColor = .green
        precondition(style(button) === edited && edited.caption == "Next" && edited.backgroundColor == .green)
        precondition(copy.caption == "Go" && copy.backgroundColor != .green)
        button.isHighlighted = true
        style(items.first { $0.fieldName == "Box" }!)!.backgroundColor = .blue
        items.first { $0.fieldName == "Label" }!.removeValue(forAnnotationKey: .widgetAppearanceDictionary)
        let result = try saved.serialized()
        try result.write(to: directory.appendingPathComponent("widget-look-edit.pdf"))
        let reopened = PDFDocument(data: result)!
        let fields = reopened.page(at: 0)!.annotations
        let final = style(fields.first { $0.fieldName == "Push" }!)!
        precondition(final.rotation == 270 && final.caption == "Next" && final.downCaption == "Hold")
        precondition(!fields.first { $0.fieldName == "Push" }!.isHighlighted)
        precondition(fields.first { $0.fieldName == "Push" }!.value(forAnnotationKey: .highlightingMode) as? String == "/O")
        let label = fields.first { $0.fieldName == "Label" }!
        precondition(style(label) == nil && label.widgetStringValue == "ABC")
        let box = fields.first { $0.fieldName == "Box" }!
        precondition(box.buttonWidgetState == .onState && box.buttonWidgetStateString == "Enabled")
        #endif
    }

    static func checkFileActions(_ directory: URL, verify: Bool) throws {
        let target = URL(fileURLWithPath: "target file.pdf", isDirectory: false, relativeTo: directory.absoluteURL)
        let url = directory.appendingPathComponent("file-actions.pdf")
        let point = CGPoint(x: 42.25, y: 77.5)
        let reset = PDFActionResetForm()
        precondition(reset.type == "ResetForm" && reset.fields == nil && reset.fieldsIncludedAreCleared)
        reset.fields = ["Parent.Child", "金额"]
        reset.fieldsIncludedAreCleared = false
        let remote = PDFActionRemoteGoTo(pageIndex: 1, at: point, fileURL: target)
        precondition(remote.type == "GoToR" && remote.url == target)
        if !verify {
            try fixture().write(to: target)
            let doc = PDFDocument(data: fixture())!
            let page = doc.page(at: 0)!
            let root = PDFOutline()
            for (i, action) in [reset, remote].enumerated() {
                let mark = PDFAnnotation(bounds: CGRect(x: 20, y: 20 + 30 * i, width: 60, height: 20),
                                         forType: .link, withProperties: nil)
                mark.action = action
                page.addAnnotation(mark)
                let item = PDFOutline()
                item.label = "Action \(i)"
                item.action = action
                root.insertChild(item, at: i)
            }
            doc.outlineRoot = root
            #if REFERENCE_PDFKIT
            precondition(doc.write(to: directory.appendingPathComponent("reset-reference.pdf")))
            #else
            let widget = PDFAnnotation(bounds: CGRect(x: 30, y: 90, width: 72, height: 24),
                                       forType: .widget, withProperties: nil)
            widget.widgetFieldType = .button
            widget.widgetControlType = .pushButtonControl
            widget.fieldName = "Clear"
            precondition(widget.setValue(reset, forAnnotationKey: .action))
            page.addAnnotation(widget)
            try doc.serialized().write(to: url)
            #endif
            return
        }
        let saved = PDFDocument(url: url)!
        let marks = saved.page(at: 0)!.annotations
        let links = marks.filter { $0.type == "Link" }.sorted { $0.bounds.minY < $1.bounds.minY }
        let clear = links[0].action as! PDFActionResetForm
        precondition(clear.fields == reset.fields && !clear.fieldsIncludedAreCleared)
        let jump = links[1].action as! PDFActionRemoteGoTo
        precondition(jump.pageIndex == 1 && jump.point == point)
        precondition(jump.url.path == target.path)
        #if !REFERENCE_PDFKIT
        for bad in ["/Next << /S /JavaScript /JS (ignored) >>", "/Fields [123]", "/Flags 2"] {
            let protected = PDFDocument(data: fixture(entries: """
                /Annots [<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /Rect [30 40 90 60]
                /A << /S /ResetForm \(bad) >> >>]
                """))!
            precondition(!protected.allowsDocumentChanges)
        }
        let sdk = PDFDocument(url: directory.appendingPathComponent("reset-reference.pdf"))!
        let source = sdk.page(at: 0)!.annotations.compactMap { $0.action as? PDFActionResetForm }.first!
        precondition(source.fields == reset.fields && !source.fieldsIncludedAreCleared)
        let button = marks.first { $0.fieldName == "Clear" }!
        precondition((button.action as? PDFActionResetForm)?.fields == reset.fields)
        let item = saved.outlineRoot!.child(at: 1)!
        precondition((item.action as? PDFActionRemoteGoTo)?.point == point)
        precondition(try! saved.serialized() == Data(contentsOf: url))
        let clone = saved.copy() as! PDFDocument
        (clone.page(at: 0)!.annotations.compactMap { $0.action as? PDFActionRemoteGoTo }.first!).pageIndex = 3
        precondition(jump.pageIndex == 1)
        jump.url = URL(string: "https://example.org/document.pdf")!
        precondition((try? saved.serialized()) == nil)
        jump.url = directory.appendingPathComponent("离线.pdf").absoluteURL
        jump.pageIndex = 7
        clear.fields = []
        clear.fieldsIncludedAreCleared = true
        button.removeValue(forAnnotationKey: .action)
        item.action = clear
        let edited = try saved.serialized()
        try edited.write(to: directory.appendingPathComponent("file-actions-edit.pdf"))
        let reopened = PDFDocument(data: edited)!
        let changed = reopened.page(at: 0)!.annotations
        let next = changed.compactMap { $0.action as? PDFActionRemoteGoTo }.first!
        precondition(next.pageIndex == 7 && next.url == jump.url)
        precondition(changed.first { $0.fieldName == "Clear" }!.action == nil)
        let final = reopened.outlineRoot!.child(at: 1)!.action as! PDFActionResetForm
        precondition(final.fields == [] && final.fieldsIncludedAreCleared)
        #endif
    }

    #if !REFERENCE_PDFKIT
    static func checkResetForm(_ directory: URL) throws {
        let draft = PDFDocument(data: fixture())!
        func field(_ title: String, _ type: PDFAnnotationWidgetSubtype, _ y: Int, page: Int = 0) -> PDFAnnotation {
            let item = PDFAnnotation(bounds: CGRect(x: 20, y: y, width: type == .button ? 14 : 80, height: 14),
                                     forType: .widget, withProperties: nil)
            item.fieldName = title
            item.widgetFieldType = type
            draft.page(at: page)!.addAnnotation(item)
            return item
        }
        let label = field("Name", .text, 108)
        label.widgetDefaultStringValue = "原值"
        label.widgetStringValue = "edited"
        let locked = field("Locked", .text, 90)
        locked.widgetStringValue = "protected"
        locked.isReadOnly = true
        let list = field("City", .choice, 70)
        list.choices = ["East", "West"]
        list.values = ["E", "W"]
        list.widgetDefaultStringValue = "W"
        list.widgetStringValue = "East"
        let box = field("Accept", .button, 50)
        box.widgetControlType = .checkBoxControl
        box.buttonWidgetStateString = "Agreed"
        box.widgetDefaultStringValue = "Agreed"
        for page in 0...1 {
            let radio = field("Route", .button, 28, page: page)
            radio.widgetControlType = .radioButtonControl
            radio.buttonWidgetStateString = page == 0 ? "North" : "South"
            radio.widgetDefaultStringValue = "North"
            radio.buttonWidgetState = page == 0 ? .offState : .onState
            radio.allowsToggleToOff = false
        }
        let original = try draft.serialized()
        let doc = PDFDocument(data: original)!
        let page = doc.page(at: 0)!
        let action = PDFActionResetForm()
        action.fields = ["Route"]
        let route = try doc.resetForm(action)
        precondition(route == IndexSet([0, 1]))
        func item(_ doc: PDFDocument, _ name: String, _ page: Int = 0) -> PDFAnnotation {
            doc.page(at: page)!.annotations.first { $0.fieldName == name }!
        }
        precondition(item(doc, "Route").buttonWidgetState == .onState)
        precondition(item(doc, "Route", 1).buttonWidgetState == .offState)
        precondition(item(doc, "Name").widgetStringValue == "edited")
        item(doc, "Name").isReadOnly = true
        action.fields = nil
        let changed = try doc.resetForm(action)
        precondition(changed == IndexSet(integer: 0))
        precondition(item(doc, "Name").widgetStringValue == "edited")
        precondition(item(doc, "City").widgetStringValue == "West")
        precondition(item(doc, "Accept").buttonWidgetState == .onState)
        item(doc, "Name").isReadOnly = false
        let extra = PDFAnnotation(bounds: CGRect(x: 110, y: 35, width: 60, height: 14), forType: .widget)
        extra.widgetFieldType = .text
        extra.fieldName = "Pending"
        extra.widgetStringValue = "draft"
        extra.widgetDefaultStringValue = "initial"
        page.addAnnotation(extra)
        page.rotation = 270
        try doc.resetForm(action)
        precondition(doc.page(at: 0) === page && page.rotation == 270 && extra.widgetStringValue == "initial")
        let bytes = try doc.serialized()
        try bytes.write(to: directory.appendingPathComponent("reset-form.pdf"))
        let reopened = PDFDocument(data: bytes)!
        precondition(item(reopened, "Name").widgetStringValue == "原值")
        precondition(item(reopened, "Locked").widgetStringValue == "protected")
        precondition(item(reopened, "Pending").widgetStringValue == "initial")
        precondition(item(reopened, "City").widgetStringValue == "West")
        precondition(item(reopened, "Accept").buttonWidgetState == .onState)
        precondition(item(reopened, "Route").buttonWidgetState == .onState)
        precondition(item(reopened, "Route", 1).buttonWidgetState == .offState)
        let none = try reopened.resetForm(action)
        precondition(none.isEmpty && (try! reopened.serialized()) == bytes)
        let multi = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Widget /FT /Ch /Ff 2097152 /T (Options.Cities) /Rect [20 25 120 95]
                        /Opt [(A) (B) (C)] /I [1] /V (B) /DV [(A) (C)] /DA (/Helv 10 Tf 0 g) >>]
            """))!
        action.fields = ["Options"]
        try multi.resetForm(action)
        try multi.serialized().write(to: directory.appendingPathComponent("reset-multi.pdf"))
        action.fields = nil
        let invalid = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Widget /FT /Tx /T (One) /Rect [20 25 90 42] /V (A) /DV (B) /DA (/Helv 10 Tf 0 g) >>
                     << /Subtype /Widget /FT /Tx /T (Two) /Rect [20 55 90 72] /V (C) /DV (Too long) /MaxLen 2 /DA (/Helv 10 Tf 0 g) >>]
            """))!
        let before = try invalid.serialized()
        precondition((try? invalid.resetForm(action)) == nil)
        precondition(item(invalid, "One").widgetStringValue == "A" && (try! invalid.serialized()) == before)
    }
    #endif

    static func checkKeyAccess() {
        let box = CGRect(x: 30, y: 35, width: 100, height: 40)
        let note = PDFAnnotation(bounds: box, forType: .text, withProperties: nil)
        precondition(note.setValue("note-id", forAnnotationKey: .name))
        precondition(note.setValue("Example", forAnnotationKey: .contents))
        precondition(note.setValue(NSNumber(value: 4), forAnnotationKey: .flags))
        precondition(note.setBoolean(true, forAnnotationKey: .open))
        precondition(note.setRect(box.offsetBy(dx: 4, dy: 6), forAnnotationKey: .rect))
        let values: [AnyHashable: Any] = note.annotationKeyValues
        precondition(values["/NM"] as? String == "note-id" && note.contents == "Example")
        precondition((note.value(forAnnotationKey: .flags) as? NSNumber)?.intValue == 4)
        precondition(note.bounds.origin == CGPoint(x: 34, y: 41))
        note.removeValue(forAnnotationKey: .name)
        precondition(note.value(forAnnotationKey: .name) == nil)
        let highlight = PDFAnnotation(bounds: box, forType: .highlight, withProperties: nil)
        highlight.quadrilateralPoints = [CGPoint(x: 0, y: 40), CGPoint(x: 100, y: 40),
                                         CGPoint.zero, CGPoint(x: 100, y: 0)].map { NSValue(point: $0) }
        let points = highlight.value(forAnnotationKey: .quadPoints) as? [NSValue]
        precondition(points?.first?.pointValue == CGPoint(x: 30, y: 75))
    }

    #if !REFERENCE_PDFKIT
    static func checkKeyRoundTrip(in directory: URL) throws {
        let doc = PDFDocument(data: fixture(rotation: 90))!
        let box = CGRect(x: 30, y: 35, width: 120, height: 50)
        let spec = "/Cour 16 Tf 1 0 0 rg"
        let text = PDFAnnotation(bounds: box, forType: .freeText, withProperties: [
            PDFAnnotationKey.defaultAppearance: spec, PDFAnnotationKey.name: "field-01"
        ])
        text.contents = "Example"
        precondition(!text.setValue("0 0 1 1 re f", forAnnotationKey: .defaultAppearance))
        precondition(!text.setValue("unsafe", forAnnotationKey: .init(rawValue: "/A")))
        let stamp = PDFAnnotation(bounds: box, forType: .stamp)
        stamp.stamp = .named("/Approved")
        let sign = PDFAnnotationKey(rawValue: "/ReaddleSignType")
        let label = PDFAnnotationKey(rawValue: "/ReaddleStampText")
        precondition(stamp.setValue(1, forAnnotationKey: sign) && stamp.isHandwrittenSignature)
        precondition(stamp.setValue("Signed", forAnnotationKey: label))
        precondition(stamp.setValue("stamp-id", forAnnotationKey: .name))
        let mark = PDFAnnotation(bounds: box, forType: .highlight)
        let points = [CGPoint(x: 30, y: 85), CGPoint(x: 150, y: 85),
                      CGPoint(x: 30, y: 35), CGPoint(x: 150, y: 35)].map { NSValue(point: $0) }
        precondition(mark.setValue(points, forAnnotationKey: .quadPoints))
        precondition(mark.quadrilateralPoints?.first?.pointValue == CGPoint(x: 0, y: 50))
        mark.contents = "Remove this comment"
        for item in [text, stamp, mark] { doc.page(at: 0)!.addAnnotation(item) }
        let bytes = try doc.serialized()
        try bytes.write(to: directory.appendingPathComponent("keys.pdf"))
        let saved = PDFDocument(data: bytes)!
        let items = saved.page(at: 0)!.annotations
        precondition(items[0].value(forAnnotationKey: .name) as? String == "field-01")
        precondition(items[0].value(forAnnotationKey: .defaultAppearance) as? String == spec)
        precondition(items[0].font?.pointSize == 16)
        precondition(items[1].isHandwrittenSignature && items[1].value(forAnnotationKey: label) as? String == "Signed")
        precondition((items[1].value(forAnnotationKey: sign) as? NSNumber)?.intValue == 1)
        precondition(items[2].value(forAnnotationKey: .quadPoints) as? [NSValue] == points)
        precondition(items[0].setValue(spec, forAnnotationKey: .defaultAppearance))
        precondition(items[0].setValue("field-01", forAnnotationKey: .name))
        let unchanged = try saved.serialized()
        precondition(unchanged == bytes)
        precondition(items[0].setValue("field-02", forAnnotationKey: .name))
        items[1].removeValue(forAnnotationKey: .name)
        items[2].removeValue(forAnnotationKey: .contents)
        let updated = try saved.serialized()
        try updated.write(to: directory.appendingPathComponent("keys-updated.pdf"))
        let reopened = PDFDocument(data: updated)!
        let edited = reopened.page(at: 0)!.annotations
        precondition(edited[0].value(forAnnotationKey: .name) as? String == "field-02")
        precondition(edited[1].value(forAnnotationKey: .name) == nil && edited[1].isHandwrittenSignature)
    }

    static func checkMarkupHits() throws {
        let doc = PDFDocument(data: fixture(rotation: 270))!
        let page = doc.page(at: 0)!
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 35, width: 100, height: 60), forType: .highlight)
        let points = [CGPoint(x: 0, y: 20), CGPoint(x: 90, y: 50),
                      CGPoint(x: 0, y: 10), CGPoint(x: 90, y: 40)]
        mark.quadrilateralPoints = points.map { NSValue(point: $0) }
        page.addAnnotation(mark)
        let recovered = try roundTripArchive(mark)
        precondition(recovered.quadrilateralPoints == mark.quadrilateralPoints)
        precondition(page.annotation(at: CGPoint(x: 39, y: 52)) === mark)
        precondition(page.annotation(at: CGPoint(x: 39, y: 78)) == nil)
        mark.bounds.origin.y += 15
        precondition(page.annotation(at: CGPoint(x: 39, y: 52)) == nil)
        precondition(page.annotation(at: CGPoint(x: 39, y: 67)) === mark)
        mark.quadrilateralPoints = points.map { NSValue(point: CGPoint(x: $0.x, y: $0.y - 10)) }
        precondition(page.annotation(at: CGPoint(x: 39, y: 67)) == nil)
        let saved = PDFDocument(data: try doc.serialized())!
        precondition(saved.page(at: 0)!.annotation(at: CGPoint(x: 39, y: 57))?.type == "Highlight")
        precondition(saved.page(at: 0)!.annotation(at: CGPoint(x: 39, y: 67)) == nil)
    }

    static func checkAppearances(in directory: URL) throws {
        let red = PDFInkColor(red: 1, green: 0, blue: 0)
        let blue = PDFInkColor(red: 0, green: 0, blue: 1)
        let art = try PDFVectorAppearance(size: .init(width: 100, height: 50), commands: [
            .fill([.move(.init(x: 0, y: 0)), .line(.init(x: 20, y: 0)),
                   .line(.init(x: 0, y: 50)), .close], color: red),
            .stroke([.move(.init(x: 10, y: 5)), .quad(.init(x: 50, y: 42), .init(x: 95, y: 5))],
                    color: blue, width: 2),
            .text("复核 OK", in: .init(origin: .init(x: 24, y: 23), size: .init(width: 70, height: 26)),
                  size: 12, color: red)
        ])
        precondition((try? PDFVectorAppearance(size: art.size, commands: [
            .stroke([.line(.init(x: .nan, y: 0))], color: blue, width: 2)
        ])) == nil)
        let context = CGContext(data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(CGRect(x: 0, y: 0, width: 8, height: 6))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 0.6)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 6))
        let image = try PDFStampImage(context.makeImage()!)
        let box = CGRect(x: 30, y: 35, width: 120, height: 50)
        let doc = PDFDocument(data: fixture(rotation: 90))!
        let first = PDFAnnotation(bounds: box, forType: .square)
        first.appearance = .vector(art)
        first.contents = "Original"
        let second = PDFAnnotation(bounds: box, forType: .circle)
        second.appearance = .image(image)
        let stamp = PDFAnnotation(bounds: box, forType: .stamp)
        stamp.stamp = .image(image)
        stamp.appearance = .vector(art)
        for mark in [first, second, stamp] {
            try mark.regenerateAppearance()
            doc.page(at: 0)!.addAnnotation(mark)
        }
        let bytes = try doc.serialized()
        try bytes.write(to: directory.appendingPathComponent("appearances.pdf"))
        let cleared = PDFDocument(data: bytes)!
        let defaults = cleared.page(at: 0)!.annotations
        for item in defaults {
            item.removeAllAppearanceStreams()
            precondition(item.appearance == nil && item.importedAppearance == nil && !item.hasAppearanceStream)
        }
        let regenerated = try cleared.serialized()
        try regenerated.write(to: directory.appendingPathComponent("appearances-cleared.pdf"))
        let regeneratedDoc = PDFDocument(data: regenerated)!
        let regeneratedMarks = regeneratedDoc.page(at: 0)!.annotations
        precondition(regeneratedMarks.allSatisfy { $0.hasAppearanceStream && $0.appearance == nil })
        precondition(regeneratedMarks[2].stamp == .image(image))
        let saved = PDFDocument(data: bytes)!
        let marks = saved.page(at: 0)!.annotations
        precondition(marks.count == 3 && marks[2].stamp == .image(image))
        guard case .imported(let vector) = marks[0].appearance else { preconditionFailure() }
        marks[0].appearance = .imported(vector)
        let same = try saved.serialized()
        precondition(same == bytes)
        marks[0].userName = "Reviewer"
        marks[1].contents = "Image"
        let metadata = try saved.serialized()
        try metadata.write(to: directory.appendingPathComponent("appearances-metadata.pdf"))
        let target = PDFDocument(data: fixture(rotation: 270))!
        let transferred = PDFAnnotation(bounds: box, forType: .square)
        transferred.appearance = .imported(marks[1].importedAppearance!)
        transferred.contents = "Destination"
        target.page(at: 0)!.addAnnotation(transferred)
        let migrated = try target.serialized()
        try migrated.write(to: directory.appendingPathComponent("appearances-imported.pdf"))
        let reopened = PDFDocument(data: migrated)!
        precondition(reopened.page(at: 0)!.annotations[0].importedAppearance != nil)
        marks[1].appearance = .imported(vector)
        marks[0].appearance = .automatic
        marks[2].appearance = nil
        let reset = try saved.serialized()
        try reset.write(to: directory.appendingPathComponent("appearances-reset.pdf"))
        let final = PDFDocument(data: reset)!
        let results = final.page(at: 0)!.annotations
        precondition(results[0].appearance == nil && results[1].appearance != nil)
        precondition(results[2].appearance == nil && results[2].stamp == .image(image))
    }

    static func checkPens(in directory: URL) throws {
        let doc = PDFDocument(data: fixture(rotation: 270))!
        let frame = CGRect(x: 30, y: 35, width: 120, height: 50)
        let samples = [[0.0, 0.25, 1.0, 0.5], [1.0, 0.75]]
        let tips: [PDFPenStyle.Tip] = [.round, .square, .marker, .fountain]
        for tip in tips {
            let mark = PDFAnnotation(bounds: frame, forType: .ink)
            for points in [[CGPoint(x: 10, y: 12), CGPoint(x: 30, y: 28), CGPoint(x: 50, y: 14), CGPoint(x: 80, y: 32)],
                           [CGPoint(x: 90, y: 10), CGPoint(x: 110, y: 40)]] {
                let path = NSBezierPath()
                path.move(to: points[0])
                for p in points.dropFirst() { path.line(to: p) }
                mark.add(path)
            }
            mark.penStyle = .init(tip: tip, width: 4, pressureSensitivity: 0.8,
                                  pressureSamples: tip == .fountain ? samples : nil)
            mark.opacity = 0.65
            mark.contents = "Two strokes"
            if tip == .square { mark.border?.dashPattern = [5, 2] }
            try mark.validate()
            precondition(mark.border?.lineWidth == 4 && mark.canEditInkAppearance)
            doc.page(at: 0)!.addAnnotation(mark)
        }
        let bytes = try doc.serialized()
        let saved = PDFDocument(data: bytes)!
        let marks = saved.page(at: 0)!.annotations
        precondition(marks.map { $0.penStyle!.tip } == tips)
        for (i, mark) in marks.enumerated() {
            precondition(mark.penStyle == doc.page(at: 0)!.annotations[i].penStyle)
            precondition((mark.copy() as? PDFAnnotation)?.penStyle == mark.penStyle)
            let restored = try roundTripArchive(mark)
            precondition(restored.penStyle == mark.penStyle && restored.paths?.count == 2)
            mark.penStyle = doc.page(at: 0)!.annotations[i].penStyle
        }
        let unchanged = try saved.serialized()
        precondition(unchanged == bytes)
        let pen = marks[3]
        pen.penStyle?.pressureSamples = [[0, 1]]
        precondition((try? saved.serialized()) == nil)
        pen.penStyle?.pressureSamples = samples
        pen.border?.lineWidth = 6
        pen.color = .blue
        precondition(pen.penStyle?.width == 6)
        marks[1].penStyle?.width = 3
        let updated = try saved.serialized()
        let reopened = PDFDocument(data: updated)!
        let result = reopened.page(at: 0)!.annotations
        precondition(result[3].penStyle == pen.penStyle && result[3].paths?.count == 2)
        precondition(result[3].contents == pen.contents && abs(result[3].opacity - 0.65) < 0.00001)
        precondition(result[1].border?.dashPattern as? [NSNumber] == [5, 2])
        try bytes.write(to: directory.appendingPathComponent("pens.pdf"))
        try updated.write(to: directory.appendingPathComponent("pens-edited.pdf"))

        let raw = "/Subtype /Ink /Rect [30 35 150 85] /InkList [[40 47 60 63 80 49 110 67]] /BS << /W 4 >>"
        let legacy = PDFDocument(data: fixture(entries: "/Annots [<< \(raw) /SynomancerTapered 1 >>]"))!
        let old = legacy.page(at: 0)!.annotations[0]
        precondition(old.penStyle == PDFPenStyle(tip: .fountain, width: 4))
        old.color = .red
        let legacyBytes = try legacy.serialized()
        try legacyBytes.write(to: directory.appendingPathComponent("pens-legacy.pdf"))
        let opaque = PDFDocument(data: fixture(entries: "/Annots [<< \(raw) /AP << /N 8 0 R >> >>]", stamp: "0 0 4 4 re f"))!
        let foreign = opaque.page(at: 0)!.annotations[0]
        precondition(!foreign.canEditInkAppearance && foreign.penStyle == nil)
        foreign.userName = "Reviewer"
        let metadata = try opaque.serialized()
        try metadata.write(to: directory.appendingPathComponent("pens-opaque.pdf"))
        foreign.color = .blue
        precondition((try? opaque.serialized()) == nil)
    }

    static func checkRedactionSnapshots(in directory: URL) throws {
        let name = "review-待处理"
        let bounds = CGRect(x: 27, y: 60, width: 75, height: 45)
        let points = [CGPoint(x: 27, y: 105), CGPoint(x: 102, y: 105),
                      CGPoint(x: 27, y: 86), CGPoint(x: 102, y: 86),
                      CGPoint(x: 27, y: 79), CGPoint(x: 87, y: 79),
                      CGPoint(x: 27, y: 60), CGPoint(x: 87, y: 60)]
        let action = try PDFSnapshotAnnotation.markup(.redact, points: points, color: .red)
        let mark = PDFSnapshotAnnotation(page: 1, name: name, bounds: bounds, contents: "Check",
                                         author: "Author", modified: nil, opacity: 1, action: action)
        let review = PDFCatalogAnnotation.Review(state: .accepted, author: "Reviewer", date: nil)
        let original = fixture(rotation: 270, entries: """
            /Annots [<< /Subtype /Text /NM (unrelated) /Rect [115 40 135 60] /Contents (Keep) >>]
            """)
        let manifest = [name: 1, "unrelated": 1]
        let added = try PDFEditingDocument.snapshotting(original, removing: [:], adding: [mark], reviews: [name: review])
        func read(_ data: Data) throws -> PDFCatalogAnnotation {
            let source = PDFCatalogSource(url: directory.appendingPathComponent("snapshot.pdf"), data: data)!
            let valid = try source.verifiesSnapshot(manifest)
            let wrongPage = try source.verifiesSnapshot([name: 2])
            precondition(valid && !wrongPage)
            var records = [PDFCatalogAnnotation]()
            try source.forEachAnnotation(on: 1) { record, _ in records.append(record) }
            precondition(records.filter { $0.name == "unrelated" && $0.contents == "Keep" }.count == 1)
            let record = records.first { $0.name == name }!
            precondition(record.subtype == "Redact" && record.reviewHistory.map(\.state) == [.accepted])
            return record
        }
        let record = try read(added)
        precondition(record.bounds == bounds)
        let edit = PDFNativeSnapshot(page: 1, original: record, identifier: name,
                                     delta: CGSize(width: 5, height: -3), comment: "Moved")
        let moved = try PDFEditingDocument.snapshotting(added, removing: [:], adding: [], native: [edit],
                                                        reviewHistories: [name: record.reviewHistory])
        let next = try read(moved)
        precondition(next.bounds == bounds.offsetBy(dx: 5, dy: -3) && next.contents == "Moved")
        precondition((try? PDFEditingDocument.snapshotting(moved, removing: [:], adding: [], native: [edit])) == nil)
        precondition((try? PDFEditingDocument.snapshotting(moved, removing: [name: 2], adding: [])) == nil)
        precondition((try? PDFEditingDocument.snapshotting(moved, removing: [:], adding: [mark])) == nil)
        let shifted = points.map { CGPoint(x: $0.x + 5, y: $0.y - 3) }
        let blue = try PDFSnapshotAnnotation.markup(.redact, points: shifted, color: .init(red: 0, green: 0, blue: 1))
        let revised = PDFSnapshotAnnotation(page: 1, name: name, bounds: next.bounds, contents: next.contents,
                                            author: "Author", modified: nil, opacity: 1, action: blue)
        let redraw = PDFNativeSnapshot(original: next, redrawing: revised)
        let redrawn = try PDFEditingDocument.snapshotting(moved, removing: [:], adding: [], native: [redraw],
                                                          reviewHistories: [name: next.reviewHistory])
        let final = try read(redrawn)
        precondition(final.bounds == next.bounds && final.contents == next.contents)
        let removed = try PDFEditingDocument.snapshotting(redrawn, removing: [name: 1], adding: [])
        let restored = PDFDocument(data: removed)!
        precondition(restored.page(at: 0)!.annotations.map(\.contents) == ["Keep"])
        precondition(restored.findString("Alpha", withOptions: []).count == 1)
        try added.write(to: directory.appendingPathComponent("pending-added.pdf"))
        try moved.write(to: directory.appendingPathComponent("pending-moved.pdf"))
        try redrawn.write(to: directory.appendingPathComponent("pending-redrawn.pdf"))
        try removed.write(to: directory.appendingPathComponent("pending-removed.pdf"))
    }

    static func checkPendingRedactions(in directory: URL) throws {
        for rotation in [0, 90, 180, 270] {
            let doc = PDFDocument(data: fixture(rotation: rotation))!
            let mark = PDFAnnotation(bounds: CGRect(x: 27, y: 60, width: 75, height: 45), forType: .redact)
            let points = [CGPoint(x: 0, y: 45), CGPoint(x: 75, y: 45),
                          CGPoint(x: 0, y: 26), CGPoint(x: 75, y: 26),
                          CGPoint(x: 0, y: 19), CGPoint(x: 60, y: 19),
                          CGPoint(x: 0, y: 0), CGPoint(x: 60, y: 0)]
            mark.quadrilateralPoints = points.map { NSValue(point: $0) }
            mark.contents = "Pending review"
            doc.page(at: 0)!.addAnnotation(mark)
            let data = try doc.serialized()
            let saved = PDFDocument(data: data)!
            let loaded = saved.page(at: 0)!.annotations.first!
            precondition(loaded.type == "Redact" && loaded.markupType == .redact && loaded.hasAppearanceStream)
            precondition(loaded.quadrilateralPoints?.map(\.pointValue) == points)
            precondition(saved.findString("Alpha", withOptions: []).count == 1)
            loaded.markupType = .redact
            let unchanged = try saved.serialized()
            precondition(unchanged == data)
            loaded.markupType = .highlight
            let highlighted = PDFDocument(data: try saved.serialized())!
            let review = highlighted.page(at: 0)!.annotations.first!
            precondition(review.type == "Highlight" && review.contents == mark.contents)
            review.markupType = .redact
            let revised = try highlighted.serialized()
            let again = PDFDocument(data: revised)!
            let item = again.page(at: 0)!.annotations.first!
            precondition(item.type == "Redact" && item.hasAppearanceStream && item.bounds == loaded.bounds)
            precondition(item.quadrilateralPoints == mark.quadrilateralPoints)
            again.page(at: 0)!.removeAnnotation(item)
            let clean = PDFDocument(data: try again.serialized())!
            precondition(clean.page(at: 0)!.annotations.isEmpty && clean.findString("Alpha", withOptions: []).count == 1)
            if rotation == 0 {
                let removed = try PDFRedactedCopy(source: data, pageCount: saved.pageCount,
                                                  regions: [1: [loaded.bounds]], style: .blackout)
                let redacted = PDFDocument(data: removed.data)!
                precondition(redacted.page(at: 0)!.annotations.isEmpty)
                precondition(redacted.findString("Alpha", withOptions: []).isEmpty)
                try removed.data.write(to: directory.appendingPathComponent("pending-applied.pdf"))
                try data.write(to: directory.appendingPathComponent("pending-review.pdf"))
                try revised.write(to: directory.appendingPathComponent("pending-revised.pdf"))
            }
        }
        let imported = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Redact /Rect [27 60 102 105] /C [1 0 0] /OverlayText (Review) >>]
            """))!
        let rectangle = imported.page(at: 0)!.annotations.first!
        precondition(rectangle.markupType == .redact && rectangle.quadrilateralPoints == nil)
        rectangle.color = .blue
        let result = try imported.serialized()
        let reopened = PDFDocument(data: result)!
        let review = reopened.page(at: 0)!.annotations.first!
        precondition(review.type == "Redact" && review.hasAppearanceStream)
        try result.write(to: directory.appendingPathComponent("pending-rectangle.pdf"))
    }

    static func checkWaves(in directory: URL) throws {
        for rotation in [0, 90, 180, 270] {
            let doc = PDFDocument(data: fixture(rotation: rotation))!
            let mark = PDFAnnotation(bounds: CGRect(x: 29, y: 60, width: 100, height: 45), forType: .squiggly)
            let points = [CGPoint(x: 0, y: 40), CGPoint(x: 74, y: 45),
                          CGPoint(x: 0, y: 25), CGPoint(x: 74, y: 30),
                          CGPoint(x: 0, y: 17), CGPoint(x: 46, y: 17),
                          CGPoint(x: 0, y: 0), CGPoint(x: 46, y: 0),
                          CGPoint(x: 82, y: 0), CGPoint(x: 82, y: 45),
                          CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 45)]
            mark.quadrilateralPoints = points.map { NSValue(point: $0) }
            mark.underlineStyle = .init(amplitude: 1, wavelength: 5, lineWidth: 0.8)
            mark.contents = "Three waves"
            doc.page(at: 0)!.addAnnotation(mark)
            let data = try doc.serialized()
            let saved = PDFDocument(data: data)!
            let loaded = saved.page(at: 0)!.annotations.first!
            precondition(loaded.quadrilateralPoints?.map(\.pointValue) == points)
            precondition(loaded.underlineStyle == mark.underlineStyle)
            precondition((loaded.copy() as? PDFAnnotation)?.underlineStyle == mark.underlineStyle)
            loaded.underlineStyle = mark.underlineStyle
            let unchanged = try saved.serialized()
            precondition(unchanged == data)
            loaded.underlineStyle?.wavelength = .nan
            precondition((try? loaded.validate()) == nil && (try? saved.serialized()) == nil)
            loaded.underlineStyle = .init(amplitude: 1.5, wavelength: 8, lineWidth: 1.2)
            let revised = try saved.serialized()
            let other = PDFDocument(data: revised)!
            let updated = other.page(at: 0)!.annotations.first!
            precondition(updated.underlineStyle == loaded.underlineStyle && updated.contents == mark.contents)
            updated.underlineStyle = nil
            let reset = try other.serialized()
            let plain = PDFDocument(data: reset)!
            precondition(plain.page(at: 0)!.annotations.first!.underlineStyle == nil)
            if rotation == 90 {
                try data.write(to: directory.appendingPathComponent("waves.pdf"))
                try revised.write(to: directory.appendingPathComponent("waves-revised.pdf"))
                try reset.write(to: directory.appendingPathComponent("waves-reset.pdf"))
            }
        }
    }

    static func checkStampSelector(_ source: Data, in directory: URL) throws {
        let key = PDFAnnotationKey.appearanceState
        let inline = fixture(entries: """
            /Annots [<< /Subtype /Stamp /Rect [25 30 80 60] /AS /Review#20OK
            /AP << /N << /Review#20OK 8 0 R /Off 9 0 R >> >> >>]
            """, stamp: "0 0 40 20 re f", stampSelector: "/AS /Off")
        let direct = PDFDocument(data: inline)!
        let inlineStamp = direct.page(at: 0)!.annotations[0]
        precondition(inlineStamp.setValue("/Off", forAnnotationKey: key))
        let inlineReopen = PDFDocument(data: try direct.serialized())!
        precondition(inlineReopen.page(at: 0)!.annotations[0].value(forAnnotationKey: key) as? String == "/Off")
        let doc = PDFDocument(data: source)!
        let first = doc.page(at: 0)!
        let mark = first.annotations[0]
        let before = pixels(first)
        for invalid in ["", "/", "/Unknown", "/Off /Other", "/Review#20OK", "/Off\0"] {
            precondition(!mark.setValue(invalid, forAnnotationKey: key))
        }
        precondition(!mark.setValue(1, forAnnotationKey: key))
        precondition(mark.value(forAnnotationKey: key) as? String == "/Review OK")
        precondition(mark.setValue("Off", forAnnotationKey: key))
        precondition(mark.annotationKeyValues["/AS"] as? String == "/Off")
        let active = pixels(first)
        precondition(active != before)
        let archived = try roundTripArchive(mark)
        precondition(archived.isHandwrittenSignature && archived.value(forAnnotationKey: key) as? String == "/Off")
        precondition(archived.setValue("Review OK", forAnnotationKey: key))
        precondition(mark.value(forAnnotationKey: key) as? String == "/Off")
        let switched = try doc.serialized()
        try switched.write(to: directory.appendingPathComponent("stamp-switch.pdf"))
        let saved = PDFDocument(data: switched)!
        let marks = saved.page(at: 0)!.annotations
        precondition(marks[0].value(forAnnotationKey: key) as? String == "/Off")
        precondition(marks[1].value(forAnnotationKey: key) as? String == "/Review OK")
        precondition(pixels(saved.page(at: 0)!) == active)
        let target = PDFDocument(data: fixture())!
        for item in first.annotations { target.page(at: 0)!.addAnnotation(item.copy() as! PDFAnnotation) }
        let pasted = PDFDocument(data: try target.serialized())!
        precondition(pixels(pasted.page(at: 0)!) == active)
        precondition(mark.setValue("/Review OK", forAnnotationKey: key))
        let unchanged = try doc.serialized()
        precondition(unchanged == source && pixels(first) == before)
        precondition(mark.setValue("/Off", forAnnotationKey: key))
        mark.color = .red
        mark.rotation = 90
        let batch = try doc.serialized()
        try batch.write(to: directory.appendingPathComponent("stamp-switch-edit.pdf"))
        let combined = PDFDocument(data: batch)!
        marks[0].color = .red
        marks[0].rotation = 90
        let sequential = PDFDocument(data: try saved.serialized())!
        let edited = pixels(combined.page(at: 0)!)
        precondition(edited != active && edited == pixels(sequential.page(at: 0)!))
        let detached = PDFDocument(data: fixture())!
        for item in first.annotations { detached.page(at: 0)!.addAnnotation(item.copy() as! PDFAnnotation) }
        let transferred = PDFDocument(data: try detached.serialized())!
        precondition(pixels(transferred.page(at: 0)!) == edited)
        let restored = combined.page(at: 0)!.annotations[0]
        precondition(restored.setValue("/Review OK", forAnnotationKey: key))
        let reverted = try combined.serialized()
        try reverted.write(to: directory.appendingPathComponent("stamp-switch-back.pdf"))
        let reopened = PDFDocument(data: reverted)!
        precondition(pixels(reopened.page(at: 0)!) == before)
    }

    static func checkStampContent(in directory: URL) throws {
        let document = PDFDocument(data: fixture(rotation: 90))!
        let page = document.page(at: 0)!
        let frame = CGRect(x: 30, y: 35, width: 120, height: 50)
        let date = "2026-12-29 11:00"
        let vector = PDFAnnotation(bounds: frame, forType: .stamp)
        vector.stamp = .vector(try PDFVectorStamp(name: "Revised", label: "REVISED", detail: date,
                                                  color: .init(red: 0, green: 0, blue: 1)))
        vector.contents = "A separate comment"
        let signed = PDFAnnotation(bounds: frame, forType: .stamp)
        signed.signature = .typed("Alex", fontName: "Helvetica")
        let ink = PDFAnnotation(bounds: frame, forType: .ink)
        let strokes = [[Point2D(x: 43, y: 46), Point2D(x: 72, y: 52)], [Point2D(x: 75.125, y: 59.75), Point2D(x: 102, y: 65)]]
        ink.signature = .handwritten(strokes)
        let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 48,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(CGRect(x: 0, y: 0, width: 12, height: 8))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 1, y: 2, width: 6, height: 4))
        let image = try PDFStampImage(context.makeImage()!)
        let photo = PDFAnnotation(bounds: frame, forType: .stamp)
        photo.stamp = .image(image)
        let imageSign = PDFAnnotation(bounds: frame, forType: .stamp)
        imageSign.signature = .image(image)
        for item in [vector, signed, ink, photo, imageSign] {
            try item.validate()
            page.addAnnotation(item)
        }
        let data = try document.serialized()
        try data.write(to: directory.appendingPathComponent("stamp-content.pdf"))
        let loaded = PDFDocument(data: data)!
        let marks = loaded.page(at: 0)!.annotations
        precondition(marks.count == 5)
        precondition(marks[0].stamp == vector.stamp && marks[0].contents == vector.contents)
        precondition(marks[1].signature == signed.signature && marks[1].stamp == nil)
        precondition(marks[2].signature == .handwritten(strokes) && marks[2].paths?.count == 2)
        precondition(marks[3].stamp == .image(image) && !marks[3].isHandwrittenSignature)
        precondition(marks[4].signature == .image(image) && marks[4].isHandwrittenSignature)
        for mark in marks {
            let (stamp, sign) = (mark.stamp, mark.signature)
            let restored = try roundTripArchive(mark)
            precondition(restored.stamp == stamp && restored.signature == sign)
            mark.stamp = stamp
            mark.signature = sign
        }
        let unchanged = try loaded.serialized()
        precondition(unchanged == data)
        let copy = marks[4].copy() as! PDFAnnotation
        loaded.page(at: 1)!.addAnnotation(copy)
        marks[0].rotation = 90
        marks[1].signature = .typed("Ada", fontName: "Helvetica")
        marks[2].bounds = frame.offsetBy(dx: 3, dy: 7)
        marks[3].rotation = 180
        marks[4].stamp = .named("/Approved")
        let edited = try loaded.serialized()
        try edited.write(to: directory.appendingPathComponent("stamp-content-edited.pdf"))
        let result = PDFDocument(data: edited)!
        let saved = result.page(at: 0)!.annotations
        guard case .vector(let design) = saved[0].stamp else { preconditionFailure() }
        precondition(design.detail == date && design.rotation == 90 && saved[0].contents == vector.contents)
        precondition(saved[1].signature == .typed("Ada", fontName: "Helvetica"))
        guard case .handwritten(let moved) = saved[2].signature else { preconditionFailure() }
        precondition(moved[0][0] == Point2D(x: 46, y: 53))
        precondition(moved[1][0] == Point2D(x: 78.125, y: 66.75))
        precondition(saved[3].stamp == .image(image) && saved[3].rotation == 180)
        precondition(saved[4].stamp == .named("/Approved") && !saved[4].isHandwrittenSignature)
        precondition(result.page(at: 1)!.annotations[0].signature == .image(image))
        let shared = fixture(entries: "/Annots [9 0 R 10 0 R]", stamp: "0 0 40 20 re f", sharedStamps: true)
        let external = PDFDocument(data: shared)!
        let pair = external.page(at: 0)!.annotations
        precondition(pair.count == 2 && pair[0].isHandwrittenSignature && pair[0].signature == nil)
        pair[0].userName = "Reviewer"
        let metadata = try external.serialized()
        try metadata.write(to: directory.appendingPathComponent("stamp-shared.pdf"))
        let read = PDFDocument(data: metadata)!
        let actors = read.page(at: 0)!.annotations
        precondition(actors[1].userName == nil)
        actors[0].rotation = 90
        let rotated = try read.serialized()
        try rotated.write(to: directory.appendingPathComponent("stamp-turned.pdf"))
        let turned = PDFDocument(data: rotated)!
        let after = turned.page(at: 0)!.annotations
        precondition(after[0].rotation == 90 && after[1].rotation == 0)
        after[0].color = .red
        let tinted = try turned.serialized()
        try tinted.write(to: directory.appendingPathComponent("stamp-tinted.pdf"))
        let tintedFile = PDFDocument(data: tinted)!
        let final = tintedFile.page(at: 0)!.annotations
        precondition(final[0].isHandwrittenSignature && final[0].color != final[1].color)
        // The same signature can be edited in one transaction. Keep its
        // original mask and the sibling sharing the source Form unchanged.
        let batch = PDFDocument(data: shared)!
        let signature = batch.page(at: 0)!.annotations[0]
        signature.rotation = 90
        signature.color = .red
        signature.userName = "Reviewer"
        signature.contents = "Signed 中文"
        let combined = try batch.serialized()
        try combined.write(to: directory.appendingPathComponent("stamp-combined.pdf"))
        let reopened = PDFDocument(data: combined)!
        let combinedPage = reopened.page(at: 0)!
        let marked = combinedPage.annotations[0]
        precondition(marked.isHandwrittenSignature && marked.rotation == 90)
        precondition(marked.userName == "Reviewer" && marked.contents == "Signed 中文")
        precondition(pixels(combinedPage) == pixels(tintedFile.page(at: 0)!))
        let uncolored = PDFDocument(data: rotated)!
        let redPixels = pixels(combinedPage)
        precondition(redPixels != pixels(uncolored.page(at: 0)!))
        marked.color = .blue
        marked.contents = nil
        marked.userName = nil
        let retinted = try reopened.serialized()
        try retinted.write(to: directory.appendingPathComponent("stamp-retinted.pdf"))
        let blue = PDFDocument(data: retinted)!
        let blueMark = blue.page(at: 0)!.annotations[0]
        precondition(blueMark.contents == nil && blueMark.userName == nil && blueMark.rotation == 90)
        let bluePixels = pixels(blue.page(at: 0)!)
        precondition(bluePixels != redPixels)
        blueMark.rotation = 270
        blueMark.contents = "Half turn"
        let half = try blue.serialized()
        try half.write(to: directory.appendingPathComponent("stamp-half.pdf"))
        let halfFile = PDFDocument(data: half)!
        let halfMark = halfFile.page(at: 0)!.annotations[0]
        precondition(halfMark.rotation == 270 && halfMark.contents == "Half turn")
        precondition(pixels(halfFile.page(at: 0)!) != bluePixels)
        halfMark.rotation = 0
        halfMark.rotation = 270
        let restoredAngle = try halfFile.serialized()
        precondition(restoredAngle == half)
        let resized = PDFDocument(data: shared)!
        let resizeMark = resized.page(at: 0)!.annotations[0]
        resizeMark.bounds = CGRect(x: 30, y: 40, width: 45, height: 50)
        let resizedData = try resized.serialized()
        try resizedData.write(to: directory.appendingPathComponent("stamp-resized.pdf"))
        let resizeFile = PDFDocument(data: resizedData)!
        let shifted = resizeFile.page(at: 0)!.annotations[0]
        precondition(shifted.bounds == resizeMark.bounds && shifted.rotation == 0)
        shifted.bounds = shifted.bounds.offsetBy(dx: 2, dy: 5)
        shifted.color = .blue
        let shiftedFile = PDFDocument(data: try resizeFile.serialized())!
        precondition(shiftedFile.page(at: 0)!.annotations[0].bounds == shifted.bounds)
        shifted.bounds = CGRect(x: 190, y: 40, width: 10, height: 10)
        do { _ = try resizeFile.serialized(); preconditionFailure() } catch is PDFUnsupported {}
        // The two original stamps share a Form. Transfer them after the
        // document goes away, including unsaved changes to only one of them.
        weak var released: PDFDocument?
        func detachedPair(_ data: Data, edit: Bool) -> [PDFAnnotation] {
            let source = PDFDocument(data: data)!
            released = source
            let items = source.page(at: 0)!.annotations
            if edit {
                items[0].rotation = 90
                items[0].color = .red
                items[0].contents = "Detached"
                items[0].userName = "Reviewer"
            }
            return items.map { $0.copy() as! PDFAnnotation }
        }
        for (input, edit) in [(shared, true), (combined, false)] {
            let copies = detachedPair(input, edit: edit)
            precondition(released == nil && copies.allSatisfy { $0.page == nil })
            let target = PDFDocument(data: fixture())!
            let destination = target.page(at: 0)!
            for copy in copies {
                try copy.validate()
                destination.addAnnotation(copy)
            }
            let bytes = try target.serialized()
            let path = edit ? "stamp-detached.pdf" : "stamp-detached-mask.pdf"
            try bytes.write(to: directory.appendingPathComponent(path))
            let saved = PDFDocument(data: bytes)!
            let restored = saved.page(at: 0)!.annotations
            precondition(restored.count == 2 && restored.allSatisfy { $0.isHandwrittenSignature && $0.signature == nil })
            precondition(restored[0].userName == "Reviewer" && restored[0].contents == copies[0].contents)
            precondition(restored[0].rotation == 90 && restored[1].rotation == 0)
            precondition(pixels(saved.page(at: 0)!) == redPixels)
            restored[0].color = .blue
            let changed = PDFDocument(data: try saved.serialized())!
            precondition(pixels(changed.page(at: 0)!) == bluePixels)
        }
        func states(_ selector: String) -> Data {
            fixture(entries: "/Annots [11 0 R 12 0 R]", stamp: "0 0 40 20 re f", stampSelector: selector)
        }
        let stateData = states("/AS /Review#20OK")
        try checkStampSelector(stateData, in: directory)
        let statesFile = PDFDocument(data: stateData)!
        let selected = statesFile.page(at: 0)!.annotations[0]
        precondition(selected.value(forAnnotationKey: .appearanceState) as? String == "/Review OK")
        precondition(selected.hasAppearanceStream && selected.importedAppearance != nil)
        selected.rotation = 90
        selected.color = .red
        let stateEdits = try statesFile.serialized()
        try stateEdits.write(to: directory.appendingPathComponent("stamp-states.pdf"))
        let stateSaved = PDFDocument(data: stateEdits)!
        precondition(pixels(stateSaved.page(at: 0)!) == redPixels)
        let stateTarget = PDFDocument(data: fixture())!
        for copy in detachedPair(stateData, edit: true) { stateTarget.page(at: 0)!.addAnnotation(copy) }
        let stateCopy = try stateTarget.serialized()
        try stateCopy.write(to: directory.appendingPathComponent("stamp-states-copy.pdf"))
        let stateReopen = PDFDocument(data: stateCopy)!
        precondition(pixels(stateReopen.page(at: 0)!) == redPixels)
        let copiedMark = stateReopen.page(at: 0)!.annotations[0]
        precondition(copiedMark.value(forAnnotationKey: .appearanceState) as? String == "/Review OK")
        copiedMark.color = .blue
        let recolored = PDFDocument(data: try stateReopen.serialized())!
        precondition(pixels(recolored.page(at: 0)!) == bluePixels)
        copiedMark.rotation = 270
        let rotatedStates = try stateReopen.serialized()
        let rotatedFile = PDFDocument(data: rotatedStates)!
        precondition(pixels(rotatedFile.page(at: 0)!) == pixels(halfFile.page(at: 0)!))
        let halfTurn = rotatedFile.page(at: 0)!.annotations[0]
        halfTurn.rotation = 90
        let turnedBack = PDFDocument(data: try rotatedFile.serialized())!
        precondition(pixels(turnedBack.page(at: 0)!) == bluePixels)
        for selector in ["", "/AS /Missing"] {
            let invalid = PDFDocument(data: states(selector))!
            let mark = invalid.page(at: 0)!.annotations[0]
            precondition(!mark.hasAppearanceStream && mark.importedAppearance == nil)
            let clone = mark.copy() as! PDFAnnotation
            do { try clone.validate(); preconditionFailure() } catch is PDFUnsupported {}
        }
        let seal = fixture(rotation: 0, entries: """
            /Annots [<< /Subtype /Stamp /Name /Office#20Seal /NM (old-seal) /P 3 0 R
            /Rect [25 30 80 60] /AP << /N 8 0 R >> /Contents (Approved)
            /A << /S /URI /URI (https://example.org/original-only) >> >>]
            """, stamp: "0 0 1 rg 0 0 16 36 re f")
        let sealCopy = detachedPair(seal, edit: false)[0]
        precondition(released == nil && !sealCopy.isHandwrittenSignature)
        sealCopy.bounds = CGRect(x: 75, y: 40, width: 70, height: 45)
        let archive = PDFDocument(data: fixture())!
        archive.page(at: 1)!.addAnnotation(sealCopy)
        let sealBytes = try archive.serialized()
        try sealBytes.write(to: directory.appendingPathComponent("stamp-seal.pdf"))
        let sealDoc = PDFDocument(data: sealBytes)!
        let restoredSeal = sealDoc.page(at: 1)!.annotations[0]
        precondition(restoredSeal.stampName == "/Office Seal" && restoredSeal.contents == "Approved")
        precondition(restoredSeal.bounds == sealCopy.bounds && !restoredSeal.isHandwrittenSignature)
        precondition(restoredSeal.importedAppearance != nil && restoredSeal.stamp == nil)
        let missing = PDFDocument(data: fixture(entries: "/Annots [<< /Subtype /Stamp /Rect [25 30 80 60] >>]"))!
        let unavailable = missing.page(at: 0)!.annotations[0].copy() as! PDFAnnotation
        do { try unavailable.validate(); preconditionFailure() } catch is PDFUnsupported {}
        final[0].rotation = 13
        do { _ = try tintedFile.serialized(); preconditionFailure() } catch is PDFUnsupported {}
    }

    static func checkShapeProperties(in directory: URL) throws {
        let doc = PDFDocument(data: fixture(rotation: 90))!
        let page = doc.page(at: 0)!
        let frame = CGRect(x: 30, y: 28, width: 125, height: 85)
        let points = [Point2D(x: 42, y: 40), Point2D(x: 110, y: 70), Point2D(x: 53, y: 99)]
        let polygon = PDFAnnotation(bounds: frame, forType: .polygon)
        polygon.vertices = points
        polygon.interiorColor = .green
        polygon.border?.lineWidth = 3
        polygon.shapeStyle = .init(fillOpacity: 0.4, hatch: .init(.crosshatch, angle: 45), strokeHidden: true)
        let polyline = PDFAnnotation(bounds: frame, forType: .polyLine)
        polyline.vertices = points
        polyline.startLineStyle = .openArrow
        polyline.endLineStyle = .closedArrow
        let rounded = PDFAnnotation(bounds: frame, forType: .square)
        rounded.shapeStyle = .init(cornerRadius: 8)
        for mark in [polygon, polyline, rounded] {
            try mark.validate()
            page.addAnnotation(mark)
        }
        let raw = try doc.serialized()
        try raw.write(to: directory.appendingPathComponent("public-shapes.pdf"))
        let loaded = PDFDocument(data: raw)!
        let annotations = loaded.page(at: 0)!.annotations
        precondition(annotations.count == 3)
        precondition(annotations[0].vertices == points && annotations[0].shapeStyle?.hatch == polygon.shapeStyle?.hatch)
        precondition(annotations[0].shapeStyle?.strokeHidden == true)
        precondition(abs(annotations[0].shapeStyle!.fillOpacity - 0.4) < 1e-12)
        precondition(annotations[0].border?.lineWidth == 3 && annotations[1].vertices == points)
        precondition(annotations[1].startLineStyle == .openArrow && annotations[1].endLineStyle == .closedArrow)
        precondition(annotations[2].shapeStyle?.cornerRadius == 8)
        let unchanged = try loaded.serialized()
        precondition(raw == unchanged)
        annotations[0].shapeStyle?.strokeHidden = false
        annotations[0].shapeStyle?.hatch.rotate()
        annotations[1].bounds = frame.offsetBy(dx: 5, dy: 3)
        annotations[1].endLineStyle = .diamond
        annotations[2].shapeStyle = .init(borderEffect: .cloudy(intensity: 1))
        let revised = try loaded.serialized()
        try revised.write(to: directory.appendingPathComponent("public-shapes-updated.pdf"))
        let result = PDFDocument(data: revised)!
        let edited = result.page(at: 0)!.annotations
        precondition(edited[0].shapeStyle == annotations[0].shapeStyle && edited[0].border?.lineWidth == 3)
        precondition(edited[1].endLineStyle == .diamond && edited[1].vertices?.first == Point2D(x: 47, y: 43))
        precondition(edited[2].shapeStyle?.borderEffect == .cloudy(intensity: 1))
        edited[0].vertices = [.init(x: 0, y: 0)]
        do { _ = try result.serialized(); preconditionFailure() } catch is PDFUnsupported {}
    }

    static func checkCallout(in directory: URL) throws {
        for (kind, marker, expected) in [
            ("Stamp", "/ReaddleSignType 1", true), ("Stamp", "/Name /Signature", true),
            ("Stamp", "/SignType 1", true), ("Ink", "/SynomancerSignature 1", true),
            ("Ink", "/SignType 1", true), ("Ink", "/ReaddleSignType 1", false),
            ("Stamp", "/Name /Custom", false), ("Text", "/SynoSignType 1", false)
        ] {
            let entries = "/Annots [<< /Subtype /\(kind) /Rect [20 20 45 45] \(marker) /AP << /N 8 0 R >> >>]"
            let input = fixture(entries: entries, stamp: "0 0 4 4 re f")
            let file = PDFDocument(data: input)!
            let mark = file.page(at: 0)!.annotations[0]
            precondition(mark.isHandwrittenSignature == expected)
            let untouched = try file.serialized()
            precondition(input == untouched)
        }
        let doc = PDFDocument(data: fixture(rotation: 90))!
        let box = CGRect(x: 90, y: 56, width: 75, height: 38)
        let note = PDFAnnotation(bounds: box, forType: .freeText)
        note.contents = "Review"
        note.color = .yellow
        note.fontColor = .red
        note.font = NSFont(name: "Helvetica", size: 11)
        note.alignment = .center
        note.opacity = 0.75
        note.callout = .init(textBounds: try GraphicsCG.rect(box), tip: Point2D(x: 36, y: 42), knee: Point2D(x: 70, y: 75),
                             anchor: Point2D(x: 90, y: 75), ending: .closedArrow)
        let style = note.textBoxStyle!
        note.textBoxStyle = try PDFTextBoxStyle(font: "MissingFont-Preserve", size: style.size, ink: style.ink,
            paper: style.paper, points: style.points, ending: style.ending, border: .init(.init(red: 0, green: 0.5, blue: 0)),
            width: 2, dash: [4, 3], alignment: style.alignment)
        try note.regenerateAppearance()
        precondition((note.copy() as? PDFAnnotation)?.textBoxStyle?.font == "MissingFont-Preserve")
        let archivedCallout = try roundTripArchive(note)
        precondition(archivedCallout.callout == note.callout && archivedCallout.textBoxStyle == note.textBoxStyle)
        precondition(note.bounds.contains(box) && note.bounds.contains(try! GraphicsCG.point(note.callout!.tip)))
        doc.page(at: 0)!.addAnnotation(note)
        let sticky = PDFAnnotation(bounds: CGRect(x: 30, y: 55, width: 15, height: 16), forType: .text)
        sticky.noteStyle = .init(size: 17, weight: .italic)
        sticky.contents = "Comment"
        doc.page(at: 0)!.addAnnotation(sticky)
        let bytes = try doc.serialized()
        try bytes.write(to: directory.appendingPathComponent("callout.pdf"))
        let reopened = PDFDocument(data: bytes)!
        let annotation = reopened.page(at: 0)!.annotations[1]
        precondition(annotation.noteStyle == sticky.noteStyle)
        let loaded = reopened.page(at: 0)!.annotations[0]
        let original = loaded.textBoxStyle!
        precondition(original.font == "MissingFont-Preserve" && original.dash == [4, 3])
        let old = (loaded.callout, loaded.font, loaded.fontColor, loaded.alignment, loaded.opacity, loaded.rotation)
        loaded.callout = old.0
        loaded.font = old.1
        loaded.fontColor = old.2
        loaded.alignment = old.3
        loaded.opacity = old.4
        loaded.rotation = old.5
        loaded.textBoxStyle = original
        let unmodified = try reopened.serialized()
        precondition(bytes == unmodified)
        loaded.userName = "Review only"
        try reopened.serialized().write(to: directory.appendingPathComponent("callout-author.pdf"))
        loaded.fontColor = .blue
        annotation.noteStyle = .init(size: 19, weight: .bold)
        let changed = try reopened.serialized()
        try changed.write(to: directory.appendingPathComponent("callout-color.pdf"))
        let changedDoc = PDFDocument(data: changed)!
        let colorStyle = changedDoc.page(at: 0)!.annotations[0].textBoxStyle!
        precondition(colorStyle.ink != original.ink && colorStyle.border == original.border)
        precondition(colorStyle.points == original.points && colorStyle.size == original.size && colorStyle.font == original.font)
        precondition(changedDoc.page(at: 0)!.annotations[1].noteStyle == annotation.noteStyle)
        precondition(loaded.callout == note.callout && loaded.textBoxStyle?.size == 11)
        precondition(loaded.opacity == 0.75 && loaded.alignment == .center)
        let copy = loaded.copy() as! PDFAnnotation
        copy.bounds = copy.bounds.offsetBy(dx: 2, dy: 4)
        precondition(copy.callout!.tip.x == 38 && loaded.callout!.tip.x == 36)
        loaded.callout?.tip = Point2D(x: 25, y: 99)
        loaded.contents = "Updated"
        loaded.userName = "Reviewer"
        loaded.rotation = 90
        let edited = PDFDocument(data: try reopened.serialized())!
        let updated = edited.page(at: 0)!.annotations[0]
        precondition(updated.contents == "Updated" && updated.userName == "Reviewer")
        precondition(updated.rotation == 90 && updated.callout == loaded.callout)
        updated.callout = nil
        let plain = PDFDocument(data: try edited.serialized())!
        let text = plain.page(at: 0)!.annotations[0]
        precondition(text.bounds == box && text.callout == nil && text.rotation == 90)
        text.opacity = 2
        do { _ = try plain.serialized(); preconditionFailure() } catch is PDFUnsupported {}
    }

    static func checkTaggedSelection() {
        let doc = PDFDocument(data: fixture(rotation: 0, tagged: true))!
        let page = doc.page(at: 0)!, next = doc.page(at: 1)!
        let full = doc.selectionForEntireDocument!
        let beta = (page.string! as NSString).range(of: "beta")
        func join(_ text: String, _ result: inout String) { result += " " + text }
        let paragraph = PDFTaggedSelection.paragraph(for: full, page: 0, offset: beta.location)
        precondition(paragraph?.map { $0.page } == [0, 1])
        let content = PDFTaggedSelection.content(for: full, startingAt: (0, beta.location), joining: join)
        precondition(content?.text == "beta Delta\nCaption")
        precondition(PDFTaggedSelection.content(for: full, joining: join)?.text == "Alpha beta Delta\nCaption")
        let partial = next.selection(for: NSRange(location: 0, length: 3))!
        partial.add(page.selection(for: beta)!)
        precondition(PDFTaggedSelection.content(for: partial, joining: join)?.text == "beta Del")
        precondition(PDFTaggedSelection.content(for: partial, startingAt: (0, beta.location - 1), joining: join) == nil)
        let visible = PDFTaggedSelection.visiblePassages(for: full, firstOffset: {
            $0.contains(beta.location) ? beta.location : nil
        }, joining: join)
        precondition(visible?.first?.text == "beta Delta" && visible?.last?.text == "Caption")
        precondition(PDFTaggedSelection.visiblePassages(for: full, firstOffset: { _ in nil }, joining: join)?.isEmpty == true)
        let plain = PDFDocument(data: fixture())!
        precondition(PDFTaggedSelection.content(for: plain.selectionForEntireDocument!, joining: join) == nil)
    }
    #endif

    static func checkPageInsertion(_ url: URL, verify: Bool) {
        let doc = verify ? PDFDocument(url: url)! : PDFDocument(data: fixture(rotation: 0))!
        if !verify {
            let source = PDFDocument(data: fixture(rotation: 0))!
            let original = source.page(at: 1)!
            let copy = original.copy() as! PDFPage
            let first = doc.page(at: 0)!
            let note = PDFAnnotation(bounds: CGRect(x: 25, y: 38, width: 25, height: 20),
                                     forType: .square, withProperties: nil)
            note.contents = "Pending"
            copy.addAnnotation(note)
            doc.insert(copy, at: 0)
            precondition(doc.page(at: 0) === copy && copy.document === doc)
            precondition(doc.page(at: 1) === first)
            #if !REFERENCE_PDFKIT
            precondition(original.annotations.isEmpty)
            #endif
            note.contents = "Inserted"
            doc.insert(first.copy() as! PDFPage, at: 2)
            doc.insert(original.copy() as! PDFPage, at: doc.pageCount)
            precondition(doc.write(to: url))
        }
        precondition(doc.pageCount == 5 && doc.page(at: 0)?.annotations.first?.contents == "Inserted")
        for (index, text) in ["Delta", "Alpha", "Alpha", "Delta", "Delta"].enumerated() {
            precondition(doc.page(at: index)?.string?.contains(text) == true)
        }
        #if !REFERENCE_PDFKIT
        let links = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Link /Rect [30 30 60 50] /Dest [4 0 R /Fit] >>]
            """))!
        let page = links.page(at: 0)!, target = links.page(at: 1)!
        let link = page.annotations[0]
        let host = PDFDocument(data: fixture(rotation: 0))!
        let resident = host.page(at: 1)!
        let pending = PDFAnnotation(bounds: CGRect(x: 30, y: 30, width: 20, height: 20),
                                    forType: .text, withProperties: nil)
        pending.contents = "Resident"
        resident.addAnnotation(pending)
        let incoming = pending.copy() as! PDFAnnotation
        incoming.contents = "Imported"
        target.addAnnotation(incoming)
        try! host.insertPages(from: links, at: 1)
        precondition(host.pageCount == 4 && host.page(at: 3) === resident && resident.annotations[0] === pending)
        let imported = host.page(at: 1)!, destination = host.page(at: 2)!
        precondition(imported.annotations[0].destination?.page === destination)
        incoming.contents = "Original only"
        precondition(destination.annotations[0].contents == "Imported")
        precondition(link.destination?.page === target && target.document === links)
        for order in [[0, 0], [1, 0], [], [-1, 0], [0, 4]] {
            do { try host.applyPageOrder(order); preconditionFailure() } catch {}
            precondition(host.pageCount == 4 && host.page(at: 1) === imported)
        }
        try! host.applyPageOrder([2, 1, 0, 3])
        let joined = PDFDocument(data: try! host.serialized())!
        precondition(joined.page(at: 1)?.annotations[0].destination?.page === joined.page(at: 0))
        precondition(joined.page(at: 3)?.annotations[0].contents == "Resident")
        try! host.applyPageOrder([1, 3])
        let retained = PDFDocument(data: try! host.serialized())!
        precondition(retained.pageCount == 2 && retained.page(at: 0)!.annotations.isEmpty)
        precondition(retained.page(at: 1)?.annotations.first?.contents == "Resident")
        target.removeAnnotation(incoming)
        let draft = doc.page(at: 0)!
        draft.annotations.first?.contents = "Before copy"
        let cloned = draft.copy() as! PDFPage
        cloned.rotation = 90
        precondition(draft.rotation == 0 && cloned.rotation == 90)
        let clonedNote = cloned.annotations.first!
        links.insert(cloned, at: 1)
        precondition(links.page(at: 1) === cloned && link.destination?.page === target)
        precondition(clonedNote.contents == "Before copy" && clonedNote.page === cloned)
        clonedNote.contents = "After copy"
        links.insert(cloned, at: 0)
        precondition(links.pageCount == 4 && links.page(at: 2) === cloned)
        clonedNote.contents = "Independent"
        let saved = PDFDocument(data: links.dataRepresentation()!)!
        precondition(saved.page(at: 0)?.annotations.first?.contents == "After copy")
        precondition(saved.page(at: 2)?.annotations.first?.contents == "Independent")
        precondition(saved.page(at: 1)?.annotations.first?.destination?.page === saved.page(at: 3))
        links.removePage(at: 2)
        doc.insert(cloned, at: 1)
        precondition(doc.page(at: 1) === cloned && cloned.annotations.first?.contents == "Independent")
        let bytes = doc.dataRepresentation()!
        doc.insert(cloned, at: -1)
        doc.insert(cloned, at: doc.pageCount + 1)
        precondition(doc.dataRepresentation() == bytes)
        #endif
    }

    static func checkPageOrder(_ url: URL, verify: Bool) {
        let doc = verify ? PDFDocument(url: url)! : PDFDocument(data: fixture(rotation: 0))!
        if !verify {
            let first = doc.page(at: 0)!, second = doc.page(at: 1)!
            let mark = PDFAnnotation(bounds: CGRect(x: 25, y: 38, width: 25, height: 20),
                                     forType: .square, withProperties: nil)
            mark.contents = "Draft"
            first.addAnnotation(mark)
            first.rotation = 90
            doc.exchangePage(at: 0, withPageAt: 1)
            precondition(doc.page(at: 1) === first && doc.page(at: 0) === second)
            precondition(doc.index(for: first) == 1 && first.annotations.first === mark)
            let standalone = first.dataRepresentation!
            let single = PDFDocument(data: standalone)!
            #if !REFERENCE_PDFKIT
            precondition(single.page(at: 0)?.annotations.first?.contents == "Draft")
            precondition(standalone.range(of: Data("(Delta)".utf8)) == nil)
            #endif
            precondition(single.pageCount == 1 && single.page(at: 0)?.string?.contains("Alpha") == true)
            precondition(doc.write(to: url))
        }
        let kept = doc.page(at: 1)!
        precondition(kept.rotation == 90 && kept.annotations.first?.contents == "Draft")
        precondition(doc.page(at: 0)?.string?.contains("Delta") == true)
        doc.removePage(at: 0)
        precondition(doc.pageCount == 1 && doc.page(at: 0) === kept)
        kept.annotations.first?.contents = "Survivor"
        let result = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(result.pageCount == 1 && result.page(at: 0)?.annotations.first?.contents == "Survivor")
        #if !REFERENCE_PDFKIT
        let links = PDFDocument(data: fixture(entries: """
            /Annots [<< /Subtype /Link /Rect [30 30 60 50] /Dest [4 0 R /Fit] >>
                     << /Subtype /Text /Rect [70 50 90 70] /Contents (Keep) /NM (Original) >>]
            """))!
        let page = links.page(at: 0)!, removed = links.page(at: 1)!
        let link = page.annotations[0], note = page.annotations[1]
        precondition(link.destination?.page === removed)
        let root = PDFOutline()
        for target in [removed, page] {
            let item = PDFOutline()
            item.label = target === page ? "Retain" : "Discard"
            item.destination = PDFDestination(page: target, at: CGPoint(x: 40, y: 40))
            root.insertChild(item, at: root.numberOfChildren)
        }
        links.outlineRoot = root
        let all = links.selectionForEntireDocument!
        let selection = links.findString("Alpha", withOptions: []).first!
        note.contents = "Before removal"
        links.exchangePage(at: 0, withPageAt: 1)
        precondition(link.destination?.page === removed && selection.pages.first === page)
        precondition(all.pages == [removed, page] && all.string?.hasPrefix("Delta") == true)
        links.removePage(at: 0)
        precondition(all.pages == [page] && all.string?.contains("Delta") == false)
        precondition(removed.document == nil && links.index(for: removed) == NSNotFound)
        precondition(page.annotations.count == 1 && page.annotations.first === note && link.page == nil)
        precondition(links.outlineRoot?.numberOfChildren == 1)
        precondition(links.outlineRoot?.child(at: 0)?.destination?.page === page)
        precondition(links.outlineRoot?.child(at: 0)?.label == "Retain")
        note.contents = "After removal"
        let reopened = PDFDocument(data: links.dataRepresentation()!)!
        precondition(reopened.page(at: 0)?.annotations.first?.contents == "After removal")
        let before = links.dataRepresentation()!
        links.removePage(at: 1)
        links.exchangePage(at: -1, withPageAt: 0)
        precondition(links.dataRepresentation() == before)
        links.removePage(at: 0)
        precondition(links.pageCount == 0 && links.outlineRoot == nil && all.pages.isEmpty)
        precondition(links.dataRepresentation() == nil && links.documentRef == nil)
        links.insert(PDFPage(), at: 0)
        precondition(links.pageCount == 1 && links.page(at: 0)?.annotations.isEmpty == true)
        precondition(links.dataRepresentation()!.range(of: Data("Alpha".utf8)) == nil)
        #endif
    }

    static func checkBoxes(_ url: URL, verify: Bool) {
        let doc = verify ? PDFDocument(url: url)! : PDFDocument(data: fixture())!
        let page = doc.page(at: 0)!, other = doc.page(at: 1)!
        let boxes: [(PDFDisplayBox, CGRect)] = [
            (.mediaBox, CGRect(x: -5, y: -8, width: 220, height: 170)),
            (.cropBox, CGRect(x: 12, y: 16, width: 170, height: 110)),
            (.bleedBox, CGRect(x: 14, y: 17, width: 166, height: 108)),
            (.trimBox, CGRect(x: 16, y: 18, width: 162, height: 106)),
            (.artBox, CGRect(x: 18, y: 19, width: 158, height: 104))
        ]
        let rect = CGRect(x: 32, y: 40, width: 24, height: 30)
        if !verify {
            let mark = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
            mark.contents = "Page bounds"
            page.addAnnotation(mark)
            page.rotation = 180
            for (box, frame) in boxes { page.setBounds(frame, for: box) }
            page.setBounds(.zero, for: .artBox)
            #if !REFERENCE_PDFKIT
            precondition(page.bounds(for: .artBox) == page.bounds(for: .cropBox))
            let removed = PDFDocument(data: doc.dataRepresentation()!)!.page(at: 0)!
            precondition(!CGPDFDictionaryGetArray(removed.pageRef!.dictionary!, "ArtBox", nil))
            #endif
            page.setBounds(boxes[4].1, for: .artBox)
            page.rotation = 270
            precondition(doc.page(at: 0) === page && page.annotations.first === mark)
            #if !REFERENCE_PDFKIT
            let before = doc.dataRepresentation()!
            page.setBounds(.zero, for: .mediaBox)
            page.setBounds(CGRect(x: 800, y: 800, width: 10, height: 10), for: .cropBox)
            precondition(doc.dataRepresentation() == before)
            #endif
            precondition(doc.write(to: url))
        }
        for (box, frame) in boxes { precondition(page.bounds(for: box) == frame) }
        precondition(page.rotation == 270 && page.annotations.first?.bounds == rect)
        precondition(page.annotations.first?.contents == "Page bounds")
        precondition(other.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 200, height: 150))
        precondition(doc.findString("Alpha", withOptions: []).count == 1)
    }

    static func checkRotation(_ url: URL, verify: Bool) {
        let doc = verify ? PDFDocument(url: url)! : PDFDocument(data: fixture())!
        let first = doc.page(at: 0)!, last = doc.page(at: 1)!
        if !verify {
            let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 24, width: 20, height: 18),
                                     forType: .square, withProperties: nil)
            mark.contents = "Rotation"
            first.addAnnotation(mark)
            for (degrees, normalized) in [(-90, 270), (360, 0), (450, 90), (180, 180)] {
                first.rotation = degrees
                precondition(first.rotation == normalized && first === doc.page(at: 0))
                precondition(Int(first.pageRef!.rotationAngle) == normalized && last.rotation == 0)
                let control = PDFDocument(data: fixture(rotation: normalized))!
                let reference = control.page(at: 0)!
                precondition(first.transform(for: .cropBox) == reference.transform(for: .cropBox))
                first.displaysAnnotations = false
                precondition(pixels(first) == pixels(reference))
                first.displaysAnnotations = true
                precondition(first.annotations.first === mark)
            }
            last.rotation = -90
            precondition(doc.write(to: url))
        }
        precondition(first.rotation == 180 && last.rotation == 270)
        precondition(first.annotations.first?.contents == "Rotation")
        precondition(first.annotations.first?.bounds == CGRect(x: 30, y: 24, width: 20, height: 18))
        precondition(doc.findString("Alpha", withOptions: []).count == 1)
    }

    // The former Reader subclasses used these names for their own model data.
    private final class CustomOverlay: PDFAnnotation {
        var rotation = 17
        var stamp: String?
        var appearance: String?
        var callout: String?
        var calls = 0
        var standard = false
        var suppress = false

        override func draw(with box: PDFDisplayBox, in context: CGContext) {
            calls += 1
            if suppress { return }
            if standard {
                super.draw(with: box, in: context)
                return
            }
            context.saveGState()
            defer { context.restoreGState() }
            page?.transform(context, for: box)
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(bounds)
        }
    }

    private final class CustomPage: PDFPage {
        var calls = 0
        override func draw(with box: PDFDisplayBox, to context: CGContext) {
            calls += 1
            super.draw(with: box, to: context)
        }
    }

    private final class PageDelegate: NSObject, PDFDocumentDelegate {
        var requests = 0
        var unlocks = 0
        var notices = 0
        weak var owner: PDFDocument?
        func classForPage() -> AnyClass {
            requests += 1
            return CustomPage.self
        }
        func documentDidUnlock(_ notification: Notification) {
            precondition(notification.name == .PDFDocumentDidUnlock)
            precondition(notification.object as? PDFDocument === owner && owner?.isLocked == false)
            unlocks += 1
        }
        @objc func observed(_ notification: Notification) {
            precondition(notification.object as? PDFDocument === owner && owner?.isLocked == false)
            notices += 1
        }
    }

    #if !REFERENCE_PDFKIT
    private final class InvalidFactory: NSObject, PDFDocumentDelegate {
        weak var document: PDFDocument?
        var requests = 0
        var annotationRequests = 0
        func `class`(forAnnotationType kind: String) -> AnyClass {
            annotationRequests += 1
            precondition(document?.page(at: 0)?.annotations.isEmpty == true)
            return NSObject.self
        }
        func classForPage() -> AnyClass {
            requests += 1
            precondition(document?.page(at: 0) == nil)
            return NSObject.self
        }
    }
    #endif

    private final class ImportedFactory: NSObject, PDFDocumentDelegate {
        var requested = [String]()
        func `class`(forAnnotationType kind: String) -> AnyClass {
            requested.append(kind)
            return kind == "Circle" ? CustomOverlay.self : PDFAnnotation.self
        }
    }

    @MainActor static func checkImportedDrawing(_ angle: Int) {
        let entries = """
        /Annots [
        << /Type /Annot /Subtype /Square /Rect [30 35 65 70] /AP << /N 8 0 R >> >>
        << /Type /Annot /Subtype /Circle /Rect [50 35 110 70] /AP << /N 8 0 R >> >>
        << /Type /Annot /Subtype /Square /Rect [95 35 130 70] /AP << /N 8 0 R >> >> ]
        """
        let data = fixture(rotation: angle, entries: entries, stamp: "0 1 0 rg 0 0 40 40 re f")
        let doc = PDFDocument(data: data)!
        let factory = ImportedFactory()
        doc.delegate = factory
        let page = doc.page(at: 0)!
        precondition(factory.requested.isEmpty)
        let first = pixels(page)
        let marks = page.annotations
        precondition(factory.requested == ["Square", "Circle", "Square"])
        let custom = marks[1] as! CustomOverlay
        precondition(custom.page === page && custom.hasAppearanceStream && custom.calls == 1)
        precondition(page.annotations[1] === custom && factory.requested.count == 3)
        func sample(_ x: Int, _ bytes: Data) -> [UInt8] {
            let pixel = CGPoint(x: x, y: 50).applying(page.transform(for: .cropBox))
            let i = 4 * ((219 - Int(pixel.y)) * 240 + 20 + Int(pixel.x))
            return Array(bytes[i..<i+3])
        }
        precondition(sample(40, first) == [0, 255, 0])
        precondition(sample(55, first) == [255, 0, 0])
        precondition(sample(100, first) == [0, 255, 0])
        custom.suppress = true
        let empty = pixels(page)
        precondition(sample(80, empty) == sample(145, empty))
        precondition(sample(55, empty) == [0, 255, 0])
        custom.suppress = false
        custom.standard = true
        precondition(sample(80, pixels(page)) == [0, 255, 0])
        #if METAL_PDF_CLIENT
        precondition(doc.dataRepresentation() == data)
        custom.standard = false
        page.removeAnnotation(marks[0])
        let removed = pixels(page)
        precondition(sample(40, removed) == sample(145, removed))
        precondition(sample(55, removed) == [255, 0, 0] && sample(100, removed) == [0, 255, 0])
        let saved = PDFDocument(data: doc.dataRepresentation()!)!
        let reopened = saved.page(at: 0)!
        precondition(reopened.annotations.count == 2 && reopened.annotations.allSatisfy(\.hasAppearanceStream))
        precondition(sample(80, pixels(reopened)) == [0, 255, 0])
        let fallback = PDFDocument(data: data)!
        let invalid = InvalidFactory()
        invalid.document = fallback
        fallback.delegate = invalid
        let defaultPage = fallback.page(at: 0)!
        defaultPage.displaysAnnotations = false
        _ = pixels(defaultPage)
        precondition(invalid.annotationRequests == 0)
        defaultPage.displaysAnnotations = true
        precondition(sample(80, pixels(defaultPage)) == [0, 255, 0])
        precondition(invalid.annotationRequests == 3)
        precondition(defaultPage.annotations.allSatisfy { type(of: $0) == PDFAnnotation.self })
        #endif
    }

    @MainActor static func checkSubclassDrawing() {
        #if !REFERENCE_PDFKIT
        let test = PDFDocument(data: fixture())!
        let invalid = InvalidFactory()
        invalid.document = test
        test.delegate = invalid
        let fallback = test.page(at: 0)!
        precondition(type(of: fallback) == PDFPage.self && invalid.requests == 1)
        let replacement = PageDelegate()
        test.delegate = replacement
        precondition(test.page(at: 0) === fallback && replacement.requests == 0)
        #endif
        for angle in [0, 90, 180, 270] {
            let document = PDFDocument(data: fixture(rotation: angle))!
            checkImportedDrawing(angle)
            let factory = PageDelegate()
            document.delegate = factory
            precondition(document.pageClass == PDFPage.self)
            let page = document.page(at: 0) as! CustomPage
            precondition(document.page(at: 0) === page && factory.requests == 1)
            precondition(page.document === document && page.rotation == angle)
            let frame = CGRect(x: 52, y: 42, width: 64, height: 42)
            let custom = CustomOverlay(bounds: frame, forType: .square, withProperties: nil)
            custom.appearance = "reader"
            custom.callout = "legacy"
            custom.stamp = "seal"
            custom.color = .green
            custom.interiorColor = .green
            #if !REFERENCE_PDFKIT
            let native: PDFAnnotation = custom
            native.rotation = 90
            precondition(native.rotation == 90 && custom.rotation == 17)
            precondition((try? native.validate()) == nil)
            native.rotation = 0
            try! native.validate()
            precondition(native.stamp == nil && native.appearance == nil && native.callout == nil)
            #endif
            let under = PDFAnnotation(bounds: frame.insetBy(dx: -8, dy: -8), forType: .square, withProperties: nil)
            under.color = .blue
            under.interiorColor = .blue
            let above = PDFAnnotation(bounds: frame.insetBy(dx: 18, dy: 12), forType: .square, withProperties: nil)
            above.color = .blue
            above.interiorColor = .blue
            page.addAnnotation(under)
            page.addAnnotation(custom)
            page.addAnnotation(above)
            precondition(custom.page === page)
            for box in [PDFDisplayBox.cropBox, .mediaBox] {
                let result = pixels(page, box: box)
                func sample(_ point: CGPoint, in bytes: Data) -> [UInt8] {
                    let pixel = point.applying(page.transform(for: box))
                    let i = 4 * ((219 - Int(pixel.y)) * 240 + 20 + Int(pixel.x))
                    return Array(bytes[i..<i+3])
                }
                let overlap = CGPoint(x: frame.midX, y: frame.midY)
                let outer = CGPoint(x: frame.minX + 6, y: frame.midY)
                precondition(page.calls > 0 && custom.calls > 0)
                precondition(sample(outer, in: result) == [255, 0, 0])
                precondition(sample(overlap, in: result) == [0, 0, 255])
                precondition(sample(CGPoint(x: frame.minX - 4, y: frame.midY), in: result) == [0, 0, 255])
                #if METAL_PDF_CLIENT
                let calls = custom.calls
                custom.shouldDisplay = false
                precondition(sample(outer, in: pixels(page, box: box)) == [0, 0, 255])
                page.displaysAnnotations = false
                custom.shouldDisplay = true
                _ = pixels(page, box: box)
                precondition(custom.calls == calls)
                page.displaysAnnotations = true
                custom.standard = true
                precondition(sample(outer, in: pixels(page, box: box)) == [0, 255, 0])
                custom.standard = false
                #endif
            }
            #if METAL_PDF_CLIENT
            let saved = PDFDocument(data: document.dataRepresentation()!)!
            let reopened = saved.page(at: 0)!
            precondition(reopened.annotations.count == 3)
            let match = reopened.annotations.first { $0.bounds == frame }!
            precondition(type(of: match) == PDFAnnotation.self && match.hasAppearanceStream)
            precondition(custom.appearance == "reader" && custom.callout == "legacy" && custom.stamp == "seal")
            #endif
        }
    }

    static func checkAnnotationDrawing() {
        func check(_ mark: PDFAnnotation, box: PDFDisplayBox, expected: CGRect) {
            let context = CGContext(data: nil, width: 480, height: 480, bitsPerComponent: 8, bytesPerRow: 1920,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.translateBy(x: 10, y: 12)
            context.scaleBy(x: 2, y: 2)
            let initial = context.ctm
            let clip = context.boundingBoxOfClipPath
            mark.draw(with: box, in: context)
            precondition(context.ctm == initial && context.boundingBoxOfClipPath == clip)
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            let area = expected.applying(initial)
            var count = 0
            for i in 0..<(480 * 480) where bytes[4 * i + 3] > 32 {
                let point = CGPoint(x: Double(i % 480) + 0.5, y: 479.5 - Double(i / 480))
                precondition(area.insetBy(dx: -2, dy: -2).contains(point))
                precondition(bytes[4 * i] > bytes[4 * i + 2])
                count += 1
            }
            precondition(Double(count) >= area.width * area.height * 0.9, "missing annotation at \(area), pixels \(count)")
        }
        for rotation in [0, 90, 180, 270] {
            let doc = PDFDocument(data: fixture(rotation: rotation))!
            let page = doc.page(at: 0)!
            let frame = CGRect(x: 30, y: 40, width: 70, height: 20)
            let red = PDFAnnotation(bounds: frame, forType: .square, withProperties: nil)
            red.color = .red
            red.interiorColor = .red
            precondition(!red.hasAppearanceStream)
            check(red, box: .cropBox, expected: frame)
            precondition(red.page == nil)
            let blue = PDFAnnotation(bounds: CGRect(x: 120, y: 65, width: 45, height: 30),
                                     forType: .square, withProperties: nil)
            blue.color = .blue
            blue.interiorColor = .blue
            page.addAnnotation(blue)
            page.addAnnotation(red)
            for box in [PDFDisplayBox.cropBox, .mediaBox] {
                check(red, box: box, expected: frame.applying(page.transform(for: box)))
            }
            let data = doc.dataRepresentation()!
            let saved = PDFDocument(data: data)!
            let reopened = saved.page(at: 0)!
            let mark = reopened.annotations.first { $0.bounds.midX < 110 }!
            precondition(mark.hasAppearanceStream)
            check(mark, box: .cropBox, expected: frame.applying(reopened.transform(for: .cropBox)))
            #if !REFERENCE_PDFKIT
            // Keep original slots stable even after removing a preceding mark.
            reopened.removeAnnotation(reopened.annotations.first!)
            let invalid = PDFAnnotation(bounds: .zero, forType: .ink)
            reopened.addAnnotation(invalid)
            mark.bounds.origin.y += 10
            let moved = mark.bounds
            check(mark, box: .cropBox, expected: moved.applying(reopened.transform(for: .cropBox)))
            precondition(mark.page === reopened && mark.bounds == moved && invalid.page === reopened)
            #endif
        }
        #if METAL_PDF_CLIENT
        // Only the selected state should count as the normal appearance.
        let stateful = PDFDocument(data: fixture(entries: """
            /Annots [
                << /Subtype /Stamp /Rect [30 40 100 60] /AS /On /AP << /N << /On 8 0 R >> >> >>
                << /Subtype /Stamp /Rect [30 80 100 100] /AS /Off /AP << /N << /On 8 0 R >> >> >>
            ]
            """, stamp: "1 0 0 rg 0 0 40 40 re f"))!
        let page = stateful.page(at: 0)!
        let pair = page.annotations
        precondition(pair[0].hasAppearanceStream && !pair[1].hasAppearanceStream)
        check(pair[0], box: .cropBox, expected: pair[0].bounds.applying(page.transform(for: .cropBox)))
        #endif
    }

    static func checkDrawing() {
        for angle in [0, 90, 180, 270] {
            let doc = PDFDocument(data: fixture(rotation: angle))!
            let page = doc.page(at: 0)!
            precondition(page.displaysAnnotations)
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.scaleBy(x: 2, y: 3)
            let matrix = page.transform(for: .cropBox)
            let expected = matrix.concatenating(context.ctm)
            page.transform(context, for: .cropBox)
            precondition(context.ctm == expected)
            let frame = page.bounds(for: .cropBox).applying(matrix)
            precondition(frame.origin == .zero)
            let image = page.thumbnail(of: CGSize(width: 107, height: 90), for: .cropBox)
            precondition(image.size == (angle % 180 == 0 ? CGSize(width: 107, height: 68)
                                                         : CGSize(width: 57, height: 90)))
            for box in [PDFDisplayBox.cropBox, .mediaBox] {
                let data = pixels(page, box: box)
                func alpha(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
                    let point = CGPoint(x: x, y: y).applying(page.transform(for: box))
                    return data[(239 - (Int(point.y) + 20)) * 960 + (Int(point.x) + 20) * 4 + 3]
                }
                precondition(alpha(34, 31) == 255 && alpha(80, 31) == 0)
                if angle == 0 { precondition(alpha(2, 2) == (box == .cropBox ? 0 : 255)) }
            }
            print(angle, matrix, image.size)
        }
    }

    static func verify(_ file: URL, navigation: Bool) {
        let doc = PDFDocument(url: file)!
        let first = doc.page(at: 0)!
        let annotation = first.annotations.first { $0.contents == "Review 复核" }!
        precondition(annotation.page === first && annotation.type == "Highlight")
        precondition(annotation.bounds.contains(CGPoint(x: 44, y: 93)))
        precondition(first.annotation(at: CGPoint(x: 44, y: 93)) != nil)
        if navigation {
            let chapter = doc.outlineRoot!.child(at: 0)!
            let child = chapter.child(at: 0)!
            precondition(chapter.label == "Chapter" && child.label == "Section")
            precondition(child.parent === chapter && child.index == 0)
            let dest = child.destination ?? (child.action as? PDFActionGoTo)?.destination
            precondition(dest?.page === doc.page(at: 1) && dest?.point == CGPoint(x: 36, y: 80))
            let shape = doc.page(at: 1)!.annotations.first { $0.type == "Square" }!
            let fill = shape.interiorColor!.usingColorSpace(.sRGB)!
            precondition(fill.greenComponent > 0.95 && fill.redComponent < 0.1 && fill.blueComponent < 0.1)
            let drawing = doc.page(at: 1)!.annotations.first { $0.type == "Ink" }!
            precondition(drawing.contents == "手写笔迹")
            precondition(drawing.paths?.count == 2)
            let border = drawing.border!
            precondition(border.lineWidth == 2.5 && border.style == .dashed)
            precondition((border.dashPattern as? [NSNumber]) == [5, 3])
            precondition(drawing.paths?.first?.bounds == CGRect(x: 3, y: 4, width: 20, height: 8))
            let links = doc.page(at: 1)!.annotations.filter { $0.type == "Link" }
            let web = links.first { $0.url?.absoluteString == "https://example.org/" }!
            precondition(web.contents == "外部资料")
            let tint = web.color.usingColorSpace(.sRGB)!
            precondition(tint.redComponent > 0.95 && tint.greenComponent < 0.1 && tint.blueComponent < 0.1)
            precondition(links.contains { $0.destination?.page === first && $0.destination?.point == CGPoint(x: 30, y: 90) })
            child.label = "Edited"
            child.destination = PDFDestination(page: first, at: CGPoint(x: 42, y: 67))
        }
        let visible = pixels(first)
        first.displaysAnnotations = false
        let hidden = pixels(first)
        precondition(visible != hidden)
        first.displaysAnnotations = true
        annotation.contents = "Updated"
        let edited = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(edited.page(at: 0)!.annotations.contains { $0.contents == "Updated" })
        first.removeAnnotation(annotation)
        precondition(pixels(first) == hidden)
        let removed = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(removed.page(at: 0)!.annotations.isEmpty)
    }

    static func checkMarkup() {
        for rotation in [0, 90, 180, 270] {
            let doc = PDFDocument(data: fixture(rotation: rotation))!
            let page = doc.page(at: 0)!
            let box = CGRect(x: 29, y: 60, width: 74, height: 45)
            let mark = PDFAnnotation(bounds: box, forType: .highlight, withProperties: nil)
            let points = [CGPoint(x: 0, y: 45), CGPoint(x: 74, y: 45),
                          CGPoint(x: 0, y: 28), CGPoint(x: 74, y: 28),
                          CGPoint(x: 0, y: 17), CGPoint(x: 46, y: 17),
                          CGPoint(x: 0, y: 0), CGPoint(x: 46, y: 0)]
            mark.quadrilateralPoints = points.map { NSValue(point: $0) }
            page.addAnnotation(mark)
            let saved = PDFDocument(data: doc.dataRepresentation()!)!
            let loaded = saved.page(at: 0)!.annotations.first!
            precondition(loaded.quadrilateralPoints?.map(\.pointValue) == points)
            let moved = loaded.bounds.offsetBy(dx: 8, dy: -6)
            loaded.bounds = moved
            loaded.contents = "Moved"
            let reopened = PDFDocument(data: saved.dataRepresentation()!)!
            let updated = reopened.page(at: 0)!.annotations.first!
            precondition(updated.bounds == moved && updated.contents == "Moved")
            precondition(updated.quadrilateralPoints?.map(\.pointValue) == points)
            updated.bounds.size = CGSize(width: 98, height: 54)
            precondition(updated.quadrilateralPoints?.map(\.pointValue) == points)
            var revised = points
            revised[5].x = 64
            revised[7].x = 64
            updated.quadrilateralPoints = revised.map { NSValue(point: $0) }
            updated.color = .red
            updated.contents = "Recolored"
            let final = PDFDocument(data: reopened.dataRepresentation()!)!
            let result = final.page(at: 0)!.annotations.first!
            precondition(result.bounds == updated.bounds && result.contents == "Recolored")
            precondition(result.quadrilateralPoints?.map(\.pointValue) == revised)
            let color = result.color.usingColorSpace(.sRGB)!
            precondition(color.redComponent > 0.95 && color.greenComponent < 0.1)
        }
    }

    static func checkCreatedFields(_ directory: URL, verify: Bool) {
        let file = directory.appendingPathComponent("api-created-fields.pdf")
        if !verify {
            let doc = PDFDocument(data: fixture(rotation: 0))!
            func field(_ page: Int, _ y: CGFloat, _ name: String, _ kind: PDFAnnotationWidgetSubtype) -> PDFAnnotation {
                let bounds = CGRect(x: kind == .choice ? 70 : 15, y: y, width: kind == .button ? 16 : 88, height: 16)
                let item = PDFAnnotation(bounds: bounds, forType: .widget, withProperties: nil)
                item.widgetFieldType = kind
                item.fieldName = name
                doc.page(at: page)!.addAnnotation(item)
                return item
            }
            let label = field(0, 110, "Label", .text)
            label.maximumLength = 16
            label.widgetDefaultStringValue = "Original"
            label.widgetStringValue = "中文 123"
            let button = field(0, 42, "Confirm", .button)
            button.widgetControlType = .checkBoxControl
            button.buttonWidgetState = .onState
            let choice = field(0, 20, "Destination", .choice)
            choice.isListChoice = false
            choice.choices = ["东区", "西区"]
            choice.values = ["east", "west"]
            choice.widgetStringValue = "西区"
            for page in 0...1 {
                let radio = field(page, 75, "Route", .button)
                radio.widgetControlType = .radioButtonControl
                radio.buttonWidgetStateString = page == 0 ? "North" : "South"
                radio.allowsToggleToOff = false
                radio.buttonWidgetState = page == 0 ? .offState : .onState
            }
            precondition(doc.write(to: file))
        }
        let pruned = directory.appendingPathComponent("api-pruned-fields.pdf")
        if !verify {
            let saved = PDFDocument(url: file)!
            for index in [1, 0] {
                let page = saved.page(at: index)!
                page.removeAnnotation(page.annotations[0])
            }
            precondition(saved.write(to: pruned))
        }
        let reopened = PDFDocument(url: pruned)!
        let first = reopened.page(at: 0)!
        precondition(first.annotations.map { $0.fieldName } == ["Confirm", "Destination", "Route"])
        precondition(first.annotations[0].buttonWidgetState == .onState)
        precondition(first.annotations[2].buttonWidgetState == .offState)
        precondition(reopened.page(at: 1)!.annotations.isEmpty)
        if !verify {
            for mark in first.annotations { first.removeAnnotation(mark) }
            let empty = PDFDocument(data: reopened.dataRepresentation()!)!
            precondition(empty.page(at: 0)!.annotations.isEmpty)
        }
        let doc = PDFDocument(url: file)!
        let marks = doc.page(at: 0)!.annotations
        let second = doc.page(at: 1)!.annotations[0]
        precondition(marks.count == 4 && marks[0].fieldName == "Label" && marks[0].maximumLength == 16)
        precondition(marks[0].widgetStringValue == "中文 123" && marks[0].widgetDefaultStringValue == "Original")
        precondition(marks[1].widgetControlType == .checkBoxControl && marks[1].buttonWidgetState == .onState)
        precondition(marks[2].widgetStringValue == "西区" && marks[2].values == ["east", "west"])
        precondition(marks[3].buttonWidgetState == .offState && second.buttonWidgetState == .onState)
        precondition(second.widgetControlType == .radioButtonControl && second.buttonWidgetStateString == "South")
        #if !REFERENCE_PDFKIT
        let form = PDFDocument(data: fixture(rotation: 0))!
        for original in marks + [second] {
            let copy = original.copy() as! PDFAnnotation
            precondition(copy.page == nil && copy.fieldName == original.fieldName)
            if copy.fieldName == "Label" {
                copy.fieldName = "Duplicate"
                copy.widgetStringValue = "Independent"
            }
            form.page(at: original === second ? 1 : 0)!.addAnnotation(copy)
        }
        let duplicate = PDFDocument(data: form.dataRepresentation()!)!
        let fields = duplicate.page(at: 0)!.annotations
        fields[0].isReadOnly = true
        fields[1].isReadOnly = true
        fields[0].widgetStringValue = "Blocked"
        fields[1].buttonWidgetState = .offState
        precondition(fields[0].isReadOnly && fields[1].isReadOnly)
        let normal = PDFDocument(data: try! duplicate.serialized())!
        precondition(!normal.page(at: 0)!.annotations[0].isReadOnly)
        precondition(fields[0].fieldName == "Duplicate" && fields[0].widgetStringValue == "Independent")
        precondition(fields[0].maximumLength == 16 && fields[0].widgetDefaultStringValue == "Original")
        precondition(fields[1].buttonWidgetState == .onState && fields[2].widgetStringValue == "西区")
        precondition(fields[2].values == ["east", "west"] && fields[3].buttonWidgetState == .offState)
        precondition(duplicate.page(at: 1)!.annotations[0].buttonWidgetState == .onState)
        precondition(marks[0].fieldName == "Label" && marks[0].widgetStringValue == "中文 123")
        #endif
        if !verify {
            marks[3].buttonWidgetState = .onState
            precondition(second.buttonWidgetState == .offState)
            marks[0].widgetStringValue = "修改"
            marks[2].widgetStringValue = "东区"
            let revised = PDFDocument(data: doc.dataRepresentation()!)!
            let changed = revised.page(at: 0)!.annotations
            precondition(changed[0].widgetStringValue == "修改" && changed[2].widgetStringValue == "东区")
            precondition(changed[3].buttonWidgetState == .onState)
            let page = revised.page(at: 1)!
            let extra = PDFAnnotation(bounds: CGRect(x: 98, y: 20, width: 84, height: 52),
                                      forType: .widget, withProperties: nil)
            extra.widgetFieldType = .choice
            extra.isListChoice = true
            extra.fieldName = "Label"
            extra.choices = ["First", "Second"]
            extra.widgetStringValue = "First"
            page.addAnnotation(extra)
            precondition(revised.dataRepresentation() == nil)
            extra.fieldName = "Priority"
            extra.values = ["1"]
            precondition(revised.dataRepresentation() == nil)
            extra.values = ["1", "2"]
            let appended = PDFDocument(data: revised.dataRepresentation()!)!
            let last = appended.page(at: 1)!.annotations
            precondition(last.count == 2 && last[1].isListChoice && last[1].widgetStringValue == "First")
            precondition(appended.page(at: 0)!.annotations[0].widgetStringValue == "修改")
            precondition(appended.page(at: 0)!.annotations[3].buttonWidgetState == .onState)
            page.removeAnnotation(extra)
            precondition(PDFDocument(data: revised.dataRepresentation()!)!.page(at: 1)!.annotations.count == 1)
        }
    }

    static func checkForms(_ directory: URL, verify: Bool) {
        func open(_ name: String) -> PDFDocument {
            PDFDocument(url: directory.appendingPathComponent(name + ".pdf"))!
        }
        if verify || CommandLine.arguments.contains("--fill") { checkCreatedFields(directory, verify: verify) }
        let shared = open(verify ? "api-shared" : "shared-fields-on")
        let a = shared.page(at: 0)!.annotations
        let b = shared.page(at: 1)!.annotations
        precondition(a[0].fieldName == "Group.Label" && a[1].widgetFieldType == .button)
        precondition(a[1].widgetControlType == .checkBoxControl && a[1].buttonWidgetStateString == "Yes")
        let radio = open(verify ? "api-radio" : "radio-second")
        let r = radio.page(at: 0)!.annotations[0]
        precondition(r.widgetControlType == .radioButtonControl && r.buttonWidgetStateString == "0")
        let combo = open(verify ? "api-choice" : "choice-selected")
        let fields = combo.page(at: 0)!.annotations
        precondition(fields[0].widgetFieldType == .choice && !fields[0].isListChoice && fields[1].isListChoice)
        precondition(fields[0].choices == ["东区", "西区", "South", "Other"])
        precondition(fields[0].values == ["east", "west", "west"])
        let invoice = open(verify ? "api-invoice" : "shared-calculated")
        let rows = invoice.page(at: 0)!.annotations
        precondition(rows[0].widgetFieldType == .text && rows[1].isReadOnly)
        if verify {
            precondition(a[0].widgetStringValue == "中文 42" && b[0].widgetStringValue == "中文 42")
            precondition(a[1].buttonWidgetState == .offState && b[1].buttonWidgetState == .offState)
            precondition(r.buttonWidgetState == .onState && radio.page(at: 1)!.annotations[0].buttonWidgetState == .offState)
            precondition(fields[0].widgetStringValue == "东区")
            precondition(rows.map(\.widgetStringValue) == ["15", "30", "1.50"])
            return
        }
        precondition(a[0].widgetStringValue == "跨页 AB" && a[1].buttonWidgetState == .onState)
        precondition(r.buttonWidgetState == .offState && fields[0].widgetStringValue == "西区")
        precondition(rows.map(\.widgetStringValue) == ["32", "64", "3.20"])
        if CommandLine.arguments.contains("--fill") {
            b[0].widgetStringValue = "中文 42"
            a[1].buttonWidgetState = .offState
            r.buttonWidgetState = .onState
            fields[0].widgetStringValue = "东区"
            invoice.page(at: 1)!.annotations[1].widgetStringValue = "15"
            precondition(a[0].widgetStringValue == "中文 42" && b[1].buttonWidgetState == .offState)
            precondition(rows[2].widgetStringValue == "1.50")
            for (name, file) in [("shared", shared), ("radio", radio), ("choice", combo), ("invoice", invoice)] {
                precondition(file.write(to: directory.appendingPathComponent("api-" + name + ".pdf")))
            }
        }
    }

    static func checkPopup(_ output: URL, edit: Bool, verify: Bool) {
        let initial = CGRect(x: 55, y: 40, width: 88, height: 48)
        let moved = CGRect(x: 70, y: 35, width: 92, height: 52)
        if !edit && !verify {
            let doc = PDFDocument()
            doc.insert(PDFPage(), at: 0)
            let note = PDFAnnotation(bounds: CGRect(x: 22, y: 54, width: 18, height: 18),
                                     forType: .text, withProperties: nil)
            note.contents = "Original"
            note.popup = PDFAnnotation(bounds: initial, forType: .popup, withProperties: nil)
            note.popup!.isOpen = true
            doc.page(at: 0)!.addAnnotation(note)
            try! doc.dataRepresentation()!.write(to: output)
        }
        let doc = PDFDocument(url: output)!
        let page = doc.page(at: 0)!
        let note = page.annotations.first { $0.type == "Text" }!
        let popup = page.annotations.first { $0.type == "Popup" }!
        precondition(popup.page === page)
        if edit || verify { precondition(note.popup === popup) }
        precondition(popup.bounds == (verify ? moved : initial))
        precondition(popup.isOpen == !verify)
        precondition(note.contents == (verify ? "Edited" : "Original"))
        if edit {
            popup.bounds = moved
            popup.isOpen = false
            note.contents = "Edited"
            precondition(doc.write(to: output.deletingPathExtension().appendingPathExtension("edited.pdf")))
        }
    }

    static func checkStamp(_ output: URL, edit: Bool, verify: Bool) {
        if !edit && !verify {
            let document = PDFDocument(data: fixture())!
            let stamp = PDFAnnotation(bounds: CGRect(x: 28, y: 52, width: 120, height: 32),
                                      forType: .stamp, withProperties: nil)
            stamp.stampName = "/Draft"
            stamp.contents = "Review 1"
            stamp.color = .blue
            document.page(at: 0)!.addAnnotation(stamp)
            precondition(document.write(to: output))
        }
        let document = PDFDocument(url: output)!
        let stamp = document.page(at: 0)!.annotations.first { $0.type == "Stamp" }!
        precondition(stamp.stampName == (verify ? "/For Public Release" : "/Draft"))
        precondition(stamp.contents == (verify ? "Review 2" : "Review 1"))
        if edit {
            stamp.stampName = "/For Public Release"
            stamp.contents = "Review 2"
            precondition(document.write(to: output.deletingPathExtension().appendingPathExtension("edited.pdf")))
        }
    }

    static func checkLine(_ directory: URL, edit: Bool, verify: Bool) {
        let original = directory.appendingPathComponent("line-reference.pdf")
        let edited = directory.appendingPathComponent("line-edited.pdf")
        if !edit && !verify {
            let doc = PDFDocument(data: fixture())!
            let last = doc.page(at: 1)!
            let line = PDFAnnotation(bounds: CGRect(x: 75, y: 90, width: 72, height: 32),
                                     forType: .line, withProperties: nil)
            line.startPoint = CGPoint(x: 8, y: 7)
            line.endPoint = CGPoint(x: 60, y: 20)
            line.startLineStyle = .diamond
            line.endLineStyle = .closedArrow
            line.color = .blue
            line.interiorColor = .red
            line.border?.lineWidth = 2
            precondition(line.shouldDisplay && line.shouldPrint)
            line.shouldDisplay = false
            line.userName = "Ada 复核"
            line.modificationDate = Date(timeIntervalSince1970: 1700000000)
            last.addAnnotation(line)
            precondition(doc.write(to: original))
        }
        let doc = PDFDocument(url: verify ? edited : original)!
        if verify {
            let line = doc.page(at: 1)!.annotations.first { $0.type == "Line" }!
            precondition(line.startPoint == CGPoint(x: 10, y: 18) && line.endPoint == CGPoint(x: 54, y: 9))
            precondition(line.startLineStyle == .circle && line.endLineStyle == .openArrow)
            precondition(line.contents == "方向")
            precondition(line.shouldDisplay && !line.shouldPrint)
            precondition(line.userName == "审阅人")
            precondition(line.modificationDate == Date(timeIntervalSince1970: 1710000000))
        } else {
            let line = doc.page(at: 1)!.annotations.first { $0.type == "Line" }!
            precondition(line.startPoint == CGPoint(x: 8, y: 7) && line.endPoint == CGPoint(x: 60, y: 20))
            precondition(!line.shouldDisplay && line.shouldPrint)
            precondition(line.userName == "Ada 复核")
            precondition(line.modificationDate == Date(timeIntervalSince1970: 1700000000))
            precondition(line.startLineStyle == .diamond && line.endLineStyle == .closedArrow)
            precondition(PDFAnnotation.name(for: line.startLineStyle) == "/Diamond")
            precondition(PDFAnnotation.lineStyle(fromName: "/OpenArrow") == .openArrow)
            if edit {
                line.startPoint = CGPoint(x: 10, y: 18)
                line.endPoint = CGPoint(x: 54, y: 9)
                line.startLineStyle = .circle
                line.endLineStyle = .openArrow
                line.contents = "方向"
                line.shouldDisplay = true
                line.shouldPrint = false
                line.userName = "审阅人"
                line.modificationDate = Date(timeIntervalSince1970: 1710000000)
                precondition(doc.write(to: edited))
            }
        }
    }

    // Object 3 is omitted or marked free in the table and lives inside object 4.
    // Saving the page creates a newer direct definition that must take priority.
    static func hybridFixture(placeholder: Bool = false, streamEntries: String = "") -> Data {
        var data = Data("%PDF-1.7\n".utf8)
        var table = "xref\n0 \(placeholder ? 6 : 3)\n0000000000 65535 f \n"
        func object(_ number: Int, _ value: String) {
            table += String(format: "%010d 00000 n \n", data.count)
            data.append(Data("\(number) 0 obj\n\(value)\nendobj\n".utf8))
        }
        object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        object(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
        table += placeholder ? "0000000000 00000 f \n" : "4 2\n"
        let page = "3 0 << /Type /Page /Parent 2 0 R /MediaBox [0 0 240 320] /Resources <<>> >>"
        object(4, "<< /Type /ObjStm /N 1 /First 4 /Length \(page.utf8.count) >>\nstream\n\(page)\nendstream")
        let supplement = data.count
        object(5, "<< /Type /XRef /Size 6 /Index [3 1] /W [1 1 1] /Length 3 \(streamEntries) >>\nstream\n\u{2}\u{4}\u{0}\nendstream")
        data.append(Data("\(table)trailer\n<< /Size 6 /Root 1 0 R /XRefStm \(supplement) >>\nstartxref\n\(data.count)\n%%EOF\n".utf8))
        return data
    }

    static func checkHybrid(_ output: URL, verify: Bool) throws {
        #if !REFERENCE_PDFKIT
        if !verify {
            let source = hybridFixture()
            try source.write(to: output.deletingPathExtension().appendingPathExtension("source.pdf"))
            let document = PDFDocument(data: source)!
            let page = document.page(at: 0)!
            let mark = PDFAnnotation(bounds: CGRect(x: 20, y: 30, width: 40, height: 50),
                                     forType: .square, withProperties: nil)
            mark.contents = "First"
            page.addAnnotation(mark)
            let first = try document.serialized()
            precondition(first.starts(with: source))
            let edited = PDFDocument(data: first)!
            let copy = edited.page(at: 0)!
            precondition(copy.annotations.first?.contents == "First")
            copy.annotations[0].contents = "Revised"
            copy.rotation = 90
            let second = try edited.serialized()
            precondition(second.starts(with: first))
            try second.write(to: output)
            let expanded = try PDFEditingDocument.insertingBlank(hybridFixture(placeholder: true), after: 1)
            precondition(PDFDocument(data: expanded)?.pageCount == 2)
            for entry in ["/XRefStm 1", "/Root 2 0 R", "/Encrypt 4 0 R"] {
                let invalid = hybridFixture(streamEntries: entry)
                precondition((try? PDFEditingDocument.insertingBlank(invalid, after: 1)) == nil)
            }
        }
        #endif
        let reopened = PDFDocument(url: output)!
        let page = reopened.page(at: 0)!
        precondition(reopened.pageCount == 1 && page.rotation == 90)
        precondition(page.annotations.count == 1 && page.annotations.first?.contents == "Revised")
    }

    static func checkWriteOptions(_ output: URL, verify: Bool) {
        if !verify {
            let doc = PDFDocument(data: fixture())!
            let page = doc.page(at: 0)!
            let mark = PDFAnnotation(bounds: CGRect(x: 115, y: 40, width: 38, height: 33),
                                     forType: .square, withProperties: nil)
            mark.color = .red
            mark.interiorColor = .red
            page.addAnnotation(mark)
            let options: [PDFDocumentWriteOption: Any] = [.burnInAnnotationsOption: true]
            let flat = PDFDocument(data: doc.dataRepresentation(options: options)!)!
            precondition(flat.page(at: 0)!.annotations.isEmpty)
            precondition(doc.write(toFile: output.path))
            precondition(PDFDocument(url: output)!.page(at: 0)!.annotations.count == 1)
            precondition(doc.write(toFile: output.path, withOptions: options))
            precondition(PDFDocument(url: output)!.page(at: 0)!.annotations.isEmpty)
            precondition(doc.write(to: output, withOptions: options))
            precondition(page.annotations.first === mark)
            #if !REFERENCE_PDFKIT
            let saved = try! Data(contentsOf: output)
            precondition(!doc.write(to: output, withOptions: [.ownerPasswordOption: ""]))
            precondition(!doc.write(to: output, withOptions: [.accessPermissionsOption: 0]))
            precondition(!doc.write(to: output, withOptions: [.burnInAnnotationsOption: "yes"]))
            precondition(!doc.write(to: output, withOptions: [.saveImagesAsJPEGOption: true]))
            precondition((try! Data(contentsOf: output)) == saved)
            let disabled = doc.dataRepresentation(options: ["PDFDocumentBurnInAnnotationsOption": false])!
            precondition(PDFDocument(data: disabled)!.page(at: 0)!.annotations.count == 1)
            let hidden = PDFDocument(data: fixture(entries: "/Annots [<< /Subtype /Square /F 2 /Rect [15 20 35 40] >>]"))!
            let hiddenCopy = PDFDocument(data: hidden.dataRepresentation(options: options)!)!
            precondition(hiddenCopy.page(at: 0)!.annotations.isEmpty)
            let stamp = PDFDocument(data: fixture(entries:
                "/Annots [<< /Subtype /Stamp /Rect [110 40 150 80] /AP << /N 8 0 R >> >>]",
                stamp: "/Pattern cs q 0 g Q /P1 scn 0 0 40 40 re f 1 0 0 rg 5 5 30 30 re f"))!
            let stampData = stamp.dataRepresentation(options: options)!
            let stamped = PDFDocument(data: stampData)!
            precondition(stamped.page(at: 0)!.annotations.isEmpty)
            precondition(stampData.range(of: Data("/PatternType 1".utf8)) != nil)
            let field = PDFAnnotation(bounds: CGRect(x: 30, y: 24, width: 80, height: 22),
                                      forType: .widget, withProperties: nil)
            field.widgetFieldType = .text
            field.fieldName = "Name"
            field.widgetStringValue = "Ada"
            doc.page(at: 1)!.addAnnotation(field)
            let form = PDFDocument(data: doc.dataRepresentation(options: options)!)!
            var fields: CGPDFDictionaryRef?
            precondition(!CGPDFDictionaryGetDictionary(form.documentRef!.catalog!, "AcroForm", &fields))
            precondition(form.page(at: 1)!.annotations.isEmpty)
            #if METAL_PDF_CLIENT
            precondition(pixels(stamped.page(at: 0)!) == pixels(stamp.page(at: 0)!))
            precondition(pixels(stamped.page(at: 0)!) != pixels(hiddenCopy.page(at: 0)!))
            precondition(pixels(form.page(at: 1)!) == pixels(doc.page(at: 1)!))
            precondition(pixels(form.page(at: 1)!) != pixels(flat.page(at: 1)!))
            precondition(pixels(flat.page(at: 0)!) == pixels(page))
            #endif
            #endif
        }
        let reopened = PDFDocument(url: output)!
        let page = reopened.page(at: 0)!
        precondition(reopened.pageCount == 2 && page.annotations.isEmpty)
        precondition(page.string?.contains("Alpha") == true)
        #if REFERENCE_PDFKIT || METAL_PDF_CLIENT
        let data = pixels(page)
        let red = stride(from: 0, to: data.count, by: 4).filter { data[$0] > 220 && data[$0 + 1] < 40 }
        precondition(red.count > 800)
        #endif
    }

    @MainActor static func checkEncryption(_ output: URL, input: URL?, verify: Bool) async throws {
        let original = input.map { PDFDocument(url: $0)! } ?? PDFDocument(data: fixture())!
        let options: [PDFDocumentWriteOption: Any] = [
            .userPasswordOption: "fixture-reader", .ownerPasswordOption: "fixture-owner",
            .accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue)
        ]
        if !verify {
            precondition(original.write(to: output, withOptions: options))
            precondition(!original.isEncrypted)
        }
        let user = PDFDocument(url: output)!
        precondition(user.isLocked && user.isEncrypted && !user.unlock(withPassword: "wrong"))
        precondition(user.unlock(withPassword: "fixture-reader") && user.permissionsStatus == .user)
        precondition(user.allowsPrinting && !user.allowsCopying && user.pageCount == original.pageCount)
        let owner = PDFDocument(url: output)!
        precondition(owner.unlock(withPassword: "fixture-owner") && owner.allowsCopying)
        #if !REFERENCE_PDFKIT
        precondition(owner.permissionsStatus == .owner)
        #endif
        for index in 0..<original.pageCount {
            let a = original.page(at: index)!, b = owner.page(at: index)!
            precondition(a.bounds(for: .cropBox) == b.bounds(for: .cropBox) && a.rotation == b.rotation)
            precondition(a.annotations.count == b.annotations.count)
            precondition(a.string == b.string)
        }
        #if METAL_PDF_CLIENT
        if let input, !verify {
            let plain = try PDFMetalDocument(data: Data(contentsOf: input))
            let protected = try PDFMetalDocument(data: Data(contentsOf: output), password: "fixture-reader")
            for n in 1...original.pageCount {
                let before = try await plain.pageImage(page: n, width: 512)
                let after = try await protected.pageImage(page: n, width: 512)
                precondition(before.width == after.width && before.height == after.height)
                precondition(before.dataProvider!.data! as Data == after.dataProvider!.data! as Data,
                             "Encrypted page pixels changed on page \(n)")
            }
        }
        #endif
        print("Verified encrypted Swift document", original.pageCount)
    }

    @MainActor static func editProtected(_ file: URL, output: URL, verify: Bool) throws {
        let user: String, owner: String
        if CommandLine.arguments.contains("--pdfdoc") {
            (user, owner) = ("café€", "sëcret–Œ")
        } else if CommandLine.arguments.contains("--utf8") {
            (user, owner) = ("读者密码", "所有者密码")
        } else {
            (user, owner) = ("fixture-reader", "fixture-owner")
        }
        let document = PDFDocument(url: file)!
        precondition(document.isEncrypted && document.isLocked && !document.unlock(withPassword: "wrong"))
        precondition(document.unlock(withPassword: user) && document.permissionsStatus == .user)
        precondition(!document.allowsCopying && !document.allowsCommenting)
        let page = document.page(at: 0)!
        let marker = "Owner edit (protected)"
        if verify {
            precondition(page.annotations.contains { $0.contents == marker })
            return
        }
        #if !REFERENCE_PDFKIT
        if CommandLine.arguments.contains("--pdfdoc") || CommandLine.arguments.contains("--utf8") {
            let snapshot = try PDFReadingSnapshot(data: Data(contentsOf: file), password: user)
            precondition(snapshot.isEncrypted && snapshot.count == document.pageCount && !snapshot.allowsCopying)
        }
        if CommandLine.arguments.contains("--unsupported-crypt") {
            precondition(document.unlock(withPassword: owner) && document.permissionsStatus == .user)
            precondition(document.dataRepresentation(options: [PDFDocumentWriteOption.ownerPasswordOption: "new"]) == nil)
            return
        }
        let count = page.annotations.count
        precondition(page.string == nil)
        precondition(document.dataRepresentation(options: [PDFDocumentWriteOption.accessPermissionsOption: 255]) == nil)
        precondition(document.unlock(withPassword: owner) && document.permissionsStatus == .owner)
        precondition(document.page(at: 0) === page && page.string != nil)
        if CommandLine.arguments.contains("--mixed") {
            precondition(page.string?.contains("Alpha beta") == true)
            precondition(document.page(at: 1)?.string?.contains("Delta") == true)
            precondition(page.annotations.first?.contents == "Packed text")
        }
        let note = PDFAnnotation(bounds: CGRect(x: 30, y: 40, width: 20, height: 20), forType: .text, withProperties: nil)
        note.contents = marker
        page.addAnnotation(note)
        precondition(page.annotations.count == count + 1 && document.write(to: output))
        let saved = try Data(contentsOf: output)
        precondition(saved.range(of: Data(marker.utf8)) == nil)
        let reopened = PDFDocument(data: saved)!
        precondition(reopened.isLocked && reopened.unlock(withPassword: owner))
        precondition(reopened.permissionsStatus == .owner && reopened.pageCount == document.pageCount)
        for index in 0..<document.pageCount {
            let a = document.page(at: index)!, b = reopened.page(at: index)!
            precondition(a.rotation == b.rotation && a.string == b.string)
            precondition(a.annotations.map(\.contents) == b.annotations.map(\.contents))
        }
        let restrictions: [PDFDocumentWriteOption: Any] = [.accessPermissionsOption: 0]
        let restricted = PDFDocument(data: document.dataRepresentation(options: restrictions)!)!
        precondition(restricted.unlock(withPassword: user) && restricted.permissionsStatus == .user)
        precondition(!restricted.allowsPrinting && !restricted.allowsCopying)
        precondition(restricted.unlock(withPassword: owner) && restricted.permissionsStatus == .owner)
        let options: [PDFDocumentWriteOption: Any] = [
            .userPasswordOption: "next-reader", .ownerPasswordOption: "next-owner"
        ]
        let renewed = PDFDocument(data: document.dataRepresentation(options: options)!)!
        precondition(!renewed.unlock(withPassword: user) && !renewed.unlock(withPassword: owner))
        precondition(renewed.unlock(withPassword: "next-reader") && !renewed.allowsCopying)
        precondition(renewed.unlock(withPassword: "next-owner") && renewed.permissionsStatus == .owner)
        print("Verified protected owner edit", file.lastPathComponent, document.pageCount)
        #endif
    }

    @MainActor static func checkPermissions(_ file: URL) {
        let bits: [PDFAccessPermissions] = [
            .allowsLowQualityPrinting, .allowsHighQualityPrinting, .allowsDocumentChanges,
            .allowsDocumentAssembly, .allowsContentCopying, .allowsContentAccessibility,
            .allowsCommenting, .allowsFormFieldEntry
        ]
        precondition(bits.map(\.rawValue) == [1, 2, 4, 8, 16, 32, 64, 128])
        func report(_ document: PDFDocument, _ expected: PDFDocumentPermissions) {
            precondition(document.permissionsStatus == expected)
            let mask: UInt = document.accessPermissions.rawValue
            precondition(PDFAccessPermissions(rawValue: mask)?.rawValue == mask)
            print(document.majorVersion, document.minorVersion, document.permissionsStatus.rawValue,
                  mask, document.allowsPrinting, document.allowsCopying, document.allowsContentAccessibility)
        }
        let empty = PDFDocument()
        report(empty, .owner)
        precondition(empty.majorVersion == 0 && empty.minorVersion == 0)
        let plain = PDFDocument(data: fixture())!
        report(plain, .owner)
        precondition(plain.allowsCommenting && plain.allowsFormFieldEntry && plain.allowsDocumentAssembly)
        let protected = PDFDocument(url: file)!
        report(protected, .none)
        precondition(protected.isLocked && !protected.allowsDocumentChanges && !protected.allowsCommenting)
        precondition(!protected.allowsFormFieldEntry && !protected.allowsDocumentAssembly)
        let observer = PageDelegate()
        observer.owner = protected
        protected.delegate = observer
        NotificationCenter.default.addObserver(observer, selector: #selector(PageDelegate.observed(_:)),
                                               name: .PDFDocumentDidUnlock, object: protected)
        defer { NotificationCenter.default.removeObserver(observer) }
        precondition(!protected.unlock(withPassword: "incorrect"))
        precondition(observer.unlocks == 0 && observer.notices == 0)
        report(protected, .none)
        #if !REFERENCE_PDFKIT
        let lockedCopy = protected.copy() as! PDFDocument
        precondition(lockedCopy.isLocked && lockedCopy.unlock(withPassword: "reader") && protected.isLocked)
        #endif
        precondition(protected.unlock(withPassword: "reader"))
        precondition(protected.unlock(withPassword: "reader"))
        precondition(observer.unlocks == 1 && observer.notices == 1)
        report(protected, .user)
        #if !REFERENCE_PDFKIT
        let unlocked = protected.copy() as! PDFDocument
        precondition(!unlocked.isLocked && unlocked.accessPermissions == protected.accessPermissions)
        precondition(!protected.allowsDocumentChanges && !protected.allowsCommenting)
        precondition(!protected.allowsFormFieldEntry && !protected.allowsDocumentAssembly)
        let page = protected.page(at: 0)!
        let rotation = page.rotation
        page.rotation += 90
        let count = page.annotations.count
        page.addAnnotation(PDFAnnotation(bounds: CGRect(x: 5, y: 5, width: 30, height: 30),
                                         forType: .square, withProperties: nil))
        precondition(page.rotation == rotation && page.annotations.count == count)
        precondition(protected.dataRepresentation(options: [PDFDocumentWriteOption.burnInAnnotationsOption: true]) == nil)
        #endif
    }

    @MainActor static func checkDocumentCopy(_ file: URL, verify: Bool) async {
        if !verify {
            precondition((PDFDocument().copy() as! PDFDocument).pageCount == 0)
            try! fixture().write(to: file)
            let doc = PDFDocument(url: file)!
            let page = doc.page(at: 0)!
            page.rotation = 180
            page.displaysAnnotations = false
            let rect = CGRect(x: 40, y: 40, width: 20, height: 20)
            let mark = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
            mark.contents = "Draft"
            page.addAnnotation(mark)
            let standalone = mark.copy(with: nil) as! PDFAnnotation
            precondition(standalone !== mark && standalone.contents == "Draft")
            standalone.contents = "Independent"
            precondition(mark.contents == "Draft")
            #if !REFERENCE_PDFKIT
            precondition(standalone.page == nil)
            doc.page(at: 1)!.addAnnotation(standalone)
            #endif
            let copy = doc.copy(with: nil) as! PDFDocument
            let other = copy.page(at: 0)!
            precondition(copy !== doc && copy.documentURL == doc.documentURL && copy.pageCount == 2)
            precondition(other !== page && other.document === copy && other.rotation == 180 && !other.displaysAnnotations)
            let note = other.annotations.first!
            precondition(note !== mark && note.page === other && note.contents == "Draft")
            note.contents = "Saved"
            other.displaysAnnotations = true
            precondition(mark.contents == "Draft" && !page.displaysAnnotations)
            #if REFERENCE_PDFKIT
            // This system version drops pending rotations and notes when
            // writing the clone. Produce the reciprocal fixture from its source.
            mark.contents = "Saved"
            page.displaysAnnotations = true
            precondition(doc.write(to: file))
            #else
            precondition(copy.write(to: file))
            precondition(mark.contents == "Draft" && !page.displaysAnnotations)
            #endif
        }
        let reopened = PDFDocument(url: file)!
        precondition(reopened.pageCount == 2 && reopened.page(at: 0)?.rotation == 180)
        precondition(reopened.page(at: 0)?.annotations.first?.contents == "Saved")
        #if REFERENCE_PDFKIT
        if verify { precondition(reopened.page(at: 1)?.annotations.first?.contents == "Independent") }
        #else
        if !verify { precondition(reopened.page(at: 1)?.annotations.first?.contents == "Independent") }
        #endif
        #if !REFERENCE_PDFKIT
        let doc = PDFDocument(data: fixture(rotation: 0, entries:
            "/Annots [<< /Subtype /Link /Rect [30 30 60 50] /Dest [4 0 R /Fit] >>]"))!
        let page = doc.page(at: 0)!, link = page.annotations[0]
        let root = PDFOutline(), chapter = PDFOutline()
        chapter.label = "Chapter"
        chapter.destination = PDFDestination(page: doc.page(at: 1)!, at: CGPoint(x: 40, y: 40))
        root.insertChild(chapter, at: 0)
        doc.outlineRoot = root
        doc.documentAttributes = ["Title": "Draft"]
        let rect = CGRect(x: 60, y: 50, width: 30, height: 30)
        let note = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
        note.popup = PDFAnnotation(bounds: rect, forType: .popup, withProperties: nil)
        page.addAnnotation(note)
        let ink = PDFAnnotation(bounds: rect, forType: .ink, withProperties: nil)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 3, y: 3))
        path.line(to: CGPoint(x: 15, y: 15))
        ink.add(path)
        page.addAnnotation(ink)
        ink.bounds = .zero
        let copy = doc.copy() as! PDFDocument
        let marks = copy.page(at: 0)!.annotations
        let copiedNote = marks.first { $0.type == "Text" }!
        precondition(copiedNote.popup !== note.popup && copiedNote.popup === marks.first { $0.type == "Popup" })
        precondition(marks[0].destination !== link.destination && marks[0].destination?.page === copy.page(at: 1))
        let child = copy.outlineRoot!.child(at: 0)!
        precondition(child.destination?.page === copy.page(at: 1) && child.parent === copy.outlineRoot)
        child.label = "Edited"
        precondition(chapter.label == "Chapter" && copy.documentAttributes?["Title"] as? String == "Draft")
        let stroke = marks.first { $0.type == "Ink" }!
        precondition(stroke.bounds == .zero && stroke.paths!.first !== path && stroke.border !== ink.border)
        stroke.bounds = rect
        precondition(ink.bounds == .zero)
        let saved = PDFDocument(data: copy.dataRepresentation()!)!
        precondition(saved.outlineRoot?.child(at: 0)?.label == "Edited")
        let savedPage = saved.page(at: 0)!
        let savedNote = savedPage.annotations.first { $0.type == "Text" }!
        let pasted = saved.copy() as! PDFDocument
        let destination = pasted.page(at: 1)!
        for item in pasted.page(at: 0)!.annotations where item.type != "Popup" {
            let mark = item.copy() as! PDFAnnotation
            precondition(mark.page == nil)
            switch item.type {
            case "Text":
                precondition(mark.popup !== item.popup && mark.popup?.page == nil)
                mark.popup!.isOpen = true
                mark.contents = "Second note"
                precondition(item.popup?.isOpen == false && item.contents != mark.contents)
            case "Ink":
                precondition(mark.paths!.first !== item.paths!.first && mark.border !== item.border)
                mark.border!.lineWidth = 2
            case "Link":
                precondition(mark.destination !== item.destination && mark.destination?.page === destination)
            default: preconditionFailure()
            }
            destination.addAnnotation(mark)
        }
        let inserted = PDFDocument(data: pasted.dataRepresentation()!)!
        let additions = inserted.page(at: 1)!.annotations
        precondition(additions.count == 4 && additions.first { $0.type == "Ink" }?.border?.lineWidth == 2)
        precondition(additions.first { $0.type == "Link" }?.destination?.page === inserted.page(at: 1))
        precondition(additions.first { $0.contents == "Second note" }?.popup?.isOpen == true)
        let controls = PDFDocument(data: fixture(rotation: 0, entries: """
            /Annots [
             << /Subtype /Widget /FT /Ch /Rect [15 20 100 50] /T (Mixed) /Ff 2097152
                /Opt [(One) [(two) (Two)] (Three)] /I [0 1] /V [(One) (two)] >>
             << /Subtype /Widget /FT /Ch /Rect [15 55 100 75] /T (Custom) /Ff 393216
                /Opt [(One) (Two)] /V (Extra) >>
             << /Subtype /Widget /FT /Tx /Rect [15 80 100 100] /T (Secret) /Ff 8192
                /V (PrivateValue) /DV (PrivateDefault) >>
             << /Subtype /Widget /FT /Tx /Rect [15 105 100 125] /T (Comb) /Ff 16777216 /MaxLen 5 /V (ABC) >>
            ]
            """))!
        let target = PDFDocument(data: fixture(rotation: 0))!
        for control in controls.page(at: 0)!.annotations {
            target.page(at: 0)!.addAnnotation(control.copy() as! PDFAnnotation)
        }
        let bytes = try! target.serialized()
        precondition(bytes.range(of: Data("PrivateValue".utf8)) == nil)
        let form = PDFDocument(data: bytes)!
        let widgets = form.page(at: 0)!.annotations
        let read = try! await PDFReadingDocument(data: bytes).annotations(1)
        precondition(read[0].field?.choice?.indices == [0, 1] && read[0].field?.choice?.allowsMultiple == true)
        precondition(read[1].field?.choice?.customText == "Extra" && read[1].field?.choice?.isEditable == true)
        precondition(widgets.count == 4 && widgets[0].choices == ["One", "Two", "Three"])
        precondition(widgets[0].values == ["two"] && widgets[1].widgetStringValue == "Extra")
        precondition(widgets[2].isPasswordField && widgets[2].widgetStringValue == nil && widgets[2].widgetDefaultStringValue == nil)
        precondition(widgets[3].hasComb && widgets[3].maximumLength == 5 && widgets[3].widgetStringValue == "ABC")
        widgets[3].widgetStringValue = "12345"
        widgets[3].widgetStringValue = "123456"
        let changed = PDFDocument(data: try! form.serialized())!
        precondition(changed.page(at: 0)!.annotations[3].widgetStringValue == "12345")
        #if METAL_PDF_CLIENT
        // Crop [10 15 190 130], 4 pixels per point. Every cell of the
        // five-character field should change independently of the other fields.
        let before = try! await PDFMetalDocument(data: bytes).pageImage(page: 1, width: 720)
        let after = try! await PDFMetalDocument(data: form.serialized()).pageImage(page: 1, width: 720)
        precondition(before.width == 720 && before.height == 460 && before.bitsPerPixel == 32)
        precondition(after.width == before.width && after.height == before.height && after.bitsPerPixel == 32)
        let a = before.dataProvider!.data! as Data, b = after.dataProvider!.data! as Data
        for cell in 0..<5 {
            let x = 20 + cell * 68
            let differs = (20..<100).contains { y in
                let p = y * before.bytesPerRow + x * 4, q = y * after.bytesPerRow + x * 4
                return !a[p..<(p + 272)].elementsEqual(b[q..<(q + 272)])
            }
            precondition(differs)
        }
        #endif
        let next = saved.copy() as! PDFDocument
        next.outlineRoot!.child(at: 0)!.label = "Revised"
        next.page(at: 0)!.annotations.first { $0.type == "Text" }!.popup = nil
        let revised = PDFDocument(data: next.dataRepresentation()!)!
        precondition(revised.outlineRoot?.child(at: 0)?.label == "Revised")
        precondition(savedNote.popup != nil && !revised.page(at: 0)!.annotations.contains { $0.type == "Popup" })
        #endif
    }

    static func main() async {
        #if METAL_PDF_CLIENT
        PDFMetalDocument.installPageDrawing()
        #endif
        let modes: [PDFDisplayMode] = [.singlePage, .singlePageContinuous, .twoUp, .twoUpContinuous]
        precondition(modes.map(\.rawValue) == [0, 1, 2, 3])
        let args = CommandLine.arguments
        let output = URL(fileURLWithPath: args[1])
        if args.contains("--security-source") {
            try! fixture(entries: "/Annots [<< /Type /Annot /Subtype /Text /Rect [20 40 40 60] /Contents (Packed text) >>]",
                         xmp: "<x:xmpmeta xmlns:x='adobe:ns:meta/'>metadata-marker</x:xmpmeta>").write(to: output)
            return
        }
        #if !REFERENCE_PDFKIT
        if args.contains("--packed-access") {
            let bytes = try! Data(contentsOf: output)
            let doc = PDFDocument(data: bytes)!
            let automatic = args.contains("--empty-user")
            precondition(doc.isEncrypted && doc.isLocked == !automatic)
            let version = String(decoding: bytes.dropFirst(5).prefix(3), as: UTF8.self)
            precondition("\(doc.majorVersion).\(doc.minorVersion)" == version)
            precondition(!doc.unlock(withPassword: "incorrect") && doc.isLocked == !automatic)
            if !automatic { precondition(doc.unlock(withPassword: "reader")) }
            precondition(doc.permissionsStatus == .user && doc.allowsCopying == !automatic)
            precondition(doc.dataRepresentation() == bytes && doc.pageCount == 2)
            precondition("\(doc.majorVersion).\(doc.minorVersion)" == version)
            let snapshot = try! PDFReadingSnapshot(data: bytes, password: automatic ? nil : "reader")
            precondition(snapshot.isEncrypted && snapshot.count == 2 && snapshot.allowsCopying == !automatic)
            let page = doc.page(at: 0)!
            precondition(doc.unlock(withPassword: "owner") && doc.permissionsStatus == .owner)
            precondition(doc.page(at: 0) === page && page.string?.contains("Alpha") == true)
            return
        }
        #endif
        if let index = args.firstIndex(of: "--edit-protected") {
            try! editProtected(output, output: URL(fileURLWithPath: args[index + 1]), verify: args.contains("--verify"))
            return
        }
        if args.contains("--encrypted") {
            let input = args.firstIndex(of: "--source").map { URL(fileURLWithPath: args[$0 + 1]) }
            try! await checkEncryption(output, input: input, verify: args.contains("--verify"))
            return
        }
        if args.contains("--widget-text") {
            try! checkWidgetText(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--legacy-widgets") {
            try! checkLegacyWidgets(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--legacy-classes") {
            try! checkLegacyClasses(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--clear-streams") {
            try! checkStreamRemoval(output)
            return
        }
        if args.contains("--legacy-annotation") {
            try! checkLegacyAnnotation(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--annotation-coding") {
            try! checkAnnotationCoding(output)
            return
        }
        if args.contains("--borders") {
            try! checkBorders(output)
            return
        }
        if args.contains("--image-pages") {
            try! checkImagePages(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--widget-appearance") {
            if args.contains("--verify") {
                for (file, mode) in [("widget-look.pdf", PDFAnnotationHighlightingMode.push),
                                     ("widget-look-edit.pdf", .outline)] {
                    let doc = PDFDocument(url: output.appendingPathComponent(file))!
                    let button = doc.page(at: 0)!.annotations.first { $0.fieldName == "Push" }!
                    precondition(button.value(forAnnotationKey: .highlightingMode) as? PDFAnnotationHighlightingMode == mode)
                }
                return
            }
            try! checkWidgetAppearance(output)
            return
        }
        if args.contains("--file-actions") {
            try! checkFileActions(output, verify: args.contains("--verify"))
            return
        }
        #if !REFERENCE_PDFKIT
        if args.contains("--reset-form") {
            try! checkResetForm(output)
            return
        }
        #endif
        if args.contains("--selection-units") {
            checkSelectionUnits()
            return
        }
        if args.contains("--selection-drawing") {
            checkSelectionDrawing()
            return
        }
        if args.contains("--destinations") {
            checkDestinations(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--write-progress") {
            checkWriteNotifications(output)
            return
        }
        if args.contains("--subclass") {
            checkSubclassDrawing()
            return
        }
        if args.contains("--find") {
            await checkFind()
            return
        }
        if args.contains("--named") {
            checkNamedActions(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--document-copy") {
            await checkDocumentCopy(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--permissions") {
            checkPermissions(output)
            return
        }
        if args.contains("--write-options") {
            checkWriteOptions(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--hybrid") {
            try! checkHybrid(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--popup") {
            checkPopup(output, edit: args.contains("--edit"), verify: args.contains("--verify"))
            return
        }
        if args.contains("--stamp") {
            checkStamp(output, edit: args.contains("--edit"), verify: args.contains("--verify"))
            return
        }
        #if !REFERENCE_PDFKIT
        if args.contains("--xref") {
            let doc = PDFDocument(url: output)!
            let bytes = try! Data(contentsOf: output)
            doc.documentAttributes = ["Title": "Revised"]
            let saved = try! doc.serialized()
            precondition(saved.starts(with: bytes))
            let reopened = PDFDocument(data: saved)!
            precondition(reopened.documentAttributes?["Title"] as? String == "Revised")
            precondition(reopened.pageCount == doc.pageCount)
            try! saved.write(to: output)
            return
        }
        if args.contains("--xmp") {
            try! checkXMP(output)
            return
        }
        #endif
        if args.contains("--attributes") {
            checkAttributes(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--new") {
            checkNewDocument(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--insert") {
            checkPageInsertion(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--order") {
            checkPageOrder(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--boxes") {
            checkBoxes(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--rotation") {
            checkRotation(output, verify: args.contains("--verify"))
            return
        }
        if args.contains("--line") {
            checkLine(output, edit: args.contains("--edit"), verify: args.contains("--verify"))
            return
        }
        if args.contains("--forms") {
            checkForms(output, verify: args.contains("--verify"))
            return
        }
        let navigation = args.contains("--navigation")
        if args.contains("--verify") { verify(output, navigation: navigation); return }
        #if REFERENCE_PDFKIT || METAL_PDF_CLIENT
        checkAnnotationDrawing()
        #endif
        checkDrawing()
        checkKeyAccess()
        checkMarkup()
        let doc = PDFDocument(data: fixture())!
        precondition(doc.pageCount == 2 && !doc.isLocked && doc.allowsCopying)
        _ = NSApplication.shared
        for mode in [PDFPrintScalingMode.pageScaleNone, .pageScaleToFit, .pageScaleDownToFit] {
            precondition(doc.printOperation(for: NSPrintInfo(dictionary: [:]), scalingMode: mode, autoRotate: true) != nil)
        }
        let first = doc.page(at: 0)!, last = doc.page(at: 1)!
        precondition(first.attributedString?.string == first.string)
        precondition(first.document === doc && first === doc.page(at: 0))
        precondition(doc.index(for: first) == 0 && doc.index(for: last) == 1)
        precondition(first.rotation == 90 && first.bounds(for: .cropBox) == CGRect(x: 10, y: 15, width: 180, height: 115))
        let matches = doc.findString("ALPHA", withOptions: [.caseInsensitive])
        precondition(matches.count == 1)
        let hit = matches[0]
        let range = hit.range(at: 0, on: first)
        precondition(hit.string == "Alpha" && range == NSRange(location: 0, length: 5))
        precondition(hit.numberOfTextRanges(on: first) == 1 && hit.pages.first === first)
        let group = PDFSelection(document: doc)
        precondition(group.string == nil && group.pages.isEmpty)
        group.add([last.selection(for: NSRange(1..<4))!, first.selection(for: NSRange(0..<3))!,
                   first.selection(for: NSRange(2..<5))!])
        precondition(group.pages == [first, last] && group.string == "Alpha\nelt")
        precondition(group.numberOfTextRanges(on: first) == 1 && group.range(at: 0, on: first) == range)
        precondition(group.attributedString?.string == "Alpha\u{0C}elt")
        group.color = .yellow
        let copy = group.copy() as! PDFSelection
        precondition(copy.color == group.color)
        copy.extend(atEnd: -1)
        precondition(copy.string == "Alpha\nel" && group.string == "Alpha\nelt")
        let disjoint = PDFSelection(document: doc)
        disjoint.add(first.selection(for: NSRange(0..<2))!)
        disjoint.add(first.selection(for: NSRange(4..<5))!)
        precondition(disjoint.numberOfTextRanges(on: first) == 2 && disjoint.string == "Ala")
        let joined = last.selection(for: NSRange(0..<3))!
        joined.extend(atStart: 2)
        joined.extend(atEnd: 2)
        precondition(joined.string == "ma\nDelta")
        let line = first.selection(for: NSRange(1..<3))!
        line.extendForLineBoundaries()
        precondition(line.string == "Alpha beta")
        #if !REFERENCE_PDFKIT
        checkTaggedSelection()
        try! checkKeyRoundTrip(in: output.deletingLastPathComponent())
        try! checkMarkupHits()
        try! checkAppearances(in: output.deletingLastPathComponent())
        try! checkPens(in: output.deletingLastPathComponent())
        try! checkRedactionSnapshots(in: output.deletingLastPathComponent())
        try! checkPendingRedactions(in: output.deletingLastPathComponent())
        try! checkWaves(in: output.deletingLastPathComponent())
        try! checkStampContent(in: output.deletingLastPathComponent())
        try! checkShapeProperties(in: output.deletingLastPathComponent())
        try! checkCallout(in: output.deletingLastPathComponent())
        #endif
        let entire = doc.selectionForEntireDocument!
        precondition(entire.pages == [first, last] && entire.string == "Alpha beta\nGamma\nDelta")
        let next = doc.findString("Delta", fromSelection: hit, withOptions: [])!
        precondition(next.pages.first === last && next.string == "Delta")
        precondition(doc.findString("Alpha", fromSelection: next, withOptions: [.backwards])?.string == "Alpha")
        precondition(doc.findString("Alpha", fromSelection: hit, withOptions: []) == nil)
        let bounds = hit.bounds(for: first)
        precondition(abs(bounds.minX - 30) < 1 && bounds.contains(CGPoint(x: 44, y: 93)))
        let box = first.characterBounds(at: 1)
        let point = CGPoint(x: box.midX, y: box.midY)
        precondition(first.characterIndex(at: point) == 1)
        precondition(first.selectionForWord(at: point)?.string == "Alpha")
        precondition(first.selectionForLine(at: point)?.string?.contains("Alpha beta") == true)
        precondition(first.selection(for: range)?.string == hit.string)
        let full = first.selection(for: first.bounds(for: .cropBox))!
        precondition(full.selectionsByLine().count == 2)
        let across = doc.selection(from: first, atCharacterIndex: 0, to: last, atCharacterIndex: 4)!
        precondition(across.pages.count == 2 && across.string?.contains("Delta") == true)
        let mark = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        mark.color = .yellow
        mark.contents = "Review 复核"
        let clean = pixels(first)
        first.addAnnotation(mark)
        precondition(pixels(first) != clean)
        first.displaysAnnotations = false
        precondition(pixels(first) == clean)
        first.displaysAnnotations = true
        precondition(first.annotations.contains { $0 === mark })
        if navigation {
            let root = PDFOutline()
            let chapter = PDFOutline()
            chapter.label = "Chapter"
            chapter.destination = PDFDestination(page: first, at: CGPoint(x: 30, y: 90))
            root.insertChild(chapter, at: 0)
            let child = PDFOutline()
            child.label = "Section"
            child.action = PDFActionGoTo(destination: PDFDestination(page: last, at: CGPoint(x: 36, y: 80)))
            chapter.insertChild(child, at: 0)
            doc.outlineRoot = root
            let web = PDFAnnotation(bounds: CGRect(x: 20, y: 30, width: 40, height: 12), forType: .link, withProperties: nil)
            web.action = PDFActionURL(url: URL(string: "https://example.org/")!)
            web.contents = "外部资料"
            web.color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
            last.addAnnotation(web)
            let back = PDFAnnotation(bounds: CGRect(x: 20, y: 55, width: 40, height: 12), forType: .link, withProperties: nil)
            back.destination = PDFDestination(page: first, at: CGPoint(x: 30, y: 90))
            last.addAnnotation(back)
            let drawing = PDFAnnotation(bounds: CGRect(x: 75, y: 35, width: 60, height: 42),
                                        forType: .ink, withProperties: nil)
            drawing.contents = "手写笔迹"
            drawing.color = .blue
            let border = PDFBorder()
            border.lineWidth = 2.5
            border.style = .dashed
            border.dashPattern = [5, 3]
            drawing.border = border
            let firstStroke = NSBezierPath()
            firstStroke.move(to: CGPoint(x: 3, y: 4))
            firstStroke.line(to: CGPoint(x: 23, y: 12))
            let secondStroke = NSBezierPath()
            secondStroke.move(to: CGPoint(x: 5, y: 21))
            secondStroke.curve(to: CGPoint(x: 48, y: 20), controlPoint1: CGPoint(x: 13, y: 39),
                               controlPoint2: CGPoint(x: 35, y: 3))
            drawing.add(secondStroke)
            drawing.remove(secondStroke)
            drawing.add(firstStroke)
            drawing.add(secondStroke)
            last.addAnnotation(drawing)
            let shape = PDFAnnotation(bounds: CGRect(x: 143, y: 30, width: 40, height: 30),
                                      forType: .square, withProperties: nil)
            shape.interiorColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
            shape.color = .blue
            last.addAnnotation(shape)
        }
        precondition(doc.write(to: output))
        verify(output, navigation: navigation)
        print(doc.pageCount, first.rotation, range.location, range.length, hit.string!, full.selectionsByLine().count,
              across.pages.count, mark.contents!)
    }
}
