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
        fileprivate let urls: [URL]
        fileprivate let deltaURLs: [URL]
        fileprivate let signer: Data?
        fileprivate var delta: URL? { deltaURLs.first }

        public init(url: URL, signer: SecCertificate? = nil) {
            self.init(url: url, signer: signer, deltaCRL: nil)
        }

        /// The delta must have the same issuer, signing key and distribution
        /// scope as the full CRL. It is required on every refresh when set.
        public init(url: URL, signer: SecCertificate? = nil, deltaCRL: URL?) {
            urls = [url]
            deltaURLs = deltaCRL.map { [$0] } ?? []
            self.signer = signer.map { SecCertificateCopyData($0) as Data }
        }

        /// Multiple versions of one scope. All configured URLs are required.
        public init(urls: [URL], signer: SecCertificate? = nil, deltaCRLs: [URL] = []) throws {
            guard !urls.isEmpty else { throw PDFUnsupported("missing complete CRL") }
            self.urls = urls
            self.deltaURLs = deltaCRLs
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
            guard !partitions.isEmpty else { throw PDFUnsupported("CRL partitions") }
            try self.init(issuer: issuer, ocsp: ocsp, lists: partitions, delta: nil, scoped: true)
        }

        public init(issuer: SecCertificate, ocsp: URL? = nil, crls: [URL], deltaCRLs: [URL] = []) throws {
            if crls.count == 1 && deltaCRLs.count <= 1 {
                try self.init(issuer: issuer, ocsp: ocsp, crl: crls[0], deltaCRL: deltaCRLs.first)
                return
            }
            let part = try CRLPartition(urls: crls, deltaCRLs: deltaCRLs)
            try self.init(issuer: issuer, ocsp: ocsp, lists: [part], delta: nil, scoped: false)
        }

        fileprivate let versioned: Bool

        private init(issuer: SecCertificate, ocsp: URL?, lists: [CRLPartition], delta: URL?, scoped: Bool) throws {
            let endpoints = lists.flatMap { $0.urls + $0.deltaURLs } + [delta].compactMap { $0 }
            guard Set(endpoints).count == endpoints.count else { throw PDFUnsupported("duplicate CRL source") }
            for url in endpoints + [ocsp].compactMap({ $0 }) {
                guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.fragment == nil,
                      url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1") else {
                    throw PDFUnsupported("revocation URL")
                }
            }
            self.issuer = SecCertificateCopyData(issuer) as Data
            self.ocsp = ocsp
            self.partitions = lists
            versioned = lists.contains { $0.urls.count > 1 || $0.deltaURLs.count > 1 }
            self.scoped = scoped
            self.delta = delta
        }

        fileprivate func cacheKey() throws -> Data {
            // Bind the snapshot to the endpoints and signer pins without
            // writing URLs or certificates into the cache.
            if versioned {
                var fields = [[issuer, Data([scoped ? 4 : 3])]]
                for part in partitions {
                    fields.append([part.signer ?? Data()])
                    fields.append(part.urls.map(\.absoluteString).sorted().map { Data($0.utf8) })
                    fields.append(part.deltaURLs.map(\.absoluteString).sorted().map { Data($0.utf8) })
                }
                return try JSONEncoder().encode(fields)
            }
            let mixed = partitions.contains { $0.delta != nil }
            let kind: UInt8 = mixed ? 2 : (scoped ? 1 : 0)
            var fields = [issuer, Data([kind]), Data((delta?.absoluteString ?? "").utf8)]
            for part in partitions {
                fields.append(Data(part.urls[0].absoluteString.utf8))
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

            init(_ raw: GMCache.Snapshot, source: RevocationSource, limit: Int) throws {
                var remaining = limit
                for data in raw.allLists {
                    guard data.count <= remaining else { throw PDFUnsupported("CRL size") }
                    remaining -= data.count
                }
                guard raw.fetched <= Date() else { throw PDFUnsupported("CRL date") }
                var inputs = raw.lists[...], bases = [Data](), changes = [Int: Data]()
                if source.versioned {
                    // Versioned snapshots retain all signed DER inputs. Older
                    // snapshots stored the deltas in separate fields.
                    guard raw.delta == nil, raw.partitionDeltas == nil else { throw PDFUnsupported("CRL snapshot") }
                } else {
                    guard raw.lists.count == source.partitions.count, (raw.delta != nil) == (source.delta != nil),
                          Set(raw.partitionDeltas?.keys.map { $0 } ?? []) ==
                            Set(source.partitions.indices.filter { source.partitions[$0].delta != nil })
                    else { throw PDFUnsupported("CRL snapshot") }
                }
                for (i, part) in source.partitions.enumerated() {
                    let count = part.urls.count + (source.versioned ? part.deltaURLs.count : 0)
                    guard inputs.count >= count else { throw PDFUnsupported("CRL snapshot") }
                    let group = inputs.prefix(count)
                    inputs = inputs.dropFirst(count)
                    if group.count == 1 && raw.change(at: i) == nil {
                        bases.append(group[group.startIndex])
                        continue
                    }
                    let deltas = source.versioned ? Array(group.dropFirst(part.urls.count)) : [raw.change(at: i)].compactMap { $0 }
                    let (base, change) = try GMEnvelope.currentLists(
                        full: Array(group.prefix(part.urls.count)), deltas: deltas,
                        issuer: part.signer ?? source.issuer, date: raw.fetched)
                    bases.append(base)
                    changes[i] = change
                }
                guard inputs.isEmpty else { throw PDFUnsupported("CRL snapshot") }
                let record = GMCache.Snapshot(lists: bases, delta: source.scoped ? nil : changes[0], fetched: raw.fetched,
                                              partitionDeltas: source.scoped ? changes : nil)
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

        private let limit: Int
        private let disk: GMCache?
        private let sources: [Data: RevocationSource]
        private let interval: TimeInterval
        private let session: URLSession
        private var cache = [Data: Cached]()
        private var invalid = Set<Data>()

        public init(sources: [RevocationSource], refreshInterval: TimeInterval = 3600,
                    cacheDirectory: URL? = nil) throws {
            try self.init(sources: sources, refreshInterval: refreshInterval, cacheDirectory: cacheDirectory,
                          maximumCRLBytes: Int(ProcessInfo.processInfo.physicalMemory / 32))
        }

        /// Aggregate DER byte budget per issuer, including historical versions.
        public init(sources: [RevocationSource], refreshInterval: TimeInterval = 3600,
                    cacheDirectory: URL? = nil, maximumCRLBytes: Int) throws {
            guard !sources.isEmpty, maximumCRLBytes > 0, (0...86400).contains(refreshInterval),
                  Set(sources.map(\.issuer)).count == sources.count else { throw PDFUnsupported("revocation policy") }
            self.sources = Dictionary(uniqueKeysWithValues: sources.map { ($0.issuer, $0) })
            limit = maximumCRLBytes
            disk = try cacheDirectory.map { try GMCache($0, limit: maximumCRLBytes) }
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

        private func fetch(_ url: URL, request: Data? = nil, remaining: Int? = nil) async throws -> Data {
            try Task.checkCancellation()
            var message = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let limit = remaining ?? (1 << 20)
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
                let prior = try Cached(saved, source: source, limit: limit)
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
                var lists = [Data](), budget = limit
                var changes = [Int: Data]()
                for (i, part) in source.partitions.enumerated() {
                    for url in part.urls + part.deltaURLs {
                        let data = try await fetch(url, remaining: budget)
                        budget -= data.count
                        if !source.versioned && url == part.delta { changes[i] = data }
                        else { lists.append(data) }
                    }
                }
                var delta: Data?
                if let endpoint = source.delta { delta = try await fetch(endpoint, remaining: budget) }
                let record = GMCache.Snapshot(lists: lists, delta: delta, fetched: Date(),
                                              partitionDeltas: changes.isEmpty ? nil : changes)
                let fresh = try Cached(record, source: source, limit: limit)
                try fresh.checkProgress(from: cache[issuer])
                try disk?.transaction(key) { saved in
                    try fresh.checkProgress(from: saved.map { try Cached($0, source: source, limit: limit) })
                    saved = record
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
