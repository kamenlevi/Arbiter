import Foundation

/// OpenAI-compatible chat completions client. Default backend is LM Studio's
/// local server; any /v1/chat/completions endpoint works.
public struct OpenAICompatProvider: LLMProvider {
    public let name = "lmstudio"
    public let supportsVision = true // resolved per call; fails with guidance if no VLM
    let baseURL: URL
    let model: String
    /// Explicit vision model; empty = auto-detect a VLM via LM Studio's API.
    let visionModel: String

    public init(baseURL: URL, model: String, visionModel: String = "") {
        self.baseURL = baseURL
        self.model = model
        self.visionModel = visionModel
    }

    public func complete(system: String, messages: [ChatMessage]) async throws -> String {
        let resolvedModel = try await model.isEmpty ? firstAvailableModel() : model

        var payloadMessages: [[String: Any]] = [["role": "system", "content": system]]
        payloadMessages += messages.map { ["role": $0.role, "content": $0.content] }
        return try await send(model: resolvedModel, payloadMessages: payloadMessages)
    }

    public func complete(system: String, messages: [ChatMessage], images: [ImageAttachment]) async throws -> String {
        guard !images.isEmpty else { return try await complete(system: system, messages: messages) }
        let resolvedModel = try await visionModel.isEmpty ? firstVisionModel() : visionModel

        var payloadMessages: [[String: Any]] = [["role": "system", "content": system]]
        for (offset, message) in messages.enumerated() {
            if offset == messages.count - 1 && message.role == "user" {
                // OpenAI vision format: multipart content on the last user turn.
                var parts: [[String: Any]] = [["type": "text", "text": message.content]]
                for image in images {
                    let dataURL = "data:\(image.mimeType);base64,\(image.data.base64EncodedString())"
                    parts.append(["type": "image_url", "image_url": ["url": dataURL]])
                }
                payloadMessages.append(["role": message.role, "content": parts])
            } else {
                payloadMessages.append(["role": message.role, "content": message.content])
            }
        }
        return try await send(model: resolvedModel, payloadMessages: payloadMessages)
    }

    func send(model resolvedModel: String, payloadMessages: [[String: Any]]) async throws -> String {
        // Temperature 0: a rules judge asked the same question twice should not
        // answer differently. Sampling is where "inconsistent" comes from.
        let payload: [String: Any] = [
            "model": resolvedModel,
            "messages": payloadMessages,
            "stream": false,
            "temperature": 0,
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

    /// Finds a vision-capable model via LM Studio's /api/v0/models (which
    /// reports each model's type: llm | vlm | embeddings). Prefers loaded VLMs.
    func firstVisionModel() async throws -> String {
        // /api/v0 lives at the server root, not under /v1.
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/api/v0/models"
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(from: components.url!)
        } catch {
            throw ArbiterError.network("Could not reach LM Studio at \(baseURL.absoluteString). Start the local server first.")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["data"] as? [[String: Any]] else {
            throw ArbiterError.network("Unexpected /api/v0/models response from LM Studio.")
        }
        let vlms = models.filter { ($0["type"] as? String) == "vlm" }
        guard !vlms.isEmpty else {
            throw ArbiterError.invalidConfiguration("No vision model installed in LM Studio. Download one (e.g. 'lms get qwen3-vl-8b') or set lmstudio.visionModel in ~/.arbiter/config.json.")
        }
        let loaded = vlms.first { ($0["state"] as? String) == "loaded" }
        guard let id = (loaded ?? vlms.first)?["id"] as? String else {
            throw ArbiterError.network("Could not read vision model id from LM Studio.")
        }
        return id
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
