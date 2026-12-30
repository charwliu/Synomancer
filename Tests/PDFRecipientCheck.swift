import Compression
import CoreGraphics
import Foundation
@_spi(PDFRendering) import PDFCore
import Security

@main struct PDFRecipientCheck {
    static func attachment(_ doc: PDFDocument) -> Data? {
        var names: CGPDFDictionaryRef?, files: CGPDFDictionaryRef?, spec: CGPDFDictionaryRef?
        var entries: CGPDFArrayRef?, ef: CGPDFDictionaryRef?, stream: CGPDFStreamRef?
        guard let root = doc.renderingDocument?.catalog, CGPDFDictionaryGetDictionary(root, "Names", &names),
              CGPDFDictionaryGetDictionary(names!, "EmbeddedFiles", &files),
              CGPDFDictionaryGetArray(files!, "Names", &entries),
              CGPDFArrayGetDictionary(entries!, 1, &spec),
              CGPDFDictionaryGetDictionary(spec!, "EF", &ef),
              CGPDFDictionaryGetStream(ef!, "F", &stream) else { return nil }
        var format = CGPDFDataFormat.raw
        return CGPDFStreamCopyData(stream!, &format) as Data?
    }

    static func checkContainers(_ bytes: Data, directory: URL, signer: PDFSM2Signer, certificate: SecCertificate,
                                recipient: SecCertificate, receiver: PDFRecipientIdentity, sender: PDFRecipientIdentity) throws {
        typealias GM = PDFGMEnvelope
        let crossCheck = ProcessInfo.processInfo.environment["PDF_GM_INTEROP"]?.isEmpty == false
        func read(_ name: String) throws -> Data {
            try Data(contentsOf: directory.appendingPathComponent("go-" + name + ".der"))
        }
        let original = directory.appendingPathComponent("interop.in")
        try bytes.write(to: original)
        func destination(_ name: String) -> URL { directory.appendingPathComponent("swift-" + name + ".der") }
        func modified(_ data: Data) -> Data {
            var copy = data
            copy[copy.count - 1] ^= 1
            return copy
        }
        for detached in [true, false] {
            let name = detached ? "detached" : "signed"
            let external = detached ? bytes : nil
            let signed = try GM.sign(bytes, using: signer, detached: detached)
            try GM.sign(original, to: destination(name), using: signer, detached: detached)
            if !detached {
                var altered = signed
                altered[altered.range(of: bytes)!.lowerBound] ^= 1
                precondition((try? GM.verify(altered, certificate: certificate)) == nil)
            }
            let value = try GM.verify(signed, certificate: certificate, detachedContent: external)
            precondition(value == bytes)
            precondition((try? GM.verify(signed, certificate: recipient, detachedContent: external)) == nil)
            precondition((try? GM.verify(modified(signed), certificate: certificate, detachedContent: external)) == nil)
            precondition((try? GM.verify(signed, certificate: certificate, detachedContent: modified(bytes))) == nil)
            precondition((try? GM.verify(signed, certificate: certificate, detachedContent: detached ? nil : bytes)) == nil)
            if crossCheck {
                let imported = try GM.verify(read(name), certificate: certificate, detachedContent: external)
                precondition(imported == bytes)
            }
        }
        if crossCheck {
            let direct = try GM.verify(read("direct"), certificate: certificate)
            precondition(direct == bytes)
        }
        for cipher in [GM.Cipher.sm4CBC, .sm4GCM] {
            let name = cipher == .sm4CBC ? "cbc" : "gcm"
            let mismatch: GM.Cipher = cipher == .sm4CBC ? .sm4GCM : .sm4CBC
            let envelope = try GM.seal(bytes, for: [recipient, certificate], cipher: cipher)
            try GM.seal(original, to: destination(name), for: [recipient, certificate], cipher: cipher)
            let opened = try GM.open(envelope, with: receiver, cipher: cipher)
            precondition(opened == bytes)
            precondition((try? GM.open(envelope, with: receiver, cipher: mismatch)) == nil)
            if cipher == .sm4CBC { precondition((try? GM.open(envelope, with: receiver)) == nil) }
            let value = try GM.signAndSeal(bytes, using: signer, for: [recipient], cipher: cipher)
            try GM.signAndSeal(original, to: destination("combined-" + name), using: signer, for: [recipient], cipher: cipher)
            let plain = try GM.openAndVerify(value, with: receiver, certificate: certificate, cipher: cipher)
            precondition(plain == bytes)
            precondition((try? GM.open(value, with: receiver, cipher: cipher)) == nil)
            precondition((try? GM.openAndVerify(value, with: sender, certificate: certificate, cipher: cipher)) == nil)
            precondition((try? GM.openAndVerify(value, with: receiver, certificate: recipient, cipher: cipher)) == nil)
            // Both profiles put the IV and a short DER header between the
            // algorithm OID and the payload. Flip a byte well inside the ciphertext.
            let oid = Data([6, 8, 42, 129, 28, 207, 85, 1, 104, cipher == .sm4CBC ? 2 : 8])
            var altered = value
            precondition(bytes.count > 128)
            altered[altered.range(of: oid)!.upperBound + 64] ^= 1
            for bad in [altered, modified(value), value + Data([0]), envelope, Data(value.dropLast())] {
                precondition((try? GM.openAndVerify(bad, with: receiver, certificate: certificate, cipher: cipher)) == nil)
            }
            if crossCheck {
                let first = try GM.open(read(name), with: receiver, cipher: cipher)
                let second = try GM.openAndVerify(read("combined-" + name), with: receiver,
                                                  certificate: certificate, cipher: cipher)
                precondition(first == bytes && second == bytes)
            }
            for size in [0, 1, 15, 16, 17, 32] {
                let input = Data(repeating: 42, count: size)
                let multi = try GM.signAndSeal(input, using: signer, for: [certificate, recipient], cipher: cipher)
                for key in [receiver, sender] {
                    let output = try GM.openAndVerify(multi, with: key, certificate: certificate, cipher: cipher)
                    precondition(output == input)
                }
            }
        }
        print("Verified GM SignedData, SignedAndEnvelopedData, SM4-CBC and SM4-GCM")
    }

    struct Chain {
        typealias GM = PDFGMEnvelope
        let options: GM.SigningOptions
        let policy: GM.VerificationPolicy
        let revoked: GM.VerificationPolicy
        let oid = "1.2.156.10197.6.1.4.2.100"
        let attrs = [Data([4, 2, 1, 2]), Data([12, 2, 65, 66])]

        init(directory: URL, bytes: Data, recipient: SecCertificate, receiver: PDFRecipientIdentity) throws {
            func read(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
            func cert(_ label: String) throws -> SecCertificate {
                SecCertificateCreateWithData(nil, try read(label + ".cer") as CFData)!
            }
            let root = try cert("root"), issuer = try cert("issuer")
            let a = try cert("first"), b = try cert("second")
            let one = PDFSM2Signer(certificate: a, privateKeyPKCS8: try read("s.der"))!
            let two = PDFSM2Signer(certificate: b, privateKeyPKCS8: try read("t.der"))!
            let signers = [GM.Signer(one, unsignedAttributes: [oid: attrs]), GM.Signer(two)]
            let rootList = try read("root.crl"), issuerList = try read("issuer.crl")
            let lists = [rootList, issuerList]
            options = GM.SigningOptions(signers: signers, certificates: [issuer], crls: lists)
            policy = .trusted(signers: [b, a], anchors: [root])
            revoked = .trusted(signers: [a, b], anchors: [root], crls: [rootList, try read("revoked.crl")])
            let multi = try GM.sign(bytes, options: options)
            try multi.write(to: directory.appendingPathComponent("swift-multi.der"))
            let verified = try GM.verify(multi, policy: policy)
            precondition(verified.data == bytes && verified.signers.count == 2)
            for info in verified.signers {
                precondition(info.verifiedChain.count == 3 && CFEqual(info.verifiedChain.last!, root))
                precondition(CFEqual(info.verifiedChain[1], issuer))
                if CFEqual(info.certificate, a) { precondition(info.unsignedAttributes[oid] == attrs) }
                else { precondition(CFEqual(info.certificate, b) && info.unsignedAttributes.isEmpty) }
            }
            // The same set of certificates must sign, regardless of DER order.
            let single = try GM.sign(bytes, options: .init(signers: [signers[0]], certificates: [issuer], crls: lists))
            precondition((try? GM.verify(single, policy: policy)) == nil)
            let marker = Data([6, 9, 42, 129, 28, 207, 85, 1, 130, 45, 1, 5, 0, 4])
            for order in [Data.SearchOptions(), .backwards] {
                var altered = multi
                altered[altered.range(of: marker, options: order)!.upperBound + 12] ^= 1
                precondition((try? GM.verify(altered, policy: policy)) == nil)
            }
            // Unsigned attributes are reported as supplied, never as signed claims.
            var annotated = multi
            annotated[annotated.range(of: attrs[0] + attrs[1], options: .backwards)!.upperBound - 1] = 67
            let changed = try GM.verify(annotated, policy: policy)
            precondition(changed.data == bytes && changed.signers.contains {
                $0.unsignedAttributes[oid]?.last == Data([12, 2, 65, 67])
            })
            let pinned = try GM.verify(multi, policy: .pinned([a, b]))
            precondition(pinned.signers.allSatisfy { $0.verifiedChain.isEmpty })
            precondition((try? GM.verify(multi, certificate: a)) == nil)
            let detached = try GM.sign(bytes, options: options, detached: true)
            let matched = try GM.verify(detached, policy: policy, detachedContent: bytes)
            precondition(matched.data == bytes)
            var damaged = issuerList
            damaged[damaged.count - 1] ^= 1
            let failures: [GM.VerificationPolicy] = [
                revoked, .pinned([a, a]), .pinned([]), .pinned([a, recipient]), .trusted(signers: [a, b], anchors: []),
                .trusted(signers: [a, b], anchors: [recipient]),
                .trusted(signers: [a, b], anchors: [root], crls: [issuerList]),
                .trusted(signers: [a, b], anchors: [root], crls: [rootList, damaged]),
                .trusted(signers: [a, b], anchors: [root], crls: [try read("revoked-issuer.crl"), issuerList]),
                .trusted(signers: [a, b], anchors: [root], date: Date().addingTimeInterval(9 * 86400))
            ]
            for test in failures { precondition((try? GM.verify(multi, policy: test)) == nil) }
            for bad in [GM.SigningOptions(signers: []), .init(signers: [signers[0], signers[0]]),
                        .init(signers: signers, crls: [Data([0])]),
                        .init(signers: [.init(one, unsignedAttributes: ["bad": attrs])]),
                        .init(signers: [.init(one, unsignedAttributes: [oid: [Data([4, 1])]])])] {
                precondition((try? GM.sign(bytes, options: bad)) == nil)
            }
            let invalid = try GM.sign(bytes, options: .init(signers: signers, certificates: [issuer],
                                                            crls: [rootList, try read("revoked.crl")]))
            precondition((try? GM.verify(invalid, policy: policy)) == nil)
            let missing = try GM.sign(bytes, options: .init(signers: signers, certificates: [issuer]))
            precondition((try? GM.verify(missing, policy: policy)) == nil)
            let external = try GM.verify(missing, policy: .trusted(signers: [a, b], anchors: [root], crls: lists))
            precondition(external.data == bytes)
            let noIssuer = try GM.sign(bytes, options: .init(signers: signers, certificates: [root], crls: lists))
            precondition((try? GM.verify(noIssuer, policy: policy)) == nil)
            if ProcessInfo.processInfo.environment["PDF_GM_INTEROP"]?.isEmpty == false {
                let imported = try GM.verify(read("go-multi.der"),
                    policy: .trusted(signers: [a, b], anchors: [root], crls: lists))
                precondition(imported.signers.count == 2 && imported.data == bytes)
                precondition(imported.signers.contains { $0.unsignedAttributes[oid] == [attrs[0]] })
            }
            let combined = try GM.signAndSeal(bytes, options: options, for: [recipient])
            try combined.write(to: directory.appendingPathComponent("swift-multi-combined.der"))
            precondition((try? GM.openAndVerify(combined, with: receiver, policy: revoked)) == nil)
            let result = try GM.openAndVerify(combined, with: receiver, policy: policy)
            precondition(result.signers.count == 2 && result.data == bytes)
            precondition(result.signers.contains { $0.unsignedAttributes[oid] == attrs })
            print("Verified SM2 signer sets, shared chains, leaf and issuer revocation, CRL freshness and unsigned attributes")
        }
    }

