// SPDX-License-Identifier: Apache-2.0

// Conduck
// ForegroundToolTurnAttemptRecordTests.swift
//
// docs/next-steps.md task 3 (agent-tools-plan.md Phase 5, iOS): a tool turn is
// ONE dispatch, so the gateway-attempt ledger must hold exactly one content-free
// row per turn — opened before the first hop and closed once after the loop ends,
// however many hops it takes (docs/agent-tools-spec-delta.md §3: hops are not
// retries). These tests drive the shared seam around the tool-loop dispatch with a
// scripted MockURLProtocol reply stream and assert the row count, the outcome, and
// that no tool name, query text or reply text ever lands on the row — the ledger
// is content-free, and that is release-blocking.

#if os(iOS)

import XCTest
@testable import Conduck

final class ForegroundToolTurnAttemptRecordTests: XCTestCase {

    private let mockBaseURL = URL(string: "https://gateway.example.test")!

    // Markers distinctive enough that their absence from every ledger string is
    // meaningful, and valid OpenAI tool-name characters.
    private let toolName = "ledgerprobe_tool"
    private let queryText = "ledgerprobe-query-marker"
    private let replyText = "ledgerprobe-reply-marker"

    private struct StubTool: AgentTool {
        var name: String
        var spec: ToolCallSpec { .init(name: name, toolDescription: "probe", parameters: [:]) }
        func run(_ arguments: [String: Any]) async -> AgentToolOutput {
            AgentToolOutput(content: "stub result", isError: false)
        }
    }

    private var registry: ToolRegistry {
        AgentToolRegistry(tools: [StubTool(name: "ledgerprobe_tool")])
    }

    /// Every ledger string that could leak turn content: `GatewayAttemptRecord`'s
    /// stored columns AND its derived `reportedMetadata`.
    private func stringsIn(_ record: GatewayAttemptRecord) -> [String] {
        var collected: [String] = []
        for child in Mirror(reflecting: record).children {
            if let string = child.value as? String {
                collected.append(string)
            }
        }
        collected.append(record.reportedMetadata.reportedResponseID ?? "")
        collected.append(record.reportedMetadata.finishReason ?? "")
        collected.append(record.reportedMetadata.reportedModel ?? "")
        return collected
    }

    private func assertNoLeak(in record: GatewayAttemptRecord, file: StaticString = #filePath, line: UInt = #line) {
        for value in stringsIn(record) where value.contains("ledgerprobe") {
            XCTFail("row leaked turn content (\(value))", file: file, line: line)
        }
    }

    private func runTurn(hopBodies: [String], failingHop: Int? = nil) async throws -> (reply: RemoteAgentReply?, error: Error?, rows: [GatewayAttemptRecord]) {
        let store = ConversationStore(inMemory: true)
        let convo = try await store.createConversation(id: UUID(), backend: "openclaw")
        let user = try await store.appendMessage(
            role: "user", text: "how do I renew the cert", conversationID: convo.id,
            sourceDevice: "iphone-text", status: "sending"
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        var served = 0
        MockURLProtocol.requestHandler = { request in
            let hop = served
            served += 1
            guard hop < hopBodies.count, hop != failingHop else {
                throw URLError(.notConnectedToInternet)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(hopBodies[hop].utf8))
        }
        defer {
            MockURLProtocol.requestHandler = nil
            session.invalidateAndCancel()
        }

        let registry = AgentToolRegistry(tools: [StubTool(name: "ledgerprobe_tool")])
        let draft = GatewayAttemptDraft(
            attemptID: UUID(), conversationID: convo.id, userMessageID: user.id,
            gatewayRef: "openclaw", origin: .app, inputMode: .text,
            requestedModel: nil, deviceClass: "iphone",
            currentTurnInlineImageCount: 0, priorTurnInlineImageCount: 0,
            currentTurnInlineTextFileCount: 0, priorTurnInlineTextFileCount: 0
        )

        var reply: RemoteAgentReply?
        var caught: Error?
        do {
            reply = try await ConversationDetailViewModel.runToolTurnWithinAttemptRow(
                store: store, draft: draft
            ) {
                let client = RemoteAgentClient(isGatewayActive: { _ in true })
                return try await client.send(
                    backend: .openclaw, ref: .builtin(.openclaw),
                    url: self.mockBaseURL, token: "secret-token-do-not-log",
                    newUserText: "hi", fileServerReady: false,
                    toolRegistry: registry,
                    transport: .unevaluated(session: session)
                )
            }
        } catch {
            caught = error
        }

        let rows = try await store.fetchGatewayAttempts()
        return (reply, caught, rows)
    }

    /// A two-hop turn writes exactly one ledger row, closed as `succeeded`, and the
    /// row carries no tool name, query or reply text.
    func testTwoHopToolTurnWritesExactlyOneSucceededAttemptRow() async throws {
        let result = try await runTurn(hopBodies: [
            #"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"ledgerprobe_tool","arguments":"{\"q\":\"ledgerprobe-query-marker\"}"}}]}}]}"#,
            #"{"choices":[{"message":{"content":"ledgerprobe-reply-marker"}}]}"#
        ])
        XCTAssertNil(result.error)
        XCTAssertEqual(result.reply?.text, replyText)
        XCTAssertEqual(result.rows.count, 1, "a tool turn is one dispatch; the loop's hops must not add rows")
        let row = try XCTUnwrap(result.rows.first)
        XCTAssertEqual(row.outcome, .succeeded)
        XCTAssertNotNil(row.completedAt)
        assertNoLeak(in: row)
    }

    /// A failure on a later hop still yields exactly one row, closed as `failed` —
    /// the turn ends with one terminal write, not two.
    func testFailureOnSecondHopClosesTheSingleRowAsFailed() async throws {
        let result = try await runTurn(
            hopBodies: [
                #"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"ledgerprobe_tool","arguments":"{\"q\":\"ledgerprobe-query-marker\"}"}}]}}]}"#,
                #"{"choices":[{"message":{"content":"ledgerprobe-reply-marker"}}]}"#
            ],
            failingHop: 1
        )
        XCTAssertNotNil(result.error)
        XCTAssertEqual(result.rows.count, 1)
        let row = try XCTUnwrap(result.rows.first)
        XCTAssertEqual(row.outcome, .failed)
        XCTAssertNotNil(row.appErrorCode)
    }
}
#endif
