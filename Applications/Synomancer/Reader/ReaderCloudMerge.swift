import CryptoKit
import Foundation

struct ReaderRemoteRecord: Sendable {
    let change: ReaderPendingChange
    let systemFields: Data
}

enum ReaderCloudMerge {
    struct Result {
        let payload: Data?
        var conflict: ReaderPendingChange?
    }

    static func decode(_ change: ReaderPendingChange) throws {
        guard !change.id.isEmpty, change.id.utf8.count <= 140, !change.id.contains("/"),
              !change.id.contains("\\"), !change.id.contains("\u{0}"),
              !change.version.isEmpty, change.version.utf8.count <= 100,
              change.payload?.count ?? 0 <= (change.kind == .pdfRevision ? 768 * 1024 : 256 * 1024)
        else { throw ReaderFailure.invalidCloudData }
        guard let payload = change.payload else { return }
        let decoder = JSONDecoder()
        let id: String
        switch change.kind {
        case .book:
            let book = try decoder.decode(ReaderBook.self, from: payload)
            guard isFingerprint(book.id), (1...ReaderLibrary.maximumBookSize).contains(book.bytes) else {
                throw ReaderFailure.invalidCloudData
            }
            if let revision = book.pdfRevisionID, (UUID(uuidString: revision) == nil || book.format != .pdf) {
                throw ReaderFailure.invalidCloudData
            }
            id = book.id
        case .collection:
            id = try decoder.decode(ReaderCollection.self, from: payload).id
        case .membership:
            let membership = try decoder.decode(ReaderCollectionEntry.self, from: payload)
            guard membership.order.isFinite, isFingerprint(membership.bookID) else {
                throw ReaderFailure.invalidCloudData
            }
            id = membership.id
        case .bookmark:
            id = try decoder.decode(ReaderBookmark.self, from: payload).id
        case .pdfMark:
            let mark = try decoder.decode(ReaderPDFMark.self, from: payload)
            guard isFingerprint(mark.bookID), (0..<ReaderPDFRevision.maximumPages).contains(mark.pageIndex),
                  mark.pageID.map(ReaderPDFAnchor.valid) ?? true, mark.hasValidGeometry,
                  mark.contents.utf8.count <= 32 * 1024 else { throw ReaderFailure.invalidCloudData }
            id = mark.id
        case .textMark:
            let mark = try decoder.decode(ReaderTextMark.self, from: payload)
            guard isFingerprint(mark.bookID), mark.location.selector != nil, mark.note.utf8.count <= 32 * 1024
            else { throw ReaderFailure.invalidCloudData }
            id = mark.id
        case .pdfRevision:
            let revision = try decoder.decode(ReaderPDFRevision.self, from: payload)
            guard UUID(uuidString: revision.id) != nil, isFingerprint(revision.bookID), revision.file.isValid,
                  revision.parentID.map({ UUID(uuidString: $0) != nil }) ?? true,
                  revision.parentID != revision.id, !revision.pages.isEmpty,
                  revision.pages.count <= ReaderPDFRevision.maximumPages,
                  Set(revision.pages).count == revision.pages.count,
                  revision.pages.allSatisfy(ReaderPDFAnchor.valid) else {
                throw ReaderFailure.invalidCloudData
            }
            id = revision.id
        case .bookClosure:
            let closure = try decoder.decode(ReaderBookClosure.self, from: payload)
            guard closure.scope.isValid else { throw ReaderFailure.invalidCloudData }
            id = closure.id
        }
        guard id == change.id, try change.scope()?.isValid ?? true else { throw ReaderFailure.invalidCloudData }
    }

