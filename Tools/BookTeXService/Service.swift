import Foundation

private final class Service: NSObject, BookTeXProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var active: (String, TeXRunner)?

    private func respond(_ reply: @Sendable (Data) -> Void, body: () throws -> BookTeX.Response) {
        let response: BookTeX.Response
        do { response = try body() }
        catch { response = .init(error: error.localizedDescription) }
        reply((try? PropertyListEncoder().encode(response)) ?? Data())
    }

    func register(_ executable: String, reply: @escaping @Sendable (Data) -> Void) {
        respond(reply) { try .init(compiler: TeXRunner.register(executable)) }
    }

    func compile(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let runner = TeXRunner()
        do {
            let job = try PropertyListDecoder().decode(BookTeX.Request.self, from: request)
            try lock.withLock {
                guard active == nil else { throw TeXFailure("正在编译。") }
                active = (job.id.uuidString, runner)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                self.respond(reply) {
                    defer { self.lock.withLock { self.active = nil } }
                    return try runner.compile(job)
                }
            }
        } catch { respond(reply) { throw error } }
    }

    func progress(_ id: String, reply: @escaping (Int) -> Void) {
        reply(lock.withLock { active?.0 == id ? active?.1.progress ?? 0 : 0 })
    }

    func cancel(_ id: String) {
        lock.withLock { if active?.0 == id { active?.1.cancel() } }
    }

    func invalidate() { lock.withLock { active?.1.cancel() } }
}

@main
final class Listener: NSObject, NSXPCListenerDelegate {
    static func main() {
        let listener = NSXPCListener.service()
        let delegate = Listener()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        do { try BookTeX.requirePeer(connection, identifier: BookTeX.appID) }
        catch { return false }
        let service = Service()
        connection.exportedInterface = NSXPCInterface(with: BookTeXProtocol.self)
        connection.exportedObject = service
        connection.invalidationHandler = { service.invalidate() }
        connection.resume()
        return true
    }
}
