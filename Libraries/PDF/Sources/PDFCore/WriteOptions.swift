import CoreGraphics
import Foundation
import PDFObjectStore

struct PDFWriteOptions {
    var burn = false
    private var user: String?
    private var owner: String?
    private var permissions: UInt?

    init(_ options: [AnyHashable: Any]) throws {
        var seen = Set<String>()
        for (key, value) in options {
            guard let name = (key.base as? PDFDocumentWriteOption)?.rawValue ?? key.base as? String,
                  seen.insert(name).inserted else { throw PDFUnsupported("document write option") }
            let option = PDFDocumentWriteOption(rawValue: name)
            switch option {
            case .userPasswordOption, .ownerPasswordOption:
                guard let text = value as? String else { throw PDFUnsupported("password option") }
                if option == .userPasswordOption { user = text } else { owner = text }
            case .accessPermissionsOption:
                if let mask = value as? PDFAccessPermissions {
                    permissions = mask.rawValue
                } else if let mask = value as? CGPDFAccessPermissions {
                    permissions = UInt(mask.rawValue)
                } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    permissions = UInt(exactly: number)
                }
                guard let permissions, permissions <= 0xff else { throw PDFUnsupported("permission option") }
            case .burnInAnnotationsOption, .saveTextFromOCROption, .saveImagesAsJPEGOption, .optimizeImagesForScreenOption:
                guard let flag = value as? NSNumber, flag == 0 || flag == 1 else { throw PDFUnsupported("flag option") }
                if option == .burnInAnnotationsOption { burn = flag.boolValue }
                else if flag.boolValue { throw PDFUnsupported("document export option") }
            default: throw PDFUnsupported("document write option")
            }
        }
    }

    func protection(reusing current: PDFProtection?) throws -> PDFProtection? {
        if user == nil && owner == nil && permissions == nil { return current }
        guard current?.isPublicKey != true else { throw PDFUnsupported("recipient policy change") }
        // The SDK's compact bits differ from Table 22 in ISO 32000-2.
        // High-quality printing requires both print bits. Other rights are
        // independent, in particular filling forms does not allow comments.
        let mask = permissions ?? 0xff
        var flags = Int32(-3904)
        let grants: [(PDFAccessPermissions, Int32)] = [
            (.allowsLowQualityPrinting, 4), (.allowsHighQualityPrinting, 4 | 2048),
            (.allowsDocumentChanges, 8), (.allowsDocumentAssembly, 1024),
            (.allowsContentCopying, 16), (.allowsContentAccessibility, 512),
            (.allowsCommenting, 32), (.allowsFormFieldEntry, 256)
        ]
        for (permission, value) in grants where mask & permission.rawValue != 0 { flags |= value }
        if user == nil && owner == nil {
            guard let current else { throw PDFUnsupported("permissions without password") }
            return current.withPermissions(flags)
        }
        // Replacing owner credentials must not silently clear the opening
        // password or discard existing restrictions. An explicit "" permits
        // opening without a password while retaining owner protection.
        if current != nil {
            guard user != nil, owner != nil else { throw PDFUnsupported("incomplete password change") }
            if permissions == nil, let current { flags = current.permissions }
        }
        return try PDFProtection(user: user, owner: owner, permissions: flags).retainingScope(of: current)
    }
}
