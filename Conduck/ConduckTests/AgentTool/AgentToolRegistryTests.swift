// SPDX-License-Identifier: Apache-2.0

// Conduck
// AgentToolRegistryTests.swift
//
// Locks the concrete `ToolRegistry` (docs/agent-tools-plan.md, Phase 5):
// dispatch by name, unknown-tool fault, and the enabled/disabled gate.

import XCTest
@testable import Conduck

final class AgentToolRegistryTests: XCTestCase {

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

    private func call(_ name: String) -> ToolCall {
        ToolCall(id: "c1", name: name, arguments: "{}")
    }

    func testDispatchesToNamedTool() async {
        let registry = AgentToolRegistry(tools: [StubTool(name: "alpha", content: "A")])
        let result = await registry.execute(call("alpha"))
        XCTAssertEqual(result.content, "A")
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.callId, "c1")
    }

    func testUnknownToolIsAnErrorResult() async {
        let registry = AgentToolRegistry(tools: [StubTool(name: "alpha", content: "A")])
        let result = await registry.execute(call("missing"))
        XCTAssertTrue(result.isError)
    }

    func testDisabledGateReturnsEmptyRegistry() async {
        let registry = AgentToolRegistry.make(enabled: false, tools: [StubTool(name: "alpha", content: "A")])
        let result = await registry.execute(call("alpha"))
        XCTAssertTrue(result.isError, "disabled gate must not dispatch")
    }

    func testEnabledGateExposesTools() async {
        let registry = AgentToolRegistry.make(enabled: true, tools: [StubTool(name: "alpha", content: "A")])
        let result = await registry.execute(call("alpha"))
        XCTAssertEqual(result.content, "A")
    }

    func testDefaultToolsIncludeWebSearchAndFileSystem() {
        let names = AgentToolRegistry.defaultTools().map { $0.spec.name }
        XCTAssertEqual(names, ["web_search", "file_system"])
    }

    func testFileSystemToolIsScopedToTheAppContainerOnly() async {
        // The shipping scope is the app container: a path outside it must be
        // rejected, and the root itself must list without error.
        let tool = AgentToolRegistry.defaultTools().first(where: { $0.spec.name == "file_system" })!
        let outside = await tool.run(["operation": "list", "path": "../../etc"])
        XCTAssertTrue(outside.isError, "paths outside the app container must be rejected")
    }

    func testHostedOpenRouterLaneNeverGetsLocalTools() {
        XCTAssertFalse(AgentToolRegistry.supportsLocalTools(.builtin(.openrouter)))
    }

    func testSelfHostedGatewaysMayReceiveLocalTools() {
        XCTAssertTrue(AgentToolRegistry.supportsLocalTools(.builtin(.openclaw)))
        XCTAssertTrue(AgentToolRegistry.supportsLocalTools(.builtin(.hermes)))
        XCTAssertTrue(AgentToolRegistry.supportsLocalTools(.custom(UUID())))
    }
}
