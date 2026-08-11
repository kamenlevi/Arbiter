import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Client for the BoardGameGeek XML API 2 (game identification).
public struct BGGClient: Sendable {
    /// BGG requires a registered bearer token since 2026.
    let token: String?

    public init(token: String? = nil) {
        self.token = token
    }

    /// Search BGG for board games matching a name. Returns matches sorted so
    /// exact (case-insensitive) name matches come first, then by year descending.
    public func search(name: String) async throws -> [Game] {
        var components = URLComponents(string: "https://boardgamegeek.com/xmlapi2/search")!
        components.queryItems = [
            URLQueryItem(name: "query", value: name),
            URLQueryItem(name: "type", value: "boardgame"),
        ]
        var request = URLRequest(url: components.url!)
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw ArbiterError.network("BGG rejected the request (HTTP \(status)). BGG now requires a registered API token: get one at https://boardgamegeek.com/using_the_xml_api, then set BGG_API_TOKEN or add \"bggToken\" to ~/.arbiter/config.json.")
        }
        guard status == 200 else {
            throw ArbiterError.network("BGG search failed (HTTP \(status)).")
        }

        let parser = BGGSearchParser()
        let games = parser.parse(data: data)

        let query = name.lowercased()
        return games.sorted { a, b in
            let aExact = a.name.lowercased() == query
            let bExact = b.name.lowercased() == query
            if aExact != bExact { return aExact }
            return (a.yearPublished ?? 0) > (b.yearPublished ?? 0)
        }
    }
}

/// Parses <items><item id=".."><name value=".."/><yearpublished value=".."/></item></items>
final class BGGSearchParser: NSObject, XMLParserDelegate {
    private var games: [Game] = []
    private var currentID: Int?
    private var currentName: String?
    private var currentYear: Int?

    func parse(data: Data) -> [Game] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return games
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        switch elementName {
        case "item":
            currentID = attributes["id"].flatMap(Int.init)
            currentName = nil
            currentYear = nil
        case "name":
            // Prefer the primary name; fall back to the first alternate seen.
            if attributes["type"] == "primary" || currentName == nil {
                currentName = attributes["value"]
            }
        case "yearpublished":
            currentYear = attributes["value"].flatMap(Int.init)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName: String?) {
        guard elementName == "item", let name = currentName else { return }
        games.append(Game(bggID: currentID, name: name, yearPublished: currentYear))
    }
}
