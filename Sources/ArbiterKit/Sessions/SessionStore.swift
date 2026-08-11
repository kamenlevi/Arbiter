import Foundation

/// Persists game sessions and the current-session pointer in ~/.arbiter/sessions.json.
public struct SessionStore: Sendable {
    struct State: Codable {
        var sessions: [GameSession] = []
        var currentSessionID: String?
    }

    static var statePath: URL {
        ArbiterConfig.dataDirectory.appendingPathComponent("sessions.json")
    }

    public init() {}

    func loadState() -> State {
        guard let data = try? Data(contentsOf: Self.statePath),
              let state = try? JSONDecoder().decode(State.self, from: data) else {
            return State()
        }
        return state
    }

    func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: ArbiterConfig.dataDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: Self.statePath)
    }

    public func allSessions() -> [GameSession] {
        loadState().sessions
    }

    public func currentSession() -> GameSession? {
        let state = loadState()
        guard let id = state.currentSessionID else { return nil }
        return state.sessions.first { $0.id == id }
    }

    @discardableResult
    public func createSession(game: Game) throws -> GameSession {
        var state = loadState()
        let id = Self.makeID(from: game.name, existing: Set(state.sessions.map(\.id)))
        let session = GameSession(id: id, game: game)
        state.sessions.append(session)
        state.currentSessionID = id
        try save(state)
        return session
    }

    /// Finds a session by exact id, or by case-insensitive game-name prefix.
    public func findSession(_ query: String) -> GameSession? {
        let sessions = loadState().sessions
        if let exact = sessions.first(where: { $0.id == query }) { return exact }
        let lowered = query.lowercased()
        return sessions.first { $0.game.name.lowercased().hasPrefix(lowered) }
    }

    public func setCurrent(_ sessionID: String) throws {
        var state = loadState()
        guard state.sessions.contains(where: { $0.id == sessionID }) else {
            throw ArbiterError.noSession("No session with id '\(sessionID)'.")
        }
        state.currentSessionID = sessionID
        try save(state)
    }

    public func update(_ session: GameSession) throws {
        var state = loadState()
        guard let index = state.sessions.firstIndex(where: { $0.id == session.id }) else {
            throw ArbiterError.noSession("Session '\(session.id)' no longer exists.")
        }
        state.sessions[index] = session
        try save(state)
    }

    /// Short, human-friendly session ids like "wingspan" / "wingspan-2".
    static func makeID(from name: String, existing: Set<String>) -> String {
        let base = name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(3)
            .joined(separator: "-")
        let slug = base.isEmpty ? "game" : base
        if !existing.contains(slug) { return slug }
        var counter = 2
        while existing.contains("\(slug)-\(counter)") { counter += 1 }
        return "\(slug)-\(counter)"
    }
}
