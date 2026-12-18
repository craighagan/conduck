// SPDX-License-Identifier: Apache-2.0

// Conduck
// RemoteAgentToolLoopTests.swift
//
// Round-trip tests of the tool-loop branch of `RemoteAgentClient.send(...)`
// (docs/agent-tools-plan.md): a non-empty `toolRegistry` runs the pure
// `ToolLoop` — execute returned `tool_calls` locally, re-send the history
// with results appended — while an empty/nil registry keeps the turn on the
// single-hop path with no `tools` field on the wire.

import XCTest
@testable import Conduck

final class RemoteAgentToolLoopTests: XCTestCase {

    private var session: URLSession!
    private let baseURL = URL(string: "https://gateway.example.test")!
    private let token = "secret-token-do-not-log"

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    private struct StubTool: AgentTool {
        let name: String
        let content: String
        var spec: ToolCallSpec {
            ToolCallSpec(name: name, toolDescription: "stub", parameters: [:])
        }
        func run(_ arguments: [String: Any]) async -> AgentToolOutput {
            AgentToolOutput(content: content, isError: false)
        }
    }

    private func ok(_ body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: baseURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(body.utf8))
    }

    private func readBody(_ request: URLRequest) -> Data {
        request.httpBody ?? Self.readStreamBody(request)
    }

    private static func readStreamBody(_ request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    // MARK: - Disabled lane: no registry, byte-identical single hop

    func testEmptyRegistryKeepsSingleHopWithNoToolsField() async throws {
        var capturedBody: Data?

        MockURLProtocol.requestHandler = { request in
            capturedBody = self.readBody(request)
            return self.ok(#"{"choices":[{"message":{"content":"hi"}}]}"#)
        }

        let reply = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
            backend: .openclaw, ref: .builtin(.openclaw),
            url: baseURL, token: token,
            newUserText: "hello", fileServerReady: false,
            toolRegistry: nil,
            transport: .unevaluated(session: session)
        )

        XCTAssertEqual(reply.text, "hi")
        let body = try XCTUnwrap(capturedBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["tools"], "disabled lane must not advertise tools")
    }

    func testToolCallsWinWhenReplyAlsoCarriesLeadInText() async throws {
        // The shape a real local engine returns: a lead-in sentence in `content`
        // alongside `tool_calls`. The calls must run, not the sentence.
        var bodies: [Data] = []
        let leadInPayload = #"{"choices":[{"message":{"content":"I'll search for that now.","tool_calls":[{"id":"call_1","type":"function","function":{"name":"alpha","arguments":"{}"}}]}}]}"#
        let textPayload = #"{"choices":[{"message":{"content":"final answer"}}]}"#

        MockURLProtocol.requestHandler = { request in
            bodies.append(self.readBody(request))
            return self.ok(bodies.count == 1 ? leadInPayload : textPayload)
        }

        let reply = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
            backend: .openclaw, ref: .builtin(.openclaw),
            url: baseURL, token: token,
            newUserText: "hello", fileServerReady: false,
            toolRegistry: AgentToolRegistry(tools: [StubTool(name: "alpha", content: "stub output")]),
            transport: .unevaluated(session: session)
        )

        XCTAssertEqual(reply.text, "final answer")
        XCTAssertEqual(bodies.count, 2, "the lead-in reply must not end the turn; the tool must run")
    }

    // MARK: - Tool lane: execute calls, re-send, answer with text

    func testToolLoopExecutesCallsAndResendsWithResultsAppended() async throws {
        var bodies: [Data] = []

        let toolCallPayload = #"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"alpha","arguments":"{}"}}]}}]}"#
        let textPayload = #"{"choices":[{"message":{"content":"final answer"}}]}"#

        MockURLProtocol.requestHandler = { request in
            bodies.append(self.readBody(request))
            if bodies.count == 1 {
                return self.ok(toolCallPayload)
            }
            return self.ok(textPayload)
        }

        let reply = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
            backend: .openclaw, ref: .builtin(.openclaw),
            url: baseURL, token: token,
            newUserText: "hello", fileServerReady: false,
            toolRegistry: AgentToolRegistry(tools: [StubTool(name: "alpha", content: "stub output")]),
            transport: .unevaluated(session: session)
        )

        XCTAssertEqual(reply.text, "final answer")
        XCTAssertEqual(bodies.count, 2, "loop must re-send exactly once after the tool call")

        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        XCTAssertNotNil(first["tools"], "tool lane must advertise tools")

        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[1]) as? [String: Any])
        let messages = try XCTUnwrap(second["messages"] as? [[String: Any]])
        let toolMessage = try XCTUnwrap(messages.first { $0["role"] as? String == "tool" })
        let content = try XCTUnwrap(toolMessage["content"] as? String)
        XCTAssertTrue(content.contains("stub output"), "tool result must ride the wire")
        XCTAssertEqual(toolMessage["tool_call_id"] as? String, "call_1")
    }

    // MARK: - Cap: a model that never stops calling tools surfaces as a failure

    func testHopLimitSurfacesAsRemoteAgentInvalidResponse() async throws {
        let toolCallPayload = #"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"alpha","arguments":"{}"}}]}}]}"#

        MockURLProtocol.requestHandler = { _ in
            self.ok(toolCallPayload)
        }

        do {
            _ = try await RemoteAgentClient(isGatewayActive: { _ in true }).send(
                backend: .openclaw, ref: .builtin(.openclaw),
                url: baseURL, token: token,
                newUserText: "hello", fileServerReady: false,
                toolRegistry: AgentToolRegistry(tools: [StubTool(name: "alpha", content: "x")]),
                transport: .unevaluated(session: session)
            )
            XCTFail("expected a throw once the hop limit is reached")
        } catch {
            guard let appError = error.unwrappedAppError else {
                XCTFail("expected an AppError carrier, got \(type(of: error)): \(error)")
                return
            }
            XCTAssertEqual(appError.errorCode, AppError.remoteAgentInvalidResponse.errorCode)
        }
    }
}
