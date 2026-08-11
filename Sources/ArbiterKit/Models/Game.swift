import Foundation

/// A board game as identified on BoardGameGeek.
public struct Game: Codable, Sendable {
    public var bggID: Int?
    public var name: String
    public var yearPublished: Int?

    public init(bggID: Int?, name: String, yearPublished: Int?) {
        self.bggID = bggID
        self.name = name
        self.yearPublished = yearPublished
    }

    public var displayName: String {
        if let year = yearPublished { return "\(name) (\(year))" }
        return name
    }
}

/// A chat/game session: one game, its cached rulebooks, and the Q&A history scope.
public struct GameSession: Codable, Sendable {
    public var id: String
    public var game: Game
    public var createdAt: Date
    /// Absolute paths of indexed rulebook PDFs attached to this session.
    public var pdfPaths: [String]

    public init(id: String, game: Game, createdAt: Date = Date(), pdfPaths: [String] = []) {
        self.id = id
        self.game = game
        self.createdAt = createdAt
        self.pdfPaths = pdfPaths
    }
}
