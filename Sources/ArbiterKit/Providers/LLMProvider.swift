import Foundation

public struct ChatMessage: Sendable {
    public var role: String // "user" | "assistant"
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Abstraction over the model backend. Phase 1 ships LM Studio (default) and
/// Anthropic; Phase 3 swaps in the fine-tuned local model behind this same protocol.
public protocol LLMProvider: Sendable {
    var name: String { get }
    func complete(system: String, messages: [ChatMessage]) async throws -> String
}
