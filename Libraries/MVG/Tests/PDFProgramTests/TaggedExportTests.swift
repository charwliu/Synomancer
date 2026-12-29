import CoreGraphics
import XCTest
@testable import PDFCore

final class TaggedExportTests: XCTestCase {
    private func taggedBook() -> Data {
        let body = "/P << /MCID 2 >> BDC BT /F 8 Tf 12 35 Td (Body) Tj ET EMC"
        return fixture(body,
            annotation: "/StructParents 8 /Annots [16 0 R]",
            second: "/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Discard) Tj ET EMC",
            secondAnnotation: "/StructParents 9",
            catalog: "/StructTreeRoot 12 0 R /MarkInfo << /Marked true >>", baseFont: "Helvetica",
            extraObjects: [
                "<< /Type /StructTreeRoot /K 13 0 R /ParentTree 17 0 R /ParentTreeNextKey 11 /RoleMap << /P null /Body /P >> /ClassMap << /Body << /O /Layout /LineHeight 10 >> >> >>",
                "<< /Type /StructElem /S /Document /P 12 0 R /K [14 0 R 15 0 R] >>",
                "<< /Type /StructElem /S /P /C /Body /Pg 3 0 R /P 13 0 R /K [2 << /Type /OBJR /Obj 16 0 R >>] >>",
                "<< /Type /StructElem /S /P /C [/Body 0] /Pg 10 0 R /P 13 0 R /K 0 >>",
                "<< /Type /Annot /Subtype /Text /Rect [20 20 35 35] /StructParent 10 /Contents (Note) >>",
                "<< /Kids [18 0 R 19 0 R] >>",
                "<< /Limits [8 9] /Nums [8 [null null 14 0 R] 9 [15 0 R]] >>",
                "<< /Limits [10 10] /Nums [10 14 0 R] >>"
            ])
    }

    func testMergeTaggedBooksWithCollidingParentKeys() throws {
        let data = taggedBook()
        let merged = try PDFEditingDocument.merging([("One", data), ("Two", data)])
        let book = try XCTUnwrap(PDFDocument(data: merged))
        defer { withExtendedLifetime(book) {} }
        XCTAssertEqual(book.pageCount, 4)
        let catalog = try XCTUnwrap(book.documentRef?.catalog)
        let root = try XCTUnwrap(dict(catalog, "StructTreeRoot"))
        let parents = try XCTUnwrap(dict(root, "ParentTree"))
        let children = try XCTUnwrap(list(parents, "Kids"))
        XCTAssertEqual(CGPDFArrayGetCount(children), 3)
        func entries(_ index: Int) throws -> CGPDFArrayRef {
            var leaf: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(children, index, &leaf))
            return try XCTUnwrap(list(XCTUnwrap(leaf), "Nums"))
        }
        let first = try entries(0), second = try entries(1), third = try entries(2)
        XCTAssertEqual(try number(first, 0), 8)
        XCTAssertEqual(try number(first, 2), 9)
        XCTAssertEqual(try number(second, 0), 10)
        for i in 0..<3 { XCTAssertEqual(try number(third, 2 * i), Double(11 + i)) }
        let reader = try PDFReadingSnapshot(data: merged)
        for i in 0..<4 {
            let page = try XCTUnwrap(book.documentRef?.page(at: i + 1)?.dictionary)
            XCTAssertEqual(try integer(page, "StructParents"), 8 + i + i / 2)
            let text = try reader.text(i + 1)
            XCTAssertEqual(text.taggedRuns?.count, 1)
            XCTAssertTrue(text.text.contains(i % 2 == 0 ? "Body" : "Discard"))
            if i % 2 == 0 {
                var parent: CGPDFDictionaryRef?
                XCTAssertTrue(CGPDFArrayGetDictionary(i == 0 ? second : third, i == 0 ? 1 : 5, &parent))
                XCTAssertEqual(dict(try XCTUnwrap(parent), "Pg"), page)
                XCTAssertEqual(PDFCore.name(try XCTUnwrap(parent), "C"), i == 0 ? "Body" : "ImportedClass0")
                let annotation = try XCTUnwrap(list(page, "Annots"))
                var note: CGPDFDictionaryRef?
                XCTAssertTrue(CGPDFArrayGetDictionary(annotation, 0, &note))
                XCTAssertEqual(try integer(XCTUnwrap(note), "StructParent"), i == 0 ? 10 : 13)
                XCTAssertEqual(book.page(at: i)?.annotations.first?.contents, "Note")
            }
        }
        let again = try PDFEditingDocument.exportPages([3], from: merged)
        XCTAssertEqual(try PDFReadingSnapshot(data: again).text(1).taggedRuns?.count, 1)
    }

    func testPartiallyTaggedInsertions() throws {
        let plain = fixture("0 0 1 1 re f")
        let tagged = taggedBook()
        for (input, host, index) in [(tagged, plain, 2), (plain, tagged, 1)] {
            let bytes = try PDFEditingDocument.inserting(input, into: host, after: 1)
            let book = try XCTUnwrap(PDFDocument(data: bytes))
            defer { withExtendedLifetime(book) {} }
            XCTAssertEqual(book.pageCount, 3)
            let mark = try XCTUnwrap(dict(XCTUnwrap(book.documentRef?.catalog), "MarkInfo"))
            var marked: CGPDFBoolean = 1
            XCTAssertTrue(CGPDFDictionaryGetBoolean(mark, "Marked", &marked))
            XCTAssertEqual(marked, 0)
            XCTAssertEqual(try PDFReadingSnapshot(data: bytes).text(index).taggedRuns?.count, 1)
        }
    }

    func testPruneStructureAndRebuildParents() throws {
        let data = taggedBook()
        let book = try XCTUnwrap(PDFDocument(data: data))
        let first = try XCTUnwrap(book.page(at: 0))
        let single = try XCTUnwrap(first.dataRepresentation)
        XCTAssertEqual(book.pageCount, 2)
        let copy = PDFDocument()
        try copy.insertPage(first, at: 0)
        for bytes in [single, try copy.serialized()] {
            XCTAssertNil(bytes.range(of: Data("Discard".utf8)))
            let reader = try PDFReadingSnapshot(data: bytes)
            let text = try reader.text(1)
            XCTAssertTrue(text.text.contains("Body"))
            XCTAssertEqual(text.taggedRuns?.count, 1)
            let doc = try XCTUnwrap(PDFDocument(data: bytes))
            defer { withExtendedLifetime(doc) {} }
            XCTAssertEqual(doc.pageCount, 1)
            XCTAssertEqual(doc.page(at: 0)?.annotations.first?.contents, "Note")
            let catalog = try XCTUnwrap(doc.documentRef?.catalog)
            let root = try XCTUnwrap(dict(catalog, "StructTreeRoot"))
            let parents = try XCTUnwrap(dict(root, "ParentTree"))
            let entries = try XCTUnwrap(list(parents, "Nums"))
            XCTAssertEqual(CGPDFArrayGetCount(entries), 4)
            XCTAssertEqual(try number(entries, 0), 8)
            XCTAssertEqual(try number(entries, 2), 10)
            var slots: CGPDFArrayRef?
            XCTAssertTrue(CGPDFArrayGetArray(entries, 1, &slots))
            XCTAssertEqual(CGPDFArrayGetCount(try XCTUnwrap(slots)), 3)
            var mcid: CGPDFDictionaryRef?, annotation: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(try XCTUnwrap(slots), 2, &mcid))
            XCTAssertTrue(CGPDFArrayGetDictionary(entries, 3, &annotation))
            XCTAssertEqual(mcid, annotation)
        }
    }

    func testExportDetachesScriptLinkWithoutMutatingOriginal() throws {
        let source = fixture("", annotation: """
            /Annots [<< /Subtype /Link /Rect [12 15 30 20] /Border [0 0 0]
                /A << /S /JavaScript /JS (legacy-navigation) >> >>]
            """, second: "")
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let exported = try XCTUnwrap(doc.page(at: 0)?.dataRepresentation)
        XCTAssertNil(exported.range(of: Data("legacy-navigation".utf8)))
        XCTAssertEqual(PDFDocument(data: exported)?.page(at: 0)?.annotations.count, 1)
        XCTAssertEqual(doc.dataRepresentation(), source)
        XCTAssertThrowsError(try PDFEditingDocument.retaining(source, pages: [1]))
    }
}

