import SwiftUI
import Network
import CryptoKit
import Security
import dnssd

private enum ReaderPairing {
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.synomancer.reading.local",
         kSecAttrAccount as String: "home-v1"]
    }

    static func load() -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, data.count == 32 else { return nil }
        return data
    }

    static func save(_ key: Data) -> Bool {
        var entry = query
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        entry[kSecValueData as String] = key
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }
}

@Observable @MainActor
final class ReaderLANController {
    static let shared = ReaderLANController()
    private static let preference = "readerHomeLANEnabled"
    private(set) var enabled = false
    private(set) var status = ""
    private(set) var paired = false
    private var key: Data?
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var discoveryNeedsRestart = false
    private var peers = Set<NWEndpoint>()
    private var sessions = [UUID: Task<Void, Never>]()
    private var pulling = Set<NWEndpoint>()
    private var epoch = UUID()
    private var presenter: ReaderBookFolder.Presenter?
    private var workspace: ReaderImportSource?
    private var monitor: Task<Void, Never>?
    private var pendingScan: Task<Void, Never>?
    private var scanning = false
    private var needsScan = false

    func restore() {
        guard monitor == nil else { return }
        paired = ReaderPairing.load() != nil
        if UserDefaults.standard.bool(forKey: Self.preference) { setEnabled(true) }
        monitor = Task {
            while !Task.isCancelled {
                await scan()
                sync()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func scheduleScan() {
        pendingScan?.cancel()
        pendingScan = Task {
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            pendingScan = nil
            await scan()
        }
    }

    private func scan() async {
        if scanning { needsScan = true; return }
        scanning = true
        defer {
            scanning = false
            if needsScan { needsScan = false; scheduleScan() }
        }
        do {
            let access = try await ReaderLibrary.shared.localBookWorkspace()
            if workspace?.url != access?.url {
                if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
                workspace = access
                presenter = nil
                if let access {
                    let observer = ReaderBookFolder.Presenter(access.url) {
                        Task { @MainActor in ReaderLANController.shared.scheduleScan() }
                    }
                    presenter = observer
                    NSFileCoordinator.addFilePresenter(observer)
                }
                if enabled { restart() }
            }
            if let access {
                try await ReaderHomeIndex.shared.register(access, account: ReaderCloudController.shared.libraryRevision)
            }
        } catch { status = error.localizedDescription }
    }

    private(set) var ticket: ReaderPairingTicket?
    private(set) var searching = false
    private(set) var candidates = [String: NWEndpoint]()
    private(set) var exchanging = false
    private(set) var pairingStatus = ""
    private(set) var invitation = ""
    private var pairingEpoch = UUID()
    private var pairingServer: NWListener?
    private var pairingBrowser: NWBrowser?
    private var pairingConnection: NWConnection?
    private var expiry: Task<Void, Never>?

    func cancelPairing(_ message: String = "") {
        pairingEpoch = UUID()
        expiry?.cancel()
        expiry = nil
        ticket = nil
        pairingServer?.cancel()
        pairingServer = nil
        pairingBrowser?.cancel()
        pairingBrowser = nil
        pairingConnection?.cancel()
        pairingConnection = nil
        exchanging = false
        searching = false
        invitation = ""
        candidates.removeAll()
        pairingStatus = message
    }

    private static func localTCP() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    func invite() {
        cancelPairing()
        let token = pairingEpoch
        do {
            let server = try NWListener(using: Self.localTCP())
            invitation = "Synomancer-" + UUID().uuidString.prefix(6)
            server.service = .init(name: invitation, type: ReaderPairingExchange.service)
            server.newConnectionHandler = { connection in
                Task { @MainActor in
                    guard self.pairingEpoch == token, !self.exchanging,
                          self.ticket?.reserve() == true, let code = self.ticket?.code else {
                        connection.cancel()
                        return
                    }
                    self.exchange(connection, code: code, host: true)
                }
            }
            server.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    Task { @MainActor in
                        if self.pairingEpoch == token { self.cancelPairing(error.localizedDescription) }
                    }
                }
            }
            pairingServer = server
            let value = ReaderPairingTicket()
            ticket = value
            let deadline = value.deadline
            expiry = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if token == pairingEpoch { cancelPairing("配对码已过期，请重新添加设备") }
            }
            server.start(queue: .main)
        } catch { cancelPairing(error.localizedDescription) }
    }

