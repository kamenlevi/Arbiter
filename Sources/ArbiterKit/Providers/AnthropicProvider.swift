import Foundation

/// Minimal Anthropic Messages API client (non-streaming). Used as the optional
/// high-quality brain during Phase 1; requires ANTHROPIC_API_KEY.
public struct AnthropicProvider: LLMProvider {
    public let name = "anthropic"
    let apiKey: String
    let model: String

    public init(apiKey: String, model: String) {
        self.apiKey = apiKey
        self.model = model
    }

    public func complete(system: String, messages: [ChatMessage]) async throws -> String {
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 8192,
            "system": system,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
        ]

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 600

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ArbiterError.network("Anthropic request failed: \(body.prefix(500))")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw ArbiterError.llmResponseUnparseable("Unexpected Messages API response shape.")
        }
        if let stopReason = json["stop_reason"] as? String, stopReason == "refusal" {
            throw ArbiterError.network("Anthropic declined the request (stop_reason: refusal).")
        }
        let text = content.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }.joined()
        guard !text.isEmpty else {
            throw ArbiterError.llmResponseUnparseable("Messages API response contained no text blocks.")
        }
        return text
    }
}
