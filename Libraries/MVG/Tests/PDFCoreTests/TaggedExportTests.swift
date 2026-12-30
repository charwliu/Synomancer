import CoreGraphics
import XCTest
@testable @_spi(PDFRendering) import PDFCore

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
        let catalog = try XCTUnwrap(book.oracleDocument?.catalog)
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
            let page = try XCTUnwrap(book.oracleDocument?.page(at: i + 1)?.dictionary)
            XCTAssertEqual(try integer(page, "StructParents"), 8 + i + i / 2)
            let text = try reader.text(i + 1)
            XCTAssertEqual(text.taggedRuns?.count, 1)
            XCTAssertTrue(text.text.contains(i % 2 == 0 ? "Body" : "Discard"))
            if i % 2 == 0 {
                var parent: CGPDFDictionaryRef?
                XCTAssertTrue(CGPDFArrayGetDictionary(i == 0 ? second : third, i == 0 ? 1 : 5, &parent))
                XCTAssertEqual(dict(try XCTUnwrap(parent), "Pg"), page)
                XCTAssertEqual(PDFCoreTests.name(try XCTUnwrap(parent), "C"), i == 0 ? "Body" : "ImportedClass0")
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
            let mark = try XCTUnwrap(dict(XCTUnwrap(book.oracleDocument?.catalog), "MarkInfo"))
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
            let catalog = try XCTUnwrap(doc.oracleDocument?.catalog)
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
                "<< /Type /StructTreeRoot /K 13 0 R /IDTree << /Names [(para) 14 0 R] >> /ParentTree << /Nums [4 [14 0 R] 5 [14 0 R] 6 14 0 R] >> >>",
                "<< /Type /StructElem /S /Document /P 12 0 R /K 14 0 R >>",
                """
                << /Type /StructElem /S /P /ID (para) /P 13 0 R /Pg 3 0 R /K [0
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
        let catalog = try XCTUnwrap(book.oracleDocument?.catalog)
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
        let index = try XCTUnwrap(dict(root, "IDTree"))
        let names = try XCTUnwrap(list(index, "Names"))
        XCTAssertEqual(CGPDFArrayGetCount(names), 4)
        XCTAssertEqual(try element(names, 1), leaf)
        XCTAssertEqual(PDFCoreTests.string(leaf, "ID"), "Synomancer-Struct-0")
        XCTAssertEqual(PDFCoreTests.string(try element(names, 3), "ID"), "para")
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

extension TaggedExportTests {
    private func roleBook(_ role: String, _ map: String) -> Data {
        fixture("""
            /P << /MCID 0 >> BDC BT /F 8 Tf 12 58 Td (First) Tj ET EMC
            /P << /MCID 1 >> BDC BT /F 8 Tf 12 28 Td (Last) Tj ET EMC
            """, annotation: "/StructParents 0 /Annots [<< /Subtype /Link /Rect [0 0 10 10] /A << /S /URI /URI (https://example.org) >> >>]",
            catalog: "/StructTreeRoot 10 0 R", baseFont: "Helvetica", extraObjects: [
                "<< /Type /StructTreeRoot /K 11 0 R /ParentTree << /Nums [0 [12 0 R 12 0 R]] >> /RoleMap << \(map) >> >>",
                "<< /Type /StructElem /S /Document /P 10 0 R /K 12 0 R >>",
                "<< /S /\(role) /P 11 0 R /Pg 3 0 R /K [0 1] >>"
            ])
    }

    func testRoleConflictsKeepParagraphsAndActionTypes() throws {
        let first = roleBook("URI", "/URI /Span /ImportedRole0 /P")
        let second = roleBook("URI", "/URI /Alias /Alias /H1")
        let a = try PDFReadingSnapshot(data: first).text(1)
        let b = try PDFReadingSnapshot(data: second).text(1)
        XCTAssertEqual(Set(try XCTUnwrap(a.taggedRuns).map(\.paragraph)).count, 2)
        XCTAssertEqual(Set(try XCTUnwrap(b.taggedRuns).map(\.paragraph)).count, 1)
        let merged = try PDFEditingDocument.inserting(second, into: first, after: 1)
        let snapshot = try PDFReadingSnapshot(data: merged)
        for page in 1...2 {
            let runs = try XCTUnwrap(snapshot.text(page).taggedRuns)
            XCTAssertEqual(Set(runs.map(\.paragraph)).count, page == 1 ? 2 : 1)
        }
        let document = try XCTUnwrap(PDFDocument(data: merged))
        defer { withExtendedLifetime(document) {} }
        let page = try XCTUnwrap(document.oracleDocument?.page(at: 2)?.dictionary)
        let annots = try XCTUnwrap(list(page, "Annots"))
        var link: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(annots, 0, &link))
        let action = try XCTUnwrap(dict(XCTUnwrap(link), "A"))
        XCTAssertEqual(PDFCoreTests.name(action, "S"), "URI")
        let cyclic = roleBook("URI", "/URI /Alias /Alias /URI")
        XCTAssertNil(try PDFReadingSnapshot(data: cyclic).text(1).taggedRuns)
        XCTAssertThrowsError(try PDFEditingDocument.inserting(cyclic, into: first, after: 1))
    }

    func testResidentAliasCannotCaptureImportedTerminalRole() throws {
        let host = roleBook("Art", "/Art /P")
        let other = roleBook("Article", "/Article /Art")
        let direct = roleBook("Art", "")
        for (left, right, expected) in [(host, other, [1, 2]), (other, host, [2, 1]),
                                        (host, direct, [1, 2]), (direct, host, [2, 1])] {
            let merged = try PDFEditingDocument.inserting(right, into: left, after: 1)
            let reader = try PDFReadingSnapshot(data: merged)
            for index in 0..<2 {
                let runs = try XCTUnwrap(reader.text(index + 1).taggedRuns)
                XCTAssertEqual(Set(runs.map(\.paragraph)).count, expected[index])
            }
        }
    }
}

extension TaggedExportTests {
    private func tableBook(_ id: String) -> Data {
        fixture("""
            /TH << /MCID 0 >> BDC BT /F 8 Tf 12 58 Td (Head) Tj ET EMC
            /TD << /MCID 1 >> BDC BT /F 8 Tf 12 28 Td (Cell) Tj ET EMC
            """, annotation: "/StructParents 0", catalog: "/StructTreeRoot 10 0 R", baseFont: "Helvetica",
            extraObjects: [
                """
                << /Type /StructTreeRoot /K [11 0 R 12 0 R] /ParentTree << /Nums [0 [11 0 R 12 0 R]] >>
                   /IDTree << /Names [\(id) 11 0 R] >> >>
                """,
                "<< /Type /StructElem /S /TH /Pg 3 0 R /P 10 0 R /ID \(id) /K 0 >>",
                "<< /Type /StructElem /S /TD /Pg 3 0 R /P 10 0 R /K 1 /A << /O /Table /Headers [(head)] >> >>"
            ])
    }

    func testTableHeaderIDsSurviveMergeAndSubsetExport() throws {
        let merged = try PDFEditingDocument.merging([("First", tableBook("(head)")), ("Second", tableBook("<68656164>"))])
        for (data, expected) in [(merged, ["head", "Synomancer-Struct-0"]),
                                 (try PDFEditingDocument.exportPages([2], from: merged), ["Synomancer-Struct-0"])] {
            let book = try XCTUnwrap(PDFDocument(data: data))
            defer { withExtendedLifetime(book) {} }
            let root = try XCTUnwrap(dict(XCTUnwrap(book.oracleDocument?.catalog), "StructTreeRoot"))
            let names = try XCTUnwrap(list(XCTUnwrap(dict(root, "IDTree")), "Names"))
            let kids = try XCTUnwrap(list(root, "K"))
            XCTAssertEqual(CGPDFArrayGetCount(names), expected.count * 2)
            func text(_ array: CGPDFArrayRef, _ index: Int) throws -> String {
                var value: CGPDFStringRef?
                XCTAssertTrue(CGPDFArrayGetString(array, index, &value))
                return try XCTUnwrap(CGPDFStringCopyTextString(XCTUnwrap(value))) as String
            }
            for (i, id) in expected.enumerated() {
                var header: CGPDFDictionaryRef?, cell: CGPDFDictionaryRef?, indexed: CGPDFDictionaryRef?
                XCTAssertTrue(CGPDFArrayGetDictionary(kids, 2 * i, &header))
                XCTAssertTrue(CGPDFArrayGetDictionary(kids, 2 * i + 1, &cell))
                let key = (expected.count - i - 1) * 2
                XCTAssertEqual(try text(names, key), id)
                XCTAssertTrue(CGPDFArrayGetDictionary(names, key + 1, &indexed))
                XCTAssertEqual(header, indexed)
                XCTAssertEqual(PDFCoreTests.string(try XCTUnwrap(header), "ID"), id)
                let attributes = try XCTUnwrap(dict(XCTUnwrap(cell), "A"))
                XCTAssertEqual(try text(XCTUnwrap(list(attributes, "Headers")), 0), id)
            }
        }
    }
}

extension TaggedExportTests {
    func testWholeElementNarrationAcrossInsertionAndPartialExport() throws {
        let host = fixture("/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Left) Tj ET EMC",
            annotation: "/StructParents 4",
            second: "/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Right) Tj ET EMC",
            secondAnnotation: "/StructParents 5", catalog: "/StructTreeRoot 12 0 R", baseFont: "Helvetica",
            extraObjects: [
                "<< /Type /StructTreeRoot /K 13 0 R /ParentTree << /Nums [4 [14 0 R] 5 [14 0 R]] >> >>",
                "<< /Type /StructElem /S /Document /P 12 0 R /K 14 0 R /ActualText (Whole description) /Alt (Ignored) >>",
                """
                << /Type /StructElem /S /P /P 13 0 R /Pg 3 0 R /K [0
                   << /Type /MCR /Pg 10 0 R /MCID 0 >>] >>
                """
            ])
        let inserted = fixture("/P << /MCID 0 >> BDC BT /F 8 Tf 12 35 Td (Middle) Tj ET EMC",
            annotation: "/StructParents 4", catalog: "/StructTreeRoot 10 0 R", baseFont: "Helvetica",
            extraObjects: [
                "<< /Type /StructTreeRoot /K 11 0 R /ParentTree << /Nums [4 [11 0 R]] >> >>",
                "<< /Type /StructElem /S /P /P 10 0 R /Pg 3 0 R /K 0 /Alt (Middle description) >>"
            ])
        let bytes = try PDFEditingDocument.inserting(inserted, into: host, after: 1)
        let reader = try PDFReadingSnapshot(data: bytes)
        var groups = [Int]()
        for (index, word) in ["Left", "Middle", "Right"].enumerated() {
            let page = try reader.text(index + 1)
            XCTAssertTrue(page.text.contains(word))
            let alt = try XCTUnwrap(page.taggedRuns?.first?.alternative)
            XCTAssertEqual(alt.text, index == 1 ? "Middle description" : "Whole description")
            groups.append(alt.group)
        }
        XCTAssertEqual(groups[0], groups[2])
        XCTAssertNotEqual(groups[0], groups[1])
        let partial = try PDFEditingDocument.exportPages([3], from: bytes)
        let tail = try PDFReadingSnapshot(data: partial).text(1)
        XCTAssertTrue(tail.text.contains("Right"))
        XCTAssertNil(try XCTUnwrap(tail.taggedRuns?.first).alternative)
        XCTAssertNil(partial.range(of: Data("Whole description".utf8)))
        let full = try PDFEditingDocument.exportPages([1, 3], from: bytes)
        XCTAssertEqual(try PDFReadingSnapshot(data: full).text(2).taggedRuns?.first?.alternative?.text, "Whole description")
        if let path = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try bytes.write(to: URL(fileURLWithPath: path).appendingPathComponent("tagged-description.pdf"))
        }
    }
}

extension TaggedExportTests {
    func testNarrateOnlyVisibleTaggedImagesWithoutChangingPageText() throws {
        let image = """
        /Figure << /MCID 0 >> BDC q 16 25 12 9 re W n 35 0 0 22 12 20 cm /Im Do Q EMC
        /Figure << /MCID 1 >> BDC q 12 0 0 8 100 100 cm /Im Do Q EMC
        /Artifact BMC /Figure << /MCID 2 >> BDC q 12 0 0 8 14 20 cm /Im Do Q EMC EMC
        """
        let mixed = """
        /P << /MCID 0 >> BDC BT /F 8 Tf 12 56 Td (Body) Tj ET EMC
        /Figure << /MCID 1 >> BDC q 2 0 0 2 8 8 cm /Fm Do Q EMC
        /Figure << /MCID 2 >> BDC q 12 0 0 8 45 20 cm BI /W 1 /H 1 /BPC 8 /CS /G ID A EI Q EMC
        """
        let data = fixture(image, form: "q 15 0 0 15 0 0 cm /Im Do Q", annotation: "/StructParents 0",
            second: mixed, secondAnnotation: "/StructParents 1", catalog: "/StructTreeRoot 12 0 R",
            baseFont: "Helvetica", extraObjects: [
                """
                << /Type /StructTreeRoot /K [13 0 R 14 0 R 15 0 R 17 0 R 16 0 R 18 0 R]
                   /ParentTree << /Nums [0 [13 0 R 14 0 R 15 0 R] 1 [16 0 R 17 0 R 18 0 R]] >> >>
                """,
                "<< /S /Figure /P 12 0 R /Pg 3 0 R /K 0 /Alt (Clipped image) >>",
                "<< /S /Figure /P 12 0 R /Pg 3 0 R /K 1 /Alt (Outside crop) >>",
                "<< /S /Figure /P 12 0 R /Pg 3 0 R /K 2 /Alt (Decoration) >>",
                "<< /S /P /P 12 0 R /Pg 10 0 R /K 0 >>",
                "<< /S /Figure /P 12 0 R /Pg 10 0 R /K 1 /Alt (Nested image) >>",
                "<< /S /Figure /P 12 0 R /Pg 10 0 R /K 2 /Alt (Inline image) >>"
            ])
        let reader = try PDFReadingSnapshot(data: data)
        let photo = try reader.text(1)
        XCTAssertTrue(photo.text.isEmpty && photo.clusters.isEmpty)
        XCTAssertNil(photo.taggedRuns)
        let spoken = try XCTUnwrap(photo.narrationRuns)
        XCTAssertEqual(spoken.compactMap { $0.alternative?.text }, ["Clipped image"])
        XCTAssertEqual(spoken.first?.imageBounds, CGRect(x: 8, y: 36, width: 12, height: 9))
        let page = try reader.text(2)
        XCTAssertEqual(page.text, "Body")
        XCTAssertEqual(page.taggedRuns?.count, 1)
        let runs = try XCTUnwrap(page.narrationRuns)
        XCTAssertEqual(runs.map { $0.alternative?.text }, ["Nested image", nil, "Inline image"])
        XCTAssertEqual(runs.first?.imageBounds, CGRect(x: 24, y: 32, width: 20, height: 20))
        let saved = try PDFEditingDocument.exportPages([2], from: data)
        let reopened = try PDFReadingSnapshot(data: saved).text(1)
        XCTAssertEqual(reopened.narrationRuns?.map(\.imageBounds), runs.map(\.imageBounds))
        if let path = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("tagged-images.pdf"))
        }
    }
}
