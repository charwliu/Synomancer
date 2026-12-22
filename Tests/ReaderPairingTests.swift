import Foundation
import Network
import CryptoKit

@main
struct ReaderPairingTests {
    static func main() async throws {
        alarm(30)
        defer { alarm(0) }
        let now = ContinuousClock.now
        var ticket = ReaderPairingTicket(now: now)
        precondition(ReaderPairingTicket.valid(ticket.code))
        precondition(ReaderPairingTicket.valid("0012"))
        for invalid in ["", "123", "12345", "１２３４", "A234", "123 "] {
            precondition(!ReaderPairingTicket.valid(invalid))
        }
        precondition(!ticket.consume(now: now))
        precondition(ticket.reserve(now: now))
        precondition(!ticket.consume(now: now + .seconds(120)))
        precondition(!ticket.reserve(now: now + .seconds(120)))
        ticket = .init(now: now)
        for remaining in [2, 1, 0] {
            precondition(ticket.reserve(now: now))
            precondition(!ticket.reserve(now: now))
            precondition(ticket.attempts == remaining)
            ticket.failAttempt()
            precondition(!ticket.consume(now: now))
        }
        precondition(!ticket.reserve(now: now))
        ticket = .init(now: now)
        precondition(ticket.reserve(now: now))
        precondition(ticket.consume(now: now + .seconds(119)))
        precondition(!ticket.reserve(now: now + .seconds(119)))
        precondition(!ticket.consume(now: now + .seconds(119)))
        print("PASS four digits, expiry, three attempts and single use")

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: params)
        let (incoming, sink) = AsyncStream<NWConnection>.makeStream()
        server.newConnectionHandler = { sink.yield($0) }
        server.start(queue: .global())
        defer { server.cancel() }
        for _ in 0..<100 where (server.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        guard let port = server.port else { throw ReaderLANWire.Failure.disconnected }
        var iterator = incoming.makeAsyncIterator()
        for code in ["1234", "0012"] {
            let client = ReaderLANWire(connection: NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
            defer { client.connection.cancel() }
            let job = Task {
                try await client.startPairing()
                return try await ReaderPairingExchange(host: false, code: code).join(client)
            }
            guard let accepted = await iterator.next() else { throw ReaderLANWire.Failure.disconnected }
            defer { accepted.cancel() }
            let host = ReaderLANWire(connection: accepted)
            try await host.startPairing()
            let exchange = try ReaderPairingExchange(host: true, code: "0012")
            if code != "0012" {
                do {
                    _ = try await exchange.verify(host)
                    fatalError("Accepted a different invitation code")
                } catch ReaderLANWire.Failure.unauthorized {}
                accepted.cancel()
                if case .success = await job.result { fatalError("Released a key after failed verification") }
                continue
            }
            let wrapping = try await exchange.verify(host)
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try await ReaderPairingExchange.release(secret, using: wrapping, to: host)
            let received = try await job.value
            precondition(received == secret)
        }
        print("PASS loopback SPAKE2, wrong code rejection and sealed key delivery")
    }
}