    @MainActor struct Online {
        typealias GM = PDFGMEnvelope
        let signers: [SecCertificate]
        let root: SecCertificate
        let service: GM.RevocationService

        init(directory: URL, receiver: PDFRecipientIdentity, bytes: Data) async throws {
            func read(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
            func cert(_ name: String) throws -> SecCertificate {
                SecCertificateCreateWithData(nil, try read(name + ".cer") as CFData)!
            }
            let port = Int(ProcessInfo.processInfo.environment["PDF_OCSP_TEST"]!)!
            func url(_ name: String) -> URL { URL(string: "http://127.0.0.1:\(port)/" + name)! }
            let issuer = try cert("issuer")
            root = try cert("root")
            signers = try [cert("first"), cert("second")]
            let ca = try GM.RevocationSource(issuer: root, ocsp: url("ca"), crl: url("root"))
            func make(_ ocsp: String? = nil, _ crl: String? = nil, _ delta: String? = nil,
                      interval: TimeInterval = 3600) throws -> GM.RevocationService {
                try GM.RevocationService(sources: [
                    ca, GM.RevocationSource(issuer: issuer, ocsp: ocsp.map(url), crl: crl.map(url), deltaCRL: delta.map(url))
                ], refreshInterval: interval)
            }
            service = try make("ocsp", "cached", "delta")
            let signed = try read("swift-multi.der")
            let combined = try read("swift-multi-combined.der")
            let crls = try [read("root.crl"), read("issuer.crl")]
            let policy = GM.VerificationPolicy.trusted(signers: signers, anchors: [root], crls: crls + [try read("delta.crl")])
            let offline = try GM.verify(signed, policy: policy)
            precondition(offline.data == bytes)
            let held = try [crls[0], read("certificateHold.crl")]
            let released = held + [try read("removeFromCRL.crl")]
            let restored = try GM.verify(signed, policy: .trusted(signers: signers, anchors: [root], crls: released))
            precondition(restored.data == bytes)
            var damaged = try read("delta.crl")
            damaged[damaged.count - 1] ^= 1
            for lists in [held, [crls[0], try read("revoked.crl"), try read("removeFromCRL.crl")],
                          crls + [try read("delta-revoked.crl")], crls + [try read("wrongbase.crl")],
                          crls + [damaged], [crls[0], try read("delta.crl")]] {
                let bad = GM.VerificationPolicy.trusted(signers: signers, anchors: [root], crls: lists)
                precondition((try? GM.verify(signed, policy: bad)) == nil)
            }
            print("Verified base and delta CRL pairing and revocation")
            let first = try await GM.verify(signed, signers: signers, anchors: [root], revocation: service)
            let second = try await GM.openAndVerify(combined, with: receiver, signers: signers,
                                                    anchors: [root], revocation: service)
            precondition(first.data == bytes && second.data == bytes)
            for test in try [make("denied"), make("bad"), make("unauthorized"), make("unknown"), make("no-expiry"),
                             make(nil, "redirect"), make(nil, "issuer", "revoked"), GM.RevocationService(sources: [ca])] {
                let rejected = try? await GM.verify(signed, signers: signers, anchors: [root], revocation: test)
                precondition(rejected == nil)
            }
            for test in try [make(nil, "refresh", interval: 0), make(nil, "rollback", interval: 0)] {
                _ = try await GM.verify(signed, signers: signers, anchors: [root], revocation: test)
                let rejected = try? await GM.verify(signed, signers: signers, anchors: [root], revocation: test)
                precondition(rejected == nil)
            }
            let scheduled = try make(nil, "scheduled")
            _ = try await GM.verify(signed, signers: signers, anchors: [root], revocation: scheduled)
            let polling = Task { await scheduled.runAutomaticUpdates() }
            var detected = false
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(100))
                if (try? await GM.verify(signed, signers: signers, anchors: [root], revocation: scheduled)) == nil {
                    detected = true
                    break
                }
            }
            polling.cancel()
            await polling.value
            precondition(detected)
            let replay = try make("replay")
            _ = try await GM.verify(signed, signers: signers, anchors: [root], revocation: replay)
            let stale = try? await GM.verify(signed, signers: signers, anchors: [root], revocation: replay)
            precondition(stale == nil)
            print("Verified online OCSP, nonce binding, CRL cache, refresh and rollback rejection")
        }
    }

