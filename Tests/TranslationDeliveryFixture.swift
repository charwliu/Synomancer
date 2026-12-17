import Foundation

// Only linked into the isolated, signed XPC test app. Use deterministic source and model fixtures.
enum ReaderFailure: Error { case externalBookChanged, cloudAccountChanged }
actor ReaderLibrary {
    static let shared = ReaderLibrary()
    static let partition = UUID()
    static let root = FileManager.default.temporaryDirectory.appending(path: partition.uuidString)
    func researchLocation() throws -> (scope: UUID, url: URL) {
        (Self.partition, Self.root.appending(path: "delivery.sqlite"))
    }
}
enum ReaderMarkdownWorkspace {
    static func resolve(_ data: Data) throws -> URL { ReaderLibrary.root }
}
struct TranslationSource: Sendable {
    struct Document { let key = "revision" }
    let document = Document()
    static func open(_ id: String, generation: Int, scope: UUID) async throws -> Self { Self() }
    func validate() async throws {}
    func catalog() async throws -> BookTranslation.Catalog { .init(units: 1) }
    func blocks() async throws -> [BookTranslation.Block] { try BookTranslation.Block.split([["Trial 12"]]) }
    func cloudPackage(_ job: BookTranslation, blocks: [BookTranslation.Block], edition: String, digest: String) async throws -> BookPublication {
        try BookTranslationExport.prepare(job, blocks: blocks, edition: edition, digest: digest)
    }
}
enum SpeechCacheAccess { static func configuration() -> Int { 1 } }
actor LocalChatService {
    static let shared = LocalChatService()
    struct Model { let id = "test" }
    func models(cache: Int) throws -> [Model] { [Model()] }
}
enum BookTranslationModel {
    static func translateChapter(_ rows: [BookTranslation.Block], config: BookTranslation.Configuration, cache: Int,
                                 plan: BookTranslation.RevisionPlan?, progress: @Sendable (Int) -> Void) async throws -> [String] {
        ["试验 12"]
    }
}
enum ResearchWeb { static func sensitive(_ text: String) -> Bool { true } }
enum ResearchRun {
    static func digest(_ data: Data) -> String { BookTeX.digest(data) }
    static func valid(_ value: String, _ limit: Int) -> Bool { !value.isEmpty && value.utf8.count <= limit }
    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

func checkDelivery(registration: Data) async throws {
    let folder = ReaderLibrary.root
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    UserDefaults.standard.set(registration, forKey: BookTeXClient.key)
    defer { UserDefaults.standard.removeObject(forKey: BookTeXClient.key) }
    let location = try await ReaderLibrary.shared.researchLocation()
    let store = try BookTranslationStore(url: location.url)
    let config = BookTranslation.Configuration(book: "test", generation: 1, revision: "revision", model: "test", glossary: "",
        plan: .init(folder: folder.standardizedFileURL.path, pdf: true, proofService: nil, endpoint: nil, wholeBook: false))
    let job = try await store.start(config: config, title: "交付测试", blocks: TranslationSource().blocks(),
                                    action: UUID(), bookmark: Data([1]))
    let worker = BookTranslationWorker.shared
    try await worker.resume(job, scope: location.scope, store: store)
    for _ in 0..<600 {
        if let step = try await store.steps(job.id, after: 0, latest: true).first?.1 {
            if let hash = step.pdf, let path = step.path {
                let url = URL(fileURLWithPath: path)
                let original = try Data(contentsOf: url)
                let project = url.deletingLastPathComponent().deletingLastPathComponent()
                let input = try BookTeX.Input.load(project)
                let revision = try String(contentsOf: project.appending(path: "revision.txt"), encoding: .utf8)
                precondition(input.digest == step.project && BookTeX.digest(original) == hash && revision.contains(step.manuscript!))
                let delivered = try await store.history()[0]
                let packet = try await store.transfer(delivered)
                precondition(packet.deliveredPDF == hash)
                try await TranslationTransfer.checkPDF(url, digest: hash)
                do {
                    try await TranslationTransfer.checkPDF(url, digest: String(repeating: "0", count: 64))
                    fatalError("Wrong PDF matched transfer")
                } catch is TranslationFailure {}
                print("PASS transfer binds to actual PDF bytes and rejects a different digest")
                UserDefaults.standard.removeObject(forKey: BookTeXClient.key)
                let finished = try await store.history()[0]
                do {
                    try await worker.deliver(finished, scope: location.scope, store: store)
                    fatalError("Compiled without registration")
                } catch is TranslationFailure {}
                let old = try Data(contentsOf: url)
                precondition(old == original)
                try await worker.deliver(finished, scope: location.scope, store: store, texOnly: true)
                let latest = try await store.steps(job.id, after: 0, latest: true).first!.1
                precondition(latest.pdf == nil && latest.message.contains("已交付 TeX"))
                print("PASS automatic delivery, manuscript/project/PDF hashes, revoked compiler, preserved PDF and explicit TeX fallback")
                return
            }
            if !step.message.contains("待编译") { throw TranslationFailure(step.message) }
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw TranslationFailure("Automatic delivery timed out")
}
