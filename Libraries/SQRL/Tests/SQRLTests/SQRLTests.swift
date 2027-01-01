import CryptoKit
import Foundation
import Testing
@testable import SQRL

@Test func publishedIdentityAndEnScryptVectors() throws {
    // GRC's public development identity, SQRL Cryptography 1.04, pp. 30–32.
    let paper = """
        KKcC 3BaX akxc Xwbf xki7
        k7mF GHhg jQes gzWd 6TrK
        vMsZ dBtB pZbC zsz8 cUWj
        DtS2 ZK2s ZdAQ 8Yx3 iDyt
        QuXt CkTC y6gc qG8n Xfj9
        bHDA 422
        """
    let identity = try SQRLIdentity(paperIdentity: paper)
    #expect(try identity.paperIdentity() == paper)
    let restored = try identity.recover(
        rescueCode: "1198-8748-7132-2838-8318-7570", newPassword: "test only",
        options: [], work: .fixed(1)
    )
    let keys = try restored.unlock(password: "test only")
    let link = try SQRLLink("sqrl://SQRL.grc.com/cli.sqrl?nut=test")
    #expect(try keys.publicKey(for: link).hex == "da3801f9c47e1279588253dd193a0eb9c29823a083eac52a7f893d32d92e897b")
    #expect(throws: SQRLError.invalidIdentity) {
        try SQRLIdentity(paperIdentity: paper.replacingOccurrences(of: "xki7", with: "xki8"))
    }

    // GRC's public EnScrypt vectors include both direct scrypt and chained rounds.
    let single = try EnScrypt.derive(password: Data(), salt: Data(), factor: 9, iterations: 1)
    #expect(single.hex == "a8ea62a6e1bfd20e4275011595307aa302645c1801600ef5cd79bf9d884d911c")
    let chained = try EnScrypt.derive(password: Data(), salt: Data(), factor: 9, iterations: 100)
    #expect(chained.hex == "45a42a01709a0012a37b7b6874cf16623543409d19e7740ed96741d2e99aab67")
}

@Test func s4RestoresBothExportFormatsAndRejectsTamperedBackup() throws {
    let created = try fixtureIdentity()
    let password = "test only"
    let unlocked = try created.identity.unlock(password: password)
    #expect(unlocked.accountOptions == [.sqrlOnly, .hardLock])

    for encoding in [SQRLIdentity.Encoding.binary, .base64URL] {
        let full = try created.identity.serialized(encoding: encoding, includePasswordBlock: true)
        let imported = try SQRLIdentity(data: full)
        #expect(try imported.unlock(password: password).masterKey == unlocked.masterKey)
        #expect(throws: SQRLError.identityAuthenticationFailed) { try imported.unlock(password: "mismatch") }
    }

    var backup = try created.identity.serialized()
    let recovered = try SQRLIdentity(data: backup).recover(
        rescueCode: created.rescueCode, newPassword: "new test password", options: [], work: .fixed(1)
    )
    #expect(try recovered.unlock(password: "new test password").masterKey == unlocked.masterKey)
    backup[backup.count - 1] ^= 1
    let tampered = try SQRLIdentity(data: backup)
    #expect(throws: SQRLError.identityAuthenticationFailed) { try tampered.authorize(rescueCode: created.rescueCode) }

    let binary = try created.identity.serialized()
    let duplicate = binary + binary.dropFirst(8)
    #expect(throws: SQRLError.invalidIdentity) { try SQRLIdentity(data: duplicate) }
}

