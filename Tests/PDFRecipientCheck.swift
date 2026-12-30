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
            let ec = ["e", "f", "g"].contains(name)
            let attrs = [kSecAttrKeyType: ec ? kSecAttrKeyTypeECSECPrimeRandom : kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
            let key = SecKeyCreateWithData(try read(name + (ec ? ".raw" : ".der")) as CFData, attrs as CFDictionary, nil)!
            return (cert, key)
        }
        let a = try credential("a"), b = try credential("b"), outsider = try credential("c")
        let e = try credential("e"), f = try credential("f"), g = try credential("g")
        let both = [a, b].map { SecIdentityCreate(nil, $0.0, $0.1)! }
        for name in ["mac", "standardmac"] {
            for prefix in ["bad-", "tag-", "tail-"] {
                let bad = PDFDocument(data: try read(prefix + name + ".pdf"))!
                precondition(!bad.unlock(withIdentity: both[0]) && !bad.unlock(withPassword: "owner") && bad.isLocked)
            }
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        for name in CommandLine.arguments.dropFirst(3) {
            print("Checking", name)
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
            if name == "multi" {
                precondition(!doc.unlock(withIdentity: both[0]) && !doc.unlock(withIdentity: both[1]) && doc.isLocked)
                precondition(doc.unlock(withIdentities: both))
            } else if name.hasPrefix("book"), let index = Int(name.dropFirst(4)) {
                let pair = [e, f, g][index % 3]
                precondition(doc.unlock(withCertificate: pair.0, privateKey: pair.1))
            } else if name == "ec" {
                precondition(doc.unlock(withCertificate: e.0, privateKey: e.1))
            } else if name == "standardmac" {
                precondition(doc.unlock(withPassword: "reader") && doc.permissionsStatus == .user)
                precondition(doc.unlock(withPassword: "owner"))
            } else if password {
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
            if name == "standardmac" {
                let change: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "new", .ownerPasswordOption: "next"]
                let rotated = doc.dataRepresentation(options: change)!
                try rotated.write(to: dir.appendingPathComponent("out-rotated.pdf"))
                let reopened = PDFDocument(data: rotated)!
                precondition(!reopened.unlock(withPassword: "owner") && reopened.unlock(withPassword: "next"))
            }
            if name == "mac" {
                let plain = PDFDocument(data: original)!
                let mark = PDFAnnotation(bounds: annotation.bounds, forType: .text)
                mark.contents = "Recipient edit"
                plain.page(at: 0)!.addAnnotation(mark)
                let owner = PDFEncryptionRecipient(certificate: a.0)
                let extra = PDFEncryptionRecipient(certificate: e.0)
                let limited = PDFEncryptionRecipient(certificate: outsider.0, permissions: .init(rawValue: 0))
                let replace = PDFDocumentWriteOption.recipientsOption
                let add = PDFDocumentWriteOption.additionalRecipientsOption
                precondition(doc.dataRepresentation(options: [replace: [limited]]) == nil)
                precondition(doc.dataRepresentation(options: [add: [owner]]) == nil)
                precondition(doc.dataRepresentation(options: [replace: [owner, owner]]) == nil)
                let options: [PDFDocumentWriteOption: Any] = [
                    .userPasswordOption: "new", .ownerPasswordOption: "next", .requiresMACOption: true
                ]
                let passwordMAC = plain.dataRepresentation(options: options)!
                try passwordMAC.write(to: dir.appendingPathComponent("out-passwordmac.pdf"))
                let created = plain.dataRepresentation(options: [replace: [owner, extra]])!
                let added = doc.dataRepresentation(options: [add: [extra]])!
                let replaced = doc.dataRepresentation(options: [replace: [limited, PDFEncryptionRecipient(certificate: g.0)]])!
                for (label, data) in [("created", created), ("added", added), ("replaced", replaced)] {
                    try data.write(to: dir.appendingPathComponent("out-" + label + ".pdf"))
                }
                let changed = PDFDocument(data: replaced)!
                precondition(!changed.unlock(withIdentity: both[0]) && !changed.unlock(withIdentity: both[1]))
                precondition(changed.unlock(withCertificate: outsider.0, privateKey: outsider.1))
                precondition(!changed.allowsCopying && changed.permissionsStatus == .user)
                precondition(changed.unlock(withCertificate: g.0, privateKey: g.1))
                precondition(changed.permissionsStatus == .owner)
            }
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
            } else if name != "standardmac" {
                let options: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "reader", .ownerPasswordOption: "owner"]
                precondition(!doc.write(to: target, withOptions: options))
                let unchanged = try Data(contentsOf: target)
                precondition(unchanged == saved)
            }
            let copy = doc.copy() as! PDFDocument
            for data in try [saved, copy.serialized()] {
                let result = PDFDocument(data: data)!
                precondition(result.isEncrypted && result.isLocked != embedded)
                if name == "multi" { precondition(result.unlock(withIdentities: both)) }
                else if name == "ec" { precondition(result.unlock(withCertificate: f.0, privateKey: f.1)) }
                else if password || name == "standardmac" { precondition(result.unlock(withPassword: "owner")) }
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
