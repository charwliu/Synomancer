import Foundation
import Security

extension GMEnvelope {
    private static func emit(_ bytes: Data, to write: Write) async throws {
        var rest = bytes
        while !rest.isEmpty {
            try Task.checkCancellation()
            let part = rest.prefix(GMStream.block)
            try await write(Data(part))
            try Task.checkCancellation()
            rest = rest.dropFirst(part.count)
        }
    }

    package static func writeAsync(_ input: @escaping Read, to destination: Write,
                                   recipients: [SecCertificate]? = nil, cipher: Cipher = .sm4GCM,
                                   signing: Signing?, detached: Bool = false, contentLength: Int? = nil,
                                   isolation: isolated (any Actor)? = #isolation) async throws {
        let output = try await prepareOutput(input, recipients: recipients, cipher: cipher, signing: signing,
                                             detached: detached, contentLength: contentLength)
        while let bytes = try await output.next() {
            try await destination(bytes)
            try Task.checkCancellation()
        }
    }

    package typealias Pull = @Sendable () async throws -> Data?

    package static func encode(_ input: @escaping Read, recipients: [SecCertificate]? = nil,
                               cipher: Cipher = .sm4GCM, signing: Signing?, detached: Bool = false,
                               contentLength: Int? = nil, isolation: isolated (any Actor)? = #isolation)
        async throws -> Pull {
        try await prepareOutput(input, recipients: recipients, cipher: cipher, signing: signing,
                                detached: detached, contentLength: contentLength).pull
    }

    private static func prepareOutput(_ input: @escaping Read, recipients: [SecCertificate]?, cipher: Cipher,
                                      signing: Signing?, detached: Bool, contentLength: Int?,
                                      isolation: isolated (any Actor)? = #isolation) async throws -> Output {
        try Task.checkCancellation()
        guard contentLength ?? 0 >= 0, signing == nil || contentLength == nil,
              !detached || (signing != nil && recipients == nil) else { throw PDFObjectError.invalid }
        let reader = AsyncInput(input)
        let buffer = Replay()
        let digest = try signing != nil && recipients == nil ? GMStream.Digest() : nil
        let direct: [ExtendedKey.Signer]?
        if let signing, recipients != nil {
            guard (1...16).contains(signing.signers.count) else { throw PDFObjectError.limit }
            direct = try signing.signers.map { try ExtendedKey.Signer($0.key.key) }
        } else {
            direct = nil
        }
        if signing != nil || contentLength == nil {
            while let bytes = try await reader.chunk(until: contentLength) {
                if let direct {
                    for context in direct { try context.update(bytes) }
                }
                try digest?.update(bytes)
                if !detached { try await buffer.append(bytes) }
            }
        }
        let count = detached ? 0 : contentLength ?? reader.position
        let tail = try signing.map {
            try signature(nil, signing: $0, attributes: recipients == nil, digest: digest?.finish(), direct: direct)
        } ?? Data()
        let transform: Transform?
        let header: Data
        if let recipients {
            (header, transform) = try prepareSeal(count, for: recipients, cipher: cipher, tail: tail)
        } else {
            header = try signedHeader(count, detached: detached, tail: tail)
            transform = nil
        }
        let directInput = contentLength != nil && signing == nil
        return Output(header: header, tail: tail, transform: transform,
                      read: directInput ? input : nil, replay: directInput || detached ? nil : buffer, count: count)
    }

    package static func processAsync(_ input: @escaping Read, with credential: PDFRecipient? = nil,
                                     cipher: Cipher = .sm4GCM, policy: Policy?, detached: Read? = nil,
                                     export: Bool, isolation: isolated (any Actor)? = #isolation) async throws -> AsyncResult {
        guard credential != nil || policy != nil, detached == nil || credential == nil,
              export || policy != nil else { throw PDFObjectError.invalid }
        let reader = AsyncInput(input)
        let kind: Kind = credential == nil ? .signed : policy == nil ? .enveloped : .combined
        let end = try await reader.unwrap(kind)
        var secret: Data?
        if let credential {
            secret = try recipientSecret(await reader.value(49, within: end, limit: 2 << 20), credential)
            guard secret != nil else { throw PDFObjectError.protectedDocument }
        }
        if policy != nil {
            var algorithms = try GMStream(DER.field(49, await reader.value(49, within: end, limit: 1024)))
            try checkDigests(&algorithms)
        }
        let contentEnd = try await reader.field(48, within: end)
        try await reader.expect(6, prefix + [1], within: contentEnd)
        let buffer = Replay()
        let verification = try policy.map(Verification.init)
        func consume(_ bytes: Data) async throws {
            try verification?.update(bytes)
            if export { try await buffer.append(bytes) }
        }
        if let secret {
            let iv = try initializationVector(await reader.value(48, within: contentEnd, limit: 128), cipher)
            guard try await reader.field(128, within: contentEnd) == contentEnd else { throw PDFObjectError.invalid }
            let length = contentEnd - reader.position
            let gcm = cipher == .sm4GCM
            guard gcm ? length >= 16 : length > 0 && length.isMultiple(of: 16) else { throw PDFObjectError.invalid }
            let state = try Transform(key: secret, iv: iv, cipher: cipher, decrypt: true)
            while let bytes = try await reader.chunk(until: contentEnd - (gcm ? 16 : 0)) {
                try await consume(state.update(bytes))
            }
            try await consume(state.finish(tag: gcm ? await reader.exact(16) : nil))
        } else if let detached {
            guard reader.position == contentEnd else { throw PDFObjectError.invalid }
            let external = AsyncInput(detached)
            while let bytes = try await external.chunk(until: nil) { try await consume(bytes) }
        } else {
            guard try await reader.field(160, within: contentEnd) == contentEnd,
                  try await reader.field(4, within: contentEnd) == contentEnd else { throw PDFObjectError.invalid }
            while let bytes = try await reader.chunk(until: contentEnd) { try await consume(bytes) }
        }
        var signers = [SignerInfo]()
        if let policy {
            var body = try await reader.signatureFields(until: end)
            signers = try checkSignature(&body, data: nil, policy: policy,
                                         allowAttributes: credential == nil, verification: verification)
        }
        guard reader.position == end, try await reader.next(1).isEmpty else { throw PDFObjectError.invalid }
        return AsyncResult(payload: buffer, signers: signers)
    }

    package struct AsyncResult {
        let payload: Replay
        package let signers: [SignerInfo]

        package var pull: Pull { Output(replay: payload).pull }

        package func writeAsync(to destination: Write?, isolation: isolated (any Actor)? = #isolation) async throws {
            try Task.checkCancellation()
            guard let destination else { return }
            while let bytes = try await payload.next() {
                try await emit(bytes, to: destination)
            }
        }
    }
}
