import Foundation

actor ReaderHomeIndex {
    static let shared = ReaderHomeIndex()
    private let library: ReaderLibrary

    init(library: ReaderLibrary = .shared) {
        self.library = library
    }

    static let changed = Notification.Name("ReaderHomeCatalogChanged")

    struct Item: Codable, Sendable {
        let path: String
        let digest: String
        let bytes: Int64
        // Absent on peers that only understand original-file requests.
        var pdfHistory: Bool?

        func file(in root: URL) throws -> URL {
            guard (1...ReaderLibrary.maximumBookSize).contains(bytes),
                  ReaderCloudMerge.isFingerprint(digest),
                  ["pdf", "epub"].contains((path as NSString).pathExtension.lowercased()),
                  !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
                  path.utf8.count <= 4096 else { throw ReaderLANWire.Failure.invalid }
            return try ReaderBookFolder.file(path, in: root)
        }
    }

    private var cache: [URL: (ReaderLibrary.FileStamp, Item)] = [:]
    private var registered = [URL: String]()
    private var account: UUID?

    func scan(_ root: URL) throws -> [Item] {
        let listing = try ReaderBookFolder.listHomeBooks(in: root, checkCancellation: { try Task.checkCancellation() })
        var next = [URL: (ReaderLibrary.FileStamp, Item)]()
        var items = [Item]()
        for entry in listing.entries where !entry.requiresDownload && (entry.format == .pdf || entry.format == .epub) {
            try Task.checkCancellation()
            guard let url = try? ReaderBookFolder.file(entry.relativePath, in: root),
                  let stamp = try? ReaderLibrary.FileStamp(url),
                  (1...ReaderLibrary.maximumBookSize).contains(stamp.identity.bytes) else { continue }
            let item: Item
            if let previous = cache[url], previous.0 == stamp {
                item = previous.1
            } else {
                guard (try? ReaderLibrary.detectFormat(url, size: stamp.identity.bytes)) == entry.format,
                      let (digest, count) = try? ReaderLibrary.hashBookFile(url),
                      count == stamp.identity.bytes, (try? ReaderLibrary.FileStamp(url)) == stamp else { continue }
                item = Item(path: entry.relativePath, digest: digest, bytes: count)
            }
            next[url] = (stamp, item)
            items.append(item)
        }
        // Losing the linked copy also invalidates the registration of any surviving duplicate.
        let displaced = Set(registered.compactMap { url, digest in
            next[url]?.1.digest == digest ? nil : digest
        })
        cache = next
        registered = registered.filter { !displaced.contains($0.value) }
        return items
    }

    func register(_ workspace: ReaderImportSource, account: UUID) async throws {
        if self.account != account {
            self.account = account
            registered.removeAll()
        }
        let root = workspace.url
        defer { withExtendedLifetime(workspace) {} }
        var changed = false
        defer {
            if changed { NotificationCenter.default.post(name: Self.changed, object: nil) }
        }
        for item in try scan(root) {
            try Task.checkCancellation()
            do {
                let url = try item.file(in: root)
                guard registered[url] != item.digest,
                      try await library.allowsAutomaticHomeBook(item.digest, requiresRegistration: true) else { continue }
                if try await library.registerHomeBook(path: item.path, root: root, digest: item.digest,
                                                       automatic: true) != nil { changed = true }
                registered[url] = item.digest
            } catch is CancellationError { throw CancellationError() }
            catch { continue } // A provider may still be copying this file.
        }
    }

    func lookup(_ digest: String, in workspace: ReaderImportSource) async throws -> ReaderBook? {
        let root = workspace.url
        defer { withExtendedLifetime(workspace) {} }
        guard try await library.allowsAutomaticHomeBook(digest, requiresRegistration: true),
              let item = try scan(root).first(where: { $0.digest == digest }) else { return nil }
        return try await library.registerHomeBook(path: item.path, root: root, digest: digest, automatic: true)
    }

    func serve(_ wire: ReaderLANWire, root: URL) async throws {
        var items = [Item]()
        for item in try scan(root) {
            if try await library.allowsAutomaticHomeBook(item.digest, requiresRegistration: true) { items.append(item) }
        }
        let catalog = Dictionary(items.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
        try await wire.write(catalog.values.map { item in
            var offer = item
            offer.pdfHistory = true
            return offer
        })
        var includeHistory = false
        var sent = Set<String>()
        while true {
            let digest = try await wire.receive(String.self)
            if digest.isEmpty { break }
            if digest.hasPrefix("pdf:") {
                let target = String(digest.dropFirst(4))
                guard target.isEmpty || catalog[target] != nil else { throw ReaderLANWire.Failure.invalid }
                let ids = target.isEmpty ? Set(catalog.keys) : [target]
                try await sendHistory(wire, books: ids)
                includeHistory = true
                break
            }
            guard let item = catalog[digest], sent.insert(digest).inserted else { throw ReaderLANWire.Failure.invalid }
            let url = try item.file(in: root)
            guard let (stamp, current) = cache[url], current.digest == digest,
                  try ReaderLibrary.FileStamp(url) == stamp else { throw ReaderLANWire.Failure.invalid }
            try await wire.transmit(url, bytes: item.bytes)
        }
        guard try await wire.receive(Bool.self) else { return }
        let records = try await library.homeReadingRecords(Set(catalog.keys), includeHistory: includeHistory)
        var batch = [ReaderBackupRecord]()
        var size = 0
        for record in records {
            batch.append(record)
            size += record.payload.count
            if size >= 512 * 1024 {
                try await wire.write(batch)
                batch.removeAll()
                size = 0
            }
        }
        if !batch.isEmpty { try await wire.write(batch) }
        try await wire.write([ReaderBackupRecord]())
    }

    struct PDFOffer: Codable, Sendable {
        let revision: ReaderPDFRevision
        let selected: Bool
    }

    private func sendHistory(_ wire: ReaderLANWire, books: Set<String>) async throws {
        for offer in try await library.homePDFHistory(books) {
            try Task.checkCancellation()
            try await wire.write(offer)
            guard try await wire.receive(Bool.self) else { continue }
            // A peer may itself have the record but not the file.
            guard let source = try? await library.file(for: offer.revision) else {
                try await wire.write(false)
                continue
            }
            try await wire.write(true)
            try await wire.transmit(source, bytes: offer.revision.file.bytes)
        }
        try await wire.write(PDFOffer?.none)
    }

    @discardableResult
    func pull(_ wire: ReaderLANWire, root: URL, target: String?) async throws -> Set<String> {
        let catalog = try await wire.receive([Item].self)
        var known = Set(try scan(root).map(\.digest))
        let prefix = ReaderBookFolder.homeBooks + "/"
        let offeredPaths = Set(catalog.map { $0.path.hasPrefix(prefix) ? $0.path : prefix + $0.path })
        let manager = FileManager.default
        var conflicts = Set<String>()
        for item in catalog where target == nil || target == item.digest {
            guard !known.contains(item.digest), try await library.allowsAutomaticHomeBook(item.digest) else { continue }
            _ = try item.file(in: root)
            let path = item.path.hasPrefix(prefix) ? item.path : prefix + item.path
            let destination = try ReaderBookFolder.file(path, in: root)
            let stem = (path as NSString).deletingPathExtension
            let legacySuffix = "-" + item.digest.prefix(12)
            if stem.hasSuffix(legacySuffix) {
                let original = String(stem.dropLast(legacySuffix.count)) + "." + destination.pathExtension
                let originalURL = try ReaderBookFolder.file(original, in: root)
                // Older clients propagated conflicts using this fingerprint suffix.
                if offeredPaths.contains(original) || manager.fileExists(atPath: originalURL.path) {
                    conflicts.insert(original)
                    continue
                }
            }
            if manager.fileExists(atPath: destination.path) {
                conflicts.insert(path)
                continue
            }
            let temp = root.appending(path: ".synoread-" + UUID().uuidString)
            defer { try? manager.removeItem(at: temp) }
            try await wire.write(item.digest)
            try await wire.download(temp, bytes: item.bytes, digest: item.digest)
            try Task.checkCancellation()
            guard try ReaderLibrary.detectFormat(temp, size: item.bytes).rawValue == destination.pathExtension.lowercased()
            else { throw ReaderLANWire.Failure.invalid }
            guard !cache.values.contains(where: { $0.1.digest == item.digest }) else { continue }
            guard try await library.publishHomePeerOriginal(temp, to: destination, fingerprint: item.digest) else {
                if manager.fileExists(atPath: destination.path) { conflicts.insert(path) }
                continue
            }
            known.insert(item.digest)
            _ = try? await library.registerHomeBook(path: path, root: root, digest: item.digest, automatic: true)
            if let stamp = try? ReaderLibrary.FileStamp(destination) {
                cache[destination] = (stamp, Item(path: path, digest: item.digest, bytes: item.bytes))
            }
            await MainActor.run {
                NotificationCenter.default.post(name: ReaderBookFolder.changed, object: nil)
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
        var changed = false
        defer { if changed { NotificationCenter.default.post(name: Self.changed, object: nil) } }
        let books = Set(catalog.lazy.filter { target == nil || $0.digest == target }.map(\.digest))
        let matched = books.intersection(known)
        if !matched.isEmpty, catalog.first?.pdfHistory == true {
            try await wire.write("pdf:" + (target ?? ""))
            while let offer = try await wire.receive(PDFOffer?.self) {
                try Task.checkCancellation()
                let revision = offer.revision
                guard books.contains(revision.bookID) else { throw ReaderLANWire.Failure.invalid }
                let needed = matched.contains(revision.bookID) ? try await library.needsHomeRevision(revision, root: root) : false
                try await wire.write(needed)
                guard needed, try await wire.receive(Bool.self) else { continue }
                let temp = root.appending(path: ".synoread-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                try await wire.download(temp, bytes: revision.file.bytes, digest: revision.file.fingerprint)
                try Task.checkCancellation()
                if try await library.installHomeRevision(temp, offer: offer, root: root) { changed = true }
            }
        } else {
            try await wire.write("")
        }
        try await wire.write(target == nil)
        guard target == nil else { return conflicts }
        while true {
            let rows = try await wire.receive([ReaderBackupRecord].self)
            if rows.isEmpty { break }
            if try await library.mergeHomeReading(rows, fingerprints: matched) { changed = true }
        }
        return conflicts
    }
}
