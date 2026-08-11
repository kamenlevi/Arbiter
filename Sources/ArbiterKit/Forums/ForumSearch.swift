import Foundation

/// Phase-1 stub: community-answer fallback when the rulebook doesn't settle it.
///
/// Planned pipeline (next iteration):
/// 1. Search the game's BGG rules subforum (every game has one) for threads
///    matching the question.
/// 2. Fall back to Reddit r/boardgames and BoardGameArena forums.
/// 3. Return candidate answers with URL, author, and quoted passage; the Oracle
///    presents them clearly marked as community answers, never as official.
public struct ForumSearch: Sendable {
    public struct ForumAnswer: Sendable {
        public var url: String
        public var author: String?
        public var quote: String
        public var fullText: String
    }

    public init() {}

    public func search(question: String, game: Game) async throws -> [ForumAnswer] {
        // TODO: BGG forum search.
        return []
    }
}
