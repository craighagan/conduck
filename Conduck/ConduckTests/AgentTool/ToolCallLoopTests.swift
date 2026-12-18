// SPDX-License-Identifier: Apache-2.0

// Conduck
// ToolCallLoopTests.swift
//
// Phase 1 of the agent-tools feature: the on-device tool-call loop.
//
// Locks what the loop and its wire types depend on:
//   1. `ToolLoop` walks a fixture reply stream — appends the assistant
//      `{tool_calls}` turn plus one `tool` result turn per call, re-sends,
//      and returns the first final-text reply.
//   2. Wire shapes: `tools` on the request is omitted when nil (the golden
//      `{messages, stream}` body must not move); assistant `tool_calls` and
//      `tool`/`tool_call_id` messages encode as the OpenAI-compatible wire
//      form; a response with `content: null` + `tool_calls` decodes while a
//      strict-invalid reply still maps to `.remoteAgentInvalidResponse`.
//   3. Drift guard: the direct `ConverseResponse` decode (what
//      `BackgroundRemoteAgent` does) and the full `RemoteAgentClient.send`
//      path (what `decodeReply` does) agree on every verdict for a corpus
//      of bodies — one wire contract, two readers, no forks.
//
// Loop invariants (hop cap, cancellation) are asserted with an injected hop
// executor, so no network is involved.

import XCTest
@testable import Conduck

final class ToolCallLoopTests: XCTestCase {

    // MARK: - Mock helpers

    private let mockBaseURL = URL(string: "https://gateway.example.test")!

