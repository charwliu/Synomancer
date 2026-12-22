import Foundation
import CryptoKit
import Network
// CryptoExtras links the BoringSSL implementation from the pinned swift-crypto package.
import CCryptoBoringSSL

struct ReaderPairingTicket {
    let code: String
    let deadline: ContinuousClock.Instant
    private(set) var attempts = 3
    private var reserved = false

    init(now: ContinuousClock.Instant = .now) {
        code = String(format: "%04d", Int.random(in: 0..<10000))
        deadline = now + .seconds(120)
    }

    static func valid(_ value: String) -> Bool {
        value.utf8.count == 4 && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    mutating func reserve(now: ContinuousClock.Instant = .now) -> Bool {
        guard !reserved, now < deadline, attempts > 0 else { return false }
        reserved = true
        attempts -= 1
        return true
    }

    mutating func failAttempt() {
        reserved = false
    }

    mutating func consume(now: ContinuousClock.Instant = .now) -> Bool {
        guard reserved, now < deadline else { return false }
        reserved = false
        attempts = 0
        return true
    }
}

// One SPAKE2 context per connection. Only the joining device proves knowledge
// first. The host releases its sealed sync key after consuming the ticket.
final class ReaderPairingExchange {
    static let service = "_synopair._tcp"
    private let context: OpaquePointer
    private let message: Data
    private static let proof = Data("synomancer/pair/v1/join".utf8)
    private static let envelope = Data("synomancer/pair/v1/sync-key".utf8)

    init(host: Bool, code: String) throws {
        let local = Array((host ? "Synomancer-host-v1" : "Synomancer-join-v1").utf8)
        let remote = Array((host ? "Synomancer-join-v1" : "Synomancer-host-v1").utf8)
        guard ReaderPairingTicket.valid(code),
              let ctx = CCryptoBoringSSL_SPAKE2_CTX_new(host ? spake2_role_alice : spake2_role_bob,
                                                         local, local.count, remote, remote.count) else {
            throw ReaderLANWire.Failure.invalid
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        var count = 0
        guard CCryptoBoringSSL_SPAKE2_generate_msg(ctx, &bytes, &count, 32, Array(code.utf8), 4) == 1,
              count == 32 else {
            CCryptoBoringSSL_SPAKE2_CTX_free(ctx)
            throw ReaderLANWire.Failure.invalid
        }
        context = ctx
        message = Data(bytes)
    }

    deinit { CCryptoBoringSSL_SPAKE2_CTX_free(context) }

    private func keys(_ wire: ReaderLANWire) async throws -> (proof: SymmetricKey, wrapping: SymmetricKey) {
        try await wire.send(message)
        let peer = try await wire.read(32)
        var output = [UInt8](repeating: 0, count: 64)
        var count = 0
        guard CCryptoBoringSSL_SPAKE2_process_msg(context, &output, &count, 64, Array(peer), peer.count) == 1,
              count == 64 else { throw ReaderLANWire.Failure.unauthorized }
        let key = SymmetricKey(data: output)
        return (HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Self.proof, outputByteCount: 32),
                HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Self.envelope, outputByteCount: 32))
    }

    func verify(_ wire: ReaderLANWire) async throws -> SymmetricKey {
        let keys = try await keys(wire)
        let proof = try await wire.read(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Self.proof, using: keys.proof)
        else { throw ReaderLANWire.Failure.unauthorized }
        return keys.wrapping
    }

    static func release(_ key: Data, using wrapping: SymmetricKey, to wire: ReaderLANWire) async throws {
        guard key.count == 32, let box = try AES.GCM.seal(key, using: wrapping, authenticating: envelope).combined
        else { throw ReaderLANWire.Failure.invalid }
        try await wire.send(box)
    }

    func join(_ wire: ReaderLANWire) async throws -> Data {
        let keys = try await keys(wire)
        try await wire.send(Data(HMAC<SHA256>.authenticationCode(for: Self.proof, using: keys.proof)))
        let box = try await wire.read(60)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: keys.wrapping, authenticating: Self.envelope)
    }
}