    @MainActor static func scoped(_ directory: URL, reopen: Bool, book: Data? = nil,
                                  recipient: (SecCertificate, PDFRecipientIdentity)? = nil) async throws {
        typealias GM = PDFGMEnvelope
        func read(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
        func cert(_ name: String) throws -> SecCertificate {
            SecCertificateCreateWithData(nil, try read(name + ".cer") as CFData)!
        }
        let port = Int(ProcessInfo.processInfo.environment["PDF_OCSP_TEST"]!)!
        func url(_ name: String) -> URL { URL(string: "http://127.0.0.1:\(port)/" + name)! }
        let root = try cert("root"), issuer = try cert("issuer"), delegate = try cert("delegate")
        let ca = try GM.RevocationSource(issuer: root, crl: url("root"))
        let folder = directory.appendingPathComponent("crl-cache")
        func persistent() throws -> GM.RevocationService {
            try .init(sources: [ca, .init(issuer: issuer, crl: url("persist"))], cacheDirectory: folder)
        }
        let signed = try read("swift-multi.der")
        let pins = try [cert("first"), cert("second")]
        let service = try persistent()
        _ = try await GM.verify(signed, signers: pins, anchors: [root], revocation: service)
        if book == nil {
            let full = (1...36).map { url("history-\($0)") }
            let deltas = [url("history-38"), url("history-37")]
            let source = try GM.RevocationSource(issuer: issuer, crls: reopen ? Array(full.reversed()) : full,
                                                 deltaCRLs: deltas)
            let history = try GM.RevocationService(sources: [ca, source], cacheDirectory: folder)
            let checked = try await GM.verify(signed, signers: pins, anchors: [root], revocation: history)
            precondition(!checked.data.isEmpty)
            if !reopen {
                let small = try GM.RevocationService(sources: [ca, source], cacheDirectory: folder, maximumCRLBytes: 1024)
                let rejected = try? await GM.verify(signed, signers: pins, anchors: [root], revocation: small)
                precondition(rejected == nil)
                let lists = try (1...38).reversed().map { try read("history-\($0).crl") } + [read("root.crl")]
                precondition(lists.count == 39 && lists.contains { $0.count > 10 << 20 })
                let signer = PDFSM2Signer(certificate: pins[0], privateKeyPKCS8: try read("s.der"))!
                let message = try GM.sign(checked.data, options: .init(signers: [.init(signer)],
                    certificates: [issuer], crls: lists))
                let verified = try GM.verify(message, policy: .trusted(signers: [pins[0]], anchors: [root]))
                precondition(verified.data == checked.data)
                let revoked = try [read("history-39.crl")] + lists
                let bad = GM.VerificationPolicy.trusted(signers: pins, anchors: [root], crls: revoked)
                precondition((try? GM.verify(signed, policy: bad)) == nil)
                let current = try [read("history-40.crl")] + lists
                let good = try GM.verify(signed, policy: .trusted(signers: pins, anchors: [root], crls: current))
                precondition(good.data == checked.data)
                let changed = try GM.RevocationSource(issuer: issuer, crls: [url("history-35"), url("history-34")],
                    deltaCRLs: [url("history-39"), url("history-37")])
                let blocked = try GM.RevocationService(sources: [ca, changed])
                let stale = try? await GM.verify(signed, signers: pins, anchors: [root], revocation: blocked)
                precondition(stale == nil)
                let expired = try [read("root.crl"), read("history-41.crl")]
                let conflict = try [read("root.crl"), read("history-35.crl"), read("history-38.crl"), read("same-number.crl")]
                var damaged = try read("history-38.crl")
                damaged[damaged.count - 1] ^= 1
                for candidates in try [expired + [read("history-42.crl")],
                                       expired + [read("history-43.crl"), read("history-44.crl")], conflict,
                                       [read("root.crl"), read("history-35.crl"), read("history-37.crl"), damaged]] {
                    let policy = GM.VerificationPolicy.trusted(signers: pins, anchors: [root], crls: candidates)
                    precondition((try? GM.verify(signed, policy: policy)) == nil)
                }
                let direct = try GM.RevocationSource(issuer: issuer, crl: url("history-40"), deltaCRL: url("history-37"))
                let latest = try GM.RevocationService(sources: [ca, direct])
                _ = try await GM.verify(signed, signers: pins, anchors: [root], revocation: latest)
                print("Verified 39 embedded lists, 10 MiB signed CRL, cumulative deltas and latest full CRL")
            } else {
                print("Verified versioned CRL cache across process and URL reordering")
            }
        }
        if book == nil {
            let source = try GM.RevocationSource(issuer: issuer, partitions: [
                .init(url: url("part1"), deltaCRL: url("changing")), .init(url: url("part2"))
            ])
            let cached = try GM.RevocationService(sources: [ca, source], cacheDirectory: folder)
            if reopen {
                // A new signed DER with the same delta number must fail even
                // if the complete list and the other partition are unchanged.
                do { try await cached.refresh(); fatalError("accepted conflicting delta") } catch {}
            } else { try await cached.refresh() }
        }
        if reopen {
            // Only the first request gets the newest CRL. Reopening should
            // make no request until refresh, then persist the failed state.
            do { try await service.refresh(); fatalError("accepted stale CRL") } catch {}
            let stale = try? await GM.verify(signed, signers: pins, anchors: [root], revocation: persistent())
            precondition(stale == nil)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where file.pathExtension == "crls" {
                var bytes = try Data(contentsOf: file)
                bytes[50] ^= 1
                try bytes.write(to: file)
            }
            let damaged = try? await GM.verify(signed, signers: pins, anchors: [root], revocation: persistent())
            precondition(damaged == nil)
            print("Verified cross-process CRL reuse, rollback and cache corruption rejection")
            return
        }

        for (label, names, valid) in [
            ("partition", ["part1", "part2"], true), ("partition", ["part1"], false),
            ("partition", ["partbad", "part2"], false), ("partition", ["fullpoint", "conflict"], false),
            ("indirect", ["indirect", "delegate"], true), ("indirect", ["indirect"], false),
            ("indirect", ["inherited", "delegate"], false), ("indirect", ["wrongpoint", "delegate"], false),
            ("indirect", ["indirect", "blocked"], false)
        ] {
            if book != nil && !valid { continue }
            let leaf = try cert(label)
            let signer = PDFSM2Signer(certificate: leaf, privateKeyPKCS8: try read("s.der"))!
            let payload = book ?? Data(label.utf8)
            let lists = try (["root"] + names).map { try read($0 + ".crl") }
            let options = GM.SigningOptions(signers: [.init(signer)], certificates: [issuer, delegate], crls: lists)
            let message = try GM.sign(payload, options: options)
            let offline = try? GM.verify(message, policy: .trusted(signers: [leaf], anchors: [root]))
            precondition((offline?.data == payload) == valid, "offline \(names)")
            let parts = names.enumerated().map { index, name in
                GM.CRLPartition(url: url(name), signer: label == "indirect" && index == 0 ? delegate : nil)
            }
            if valid && book == nil {
                let duplicate = try? GM.RevocationSource(issuer: issuer, partitions: parts + parts)
                precondition(duplicate == nil)
                let mixed = GM.VerificationPolicy.trusted(signers: [leaf], anchors: [root],
                                                          crls: lists + [try read("delta.crl")])
                precondition((try? GM.verify(message, policy: mixed)) == nil)
                if label == "indirect" {
                    let missingDelegate = try GM.sign(payload, options: .init(signers: [.init(signer)],
                        certificates: [issuer], crls: lists))
                    precondition((try? GM.verify(missingDelegate, policy: .trusted(signers: [leaf], anchors: [root]))) == nil)
                }
            }
            let source = try GM.RevocationSource(issuer: issuer, partitions: parts)
            let online = try GM.RevocationService(sources: [ca, source], cacheDirectory: valid ? folder : nil)
            let result = try? await GM.verify(message, signers: [leaf], anchors: [root], revocation: online)
            precondition((result?.data == payload) == valid, "online \(names)")
        }
        let mixedRoot = try GM.RevocationSource(issuer: root, crl: url("root"), deltaCRL: url("root-change"))
        typealias Pair = (full: String, change: String?)
        let key: Pair = ("key-base", "key-change")
        let release: Pair = ("rest-hold", "rest-release")
        let authority: Pair = ("delegate", "delegate-change")
        let cases: [(String, [Pair], Bool)] = [
            ("partition", [("part1", "direct-change"), ("part2", nil)], true),
            ("partition", [("part1", "direct-revoked"), ("part2", nil)], false),
            ("indirect", [key, release, authority], true),
            ("indirect", [("key-base", "key-revoked"), release, authority], false),
            ("indirect", [key, ("rest-hold", "rest-empty"), authority], false),
            ("indirect", [key, ("rest-permanent", "rest-release"), authority], false),
            ("indirect", [key, ("rest-hold", "rest-wrong"), authority], false),
            ("indirect", [key, release, ("delegate", "delegate-revoked")], false),
            ("indirect", [key, ("rest-hold", "direct-change"), authority], false),
            ("indirect", [release, authority], false)
        ]
        for (label, pairs, valid) in cases where valid || book == nil {
            let leaf = try cert(label)
            let signer = PDFSM2Signer(certificate: leaf, privateKeyPKCS8: try read("s.der"))!
            let payload = book ?? Data(label.utf8)
            let names = ["root", "root-change"] + pairs.map(\.full) + pairs.compactMap(\.change)
            let lists = try names.map { try read($0 + ".crl") }
            let options = GM.SigningOptions(signers: [.init(signer)], certificates: [issuer, delegate], crls: lists)
            let message = try GM.sign(payload, options: options)
            let offline = try? GM.verify(message, policy: .trusted(signers: [leaf], anchors: [root]))
            precondition((offline?.data == payload) == valid, "offline mixed \(names)")
            let parts = pairs.map { pair in
                GM.CRLPartition(url: url(pair.full), signer: label == "indirect" && pair.full != "delegate" ? delegate : nil,
                                deltaCRL: pair.change.map(url))
            }
            let source = try GM.RevocationSource(issuer: issuer, partitions: parts)
            let online = try GM.RevocationService(sources: [mixedRoot, source], cacheDirectory: valid ? folder : nil)
            let verified = try? await GM.verify(message, signers: [leaf], anchors: [root], revocation: online)
            precondition((verified?.data == payload) == valid, "online mixed \(names)")
            if let (certificate, identity) = recipient, label == "indirect", valid {
                let combined = try GM.signAndSeal(payload, options: options, for: [certificate])
                let opened = try await GM.openAndVerify(combined, with: identity, signers: [leaf],
                                                        anchors: [root], revocation: online)
                precondition(opened.data == payload)
            }
        }
        for revoked in [false, true] where !revoked || book == nil {
            let leaf = try cert("indirect")
            let signer = PDFSM2Signer(certificate: leaf, privateKeyPKCS8: try read("s.der"))!
            let payload = book ?? Data("versioned".utf8)
            let deltaNames = (revoked ? ["history-bad"] : []) + ["key-change", "history-ok"]
            let names = ["root", "delegate", "rest-hold", "rest-release", "history-key", "key-base"] + deltaNames
            let options = try GM.SigningOptions(signers: [.init(signer)], certificates: [issuer, delegate],
                                                 crls: names.map { try read($0 + ".crl") })
            let message = try GM.sign(payload, options: options)
            let offline = try? GM.verify(message, policy: .trusted(signers: [leaf], anchors: [root]))
            precondition((offline?.data == payload) == !revoked)
            let source = try GM.RevocationSource(issuer: issuer, partitions: [
                .init(urls: [url("key-base"), url("history-key")], signer: delegate, deltaCRLs: deltaNames.map(url)),
                .init(url: url("rest-hold"), signer: delegate, deltaCRL: url("rest-release")),
                .init(url: url("delegate"))
            ])
            let remote = try GM.RevocationService(sources: [ca, source], cacheDirectory: folder)
            let result = try? await GM.verify(message, signers: [leaf], anchors: [root], revocation: remote)
            precondition((result?.data == payload) == !revoked)
            if let (certificate, identity) = recipient {
                let combined = try GM.signAndSeal(payload, options: options, for: [certificate])
                let opened = try await GM.openAndVerify(combined, with: identity, signers: [leaf],
                                                        anchors: [root], revocation: remote)
                precondition(opened.data == payload)
            }
        }
        if book == nil { print("Verified mixed indirect, partitioned and delta CRLs including hold release") }
        if book == nil { print("Verified indirect CRLs, delegated signer revocation, issuer inheritance and reason partitions") }
    }

    // The Python harness supplies real stdin/stdout pipes. Cap calls to
    // exercise short reads and writes, and sample anonymous scratch files.
    // Compare identical signed bytes. The signature varies between runs.
    private static func previousSnapshotSize(_ data: Data) -> Int {
        let block = 256 << 10
        var remaining = data.dropFirst(1 << 20)
        var total = 0
        var encoded = Data(count: block - 1)
        while remaining.count >= block {
            func size(_ codec: compression_algorithm) -> Int {
                let result = encoded.withUnsafeMutableBytes { dst in
                    remaining.prefix(block).withUnsafeBytes { src in
                        compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                                  src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                                  nil, codec)
                    }
                }
                return result == 0 ? block : result
            }
            total += min(size(COMPRESSION_LZ4), size(COMPRESSION_LZFSE))
            remaining = remaining.dropFirst(block)
        }
        return total
    }

    private static func scratchBytes() -> Int { scratchUsage().bytes }

    private static func scratchUsage() -> (files: Int, bytes: Int) {
        var files = 0
        var bytes = 0
        for fd: Int32 in 3..<64 {
            var info = stat()
            if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 0 {
                files += 1
                bytes += Int(info.st_size)
            }
        }
        return (files, bytes)
    }

