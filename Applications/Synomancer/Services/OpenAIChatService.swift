import Foundation

// Both OpenAI Responses and Chat Completions use SSE; a line is not an event.
struct ChatSSEParser {
    private var lines: [String] = []
    mutating func consume(_ line: String) -> String? {
        if line.isEmpty {
            defer { lines.removeAll(keepingCapacity: true) }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.first == " " { value.removeFirst() }
            lines.append(value)
        }
        return nil
    }
}

// AsyncBytes.lines skips blank lines on some Foundation versions. SSE requires them.
struct ChatSSEDecoder {
    private var line = Data()
    private var parser = ChatSSEParser()
    private var eventBytes = 0
    private var firstLine = true
    mutating func consume(_ byte: UInt8) throws -> String? {
        if byte != 10 {
            line.append(byte)
            guard line.count + eventBytes <= 1048576 else { throw OpenAIError.message("API stream event exceeds 1 MiB.") }
            return nil
        }
        if line.last == 13 { line.removeLast() }
        guard var value = String(data: line, encoding: .utf8) else { throw OpenAIError.message("Invalid UTF-8 in API stream.") }
        if firstLine { firstLine = false; if value.first == "\u{FEFF}" { value.removeFirst() } }
        eventBytes += line.count
        line.removeAll(keepingCapacity: true)
        if value.isEmpty { eventBytes = 0 }
        return parser.consume(value)
    }
}

// A redirect must never forward a provider key or conversation to a different destination.
private final class OpenAINoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor OpenAIChatService {
    static let shared = OpenAIChatService()
    private let redirectDelegate = OpenAINoRedirectDelegate()
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    struct Usage: Decodable { let input_tokens, output_tokens, total_tokens: Int }

    struct StoredResponse: Decodable {
        struct Output: Decodable {
            struct Part: Decodable { let type: String; let text: String? }
            let type: String
            let role, status, name, arguments: String?
            let content: [Part]?
        }
        let id, object, model, status: String
        let metadata: [String: String]
        let usage: OpenAIChatService.Usage
        let output: [Output]

        var action: String? {
            let items = output.filter { $0.type != "reasoning" }
            guard status == "completed", items.count == 1, let item = items.first,
                  item.type == "function_call", item.name == "submit_action", item.status == "completed"
            else { return nil }
            return item.arguments
        }

        var suggestion: String? {
            let messages = output.filter { $0.type != "reasoning" }
            guard status == "completed", messages.count == 1, let message = messages.first,
                  message.type == "message", message.role == "assistant", message.status == "completed",
                  let parts = message.content, parts.count == 1, parts.first?.type == "output_text"
            else { return nil }
            return parts.first?.text
        }
    }

    struct Storage: Sendable {
        let attempt: UUID
        let created: @Sendable (String, String) async throws -> Void
    }

