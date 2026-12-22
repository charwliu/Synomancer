import SwiftUI
import Network
import CryptoKit
import Security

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

    func pair(_ code: String?) -> String? {
        let data: Data
        if let code {
            guard let bytes = Data(base64Encoded: code.trimmingCharacters(in: .whitespacesAndNewlines)),
                  bytes.count == 32 else { status = "配对码无效"; return nil }
            data = bytes
        } else {
            data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        }
        guard ReaderPairing.save(data) else { status = "无法保存配对码"; return nil }
        paired = true
        setEnabled(true)
        return code == nil ? data.base64EncodedString() : nil
    }

    func pairingCode() -> String? {
        ReaderPairing.load()?.base64EncodedString()
    }

    func forget() {
        setEnabled(false)
        let result = SecItemDelete(ReaderPairing.query as CFDictionary)
        if result == errSecSuccess || result == errSecItemNotFound { paired = false }
        else { status = "无法删除配对码" }
    }

    func setEnabled(_ value: Bool) {
        key = value ? ReaderPairing.load() : nil
        enabled = key != nil
        UserDefaults.standard.set(enabled, forKey: Self.preference)
        restart()
        if value && !enabled { status = "无法读取配对码" }
    }

    private func restart() {
        epoch = UUID()
        let token = epoch
        browser?.cancel()
        listener?.cancel()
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
                if case .failed(let failure) = state {
                    Task { @MainActor in if self.epoch == token { self.status = failure.localizedDescription } }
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
                    guard self.epoch == token else { return }
                    self.peers = Set(endpoints)
                    self.sync()
                }
            }
            discovery.stateUpdateHandler = { state in
                switch state {
                case .waiting(let error), .failed(let error):
                    Task { @MainActor in if self.epoch == token { self.status = error.localizedDescription } }
                default: break
                }
            }
            browser = discovery
            discovery.start(queue: .main)
            status = "正在查找附近设备"
        } catch { status = error.localizedDescription }
    }

    func sync(target: String? = nil) {
        guard let key else { return }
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
                try await withTaskCancellationHandler {
                    let wire = ReaderLANWire(connection: connection)
                    try await wire.start()
                    guard let access = try await ReaderLibrary.shared.localBookWorkspace() else {
                        throw ReaderBookFolder.Failure.unavailable
                    }
                    defer { withExtendedLifetime(access) {} }
                    try Task.checkCancellation()
                    if peer == nil {
                        try await ReaderHomeIndex.shared.serve(wire, root: access.url)
                    } else {
                        try await ReaderHomeIndex.shared.pull(wire, root: access.url, target: target)
                    }
                } onCancel: { connection.cancel() }
                guard token == epoch else { return }
                if peer != nil { status = "已完成接收检查"; scheduleScan() }
            } catch {
                if token == epoch && peer != nil { status = "连接或同步失败，请检查配对码、网络和主目录" }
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
                return book
            }
            guard enabled, token == epoch, payload.revision == nil else { return nil }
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
    @State private var generated: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网直连").font(.headline)
            Text("配对设备可读取主目录及子目录中的所有 PDF、EPUB 及其阅读记录。请只与自己的设备共享配对码。")
                .font(.caption).foregroundStyle(.secondary)
            if controller.paired {
                Toggle("双向同步主目录书籍", isOn: Binding(get: { controller.enabled }, set: controller.setEnabled))
                if let generated {
                    Text(generated).textSelection(.enabled).font(.body.monospaced())
                    Button("隐藏配对码") { self.generated = nil }
                } else {
                    Button("显示配对码") { generated = controller.pairingCode() }
                }
                HStack {
                    Button("立即同步") { controller.sync() }.disabled(!controller.enabled)
                    Button("解除配对", role: .destructive) { controller.forget(); generated = nil }
                }
            } else {
                Button("生成配对码并启用直连") { generated = controller.pair(nil) }
                SecureField("输入另一台设备的配对码", text: $code)
                Button("配对并启用直连") { _ = controller.pair(code); code = "" }.disabled(code.isEmpty)
            }
            if !controller.status.isEmpty { Text(controller.status).font(.caption) }
        }
        .buttonStyle(.borderless)
        .onDisappear { generated = nil; code = "" }
    }
}
