import Darwin
import Foundation

private enum Scenario: String {
    case done, storedResult, savedReference, concurrentFill, concurrentSettlement
}

private struct AcceptanceFailure: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw AcceptanceFailure(description: message) }
}

/// A provider fixture that survives the app process and counts execution before any deduplication.
private struct Provider: Sendable {
    static let result = Data("finishing evidence".utf8)
    static let usage: Int64 = 17
    static let reference = "provider-original-request"
    let directory: URL
    let id: AgentAttemptID

    var originalReceipt: AgentExecutionReceipt {
        AgentExecutionReceipt(id: id, result: Self.result, finalUsage: Self.usage, resultReference: Self.reference)
    }

    func execute() throws -> AgentExecutionReceipt {
        try recordCall("execute")
        try Self.result.write(to: directory.appending(path: "provider-result"), options: .atomic)
        return originalReceipt
    }

    func query(_ id: AgentAttemptID, reference: String) throws -> AgentExecutionReceipt {
        try require(id == self.id && reference == Self.reference, "Query was not linked to the original request")
        try recordCall("query")
        let result = try Data(contentsOf: directory.appending(path: "provider-result"))
        return AgentExecutionReceipt(id: id, result: result, finalUsage: Self.usage, resultReference: reference)
    }

    func acknowledge() throws { try recordCall("acknowledge") }

    func count(_ kind: String) throws -> Int {
        try String(contentsOf: directory.appending(path: "calls"), encoding: .utf8)
            .split(separator: "\n").filter { $0 == kind }.count
    }

    private func recordCall(_ kind: String) throws {
        let file = directory.appending(path: "calls")
        if !FileManager.default.fileExists(atPath: file.path) {
            try Data().write(to: file)
        }
        let log = try FileHandle(forWritingTo: file)
        defer { try? log.close() }
        try log.seekToEnd()
        try log.write(contentsOf: Data("\(kind)\n".utf8))
        try log.synchronize()
    }
}

private actor Gate {
    private var first: CheckedContinuation<Void, Never>?

    func arrive() async {
        if let first {
            self.first = nil
            first.resume()
        } else {
            await withCheckedContinuation { first = $0 }
        }
    }
}

