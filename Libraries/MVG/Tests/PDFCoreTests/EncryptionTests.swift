import Foundation
import CoreGraphics
import PDFCore
import XCTest

final class EncryptionTests: XCTestCase {
    private let options: [PDFDocumentWriteOption: Any] = [
        .userPasswordOption: "读者", .ownerPasswordOption: "所有者",
        .accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue)
    ]

    @MainActor func testOwnerEditAndReopenPreservesProtection() throws {
        let original = fixture("0 0 12 8 re f % PRIVATE_STREAM",
            annotation: "/Annots [<< /Subtype /Text /Rect [12 18 30 35] /Contents (PRIVATE_OLD) >>]")
        let document = try XCTUnwrap(PDFDocument(data: original))
        let note = try XCTUnwrap(document.page(at: 0)?.annotations.first)
        note.contents = "PRIVATE_NEW"
        let sealed = try XCTUnwrap(document.dataRepresentation(options: options))
        XCTAssertFalse(document.isEncrypted)
        XCTAssertNotEqual(sealed, document.dataRepresentation(options: options))
        for secret in ["PRIVATE_OLD", "PRIVATE_NEW", "PRIVATE_STREAM", "读者", "所有者", "/Prev "] {
            XCTAssertNil(sealed.range(of: Data(secret.utf8)))
        }

        let user = try XCTUnwrap(PDFDocument(data: sealed))
        XCTAssertTrue(user.isEncrypted && user.isLocked)
        XCTAssertFalse(user.unlock(withPassword: "incorrect"))
        XCTAssertTrue(user.isLocked)
        XCTAssertTrue(user.unlock(withPassword: "读者"))
        XCTAssertEqual(user.permissionsStatus, .user)
        XCTAssertTrue(user.allowsPrinting)
        XCTAssertFalse(user.allowsCopying)
        XCTAssertFalse(user.allowsDocumentChanges)
        XCTAssertEqual(user.dataRepresentation(), sealed)
        XCTAssertNil(user.dataRepresentation(options: options))
        let page = try XCTUnwrap(user.page(at: 0))
        let loaded = try XCTUnwrap(page.annotations.first)
        XCTAssertEqual(loaded.contents, "PRIVATE_NEW")
        XCTAssertTrue(user.unlock(withPassword: "所有者"))
        XCTAssertEqual(user.permissionsStatus, .owner)
        XCTAssertTrue(user.allowsDocumentChanges && user.allowsCopying)
        XCTAssertTrue(user.page(at: 0) === page && page.annotations.first === loaded)
        loaded.contents = "Owner revision"
        try page.setRotation(90)
        let copy = try XCTUnwrap(user.copy() as? PDFDocument)
        for data in try [user.serialized(), XCTUnwrap(user.dataRepresentation()), copy.serialized()] {
            let check = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertTrue(check.isEncrypted && check.isLocked)
            XCTAssertTrue(check.unlock(withPassword: "读者"))
            XCTAssertFalse(check.allowsCopying)
            XCTAssertEqual(check.page(at: 0)?.rotation, 90)
            XCTAssertEqual(check.page(at: 0)?.annotations.first?.contents, "Owner revision")
            XCTAssertTrue(check.unlock(withPassword: "所有者"))
            XCTAssertEqual(check.permissionsStatus, .owner)
        }
        let permissionChange: [PDFDocumentWriteOption: Any] = [.accessPermissionsOption: PDFAccessPermissions.allowsContentCopying]
        let changed = try XCTUnwrap(PDFDocument(data: XCTUnwrap(user.dataRepresentation(options: permissionChange))))
        XCTAssertTrue(changed.unlock(withPassword: "读者"))
        XCTAssertTrue(changed.allowsCopying)
        XCTAssertFalse(changed.allowsPrinting)
        XCTAssertTrue(changed.unlock(withPassword: "所有者"))
        XCTAssertEqual(changed.permissionsStatus, .owner)
        XCTAssertNil(user.dataRepresentation(options: [PDFDocumentWriteOption.ownerPasswordOption: "incomplete"]))
        let replacement: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: "new-owner", .userPasswordOption: "new-user"]
        let renewed = try XCTUnwrap(PDFDocument(data: XCTUnwrap(user.dataRepresentation(options: replacement))))
        XCTAssertFalse(renewed.unlock(withPassword: "读者"))
        XCTAssertFalse(renewed.unlock(withPassword: "所有者"))
        XCTAssertTrue(renewed.unlock(withPassword: "new-user"))
        XCTAssertEqual(renewed.permissionsStatus, .user)
        XCTAssertFalse(renewed.allowsCopying)
        XCTAssertTrue(renewed.unlock(withPassword: "new-owner"))
        XCTAssertEqual(renewed.permissionsStatus, .owner)
    }

    @MainActor func testIndividualPermissionsInStandardDictionary() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let masks: [(Any, Int)] = [
            (CGPDFAccessPermissions.allowsLowQualityPrinting, 4),
            (PDFAccessPermissions.allowsHighQualityPrinting, 2052),
            (PDFAccessPermissions.allowsDocumentChanges, 8),
            (PDFAccessPermissions.allowsDocumentAssembly, 1024),
            (PDFAccessPermissions.allowsContentCopying, 16),
            (PDFAccessPermissions.allowsContentAccessibility, 512),
            (PDFAccessPermissions.allowsCommenting, 32),
            (PDFAccessPermissions.allowsFormFieldEntry, 256)
        ]
        for (mask, grants) in masks {
            let options: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: "owner", .accessPermissionsOption: mask]
            let bytes = try XCTUnwrap(doc.dataRepresentation(options: options))
            XCTAssertNotNil(bytes.range(of: Data("/P \(-3904 | grants) /EncryptMetadata".utf8)))
            let reopened = try XCTUnwrap(PDFDocument(data: bytes))
            XCTAssertTrue(reopened.unlock(withPassword: "owner"))
            XCTAssertEqual(reopened.permissionsStatus, .owner)
        }
    }

    @MainActor func testSinglePasswordsAndProtectedBurnIn() throws {
        let doc = PDFDocument()
        doc.insert(PDFPage(), at: 0)
        let page = try XCTUnwrap(doc.page(at: 0))
        page.addAnnotation(PDFAnnotation(bounds: CGRect(x: 20, y: 30, width: 24, height: 22), forType: .square))
        let owner: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: "owner", .accessPermissionsOption: 0]
        let restricted = try XCTUnwrap(PDFDocument(data: XCTUnwrap(doc.dataRepresentation(options: owner))))
        XCTAssertTrue(restricted.isEncrypted && !restricted.isLocked)
        XCTAssertFalse(restricted.allowsPrinting || restricted.allowsCopying)
        XCTAssertFalse(restricted.unlock(withPassword: "incorrect"))
        XCTAssertEqual(restricted.pageCount, 1)
        XCTAssertTrue(restricted.unlock(withPassword: "owner"))
        XCTAssertEqual(restricted.permissionsStatus, .owner)
        let flat = try XCTUnwrap(doc.dataRepresentation(options: [
            "PDFDocumentUserPasswordOption": "viewer", "PDFDocumentBurnInAnnotationsOption": true
        ]))
        let result = try XCTUnwrap(PDFDocument(data: flat))
        XCTAssertTrue(result.isLocked && result.unlock(withPassword: "viewer"))
        XCTAssertEqual(result.permissionsStatus, .user)
        XCTAssertTrue(result.page(at: 0)?.annotations.isEmpty == true)
        XCTAssertEqual(page.annotations.count, 1)
    }

    @MainActor func testInvalidSecurityOptionsLeaveDestinationUntouched() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = fixture("")
        try original.write(to: file)
        let doc = try XCTUnwrap(PDFDocument(data: original))
        let invalid: [[PDFDocumentWriteOption: Any]] = [
            [.ownerPasswordOption: ""], [.userPasswordOption: ""], [.userPasswordOption: 123],
            [.userPasswordOption: "same", .ownerPasswordOption: "same"],
            [.ownerPasswordOption: "x", .accessPermissionsOption: -1],
            [.ownerPasswordOption: "x", .accessPermissionsOption: 256],
            [.ownerPasswordOption: "x", .accessPermissionsOption: true],
            [.ownerPasswordOption: "x", .accessPermissionsOption: 1.5],
            [.ownerPasswordOption: "ab\0c"], [.accessPermissionsOption: 0],
            [.userPasswordOption: String(repeating: "a", count: 128)]
        ]
        for option in invalid {
            XCTAssertFalse(doc.write(to: file, withOptions: option))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        XCTAssertNil(doc.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "one", "PDFDocumentUserPasswordOption": "two"
        ]))
        XCTAssertTrue(doc.write(toFile: file.path, withOptions: options))
        XCTAssertTrue(PDFDocument(url: file)?.isLocked == true)
    }
}
