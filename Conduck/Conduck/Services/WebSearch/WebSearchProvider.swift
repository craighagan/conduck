// SPDX-License-Identifier: Apache-2.0

// Conduck
// WebSearchProvider.swift
//
// Backends for the `web_search` tool (docs/agent-tools-plan.md, Phase 2).
// DuckDuckGo is the default and needs no API key; the Brave and SearXNG slots
// compile but stay inert until configured. Providers throw `WebSearchError`;
// the tool boundary turns those into error text, so a provider never crashes
// the loop and never retries silently.

import Foundation

/// One search hit, normalized across providers.
struct WebSearchResult: Equatable, Sendable {
    let title: String
    let url: String
    let snippet: String
}

enum WebSearchError: Error, Equatable {
    /// The selected provider needs configuration that isn't present.
    case notConfigured(provider: String)
    /// The provider answered with a non-2xx status.
    case http(statusCode: Int)
    /// The response body could not be parsed.
    case decoding
    /// Transport failure. `reason` is a short, log-safe summary — never the
    /// query, the URL, or the response body.
    case network(reason: String)
}

protocol WebSearchProvider: Sendable {
    var identifier: String { get }
    /// Run one search. Throws `WebSearchError` on any failure.
    func search(query: String) async throws -> [WebSearchResult]
}

// MARK: - DuckDuckGo (default, no key)

/// Default provider. Uses the public `html.duckduckgo.com` endpoint, so it
/// works with no account or API key. The HTML is scanned for result anchors;
/// the parser is intentionally small and fixture-tested rather than a general
/// HTML library.
struct DuckDuckGoWebSearchProvider: WebSearchProvider {
    let identifier = "duckduckgo"

    private let session: URLSession
    private let endpoint: URL

    init(session: URLSession = .shared,
         endpoint: URL = URL(string: "https://html.duckduckgo.com/html/")!) {
        self.session = session
        self.endpoint = endpoint
    }

    func search(query: String) async throws -> [WebSearchResult] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WebSearchError.network(reason: "empty query")
        }
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw WebSearchError.network(reason: "bad endpoint")
        }
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url else {
            throw WebSearchError.network(reason: "bad query encoding")
        }

        var request = URLRequest(url: url)
        request.setValue("text/html", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw WebSearchError.network(reason: "transport")
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WebSearchError.http(statusCode: http.statusCode)
        }
        return Self.parse(data)
    }

    /// Pulls result anchors out of the DuckDuckGo HTML response. Each result
    /// is an `<a class="result__a" href="...">title</a>` optionally followed by
    /// an `<a class="result__snippet" href="...">snippet</a>`.
    static func parse(_ data: Data) -> [WebSearchResult] {
        guard let html = String(data: data, encoding: .utf8) else { return [] }
        let titlePattern = #"<a\b[^>]*class="result__a"[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#
        let snippetPattern = #"<a\b[^>]*class="result__snippet"[^>]*>(.*?)</a>"#

        let titles = matches(in: html, pattern: titlePattern)
        guard !titles.isEmpty else { return [] }
        let snippets = matches(in: html, pattern: snippetPattern)

        var results: [WebSearchResult] = []
        results.reserveCapacity(titles.count)
        for (index, title) in titles.enumerated() {
            let url = decodeRedirect(title.href)
            guard !url.isEmpty else { continue }
            let snippet = index < snippets.count ? snippets[index].text : ""
            results.append(WebSearchResult(title: title.text, url: url, snippet: snippet))
        }
        return results
    }

    /// DuckDuckGo wraps real URLs in a `//duckduckgo.com/l/?uddg=<encoded>`
    /// redirect. Unwrap it when present; otherwise pass the href through.
    static func decodeRedirect(_ href: String) -> String {
        guard let components = URLComponents(string: href.hasPrefix("//") ? "https:" + href : href),
              let uddg = components.queryItems?.first(where: { $0.name == "uddg" })?.value,
              !uddg.isEmpty else {
            return href
        }
        return uddg
    }

    private struct AnchorMatch {
        let href: String
        let text: String
    }

    /// Runs `pattern` over `html`, returning (firstGroup, secondGroup) pairs.
    /// For the title pattern the groups are (href, text); for the snippet
    /// pattern the first group is the text and `href` is empty.
    private static func matches(in html: String, pattern: String) -> [AnchorMatch] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        let found = regex.matches(in: html, options: [], range: range)
        return found.compactMap { match in
            guard match.numberOfRanges >= 2,
                  let textRange = Range(match.range(at: match.numberOfRanges - 1), in: html) else {
                return nil
            }
            let text = decodeEntities(stripTags(String(html[textRange]))).trimmingCharacters(in: .whitespacesAndNewlines)
            var href = ""
            if match.numberOfRanges >= 3, let hrefRange = Range(match.range(at: 1), in: html) {
                href = String(html[hrefRange])
            }
            return AnchorMatch(href: href, text: text)
        }
    }

    private static func stripTags(_ string: String) -> String {
        var output = ""
        var insideTag = false
        for character in string {
            if character == "<" { insideTag = true; continue }
            if character == ">" { insideTag = false; continue }
            if !insideTag { output.append(character) }
        }
        return output
    }

    /// Decodes the named entities DuckDuckGo emits. Order matters: `&amp;` is
    /// decoded LAST so `&amp;lt;` becomes the literal text `&lt;`, not `<`.
    private static func decodeEntities(_ string: String) -> String {
        let ordered: [(String, String)] = [
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&"),
        ]
        var result = string
        for (entity, replacement) in ordered {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }
}