    private final class PipeInput: InputStream {
        private var state: Stream.Status = .notOpen
        override var streamStatus: Stream.Status { state }
        override var streamError: Error? { nil }
        override func open() { state = .open }
        override func close() { state = .closed }
        var peak = 0
        var received = 0
        var failAfterFirstRead = false
        init() { super.init(data: Data()) }
        override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
            if failAfterFirstRead && received > 0 { return -1 }
            if received % 65536 < 4093 { peak = max(peak, scratchBytes()) }
            let n = Darwin.read(STDIN_FILENO, buffer, min(len, received < 128 ? 1 : 4093))
            if n > 0 { received += n }
            return n
        }
    }

    private final class PipeOutput: OutputStream {
        private var state: Stream.Status = .notOpen
        override var streamStatus: Stream.Status { state }
        override var streamError: Error? { nil }
        override func open() { state = .open }
        override func close() { state = .closed }
        var peak = 0
        var sent = 0
        var stall = false
        override func write(_ buffer: UnsafePointer<UInt8>, maxLength len: Int) -> Int {
            if stall { return 0 }
            if sent % 65536 < 2039 { peak = max(peak, scratchBytes()) }
            let n = Darwin.write(STDOUT_FILENO, buffer, min(len, sent < 128 ? 1 : 2039))
            if n > 0 { sent += n }
            return n
        }
    }

    private actor AsyncPipe {
        var peak = 0
        var sent = 0
        var received = 0
        var writing = false

        init() {
            for fd in [STDIN_FILENO, STDOUT_FILENO] {
                precondition(fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0)
            }
        }

        func read(_ maximum: Int) async throws -> Data {
            precondition(!writing && maximum > 0 && maximum <= 256 << 10)
            peak = max(peak, scratchBytes())
            var data = Data(count: min(maximum, received < 100 ? 1 : 8191))
            while true {
                let n = data.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if n >= 0 {
                    received += n
                    return data.prefix(n)
                }
                guard errno == EAGAIN || errno == EINTR else { throw POSIXError(.EIO) }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        func write(_ bytes: Data) async throws {
            precondition(!writing && !bytes.isEmpty && bytes.count <= 256 << 10)
            writing = true
            defer { writing = false }
            peak = max(peak, scratchBytes())
            var left = bytes
            while !left.isEmpty {
                let n = left.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, min(2039, $0.count)) }
                if n > 0 {
                    sent += n
                    left = left.dropFirst(n)
                    await Task.yield()
                } else {
                    guard n < 0 && (errno == EAGAIN || errno == EINTR) else { throw POSIXError(.EIO) }
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
        }
    }

    @MainActor static func pipeCheck(_ dir: URL, mode: String, size: Int) async throws {
        typealias GM = PDFGMEnvelope
        for fd in [STDIN_FILENO, STDOUT_FILENO] {
            var info = stat()
            precondition(fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO)
        }
        let der = try Data(contentsOf: dir.appendingPathComponent("s.cer"))
        let cert = SecCertificateCreateWithData(nil, der as CFData)!
        let key = try Data(contentsOf: dir.appendingPathComponent("s.der"))
        let identity = PDFRecipientIdentity(certificate: cert, privateKeyPKCS8: key)!
        let signer = PDFSM2Signer(certificate: cert, privateKeyPKCS8: key)!
        let input = PipeInput(), output = PipeOutput(toMemory: ())
        let cipher: GM.Cipher = mode.hasSuffix("-cbc") ? .sm4CBC : .sm4GCM
        if mode.hasPrefix("seq-") {
            let pipe = AsyncPipe()
            let source = GM.ByteStream(unfolding: {
                let data = try await pipe.read(256 << 10)
                return data.isEmpty ? nil : data
            })
            func deliver(_ stream: GM.ContentStream) async throws {
                var offset = 0
                let initial = scratchBytes()
                for try await bytes in stream {
                    if mode == "seq-seal" && offset == 0 {
                        try await Task.sleep(for: .milliseconds(10))
                        let received = await pipe.received
                        precondition(received == 0, "producer read ahead")
                    }
                    offset += bytes.count
                    if mode == "seq-open" && initial > 0 && offset == 5 * (256 << 10) {
                        precondition(scratchBytes() < initial, "first segment was retained")
                    }
                    try await pipe.write(bytes)
                }
                precondition(scratchBytes() == 0)
            }
            switch mode {
            case "seq-seal":
                try await deliver(GM.seal(source, for: [cert], contentLength: size))
            case "seq-unknown":
                try await deliver(GM.seal(source, for: [cert]))
            case "seq-open":
                try await deliver(GM.open(source, with: identity))
            case "seq-sign":
                try await deliver(GM.sign(source, using: signer))
            case "seq-verify":
                try await deliver(GM.verify(source, certificate: cert).content)
            case "seq-combined", "seq-combined-cbc":
                try await deliver(GM.signAndSeal(source, using: signer, for: [cert], cipher: cipher))
            case "seq-restore", "seq-restore-cbc":
                try await deliver(GM.openAndVerify(source, with: identity, certificate: cert, cipher: cipher).content)
            case "seq-check":
                let checked = try await GM.openAndVerify(source, with: identity, certificate: cert, exportContent: false)
                precondition(checked.signers.count == 1)
                try await deliver(checked.content)
            case "seq-early", "seq-throw", "seq-explicit", "seq-before", "seq-cancel":
                let retained = try await GM.sign(source, using: signer)
                let copy = retained
                precondition(scratchBytes() > 0)
                switch mode {
                case "seq-early":
                    for try await _ in retained { break }
                case "seq-throw":
                    do {
                        for try await _ in retained { throw POSIXError(.EIO) }
                        fatalError("missing first chunk")
                    } catch let error as POSIXError where error.code == .EIO {}
                case "seq-before":
                    copy.cancel()
                    let iterator = retained.makeAsyncIterator()
                    do { _ = try await iterator.next(); fatalError("cancel before first demand") }
                    catch is CancellationError {}
                    let end = try await iterator.next()
                    precondition(end == nil)
                case "seq-explicit":
                    let iterator = retained.makeAsyncIterator()
                    _ = try await iterator.next()
                    copy.cancel()
                    iterator.cancel()
                    do { _ = try await iterator.next(); fatalError("extra output after cancellation") }
                    catch is CancellationError {}
                default:
                    let operation = Task {
                        let iterator = retained.makeAsyncIterator()
                        _ = try await iterator.next()
                        withUnsafeCurrentTask { $0?.cancel() }
                        _ = try await iterator.next()
                    }
                    do { try await operation.value; fatalError("ignored cancellation") }
                    catch is CancellationError {}
                }
                withExtendedLifetime((retained, copy)) { precondition(scratchUsage().files == 0) }
                retained.cancel()
            case "seq-verified-break", "seq-verified-cancel":
                let result = try await GM.openAndVerify(source, with: identity, certificate: cert)
                let retained = result.content
                precondition(scratchBytes() > 0)
                if mode == "seq-verified-break" {
                    for try await _ in retained { break }
                } else {
                    result.cancel()
                    result.cancel()
                }
                withExtendedLifetime((result, retained)) { precondition(scratchUsage().files == 0) }
            case "seq-adapter", "seq-adapter-throw", "seq-adapter-return", "seq-adapter-full":
                let retained = try await GM.open(source, with: identity)
                let adapter = retained.throwingStream
                let copy = adapter
                precondition(scratchUsage().files > 0)
                if mode == "seq-adapter-throw" {
                    do {
                        for try await _ in adapter { throw POSIXError(.EIO) }
                        fatalError("no data")
                    } catch let error as POSIXError where error.code == .EIO {}
                } else if mode == "seq-adapter-return" {
                    func one() async throws -> Data {
                        for try await chunk in copy { return chunk }
                        fatalError("no data")
                    }
                    let first = try await one()
                    precondition(first.count == 256 << 10)
                } else if mode == "seq-adapter-full" {
                    for try await part in adapter { try await pipe.write(part) }
                } else {
                    for try await _ in adapter { break }
                }
                withExtendedLifetime((adapter, copy, retained)) { precondition(scratchUsage().files == 0) }
                for try await _ in copy { fatalError("adapter reused") }
            case "seq-scope", "seq-scope-throw", "seq-scope-unused":
                let retained = try await GM.open(source, with: identity)
                precondition(scratchUsage().files > 0)
                var saved: AsyncThrowingStream<Data, Error>?
                do {
                    try await retained.withThrowingStream { raw in
                        saved = raw
                        if mode == "seq-scope-unused" { return }
                        for try await _ in raw {
                            if mode == "seq-scope-throw" { throw POSIXError(.EIO) }
                            break
                        }
                    }
                    precondition(mode != "seq-scope-throw")
                } catch let error as POSIXError where error.code == .EIO && mode == "seq-scope-throw" {}
                withExtendedLifetime((retained, saved)) {
                    precondition(saved != nil && scratchUsage().files == 0)
                }
            case "seq-typed":
                let retained = try await GM.open(source, with: identity)
                let raw: AsyncThrowingStream<Data, Error> = retained.throwingStream
                for try await chunk in raw { try await pipe.write(chunk) }
                precondition(scratchUsage().files == 0)
            case "seq-native":
                let raw: AsyncThrowingStream<Data, Error> = try await GM.sign(source, using: signer)
                for try await part in raw { try await pipe.write(part) }
                precondition(scratchBytes() == 0)
            case "seq-upstream", "seq-stop-read":
                let (ready, signal) = AsyncStream<Void>.makeStream()
                let waiting = GM.ByteStream(unfolding: {
                    signal.yield(())
                    try await Task.sleep(for: .seconds(30))
                    return nil
                })
                let output = try await GM.seal(waiting, for: [cert], contentLength: 1)
                let operation = Task {
                    for try await _ in output {}
                }
                var started = ready.makeAsyncIterator()
                _ = await started.next()
                signal.finish()
                let start = ContinuousClock.now
                if mode == "seq-upstream" { operation.cancel() } else { output.cancel() }
                do { try await operation.value; fatalError("cancelled input became EOF") }
                catch is CancellationError {}
                precondition(start.duration(to: .now) < .seconds(5))
                precondition(!operation.isCancelled || mode == "seq-upstream")
            case "seq-reject":
                let result = try? await GM.open(source, with: identity)
                precondition(result == nil && scratchBytes() == 0)
            case "seq-failure":
                let failing = GM.ByteStream(unfolding: { throw POSIXError(.EIO) })
                do {
                    try await deliver(GM.seal(failing, for: [cert], contentLength: 1))
                    fatalError("lost sequence failure")
                } catch let error as POSIXError where error.code == .EIO {}
            default: fatalError(mode)
            }
            FileHandle.standardError.write(Data("scratch=\(await pipe.peak)".utf8))
            return
        }
        if mode.hasPrefix("async-") {
            let pipe = AsyncPipe()
            let read: GM.AsyncRead = { try await pipe.read($0) }
            let write: GM.AsyncWrite = { try await pipe.write($0) }
            switch String(mode.dropFirst(6)) {
            case "seal", "seal-cbc":
                try await GM.seal(read, to: write, for: [cert], cipher: cipher, contentLength: size)
            case "unknown": try await GM.seal(read, to: write, for: [cert])
            case "open", "open-cbc": try await GM.open(read, to: write, with: identity, cipher: cipher)
            case "sign", "detached": try await GM.sign(read, to: write, using: signer, detached: mode == "async-detached")
            case "verify": try await GM.verify(read, to: write, certificate: cert)
            case "verify-only": try await GM.verify(read, certificate: cert)
            case "combined", "combined-cbc":
                try await GM.signAndSeal(read, to: write, using: signer, for: [cert], cipher: cipher)
            case "restore", "restore-cbc":
                try await GM.openAndVerify(read, to: write, with: identity, certificate: cert, cipher: cipher)
            case "check-only": try await GM.openAndVerify(read, with: identity, certificate: cert)
            case "reject":
                let result: Void? = try? await GM.open(read, to: write, with: identity)
                precondition(result == nil)
            case "bad-signature":
                let result = try? await GM.verify(read, to: write, certificate: cert)
                precondition(result == nil)
            case "read-error":
                do {
                    try await GM.sign({ _ in throw POSIXError(.EIO) }, to: write, using: signer)
                    fatalError("lost input error")
                } catch let error as POSIXError where error.code == .EIO {}
            case "oversize":
                let result: Void? = try? await GM.sign({ Data(count: $0 + 1) }, to: write, using: signer)
                precondition(result == nil)
            case "cancel-read":
                let operation = Task { @MainActor in
                    try await GM.sign({ _ in
                        try await Task.sleep(for: .seconds(30))
                        return Data()
                    }, to: write, using: signer)
                }
                try await Task.sleep(for: .milliseconds(20))
                operation.cancel()
                do { try await operation.value; fatalError("lost cancellation") } catch is CancellationError {}
            case "sink-failure":
                do {
                    try await GM.seal(read, to: { _ in throw POSIXError(.ENOSPC) }, for: [cert], contentLength: size)
                    fatalError("lost output error")
                } catch let error as POSIXError where error.code == .ENOSPC {}
                let consumed = await pipe.received
                precondition(consumed == 0)
            case "cancel":
                let operation = Task { @MainActor in
                    try await GM.seal(read, to: { _ in try await Task.sleep(for: .seconds(30)) }, for: [cert])
                }
                while await pipe.received < size { await Task.yield() }
                try await Task.sleep(for: .milliseconds(20))
                operation.cancel()
                do { try await operation.value; fatalError("lost cancellation") } catch is CancellationError {}
                precondition(scratchBytes() == 0)
            default: fatalError(mode)
            }
            FileHandle.standardError.write(Data("scratch=\(await pipe.peak)".utf8))
            return
        }
        switch mode {
        case "seal", "seal-cbc":
            input.open()
            output.open()
            try GM.seal(input, to: output, for: [cert], cipher: cipher, contentLength: size)
            precondition(input.streamStatus != .closed && output.streamStatus != .closed)
            input.close()
            output.close()
        case "unknown": try GM.seal(input, to: output, for: [cert])
        case "open", "open-cbc": try GM.open(input, to: output, with: identity, cipher: cipher)
        case "sign", "detached": try GM.sign(input, to: output, using: signer, detached: mode == "detached")
        case "verify": try GM.verify(input, to: output, certificate: cert)
        case "check":
            let signature = try Data(contentsOf: dir.appendingPathComponent("pipe.sig"))
            try GM.verify(InputStream(data: signature), to: output, certificate: cert, detachedContent: input)
        case "combined", "combined-cbc":
            try GM.signAndSeal(input, to: output, using: signer, for: [cert], cipher: cipher)
        case "restore", "restore-cbc":
            try GM.openAndVerify(input, to: output, with: identity, certificate: cert, cipher: cipher)
        case "reject":
            precondition((try? GM.open(input, to: output, with: identity)) == nil && output.sent == 0)
        case "bad-signature":
            precondition((try? GM.verify(input, to: output, certificate: cert)) == nil && output.sent == 0)
        case "read-error":
            input.failAfterFirstRead = true
            precondition((try? GM.sign(input, to: output, using: signer, detached: true)) == nil && output.sent == 0)
        case "combined-only":
            let signers = try GM.openAndVerify(input, with: identity, certificate: cert)
            precondition(signers.count == 1)
        case "verify-only":
            let signers = try GM.verify(input, certificate: cert)
            precondition(signers.count == 1)
        case "stall":
            output.stall = true
            precondition((try? GM.sign(input, to: output, using: signer)) == nil)
        case "short":
            precondition((try? GM.seal(input, to: output, for: [cert], contentLength: size + 1)) == nil)
        default: fatalError(mode)
        }
        precondition(input.streamStatus == .closed)
        let peak = max(input.peak, output.peak)
        FileHandle.standardError.write(Data("scratch=\(peak)".utf8))
    }

    @MainActor static func largeFile(_ dir: URL, wide: Bool) async throws {
        typealias GM = PDFGMEnvelope
        func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
        let cert = SecCertificateCreateWithData(nil, try Data(contentsOf: file("s.cer")) as CFData)!
        let key = try Data(contentsOf: file("s.der"))
        let signer = PDFSM2Signer(certificate: cert, privateKeyPKCS8: key)!
        let identity = PDFRecipientIdentity(certificate: cert, privateKeyPKCS8: key)!
        let source = file("large.in"), container = file("large.der"), output = file("large.out")
        try Data().write(to: source)
        let writer = try FileHandle(forWritingTo: source)
        let blocks = wide ? 4096 : 531
        for n in 0..<blocks {
            try autoreleasepool {
                try writer.write(contentsOf: Data(repeating: UInt8(truncatingIfNeeded: n), count: 1 << 20))
            }
        }
        try writer.write(contentsOf: Data(repeating: 73, count: 17))
        try writer.close()
        try GM.signAndSeal(source, to: container, using: signer, for: [cert])
        let size = try container.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        precondition(size > blocks << 20)
        let header = try FileHandle(forReadingFrom: container)
        let bytes = try header.read(upToCount: 2)
        precondition(bytes == Data([48, wide ? 0x85 : 0x84]))
        try header.close()
        try GM.openAndVerify(container, to: output, with: identity, certificate: cert)
        let reader = try FileHandle(forReadingFrom: output)
        for n in 0..<blocks {
            try autoreleasepool {
                let data = try reader.read(upToCount: 1 << 20)
                precondition(data == Data(repeating: UInt8(truncatingIfNeeded: n), count: 1 << 20))
            }
        }
        let end = try reader.read(upToCount: 18)
        precondition(end == Data(repeating: 73, count: 17))
        try reader.close()
        let fileOnly = try GM.openAndVerify(container, with: identity, certificate: cert)
        precondition(fileOnly.count == 1)
        let incoming = try FileHandle(forReadingFrom: container)
        let read: GM.AsyncRead = { limit in
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result {
                        precondition(scratchBytes() == 0, "unexpected plaintext spool")
                        return try incoming.read(upToCount: limit) ?? Data()
                    })
                }
            }
        }
        let verified = try await GM.openAndVerify(read, with: identity, certificate: cert)
        precondition(verified.count == 1 && scratchBytes() == 0)
        try incoming.seek(toOffset: 0)
        let sequence = GM.ByteStream(unfolding: {
            let next = try await read(256 << 10)
            return next.isEmpty ? nil : next
        })
        let native = try await GM.openAndVerify(sequence, with: identity, certificate: cert, exportContent: false)
        let omitted = try await collect(native.content)
        precondition(native.signers.count == 1 && omitted.isEmpty && scratchBytes() == 0)
        try incoming.close()
        print("Verified large combined container with callbacks and AsyncSequence without plaintext scratch")
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        print("Streamed SM2 + SM4-GCM", size, "bytes, peak RSS", usage.ru_maxrss, "bytes")
        precondition(usage.ru_maxrss < size, "streaming retained the full payload")
        for url in [source, container, output] { try FileManager.default.removeItem(at: url) }
    }

    private actor Channel {
        var bytes: Data
        init(_ bytes: Data = Data()) { self.bytes = bytes }

        nonisolated var read: PDFGMEnvelope.AsyncRead { { try await self.take($0) } }
        nonisolated var write: PDFGMEnvelope.AsyncWrite { { await self.append($0) } }

        private func take(_ limit: Int) async throws -> Data {
            await Task.yield()
            let result = bytes.prefix(min(limit, 32767))
            bytes = bytes.dropFirst(result.count)
            return result
        }

        private func append(_ data: Data) { bytes.append(data) }
    }

    private struct Blocks: AsyncSequence, AsyncIteratorProtocol {
        var bytes: Data
        var empty = true
        func makeAsyncIterator() -> Self { self }
        mutating func next() async throws -> Data? {
            if empty { empty = false; return Data() }
            if bytes.isEmpty { return nil }
            empty = true
            let part = bytes.prefix(350001)
            bytes = bytes.dropFirst(part.count)
            return part
        }
    }

    private static func collect(_ stream: PDFGMEnvelope.ContentStream) async throws -> Data {
        var result = Data()
        for try await part in stream {
            precondition(!part.isEmpty && part.count <= 256 << 10)
            result.append(part)
        }
        return result
    }

    @MainActor static func streamFiles(_ dir: URL, data: Data, cert: SecCertificate, signer: PDFSM2Signer,
                                       recipient: SecCertificate, identity: PDFRecipientIdentity,
                                       chain: Chain, online: Online) async throws {
        typealias GM = PDFGMEnvelope
        let source = dir.appendingPathComponent("stream.in")
        let envelope = dir.appendingPathComponent("stream.der")
        let output = dir.appendingPathComponent("stream.out")
        func matches(_ bytes: Data) throws {
            let actual = try Data(contentsOf: output)
            precondition(actual == bytes)
        }
        func bytes(_ stream: OutputStream) -> Data {
            stream.property(forKey: .dataWrittenToMemoryStreamKey) as! Data
        }
        try data.write(to: source)
        for detached in [true, false] {
            try GM.sign(source, to: envelope, options: chain.options, detached: detached)
            let result = try await GM.verify(envelope, to: output, signers: online.signers, anchors: [online.root],
                                             revocation: online.service, detachedContent: detached ? source : nil)
            precondition(result.count == 2)
            try matches(data)
            let filesOnly = try GM.verify(envelope, policy: chain.policy, detachedContent: detached ? source : nil)
            precondition(filesOnly.count == 2)
            let cross = try GM.verify(Data(contentsOf: envelope), policy: chain.policy, detachedContent: detached ? data : nil)
            precondition(cross.data == data)
            let signed = OutputStream.toMemory(), recovered = OutputStream.toMemory()
            try GM.sign(InputStream(data: data), to: signed, options: chain.options, detached: detached)
            let verified = try await GM.verify(InputStream(data: bytes(signed)), to: recovered,
                signers: online.signers, anchors: [online.root], revocation: online.service,
                detachedContent: detached ? InputStream(data: data) : nil)
            precondition(verified.count == 2 && bytes(recovered) == data)
            let streamOnly = try await GM.verify(InputStream(data: bytes(signed)), signers: online.signers,
                anchors: [online.root], revocation: online.service, detachedContent: detached ? InputStream(data: data) : nil)
            precondition(streamOnly.count == 2)
            let signature = Channel(), resultBytes = Channel()
            try await GM.sign(Channel(data).read, to: signature.write, options: chain.options, detached: detached)
            let infos = try await GM.verify(signature.read, to: resultBytes.write, signers: online.signers,
                anchors: [online.root], revocation: online.service, detachedContent: detached ? Channel(data).read : nil)
            let actual = await resultBytes.bytes
            precondition(infos.count == 2 && actual == data)
            let native = try await GM.sign(Blocks(bytes: data), options: chain.options, detached: detached)
            let nativeSigned = try await collect(native)
            if detached {
                func stream(_ data: Data) -> GM.ByteStream {
                    GM.ByteStream { continuation in
                        continuation.yield(data)
                        continuation.finish()
                    }
                }
                let mixed = try await GM.verify(Blocks(bytes: nativeSigned), policy: chain.policy,
                                                detachedContent: stream(data), exportContent: false)
                let mixedOnline = try await GM.verify(stream(nativeSigned), signers: online.signers,
                    anchors: [online.root], revocation: online.service, detachedContent: Blocks(bytes: data),
                    exportContent: false)
                let single = try await GM.sign(Blocks(bytes: data), using: signer, detached: true)
                let pinned = try await GM.verify(single, certificate: cert, detachedContent: Blocks(bytes: data))
                let restored = try await collect(pinned.content)
                precondition(mixed.signers.count == 2 && mixedOnline.signers.count == 2 && restored == data)
                let altered = try? await GM.verify(stream(nativeSigned), policy: chain.policy,
                    detachedContent: Blocks(bytes: data.dropLast()), exportContent: false)
                precondition(altered == nil)
            }
            let checked = try await GM.verify(Blocks(bytes: nativeSigned), signers: online.signers,
                anchors: [online.root], revocation: online.service, detachedContent: detached ? Blocks(bytes: data) : nil)
            var plain = Data()
            for try await part in checked.content.throwingStream { plain.append(part) }
            precondition(checked.signers.count == 2 && plain == data)
            let noExport = try await GM.verify(Blocks(bytes: nativeSigned), policy: chain.policy,
                detachedContent: detached ? Blocks(bytes: data) : nil, exportContent: false)
            let omitted = try await collect(noExport.content)
            precondition(noExport.signers.count == 2 && omitted.isEmpty)
        }
        let marker = Data("keep destination".utf8)
        for cipher in [GM.Cipher.sm4GCM, .sm4CBC] {
            try GM.signAndSeal(source, to: envelope, options: chain.options, for: [recipient], cipher: cipher)
            let result = try await GM.openAndVerify(envelope, to: output, with: identity, signers: online.signers,
                anchors: [online.root], revocation: online.service, cipher: cipher)
            precondition(result.count == 2)
            try matches(data)
            let filesOnly = try await GM.openAndVerify(envelope, with: identity, signers: online.signers,
                anchors: [online.root], revocation: online.service, cipher: cipher)
            precondition(filesOnly.count == 2)
            let sealed = OutputStream.toMemory(), restored = OutputStream.toMemory()
            try GM.signAndSeal(InputStream(data: data), to: sealed, options: chain.options,
                               for: [recipient], cipher: cipher)
            let blocked = OutputStream.toMemory()
            precondition((try? GM.openAndVerify(InputStream(data: bytes(sealed)), to: blocked,
                with: identity, policy: chain.revoked, cipher: cipher)) == nil && blocked.streamStatus == .notOpen)
            let verified = try await GM.openAndVerify(InputStream(data: bytes(sealed)), to: restored,
                with: identity, signers: online.signers, anchors: [online.root], revocation: online.service, cipher: cipher)
            precondition(verified.count == 2 && bytes(restored) == data)
            let container = Channel(), resultBytes = Channel()
            try await GM.signAndSeal(Channel(data).read, to: container.write, options: chain.options,
                                     for: [recipient], cipher: cipher)
            let rejected = try? await GM.openAndVerify(Channel(await container.bytes).read, to: resultBytes.write,
                with: identity, policy: chain.revoked, cipher: cipher)
            let empty = await resultBytes.bytes.isEmpty
            precondition(rejected == nil && empty)
            let infos = try await GM.openAndVerify(container.read, to: resultBytes.write, with: identity,
                signers: online.signers, anchors: [online.root], revocation: online.service, cipher: cipher)
            let actual = await resultBytes.bytes
            precondition(infos.count == 2 && actual == data)
            let native = try await GM.signAndSeal(Blocks(bytes: data), options: chain.options,
                                                   for: [recipient], cipher: cipher)
            let staged = scratchBytes()
            let checked = try await GM.openAndVerify(native, with: identity, signers: online.signers,
                anchors: [online.root], revocation: online.service, cipher: cipher)
            let plain = try await checked.withThrowingStream { raw in
                var value = Data()
                for try await part in raw { value.append(part) }
                return value
            }
            precondition(checked.signers.count == 2 && plain == data)
            let revoked = try? await GM.openAndVerify(Blocks(bytes: bytes(sealed)), with: identity,
                                                        policy: chain.revoked, cipher: cipher)
            precondition(revoked == nil && scratchBytes() == 0)
            let baseline = previousSnapshotSize(data)
            precondition(staged <= baseline)
            print("Native sequence sample bytes", data.count, "previous", baseline, "snapshot scratch", staged)
            try marker.write(to: output)
            precondition((try? GM.openAndVerify(envelope, to: output, with: identity, policy: chain.revoked,
                                                 cipher: cipher)) == nil)
            try matches(marker)
            try GM.seal(source, to: envelope, for: [recipient], cipher: cipher)
            try GM.open(envelope, to: output, with: identity, cipher: cipher)
            try matches(data)
        }
        try GM.seal(source, to: envelope, for: [recipient])
        var damaged = try Data(contentsOf: envelope)
        damaged[damaged.count - 1] ^= 1
        try marker.write(to: output)
        for bad in [damaged, Data(damaged.dropLast()), Data([48, 0x88]) + Data(repeating: 255, count: 8)] {
            try bad.write(to: envelope)
            precondition((try? GM.open(envelope, to: output, with: identity)) == nil)
            try matches(marker)
        }
        try GM.sign(source, to: envelope, using: signer)
        var altered = try Data(contentsOf: envelope)
        altered[altered.count - 1] ^= 1
        try altered.write(to: envelope)
        precondition((try? GM.verify(envelope, to: output, certificate: cert)) == nil)
        try matches(marker)
        for count in [0, 1, 16, 127, 128, 262143, 262144, 262145] {
            let bytes = Data(repeating: 19, count: count)
            try bytes.write(to: source)
            for cipher in [GM.Cipher.sm4CBC, .sm4GCM] {
                try GM.signAndSeal(source, to: source, using: signer, for: [recipient], cipher: cipher)
                try GM.openAndVerify(source, to: source, with: identity, certificate: cert, cipher: cipher)
                let actual = try Data(contentsOf: source)
                precondition(actual == bytes)
            }
        }
        let byteSource = AsyncStream<UInt8> { continuation in
            for byte in data.prefix(65537) { continuation.yield(byte) }
            continuation.finish()
        }
        let converted = try await collect(GM.chunks(of: byteSource))
        precondition(converted == data.prefix(65537))
        let framed = InputStream(data: Data([1, 2, 3]))
        framed.open()
        defer { framed.close() }
        try GM.seal(framed, to: OutputStream.toMemory(), for: [recipient], contentLength: 2)
        var last: UInt8 = 0
        precondition(framed.read(&last, maxLength: 1) == 1 && last == 3)
        print("Verified asynchronous and Foundation streams, two signers, online verification and framed input")
        print("Verified streaming signed, detached, sealed and combined files, chunk boundaries and atomic failure")
    }

    @MainActor static func main() async throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        if CommandLine.arguments[2] == "--pipe" {
            try await pipeCheck(dir, mode: CommandLine.arguments[3], size: Int(CommandLine.arguments[4])!)
            return
        }
        if CommandLine.arguments.last == "--large-file" {
            try await largeFile(dir, wide: ProcessInfo.processInfo.environment["PDF_GM_WIDE_DER"] == "1")
            return
        }
        if CommandLine.arguments.last == "--reopen" {
            try await scoped(dir, reopen: true)
            return
        }
        func read(_ name: String) throws -> Data { try Data(contentsOf: dir.appendingPathComponent(name)) }
        func credential(_ name: String) throws -> (SecCertificate, SecKey) {
            let cert = SecCertificateCreateWithData(nil, try read(name + ".cer") as CFData)!
            let ec = ["e", "f", "g"].contains(name)
            let attrs = [kSecAttrKeyType: ec ? kSecAttrKeyTypeECSECPrimeRandom : kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
            let key = SecKeyCreateWithData(try read(name + (ec ? ".raw" : ".der")) as CFData, attrs as CFDictionary, nil)!
            return (cert, key)
        }
        let a = try credential("a"), b = try credential("b"), outsider = try credential("c")
        let e = try credential("e"), f = try credential("f"), g = try credential("g")
        let modern = try ["x", "y", "s"].map { label in
            let certificate = SecCertificateCreateWithData(nil, try read(label + ".cer") as CFData)!
            let key = try read(label + ".der")
            let identity = PDFRecipientIdentity(certificate: certificate, privateKeyPKCS8: key)!
            precondition(PDFRecipientIdentity(certificate: certificate, privateKeyPKCS8: key + Data([0])) == nil)
            return (certificate, key, identity)
        }
        for index in modern.indices {
            precondition(PDFRecipientIdentity(certificate: modern[index].0,
                                              privateKeyPKCS8: modern[(index + 1) % 3].1) == nil)
        }
        let both = [a, b].map { SecIdentityCreate(nil, $0.0, $0.1)! }
        let ecIDs = [e, f, g].map { SecIdentityCreate(nil, $0.0, $0.1)! }
        let all = both + [ecIDs[0]]
        func checkSignature(_ bytes: Data, password: String) {
            let document = PDFDocument(data: bytes)!
            precondition(document.isLocked && document.unlock(withPassword: password))
            precondition(!document.allowsDocumentChanges && document.pageCount == 2)
            precondition(document.dataRepresentation() == bytes)
            precondition(document.dataRepresentation(options: [PDFDocumentWriteOption.requiresMACOption: true]) == nil)
            var altered = bytes
            let key = Data("/Contents <".utf8)
            let start = altered.range(of: key)!.upperBound
            let end = altered[start...].firstIndex(of: 62)!
            let last = altered[start..<end].lastIndex(where: { $0 != 48 })!
            altered[last] = 48
            precondition(PDFDocument(data: altered)?.unlock(withPassword: password) != true)
        }
        checkSignature(try read("external.pdf"), password: "owner")
        for name in ["mac", "standardmac"] {
            for prefix in ["bad-", "tag-", "tail-"] {
                let bad = PDFDocument(data: try read(prefix + name + ".pdf"))!
                precondition(!bad.unlock(withIdentity: both[0]) && !bad.unlock(withPassword: "owner") && bad.isLocked)
            }
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let (cert, key, identity) = modern[2]
        let second = SecCertificateCreateWithData(nil, try read("t.cer") as CFData)!
        let other = PDFRecipientIdentity(certificate: second, privateKeyPKCS8: try read("t.der"))!
        let signer = PDFSM2Signer(certificate: cert, privateKeyPKCS8: key)!
        precondition(PDFSM2Signer(certificate: second, privateKeyPKCS8: key) == nil)
        precondition(PDFSM2Signer(certificate: modern[0].0, privateKeyPKCS8: modern[0].1) == nil)
        let gmOptions: [PDFDocumentWriteOption: Any] = [
            .sm4EncryptionOption: true, .recipientsOption: [PDFEncryptionRecipient(certificate: cert)]
        ]
        let source = PDFDocument(data: original)!
        let sign = PDFDocumentWriteOption.sm2SignerOption
        let replaceGM = PDFDocumentWriteOption.recipientsOption
        let addGM = PDFDocumentWriteOption.additionalRecipientsOption
        let detached = source.dataRepresentation(options: [sign: signer])!
        precondition(PDFSM2Signer.verify(detached, certificate: cert))
        precondition(!PDFSM2Signer.verify(detached, certificate: second))
        precondition(!PDFSM2Signer.verify(detached + Data([10]), certificate: cert))
        precondition(PDFDocument(data: detached)?.pageCount == source.pageCount)
        try detached.write(to: dir.appendingPathComponent("sm2.pdf"))
        try checkContainers(original, directory: dir, signer: signer, certificate: cert,
                            recipient: second, receiver: other, sender: identity)
        let chain = try Chain(directory: dir, bytes: original, recipient: second, receiver: other)
        try await scoped(dir, reopen: false)
        let online = try await Online(directory: dir, receiver: other, bytes: original)
        let external = try PDFGMEnvelope.open(read("external-gm.der"), with: identity)
        precondition(external == original)
        let empty = try PDFGMEnvelope.seal(Data(), for: [cert])
        let emptyBytes = try PDFGMEnvelope.open(empty, with: identity)
        precondition(emptyBytes.isEmpty)
        let envelope = try PDFGMEnvelope.seal(detached, for: [cert, second])
        try envelope.write(to: dir.appendingPathComponent("gm.der"))
        for recipient in [identity, other] {
            let opened = try PDFGMEnvelope.open(envelope, with: recipient)
            precondition(opened == detached)
        }
        var badTag = envelope
        badTag[badTag.count - 1] ^= 1
        precondition((try? PDFGMEnvelope.open(badTag, with: identity)) == nil)
        precondition((try? PDFGMEnvelope.open(envelope, with: modern[0].2)) == nil)
        precondition((try? PDFGMEnvelope.seal(original, for: [cert, cert])) == nil)
        precondition(source.dataRepresentation(options: [PDFDocumentWriteOption.sm4EncryptionOption: true]) == nil)
        precondition(source.dataRepresentation(options: [PDFDocumentWriteOption.sm4EncryptionOption: true,
            replaceGM: [PDFEncryptionRecipient(certificate: a.0)]]) == nil)
        let encrypted = source.dataRepresentation(options: gmOptions)!
        let editor = PDFDocument(data: encrypted)!
        precondition(editor.isLocked && !editor.unlock(withRecipientIdentities: [other]))
        precondition(editor.unlock(withRecipientIdentities: [identity]))
        let note = PDFAnnotation(bounds: CGRect(x: 10, y: 20, width: 40, height: 50), forType: .text)
        note.contents = "SM4 edit"
        editor.page(at: 0)!.addAnnotation(note)
        let savedGM = editor.dataRepresentation()!
        try savedGM.write(to: dir.appendingPathComponent("sm4.pdf"))
        let reader = PDFDocument(data: savedGM)!
        precondition(reader.unlock(withRecipientIdentities: [identity]))
        precondition(reader.page(at: 0)!.annotations.contains { $0.contents == "SM4 edit" })
        let limitedGM = PDFEncryptionRecipient(certificate: second, permissions: .init(rawValue: 0))
        let extendedGM = editor.dataRepresentation(options: [addGM: [limitedGM]])!
        let viewer = PDFDocument(data: extendedGM)!
        precondition(viewer.unlock(withRecipientIdentities: [other]) && !viewer.allowsCopying)
        precondition(viewer.dataRepresentation() == extendedGM)
        precondition(PDFDocument(data: extendedGM)!.unlock(withRecipientIdentities: [identity]))
        let rotatedGM = editor.dataRepresentation(options: [replaceGM: [PDFEncryptionRecipient(certificate: second)]])!
        let nextGM = PDFDocument(data: rotatedGM)!
        precondition(!nextGM.unlock(withRecipientIdentities: [identity]) && nextGM.unlock(withRecipientIdentities: [other]))
        let signedGM = editor.dataRepresentation(options: [sign: signer])!
        try signedGM.write(to: dir.appendingPathComponent("sm2-sm4.pdf"))
        precondition(PDFSM2Signer.verify(signedGM, certificate: cert))
        let signedView = PDFDocument(data: signedGM)!
        precondition(signedView.unlock(withRecipientIdentities: [identity]) && !signedView.allowsDocumentChanges)
        precondition(signedView.dataRepresentation() == signedGM)
        var damaged = signedGM
        damaged[damaged.range(of: Data("stream\n".utf8))!.upperBound] ^= 1
        precondition(!PDFSM2Signer.verify(damaged, certificate: cert))
        precondition(PDFDocument(data: damaged)?.unlock(withRecipientIdentities: [identity]) != true)
        print("Verified SM2 signing, SM4 editing, recipient permissions and GM envelope authentication")
        for name in CommandLine.arguments.dropFirst(3) {
            print("Checking", name)
            let input = try read(name + ".pdf")
            let doc = PDFDocument(data: input)!
            let password = name == "pw" || name == "pw4"
            let embedded = name == "ef" || password || name == "damaged"
            precondition(doc.isEncrypted && doc.isLocked != embedded && doc.areEmbeddedFilesLocked == embedded)
            precondition(!doc.unlock(withPassword: "wrong"))
            precondition(!doc.unlock(withCertificate: outsider.0, privateKey: outsider.1))
            precondition(!doc.unlock(withCertificate: a.0, privateKey: b.1))
            precondition(doc.dataRepresentation() == input)
            let preview = doc.page(at: 0)
            if embedded {
                precondition(preview?.string?.isEmpty == false && !doc.allowsDocumentChanges)
                precondition(attachment(doc)?.isEmpty != false)
            }
            if name == "damaged" {
                precondition(!doc.unlock(withPassword: "owner") && doc.areEmbeddedFilesLocked)
                precondition(doc.dataRepresentation() == input && doc.page(at: 0) === preview)
                print("Verified damaged attachment rejected without replacing preview")
                continue
            }
            if name == "curves" {
                precondition(doc.unlock(withRecipientIdentities: [modern[0].2]))
            } else if name == "named" {
                precondition(!doc.unlock(withIdentities: both) && doc.isLocked)
                precondition(doc.unlock(withIdentities: all))
                precondition(doc.encryptionFilterNames == ["Review", "Streams", "Strings"])
            } else if name == "multi" {
                precondition(!doc.unlock(withIdentity: both[0]) && !doc.unlock(withIdentity: both[1]) && doc.isLocked)
                precondition(doc.unlock(withIdentities: both))
            } else if name.hasPrefix("book"), let index = Int(name.dropFirst(4)) {
                for (_, _, identity) in modern {
                    let probe = PDFDocument(data: input)!
                    precondition(probe.unlock(withRecipientIdentities: [identity]) && probe.permissionsStatus == .owner)
                }
                let pair = modern[index % 3]
                precondition(doc.unlock(withCertificate: pair.0, privateKeyPKCS8: pair.1))
            } else if name == "ec" {
                precondition(doc.unlock(withCertificate: e.0, privateKey: e.1))
            } else if name == "standardmac" {
                precondition(doc.unlock(withPassword: "reader") && doc.permissionsStatus == .user)
                precondition(doc.unlock(withPassword: "owner"))
            } else if password {
                precondition(doc.unlock(withPassword: "reader") && doc.permissionsStatus == .user)
                precondition(!doc.areEmbeddedFilesLocked && !doc.allowsDocumentChanges)
                precondition(attachment(doc) == original && doc.dataRepresentation() == input)
                precondition(doc.unlock(withPassword: "owner"))
            } else {
                precondition(doc.unlock(withIdentity: SecIdentityCreate(nil, a.0, a.1)!))
            }
            if name == "limited" {
                precondition(doc.permissionsStatus == .user && doc.pageCount > 0 && !doc.allowsCopying)
                precondition(!doc.allowsPrinting && !doc.allowsDocumentChanges && doc.page(at: 0)?.string == nil)
                let rotation = doc.page(at: 0)!.rotation
                doc.page(at: 0)!.rotation += 90
                precondition(doc.page(at: 0)!.rotation == rotation && doc.dataRepresentation() == input)
                precondition(doc.dataRepresentation(options: [PDFDocumentWriteOption.accessPermissionsOption: 255]) == nil)
                print("Verified restricted recipient remains read-only")
                continue
            }
            precondition(doc.permissionsStatus == .owner && !doc.areEmbeddedFilesLocked)
            let page = doc.page(at: 0)!
            if embedded { precondition(page === preview && attachment(doc) == original) }
            let annotation = PDFAnnotation(bounds: CGRect(x: 35, y: 35, width: 22, height: 22), forType: .text)
            annotation.contents = "Recipient edit"
            page.addAnnotation(annotation)
            precondition(page.annotations.contains { $0 === annotation })
            if name == "named" {
                let replace = PDFDocumentWriteOption.filterRecipientsOption
                let add = PDFDocumentWriteOption.additionalFilterRecipientsOption
                let owners = [e, f, g].map { PDFEncryptionRecipient(certificate: $0.0) }
                let modernList = modern.map { PDFEncryptionRecipient(certificate: $0.0) }
                let review = doc.dataRepresentation(options: [replace: ["Review": modernList]])!
                let base = [a, b].map { PDFRecipientIdentity(certificate: $0.0, privateKey: $0.1)! }
                precondition(!PDFDocument(data: review)!.unlock(withIdentities: all))
                for (_, _, identity) in modern {
                    let check = PDFDocument(data: review)!
                    precondition(!check.unlock(withRecipientIdentities: [identity]) && check.isLocked)
                    precondition(check.unlock(withRecipientIdentities: base + [identity]))
                }
                try review.write(to: dir.appendingPathComponent("out-reviewcurves.pdf"))
                let changes = ["Streams": [owners[0]], "Review": [owners[1], owners[2]]]
                precondition(doc.dataRepresentation(options: [replace: ["Unknown": owners]]) == nil)
                precondition(doc.dataRepresentation(options: [add: ["Review": [owners[0]]]]) == nil)
                let changed = doc.dataRepresentation(options: [replace: changes])!
                let extended = doc.dataRepresentation(options: [add: ["Review": [owners[1]]]])!
                try changed.write(to: dir.appendingPathComponent("out-changed.pdf"))
                try extended.write(to: dir.appendingPathComponent("out-extended.pdf"))
                let result = PDFDocument(data: changed)!
                precondition(!result.unlock(withIdentities: all))
                precondition(result.unlock(withIdentities: [ecIDs[0], both[1], ecIDs[1]]))
                for id in ecIDs.prefix(2) {
                    precondition(PDFDocument(data: extended)!.unlock(withIdentities: both + [id]))
                }
            }
            if name == "standardmac" {
                let change: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "new", .ownerPasswordOption: "next"]
                let rotated = doc.dataRepresentation(options: change)!
                try rotated.write(to: dir.appendingPathComponent("out-rotated.pdf"))
                let reopened = PDFDocument(data: rotated)!
                precondition(!reopened.unlock(withPassword: "owner") && reopened.unlock(withPassword: "next"))
            }
            if name == "mac" {
                let plain = PDFDocument(data: original)!
                let mark = PDFAnnotation(bounds: annotation.bounds, forType: .text)
                mark.contents = "Recipient edit"
                plain.page(at: 0)!.addAnnotation(mark)
                let owner = PDFEncryptionRecipient(certificate: a.0)
                let extra = PDFEncryptionRecipient(certificate: e.0)
                let limited = PDFEncryptionRecipient(certificate: outsider.0, permissions: .init(rawValue: 0))
                let replace = PDFDocumentWriteOption.recipientsOption
                let add = PDFDocumentWriteOption.additionalRecipientsOption
                precondition(doc.dataRepresentation(options: [replace: [limited]]) == nil)
                precondition(doc.dataRepresentation(options: [add: [owner]]) == nil)
                precondition(doc.dataRepresentation(options: [replace: [owner, owner]]) == nil)
                let options: [PDFDocumentWriteOption: Any] = [
                    .userPasswordOption: "new", .ownerPasswordOption: "next", .requiresMACOption: true
                ]
                let passwordMAC = plain.dataRepresentation(options: options)!
                try passwordMAC.write(to: dir.appendingPathComponent("out-passwordmac.pdf"))
                var signing = options
                signing[.macSignerOption] = PDFMACSigner(identity: both[0])
                let signed = plain.dataRepresentation(options: signing)!
                try signed.write(to: dir.appendingPathComponent("out-signed.pdf"))
                checkSignature(signed, password: "next")
                let targets = modern.map { PDFEncryptionRecipient(certificate: $0.0) }
                let restricted = modern.map { PDFEncryptionRecipient(certificate: $0.0, permissions: .init(rawValue: 0)) }
                let locked = doc.dataRepresentation(options: [replace: [owner] + restricted])!
                for (_, _, identity) in modern {
                    let check = PDFDocument(data: locked)!
                    precondition(check.unlock(withRecipientIdentities: [identity]))
                    precondition(!check.allowsCopying && !check.allowsDocumentChanges && check.dataRepresentation() == locked)
                    precondition(check.dataRepresentation(options: [replace: targets]) == nil)
                }
                let newPolicy = plain.dataRepresentation(options: [replace: targets])!
                let extraPolicy = doc.dataRepresentation(options: [add: targets])!
                let newList = doc.dataRepresentation(options: [replace: targets])!
                for (label, data) in [("newcurves", newPolicy), ("addcurves", extraPolicy), ("replacecurves", newList)] {
                    try data.write(to: dir.appendingPathComponent("out-" + label + ".pdf"))
                    precondition(PDFDocument(data: data)!.unlock(withIdentity: both[0]) == (label == "addcurves"))
                    for (cert, key, _) in modern {
                        let probe = PDFDocument(data: data)!
                        precondition(probe.unlock(withCertificate: cert, privateKeyPKCS8: key))
                        precondition(probe.page(at: 0)!.annotations.contains { $0.contents == "Recipient edit" })
                    }
                }
                let created = plain.dataRepresentation(options: [replace: [owner, extra]])!
                let added = doc.dataRepresentation(options: [add: [extra]])!
                let replaced = doc.dataRepresentation(options: [replace: [limited, PDFEncryptionRecipient(certificate: g.0)]])!
                for (label, data) in [("created", created), ("added", added), ("replaced", replaced)] {
                    try data.write(to: dir.appendingPathComponent("out-" + label + ".pdf"))
                }
                let changed = PDFDocument(data: replaced)!
                precondition(!changed.unlock(withIdentity: both[0]) && !changed.unlock(withIdentity: both[1]))
                precondition(changed.unlock(withCertificate: outsider.0, privateKey: outsider.1))
                precondition(!changed.allowsCopying && changed.permissionsStatus == .user)
                precondition(changed.unlock(withCertificate: g.0, privateKey: g.1))
                precondition(changed.permissionsStatus == .owner)
            }
            if name.hasPrefix("book"), let index = Int(name.dropFirst(4)) {
                let gm = doc.dataRepresentation(options: gmOptions)!
                let reopenedGM = PDFDocument(data: gm)!
                precondition(reopenedGM.unlock(withRecipientIdentities: [identity]) && reopenedGM.pageCount == doc.pageCount)
                let signedBook = reopenedGM.dataRepresentation(options: [sign: signer])!
                precondition(PDFSM2Signer.verify(signedBook, certificate: cert))
                try await scoped(dir, reopen: false, book: signedBook, recipient: (second, other))
                try await streamFiles(dir, data: signedBook, cert: cert, signer: signer, recipient: second,
                                      identity: other, chain: chain, online: online)
                print("Verified versioned indirect, partitioned and delta CRLs", name, doc.pageCount)
                let signedContainer = try PDFGMEnvelope.sign(signedBook, options: chain.options)
                let verified = try PDFGMEnvelope.verify(signedContainer, policy: chain.policy).data
                precondition(verified == signedBook)
                let remote = try await PDFGMEnvelope.verify(signedContainer, signers: online.signers,
                                                           anchors: [online.root], revocation: online.service)
                precondition(remote.data == signedBook)
                for mode in [PDFGMEnvelope.Cipher.sm4CBC, .sm4GCM] {
                    let combined = try PDFGMEnvelope.signAndSeal(verified, options: chain.options, for: [second], cipher: mode)
                    let restored = try PDFGMEnvelope.openAndVerify(combined, with: other, policy: chain.policy, cipher: mode).data
                    precondition(restored == signedBook)
                }
                print("Verified signed and combined GM containers", name, doc.pageCount)
                let wrapped = try PDFGMEnvelope.seal(signedBook, for: [cert])
                let unwrapped = try PDFGMEnvelope.open(wrapped, with: identity)
                let book = PDFDocument(data: unwrapped)!
                precondition(book.unlock(withRecipientIdentities: [identity]) && book.pageCount == doc.pageCount)
                precondition(book.page(at: 0)?.annotations.contains { $0.contents == "Recipient edit" } == true)
                let identity = ecIDs[index % 3]
                let signed = doc.dataRepresentation(options: [
                    PDFDocumentWriteOption.macSignerOption: PDFMACSigner(identity: identity)
                ])!
                let result = PDFDocument(data: signed)!
                precondition(result.unlock(withIdentity: both[1]) && !result.allowsDocumentChanges)
                precondition(result.dataRepresentation() == signed && result.pageCount == doc.pageCount)
                precondition(result.page(at: 0)?.annotations.contains { $0.contents == "Recipient edit" } == true)
                try signed.write(to: dir.appendingPathComponent("out-signed-" + name + ".pdf"))
            }
            let target = dir.appendingPathComponent("out-\(name).pdf")
            precondition(doc.write(to: target))
            let saved = try Data(contentsOf: target)
            if password {
                let options: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "next-reader", .ownerPasswordOption: "next-owner"]
                let changed = PDFDocument(data: doc.dataRepresentation(options: options)!)!
                precondition(!changed.isLocked && changed.areEmbeddedFilesLocked)
                precondition(!changed.unlock(withPassword: "reader") && !changed.unlock(withPassword: "owner"))
                precondition(changed.unlock(withPassword: "next-reader") && attachment(changed) == original)
                precondition(changed.unlock(withPassword: "next-owner") && changed.permissionsStatus == .owner)
            } else if name != "standardmac" {
                let options: [PDFDocumentWriteOption: Any] = [.userPasswordOption: "reader", .ownerPasswordOption: "owner"]
                precondition(!doc.write(to: target, withOptions: options))
                let unchanged = try Data(contentsOf: target)
                precondition(unchanged == saved)
            }
            let copy = doc.copy() as! PDFDocument
            for data in try [saved, copy.serialized()] {
                let result = PDFDocument(data: data)!
                precondition(result.isEncrypted && result.isLocked != embedded)
                if name == "curves" { precondition(result.unlock(withRecipientIdentities: [modern[2].2])) }
                else if name == "named" { precondition(result.unlock(withIdentities: all)) }
                else if name == "multi" { precondition(result.unlock(withIdentities: both)) }
                else if name == "ec" { precondition(result.unlock(withCertificate: f.0, privateKey: f.1)) }
                else if password || name == "standardmac" { precondition(result.unlock(withPassword: "owner")) }
                else { precondition(result.unlock(withCertificate: b.0, privateKey: b.1)) }
                precondition(result.page(at: 0)!.annotations.contains { $0.contents == "Recipient edit" })
                if embedded { precondition(attachment(result) == original) }
                precondition(result.pageCount == doc.pageCount)
                for index in 0..<doc.pageCount {
                    precondition(result.page(at: index)?.string == doc.page(at: index)?.string)
                }
            }
            print("Verified recipient edit", name, doc.pageCount)
        }
    }
}