@main
struct AgentReceiptRecoveryTests {
    private static let id = AgentAttemptID(
        account: "test-account",
        run: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        action: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
        attempt: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!)
    private static let reservation: Int64 = 50
    private static let manifest = "accepted-manifest"

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let scenario = Scenario(rawValue: args[2]) else {
            throw AcceptanceFailure(description: "Expected prepare|recover SCENARIO DIRECTORY")
        }
        let directory = URL(filePath: args[3], directoryHint: .isDirectory)
        let location = directory.appending(path: "agent.sqlite")
        let store = try AgentRunStore(url: location)
        let provider = Provider(directory: directory, id: id)
        switch args[1] {
        case "prepare":
            try await prepare(scenario, store: store, provider: provider)
            // Skip destructors and normal app shutdown at the durable checkpoint.
            Darwin._exit(91)
        case "recover":
            try await recover(scenario, location: location, store: store, provider: provider)
        default:
            throw AcceptanceFailure(description: "Unknown test command")
        }
    }

    private static func prepare(_ scenario: Scenario, store: AgentRunStore, provider: Provider) async throws {
        try await store.createRun(account: id.account, run: id.run, budget: 100)
        try await store.register(id, reservation: reservation, delivery: scenario == .done ? manifest : nil)
        let receipt = try provider.execute()
        switch scenario {
        case .done:
            try await store.record(receipt)
            try await store.fillResult(id)
            let state = try await store.snapshot(id)
            try require(state.phase == "DONE" && state.deliveryManifest == manifest, "Crash must be after delivery")
            try require(state.result == Provider.result && state.events == ["result", "done"], "Missing committed result")
            try require(state.outstandingReservation == reservation && state.settledUsage == nil, "Crash must be before settlement")
        case .storedResult, .savedReference, .concurrentFill:
            // Allow the billing side to commit before either recovery source is saved.
            try await store.record(AgentExecutionReceipt(id: id, finalUsage: receipt.finalUsage))
            try await store.settle(id)
            let recovery = AgentReceiptRecovery(store: store)
            let before = try await recovery.acknowledgeIfRecoverable(id) { try provider.acknowledge() }
            try require(!before && (try provider.count("acknowledge")) == 0,
                        "A receipt was acknowledged before its result was recoverable")
            if scenario == .storedResult {
                try await store.record(AgentExecutionReceipt(id: id, result: receipt.result))
            } else {
                try await store.record(AgentExecutionReceipt(id: id, resultReference: receipt.resultReference))
            }
            let after = try await recovery.acknowledgeIfRecoverable(id) { try provider.acknowledge() }
            try require(after, "A recoverable result should permit acknowledgement")
            let state = try await store.snapshot(id)
            try require(state.events == ["settled"] && state.result == nil && state.settledUsage == Provider.usage,
                        "Crash must be after settlement and acknowledgement, before result fill")
        case .concurrentSettlement:
            try await store.record(AgentExecutionReceipt(id: id, result: receipt.result, resultReference: receipt.resultReference))
            try await store.fillResult(id)
            let state = try await store.snapshot(id)
            try require(state.events == ["result"] && state.settledUsage == nil, "Crash must be before settlement")
        }
    }

    private static func recover(_ scenario: Scenario, location: URL, store: AgentRunStore, provider: Provider) async throws {
        let recovery = AgentReceiptRecovery(store: store)
        if scenario == .concurrentFill || scenario == .concurrentSettlement {
            // Separate connections exercise the database writer gate, not just actor serialization.
            let duplicate = AgentReceiptRecovery(store: try AgentRunStore(url: location))
            let gate = Gate()
            async let query: Void = recovery.restore(account: id.account) { identity, reference in
                let receipt = try provider.query(identity, reference: reference)
                await gate.arrive()
                return receipt
            }
            async let repeated: Void = deliverDuplicate(duplicate, provider: provider, gate: gate)
            _ = try await (query, repeated)
        } else {
            // There is no redelivery before these assertions, including after acknowledgement.
            try await recovery.restore(account: id.account) { try provider.query($0, reference: $1) }
        }

        let expected: [String]
        switch scenario {
        case .done: expected = ["result", "done", "settled"]
        case .concurrentSettlement: expected = ["result", "settled"]
        default: expected = ["settled", "result"]
        }
        let first = try await store.snapshot(id)
        try require(first.events == expected, "Unexpected committed events: \(first.events)")
        try require(first.result == Provider.result && first.settledUsage == Provider.usage,
                    "Result or settlement was lost across restart")
        try require(first.outstandingReservation == 0, "Reservation was not cleared")
        if scenario == .done {
            try require(first.phase == "DONE" && first.deliveryManifest == manifest, "Settlement changed delivery")
        }
        let expectedQueries = (scenario == .done || scenario == .storedResult) ? 0 : 1
        try require(try provider.count("query") == expectedQueries, "Unexpected status-query count")
        let acknowledged = scenario == .storedResult || scenario == .savedReference || scenario == .concurrentFill
        try require(try provider.count("acknowledge") == (acknowledged ? 1 : 0), "Unexpected acknowledgement count")

        for _ in 0..<2 { try await recovery.receive(provider.originalReceipt) }
        let reopened = try AgentRunStore(url: location)
        try require(try await reopened.snapshot(id) == first, "Receipt replay changed a committed result or settlement")
        try require(try provider.count("execute") == 1, "Original action was resent")
        print("PASS: \(scenario.rawValue), one result, one settlement, one execution request")
    }

    private static func deliverDuplicate(_ recovery: AgentReceiptRecovery, provider: Provider, gate: Gate) async throws {
        await gate.arrive()
        try await recovery.receive(provider.originalReceipt)
    }
}
