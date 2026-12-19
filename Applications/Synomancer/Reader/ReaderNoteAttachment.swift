import Foundation

struct ReaderNoteAttachment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let noteID: UUID
    let filename: String
    let file: ReaderFileIdentity
    let isImage: Bool
    var name: String
    var revision: ReaderManualStatusRevision

    var isValid: Bool {
        ReaderCloudMerge.isFingerprint(file.fingerprint) && (0...ReaderLibrary.maximumBookSize).contains(file.bytes)
            && Self.isSafeFilename(filename) && Self.isSafeFilename(name) && revision.sequence > 0
    }

    func sameFile(as other: Self) -> Bool {
        id == other.id && noteID == other.noteID && filename == other.filename && file == other.file && isImage == other.isImage
    }

    static func isSafeFilename(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 255
            && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains(":")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    var markdown: String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let path = filename.addingPercentEncoding(withAllowedCharacters: safe) ?? filename
        let label = filename.reduce(into: "") { text, character in
            if character.isASCII, character.isPunctuation || character.isSymbol { text.append("\\") }
            text.append(character)
        }
        return "\(isImage ? "!" : "")[\(label)](attachments/\(id.uuidString)/\(path))"
    }
}

struct ReaderNoteAttachmentReference: Identifiable, Equatable, Sendable {
    let id: UUID
    let filename: String
    let isImage: Bool
    let sourceOffset: Int?

    init?(url: URL, isImage: Bool, sourceOffset: Int? = nil) {
        guard url.scheme == nil, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host == nil, components.query == nil, components.fragment == nil else { return nil }
        let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "attachments", let id = UUID(uuidString: String(parts[1])),
              let filename = parts[2].removingPercentEncoding, ReaderNoteAttachment.isSafeFilename(filename) else { return nil }
        self.id = id
        self.filename = filename
        self.isImage = isImage
        self.sourceOffset = sourceOffset
    }

    func matches(_ attachment: ReaderNoteAttachment) -> Bool {
        id == attachment.id && filename == attachment.filename
    }

    static func read(_ markdown: String) -> [Self] {
        guard markdown.contains("attachments/"),
              let parsed = try? AttributedString(markdown: markdown, options: .init(
                failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)) else { return [] }
        let lines = ReaderMarkdownDocument.sourceLineStarts(in: Array(markdown.utf8))
        return parsed.runs.compactMap { run -> Self? in
            guard let url = run.imageURL ?? run.link else { return nil }
            let start = run.markdownSourcePosition.flatMap { position -> Int? in
                guard position.startLine > 0, position.startLine <= lines.count, position.startColumn > 0 else { return nil }
                return lines[position.startLine - 1] + position.startColumn - 1
            }
            return Self(url: url, isImage: run.imageURL != nil, sourceOffset: start)
        }
    }
}

enum ReaderNoteAttachmentError: LocalizedError {
    case invalidFile, invalidName, notDownloaded, integrity, missing([String])

    var errorDescription: String? {
        switch self {
        case .invalidFile: String(appLocalized: "Choose a regular file.")
        case .invalidName: String(appLocalized: "Enter a valid file name.")
        case .notDownloaded: String(appLocalized: "This attachment is not downloaded.")
        case .integrity: String(appLocalized: "The attachment does not match the saved file.")
        case .missing(let filenames):
            String(appLocalized: "Download \(filenames.joined(separator: ", ")) to complete the export.")
        }
    }
}

struct ReaderNoteExport: Sendable {
    let source: Data
    let workspace: ReaderBackupWorkspace?
    var directory: URL? { workspace?.directory }
}

struct ReaderNoteAttachmentPreview: Sendable {
    let workspace: ReaderBackupWorkspace
    let url: URL
}