    func discoverInvitations() {
        cancelPairing()
        guard !paired else { return }
        let token = pairingEpoch
        searching = true
        let discovery = NWBrowser(for: .bonjour(type: ReaderPairingExchange.service, domain: "local."),
                                  using: Self.localTCP())
        discovery.browseResultsChangedHandler = { results, _ in
            Task { @MainActor in
                guard self.pairingEpoch == token else { return }
                var available = [String: NWEndpoint]()
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint, name.hasPrefix("Synomancer-") {
                        available[name] = result.endpoint
                    }
                }
                self.candidates = available
            }
        }
        discovery.stateUpdateHandler = { state in
            switch state {
            case .waiting(let error), .failed(let error):
                Task { @MainActor in
                    if self.pairingEpoch == token { self.cancelPairing(error.localizedDescription) }
                }
            default: break
            }
        }
        pairingBrowser = discovery
        discovery.start(queue: .main)
    }

    func join(_ name: String, code: String) {
        guard searching, !paired, !exchanging, ReaderPairingTicket.valid(code),
              let endpoint = candidates[name] else { return }
        exchange(NWConnection(to: endpoint, using: Self.localTCP()), code: code, host: false)
    }

    private func exchange(_ connection: NWConnection, code: String, host: Bool) {
        let token = pairingEpoch
        pairingConnection = connection
        exchanging = true
        pairingStatus = ""
        Task {
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                connection.cancel()
            }
            defer {
                timeout.cancel()
                connection.cancel()
                if token == pairingEpoch { exchanging = false; pairingConnection = nil }
            }
            do {
                let wire = ReaderLANWire(connection: connection)
                try await wire.startPairing()
                let exchange = try ReaderPairingExchange(host: host, code: code)
                if host {
                    let wrapping = try await exchange.verify(wire)
                    guard token == pairingEpoch else { return }
                    guard ticket?.consume() == true else { cancelPairing("配对码已过期"); return }
                    expiry?.cancel()
                    pairingServer?.cancel()
                    pairingServer = nil
                    ticket = nil
                    let secret: Data
                    if paired {
                        guard let existing = ReaderPairing.load() else { cancelPairing("无法读取同步密钥"); return }
                        secret = existing
                    } else {
                        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                        guard ReaderPairing.save(secret) else { cancelPairing("无法保存同步密钥"); return }
                        paired = true
                    }
                    setEnabled(true)
                    try await ReaderPairingExchange.release(secret, using: wrapping, to: wire)
                    guard try await wire.read(1) == Data([1]) else { throw ReaderLANWire.Failure.invalid }
                } else {
                    let secret = try await exchange.join(wire)
                    guard token == pairingEpoch, !paired else { return }
                    guard ReaderPairing.save(secret) else { cancelPairing("无法保存同步密钥"); return }
                    paired = true
                    setEnabled(true)
                    try? await wire.send(Data([1]))
                }
                if token == pairingEpoch { cancelPairing("配对成功") }
            } catch {
                guard token == pairingEpoch else { return }
                if host { ticket?.failAttempt() }
                if host, let ticket {
                    if ticket.attempts == 0 { cancelPairing("已失败 3 次，配对码已失效") }
                    else { pairingStatus = "配对失败，还可尝试 \(ticket.attempts) 次" }
                } else if host {
                    cancelPairing("未收到设备确认，配对码已失效")
                } else {
                    pairingStatus = "配对失败，请检查四位配对码和网络"
                }
            }
        }
    }

    func forget() {
        setEnabled(false)
        let result = SecItemDelete(ReaderPairing.query as CFDictionary)
        if result == errSecSuccess || result == errSecItemNotFound { paired = false }
        else { status = "无法删除同步密钥" }
    }

    func setEnabled(_ value: Bool) {
        if !value { cancelPairing() }
        key = value ? ReaderPairing.load() : nil
        enabled = key != nil
        UserDefaults.standard.set(enabled, forKey: Self.preference)
        restart()
        if value && !enabled { status = "无法读取同步密钥" }
    }

    private func restart() {
        epoch = UUID()
        let token = epoch
        browser?.cancel()
        listener?.cancel()
        discoveryNeedsRestart = false
        for task in sessions.values { task.cancel() }
        sessions.removeAll()
        pulling.removeAll()
        peers.removeAll()
        status = ""
        guard let key else { return }
        do {
            let service = ReaderLANWire.service
            let name = UUID().uuidString
            let server = try NWListener(using: ReaderLANWire.parameters(key))
            server.service = .init(name: name, type: service)
            server.newConnectionHandler = { connection in
                Task { @MainActor in
                    guard self.epoch == token else { connection.cancel(); return }
                    self.run(connection, pulling: nil, target: nil)
                }
            }
            server.stateUpdateHandler = { state in
                switch state {
                case .waiting(let error):
                    Task { @MainActor in self.discoveryFailed(error, token: token, terminal: false) }
                case .failed(let error):
                    Task { @MainActor in self.discoveryFailed(error, token: token, terminal: true) }
                default: break
                }
            }
            listener = server
            server.start(queue: .main)
            let discovery = NWBrowser(for: .bonjour(type: service, domain: "local."), using: .tcp)
            discovery.browseResultsChangedHandler = { results, _ in
                let endpoints = results.compactMap { result -> NWEndpoint? in
                    guard case .service(let peer, _, _, _) = result.endpoint, peer != name else { return nil }
                    return result.endpoint
                }
                Task { @MainActor in
                    guard self.epoch == token, !self.discoveryNeedsRestart else { return }
                    self.peers = Set(endpoints)
                    self.sync()
                }
            }
            discovery.stateUpdateHandler = { state in
                switch state {
                case .waiting(let error):
                    Task { @MainActor in self.discoveryFailed(error, token: token, terminal: false) }
                case .failed(let error):
                    Task { @MainActor in self.discoveryFailed(error, token: token, terminal: true) }
                default: break
                }
            }
            browser = discovery
            discovery.start(queue: .main)
            status = "正在查找附近设备"
        } catch {
            discoveryNeedsRestart = true
            status = error.localizedDescription
        }
    }

    private func discoveryFailed(_ error: NWError, token: UUID, terminal: Bool) {
        guard epoch == token else { return }
        status = error.localizedDescription
        // A defunct Bonjour session needs new Network.framework objects even in the waiting state.
        if terminal || error == .dns(Int32(kDNSServiceErr_DefunctConnection)) {
            discoveryNeedsRestart = true
            peers.removeAll()
        }
    }

    func sync(target: String? = nil) {
        guard let key else { return }
        if discoveryNeedsRestart {
            restart()
            return
        }
        if peers.isEmpty { status = "正在查找附近设备" }
        for peer in peers where target != nil || !pulling.contains(peer) {
            run(NWConnection(to: peer, using: ReaderLANWire.parameters(key)), pulling: peer, target: target)
        }
    }

    private func run(_ connection: NWConnection, pulling peer: NWEndpoint?, target: String?) {
        guard enabled, sessions.count < 8 else { connection.cancel(); return }
        let id = UUID()
        let token = epoch
        if let peer, target == nil { pulling.insert(peer) }
        sessions[id] = Task {
            defer {
                connection.cancel()
                sessions[id] = nil
                if token == epoch, let peer, target == nil { pulling.remove(peer) }
            }
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                connection.cancel()
            }
            defer { timeout.cancel() }
            do {
                let conflicts: Set<String> = try await withTaskCancellationHandler {
                    let wire = ReaderLANWire(connection: connection)
                    try await wire.start()
                    guard let access = try await ReaderLibrary.shared.localBookWorkspace() else {
                        throw ReaderBookFolder.Failure.unavailable
                    }
                    defer { withExtendedLifetime(access) {} }
                    try Task.checkCancellation()
                    if peer == nil {
                        try await ReaderHomeIndex.shared.serve(wire, root: access.url)
                        return []
                    } else {
                        return try await ReaderHomeIndex.shared.pull(wire, root: access.url, target: target)
                    }
                } onCancel: { connection.cancel() }
                guard token == epoch else { return }
                if peer != nil {
                    status = conflicts.isEmpty ? "已完成接收检查" : "有 \(conflicts.count) 项同名文件冲突，已保留两端的文件"
                    scheduleScan()
                }
            } catch {
                if token == epoch && peer != nil { status = "连接或同步失败，请检查设备配对、网络和主目录" }
            }
        }
    }

    func resolve(_ payload: ReaderHandoff) async throws -> ReaderBook? {
        guard let access = try await ReaderLibrary.shared.localBookWorkspace() else { return nil }
        let digest = payload.generation.bookID
        let token = epoch
        let discoveryDeadline = ContinuousClock.now + .seconds(5)
        let deadline = ContinuousClock.now + .seconds(90)
        var requested = false
        repeat {
            try Task.checkCancellation()
            if let book = try await ReaderHomeIndex.shared.lookup(digest, in: access), payload.matches(book) {
                if payload.format != .pdf || payload.revision == nil { return book }
                if let id = payload.revision,
                   let revision = try await ReaderLibrary.shared.pdfRevision(id, for: digest),
                   (try? await ReaderLibrary.shared.file(for: revision)) != nil { return book }
            }
            guard enabled, token == epoch, payload.revision == nil || payload.format == .pdf else { return nil }
            if !requested && !peers.isEmpty { sync(target: digest); requested = true }
            if requested && sessions.isEmpty { break }
            if !requested && ContinuousClock.now >= discoveryDeadline { break }
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        return nil
    }
}

