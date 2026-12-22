import Foundation
import Network
import CryptoKit

#if !READER_LIBRARY_TESTS
@main
#endif
struct ReaderLANTests {
    static func main() async throws {
        try await exercise { _, _ in }
    }

    static func exercise(_ check: @Sendable (ReaderLANWire, ReaderLANWire) async throws -> Void) async throws {
        alarm(30)
        defer { alarm(0) }
        let key = Data(repeating: 7, count: 32)
        let parameters = ReaderLANWire.parameters(key)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        let (incoming, sink) = AsyncStream<NWConnection>.makeStream()
        server.newConnectionHandler = { sink.yield($0) }
        server.start(queue: .global())
        defer { server.cancel() }
        for _ in 0..<100 where (server.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        guard let port = server.port else { throw ReaderLANWire.Failure.disconnected }
        var iterator = incoming.makeAsyncIterator()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 45, count: 900123)
        let source = root.appending(path: "test.pdf")
        let target = root.appending(path: "copy.pdf")
        try data.write(to: source)
        for valid in [false, true] {
            let peer = NWConnection(host: .ipv4(.loopback), port: port,
                                    using: ReaderLANWire.parameters(valid ? key : Data(repeating: 8, count: 32)))
            defer { peer.cancel() }
            let client = ReaderLANWire(connection: peer)
            let task = Task { try await client.start() }
            guard let connection = await iterator.next() else { throw ReaderLANWire.Failure.disconnected }
            defer { connection.cancel() }
            let sender = ReaderLANWire(connection: connection)
            if !valid {
                do { try await sender.start(); fatalError("wrong key accepted") } catch {}
                peer.cancel()
                _ = await task.result
                continue
            }
            try await sender.start()
            try await task.value
            let bytes = Int64(data.count)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            async let send: Void = sender.transmit(source, bytes: bytes)
            try await client.download(target, bytes: bytes, digest: digest)
            try await send
            let copy = try Data(contentsOf: target)
            precondition(copy == data)
            try await client.write([digest])
            let roundTrip = try await sender.receive([String].self)
            precondition(roundTrip == [digest])
            try await check(sender, client)
        }
        print("LAN PSK rejection, chunked transfer and reverse manifest passed")
    }
}
