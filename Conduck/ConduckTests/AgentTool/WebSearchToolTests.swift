// SPDX-License-Identifier: Apache-2.0

// Conduck
// WebSearchToolTests.swift
//
// RED->GREEN coverage for the `web_search` tool (docs/agent-tools-plan.md,
// Phase 2): the DuckDuckGo parser, the default-provider choice, the inert
// Brave/SearXNG slots, and the rule that a network failure or timeout surfaces
// as tool-ERROR RESULT TEXT rather than a crash or a silent retry.

import XCTest
@testable import Conduck

final class WebSearchToolTests: XCTestCase {

    // MARK: - Parser

    func testDuckDuckGoHTMLParsesRankedResults() {
        let html = """
        <html><body>
          <div class="result"><a class="result__a" href="https://alpha.test/one">Alpha Title</a>
          <a class="result__snippet" href="#">First snippet text.</a></div>
          <div class="result"><a class="result__a" href="https://beta.test/two">Beta &amp; Gamma</a>
          <a class="result__snippet" href="#">Second snippet text.</a></div>
        </body></html>
        """
        let results = DuckDuckGoWebSearchProvider.parse(Data(html.utf8))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].title, "Alpha Title")
        XCTAssertEqual(results[0].url, "https://alpha.test/one")
        XCTAssertEqual(results[0].snippet, "First snippet text.")
        // Entities decoded in titles.
        XCTAssertEqual(results[1].title, "Beta & Gamma")
        XCTAssertEqual(results[1].url, "https://beta.test/two")
    }

    func testDuckDuckGoHTMLWithoutResultsIsEmpty() {
        let results = DuckDuckGoWebSearchProvider.parse(Data("<html><body>no results</body></html>".utf8))
        XCTAssertTrue(results.isEmpty)
    }

    func testRedirectHrefsAreUnwrapped() {
        let href = "//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.test%2Fpage&rut=abc"
        XCTAssertEqual(DuckDuckGoWebSearchProvider.decodeRedirect(href), "https://example.test/page")
    }

    func testAmpersandEntityIsDecodedOnceOnly() {
        // `&amp;lt;` is the text "&lt;" and must not decode further to "<".
        let html = #"<a class="result__a" href="https://x.test">Tom &amp;lt; Jerry</a>"#
        let results = DuckDuckGoWebSearchProvider.parse(Data(html.utf8))
        XCTAssertEqual(results.first?.title, "Tom &lt; Jerry")
    }

    // MARK: - Provider selection

    func testDefaultProviderIsDuckDuckGoWithoutAKey() {
        let built = WebSearchProviderFactory.provider(for: .defaultSettings)
        XCTAssertEqual(built.identifier, "duckduckgo")
    }

    func testBraveIsInertWithoutAKey() async {
        let provider = BraveWebSearchProvider(apiKey: "")
        do {
            _ = try await provider.search(query: "swift")
            XCTFail("Expected notConfigured")
        } catch let error as WebSearchError {
            XCTAssertEqual(error, .notConfigured(provider: "brave"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSearXNGIsInertWithoutAnEndpoint() async {
        let provider = SearXNGWebSearchProvider(endpointString: nil)
        do {
            _ = try await provider.search(query: "swift")
            XCTFail("Expected notConfigured")
        } catch let error as WebSearchError {
            XCTAssertEqual(error, .notConfigured(provider: "searxng"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Failure surfaces as tool-error text

    func testNetworkFailureSurfacesAsToolErrorText() async {
        let outcome = await WebSearchTool.search(
            query: "swift",
            provider: ThrowingProvider(error: WebSearchError.network(reason: "offline"))
        )
        XCTAssertTrue(outcome.isError)
        XCTAssertFalse(outcome.text.isEmpty)
        XCTAssertTrue(outcome.text.contains("failed"))
    }

    func testEmptyQuerySurfacesAsToolErrorText() async {
        let outcome = await WebSearchTool.search(query: "   ", provider: ThrowingProvider(error: WebSearchError.network(reason: "x")))
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("query"))
    }

    func testSuccessfulSearchRendersNumberedList() async {
        let outcome = await WebSearchTool.search(
            query: "swift",
            provider: StubProvider(results: [
                WebSearchResult(title: "One", url: "https://one.test", snippet: "s1"),
                WebSearchResult(title: "Two", url: "https://two.test", snippet: "s2"),
            ])
        )
        XCTAssertFalse(outcome.isError)
        XCTAssertTrue(outcome.text.contains("1. One"))
        XCTAssertTrue(outcome.text.contains("https://two.test"))
    }
}

// MARK: - Test doubles

private struct ThrowingProvider: WebSearchProvider {
    let error: Error
    var identifier: String { "throwing" }
    func search(query: String) async throws -> [WebSearchResult] { throw error }
}

private struct StubProvider: WebSearchProvider {
    let results: [WebSearchResult]
    var identifier: String { "stub" }
    func search(query: String) async throws -> [WebSearchResult] { results }
}
