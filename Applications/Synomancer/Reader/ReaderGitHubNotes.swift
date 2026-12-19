import CryptoKit
import Foundation

struct ReaderGitHubBinding: Codable, Equatable, Sendable {
    let owner: String
    let repository: String
    let branch: String
    let folder: String
    var repositoryID: String
    var credentialID: UUID
    var automatic: Bool

    var name: String { owner + "/" + repository }
    var key: String { ReaderNoteGitCommit.digest(Data((repositoryID + "\n" + branch + "\n" + folder).utf8)) }
    var privateKeyAccount: String { "reader.github.private." + key }
    var credentialAccount: String { "reader.github." + credentialID.uuidString }

    init(repository: String, branch: String, folder: String, automatic: Bool) throws {
        let path = repository.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        func component(_ text: String) -> Bool {
            !text.isEmpty && text.count <= 100 && text != "." && text != ".."
                && text.unicodeScalars.allSatisfy(allowed.contains)
        }
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let branches = branch.split(separator: "/", omittingEmptySubsequences: false)
        let folder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.count == 2, path.allSatisfy({ component(String($0)) }),
              branch.utf8.count <= 200, branches.allSatisfy({ component(String($0)) }),
              !branch.contains(".."), !branch.hasSuffix(".lock"),
              component(folder), !folder.hasPrefix(".") else { throw ReaderGitHubError.invalidBinding }
        owner = String(path[0])
        self.repository = String(path[1])
        self.branch = branch
        self.folder = folder
        self.automatic = automatic
        repositoryID = ""
        credentialID = UUID()
    }
}

struct ReaderNoteGitCommit: Codable, Equatable, Sendable {
    let noteID: UUID
    let repository: String
    let commit: String
    let markdownDigest: String

    var id: String { Self.digest(Data("\(noteID.uuidString):\(repository):\(commit):\(markdownDigest)".utf8)) }
    var valid: Bool {
        ReaderCloudMerge.isFingerprint(repository) && ReaderCloudMerge.isFingerprint(markdownDigest)
            && ReaderNoteRevision.isGitCommit(commit)
    }

    init(note: ReaderNoteRevision, repository: String, commit: String) {
        noteID = note.noteID
        self.repository = repository
        self.commit = commit
        markdownDigest = Self.hex(note.sourceDigest)
    }

    static func digest(_ source: Data) -> String { hex(SHA256.hash(data: source)) }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

enum ReaderGitHubError: LocalizedError {
    case invalidBinding, credentials, privateRepository, repositoryChanged, branchUnavailable, invalidResponse, branchMoved, changed
    case privateKey, privateKeyChanged
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidBinding: String(appLocalized: "Enter owner/repository, an existing branch, and a folder name.")
        case .credentials: String(appLocalized: "Enter a GitHub access token with write access to the private repository.")
        case .privateRepository: String(appLocalized: "GitHub note sync requires a private repository.")
        case .repositoryChanged: String(appLocalized: "This repository no longer matches the saved binding.")
        case .branchUnavailable: String(appLocalized: "Create the GitHub branch with an initial commit before connecting.")
        case .invalidResponse: String(appLocalized: "The GitHub response or Markdown file could not be verified.")
        case .branchMoved: String(appLocalized: "GitHub rejected the commit. Check branch permissions or sync again if another client updated it.")
        case .changed: String(appLocalized: "The GitHub binding changed during sync.")
        case .privateKey: String(appLocalized: "Enter the same X25519 private key on both devices.")
        case .privateKeyChanged: String(appLocalized: "A different private key is already saved for this repository.")
        case .http(let status): String(appLocalized: "GitHub returned HTTP \(status).")
        }
    }
}

struct ReaderGitHubNotesClient: Sendable {
    enum ObjectFormat: String, Decodable, Sendable {
        case sha1, sha256
    }

    struct Head: Sendable {
        let repositoryID: String
        let commit: String
        let tree: String
    }

    struct RemoteNote: Sendable {
        let id: UUID
        let markdown: Data
        let metadata: Data?
        let fingerprint: String
        var privateNote = false
    }

    struct Publication: Sendable {
        let note: ReaderNoteRevision
        let files: [String: Data]
        let fingerprint: String

        fileprivate init(note: ReaderNoteRevision, files: [String: Data], fingerprint: String) {
            self.note = note
            self.files = files
            self.fingerprint = fingerprint
        }
    }

