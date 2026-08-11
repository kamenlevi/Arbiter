import Foundation

/// One logged ask: everything needed to later turn real usage into fine-tune
/// training examples (question + retrieved context + raw model output +
/// verified ruling). Appended as JSONL to ~/.arbiter/log/asks.jsonl.
public struct AskLogRecord: Codable, Sendable {
    public struct RetrievedChunk: Codable, Sendable {
        public var page: Int
        public var text: String
    }

    public struct RulingLog: Codable, Sendable {
        public var verdict: String
        public var answer: String?
        public var sources: [RulingSource]
        public var notes: String?
        public var rawModelOutput: String?

        public init(ruling: Ruling, rawModelOutput: String?) {
            verdict = ruling.verdict.rawValue
            answer = ruling.answer
            sources = ruling.sources
            notes = ruling.notes
            self.rawModelOutput = rawModelOutput
        }
    }

    public var version: Int
    public var timestamp: Date
    public var sessionID: String
    public var gameName: String
    public var bggID: Int?
    public var question: String
    public var provider: String
    public var retrieved: [RetrievedChunk]
    public var rulebook: RulingLog?
    public var forum: RulingLog?
    public var durationSeconds: Double

    public init(sessionID: String, game: Game, question: String, provider: String,
                retrieved: [TextChunk], rulebook: RulingLog?, forum: RulingLog?,
                durationSeconds: Double) {
        self.version = 1
        self.timestamp = Date()
        self.sessionID = sessionID
        self.gameName = game.name
        self.bggID = game.bggID
        self.question = question
        self.provider = provider
        self.retrieved = retrieved.map { RetrievedChunk(page: $0.pageNumber, text: $0.text) }
        self.rulebook = rulebook
        self.forum = forum
        self.durationSeconds = durationSeconds
    }
}

public enum AskLogger {
    public static var logPath: URL {
        ArbiterConfig.dataDirectory
            .appendingPathComponent("log", isDirectory: true)
            .appendingPathComponent("asks.jsonl")
    }

    /// Appends one record. Logging must never break an ask, so failures are silent.
    public static func append(_ record: AskLogRecord) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var line = try encoder.encode(record)
            line.append(Data("\n".utf8))

            let directory = logPath.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logPath.path) {
                FileManager.default.createFile(atPath: logPath.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: logPath)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            // Never let logging failures surface to the user.
        }
    }
}
