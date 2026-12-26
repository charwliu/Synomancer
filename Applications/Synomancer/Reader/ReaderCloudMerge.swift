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
        let maximumPayloadBytes = switch change.kind {
        case .noteRevision: ReaderNoteRevision.maximumPayloadBytes
        case .pdfRevision: 768 * 1024
        default: 256 * 1024
        }
        guard !change.id.isEmpty, change.id.utf8.count <= 140, !change.id.contains("/"),
              !change.id.contains("\\"), !change.id.contains("\u{0}"),
              !change.version.isEmpty, change.version.utf8.count <= 100,
              change.payload?.count ?? 0 <= maximumPayloadBytes
        else { throw ReaderFailure.invalidCloudData }
        if change.kind.tracksCollectionLifecycle, change.version.hasPrefix(ReaderCollectionVersion.prefix) {
            guard let version = ReaderCollectionVersion.decode(change.version),
                  version.epoch.isMultiple(of: 2) == (change.payload != nil) else { throw ReaderFailure.invalidCloudData }
        }
        guard let payload = change.payload else { return }
        let decoder = JSONDecoder()
        let id: String
        switch change.kind {
        case .book:
            let book = try decoder.decode(ReaderBook.self, from: payload)
            guard isFingerprint(book.id), (1...ReaderLibrary.maximumBookSize).contains(book.bytes),
                  (book.coverPreview?.count ?? 0) <= ReaderPublicationMetadata.maximumCoverBytes,
                  book.pdfEncrypted == nil || book.format == .pdf,
                  book.pdfImportName.map({ book.format == .pdf && ReaderNotebook.validName($0) }) ?? true,
                  (book.language?.utf8.count ?? 0) <= 128,
                  ReaderRestoredBookSource.valid(book.restoredCitationSources, original: true),
                  book.manualStatusRevision.map({ $0.sequence > 0 }) ?? true else {
                throw ReaderFailure.invalidCloudData
            }
            if let successor = book.supersededByPDFOriginal,
               book.format != .pdf || !isFingerprint(successor) || successor == book.id {
                throw ReaderFailure.invalidCloudData
            }
            if let previous = book.previousPDFOriginal,
               book.format != .pdf || !previous.isValid || previous.bookID == book.id {
                throw ReaderFailure.invalidCloudData
            }
            if let revision = book.promotedPDFRevisionID,
               UUID(uuidString: revision) == nil || book.previousPDFOriginal == nil {
                throw ReaderFailure.invalidCloudData
            }
            if let edition = book.preferredEditionID,
               book.format != .azw3 || (edition != book.id && UUID(uuidString: edition) == nil) {
                throw ReaderFailure.invalidCloudData
            }
            if let revision = book.pdfRevisionID, (UUID(uuidString: revision) == nil || book.format != .pdf) {
                throw ReaderFailure.invalidCloudData
            }
            if let version = book.nativePDFAnnotationVersion, version < 1 || book.format != .pdf {
                throw ReaderFailure.invalidCloudData
            }
            if (book.nativePDFDrawingAnnotationsAdopted == true || book.nativePDFInkGeometryAdopted == true
                || book.nativePDFShapeGeometryAdopted == true), book.format != .pdf {
                throw ReaderFailure.invalidCloudData
            }
            if let revision = book.positionRevision, book.location == nil || !revision.isValid {
                throw ReaderFailure.invalidCloudData
            }
            if let revision = book.alternatePositionRevision, book.alternateLocation == nil || !revision.isValid {
                throw ReaderFailure.invalidCloudData
            }
            id = book.id
        case .collection:
            id = try decoder.decode(ReaderCollection.self, from: payload).id
        case .membership:
            let membership = try decoder.decode(ReaderCollectionEntry.self, from: payload)
            guard membership.order.isFinite, isFingerprint(membership.bookID), membership.hasValidOrderKey else {
                throw ReaderFailure.invalidCloudData
            }
            id = membership.id
        case .bookmark:
            id = try decoder.decode(ReaderBookmark.self, from: payload).id
        case .pdfMark:
            let mark = try decoder.decode(ReaderPDFMark.self, from: payload)
            guard isFingerprint(mark.bookID), (0..<ReaderPDFRevision.maximumPages).contains(mark.pageIndex),
                  mark.pageID.map(ReaderPDFAnchor.valid) ?? true, mark.hasValidGeometry, mark.hasValidNativeIdentity,
                  mark.contents.utf8.count <= 32 * 1024 else { throw ReaderFailure.invalidCloudData }
            id = mark.id
        case .textMark:
            let mark = try decoder.decode(ReaderTextMark.self, from: payload)
            guard isFingerprint(mark.bookID), mark.location.selector != nil, mark.note.utf8.count <= 32 * 1024
            else { throw ReaderFailure.invalidCloudData }
            id = mark.id
        case .epubRevision:
            let edition = try decoder.decode(ReaderDerivedEPUB.self, from: payload)
            guard UUID(uuidString: edition.id) != nil, edition.generation.isValid, edition.file.isValid,
                  ReaderRestoredBookSource.valid(edition.restoredCitationSources, original: false),
                  edition.details?.isValid ?? true,
                  !edition.converter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  edition.converter.utf8.count <= 256 else { throw ReaderFailure.invalidCloudData }
            id = edition.id
        case .pdfRevision:
            let revision = try decoder.decode(ReaderPDFRevision.self, from: payload)
            guard UUID(uuidString: revision.id) != nil, isFingerprint(revision.bookID), revision.file.isValid,
                  ReaderRestoredBookSource.valid(revision.restoredCitationSources, original: false),
                  revision.details?.isValid ?? true,
                  revision.parentID.map({ UUID(uuidString: $0) != nil }) ?? true,
                  revision.parentID != revision.id, !revision.pages.isEmpty,
                  revision.pages.count <= ReaderPDFRevision.maximumPages,
                  Set(revision.pages).count == revision.pages.count,
                  revision.pages.allSatisfy(ReaderPDFAnchor.valid),
                  ReaderPDFEmbeddedAnnotation.valid(revision.embeddedAnnotations ?? [], on: revision.pages) else {
                throw ReaderFailure.invalidCloudData
            }
            id = revision.id
        case .noteGitCommit:
            let commit = try decoder.decode(ReaderNoteGitCommit.self, from: payload)
            guard commit.valid else { throw ReaderFailure.invalidCloudData }
            id = commit.id
        case .noteRevision:
            let revision = try decoder.decode(ReaderNoteRevision.self, from: payload)
            try revision.validate()
            id = revision.id.uuidString
        case .noteAttachment:
            let attachment = try decoder.decode(ReaderNoteAttachment.self, from: payload)
            guard attachment.isValid else { throw ReaderFailure.invalidCloudData }
            id = attachment.id.uuidString
        case .noteLifecycle:
            let state = try decoder.decode(ReaderNoteLifecycle.self, from: payload)
            guard state.isValid else { throw ReaderFailure.invalidCloudData }
            id = state.noteID.uuidString
        case .noteRevisionRetirement:
            let marker = try decoder.decode(ReaderRetiredNoteRevision.self, from: payload)
            guard marker.isValid else { throw ReaderFailure.invalidCloudData }
            id = marker.id.uuidString
        case .notebook:
            let notebook = try decoder.decode(ReaderNotebook.self, from: payload)
            guard notebook.isValid else { throw ReaderFailure.invalidCloudData }
            id = notebook.id.uuidString
        case .notePlacement:
            let placement = try decoder.decode(ReaderNotePlacement.self, from: payload)
            guard placement.revision.sequence > 0 else { throw ReaderFailure.invalidCloudData }
            id = placement.noteID.uuidString
        case .noteTag:
            let tag = try decoder.decode(ReaderNoteTag.self, from: payload)
            guard tag.isValid else { throw ReaderFailure.invalidCloudData }
            id = tag.id.uuidString
        case .noteTagLink:
            let link = try decoder.decode(ReaderNoteTagLink.self, from: payload)
            guard link.revision.sequence > 0 else { throw ReaderFailure.invalidCloudData }
            id = link.recordID
        case .notePin:
            let pin = try decoder.decode(ReaderNotePin.self, from: payload)
            guard pin.revision.sequence > 0 else { throw ReaderFailure.invalidCloudData }
            id = pin.noteID.uuidString
        case .aiTurn:
            let turn = try decoder.decode(ReaderAIRecordedTurn.self, from: payload)
            guard turn.isValid else { throw ReaderFailure.invalidCloudData }
            id = turn.recordID
        case .aiClosure:
            let closure = try decoder.decode(ReaderAIConversationClosure.self, from: payload)
            guard closure.isValid else { throw ReaderFailure.invalidCloudData }
            id = closure.recordID
        case .bookClosure:
            let closure = try decoder.decode(ReaderBookClosure.self, from: payload)
            guard closure.scope.isValid else { throw ReaderFailure.invalidCloudData }
            id = closure.id
        }
        guard id == change.id, try change.scope()?.isValid ?? true else { throw ReaderFailure.invalidCloudData }
    }

    static func merge(local: ReaderPendingChange, remote: ReaderPendingChange, base: Data?) throws -> Result {
        if local.kind.isNoteOrganization {
            return Result(payload: try noteOrganizationPayload(local.kind, local: local.payload, remote: remote.payload))
        }
        if let ours = try local.scope(), let theirs = try remote.scope(), ours != theirs {
            guard ours.bookID == theirs.bookID else { throw ReaderFailure.invalidCloudData }
            return Result(payload: ours.number > theirs.number ? local.payload : remote.payload)
        }
        if local.kind.tracksCollectionLifecycle {
            let ours = ReaderCollectionVersion.epoch(of: local)
            let theirs = ReaderCollectionVersion.epoch(of: remote)
            if ours != theirs { return Result(payload: ours > theirs ? local.payload : remote.payload) }
        }
        if equivalent(local.payload, remote.payload) { return Result(payload: remote.payload) }
        if base != nil, equivalent(local.payload, base) {
            let payload = if local.kind == .book {
                try reconcilingReadingState(in: remote.payload, with: local.payload)
            } else if local.kind == .membership {
                try keepingCollectionOrderKey(in: remote.payload, from: base)
            } else {
                remote.payload
            }
            return Result(payload: payload)
        }
        if base != nil, equivalent(remote.payload, base) {
            if local.kind == .book {
                return Result(payload: try reconcilingReadingState(in: local.payload, with: remote.payload))
            }
            return Result(payload: local.kind == .membership ? try keepingCollectionOrderKey(in: local.payload, from: base) : local.payload)
        }
        let localWins = local.version > remote.version
        if local.kind.isFileRevision { return Result(payload: remote.payload ?? local.payload) }
        guard let localPayload = local.payload, let remotePayload = remote.payload else {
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
        if local.kind == .membership {
            // The key and the older client's numeric position represent one move.
            let left = collectionOrder(in: ours, keepingKeyFrom: before)
            let right = collectionOrder(in: theirs, keepingKeyFrom: before)
            let baseline = collectionOrder(in: before, keepingKeyFrom: [:])
            let selected = if left == baseline { right }
                else if right == baseline || localWins { left }
                else { right }
            fields["order"] = selected.order
            fields["orderKey"] = selected.key
        }
        if local.kind == .book {
            let editedLocally = (ours["metadataEdited"] as? Bool) == true
            let editedRemotely = (theirs["metadataEdited"] as? Bool) == true
            if editedLocally != editedRemotely {
                let edited = editedLocally ? ours : theirs
                for key in ["title", "author", "metadataEdited"] { fields[key] = edited[key] }
            }
            if ours["removedAt"] != before["removedAt"], theirs["removedAt"] != before["removedAt"],
               let deletion = [ours["removedAt"], theirs["removedAt"]].compactMap({ $0 as? NSNumber })
                .max(by: { $0.doubleValue < $1.doubleValue }) {
                fields["removedAt"] = deletion
            }
            if ours["positionRevision"] == nil, theirs["positionRevision"] == nil,
               ours["alternatePositionRevision"] == nil, theirs["alternatePositionRevision"] == nil,
               ours["location"] != theirs["location"], ours["location"] != before["location"],
               theirs["location"] != before["location"], ours["location"] != nil, theirs["location"] != nil {
                let winner = localWins ? ours : theirs
                let alternate = localWins ? theirs : ours
                fields["location"] = winner["location"]
                fields["lastReadAt"] = winner["lastReadAt"]
                fields["alternateLocation"] = alternate["location"]
                fields["alternateLastReadAt"] = alternate["lastReadAt"]
            }
            if ours["positionRevision"] != nil || theirs["positionRevision"] != nil ||
                ours["alternatePositionRevision"] != nil || theirs["alternatePositionRevision"] != nil ||
                ours["manualStatusRevision"] != nil || theirs["manualStatusRevision"] != nil {
                try reconcileReadingState(in: &fields, incoming: ours, previous: theirs)
            }
        }
        return Result(payload: try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
    }

    static func noteOrganizationPayload(_ kind: ReaderRecordKind, local: Data?, remote: Data?) throws -> Data? {
        guard let local, let remote else { return local ?? remote }
        if equivalent(local, remote) { return remote }
        let decoder = JSONDecoder()
        let ours: ReaderManualStatusRevision
        let theirs: ReaderManualStatusRevision
        switch kind {
        case .notebook:
            let left = try decoder.decode(ReaderNotebook.self, from: local)
            let right = try decoder.decode(ReaderNotebook.self, from: remote)
            if (left.redirect == nil) != (right.redirect == nil) { return left.redirect == nil ? remote : local }
            ours = left.revision
            theirs = right.revision
        case .notePlacement:
            ours = try decoder.decode(ReaderNotePlacement.self, from: local).revision
            theirs = try decoder.decode(ReaderNotePlacement.self, from: remote).revision
        case .noteTag:
            let left = try decoder.decode(ReaderNoteTag.self, from: local)
            let right = try decoder.decode(ReaderNoteTag.self, from: remote)
            guard left.revision != right.revision else { throw ReaderFailure.invalidCloudData }
            if left.deleted != right.deleted { return left.deleted ? local : remote }
            ours = left.revision
            theirs = right.revision
        case .noteTagLink:
            ours = try decoder.decode(ReaderNoteTagLink.self, from: local).revision
            theirs = try decoder.decode(ReaderNoteTagLink.self, from: remote).revision
        case .notePin:
            ours = try decoder.decode(ReaderNotePin.self, from: local).revision
            theirs = try decoder.decode(ReaderNotePin.self, from: remote).revision
        case .noteAttachment:
            let left = try decoder.decode(ReaderNoteAttachment.self, from: local)
            let right = try decoder.decode(ReaderNoteAttachment.self, from: remote)
            guard left.sameFile(as: right) else { throw ReaderFailure.invalidCloudData }
            ours = left.revision
            theirs = right.revision
        case .noteLifecycle:
            let left = try decoder.decode(ReaderNoteLifecycle.self, from: local)
            let right = try decoder.decode(ReaderNoteLifecycle.self, from: remote)
            guard left.revision != right.revision else { throw ReaderFailure.invalidCloudData }
            if (left.phase == .retired) != (right.phase == .retired) {
                return left.phase == .retired ? local : remote
            }
            ours = left.revision
            theirs = right.revision
        default:
            throw ReaderFailure.invalidCloudData
        }
        guard ours != theirs else { throw ReaderFailure.invalidCloudData }
        return ours > theirs ? local : remote
    }

    static func keepingCollectionOrderKey(in payload: Data?, from prior: Data?) throws -> Data? {
        guard let payload, let prior else { return payload }
        var fields = try dictionary(payload)
        guard fields["orderKey"] == nil || fields["orderKey"] is NSNull,
              let key = collectionOrder(in: fields, keepingKeyFrom: try dictionary(prior)).key else { return payload }
        fields["orderKey"] = key
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private static func collectionOrder(in fields: [String: NSObject], keepingKeyFrom base: [String: NSObject])
        -> (order: NSObject?, key: NSObject?) {
        let order = fields["order"]
        let key = fields["orderKey"].flatMap { $0 is NSNull ? nil : $0 }
        return (order, key ?? (order == base["order"] ? base["orderKey"] : nil))
    }

    static func reconcilingReadingState(in payload: Data?, with previous: Data?) throws -> Data? {
        guard let payload, let previous else { return payload }
        let original = try dictionary(payload)
        let prior = try dictionary(previous)
        guard sameBookGeneration(original, prior) else { return payload }
        var fields = original
        try reconcileReadingState(in: &fields, incoming: original, previous: prior)
        guard fields != original else { return payload }
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private static let positionKeys = [
        (location: "location", revision: "positionRevision", date: "lastReadAt"),
        (location: "alternateLocation", revision: "alternatePositionRevision", date: "alternateLastReadAt")
    ]

    private static func sameBookGeneration(_ lhs: [String: NSObject], _ rhs: [String: NSObject]) -> Bool {
        lhs["id"] == rhs["id"] && lhs["format"] == rhs["format"] &&
            (lhs["libraryGeneration"] as? Int ?? 0) == (rhs["libraryGeneration"] as? Int ?? 0)
    }

    private static func completingLocator(_ current: [String: NSObject], from saved: [String: NSObject]) -> [String: NSObject] {
        saved.merging(current) { prior, value in
            guard let prior = prior as? [String: NSObject], let value = value as? [String: NSObject] else { return value }
            return completingLocator(value, from: prior) as NSDictionary
        }
    }

    // A reading event is immutable. Older readers can omit locator extensions and
    // a conflict can move the same event between the primary and alternate slots.
    private static func fillPositionFields(in fields: inout [String: NSObject], from prior: [String: NSObject]) {
        for target in positionKeys {
            guard let location = fields[target.location] as? [String: NSObject] else { continue }
            let version = (fields[target.revision] as? NSDictionary)?["version"] as? NSDictionary
            let matches = positionKeys.compactMap { source -> [String: NSObject]? in
                guard let saved = prior[source.location] as? [String: NSObject] else { return nil }
                if let version {
                    guard let revision = prior[source.revision] as? NSDictionary,
                          version == revision["version"] as? NSDictionary else { return nil }
                } else {
                    // An unstamped metadata edit can retain only an older subset of the locator.
                    guard fields[target.date] == prior[source.date],
                          ["selector", "pdfPageID", "pageIndex", "resource"].contains(where: { location[$0] != nil }),
                          completingLocator(location, from: saved) == saved else { return nil }
                    return saved
                }
                return completingLocator(location, from: saved)
            }
            guard matches.count == 1, let complete = matches.first else { continue }
            fields[target.location] = complete as NSDictionary
        }
    }

    static func keepingPositionFields(in payload: Data, from previous: Data?) throws -> Data {
        guard let previous else { return payload }
        let original = try dictionary(payload)
        let prior = try dictionary(previous)
        guard sameBookGeneration(original, prior) else { return payload }
        var fields = original
        fillPositionFields(in: &fields, from: prior)
        return fields == original ? payload : try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    static func mergingDirectReading(_ incoming: Data, into current: Data) throws -> Data {
        let previous = try dictionary(current)
        var fields = previous
        try reconcileReadingState(in: &fields, incoming: dictionary(incoming), previous: previous)
        try retainCitationSources(in: &fields, from: dictionary(incoming))
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private static func reconcileReadingState(in fields: inout [String: NSObject], incoming: [String: NSObject],
                                              previous: [String: NSObject]) throws {
        var left = incoming
        var right = previous
        fillPositionFields(in: &left, from: previous)
        fillPositionFields(in: &right, from: incoming)
        let books = try [left, right].map {
            try JSONDecoder().decode(ReaderBook.self, from: JSONSerialization.data(withJSONObject: $0))
        }
        try reconcilePositions(in: &fields, using: books)
        // The typed reconciliation selects and orders the candidates. Restore the
        // full wire locator for each selected event, including fields unknown to this build.
        fillPositionFields(in: &fields, from: left)
        fillPositionFields(in: &fields, from: right)
        try reconcileReadingStatus(in: &fields, using: books)
    }

    static func restoringReadingStatus(in payload: Data?, over current: Data?) throws -> Data? {
        guard let payload, let current else { return payload }
        let decoder = JSONDecoder()
        var restored = try decoder.decode(ReaderBook.self, from: payload)
        let previous = try decoder.decode(ReaderBook.self, from: current)
        if restored.status != previous.status {
            try restored.markStatus(restored.status, after: previous.manualStatusRevision)
        } else {
            restored.manualStatusRevision = [restored.manualStatusRevision, previous.manualStatusRevision].compactMap { $0 }.max()
        }
        var fields = try dictionary(payload)
        try writeReadingStatus(restored, to: &fields)
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private static func reconcileReadingStatus(in fields: inout [String: NSObject], using books: [ReaderBook]) throws {
        let latestManual = books.compactMap(\.manualStatusRevision).max()
        // Before the first manual change, concurrent reading events can also advance
        // a book to finished. Legacy records without event stamps still use field merging.
        guard latestManual != nil || books.allSatisfy({
            $0.positionRevision != nil && ($0.status == .reading || $0.status == .finished)
        }) else { return }
        // Automatic progress can advance the status only under the manual revision it observed.
        let winner = books.filter { $0.manualStatusRevision == latestManual }.max {
            $0.status.readingProgressOrder < $1.status.readingProgressOrder
        }
        if let winner { try writeReadingStatus(winner, to: &fields) }
    }

    private static func writeReadingStatus(_ book: ReaderBook, to fields: inout [String: NSObject]) throws {
        fields["status"] = book.status.rawValue as NSString
        fields["manualStatusRevision"] = try book.manualStatusRevision.map {
            try dictionary(JSONEncoder().encode($0)) as NSDictionary
        }
    }

    private static func reconcilePositions(in fields: inout [String: NSObject], using books: [ReaderBook]) throws {
        let candidates = books.flatMap(\.readingPositions)
        let stamped = candidates.filter { $0.revision != nil }
        guard !stamped.isEmpty else { return }
        let compatible = candidates.map { candidate in
            guard candidate.revision == nil else { return candidate }
            // Older readers retain the position but omit its revision when they save book metadata.
            return stamped.first { $0.location.matchesLocationFromOlderReader(candidate.location) &&
                (candidate.lastReadAt == nil || $0.lastReadAt == candidate.lastReadAt)
            } ?? candidate
        }
        let result = try ReaderPositionCandidate.reconcile(compatible)
        guard var book = books.first else { return }
        book.setReadingPositions(result)
        let updated = try dictionary(JSONEncoder().encode(book))
        for key in ["location", "positionRevision", "lastReadAt", "alternateLocation",
                    "alternatePositionRevision", "alternateLastReadAt"] {
            fields[key] = updated[key]
        }
    }

    static func equivalent(_ first: Data?, _ second: Data?) -> Bool {
        if first == second { return true }
        guard let first, let second, let lhs = try? dictionary(first), let rhs = try? dictionary(second) else {
            return false
        }
        return lhs == rhs
    }

    // An older client can publish the same deterministic merge ID without optional link metadata.
    static func coalescingNoteRevisions(_ first: Data, _ second: Data) throws -> Data? {
        if equivalent(first, second) { return second }
        var left = try dictionary(first)
        var right = try dictionary(second)
        var adjusted = false
        for key in ["wikiLinkBindings", "embedBindings", "aiSourceBindings", "comparisonSources", "assemblySources"]
            where left[key] != right[key] {
            guard left[key] == nil || right[key] == nil,
                  (left["appendHistory"] as? NSDictionary)?["merge"] != nil,
                  (right["appendHistory"] as? NSDictionary)?["merge"] != nil else { return nil }
            let retained = left[key] ?? right[key]
            left[key] = retained
            right[key] = retained
            adjusted = true
        }
        let combined = try adjusted
            ? coalescingNoteOCRContinuations(JSONSerialization.data(withJSONObject: left, options: .sortedKeys),
                                            JSONSerialization.data(withJSONObject: right, options: .sortedKeys))
            : coalescingNoteOCRContinuations(first, second)
        return combined.flatMap { $0.count <= ReaderNoteRevision.maximumPayloadBytes ? $0 : nil }
    }

    private static func coalescingNoteOCRContinuations(_ first: Data, _ second: Data) throws -> Data? {
        if equivalent(first, second) { return second }
        var left = try dictionary(first)
        var right = try dictionary(second)
        guard let leftExcerpts = left.removeValue(forKey: "excerpts") as? [[String: NSObject]],
              let rightExcerpts = right.removeValue(forKey: "excerpts") as? [[String: NSObject]],
              left == right, leftExcerpts.count == rightExcerpts.count else { return nil }
        var excerpts: [[String: NSObject]] = []
        var changed = false
        for (originalLeft, originalRight) in zip(leftExcerpts, rightExcerpts) {
            var leftExcerpt = originalLeft
            var rightExcerpt = originalRight
            let firstReplacement = leftExcerpt.removeValue(forKey: "replacement")
            let secondReplacement = rightExcerpt.removeValue(forKey: "replacement")
            guard firstReplacement == nil || secondReplacement == nil || firstReplacement == secondReplacement
            else { return nil }
            guard var leftDraft = leftExcerpt["draft"] as? [String: NSObject],
                  var rightDraft = rightExcerpt["draft"] as? [String: NSObject],
                  var leftTarget = leftDraft["target"] as? [String: NSObject],
                  var rightTarget = rightDraft["target"] as? [String: NSObject] else { return nil }
            let a = leftTarget.removeValue(forKey: "ocrContinuation")
            let b = rightTarget.removeValue(forKey: "ocrContinuation")
            guard a == nil || b == nil || a == b else { return nil }
            leftDraft["target"] = leftTarget as NSDictionary
            rightDraft["target"] = rightTarget as NSDictionary
            leftExcerpt["draft"] = leftDraft as NSDictionary
            rightExcerpt["draft"] = rightDraft as NSDictionary
            guard leftExcerpt == rightExcerpt else { return nil }
            rightTarget["ocrContinuation"] = b ?? a
            rightDraft["target"] = rightTarget as NSDictionary
            rightExcerpt["draft"] = rightDraft as NSDictionary
            rightExcerpt["replacement"] = secondReplacement ?? firstReplacement
            excerpts.append(rightExcerpt)
            if (a != nil && b == nil) || (firstReplacement != nil && secondReplacement == nil) { changed = true }
        }
        guard changed else { return second }
        right["excerpts"] = excerpts as NSArray
        let combined = try JSONSerialization.data(withJSONObject: right, options: .sortedKeys)
        return combined.count <= ReaderNoteRevision.maximumPayloadBytes ? combined : nil
    }

    static func keepingBookDetails(in payload: Data?, from previous: Data?) throws -> Data? {
        guard let payload else { return nil }
        let prior = try previous.map(dictionary) ?? [:]
        var fields = try dictionary(payload)
        let incoming = fields
        let sameGeneration = sameBookGeneration(fields, prior)
        if sameGeneration {
            try retainCitationSources(in: &fields, from: prior)
            for key in ["originalTitle", "originalAuthor", "language", "coverPreview", "preferredEditionID", "pdfImportName",
                        "supersededByPDFOriginal", "previousPDFOriginal", "promotedPDFRevisionID"] where fields[key] == nil || fields[key] is NSNull {
                fields[key] = prior[key]
            }
            let uploadKey = "originalFileUploaded"
            if let uploaded = prior[uploadKey] as? Bool, uploaded || fields[uploadKey] == nil || fields[uploadKey] is NSNull {
                fields[uploadKey] = NSNumber(value: uploaded)
            }
            // Importing the original PDF annotations is a one-way transition within a generation.
            let annotationKey = "nativePDFAnnotationVersion"
            if let version = prior[annotationKey] as? NSNumber, fields["format"] as? String == "pdf",
               ((fields[annotationKey] as? NSNumber)?.intValue ?? 0) < version.intValue {
                fields[annotationKey] = version
            }
            if fields["format"] as? String == "pdf" {
                for key in ["nativePDFDrawingAnnotationsAdopted", "nativePDFInkGeometryAdopted",
                            "nativePDFShapeGeometryAdopted"] where prior[key] as? Bool == true {
                    fields[key] = NSNumber(value: true)
                }
            }
        }
        if fields["format"] as? String == "pdf",
           [incoming, sameGeneration ? prior : [:]].contains(where: {
               $0["pdfEncrypted"] as? Bool == true || $0["requiresPassword"] as? Bool == true
           }) {
            fields["pdfEncrypted"] = NSNumber(value: true)
            fields.removeValue(forKey: "coverPreview")
        }
        guard fields != incoming else { return payload }
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    static func keepingRevisionDetails(in payload: Data?, from previous: Data?,
                                               kind: ReaderRecordKind) throws -> Data? {
        guard let payload, let previous else { return payload }
        let prior = try dictionary(previous)
        var fields = try dictionary(payload)
        guard prior["id"] == fields["id"], prior["bookID"] == fields["bookID"], prior["file"] == fields["file"],
              (prior["libraryGeneration"] as? Int ?? 0) == (fields["libraryGeneration"] as? Int ?? 0),
              kind != .pdfRevision || prior["pages"] == fields["pages"] else { return payload }
        let incoming = fields
        if kind.isFileRevision, prior["folderBacked"] as? Bool == true {
            fields["folderBacked"] = NSNumber(value: true)
        }
        if kind == .pdfRevision, prior["retired"] as? Bool == true {
            fields["retired"] = NSNumber(value: true)
        }
        // Older clients omit details. An empty details object explicitly clears them.
        if fields["details"] == nil || fields["details"] is NSNull {
            fields["details"] = prior["details"]
        }
        try retainCitationSources(in: &fields, from: prior)
        guard fields != incoming else { return payload }
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private static func retainCitationSources(in fields: inout [String: NSObject], from prior: [String: NSObject]) throws {
        let key = ReaderRestoredBookSource.field
        guard let previous = prior[key] else { return }
        let known = try Set(ReaderRestoredBookSource.read(fields[key]))
        let merged = try known.union(ReaderRestoredBookSource.read(previous))
        if merged != known {
            fields[key] = ReaderRestoredBookSource.fields(merged) as NSArray
        }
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
        copy.removeValue(forKey: "nativeOriginID")
        if local.kind == .pdfMark {
            // A conflict copy has its own stamp payload and no annotation in the original PDF.
            copy.removeValue(forKey: "nativeStampName")
            copy.removeValue(forKey: "nativeStampSignature")
        }
        return ReaderPendingChange(kind: local.kind, id: id, version: losingVersion,
                                   payload: try JSONSerialization.data(withJSONObject: copy, options: .sortedKeys))
    }

    private static func keepsConflict(_ kind: ReaderRecordKind) -> Bool {
        kind == .pdfMark || kind == .textMark
    }
}