struct ReaderLANSettings: View {
    private let controller = ReaderLANController.shared
    @State private var code = ""
    @State private var selected = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网直连").font(.headline)
            Text("配对设备可读取主目录及子目录中的 PDF、PDF 修订历史、EPUB 及其阅读记录。请只与自己的设备共享配对码。")
                .font(.caption).foregroundStyle(.secondary)
            if controller.paired {
                Toggle("双向同步主目录书籍", isOn: Binding(get: { controller.enabled }, set: controller.setEnabled))
                HStack {
                    Button("立即同步") { controller.sync() }.disabled(!controller.enabled)
                    Button("解除配对", role: .destructive) { controller.forget() }
                }
            }
            if let ticket = controller.ticket {
                Text(controller.invitation).font(.caption)
                Text(ticket.code).font(.largeTitle.monospacedDigit().bold())
                Text("请在另一台设备上输入。2 分钟内有效，失败 3 次即失效。").font(.caption)
            } else if controller.searching {
                let names = controller.candidates.keys.sorted()
                let name = names.count == 1 ? names[0] : selected
                if names.isEmpty {
                    ProgressView("正在查找附近的设备…")
                } else {
                    if names.count == 1 {
                        Text(name)
                    } else {
                        Picker("附近设备", selection: $selected) {
                            Text("选择设备").tag("")
                            ForEach(names, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    SecureField("四位配对码", text: $code)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .onChange(of: code) {
                            code = String(code.filter { $0.isASCII && $0.isNumber }.prefix(4))
                        }
                    Button("配对并启用直连") { controller.join(name, code: code); code = "" }
                        .disabled(controller.exchanging || !ReaderPairingTicket.valid(code) || !names.contains(name))
                }
            } else if !controller.exchanging {
                Button("添加设备") { controller.invite() }
                if !controller.paired {
                    Button("输入配对码") { controller.discoverInvitations() }
                }
            }
            if controller.exchanging { ProgressView("正在配对…") }
            if controller.searching || controller.ticket != nil {
                Button("取消配对") { controller.cancelPairing(); selected = ""; code = "" }
            }
            if !controller.pairingStatus.isEmpty { Text(controller.pairingStatus).font(.caption) }
            if !controller.status.isEmpty { Text(controller.status).font(.caption) }
        }
        .buttonStyle(.borderless)
        .onDisappear { controller.cancelPairing(); selected = ""; code = "" }
    }
}