    private static let pkcs8Prefix = Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03,
                                           0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20])
    private static let encryptedLimit = ReaderNoteRevision.maximumPayloadBytes + 49

    static func privateKey(_ text: String) throws -> Curve25519.KeyAgreement.PrivateKey? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let base64 = text.replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
            .filter { !$0.isWhitespace }
        guard let bytes = Data(base64Encoded: base64), bytes.count == pkcs8Prefix.count + 32,
              bytes.starts(with: pkcs8Prefix) else { throw ReaderGitHubError.privateKey }
        return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes.suffix(32))
    }

    static func newPrivateKey() -> String {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let der = pkcs8Prefix + key.rawRepresentation
        return der.base64EncodedString()
    }

    private static func associatedData(_ id: UUID) -> Data {
        Data(("Synomancer private note v1:" + id.uuidString).utf8)
    }

    static func sealed(_ note: ReaderNoteRevision, key: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        guard note.isPrivate else { throw ReaderGitHubError.invalidResponse }
        let json = try note.encodedForStorage()
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: associatedData(note.noteID))
        return Data([1]) + sender.encapsulatedKey + (try sender.seal(json))
    }

    static func opened(_ bytes: Data, id: UUID, key: Curve25519.KeyAgreement.PrivateKey) throws -> ReaderNoteRevision {
        guard bytes.first == 1, (49...encryptedLimit).contains(bytes.count)
        else { throw ReaderGitHubError.invalidResponse }
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: associatedData(id), encapsulatedKey: Data(bytes.dropFirst().prefix(32)))
        let json = try recipient.open(bytes.dropFirst(33))
        let note = try JSONDecoder().decode(ReaderNoteRevision.self, from: json)
        guard note.noteID == id, note.isPrivate else { throw ReaderGitHubError.invalidResponse }
        try note.validate()
        return note
    }

    struct Snapshot: Sendable {
        let head: String
        let notes: [RemoteNote]
        /// Managed paths that exist but are unsafe or unreadable must never be overwritten.
        let blocked: Set<UUID>
        var privateKeyMismatch = false
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let data: Value?
        let errors: [Failure]?
    }
    private struct Failure: Decodable { let message: String }
    private struct RepositoryResponse: Decodable {
        struct Repository: Decodable {
            struct Ref: Decodable {
                struct Target: Decodable {
                    struct Tree: Decodable { let oid: String }
                    let oid: String
                    let tree: Tree?
                }
                let target: Target?
            }
            let id: String
            let visibility: String
            let viewerPermission: String?
            let ref: Ref?
        }
        let repository: Repository?
    }
    private struct TreeResponse: Decodable {
        struct Entry: Decodable {
            let path: String
            let mode: String
            let type: String
            let sha: String
            let size: Int?
        }
        let tree: [Entry]
        let truncated: Bool
    }
    private struct CommitResponse: Decodable {
        struct Mutation: Decodable {
            struct Commit: Decodable { let oid: String }
            let commit: Commit?
        }
        let createCommitOnBranch: Mutation?
    }
    private struct ObjectFormatResponse: Decodable {
        let hashAlgorithm: ObjectFormat

        enum CodingKeys: String, CodingKey {
            case hashAlgorithm = "hash_algorithm"
        }
    }

    private let binding: ReaderGitHubBinding
    private let token: String
    private let session: URLSession

    init(binding: ReaderGitHubBinding, token: String, session: URLSession = .shared) {
        self.binding = binding
        self.token = token
        self.session = session
    }

    func head() async throws -> Head {
        let query = """
            query($owner:String!,$name:String!,$branch:String!) {
              repository(owner:$owner,name:$name) {
                id visibility viewerPermission
                ref(qualifiedName:$branch) { target { oid ... on Commit { tree { oid } } } }
              }
            }
            """
        let reply: Envelope<RepositoryResponse> = try await graph(query, variables: [
            "owner": binding.owner, "name": binding.repository, "branch": "refs/heads/" + binding.branch
        ])
        guard let repository = reply.data?.repository else { throw ReaderGitHubError.credentials }
        guard repository.visibility == "PRIVATE" else { throw ReaderGitHubError.privateRepository }
        guard binding.repositoryID.isEmpty || binding.repositoryID == repository.id
        else { throw ReaderGitHubError.repositoryChanged }
        guard ["ADMIN", "MAINTAIN", "WRITE"].contains(repository.viewerPermission ?? "")
        else { throw ReaderGitHubError.credentials }
        guard let target = repository.ref?.target, let tree = target.tree,
              ReaderNoteRevision.isGitCommit(target.oid), ReaderNoteRevision.isGitCommit(tree.oid)
        else { throw ReaderGitHubError.branchUnavailable }
        return Head(repositoryID: repository.id, commit: target.oid, tree: tree.oid)
    }

    func objectFormat() async throws -> ObjectFormat {
        let request = try makeRequest(path: "/repos/" + binding.name + "/hash-algorithm")
        let data = try await send(request, limit: 4096)
        return try JSONDecoder().decode(ObjectFormatResponse.self, from: data).hashAlgorithm
    }

    func snapshot(at head: Head, known: [UUID: String], key: Curve25519.KeyAgreement.PrivateKey?) async throws -> Snapshot {
        let root = try await tree(head.tree)
        guard let directory = root.first(where: { $0.path == binding.folder }) else {
            return Snapshot(head: head.commit, notes: [], blocked: Set(known.keys))
        }
        guard directory.type == "tree" else { throw ReaderGitHubError.invalidResponse }
        let children = try await tree(directory.sha)
        let files = Dictionary(children.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var notes: [RemoteNote] = []
        var present = Set<UUID>()
        var blocked = Set<UUID>()
        for entry in children where entry.path.hasSuffix(".md") {
            guard let id = UUID(uuidString: String(entry.path.dropLast(3))) else { continue }
            let filename = ReaderMarkdownWorkspace.filename(for: id)
            guard present.insert(id).inserted, entry.path == filename,
                  entry.type == "blob", ["100644", "100755"].contains(entry.mode),
                  let size = entry.size, (0...ReaderNoteRevision.maximumBodyBytes).contains(size) else {
                blocked.insert(id)
                continue
            }
            let metadata = files[Self.metadataName(id)]
            if let metadata, metadata.type != "blob" || metadata.mode != "100644"
                || metadata.size.map({ $0 > ReaderNoteRevision.maximumPayloadBytes }) != false {
                blocked.insert(id)
                continue
            }
            let fingerprint = entry.sha + ":" + (metadata?.sha ?? "")
            if known[id] == fingerprint { continue }
            let bytes = try await blob(entry.sha, limit: ReaderNoteRevision.maximumBodyBytes)
            guard bytes.count == size, String(data: bytes, encoding: .utf8) != nil else {
                blocked.insert(id)
                continue
            }
            let manifest = if let metadata {
                try await blob(metadata.sha, limit: ReaderNoteRevision.maximumPayloadBytes)
            } else { nil as Data? }
            notes.append(.init(id: id, markdown: bytes, metadata: manifest, fingerprint: fingerprint))
        }
        var verifiedPrivateKey = false
        var privateKeyMismatch = false
        for entry in children where entry.path.hasSuffix(".synonote") {
            guard let id = UUID(uuidString: String(entry.path.dropLast(".synonote".count))) else { continue }
            guard present.insert(id).inserted, entry.path == Self.privateFilename(id),
                  entry.type == "blob", entry.mode == "100644", let size = entry.size,
                  (49...Self.encryptedLimit).contains(size), let key else {
                blocked.insert(id)
                privateKeyMismatch = true
                continue
            }
            let fingerprint = entry.sha
            if known[id] == fingerprint, verifiedPrivateKey { continue }
            let bytes = try await blob(entry.sha, limit: Self.encryptedLimit)
            guard let revision = try? Self.opened(bytes, id: id, key: key), bytes.count == size else {
                blocked.insert(id)
                privateKeyMismatch = true
                continue
            }
            verifiedPrivateKey = true
            if known[id] == fingerprint { continue }
            notes.append(.init(id: id, markdown: revision.source, metadata: try Self.metadata(for: revision),
                               fingerprint: fingerprint, privateNote: true))
        }
        for entry in children where entry.path.hasPrefix(".synomancer-") && entry.path.hasSuffix(".json") {
            let id = UUID(uuidString: String(entry.path.dropFirst(".synomancer-".count).dropLast(5)))
            if let id, files[ReaderMarkdownWorkspace.filename(for: id)] == nil { blocked.insert(id) }
        }
        return Snapshot(head: head.commit, notes: notes.filter { !blocked.contains($0.id) },
                        blocked: blocked.union(known.keys.filter { !present.contains($0) }),
                        privateKeyMismatch: privateKeyMismatch)
    }

    func push(_ publications: [Publication], expecting head: String) async throws -> String {
        guard !publications.isEmpty, ReaderNoteRevision.isGitCommit(head) else { throw ReaderGitHubError.invalidResponse }
        let query = """
            mutation($input:CreateCommitOnBranchInput!) {
              createCommitOnBranch(input:$input) { commit { oid } }
            }
            """
        let additions = publications.flatMap { publication in
            publication.files.sorted(by: { $0.key < $1.key }).map {
                ["path": binding.folder + "/" + $0.key, "contents": $0.value.base64EncodedString()]
            }
        }
        let reply: Envelope<CommitResponse> = try await graph(query, variables: ["input": [
            "branch": ["repositoryNameWithOwner": binding.name, "branchName": binding.branch],
            "expectedHeadOid": head,
            "message": ["headline": "Sync Markdown notes from Synomancer"],
            "fileChanges": ["additions": additions]
        ]])
        guard let oid = reply.data?.createCommitOnBranch?.commit?.oid,
              ReaderNoteRevision.isGitCommit(oid) else { throw ReaderGitHubError.branchMoved }
        return oid
    }

    static func publication(_ note: ReaderNoteRevision, key: Curve25519.KeyAgreement.PrivateKey?,
                            objectFormat: ObjectFormat) throws -> Publication {
        func blobOID(_ body: Data) -> String {
            let blob = Data("blob \(body.count)\u{0}".utf8) + body
            switch objectFormat {
            case .sha1: return Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            case .sha256: return ReaderNoteGitCommit.digest(blob)
            }
        }
        if note.isPrivate {
            guard let key else { throw ReaderGitHubError.privateKey }
            let bytes = try sealed(note, key: key.publicKey)
            return Publication(note: note, files: [privateFilename(note.noteID): bytes], fingerprint: blobOID(bytes))
        }
        let descriptor = try metadata(for: note)
        return Publication(note: note,
                           files: [ReaderMarkdownWorkspace.filename(for: note.noteID): note.source,
                                   metadataName(note.noteID): descriptor],
                           fingerprint: blobOID(note.source) + ":" + blobOID(descriptor))
    }

    private static func privateFilename(_ id: UUID) -> String { id.uuidString + ".synonote" }

    static func metadata(for revision: ReaderNoteRevision) throws -> Data {
        let encoded = try JSONEncoder().encode(revision)
        guard var json = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw ReaderGitHubError.invalidResponse
        }
        json.removeValue(forKey: "source")
        return try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
    }

    static func publishedRevision(from entry: RemoteNote) throws -> ReaderNoteRevision? {
        guard let bytes = entry.metadata,
              var json = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return nil }
        json["source"] = entry.markdown.base64EncodedString()
        let payload = try JSONSerialization.data(withJSONObject: json)
        guard let revision = try? JSONDecoder().decode(ReaderNoteRevision.self, from: payload),
              revision.noteID == entry.id, revision.isPrivate == entry.privateNote, (try? revision.validate()) != nil else { return nil }
        return revision
    }

    private static func metadataName(_ id: UUID) -> String { ".synomancer-" + id.uuidString + ".json" }

    private func graph<T: Decodable>(_ query: String, variables: [String: Any]) async throws -> T {
        var request = try makeRequest(path: "/graphql")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        return try JSONDecoder().decode(T.self, from: await send(request, limit: 1024 * 1024))
    }

    private func tree(_ oid: String) async throws -> [TreeResponse.Entry] {
        guard ReaderNoteRevision.isGitCommit(oid) else { throw ReaderGitHubError.invalidResponse }
        let request = try makeRequest(path: "/repos/" + binding.name + "/git/trees/" + oid)
        let reply = try JSONDecoder().decode(TreeResponse.self, from: await send(request, limit: 8 * 1024 * 1024))
        guard !reply.truncated else { throw ReaderGitHubError.invalidResponse }
        return reply.tree
    }

    private func blob(_ oid: String, limit: Int) async throws -> Data {
        guard ReaderNoteRevision.isGitCommit(oid) else { throw ReaderGitHubError.invalidResponse }
        var request = try makeRequest(path: "/repos/" + binding.name + "/git/blobs/" + oid)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        return try await send(request, limit: limit)
    }

    private func makeRequest(path: String) throws -> URLRequest {
        guard !token.isEmpty else { throw ReaderGitHubError.credentials }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = path
        guard let url = components.url else { throw ReaderGitHubError.invalidBinding }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Synomancer", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest, limit: Int) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host == "api.github.com"
        else { throw ReaderGitHubError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw ReaderGitHubError.http(http.statusCode) }
        guard data.count <= limit else { throw ReaderGitHubError.invalidResponse }
        return data
    }
}

