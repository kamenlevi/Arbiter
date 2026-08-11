import Foundation

public struct ForumPost: Sendable {
    public var author: String
    public var text: String
    /// Direct link to this post (or its thread).
    public var url: String
}

public struct ForumThread: Sendable {
    public var id: Int
    public var title: String
    public var url: String
    public var posts: [ForumPost]
}

/// Community-answer fallback: finds BGG discussion threads about a question
/// and fetches their posts. BGG thread discovery goes through web search
/// (site:boardgamegeek.com); post content comes from BGG's own JSON API
/// (api.geekdo.com/api/articles), which is open and returns full post bodies.
///
/// Reddit is deliberately absent for now — it requires OAuth since 2023-ish
/// and blocks anonymous JSON access.
public struct ForumSearch: Sendable {
    static let maxThreads = 3
    static let maxPostsPerThread = 10
    static let maxPostCharacters = 1500

    let search: DDGSearchClient

    public init(search: DDGSearchClient = DDGSearchClient()) {
        self.search = search
    }

    public func findThreads(
        question: String,
        game: Game,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) async throws -> [ForumThread] {
        var queries = ["site:boardgamegeek.com \(game.name) \(question)"]
        let keyTerms = TextIndex.tokenize(question).prefix(5).joined(separator: " ")
        queries.append("site:boardgamegeek.com/thread \(game.name) \(keyTerms)")

        var threadResults: [(id: Int, title: String, url: String)] = []
        var seenIDs = Set<Int>()
        for query in queries {
            guard threadResults.count < Self.maxThreads else { break }
            let results = (try? await search.search(query, count: 12)) ?? []
            for result in results {
                guard let id = Self.threadID(from: result.url), !seenIDs.contains(id) else { continue }
                seenIDs.insert(id)
                threadResults.append((id: id, title: result.title, url: result.url.absoluteString))
                if threadResults.count >= Self.maxThreads { break }
            }
        }

        guard !threadResults.isEmpty else {
            onProgress("No matching BGG threads found.")
            return []
        }

        var threads: [ForumThread] = []
        for threadResult in threadResults {
            onProgress("Reading thread: \(threadResult.title)")
            if let thread = try? await fetchThread(id: threadResult.id, title: threadResult.title, url: threadResult.url),
               !thread.posts.isEmpty {
                threads.append(thread)
            }
        }
        return threads
    }

    /// Extracts the numeric thread id from a boardgamegeek.com/thread/<id>/... URL.
    static func threadID(from url: URL) -> Int? {
        guard url.host?.contains("boardgamegeek.com") == true else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "thread" else { return nil }
        return Int(parts[1])
    }

    // MARK: - BGG articles JSON API

    func fetchThread(id: Int, title: String, url: String) async throws -> ForumThread? {
        var request = URLRequest(url: URL(string: "https://api.geekdo.com/api/articles?threadid=\(id)")!)
        request.setValue(DDGSearchClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let articles = json["articles"] as? [[String: Any]] else {
            return nil
        }

        let posts = articles.prefix(Self.maxPostsPerThread).compactMap { article -> ForumPost? in
            guard let rawBody = article["body"] as? String else { return nil }
            let text = Self.plainText(fromHTML: rawBody)
            guard text.count > 20 else { return nil } // skip "+1" style posts

            let author: String
            if let authorInfo = article["author"] as? [String: Any], let username = authorInfo["username"] as? String {
                author = username
            } else if let authorID = article["author"] as? Int {
                author = "BGG user \(authorID)"
            } else {
                author = "BGG user"
            }

            var postURL = url
            if let canonical = article["canonical_link"] as? String, canonical.hasPrefix("http") {
                postURL = canonical
            } else if let href = article["href"] as? String {
                postURL = href.hasPrefix("http") ? href : "https://boardgamegeek.com" + href
            }

            return ForumPost(author: author, text: String(text.prefix(Self.maxPostCharacters)), url: postURL)
        }

        return ForumThread(id: id, title: title, url: url, posts: Array(posts))
    }

    static func plainText(fromHTML html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: "<br[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
        text = DDGSearchClient.stripTags(text)
        text = DDGSearchClient.decodeEntities(text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