    func generate(modelID: String, messages: [LocalChatMessage], configuration: OpenAIConfiguration,
                  temperature: Float = 0.6, outputLimit: Int? = nil, storage: Storage? = nil, nativeAction: Bool = false,
                  onUpdate: @escaping @Sendable (String, Int) -> Void) async throws -> LocalChatResult {
        guard !messages.contains(where: { $0.image != nil }) else {
            throw OpenAIError.message("Remote image input is not enabled in this version.")
        }
        let history = messages.map { ["role": $0.role, "content": $0.content] }
        var body: [String: Any] = ["model": modelID, "stream": true]
        if let outputLimit {
            body[configuration.useResponses ? "max_output_tokens" : "max_completion_tokens"] = outputLimit
        }
        if nativeAction {
            guard configuration.useResponses else { throw OpenAIError.message("当前端点不支持单动作工具。") }
            let schema: [String: Any] = ["type": "object", "properties": ["action": ["type": "string"]],
                                         "required": ["action"], "additionalProperties": true]
            let tool: [String: Any] = ["type": "function", "name": "submit_action", "strict": false,
                                       "parameters": schema, "description": "Submit the single JSON action requested by the prompt, including its arguments."]
            body["tools"] = [tool]
            body["tool_choice"] = ["type": "function", "name": "submit_action"]
            body["parallel_tool_calls"] = false
        }
        if configuration.useResponses {
            body["input"] = history
            body["store"] = storage != nil
            if let storage {
                body["metadata"] = ["attempt": storage.attempt.uuidString]
            }
        } else {
            body["messages"] = history
            body["stream_options"] = ["include_usage": true]
        }
        // Reasoning models can reject temperature. Only send it when enabled explicitly.
        if configuration.sendTemperature { body["temperature"] = temperature }
        var request = try request(configuration: configuration, path: configuration.generationPath)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectDelegate)
        guard let http = response as? HTTPURLResponse else { throw OpenAIError.message("Invalid API response.") }
        guard (200..<300).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count >= 65536 { break }
            }
            throw RemoteAPIHTTPError.make(response: http, data: data, configuration: configuration)
        }
        guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
            throw OpenAIError.message("The API did not return an SSE stream.")
        }
        var parser = ChatSSEDecoder()
        var text = "", updates = 0, promptTokens = 0, completionTokens = 0, finishReason = "stop"
        var providerID = http.value(forHTTPHeaderField: "x-request-id")
        var storedID: String?
        var storedModel: String?
        var completed = false
        let started = Date()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard let event = try parser.consume(byte) else { continue }
            if event == "[DONE]" {
                guard !nativeAction && storage == nil else { throw OpenAIError.message("Missing final response.") }
                completed = true
                break
            }
            guard let data = event.data(using: .utf8),
                  let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw OpenAIError.message("Malformed API stream event.")
            }
            if let error = value["error"] as? [String: Any] {
                throw OpenAIError.message(redacted(error["message"] as? String ?? "API stream failed.", configuration: configuration))
            }
            if providerID == nil {
                let nested = value["response"] as? [String: Any]
                providerID = (configuration.useResponses ? nested : value)?["id"] as? String
            }
            if configuration.useResponses {
                let type = value["type"] as? String ?? ""
                if let storage, ["response.created", "response.completed", "response.incomplete"].contains(type) {
                    guard let item = value["response"] as? [String: Any],
                          let id = item["id"] as? String, let model = item["model"] as? String,
                          (item["metadata"] as? [String: String])?["attempt"] == storage.attempt.uuidString,
                          storedID == nil || (storedID == id && storedModel == model) else { throw OpenAIError.message("Invalid response identity.") }
                    if storedID == nil {
                        try await storage.created(id, model)
                        storedID = id
                        storedModel = model
                        providerID = id
                    }
                    if type != "response.created" {
                        struct Item: Decodable { let usage: Usage }
                        struct Event: Decodable { let response: Item }
                        let usage = try JSONDecoder().decode(Event.self, from: data).response.usage
                        guard usage.input_tokens > 0, usage.output_tokens >= 0,
                              usage.total_tokens >= usage.input_tokens,
                              usage.total_tokens - usage.input_tokens == usage.output_tokens else {
                            throw OpenAIError.message("Invalid response usage.")
                        }
                    }
                }
                switch type {
                case "response.output_text.delta", "response.refusal.delta": text += value["delta"] as? String ?? ""
                case "response.completed":
                    completed = true
                    let response = value["response"] as? [String: Any]
                    if nativeAction {
                        let items = (response?["output"] as? [[String: Any]])?.filter { $0["type"] as? String != "reasoning" } ?? []
                        if items.count == 1, let item = items.first, item["type"] as? String == "function_call",
                           item["name"] as? String == "submit_action", item["status"] as? String == "completed",
                           let arguments = item["arguments"] as? String {
                            text = arguments
                        } else {
                            text = ""
                        }
                    }
                    let usage = response?["usage"] as? [String: Any]
                    promptTokens = usage?["input_tokens"] as? Int ?? 0
                    completionTokens = usage?["output_tokens"] as? Int ?? 0
                case "response.failed", "error":
                    let response = value["response"] as? [String: Any]
                    let error = response?["error"] as? [String: Any]
                    throw OpenAIError.message(redacted(error?["message"] as? String ?? value["message"] as? String ?? "API response failed.", configuration: configuration))
                case "response.incomplete":
                    let response = value["response"] as? [String: Any]
                    let details = response?["incomplete_details"] as? [String: Any]
                    if details?["reason"] as? String == "max_output_tokens" {
                        completed = true
                        finishReason = "length"
                        let usage = response?["usage"] as? [String: Any]
                        promptTokens = usage?["input_tokens"] as? Int ?? 0
                        completionTokens = usage?["output_tokens"] as? Int ?? 0
                    }
                    else { throw OpenAIError.message("The API response was incomplete.") }
                default: break
                }
            } else {
                if let usage = value["usage"] as? [String: Any] {
                    promptTokens = usage["prompt_tokens"] as? Int ?? 0
                    completionTokens = usage["completion_tokens"] as? Int ?? 0
                }
                if let choice = (value["choices"] as? [[String: Any]])?.first {
                    let delta = choice["delta"] as? [String: Any]
                    text += delta?["content"] as? String ?? delta?["refusal"] as? String ?? ""
                    if let reason = choice["finish_reason"] as? String { finishReason = reason }
                }
            }
            updates += 1
            onUpdate(text, updates)
            if completed { break }
        }
        try Task.checkCancellation()
        guard completed else { throw OpenAIError.message("The API stream ended before completion. Please retry.") }
        return LocalChatResult(text: text, tokensPerSecond: Double(completionTokens) / max(Date().timeIntervalSince(started), 0.001),
            promptTokens: promptTokens, completionTokens: completionTokens, finishReason: finishReason, providerRequestID: providerID)
    }

    func retrieve(_ id: String, configuration: OpenAIConfiguration) async throws -> Data {
        guard configuration.useResponses, id.utf8.count <= 200,
              id.wholeMatch(of: /resp_[A-Za-z0-9_-]+/) != nil else { throw URLError(.badURL) }
        var request = try request(configuration: configuration, path: "responses/" + id)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectDelegate)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == "application/json" else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1048576 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    func models(configuration: OpenAIConfiguration) async throws -> [String] {
        var request = try request(configuration: configuration, path: "models")
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request, delegate: redirectDelegate)
        guard let http = response as? HTTPURLResponse else { throw OpenAIError.message("Invalid API response.") }
        guard (200..<300).contains(http.statusCode) else {
            let error = RemoteAPIHTTPError.make(response: http, data: data, configuration: configuration)
            throw OpenAIError.message("Could not list API models. " + error.localizedDescription)
        }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((object?["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }.sorted()
    }

    private func request(configuration: OpenAIConfiguration, path: String) throws -> URLRequest {
        let base = try OpenAIConfiguration.normalizedBaseURL(configuration.baseURL.absoluteString)
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpShouldHandleCookies = false
        if !configuration.apiKey.isEmpty {
            request.setValue("Bearer " + configuration.apiKey, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func redacted(_ message: String, configuration: OpenAIConfiguration) -> String {
        guard !configuration.apiKey.isEmpty else { return message }
        return message.replacingOccurrences(of: configuration.apiKey, with: "[redacted]")
    }

}