// MARK: - Provider selection

/// Which search backend a `web_search` call should use.
enum WebSearchProviderKind: String, Codable, Sendable, CaseIterable {
    case duckduckgo
    case brave
    case searxng
}

/// Settings slot for the `web_search` tool: the chosen provider plus the
/// optional key/endpoint the non-default providers need. Persisted by the
/// settings layer in Phase 5; this type is the model only.
struct WebSearchSettings: Codable, Sendable, Equatable {
    var provider: WebSearchProviderKind
    var apiKey: String?
    var endpoint: String?

    init(provider: WebSearchProviderKind = .duckduckgo, apiKey: String? = nil, endpoint: String? = nil) {
        self.provider = provider
        self.apiKey = apiKey
        self.endpoint = endpoint
    }

    static let defaultSettings = WebSearchSettings()
}

/// Builds the provider named by the settings. DuckDuckGo is always available;
/// Brave/SearXNG come back inert (they throw `notConfigured`) until their
/// key/endpoint is present.
enum WebSearchProviderFactory {
    static func provider(for settings: WebSearchSettings, session: URLSession = .shared) -> any WebSearchProvider {
        switch settings.provider {
        case .duckduckgo:
            return DuckDuckGoWebSearchProvider(session: session)
        case .brave:
            return BraveWebSearchProvider(apiKey: settings.apiKey ?? "", session: session)
        case .searxng:
            return SearXNGWebSearchProvider(endpointString: settings.endpoint, session: session)
        }
    }
}

// MARK: - Brave (inert without a key)

/// Brave Search slot. Compiles and is selectable, but throws `notConfigured`
/// until an API key is present; the live API call is a later phase.
struct BraveWebSearchProvider: WebSearchProvider {
    let identifier = "brave"
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func search(query: String) async throws -> [WebSearchResult] {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WebSearchError.notConfigured(provider: identifier)
        }
        // Live Brave API integration is not wired yet; treat as inert.
        throw WebSearchError.notConfigured(provider: identifier)
    }
}

// MARK: - SearXNG (inert without an endpoint)

/// SearXNG slot. Compiles and is selectable, but throws `notConfigured` until
/// an endpoint is configured; the live API call is a later phase.
struct SearXNGWebSearchProvider: WebSearchProvider {
    let identifier = "searxng"
    private let endpointString: String?
    private let session: URLSession

    init(endpointString: String?, session: URLSession = .shared) {
        self.endpointString = endpointString
        self.session = session
    }

    func search(query: String) async throws -> [WebSearchResult] {
        guard let endpointString, !endpointString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              URL(string: endpointString) != nil else {
            throw WebSearchError.notConfigured(provider: identifier)
        }
        // Live SearXNG integration is not wired yet; treat as inert.
        throw WebSearchError.notConfigured(provider: identifier)
    }
}
