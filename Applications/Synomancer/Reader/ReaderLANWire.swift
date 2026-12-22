import Network
import Foundation
import Security
import CryptoKit

struct ReaderLANWire: Sendable {
    static let service = "_synoread._tcp"
    let connection: NWConnection
    static func parameters(_ key: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: TLS_PSK_WITH_AES_128_GCM_SHA256)!)
        sec_protocol_options_add_pre_shared_key(options, key.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData, Data("synoread1".utf8).withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    enum Failure: Error { case disconnected, invalid, unauthorized }

    func start() async throws {
        try await startTransport()
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue
                == TLS_PSK_WITH_AES_128_GCM_SHA256 else { throw Failure.unauthorized }
    }

    // Only the pairing protocol can use the raw transport. Sync requires authenticated TLS above.
    func startPairing() async throws {
        try await startTransport()
    }

    private func startTransport() async throws {
        let (events, sink) = AsyncStream<NWConnection.State>.makeStream()
        connection.stateUpdateHandler = { state in sink.yield(state) }
        defer { sink.finish() }
        connection.start(queue: .global(qos: .utility))
        for await state in events {
            switch state {
            case .ready:
                return
            case .failed, .cancelled, .waiting: throw Failure.disconnected
            default: continue
            }
        }
        throw CancellationError()
    }

    func send(_ data: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    func read(_ length: Int) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                if let data, data.count == length { done.resume(returning: data) }
                else { done.resume(throwing: error ?? Failure.disconnected) }
            }
        }
    }

    private static let limit = 8 * 1024 * 1024

    func write<T: Encodable>(_ value: T) async throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Self.limit else { throw Failure.invalid }
        try await send(withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data)
    }

    func receive<T: Decodable>(_ type: T.Type) async throws -> T {
        let length = try await read(4).reduce(0) { $0 << 8 | Int($1) }
        guard (1...Self.limit).contains(length) else { throw Failure.invalid }
        return try JSONDecoder().decode(type, from: await read(length))
    }

    static let block = 256 * 1024

    func transmit(_ source: URL, bytes: Int64) async throws {
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == bytes else {
            throw Failure.invalid
        }
        var remaining = Int(bytes)
        while remaining > 0 {
            guard let data = try input.read(upToCount: min(remaining, Self.block)), !data.isEmpty else {
                throw Failure.invalid
            }
            try await send(data)
            remaining -= data.count
        }
    }

    func download(_ temp: URL, bytes: Int64, digest: String) async throws {
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Failure.invalid }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var remaining = Int(bytes)
        var hash = SHA256()
        while remaining > 0 {
            let data = try await read(min(remaining, Self.block))
            try output.write(contentsOf: data)
            hash.update(data: data)
            remaining -= data.count
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else { throw Failure.invalid }
        try output.close()
    }
}