    /// Scripts a 200 response carrying `body`, runs the FULL client send path
    /// (the one `decodeReply` guards), and returns the reply text. Throws
    /// whatever the client throws.
    private func sendViaMock(body: String) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        defer {
            MockURLProtocol.requestHandler = nil
            session.invalidateAndCancel()
        }
        let reply = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
            backend: .openclaw, ref: .builtin(.openclaw),
            url: mockBaseURL,
            token: "secret-token-do-not-log",
            newUserText: "hi",
            fileServerReady: false,
            transport: .unevaluated(session: session)
        )
        return reply.text
    }

    /// Asserts the full client send path REJECTS `body` with
    /// `.remoteAgentInvalidResponse` — the drift guard's negative arm.
    private func assertSendThrowsInvalidResponse(_ body: String) async {
        do {
            _ = try await sendViaMock(body: body)
            XCTFail("Expected .remoteAgentInvalidResponse — got success")
        } catch {
            guard let appError = error.unwrappedAppError else {
                XCTFail("Expected an AppError carrier, got \(type(of: error)): \(error)")
                return
            }
            XCTAssertEqual(
                appError.errorCode,
                AppError.remoteAgentInvalidResponse.errorCode,
                "Expected .remoteAgentInvalidResponse, got \(appError.errorCode) (\(appError))"
            )
        }
    }

    // MARK: - Wire: tools array on the request

    func testToolsArrayOmittedFromBodyWhenNil() throws {
        let req = ConverseRequest(messages: [.init(role: "user", content: "hi")], stream: false)
        let data = try JSONEncoder().encode(req)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // The golden shape: exactly {messages, stream} — `tools` must not appear.
        XCTAssertEqual(Set(json.keys), Set(["messages", "stream"]),
                       "Body keys moved. Found: \(Array(json.keys))")
    }

    func testToolsArrayPresentAndShapedWhenDeclared() throws {
        let spec = ToolCallSpec(
            name: "get_time",
            toolDescription: "Return the current time.",
            parameters: ["type": .string("object")]
        )
        let req = ConverseRequest(
            messages: [.init(role: "user", content: "hi")],
            stream: false,
            tools: [spec]
        )
        let data = try JSONEncoder().encode(req)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0]["type"] as? String, "function")
        let function = try XCTUnwrap(tools[0]["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "get_time")
        XCTAssertEqual(function["description"] as? String, "Return the current time.")
        XCTAssertEqual(function["parameters"] as? [String: String], ["type": "object"])
    }

    // MARK: - Wire: tool-call / tool-result messages

    func testAssistantToolCallsMessageEncodesWireShape() throws {
        let msg = ConverseRequest.Message.assistantToolCalls(
            [ToolCall(id: "c1", name: "get_time", arguments: "{}")]
        )
        let data = try JSONEncoder().encode(ConverseRequest(messages: [msg], stream: false))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"] as? String, "assistant")
        XCTAssertTrue(messages[0]["content"] is NSNull,
                      "tool_calls turn must carry null content, got \(String(describing: messages[0]["content"]))")
        let calls = try XCTUnwrap(messages[0]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0]["id"] as? String, "c1")
        XCTAssertEqual(calls[0]["type"] as? String, "function")
        let function = try XCTUnwrap(calls[0]["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "get_time")
        XCTAssertEqual(function["arguments"] as? String, "{}")
    }

    func testToolResultMessageEncodesWireShape() throws {
        let msg = ConverseRequest.Message.toolResult(callID: "c1", content: "12:34")
        let data = try JSONEncoder().encode(ConverseRequest(messages: [msg], stream: false))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"] as? String, "tool")
        XCTAssertEqual(messages[0]["tool_call_id"] as? String, "c1")
        XCTAssertEqual(messages[0]["content"] as? String, "12:34")
    }

    // MARK: - Response decoding: null content + tool_calls

    func testNullContentWithToolCallsDecodes() throws {
        let json = """
        {"choices":[{"message":{"content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"get_time","arguments":"{}"}}]}}]}
        """
        let response = try JSONDecoder().decode(ConverseResponse.self, from: Data(json.utf8))
        XCTAssertNil(response.firstReplyContent)
        let toolCalls = try XCTUnwrap(response.firstReplyToolCalls)
        XCTAssertEqual(toolCalls, [ToolCall(id: "c1", name: "get_time", arguments: "{}")])
    }

    func testTextReplyStillDecodesContent() throws {
        let json = #"{"choices":[{"message":{"content":"hi"}}]}"#
        let response = try JSONDecoder().decode(ConverseResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.firstReplyContent, "hi")
        XCTAssertNil(response.firstReplyToolCalls)
    }

    // MARK: - Strict invalid replies still map to .remoteAgentInvalidResponse

    func testStrictInvalidReplyStillThrowsInvalidResponse() async {
        // No choices at all.
        await assertSendThrowsInvalidResponse(#"{"choices":[]}"#)
        // Off-shape body.
        await assertSendThrowsInvalidResponse(#"{"nope":1}"#)
        // Decodable shape, but neither content nor tool_calls — nothing to answer with.
        await assertSendThrowsInvalidResponse(#"{"choices":[{"message":{"content":null}}]}"#)
        // Garbage.
        await assertSendThrowsInvalidResponse("not json at all")
    }

    // MARK: - Both decode paths agree (drift guard)

    /// Mirrors the pattern one level up in `ConverseAttemptBoundaryDriftGuardTests`:
    /// the two readers of the response body must never disagree on a verdict.
    func testDirectDecodeAndClientPathAgreeOnEveryVerdict() async throws {
        let corpus: [(body: String, expected: String?)] = [
            (#"{"choices":[{"message":{"content":"hi"}}]}"#, "hi"),
            (#"{"choices":[{"message":{"content":"a"}},{"message":{"content":"b"}}]}"#, "a"),
            (#"{"choices":[{"message":{"content":""}}]}"#, ""),
            (#"{"choices":[{"message":{"content":"hi","role":"assistant"}}],"usage":{"x":1}}"#, "hi"),
            (#"{"choices":[]}"#, nil),
            (#"{"nope":1}"#, nil),
            (#"{"choices":[{"message":{}}]}"#, nil),
            (#"{"choices":[{"message":{"content":null}}]}"#, nil),
            (#"{"choices":[{"message":{"content":42}}]}"#, nil),
        ]

        for entry in corpus {
            let data = Data(entry.body.utf8)

            // Path 1 — direct decode, the way BackgroundRemoteAgent reads it.
            var directText: String?
            do {
                directText = try JSONDecoder().decode(ConverseResponse.self, from: data).firstReplyContent
            } catch {
                directText = nil
            }

            // Path 2 — the full client send, the way decodeReply reads it.
            let clientText = try? await sendViaMock(body: entry.body)

            if let expected = entry.expected {
                XCTAssertEqual(directText, expected, "direct decode: \(entry.body)")
                XCTAssertEqual(clientText, expected, "client send: \(entry.body)")
            } else {
                XCTAssertNil(directText, "direct decode must reject: \(entry.body)")
                await assertSendThrowsInvalidResponse(entry.body)
            }
        }
    }

    // MARK: - Hop cap

    func testLoopStopsAtHopCapAndThrowsTypedError() async {
        let registry = StubRegistry(resultContent: "12:34")
        // Every reply asks for the tool again — the model never converges.
        let hop = ScriptedHop(replies: Array(
            repeating: ToolCallLoopHop(content: nil, toolCalls: [ToolCall(id: "c1", name: "get_time", arguments: "{}")]),
            count: Constants.kToolsHopsPerTurn + 2
        ))

        do {
            _ = try await ToolLoop.run(
                initialMessages: [ConverseRequest.Message(role: "user", content: "loop forever")],
                registry: registry
            ) { messages in
                try await hop(messages)
            }
            XCTFail("expected the hop cap to throw")
        } catch let error as ToolLoopError {
            XCTAssertEqual(error, .hopLimitExceeded(limit: Constants.kToolsHopsPerTurn))
        } catch {
            XCTFail("expected ToolLoopError, got \(type(of: error)): \(error)")
        }

        XCTAssertEqual(hop.requests.count, Constants.kToolsHopsPerTurn,
                       "the cap bounds the number of requests, not the reply content")
    }

    // MARK: - Cancellation

    func testCancellationMidLoopStopsTheLoop() async {
        let registry = StubRegistry(resultContent: "12:34")
        let gate = LoopGate()
        let hop = ScriptedHop(replies: Array(
            repeating: ToolCallLoopHop(content: nil, toolCalls: [ToolCall(id: "c1", name: "get_time", arguments: "{}")]),
            count: 10
        ))
        hop.onRequest = { await gate.firstHopCompleted() }

        let task = Task<ToolCallLoopHop, Error> {
            try await ToolLoop.run(
                initialMessages: [ConverseRequest.Message(role: "user", content: "cancel me")],
                registry: registry
            ) { messages in
                try await hop(messages)
            }
        }
        // Cancel once the first hop has been served: the loop's next
        // per-hop check must end it before another request goes out.
        await gate.waitUntilFirstHopServed()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("expected cancellation to surface")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("expected CancellationError, got \(type(of: error)): \(error)")
        }

        XCTAssertEqual(hop.requests.count, 1, "the loop must not start another hop after cancellation")
    }

    // MARK: - Malformed tool output is an error RESULT, never a crash

    func testUnknownToolAndMalformedArgumentsSurfaceAsErrorResultsAndLoopContinues() async throws {
        let registry = StubRegistry(knownTools: ["echo"], resultContent: "echoed")
        let hop = ScriptedHop(replies: [
            ToolCallLoopHop(content: nil, toolCalls: [
                ToolCall(id: "u1", name: "no_such_tool", arguments: "{}"),
                ToolCall(id: "e1", name: "echo", arguments: "not json"),
                ToolCall(id: "e2", name: "echo", arguments: "{\"q\":1}"),
            ]),
            ToolCallLoopHop(content: "done", toolCalls: []),
        ])

        let reply = try await ToolLoop.run(
            initialMessages: [ConverseRequest.Message(role: "user", content: "go")],
            registry: registry
        ) { messages in
            try await hop(messages)
        }

        XCTAssertEqual(reply.content, "done", "the loop continues past malformed tool calls")
        XCTAssertEqual(registry.executed.map(\.id), ["e2"],
                       "only the well-formed, known-tool call reaches the registry")

        // Second hop carries user + assistant{tool_calls} + three tool results.
        let second = hop.requests[1]
        XCTAssertEqual(second.count, 5)
        let toolTurns = Array(second.suffix(3))
        XCTAssertEqual(toolTurns.map(\.toolCallID), ["u1", "e1", "e2"])
        XCTAssertEqual(toolTurns[0].contentText, "Unknown tool.")
        XCTAssertEqual(toolTurns[1].contentText, "Tool arguments were not a JSON object.")
        XCTAssertEqual(toolTurns[2].contentText, "echoed")
    }

    func testControlCharactersInToolOutputAreRejectedBeforeReachingTheModel() async throws {
        // A bidirectional-override character in registry output must not ride
        // into the next request (ledger precedent: bound + reject).
        let registry = StubRegistry(knownTools: ["echo"], resultContent: "12:34\u{202E}gpj.")
        let hop = ScriptedHop(replies: [
            ToolCallLoopHop(content: nil, toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")]),
            ToolCallLoopHop(content: "done", toolCalls: []),
        ])

        _ = try await ToolLoop.run(
            initialMessages: [ConverseRequest.Message(role: "user", content: "go")],
            registry: registry
        ) { messages in
            try await hop(messages)
        }

        let toolTurn = try XCTUnwrap(hop.requests[1].last)
        XCTAssertEqual(toolTurn.contentText, "Tool output rejected: unsupported characters.")
    }

    func testMultiLineToolOutputPassesThroughUnchanged() async throws {
        // A numbered search list is multi-line. Newlines and tabs are normal
        // text, not control abuse, so they must reach the model intact.
        let listing = "1. One\n   https://one.test\n\tsnippet"
        let registry = StubRegistry(knownTools: ["echo"], resultContent: listing)
        let hop = ScriptedHop(replies: [
            ToolCallLoopHop(content: nil, toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")]),
            ToolCallLoopHop(content: "done", toolCalls: []),
        ])

        _ = try await ToolLoop.run(
            initialMessages: [ConverseRequest.Message(role: "user", content: "go")],
            registry: registry
        ) { messages in
            try await hop(messages)
        }

        let toolTurn = try XCTUnwrap(hop.requests[1].last)
        XCTAssertEqual(toolTurn.contentText, listing)
    }

    func testOtherControlCharactersStillRejectedAlongsideLineBreaks() async throws {
        // A NUL next to a newline is still rejected; allowing line breaks does
        // not open a hole for other control characters.
        let registry = StubRegistry(knownTools: ["echo"], resultContent: "ok\nbad\u{0000}")
        let hop = ScriptedHop(replies: [
            ToolCallLoopHop(content: nil, toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")]),
            ToolCallLoopHop(content: "done", toolCalls: []),
        ])

        _ = try await ToolLoop.run(
            initialMessages: [ConverseRequest.Message(role: "user", content: "go")],
            registry: registry
        ) { messages in
            try await hop(messages)
        }

        let toolTurn = try XCTUnwrap(hop.requests[1].last)
        XCTAssertEqual(toolTurn.contentText, "Tool output rejected: unsupported characters.")
    }

    private final class StubRegistry: @unchecked Sendable, ToolRegistry {
        var knownTools: [String] = []
        var resultContent: String = ""

        var executed: [ToolCall] = []

        init(knownTools: [String] = [], resultContent: String = "") {
            self.knownTools = knownTools
            self.resultContent = resultContent
        }

        func specs() -> [ToolCallSpec] {
            knownTools.map { ToolCallSpec(name: $0, toolDescription: "stub", parameters: [:]) }
        }

        func execute(_ call: ToolCall) async -> ToolResult {
            executed.append(call)
            return ToolResult(callId: call.id, content: resultContent, isError: false)
        }
    }

    private final class ScriptedHop: @unchecked Sendable {
        private let replies: [ToolCallLoopHop]
        private(set) var requests: [[ConverseRequest.Message]] = []
        var onRequest: (@Sendable () async -> Void)?

        init(replies: [ToolCallLoopHop]) {
            self.replies = replies
        }

        func callAsFunction(_ messages: [ConverseRequest.Message]) async throws -> ToolCallLoopHop {
            requests.append(messages)
            await onRequest?()
            guard requests.count <= replies.count else {
                throw URLError(.cannotParseResponse) // script overrun — a test bug
            }
            return replies[requests.count - 1]
        }
    }

    /// One-shot gate: the loop's first hop signals, the test waits, cancels.
    private final class LoopGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var signalled = false

        func firstHopCompleted() async {
            lock.lock()
            signalled = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }

        func waitUntilFirstHopServed() async {
            lock.lock()
            if signalled {
                lock.unlock()
                return
            }
            lock.unlock()
            await withCheckedContinuation { cont in
                lock.lock()
                if signalled {
                    lock.unlock()
                    cont.resume()
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }
}