extension TaggedExportTests {
    func testSplitParagraphAtPageInsertionAndRebuildBothParentDirections() throws {
        let original = fixture("/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Left) Tj ET EMC",
            annotation: "/StructParents 4",
            second: "/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Right) Tj ET EMC",
            secondAnnotation: "/StructParents 5 /Annots [15 0 R]",
            catalog: "/StructTreeRoot 12 0 R", baseFont: "Helvetica",
            extraObjects: [
                "<< /Type /StructTreeRoot /K 13 0 R /ParentTree << /Nums [4 [14 0 R] 5 [14 0 R] 6 14 0 R] >> >>",
                "<< /Type /StructElem /S /Document /P 12 0 R /K 14 0 R >>",
                """
                << /Type /StructElem /S /P /P 13 0 R /Pg 3 0 R /K [0
                   << /Type /MCR /Pg 10 0 R /MCID 0 >>
                   << /Type /OBJR /Pg 10 0 R /Obj 15 0 R >>] >>
                """,
                "<< /Type /Annot /Subtype /Text /Rect [20 20 35 35] /StructParent 6 /Contents (Tail) >>"
            ])
        let bytes = try PDFEditingDocument.inserting(taggedBook(), into: original, after: 1)
        let book = try XCTUnwrap(PDFDocument(data: bytes))
        defer { withExtendedLifetime(book) {} }
        let reader = try PDFReadingSnapshot(data: bytes)
        for (i, expected) in ["Left", "Body", "Discard", "Right"].enumerated() {
            let page = try reader.text(i + 1)
            XCTAssertTrue(page.text.contains(expected))
            XCTAssertEqual(page.taggedRuns?.count, 1)
        }
        XCTAssertEqual(book.page(at: 3)?.annotations.first?.contents, "Tail")
        let catalog = try XCTUnwrap(book.documentRef?.catalog)
        let root = try XCTUnwrap(dict(catalog, "StructTreeRoot"))
        let kids = try XCTUnwrap(list(root, "K"))
        XCTAssertEqual(CGPDFArrayGetCount(kids), 3)
        func element(_ children: CGPDFArrayRef, _ i: Int) throws -> CGPDFDictionaryRef {
            var child: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(children, i, &child))
            return try XCTUnwrap(child)
        }
        let last = try element(kids, 2)
        XCTAssertEqual(dict(last, "P"), root)
        let leaf = try element(XCTUnwrap(list(last, "K")), 0)
        XCTAssertEqual(dict(leaf, "P"), last)
        let parents = try XCTUnwrap(dict(root, "ParentTree"))
        let entries = try XCTUnwrap(list(parents, "Nums"))
        var refs: CGPDFArrayRef?
        XCTAssertTrue(CGPDFArrayGetArray(entries, 3, &refs))
        XCTAssertEqual(try element(XCTUnwrap(refs), 0), leaf)
        XCTAssertEqual(try element(entries, 5), leaf)
        let restored = try PDFEditingDocument.exportPages([1, 4], from: bytes)
        XCTAssertTrue(try PDFReadingSnapshot(data: restored).text(2).text.contains("Right"))
    }
}
