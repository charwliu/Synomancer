import CoreGraphics
import Foundation
import PDFCore
import Security

@main struct PDFRecipientCheck {
    static func attachment(_ doc: PDFDocument) -> Data? {
        var names: CGPDFDictionaryRef?, files: CGPDFDictionaryRef?, spec: CGPDFDictionaryRef?
        var entries: CGPDFArrayRef?, ef: CGPDFDictionaryRef?, stream: CGPDFStreamRef?
        guard let root = doc.documentRef?.catalog, CGPDFDictionaryGetDictionary(root, "Names", &names),
              CGPDFDictionaryGetDictionary(names!, "EmbeddedFiles", &files),
              CGPDFDictionaryGetArray(files!, "Names", &entries),
              CGPDFArrayGetDictionary(entries!, 1, &spec),
              CGPDFDictionaryGetDictionary(spec!, "EF", &ef),
              CGPDFDictionaryGetStream(ef!, "F", &stream) else { return nil }
        var format = CGPDFDataFormat.raw
        return CGPDFStreamCopyData(stream!, &format) as Data?
    }

    @MainActor static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        func read(_ name: String) throws -> Data { try Data(contentsOf: dir.appendingPathComponent(name)) }
        func credential(_ name: String) throws -> (SecCertificate, SecKey) {
            let cert = SecCertificateCreateWithData(nil, try read(name + ".cer") as CFData)!
            let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
            let key = SecKeyCreateWithData(try read(name + ".der") as CFData, attrs as CFDictionary, nil)!
            return (cert, key)
        }
        let a = try credential("a"), b = try credential("b"), outsider = try credential("c")
        let original = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        for name in CommandLine.arguments.dropFirst(3) {
            let input = try read(name + ".pdf")
            let doc = PDFDocument(data: input)!
            let password = name == "pw" || name == "pw4"
            let embedded = name == "ef" || password || name == "damaged"
            precondition(doc.isEncrypted && doc.isLocked != embedded && doc.areEmbeddedFilesLocked == embedded)
            precondition(!doc.unlock(withPassword: "wrong"))
            precondition(!doc.unlock(withCertificate: outsider.0, privateKey: outsider.1))
            precondition(!doc.unlock(withCertificate: a.0, privateKey: b.1))
            precondition(doc.dataRepresentation() == input)
            let preview = doc.page(at: 0)
            if embedded {
                precondition(preview?.string?.isEmpty == false && !doc.allowsDocumentChanges)
                precondition(attachment(doc)?.isEmpty != false)
            }
            if name == "damaged" {
                precondition(!doc.unlock(withPassword: "owner") && doc.areEmbeddedFilesLocked)
                precondition(doc.dataRepresentation() == input && doc.page(at: 0) === preview)
                print("Verified damaged attachment rejected without replacing preview")
                continue
            }
            if password {
                precondition(doc.unlock(withPassword: "reader") && doc.permissionsStatus == .user)
                precondition(!doc.areEmbeddedFilesLocked && !doc.allowsDocumentChanges)
                precondition(attachment(doc) == original && doc.dataRepresentation() == input)
                precondition(doc.unlock(withPassword: "owner"))
            } else {
                precondition(doc.unlock(withIdentity: SecIdentityCreate(nil, a.0, a.1)!))
            }
            if name == "limited" {
                precondition(doc.permissionsStatus == .user && doc.pageCount > 0 && !doc.allowsCopying)
                precondition(!doc.allowsPrinting && !doc.allowsDocumentChanges && doc.page(at: 0)?.string == nil)
                let rotation = doc.page(at: 0)!.rotation
                doc.page(at: 0)!.rotation += 90
                precondition(doc.page(at: 0)!.rotation == rotation && doc.dataRepresentation() == input)
                precondition(doc.dataRepresentation(options: [PDFDocumentWriteOption.accessPermissionsOption: 255]) == nil)
                print("Verified restricted recipient remains read-only")
                continue
            }
            precondition(doc.permissionsStatus == .owner && !doc.areEmbeddedFilesLocked)
            let page = doc.page(at: 0)!
            if embedded { precondition(page === preview && attachment(doc) == original) }
            let annotation = PDFAnnotation(bounds: CGRect(x: 35, y: 35, width: 22, height: 22), forType: .text)
            annotation.contents = "Recipient edit"
            page.addAnnotation(annotation)
            precondition(page.annotations.contains { $0 === annotation })
            let target = dir.appendingPathComponent("out-\(name).pdf")
            precondition(doc.write(to: target))
            let saved = try Data(contentsOf: target)
            if password {
                let options: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "next-reader", .ownerPasswordOption: "next-owner"]
                let changed = PDFDocument(data: doc.dataRepresentation(options: options)!)!
                precondition(!changed.isLocked && changed.areEmbeddedFilesLocked)
                precondition(!changed.unlock(withPassword: "reader") && !changed.unlock(withPassword: "owner"))
                precondition(changed.unlock(withPassword: "next-reader") && attachment(changed) == original)
                precondition(changed.unlock(withPassword: "next-owner") && changed.permissionsStatus == .owner)
            } else {
                let options: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "reader", .ownerPasswordOption: "owner"]
                precondition(!doc.write(to: target, withOptions: options))
                let unchanged = try Data(contentsOf: target)
                precondition(unchanged == saved)
            }
            let copy = doc.copy() as! PDFDocument
            for data in try [saved, copy.serialized()] {
                let result = PDFDocument(data: data)!
                precondition(result.isEncrypted && result.isLocked != embedded)
                if password { precondition(result.unlock(withPassword: "owner")) }
                else { precondition(result.unlock(withCertificate: b.0, privateKey: b.1)) }
                precondition(result.page(at: 0)!.annotations.contains { $0.contents == "Recipient edit" })
                if embedded { precondition(attachment(result) == original) }
                precondition(result.pageCount == doc.pageCount)
                for index in 0..<doc.pageCount {
                    precondition(result.page(at: index)?.string == doc.page(at: index)?.string)
                }
            }
            print("Verified recipient edit", name, doc.pageCount)
        }
    }
}
