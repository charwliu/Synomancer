import Foundation
import PDFObjectStore
import Security

private final class GMNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension PDFGMEnvelope {
    /// A full CRL with a critical issuingDistributionPoint. Supply the
    /// delegated CRL signer only when it differs from the certificate issuer.
    public struct CRLPartition: Sendable {
        fileprivate let url: URL
        fileprivate let signer: Data?
        fileprivate let delta: URL?

        public init(url: URL, signer: SecCertificate? = nil) {
            self.init(url: url, signer: signer, deltaCRL: nil)
        }

        /// The delta must have the same issuer, signing key and distribution
        /// scope as the full CRL. It is required on every refresh when set.
        public init(url: URL, signer: SecCertificate? = nil, deltaCRL: URL?) {
            self.delta = deltaCRL
            self.url = url
            self.signer = signer.map { SecCertificateCopyData($0) as Data }
        }
    }

    /// Only caller-selected endpoints are contacted. If both OCSP and CRLs
    /// are configured, both must succeed for every certificate they cover.
    public struct RevocationSource: Sendable {
        fileprivate let issuer: Data
        fileprivate let ocsp: URL?
        fileprivate let partitions: [CRLPartition]
        fileprivate let scoped: Bool
        fileprivate let delta: URL?

        public init(issuer: SecCertificate, ocsp: URL? = nil, crl: URL? = nil, deltaCRL: URL? = nil) throws {
            guard ocsp != nil || crl != nil, deltaCRL == nil || crl != nil else {
                throw PDFUnsupported("revocation source")
            }
            try self.init(issuer: issuer, ocsp: ocsp, lists: crl.map { [CRLPartition(url: $0)] } ?? [],
                          delta: deltaCRL, scoped: false)
        }

        public init(issuer: SecCertificate, ocsp: URL? = nil, partitions: [CRLPartition]) throws {
            let endpoints = partitions.map(\.url) + partitions.compactMap(\.delta)
            guard (1...32).contains(endpoints.count), Set(endpoints).count == endpoints.count
            else { throw PDFUnsupported("CRL partitions") }
            try self.init(issuer: issuer, ocsp: ocsp, lists: partitions, delta: nil, scoped: true)
        }

        private init(issuer: SecCertificate, ocsp: URL?, lists: [CRLPartition], delta: URL?, scoped: Bool) throws {
            let endpoints = lists.map(\.url) + lists.compactMap(\.delta)
            for url in endpoints + [ocsp, delta].compactMap({ $0 }) {
                guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.fragment == nil,
                      url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1") else {
                    throw PDFUnsupported("revocation URL")
                }
            }
            self.issuer = SecCertificateCopyData(issuer) as Data
            self.ocsp = ocsp
            self.partitions = lists
            self.scoped = scoped
            self.delta = delta
        }

