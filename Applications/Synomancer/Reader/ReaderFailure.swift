import FileProvider
import Foundation

enum ReaderFailure: LocalizedError {
    case invalidFormat
    case damagedKindleBook
    case unsupportedKindleVersion
    case unsupportedKindleEncoding
    case unsupportedKindleCompression
    case unsupportedFixedLayout(page: Int)
    case protectedBook
    case oversizedBook
    case insufficientStorage
    case importPermissionDenied
    case importSourceUnavailable
    case publicationResourceLimit
    case missingBook
    case externalBookChanged
    case invalidCloudData
    case unavailableCloudAccount
    case cloudFileNotReady
    case bookOpenForReading
    case cloudBookGenerationClosed
    case cloudAccountChanged
    case recoveredNoteLocationUnavailable
    case pdfRevisionChanged
    case pdfEditPending
    case pdfMarkChanged
    case pdfTextBoxOverflow
    case unsupportedPDFBodyText
    case invalidEdition
    case editionChanged
    case unsupportedPDFEdit
    case storage(String)

    static func importFailure(from error: Error) -> Error {
        let failure = error as NSError
        switch (failure.domain, failure.code) {
        case (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.ENOSPC.rawValue)),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EDQUOT.rawValue)):
            return Self.insufficientStorage
        case (NSCocoaErrorDomain, CocoaError.fileReadNoPermission.rawValue),
             (NSCocoaErrorDomain, CocoaError.fileWriteNoPermission.rawValue),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EACCES.rawValue)),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EPERM.rawValue)):
            return Self.importPermissionDenied
        case (NSFileProviderErrorDomain, NSFileProviderError.Code.serverUnreachable.rawValue),
             (NSFileProviderErrorDomain, NSFileProviderError.Code.notAuthenticated.rawValue),
             (NSCocoaErrorDomain, CocoaError.ubiquitousFileUnavailable.rawValue),
             (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
             (NSURLErrorDomain, NSURLErrorCannotConnectToHost),
             (NSURLErrorDomain, NSURLErrorTimedOut),
             (NSURLErrorDomain, NSURLErrorNetworkConnectionLost):
            return Self.importSourceUnavailable
        default:
            guard let underlying = failure.userInfo[NSUnderlyingErrorKey] as? Error,
                  let mapped = importFailure(from: underlying) as? Self else { return error }
            return mapped
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            String(appLocalized: "This file is not a supported PDF, EPUB, AZW3, or MOBI book.")
        case .damagedKindleBook:
            String(appLocalized: "This Kindle book contains incomplete or invalid records.")
        case .unsupportedKindleVersion:
            String(appLocalized: "This Kindle book uses an unsupported format version.")
        case .unsupportedKindleEncoding:
            String(appLocalized: "This Kindle book uses an unsupported text encoding.")
        case .unsupportedKindleCompression:
            String(appLocalized: "This Kindle book uses an unsupported compression method.")
        case .unsupportedFixedLayout(let page):
            String(appLocalized: "The fixed layout on page \(page) is unsupported.")
        case .protectedBook:
            String(appLocalized: "This book is protected by DRM. Choose a DRM-free copy.")
        case .oversizedBook:
            String(appLocalized: "This book exceeds the supported file size.")
        case .insufficientStorage:
            String(appLocalized: "There is not enough storage. Free up space and try again.")
        case .importPermissionDenied:
            String(appLocalized: "Permission to read this book or write to the library was denied.")
        case .importSourceUnavailable:
            String(appLocalized: "The file provider could not make this book available. Reconnect or sign in to the provider and retry.")
        case .publicationResourceLimit:
            String(appLocalized: "This book contains more or larger resources than the reader can open.")
        case .missingBook:
            String(appLocalized: "The book file is unavailable on this device.")
        case .externalBookChanged:
            String(appLocalized: "The original book file has changed. Close this tab and open the file again.")
        case .invalidCloudData:
            String(appLocalized: "A record or file received from iCloud could not be verified.")
        case .unavailableCloudAccount:
            String(appLocalized: "Sign in to iCloud on this device to sync your library.")
        case .cloudFileNotReady:
            String(appLocalized: "This book has not finished uploading to iCloud.")
        case .bookOpenForReading:
            String(appLocalized: "Close every reading tab or pane showing this book before removing its download.")
        case .cloudBookGenerationClosed:
            String(appLocalized: "This copy of the book has been permanently deleted.")
        case .cloudAccountChanged:
            String(appLocalized: "The iCloud account changed. Open the library to resume syncing.")
        case .recoveredNoteLocationUnavailable:
            String(appLocalized: "The original page is unavailable in this version. You can export the recovered note.")
        case .pdfRevisionChanged:
            String(appLocalized: "This PDF changed in another window or device. Reopen the latest revision before editing.")
        case .pdfEditPending:
            String(appLocalized: "Finish or discard the pending PDF edit before making another edit.")
        case .pdfMarkChanged:
            String(appLocalized: "An annotation changed in another window or device. Try again with the latest annotations.")
        case .pdfTextBoxOverflow:
            String(appLocalized: "Use a larger text box or shorten the text.")
        case .unsupportedPDFBodyText:
            String(appLocalized: "This text cannot be edited directly. You can add new page text in an empty area.")
        case .invalidEdition: String(appLocalized: "Choose a valid EPUB and enter the converter name and version.")
        case .editionChanged: String(appLocalized: "The reading edition changed. Reopen the edition list and try again.")
        case .unsupportedPDFEdit:
            String(appLocalized: "This PDF cannot be rewritten with the requested changes.")
        case .storage(let message):
            message
        }
    }
}