@Test func linkKeepsCanonicalHostAndCaseSensitivePathPrefix() throws {
    let link = try SQRLLink("SQRL://EXAMPLE.test:8443/Joey/path?x=5&nut=n0")
    #expect(link.authenticationDomain == "example.test/Joey")
    #expect(link.endpoint.port == 8443)
    #expect(try link.nextEndpoint("/different?nut=n1").absoluteString == "https://EXAMPLE.test:8443/different?nut=n1")
    let longer = try SQRLLink("sqrl://example.test/Joey?x=16&nut=n0")
    #expect(longer.authenticationDomain == "example.test/Joey")
    let noPath = try SQRLLink("sqrl://example.test?x=1&nut=n0")
    #expect(noPath.authenticationDomain == "example.test")
    for invalid in ["https://example.test/?nut=one", "sqrl://example.test/?nut=one&nut=two",
                    "sqrl://example.test/?nut=", "sqrl://example.test/?x=-1&nut=one"] {
        #expect(throws: SQRLError.invalidLink) { try SQRLLink(invalid) }
    }
    for invalid in ["https://another.test", "//another.test/cli", "/\\another.test/cli"] {
        #expect(throws: SQRLError.unexpectedOrigin) { try link.nextEndpoint(invalid) }
    }
}

@Test func queryAndCPSLoginChainTheExactWireEnvelopes() async throws {
    let identity = try fixtureIdentity().identity.unlock(password: "test only")
    let link = try SQRLLink("sqrl://example.test:8443/cli?nut=n0")
    let server = TestServer([
        reply(flags: "5", nonce: "n1", extra: ["sin=index"]),
        reply(flags: "5", nonce: "n2", extra: ["url=https://example.test:8443/session"])
    ])
    let transaction = SQRLTransaction(link: link, identity: identity, sessionMode: .clientProvided, transport: { try await server.post($0) })
    let status = try await transaction.prepare()
    #expect(status.flags == [.currentIdentity, .matchingIP])
    let result = try await transaction.finish(.signIn)
    #expect(result.browserURL?.path == "/session")
    let requests = await server.requests
    #expect(requests.count == 2)

    let query = try CapturedRequest(requests[0])
    let ident = try CapturedRequest(requests[1])
    #expect(query.client["cmd"] == "query")
    #expect(ident.client["cmd"] == "ident")
    #expect(query.form["server"] == base64URL(Data(link.original.utf8)))
    #expect(ident.form["server"] == String(decoding: reply(flags: "5", nonce: "n1", extra: ["sin=index"]), as: UTF8.self))
    let expectedIndexedSecret = hmac(Data("index".utf8), key: enHash(try identity.signingKey(for: link).rawRepresentation))
    #expect(ident.client["ins"] == base64URL(expectedIndexedSecret))
    #expect(ident.client["opt"] == "suk~cps~sqrlonly~hardlock")
    #expect(ident.url.query == "nut=n1")
    try query.verify(signature: "ids", publicKey: try #require(query.client["idk"]))
    try ident.verify(signature: "ids", publicKey: try #require(query.client["idk"]))
    await #expect(throws: SQRLError.transactionNotPrepared) { try await transaction.finish(.signIn) }
}

@Test func associationIsExplicitAndCreatesMatchingUnlockKeys() async throws {
    let created = try fixtureIdentity()
    let identity = try created.identity.unlock(password: "test only")
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    let server = TestServer([reply(flags: "4", nonce: "n1"), reply(flags: "4", nonce: "n2")])
    let transaction = SQRLTransaction(link: link, identity: identity, sessionMode: .existingBrowser, transport: { try await server.post($0) })
    _ = try await transaction.prepare()
    await #expect(throws: SQRLError.unknownIdentity) { try await transaction.finish(.signIn) }

    _ = try await transaction.finish(.associate)
    let requests = await server.requests
    #expect(requests.count == 2)
    let request = try CapturedRequest(requests[1])
    let encodedServerKey = try #require(request.client["suk"])
    let serverKey = try #require(decodeBase64URL(encodedServerKey))
    let encodedVerifyKey = try #require(request.client["vuk"])
    let verifyKey = try #require(decodeBase64URL(encodedVerifyKey))
    let unlock = try created.identity.authorize(rescueCode: created.rescueCode)
    #expect(try unlock.signingKey(serverUnlockKey: serverKey).publicKey.rawRepresentation == verifyKey)
}

@Test func rekeyDiscoversAnOlderAssociationAndSignsItsReplacement() async throws {
    let original = try fixtureIdentity()
    let originalKeys = try original.identity.unlock(password: "test only")
    let first = try original.identity.rekey(
        rescueCode: original.rescueCode, newPassword: "test only", options: [], work: .fixed(1)
    )
    let second = try first.identity.rekey(
        rescueCode: first.rescueCode, newPassword: "test only", options: [], work: .fixed(1)
    )
    let keys = try second.identity.unlock(password: "test only")
    #expect(keys.previousUnlockKeys.count == 2)
    let association = try originalKeys.associationKeys()
    let server = TestServer([
        reply(flags: "4", nonce: "n1"),
        reply(flags: "6", nonce: "n2", extra: ["suk=\(base64URL(association.serverUnlockKey))"]),
        reply(flags: "5", nonce: "n3")
    ])
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    let transaction = SQRLTransaction(link: link, identity: keys, sessionMode: .existingBrowser, transport: { try await server.post($0) })
    #expect(try await transaction.prepare().flags.contains(.previousIdentity))
    #expect(try await transaction.finish(.signIn).flags.contains(.currentIdentity))
    let requests = await server.requests
    #expect(requests.count == 3)
    let replacement = try CapturedRequest(requests[2])
    let retiredPublic = try base64URL(originalKeys.publicKey(for: link))
    #expect(replacement.client["pidk"] == retiredPublic)
    try replacement.verify(signature: "pids", publicKey: retiredPublic)
    try replacement.verify(signature: "urs", publicKey: base64URL(association.verifyUnlockKey))
    try replacement.verify(signature: "ids", publicKey: base64URL(keys.publicKey(for: link)))
    #expect(replacement.client["vuk"] != nil)
}

@Test func enableAndRemoveRequireRecoveryAuthorization() async throws {
    let created = try fixtureIdentity()
    let keys = try created.identity.unlock(password: "test only")
    let association = try keys.associationKeys()
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    for action in [SQRLAction.enable, .remove] {
        let server = TestServer([
            reply(flags: "d", nonce: "n1", extra: ["suk=\(base64URL(association.serverUnlockKey))"]),
            reply(flags: action == .enable ? "5" : "4", nonce: "n2")
        ])
        let transaction = SQRLTransaction(link: link, identity: keys, sessionMode: .existingBrowser, transport: { try await server.post($0) })
        _ = try await transaction.prepare()
        await #expect(throws: SQRLError.unlockKeyRequired) { try await transaction.finish(action) }
        _ = try await transaction.finish(action, unlockKey: created.identity.authorize(rescueCode: created.rescueCode))
        let requests = await server.requests
        let operation = try CapturedRequest(requests[1])
        #expect(operation.client["cmd"] == action.rawValue)
        try operation.verify(signature: "urs", publicKey: base64URL(association.verifyUnlockKey))
    }
}

@Test func disablingRequiresAnExistingIdentityAndDoesNotSendAnUnlockSignature() async throws {
    let identity = try fixtureIdentity().identity.unlock(password: "test only")
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    let server = TestServer([reply(flags: "5", nonce: "n1"), reply(flags: "d", nonce: "n2")])
    let transaction = SQRLTransaction(link: link, identity: identity, sessionMode: .existingBrowser, transport: { try await server.post($0) })
    _ = try await transaction.prepare()
    await #expect(throws: SQRLError.identityAlreadyAssociated) { try await transaction.finish(.associate) }
    let result = try await transaction.finish(.disable)
    #expect(result.flags.contains(.disabled))

    let request = try CapturedRequest(try #require(await server.requests.last))
    #expect(request.client["cmd"] == "disable")
    #expect(request.form["urs"] == nil)
}

@Test func transientFailureRetriesOnceAndPromptRequiresAnAnswer() async throws {
    let identity = try fixtureIdentity().identity.unlock(password: "test only")
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    let ask = base64URL(Data("Approve?".utf8))
    let server = TestServer([
        reply(flags: "60", nonce: "n1"),
        reply(flags: "5", nonce: "n2", extra: ["ask=\(ask)"]),
        reply(flags: "5", nonce: "n3")
    ])
    let transaction = SQRLTransaction(link: link, identity: identity, sessionMode: .existingBrowser, transport: { try await server.post($0) })
    #expect(try await transaction.prepare().prompt?.message == "Approve?")
    await #expect(throws: SQRLError.consentRequired) { try await transaction.finish(.signIn, answer: .firstButton) }
    await #expect(throws: SQRLError.consentRequired) { try await transaction.finish(.signIn) }
    _ = try await transaction.finish(.signIn, answer: .acknowledge)
    let requests = await server.requests
    #expect(requests.count == 3)
    let retry = try CapturedRequest(requests[1])
    #expect(retry.client["cmd"] == "query")
    #expect(retry.url.query == "nut=n1")
    #expect(try CapturedRequest(requests[2]).client["btn"] == "0")
}

@Test func rejectsUnknownStatusOriginAndNonceReuse() async throws {
    let identity = try fixtureIdentity().identity.unlock(password: "test only")
    let link = try SQRLLink("sqrl://example.test/cli?nut=n0")
    let vectors: [(Data, SQRLError)] = [
        (reply(flags: "400", nonce: "n1"), .unknownTransactionFlags(0x400)),
        (reply(flags: "200", nonce: "n1"), .supersededIdentity),
        (reply(flags: "4", nonce: "n1", path: "//another.test/cli"), .unexpectedOrigin),
        (reply(flags: "4", nonce: "n0"), .expiredTransaction)
    ]
    for (response, error) in vectors {
        let server = TestServer([response])
        let transaction = SQRLTransaction(link: link, identity: identity, sessionMode: .existingBrowser, transport: { try await server.post($0) })
        await #expect(throws: error) { try await transaction.prepare() }
        #expect(await server.requests.count == 1)
    }
}

private func fixtureIdentity() throws -> (identity: SQRLIdentity, rescueCode: String) {
    try SQRLIdentity.create(
        password: "test only", initialUnlockKey: Data(1...32),
        options: [.sqrlOnly, .hardLock], work: .fixed(1)
    )
}

private func reply(flags: String, nonce: String, path: String? = nil, extra: [String] = []) -> Data {
    let fields = ["ver=1", "nut=\(nonce)", "tif=\(flags)", "qry=\(path ?? "/cli?nut=" + nonce)"] + extra
    return Data(base64URL(Data((fields.joined(separator: "\r\n") + "\r\n").utf8)).utf8)
}

private actor TestServer {
    private let replies: [Data]
    private(set) var requests = [URLRequest]()

    init(_ replies: [Data]) { self.replies = replies }

    func post(_ request: URLRequest) throws -> Data {
        let index = requests.count
        requests.append(request)
        return try #require(replies.indices.contains(index) ? replies[index] : nil)
    }
}

private struct CapturedRequest {
    let url: URL
    let form: [String: String]
    let client: [String: String]

    init(_ request: URLRequest) throws {
        url = try #require(request.url)
        let data = try #require(request.httpBody)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        form = Self.fields(String(decoding: data, as: UTF8.self), separator: "&")
        let encodedClientData = try #require(form["client"])
        let clientData = try #require(decodeBase64URL(encodedClientData))
        client = Self.fields(String(decoding: clientData, as: UTF8.self), separator: "\r\n")
    }

    func verify(signature name: String, publicKey: String) throws {
        let message = try Data((#require(form["client"]) + #require(form["server"])).utf8)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: #require(decodeBase64URL(publicKey)))
        let encodedSignature = try #require(form[name])
        let signature = try #require(decodeBase64URL(encodedSignature))
        #expect(key.isValidSignature(signature, for: message))
    }

    private static func fields(_ text: String, separator: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: text.components(separatedBy: separator).filter { !$0.isEmpty }.map { field in
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