    static func merge(local: ReaderPendingChange, remote: ReaderPendingChange, base: Data?) throws -> Result {
        if let ours = try local.scope(), let theirs = try remote.scope(), ours != theirs {
            guard ours.bookID == theirs.bookID else { throw ReaderFailure.invalidCloudData }
            return Result(payload: ours.number > theirs.number ? local.payload : remote.payload)
        }
        if equivalent(local.payload, remote.payload) { return Result(payload: remote.payload) }
        if base != nil, equivalent(local.payload, base) { return Result(payload: remote.payload) }
        if base != nil, equivalent(remote.payload, base) { return Result(payload: local.payload) }
        let localWins = local.version > remote.version
        if local.kind == .pdfRevision { return Result(payload: remote.payload ?? local.payload) }
        guard let localPayload = local.payload, let remotePayload = remote.payload else {
            // An explicit re-add based on the current tombstone takes the normal save path.
            if let remaining = local.payload ?? remote.payload, keepsConflict(local.kind),
               base != nil, !equivalent(remaining, base) {
                let version = local.payload == nil ? remote.version : local.version
                return Result(payload: nil, conflict: try copyMark(from: remaining, local: local, remote: remote,
                                                                   losingVersion: version))
            }
            return Result(payload: nil)
        }
        if keepsConflict(local.kind) {
            let winner = localWins ? local : remote
            let loser = localWins ? remote : local
            return Result(payload: winner.payload, conflict: try copyMark(
                from: localWins ? remotePayload : localPayload, local: local, remote: remote,
                losingVersion: loser.version))
        }
        let before = base.flatMap { try? dictionary($0) } ?? [:]
        let ours = try dictionary(localPayload)
        let theirs = try dictionary(remotePayload)
        var fields: [String: NSObject] = [:]
        for key in Set(ours.keys).union(theirs.keys).union(before.keys) {
            let leftChanged = ours[key] != before[key]
            let rightChanged = theirs[key] != before[key]
            if leftChanged && rightChanged {
                fields[key] = localWins ? ours[key] : theirs[key]
            } else if leftChanged {
                fields[key] = ours[key]
            } else {
                fields[key] = theirs[key]
            }
        }
        if local.kind == .book {
            if ours["removedAt"] != before["removedAt"], theirs["removedAt"] != before["removedAt"],
               let deletion = [ours["removedAt"], theirs["removedAt"]].compactMap({ $0 as? NSNumber })
                .max(by: { $0.doubleValue < $1.doubleValue }) {
                fields["removedAt"] = deletion
            }
            if ours["location"] != theirs["location"], ours["location"] != before["location"],
               theirs["location"] != before["location"], ours["location"] != nil, theirs["location"] != nil {
                let winner = localWins ? ours : theirs
                let alternate = localWins ? theirs : ours
                fields["location"] = winner["location"]
                fields["lastReadAt"] = winner["lastReadAt"]
                fields["alternateLocation"] = alternate["location"]
            }
        }
        return Result(payload: try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
    }

    static func equivalent(_ first: Data?, _ second: Data?) -> Bool {
        if first == second { return true }
        guard let first, let second, let lhs = try? dictionary(first), let rhs = try? dictionary(second) else {
            return false
        }
        return lhs == rhs
    }

    static func isFingerprint(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func dictionary(_ bytes: Data) throws -> [String: NSObject] {
        guard let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: NSObject] else {
            throw ReaderFailure.invalidCloudData
        }
        return fields
    }

    private static func copyMark(from data: Data, local: ReaderPendingChange, remote: ReaderPendingChange,
                                 losingVersion: String) throws -> ReaderPendingChange {
        var copy = try dictionary(data)
        let versions = [local.version, remote.version].sorted()
        let seed = "\(local.id):\(versions.joined(separator: ":")):conflict"
        let id = SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
        copy["id"] = id as NSString
        return ReaderPendingChange(kind: local.kind, id: id, version: losingVersion,
                                   payload: try JSONSerialization.data(withJSONObject: copy, options: .sortedKeys))
    }

    private static func keepsConflict(_ kind: ReaderRecordKind) -> Bool {
        kind == .pdfMark || kind == .textMark
    }
}
