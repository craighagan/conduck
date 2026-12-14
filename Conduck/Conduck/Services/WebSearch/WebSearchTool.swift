// SPDX-License-Identifier: Apache-2.0

// Conduck
// WebSearchTool.swift
//
// The `web_search` tool declaration + executor for the agent-tools lane
// (docs/agent-tools-plan.md, Phase 2). It conforms to `ToolRegistry` so Phase 5
// can drop it into the request path beside the empty default. Execution never
// throws: a fault, a timeout, or a malformed argument becomes a tool ERROR
// RESULT string that the loop hands back to the model, per the tool-call
// contract in `ToolLoop`.

import Foundation

/// Bounds one search so a hung provider cannot stall the turn past the hop.
enum WebSearchTool {
    static let defaultTimeoutSeconds: UInt64 = 20
    static let maxResults = 5

    /// The `tools`-array declaration advertised to the engine.
    static func spec() -> ToolCallSpec {
        ToolCallSpec(
            name: "web_search",
            toolDescription: "Search the web and return a short list of ranked results.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("The search query."),
                    ]),
                ]),
                "required": .array([.string("query")]),
            ]
        )
    }

    /// Runs a search and renders the outcome as tool-result text. Never throws.
    static func search(
        query: String,
        provider: any WebSearchProvider,
        timeoutSeconds: UInt64 = defaultTimeoutSeconds
    ) async -> (text: String, isError: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("web_search requires a non-empty 'query'.", true)
        }

        do {
            let results = try await withTimeout(seconds: timeoutSeconds) {
                try await provider.search(query: trimmed)
            }
            guard !results.isEmpty else {
                return ("No results.", false)
            }
            return (render(results.prefix(maxResults)), false)
        } catch {
            return ("web_search failed: \(describe(error)).", true)
        }
    }

    /// Numbered list the model can read; snippet trimmed to keep the result small.
    static func render(_ results: some Sequence<WebSearchResult>) -> String {
        results.enumerated().map { index, result in
            let snippet = result.snippet.count > 240
                ? String(result.snippet.prefix(240)) + "…"
                : result.snippet
            return "\(index + 1). \(result.title)\n   \(result.url)\n   \(snippet)"
        }
        .joined(separator: "\n")
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? WebSearchError {
            switch error {
            case .notConfigured(let provider): return "\(provider) is not configured."
            case .http(let status): return "server returned status \(status)."
            case .decoding: return "could not read the response."
            case .network: return "network unavailable."
            }
        }
        return "request failed."
    }

    /// Races the work against a deadline; the loser is cancelled.
    private static func withTimeout<T: Sendable>(
        seconds: UInt64,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * NSEC_PER_SEC)
                throw CancellationError()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }
}
