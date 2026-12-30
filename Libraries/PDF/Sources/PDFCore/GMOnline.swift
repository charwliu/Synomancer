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
    /// Only caller-selected endpoints are contacted. If both OCSP and CRLs
    /// are configured, both must succeed for every certificate they cover.
    public struct RevocationSource: Sendable {
        fileprivate let issuer: Data
        fileprivate let ocsp: URL?
        fileprivate let crl: URL?
        fileprivate let delta: URL?

        public init(issuer: SecCertificate, ocsp: URL? = nil, crl: URL? = nil, deltaCRL: URL? = nil) throws {
            guard ocsp != nil || crl != nil, deltaCRL == nil || crl != nil else {
                throw PDFUnsupported("revocation source")
            }
            for url in [ocsp, crl, deltaCRL].compactMap({ $0 }) {
                guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.fragment == nil,
                      url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1") else {
                    throw PDFUnsupported("revocation URL")
                }
            }
            self.issuer = SecCertificateCopyData(issuer) as Data
            self.ocsp = ocsp
            self.crl = crl
            delta = deltaCRL
        }
    }

    /// Reuse one service for a trust domain. Updates run on demand or in
    /// a caller-owned cancellable task. No persistent cache.
    public actor RevocationService {
        private struct Cached {
            let base: Data
            let delta: Data?
            let status: GMEnvelope.CRLStatus
            let fetched: Date
        }

        private let sources: [Data: RevocationSource]
        private let interval: TimeInterval
        private let session: URLSession
        private var cache = [Data: Cached]()
        private var invalid = Set<Data>()

        public init(sources: [RevocationSource], refreshInterval: TimeInterval = 3600) throws {
            guard (1...32).contains(sources.count), (0...86400).contains(refreshInterval),
                  Set(sources.map(\.issuer)).count == sources.count else { throw PDFUnsupported("revocation policy") }
            self.sources = Dictionary(uniqueKeysWithValues: sources.map { ($0.issuer, $0) })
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

        private func update(_ source: RevocationSource, url: URL, force: Bool) async throws {
            let issuer = source.issuer
            let now = Date()
            if !force, !invalid.contains(issuer), let prior = cache[issuer], now >= prior.fetched,
               now.timeIntervalSince(prior.fetched) < interval, prior.status.expires.timeIntervalSince(now) > 60 {
                return
            }
            var accepted = false
            defer { if !accepted { invalid.insert(issuer) } }
            let base = try await fetch(url)
            var delta: Data?
            if let endpoint = source.delta { delta = try await fetch(endpoint) }
            guard base.count + (delta?.count ?? 0) <= 8 << 20 else { throw PDFUnsupported("CRL size") }
            let status = try GMEnvelope.checkLists(base: base, delta: delta, subject: nil, issuer: issuer)
            if let old = cache[issuer] {
                guard let previous = old.status.number, let next = status.number,
                      let oldBase = old.status.baseNumber, let newBase = status.baseNumber,
                      newBase >= oldBase, next >= previous,
                      newBase != oldBase || base == old.base,
                      next != previous || delta == old.delta else { throw PDFUnsupported("CRL rollback") }
            }
            guard status.number != nil else { throw PDFUnsupported("missing CRL number") }
            cache[issuer] = Cached(base: base, delta: delta, status: status, fetched: Date())
            invalid.remove(issuer)
            accepted = true
        }

        /// Refresh configured lists now. Failed sources cannot serve their previous snapshot.
        public func refresh() async throws {
            var failure: Error?
            for source in sources.values {
                try Task.checkCancellation()
                guard let url = source.crl else { continue }
                do { try await update(source, url: url, force: true) }
                catch { failure = error }
            }
            if let failure { throw failure }
        }

        /// Run in a task owned by the caller. Cancellation stops polling.
        /// OCSP is always queried with a fresh nonce at verification time.
        public func runAutomaticUpdates() async {
            guard sources.values.contains(where: { $0.crl != nil }) else { return }
            while !Task.isCancelled {
                do { try await refresh() }
                catch { if Task.isCancelled { return } }
                let remaining = cache.values.map { $0.status.expires.timeIntervalSinceNow }.min() ?? interval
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
                    if let url = source.crl, updated.insert(issuer).inserted {
                        try await update(source, url: url, force: false)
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
                guard !invalid.contains(path[1]), let entry = cache[path[1]],
                      try !GMEnvelope.checkLists(base: entry.base, delta: entry.delta,
                                                 subject: path[0], issuer: path[1]).revoked
                else { throw PDFUnsupported("revoked or unavailable certificate") }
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
