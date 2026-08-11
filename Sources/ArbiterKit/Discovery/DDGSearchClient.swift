import Foundation

public struct SearchResult: Sendable {
    public var title: String
    public var url: URL
}

/// Web search via DuckDuckGo's HTML endpoint. No API key needed; parsing is
/// deliberately defensive since the markup can change under us.
public struct DDGSearchClient: Sendable {
    static let endpoint = URL(string: "https://html.duckduckgo.com/html/")!
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"

    public init() {}

    public func search(_ query: String, count: Int = 10) async throws -> [SearchResult] {
        var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]

        var request = URLRequest(url: components.url!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else {
            throw ArbiterError.network("DuckDuckGo search failed (HTTP \(String(describing: (response as? HTTPURLResponse)?.statusCode))).")
        }
        return Array(Self.parseResults(html: html).prefix(count))
    }

    /// Extracts result links: <a ... class="result__a" ... href="...">Title</a>
    static func parseResults(html: String) -> [SearchResult] {
        let pattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        let range = NSRange(html.startIndex..., in: html)
        var results: [SearchResult] = []
        regex.enumerateMatches(in: html, range: range) { match, _, _ in
            guard let match,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else { return }
            let href = decodeEntities(String(html[hrefRange]))
            let title = decodeEntities(stripTags(String(html[titleRange])))
            guard let resolved = resolveRedirect(href), let url = URL(string: resolved) else { return }
            results.append(SearchResult(title: title, url: url))
        }
        return results
    }

    /// DDG links results through //duckduckgo.com/l/?uddg=<urlencoded target>.
    static func resolveRedirect(_ href: String) -> String? {
        var absolute = href
        if absolute.hasPrefix("//") { absolute = "https:" + absolute }
        guard let components = URLComponents(string: absolute) else { return nil }
        if components.host?.contains("duckduckgo.com") == true,
           let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
            return target
        }
        // Some result links are already direct.
        if absolute.hasPrefix("http") { return absolute }
        return nil
    }

    static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}
