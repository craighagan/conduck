// SPDX-License-Identifier: Apache-2.0

// Conduck
// ToolLoop.swift
//
// The on-device tool-call loop for the agent-tools lane (docs/agent-tools-plan.md,
// Phase 1). A tool-capable engine answers a chat completion with `tool_calls`
// instead of text; the client executes those calls locally and re-sends with the
// results appended, up to `Constants.kToolsHopsPerTurn` hops. A hop is NOT a
// retry (docs/agent-tools-spec-delta.md §3): a failed hop fails the turn.
//
// The loop is pure — it takes an injected `hop` closure that performs one
// gateway request and returns a decoded `ToolCallLoopHop`. That seam is what the unit
// tests drive with a scripted reply stream (no network) and what Phase 5 wires
// to `RemoteAgentClient`. Tool turns are wire-only: they are appended to the
// in-flight `messages[]` and never written to the conversation store.

import Foundation

/// The result of executing one tool call locally. `isError` marks a failed
/// execution (bad arguments, tool fault) — the loop still appends it as a
/// result turn and keeps going, per the OpenAI tool-call contract.
struct ToolResult: Sendable {
    let callId: String
    let content: String
    let isError: Bool
}

/// One hop's decoded reply: either final text (`content` non-nil, no calls) or
/// a batch of `toolCalls` to execute before the next hop.
struct ToolCallLoopHop: Sendable {
    let content: String?
    let toolCalls: [ToolCall]
}

enum ToolLoopError: Error, Equatable {
    case hopLimitExceeded(limit: Int)
}

/// The local tools an engine may call. Phase 1 ships the protocol and an empty
/// registry; concrete tools (web_search, filesystem, generate_image) land in
/// Phases 2–4.
protocol ToolRegistry: Sendable {
    /// The tool declarations advertised in the request's `tools` array.
    func specs() -> [ToolCallSpec]
    /// Execute one call. Never throws — a failure is a `ToolResult` with
    /// `isError: true` so the loop hands the error back to the model.
    func execute(_ call: ToolCall) async -> ToolResult
}

/// A registry with no tools — the default for engines that have not declared
/// any, so the tool lane is inert until a real registry is supplied.
struct EmptyToolRegistry: ToolRegistry {
    func specs() -> [ToolCallSpec] { [] }
    func execute(_ call: ToolCall) async -> ToolResult {
        ToolResult(callId: call.id, content: "No tools available.", isError: true)
    }
}

enum ToolLoop {
    /// Run the loop: send `initialMessages`, execute any returned tool calls,
    /// re-send, until the engine answers with text or the hop cap is reached.
    ///
    /// - Parameters:
    ///   - initialMessages: the full client-owned history plus the new user turn.
    ///   - registry: the local tools to execute.
    ///   - hop: performs one gateway request and decodes the reply. Throws on
    ///     transport/decode failure (the caller's error path — a hop is not a
    ///     retry); its result decides whether the loop continues.
    /// - Returns: the first final-text hop.
    /// - Throws: `ToolLoopError.hopLimitExceeded` when the cap is reached;
    ///   `CancellationError` when the enclosing task is cancelled.
    static func run(
        initialMessages: [ConverseRequest.Message],
        registry: some ToolRegistry,
        hop: ([ConverseRequest.Message]) async throws -> ToolCallLoopHop
    ) async throws -> ToolCallLoopHop {
        var messages = initialMessages
        var requestCount = 0

        while true {
            // Yield between hops so a cooperative canceller gets a window; a
            // cancelled task then ends the turn before another hop goes out.
            await Task.yield()
            try Task.checkCancellation()
            guard requestCount < Constants.kToolsHopsPerTurn else {
                throw ToolLoopError.hopLimitExceeded(limit: Constants.kToolsHopsPerTurn)
            }

            let reply = try await hop(messages)
            requestCount += 1
            guard !reply.toolCalls.isEmpty else {
                return reply
            }

            // The assistant's tool-call turn rides WIRE-ONLY: appended here,
            // never written to the conversation store.
            messages.append(.assistantToolCalls(reply.toolCalls))
            for call in reply.toolCalls {
                let result = await resolvedResult(for: call, registry: registry)
                messages.append(.toolResult(callID: call.id, content: result))
            }
        }
    }

    /// Validate one call against the registry before dispatch. An unknown tool
    /// or malformed arguments is surfaced to the model as a tool ERROR RESULT
    /// (the loop continues); a well-formed call is executed and its output is
    /// bounded + control-character-checked on the ledger's precedent.
    private static func resolvedResult(for call: ToolCall, registry: some ToolRegistry) async -> String {
        guard registry.specs().contains(where: { $0.name == call.name }) else {
            return "Unknown tool."
        }
        guard isJSONObject(call.arguments) else {
            return "Tool arguments were not a JSON object."
        }
        let result = await registry.execute(call)
        return sanitize(result.content)
    }

    /// True when `raw` parses as a JSON object within the argument bound.
    /// Oversized or non-object input is rejected before any deep parse.
    private static func isJSONObject(_ raw: String) -> Bool {
        guard raw.utf8.count <= maxToolArgumentsUTF8 else { return false }
        guard let data = raw.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// Bound the result and reject control/bidi characters (Cc + Cf — bidi
    /// overrides included) that could make rendered tool output lie. Line
    /// breaks and tabs are allowed: multi-line tool output (a numbered search
    /// list, a file body) is the normal case, and they cannot disguise text.
    private static func sanitize(_ raw: String) -> String {
        guard raw.utf8.count <= maxToolResultUTF8 else {
            return "Tool output rejected: unsupported characters."
        }
        let rejected = raw.unicodeScalars.contains { scalar in
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { return false }
            return CharacterSet.controlCharacters.contains(scalar)
        }
        return rejected ? "Tool output rejected: unsupported characters." : raw
    }

    private static let maxToolArgumentsUTF8 = 16 * 1024
    private static let maxToolResultUTF8 = 16 * 1024
}