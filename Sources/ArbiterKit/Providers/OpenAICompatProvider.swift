import Foundation

/// OpenAI-compatible chat completions client. Default backend is LM Studio's
/// local server; any /v1/chat/completions endpoint works.
public struct OpenAICompatProvider: LLMProvider {
    public let name = "lmstudio"
    let baseURL: URL
    let model: String

    public init(baseURL: URL, model: String) {
        self.baseURL = baseURL
        self.model = model
    }

    public func complete(system: String, messages: [ChatMessage]) async throws -> String {
        let resolvedModel = try await model.isEmpty ? firstAvailableModel() : model

        var payloadMessages: [[String: String]] = [["role": "system", "content": system]]
        payloadMessages += messages.map { ["role": $0.role, "content": $0.content] }

        let payload: [String: Any] = [
            "model": resolvedModel,
            "messages": payloadMessages,
            "stream": false,
        ]

        var request = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 600

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ArbiterError.network("Could not reach LM Studio at \(baseURL.absoluteString). Start the local server (LM Studio → Developer → Start Server), or switch providers with 'arbiter config --provider anthropic'.")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ArbiterError.network("LM Studio request failed (\(String(describing: (response as? HTTPURLResponse)?.statusCode))): \(body.prefix(500))")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ArbiterError.llmResponseUnparseable("Unexpected chat/completions response shape.")
        }
        return content
    }

    /// LM Studio serves whatever model the user has loaded; ask for it.
    func firstAvailableModel() async throws -> String {
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("models"))
        } catch {
            throw ArbiterError.network("Could not reach LM Studio at \(baseURL.absoluteString). Start the local server (LM Studio → Developer → Start Server), or switch providers with 'arbiter config --provider anthropic'.")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["data"] as? [[String: Any]],
              let id = models.first?["id"] as? String else {
            throw ArbiterError.network("Could not list models from LM Studio at \(baseURL). Is the local server running?")
        }
        return id
    }
}
