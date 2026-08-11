import Foundation

/// Configuration loaded from ~/.arbiter/config.json. Missing file → defaults.
public struct ArbiterConfig: Codable, Sendable {
    public enum ProviderChoice: String, Codable, Sendable {
        case lmstudio
        case anthropic
    }

    public struct LMStudioConfig: Codable, Sendable {
        public var baseURL: String
        /// Empty string means "ask the server for its first loaded model".
        public var model: String
        /// Vision model for image questions. Empty = auto-detect an installed VLM.
        public var visionModel: String

        public init(baseURL: String = "http://127.0.0.1:1234/v1", model: String = "", visionModel: String = "") {
            self.baseURL = baseURL
            self.model = model
            self.visionModel = visionModel
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? "http://127.0.0.1:1234/v1"
            model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
            visionModel = try container.decodeIfPresent(String.self, forKey: .visionModel) ?? ""
        }
    }

    public struct AnthropicConfig: Codable, Sendable {
        public var model: String

        public init(model: String = "claude-opus-5") {
            self.model = model
        }
    }

    public var provider: ProviderChoice
    public var lmstudio: LMStudioConfig
    public var anthropic: AnthropicConfig
    /// BGG XML API bearer token (required by BGG since 2026; register at
    /// https://boardgamegeek.com/using_the_xml_api). Env var BGG_API_TOKEN wins.
    public var bggToken: String?

    public init(provider: ProviderChoice = .lmstudio,
                lmstudio: LMStudioConfig = LMStudioConfig(),
                anthropic: AnthropicConfig = AnthropicConfig(),
                bggToken: String? = nil) {
        self.provider = provider
        self.lmstudio = lmstudio
        self.anthropic = anthropic
        self.bggToken = bggToken
    }

    /// Decodes with defaults for any missing keys, so old config files keep working.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(ProviderChoice.self, forKey: .provider) ?? .lmstudio
        lmstudio = try container.decodeIfPresent(LMStudioConfig.self, forKey: .lmstudio) ?? LMStudioConfig()
        anthropic = try container.decodeIfPresent(AnthropicConfig.self, forKey: .anthropic) ?? AnthropicConfig()
        bggToken = try container.decodeIfPresent(String.self, forKey: .bggToken)
    }

    public var resolvedBGGToken: String? {
        if let env = ProcessInfo.processInfo.environment["BGG_API_TOKEN"], !env.isEmpty { return env }
        if let token = bggToken, !token.isEmpty { return token }
        return nil
    }

    public static var dataDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".arbiter", isDirectory: true)
    }

    public static var configPath: URL {
        dataDirectory.appendingPathComponent("config.json")
    }

    public static func load() -> ArbiterConfig {
        guard let data = try? Data(contentsOf: configPath),
              let config = try? JSONDecoder().decode(ArbiterConfig.self, from: data) else {
            return ArbiterConfig()
        }
        return config
    }

    public func save() throws {
        try FileManager.default.createDirectory(at: Self.dataDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.configPath)
    }

    /// Builds the configured LLM provider.
    public func makeProvider() throws -> LLMProvider {
        switch provider {
        case .lmstudio:
            guard let url = URL(string: lmstudio.baseURL) else {
                throw ArbiterError.invalidConfiguration("Invalid LM Studio base URL: \(lmstudio.baseURL)")
            }
            return OpenAICompatProvider(baseURL: url, model: lmstudio.model, visionModel: lmstudio.visionModel)
        case .anthropic:
            guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
                throw ArbiterError.invalidConfiguration("Provider is 'anthropic' but ANTHROPIC_API_KEY is not set.")
            }
            return AnthropicProvider(apiKey: key, model: anthropic.model)
        }
    }
}

public enum ArbiterError: Error, LocalizedError {
    case invalidConfiguration(String)
    case network(String)
    case pdfUnreadable(String)
    case noSession(String)
    case llmResponseUnparseable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): return message
        case .network(let message): return message
        case .pdfUnreadable(let message): return message
        case .noSession(let message): return message
        case .llmResponseUnparseable(let message): return message
        }
    }
}