struct ReaderGitHubCheckpoint: Codable, Sendable {
    let revision: UUID
    let fingerprint: String
}

enum ReaderGitHubReconciliation {
    struct Plan: Sendable {
        var uploads: [ReaderNoteRevision] = []
        var imported = 0
        var conflicts = 0
        var skipped = 0
    }

    static func prepare(_ snapshot: ReaderGitHubNotesClient.Snapshot, binding: ReaderGitHubBinding,
                        canEncrypt: Bool, database: ReaderDatabase) throws -> Plan {
        try database.transaction {
            guard try database.githubBinding() == binding else { throw ReaderGitHubError.changed }
            var checkpoint = try database.gitHubCheckpoint(for: binding.key)
            var revisions = try database.read(.noteRevision, as: ReaderNoteRevision.self)
            var notes = Dictionary(uniqueKeysWithValues: try ReaderPersonalNote.grouped(revisions).map { ($0.id, $0) })
            var byID = Dictionary(uniqueKeysWithValues: revisions.map { ($0.id, $0) })
            var plan = Plan(skipped: snapshot.blocked.count)
            var blocked = snapshot.blocked
            for entry in snapshot.notes {
                guard try database.notePhase(entry.id) == .active else {
                    if blocked.insert(entry.id).inserted { plan.skipped += 1 }
                    continue
                }
                let local = notes[entry.id]
                if let local, local.versions.contains(where: { $0.isPrivate != entry.privateNote }) {
                    if blocked.insert(entry.id).inserted { plan.skipped += 1 }
                    continue
                }
                let previous = checkpoint[entry.id].flatMap { byID[$0.revision] }
                let published = try ReaderGitHubNotesClient.publishedRevision(from: entry)
                let revision: ReaderNoteRevision
                if let published, let saved = byID[published.id], saved != published {
                    if blocked.insert(entry.id).inserted { plan.skipped += 1 }
                    continue
                } else if let published, let previous, let local, local.versions.count == 1,
                          local.current.id == previous.id, published.id != previous.id,
                          byID[published.id] != nil,
                          published.source != previous.source || published.title != previous.title {
                    // A Git revert is a new edit against the last synchronized revision.
                    revision = try ReaderNoteRevision(noteID: entry.id, parents: [previous], title: published.title,
                                                      source: entry.markdown, privateNote: entry.privateNote)
                } else if let published {
                    revision = published
                } else if entry.privateNote {
                    if blocked.insert(entry.id).inserted { plan.skipped += 1 }
                    continue
                } else if let local, let matching = local.versions.first(where: { $0.source == entry.markdown }) {
                    revision = matching
                } else {
                    let title = previous?.title ?? local?.current.title ?? String(appLocalized: "Untitled Note")
                    revision = try ReaderNoteRevision(noteID: entry.id, parents: previous.map { [$0] } ?? [],
                                                      title: title, source: entry.markdown)
                }
                if byID[revision.id] == nil {
                    try database.savePayload(revision.encodedForStorage(), kind: .noteRevision, id: revision.id.uuidString)
                    revisions.append(revision)
                    byID[revision.id] = revision
                    plan.imported += 1
                }
                checkpoint[entry.id] = .init(revision: revision.id, fingerprint: entry.fingerprint)
                try saveCommit(.init(note: revision, repository: binding.key, commit: snapshot.head), database: database)
            }
            notes = Dictionary(uniqueKeysWithValues: try ReaderPersonalNote.grouped(revisions).map { ($0.id, $0) })
            for note in notes.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
                guard !blocked.contains(note.id), try database.notePhase(note.id) == .active else { continue }
                guard note.versions.count == 1 else {
                    plan.conflicts += 1
                    continue
                }
                let revision = note.current
                if revision.isPrivate, !canEncrypt || snapshot.privateKeyMismatch {
                    plan.skipped += 1
                    continue
                }
                guard checkpoint[note.id]?.revision != revision.id else { continue }
                plan.uploads.append(revision)
            }
            try database.saveGitHubCheckpoint(checkpoint, for: binding.key)
            return plan
        }
    }

    static func confirm(_ publications: [ReaderGitHubNotesClient.Publication], commit: String, binding: ReaderGitHubBinding,
                        database: ReaderDatabase) throws {
        try database.transaction {
            guard try database.githubBinding() == binding else { throw ReaderGitHubError.changed }
            var checkpoint = try database.gitHubCheckpoint(for: binding.key)
            for published in publications {
                let note = published.note
                checkpoint[note.noteID] = .init(revision: note.id, fingerprint: published.fingerprint)
                try saveCommit(.init(note: note, repository: binding.key, commit: commit), database: database)
            }
            try database.saveGitHubCheckpoint(checkpoint, for: binding.key)
        }
    }

    private static func saveCommit(_ link: ReaderNoteGitCommit, database: ReaderDatabase) throws {
        guard link.valid else { throw ReaderGitHubError.invalidResponse }
        if try database.read(.noteGitCommit, id: link.id, as: ReaderNoteGitCommit.self) == nil {
            try database.save(link, kind: .noteGitCommit, id: link.id)
        }
    }
}