        fileprivate func cacheKey() throws -> Data {
            // Bind the snapshot to the endpoints and signer pins without
            // writing URLs or certificates into the cache.
            let mixed = partitions.contains { $0.delta != nil }
            let kind: UInt8 = mixed ? 2 : (scoped ? 1 : 0)
            var fields = [issuer, Data([kind]), Data((delta?.absoluteString ?? "").utf8)]
            for part in partitions {
                fields.append(Data(part.url.absoluteString.utf8))
                fields.append(part.signer ?? Data())
            }
            if mixed {
                fields.append(contentsOf: partitions.map { Data(($0.delta?.absoluteString ?? "").utf8) })
            }
            return try JSONEncoder().encode(fields)
        }
    }

    /// Reuse one service for a trust domain. Updates run on demand or in
    /// a caller-owned cancellable task. Pass a private directory to persist signed CRLs.
    public actor RevocationService {
        private struct Cached {
            let record: GMCache.Snapshot
            let statuses: [GMEnvelope.CRLStatus]

            init(_ record: GMCache.Snapshot, source: RevocationSource) throws {
                guard record.lists.count == source.partitions.count, record.fetched <= Date(),
                      (record.delta != nil) == (source.delta != nil),
                      Set(record.partitionDeltas?.keys.map { $0 } ?? []) ==
                        Set(source.partitions.indices.filter { source.partitions[$0].delta != nil }),
                      record.allLists.reduce(0, { $0 + $1.count }) <= 8 << 20
                else { throw PDFUnsupported("CRL snapshot") }
                self.record = record
                statuses = try source.partitions.indices.map { i in
                    let part = source.partitions[i]
                    let status = try GMEnvelope.checkLists(base: record.lists[i], delta: record.change(at: i), subject: nil,
                        issuer: part.signer ?? source.issuer, date: record.fetched,
                        scoped: source.scoped, delegated: part.signer != nil)
                    guard status.number != nil else { throw PDFUnsupported("missing CRL number") }
                    return status
                }
            }

            func checkProgress(from old: Cached?) throws {
                guard let old else { return }
                for i in statuses.indices {
                    let prior = old.statuses[i], current = statuses[i]
                    guard prior.scope == current.scope, let previous = prior.number, let next = current.number,
                          let oldBase = prior.baseNumber, let newBase = current.baseNumber,
                          newBase >= oldBase, next >= previous,
                          newBase != oldBase || record.lists[i] == old.record.lists[i],
                          next != previous || record.change(at: i) == old.record.change(at: i) else {
                        throw PDFUnsupported("CRL rollback or scope change")
                    }
                }
            }
        }

        private let disk: GMCache?
        private let sources: [Data: RevocationSource]
        private let interval: TimeInterval
        private let session: URLSession
        private var cache = [Data: Cached]()
        private var invalid = Set<Data>()

        public init(sources: [RevocationSource], refreshInterval: TimeInterval = 3600,
                    cacheDirectory: URL? = nil) throws {
            guard (1...32).contains(sources.count), (0...86400).contains(refreshInterval),
                  Set(sources.map(\.issuer)).count == sources.count else { throw PDFUnsupported("revocation policy") }
            self.sources = Dictionary(uniqueKeysWithValues: sources.map { ($0.issuer, $0) })
            disk = try cacheDirectory.map(GMCache.init)
            interval = refreshInterval
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 20
            session = URLSession(configuration: config, delegate: GMNoRedirect(), delegateQueue: nil)
        }

        deinit { session.invalidateAndCancel() }

        private func fetch(_ url: URL, request: Data? = nil) async throws -> Data {
            try Task.checkCancellation()
            var message = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let limit = request == nil ? 8 << 20 : 1 << 20
            if let request {
                message.httpMethod = "POST"
                message.httpBody = request
                message.setValue("application/ocsp-request", forHTTPHeaderField: "Content-Type")
                message.setValue("application/ocsp-response", forHTTPHeaderField: "Accept")
            }
            let (stream, response) = try await session.bytes(for: message)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.expectedContentLength <= limit else { throw PDFUnsupported("revocation response") }
            var data = Data()
            for try await byte in stream {
                guard data.count < limit else { throw PDFUnsupported("revocation response size") }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        }

        private func update(_ source: RevocationSource, force: Bool) async throws {
            let issuer = source.issuer
            let key = try source.cacheKey()
            var accepted = false
            defer { if !accepted { invalid.insert(issuer) } }
            if let disk, let saved = try disk.transaction(key, { $0 }) {
                let prior = try Cached(saved, source: source)
                try prior.checkProgress(from: cache[issuer])
                cache[issuer] = prior
                if saved.invalid { invalid.insert(issuer) }
            }
            let now = Date()
            if !force, !invalid.contains(issuer), let prior = cache[issuer], now >= prior.record.fetched,
               now.timeIntervalSince(prior.record.fetched) < interval,
               prior.statuses.allSatisfy({ $0.expires.timeIntervalSince(now) > 60 }) {
                accepted = true
                return
            }
            do {
                var lists = [Data](), budget = 8 << 20
                var changes = [Int: Data]()
                for (i, part) in source.partitions.enumerated() {
                    let data = try await fetch(part.url)
                    budget -= data.count
                    guard budget >= 0 else { throw PDFUnsupported("CRL size") }
                    lists.append(data)
                    if let endpoint = part.delta {
                        let change = try await fetch(endpoint)
                        budget -= change.count
                        guard budget >= 0 else { throw PDFUnsupported("CRL size") }
                        changes[i] = change
                    }
                }
                var delta: Data?
                if let endpoint = source.delta { delta = try await fetch(endpoint) }
                let record = GMCache.Snapshot(lists: lists, delta: delta, fetched: Date(),
                                              partitionDeltas: changes.isEmpty ? nil : changes)
                let fresh = try Cached(record, source: source)
                try fresh.checkProgress(from: cache[issuer])
                try disk?.transaction(key) { saved in
                    try fresh.checkProgress(from: saved.map { try Cached($0, source: source) })
                    saved = fresh.record
                }
                cache[issuer] = fresh
                invalid.remove(issuer)
                accepted = true
            } catch {
                try disk?.transaction(key) { $0?.invalid = true }
                throw error
            }
        }

        /// Refresh configured lists now. Failed sources cannot serve their previous snapshot.
        public func refresh() async throws {
            var failure: Error?
            for source in sources.values {
                try Task.checkCancellation()
                guard !source.partitions.isEmpty else { continue }
                do { try await update(source, force: true) }
                catch { failure = error }
            }
            if let failure { throw failure }
        }

        /// Run in a task owned by the caller. Cancellation stops polling.
        /// OCSP is always queried with a fresh nonce at verification time.
        public func runAutomaticUpdates() async {
            guard sources.values.contains(where: { !$0.partitions.isEmpty }) else { return }
            while !Task.isCancelled {
                do { try await refresh() }
                catch { if Task.isCancelled { return } }
                let remaining = cache.values.flatMap(\.statuses).map { $0.expires.timeIntervalSinceNow }.min() ?? interval
                let delay = max(1, min(interval, remaining > 60 ? remaining - 60 : 60))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }

        fileprivate func check(_ paths: [[Data]]) async throws {
            var checked = Set<[Data]>()
            var updated = Set<Data>()
            var responses = [(Data, Data, [Data])]()
            for path in paths {
                guard path.count >= 2 else { throw PDFUnsupported("certificate path") }
                for i in 0..<(path.count - 1) {
                    let subject = path[i], issuer = path[i + 1]
                    let chain = Array(path[i...])
                    guard checked.insert(chain).inserted else { continue }
                    guard let source = sources[issuer] else { throw PDFUnsupported("missing revocation source") }
                    if let url = source.ocsp {
                        let request = try GMEnvelope.requestOCSP(subject: subject, issuer: issuer)
                        let reply = try await fetch(url, request: request)
                        responses.append((request, reply, chain))
                    }
                    if !source.partitions.isEmpty, updated.insert(issuer).inserted {
                        try await update(source, force: false)
                    }
                }
            }
            // No suspension from this point. All signers use the same latest
            // list for each issuer, even if another task refreshed it in flight.
            try Task.checkCancellation()
            for (request, reply, chain) in responses {
                try GMEnvelope.verifyOCSP(request: request, response: reply, path: chain)
            }
            for path in checked where updated.contains(path[1]) {
                guard !invalid.contains(path[1]), let entry = cache[path[1]]?.record else {
                    throw PDFUnsupported("unavailable certificate status")
                }
                if sources[path[1]]?.scoped == true {
                    var delegates = Set<Data>(), lists = [Data]()
                    for issuer in path.dropFirst() {
                        guard let source = sources[issuer], !source.partitions.isEmpty,
                              let group = cache[issuer]?.record, !invalid.contains(issuer)
                        else { throw PDFUnsupported("incomplete CRL path") }
                        delegates.formUnion(source.partitions.compactMap(\.signer))
                        lists += group.allLists
                    }
                    try GMEnvelope.checkScoped(path: path, delegates: Array(delegates), lists: lists)
                } else if try GMEnvelope.checkLists(base: entry.lists[0], delta: entry.delta,
                                                    subject: path[0], issuer: path[1]).revoked {
                    throw PDFUnsupported("revoked certificate")
                }
            }
        }
    }

    public static func verify(_ data: Data, signers: [SecCertificate], anchors: [SecCertificate],
                              revocation: RevocationService, detachedContent: Data? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> VerifiedContent {
        let policy: GMEnvelope.Policy = (signers, anchors, [], Date(), true)
        let result = try GMEnvelope.verify(data, policy: policy, detachedContent: detachedContent)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return VerifiedContent(result)
    }

    public static func openAndVerify(_ data: Data, with identity: PDFRecipientIdentity, signers: [SecCertificate],
                                     anchors: [SecCertificate], revocation: RevocationService, cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> VerifiedContent {
        let policy: GMEnvelope.Policy = (signers, anchors, [], Date(), true)
        guard let result = try? GMEnvelope.read(data, with: identity.credential, cipher: cipher.method, policy: policy)
        else { throw PDFUnsupported("GM envelope authentication") }
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return VerifiedContent(result)
    }
}
