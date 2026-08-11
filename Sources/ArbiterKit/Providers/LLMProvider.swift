import Foundation

public struct ChatMessage: Sendable {
    public var role: String // "user" | "assistant"
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// An image sent alongside a message (rendered rulebook page, photo).
public struct ImageAttachment: Sendable {
    public var data: Data
    public var mimeType: String // "image/jpeg" | "image/png"

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// Abstraction over the model backend. Phase 1 ships LM Studio (default) and
/// Anthropic; the fine-tuned local model later swaps in behind this same protocol.
public protocol LLMProvider: Sendable {
    var name: String { get }
    /// Whether a vision pass is worth attempting (a capable model may still
    /// need to be resolved at call time).
    var supportsVision: Bool { get }
    func complete(system: String, messages: [ChatMessage]) async throws -> String
    /// Text + images. Images are attached to the final user message.
    func complete(system: String, messages: [ChatMessage], images: [ImageAttachment]) async throws -> String
}
