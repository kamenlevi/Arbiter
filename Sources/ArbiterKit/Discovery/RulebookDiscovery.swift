import Foundation

/// Phase-1 stub: finding official rulebook PDFs online.
///
/// Planned pipeline (next iteration):
/// 1. Consult the curated rulebook index (game + edition → verified URL + checksum).
/// 2. Fall back to live web search restricted to trusted sources: publisher
///    sites, the BGG files section, and known rulebook archives.
/// 3. Verify the downloaded PDF matches the game/edition before indexing it.
///
/// Until then, users attach rulebooks with `arbiter add-pdf`.
public struct RulebookDiscovery: Sendable {
    public init() {}

    public func findRulebook(for game: Game) async throws -> URL? {
        // TODO: curated index lookup + web search.
        return nil
    }
}
