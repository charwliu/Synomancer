import CryptoKit
import Foundation

public enum SQRLSessionMode: Sendable {
    case clientProvided
    case existingBrowser
}

public enum SQRLAction: String, Sendable {
    case signIn = "ident"
    case associate
    case disable
    case enable
    case remove

    var wireCommand: String { self == .associate ? "ident" : rawValue }
}

public enum SQRLPromptAnswer: Int, Sendable {
    case acknowledge = 0
    case firstButton = 1
    case secondButton = 2
}

public struct SQRLStatus: Sendable {
    public let flags: SQRLTransactionFlags
    public let prompt: SQRLPrompt?
    public let cancellationURL: URL?
}

public struct SQRLResult: Sendable {
    public let flags: SQRLTransactionFlags
    public let browserURL: URL?
    public let promptDestination: URL?
}

/// An explicitly initiated SQRL transaction. A signed query precedes the operation the caller approves.
public actor SQRLTransaction {
    typealias Transport = @Sendable (URLRequest) async throws -> Data

    private enum State {
        case ready
        case working
        case prepared(ServerReply, previous: Int?, prompt: SQRLPrompt?)
        case finished
    }

    private let link: SQRLLink
    private let identity: SQRLIdentityKeys
    private let sessionMode: SQRLSessionMode
    private let additionalBrowserOrigins: [HTTPSOrigin]
    private let transport: Transport
    private var state = State.ready
    private var usedNonces: Set<String>

    /// Additional browser origins are for trusted deployments that separate authentication and web hosting.
    /// Signed POSTs always stay on the link's origin, regardless of this list.
    public init(
        link: SQRLLink,
        identity: SQRLIdentityKeys,
        sessionMode: SQRLSessionMode = .clientProvided,
        additionalBrowserOrigins: [URL] = []
    ) throws {
        self.link = link
        self.identity = identity
        self.sessionMode = sessionMode
        self.additionalBrowserOrigins = try additionalBrowserOrigins.map {
            guard let origin = HTTPSOrigin($0) else { throw SQRLError.unexpectedOrigin }
            return origin
        }
        self.transport = HTTPSClient.post
        self.usedNonces = [link.nonce]
    }

    init(link: SQRLLink, identity: SQRLIdentityKeys, sessionMode: SQRLSessionMode, transport: @escaping Transport) {
        self.link = link
        self.identity = identity
        self.sessionMode = sessionMode
        self.additionalBrowserOrigins = []
        self.transport = transport
        self.usedNonces = [link.nonce]
    }

    /// The caller should display the trusted authentication domain and obtain consent before calling this.
    public func prepare() async throws -> SQRLStatus {
        guard case .ready = state else { throw SQRLError.transactionAlreadyStarted }
        state = .working
        do {
            var reply: ServerReply?
            var cancellationURL = try link.cancellation.map(browserURL)
            for index in 0..<max(1, identity.previousUnlockKeys.count) {
                let previous = identity.previousUnlockKeys.isEmpty ? nil : index
                let response = try await send(command: "query", previous: previous, after: reply)
                if let cancel = response.fields["can"] {
                    cancellationURL = try browserURL(cancel)
                }
                let recognized = !response.flags.intersection([.currentIdentity, .previousIdentity]).isEmpty
                if response.flags.contains(.previousIdentity), previous == nil {
                    throw SQRLError.invalidResponse
                }
                if recognized || index + 1 == max(1, identity.previousUnlockKeys.count) {
                    let prompt: SQRLPrompt?
                    if let text = response.fields["ask"] {
                        guard response.flags.contains(.currentIdentity) else { throw SQRLError.invalidResponse }
                        prompt = try SQRLPrompt(text, link: link)
                    } else {
                        prompt = nil
                    }
                    state = .prepared(response, previous: previous, prompt: prompt)
                    return SQRLStatus(flags: response.flags, prompt: prompt, cancellationURL: cancellationURL)
                }
                reply = response
            }
            throw SQRLError.invalidResponse
        } catch {
            state = .finished
            throw error
        }
    }

    /// Completes the prepared transaction only for the operation selected by the caller.
    public func finish(
        _ action: SQRLAction,
        unlockKey: SQRLUnlockKey? = nil,
        answer: SQRLPromptAnswer? = nil
    ) async throws -> SQRLResult {
        guard case let .prepared(reply, previous, prompt) = state else {
            throw SQRLError.transactionNotPrepared
        }
        let flags = reply.flags
        let current = flags.contains(.currentIdentity)
        let recognized = current || flags.contains(.previousIdentity)
        if action == .associate {
            guard !recognized else { throw SQRLError.identityAlreadyAssociated }
        } else {
            guard recognized else { throw SQRLError.unknownIdentity }
        }
        if action == .signIn, flags.contains(.disabled) { throw SQRLError.disabledIdentity }

        let promptDestination: URL?
        switch (prompt, answer) {
        case (nil, nil): promptDestination = nil
        case let (prompt?, .acknowledge?) where prompt.buttons.isEmpty:
            promptDestination = nil
        case let (prompt?, answer?) where answer.rawValue > 0 && answer.rawValue <= prompt.buttons.count:
            promptDestination = prompt.buttons[answer.rawValue - 1].destination
        default: throw SQRLError.consentRequired
        }

        let unlockSigner: Curve25519.Signing.PrivateKey?
        let isMigrating = recognized && !current
        if isMigrating || action == .enable || action == .remove {
            guard let encoded = reply.fields["suk"], let serverKey = decodeBase64URL(encoded),
                  serverKey.count == 32 else {
                throw SQRLError.invalidResponse
            }
            let key: SQRLUnlockKey
            if isMigrating, let previous {
                key = SQRLUnlockKey(identity.previousUnlockKeys[previous])
            } else if let unlockKey {
                let suppliedLockKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: unlockKey.bytes)
                    .publicKey.rawRepresentation
                guard suppliedLockKey == identity.lockKey else { throw SQRLError.invalidUnlockKey }
                key = unlockKey
            } else {
                throw SQRLError.unlockKeyRequired
            }
            unlockSigner = try key.signingKey(serverUnlockKey: serverKey)
        } else {
            unlockSigner = nil
        }

        let association = action == .associate || isMigrating ? try identity.associationKeys() : nil
        state = .working
        defer { state = .finished }
        let response = try await send(
            command: action.wireCommand, previous: previous, after: reply,
            association: association, unlockSigner: unlockSigner, answer: answer
        )
        if isMigrating && action != .remove && !response.flags.contains(.currentIdentity) {
            throw SQRLError.invalidResponse
        }
        let destination = try response.fields["url"].map(browserURL)
        if sessionMode == .clientProvided && destination == nil { throw SQRLError.invalidResponse }
        return SQRLResult(flags: response.flags, browserURL: destination, promptDestination: promptDestination)
    }

    private func send(
        command: String,
        previous: Int?,
        after reply: ServerReply?,
        association: (serverUnlockKey: Data, verifyUnlockKey: Data)? = nil,
        unlockSigner: Curve25519.Signing.PrivateKey? = nil,
        answer: SQRLPromptAnswer? = nil
    ) async throws -> ServerReply {
        var reply = reply
        for attempt in 0...1 {
            try Task.checkCancellation()
            let response = try ServerReply(await transport(request(
                command: command, previous: previous, after: reply,
                association: association, unlockSigner: unlockSigner, answer: answer
            )))
            if response.flags.contains(.superseded) { throw SQRLError.supersededIdentity }
            _ = try link.nextEndpoint(response.queryPath)
            guard usedNonces.insert(response.nonce).inserted else { throw SQRLError.expiredTransaction }
            let failures = response.flags.intersection(.failure)
            if failures.contains(.transientError), failures.subtracting([.transientError, .commandFailed]).isEmpty {
                guard attempt == 0 else { throw SQRLError.expiredTransaction }
                reply = response
            } else {
                guard failures.isEmpty else { throw SQRLError.serverRejected(response.flags) }
                return response
            }
        }
        throw SQRLError.expiredTransaction
    }

    private func request(
        command: String,
        previous: Int?,
        after reply: ServerReply?,
        association: (serverUnlockKey: Data, verifyUnlockKey: Data)?,
        unlockSigner: Curve25519.Signing.PrivateKey?,
        answer: SQRLPromptAnswer?
    ) throws -> URLRequest {
        let signingKey = try identity.signingKey(for: link)
        let previousKey = try previous.map { try identity.signingKey(for: link, previous: $0) }
        var parameters = ["ver=1", "cmd=\(command)", "idk=\(base64URL(signingKey.publicKey.rawRepresentation))"]
        if let previousKey { parameters.append("pidk=\(base64URL(previousKey.publicKey.rawRepresentation))") }
        if let index = reply?.fields["sin"] {
            let index = Data(index.utf8)
            parameters.append("ins=\(base64URL(hmac(index, key: enHash(signingKey.rawRepresentation))))")
            if let previousKey {
                parameters.append("pins=\(base64URL(hmac(index, key: enHash(previousKey.rawRepresentation))))")
            }
        }
        if let association {
            parameters.append("suk=\(base64URL(association.serverUnlockKey))")
            parameters.append("vuk=\(base64URL(association.verifyUnlockKey))")
        }
        var options = ["suk"]
        if sessionMode == .clientProvided { options.append("cps") }
        if identity.accountOptions.contains(.sqrlOnly) { options.append("sqrlonly") }
        if identity.accountOptions.contains(.hardLock) { options.append("hardlock") }
        parameters.append("opt=\(options.joined(separator: "~"))")
        if let answer { parameters.append("btn=\(answer.rawValue)") }

        let client = base64URL(Data((parameters.joined(separator: "\r\n") + "\r\n").utf8))
        let server = reply?.encoded ?? base64URL(Data(link.original.utf8))
        let message = Data((client + server).utf8)
        var form = ["client=\(client)", "server=\(server)", "ids=\(base64URL(try signingKey.signature(for: message)))"]
        if let previousKey { form.append("pids=\(base64URL(try previousKey.signature(for: message)))") }
        if let unlockSigner { form.append("urs=\(base64URL(try unlockSigner.signature(for: message)))") }
        let endpoint = try reply.map { try link.nextEndpoint($0.queryPath) } ?? link.endpoint
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.joined(separator: "&").utf8)
        return request
    }

    private func browserURL(_ text: String) throws -> URL {
        guard urlASCII(text), let url = URL(string: text), let origin = HTTPSOrigin(url),
              origin == HTTPSOrigin(link.endpoint) || additionalBrowserOrigins.contains(origin) else {
            throw SQRLError.unexpectedOrigin
        }
        return url
    }
}

private final class HTTPSClient: NSObject, URLSessionTaskDelegate {
    static func post(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60

        let session = URLSession(configuration: config, delegate: HTTPSClient(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw SQRLError.invalidResponse }
        guard response.statusCode == 200 else { throw SQRLError.httpStatus(response.statusCode) }
        guard response.expectedContentLength <= maximumWireBodySize else { throw SQRLError.invalidResponse }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumWireBodySize else { throw SQRLError.invalidResponse }
            body.append(byte)
        }
        return body
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
