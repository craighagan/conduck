// SPDX-License-Identifier: Apache-2.0

// Conduck
// AgentToolRegistry.swift
//
// The concrete `ToolRegistry` for the agent-tools lane (docs/agent-tools-plan.md,
// Phase 5). `ToolLoop` ships with an `EmptyToolRegistry`; this is the real one —
// it holds the enabled tools and dispatches a `ToolCall` by name. Each tool is a
// tiny `AgentTool` conformer that adapts an existing tool (web_search, filesystem,
// generate_image) to the registry contract.
//
// `execute` never throws: a tool fault becomes a `ToolResult` with `isError: true`
// and the loop hands it back to the model, per the tool-call contract.

import Foundation

/// One tool's outcome: the text the model sees, and whether it is a failure.
struct AgentToolOutput: Sendable {
    let content: String
    let isError: Bool
}

/// A tool the engine may call via the request's `tools` array.
protocol AgentTool: Sendable {
    /// The declaration advertised in `tools`.
    var spec: ToolCallSpec { get }
    /// Run the call with already-parsed arguments. Never throws.
    func run(_ arguments: [String: Any]) async -> AgentToolOutput
}

/// Concrete registry: dispatches by name over the enabled tools.
struct AgentToolRegistry: ToolRegistry {
    let tools: [AgentTool]

    init(tools: [AgentTool]) {
        self.tools = tools
    }

    func specs() -> [ToolCallSpec] {
        tools.map(\.spec)
    }

    func execute(_ call: ToolCall) async -> ToolResult {
        guard let tool = tools.first(where: { $0.spec.name == call.name }) else {
            return ToolResult(callId: call.id, content: "Unknown tool.", isError: true)
        }
        // `ToolLoop` already validated the arguments are a bounded JSON object,
        // so a failed parse here is defensive, not expected.
        let arguments = Self.parseObject(call.arguments)
        let output = await tool.run(arguments)
        return ToolResult(callId: call.id, content: output.content, isError: output.isError)
    }

    private static func parseObject(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    // MARK: - gating

    /// Whether the on-device tool lane is enabled: the shipping master flag,
    /// plus the QA launch-argument override in a Debug build. Mirrors the
    /// effective value the request builders must consult (`FeatureFlags` doc).
    static var isEnabled: Bool {
        #if DEBUG
        return FeatureFlags.localAgentToolsEnabled || DebugFlags.forceLocalAgentTools
        #else
        return FeatureFlags.localAgentToolsEnabled
        #endif
    }

    /// The registry for a given configuration. When `enabled` is false — the
    /// shipping default — this returns an empty registry so the loop never
    /// dispatches; the request builders must still omit `tools`.
    static func make(enabled: Bool, tools: [AgentTool]) -> ToolRegistry {
        guard enabled else { return EmptyToolRegistry() }
        return AgentToolRegistry(tools: tools)
    }

    /// The registry for the CURRENT configuration: empty unless the lane is on.
    static func current() -> ToolRegistry {
        make(enabled: isEnabled, tools: defaultTools())
    }

    /// The tools the lane ships with. `file_system` reaches only the app
    /// container; user-picked folders arrive with the security-scoped bookmark
    /// picker (not built yet — see docs/agent-tools-spec-delta.md).
    static func defaultTools() -> [AgentTool] {
        [WebSearchToolAdapter.default, FileSystemToolAdapter.default]
    }

    /// The registry for the CURRENT configuration AND a per-conversation opt-IN.
    /// Tools dispatch only when the shipping flag (or QA override) is on, the
    /// user's agent-tools master preference is on, AND the user has turned tools
    /// on for this thread. Otherwise empty, so the turn stays on the single-hop
    /// path.
    static func current(toolsEnabled: Bool) -> ToolRegistry {
        let masterEnabled = SettingsManager.agentToolsMasterEnabled()
        return make(enabled: isEnabled && masterEnabled && toolsEnabled,
                    tools: defaultTools())
    }

    /// Whether a gateway may receive local tools at all. Only self-hosted
    /// engines (OpenClaw, Hermes, and custom endpoints) qualify. The hosted
    /// OpenRouter lane stays chat-only (docs/agent-tools-plan.md).
    static func supportsLocalTools(_ ref: RemoteAgentRef) -> Bool {
        guard case .builtin(let backend) = ref else { return true }
        return RemoteAgentBackendRegistry.lookup(id: backend).category == .selfHostedAgent
    }
}

// MARK: - web_search

/// The `web_search` tool: delegates to `WebSearchTool`, which does the fetch/parse.
struct WebSearchToolAdapter: AgentTool {
    let provider: WebSearchProvider

    init(provider: WebSearchProvider) {
        self.provider = provider
    }

    var spec: ToolCallSpec { WebSearchTool.spec() }

    func run(_ arguments: [String: Any]) async -> AgentToolOutput {
        guard let query = arguments["query"] as? String else {
            return AgentToolOutput(content: "web_search requires a 'query' string argument.", isError: true)
        }
        let (text, isError) = await WebSearchTool.search(query: query, provider: provider)
        return AgentToolOutput(content: text, isError: isError)
    }
}

/// The default provider used when the caller has no explicit settings.
extension WebSearchToolAdapter {
    static var `default`: WebSearchToolAdapter {
        WebSearchToolAdapter(provider: WebSearchProviderFactory.provider(for: .defaultSettings))
    }
}

// MARK: - file_system

/// The `file_system` tool: list/read/write inside an allow-list of roots via
/// `FileSystemTool`, which enforces the containment boundary.
struct FileSystemToolAdapter: AgentTool {
    let fileSystem: FileSystemTool

    init(fileSystem: FileSystemTool) {
        self.fileSystem = fileSystem
    }

    /// The shipping scope: the app container only. User-picked folders join
    /// these roots when the bookmark picker lands.
    static var `default`: FileSystemToolAdapter {
        let container = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return FileSystemToolAdapter(fileSystem: FileSystemTool(roots: [container]))
    }

    var spec: ToolCallSpec {
        ToolCallSpec(
            name: "file_system",
            toolDescription: "List, read, or write files inside the allowed folders.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "operation": .object([
                        "type": .string("string"),
                        "description": .string("One of: list, read, write."),
                    ]),
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Path relative to an allowed folder."),
                    ]),
                    "content": .object([
                        "type": .string("string"),
                        "description": .string("Text to write (write only)."),
                    ]),
                ]),
                "required": .array([.string("operation"), .string("path")]),
            ]
        )
    }

    func run(_ arguments: [String: Any]) async -> AgentToolOutput {
        guard let operation = arguments["operation"] as? String,
              let path = arguments["path"] as? String else {
            return AgentToolOutput(content: "file_system requires 'operation' and 'path' arguments.", isError: true)
        }
        do {
            switch operation {
            case "list":
                let entries = try fileSystem.list(path)
                let rendered = entries.map { entry in
                    entry.isDirectory ? "\(entry.name)/" : entry.name
                }
                return AgentToolOutput(content: rendered.isEmpty ? "(empty)" : rendered.joined(separator: "\n"), isError: false)
            case "read":
                let data = try fileSystem.read(path)
                guard let text = String(data: data, encoding: .utf8) else {
                    return AgentToolOutput(content: "file is not valid UTF-8 text.", isError: true)
                }
                return AgentToolOutput(content: text, isError: false)
            case "write":
                guard let content = arguments["content"] as? String else {
                    return AgentToolOutput(content: "file_system write requires a 'content' argument.", isError: true)
                }
                try fileSystem.write(path, Data(content.utf8))
                return AgentToolOutput(content: "wrote \(path)", isError: false)
            default:
                return AgentToolOutput(content: "unknown operation '\(operation)'; use list, read, or write.", isError: true)
            }
        } catch {
            return AgentToolOutput(content: "file_system error: \(describe(error))", isError: true)
        }
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? FileSystemToolError {
            switch error {
            case .pathTraversal: return "path contains '..'."
            case .pathEscape: return "path is outside the allowed folders."
            case .notFound: return "not found."
            case .exceedsLimit: return "file is too large."
            case .ioFailed: return "file operation failed."
            }
        }
        return "request failed."
    }
}

// MARK: - generate_image

/// The `generate_image` tool: delegates to `GenerateImageTool`. Included only when
/// a concrete generator is available (the ImagePlayground path has no simulator,
/// so it is wired in Phase 6); otherwise the declaration is simply absent.
struct GenerateImageToolAdapter: AgentTool {
    let generator: any ImageGenerating
    let containerURL: URL

    var spec: ToolCallSpec { GenerateImageTool.spec() }

    func run(_ arguments: [String: Any]) async -> AgentToolOutput {
        guard let prompt = arguments["prompt"] as? String else {
            return AgentToolOutput(content: "generate_image requires a 'prompt' string argument.", isError: true)
        }
        do {
            let url = try await GenerateImageTool.run(prompt: prompt, generator: generator, containerURL: containerURL)
            return AgentToolOutput(content: "saved image to \(url.lastPathComponent)", isError: false)
        } catch {
            return AgentToolOutput(content: "generate_image error: \(describe(error))", isError: true)
        }
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? ImageGenerateError {
            switch error {
            case .unavailable: return "image generation is unavailable on this device."
            case .failed: return "generation failed."
            }
        }
        return "request failed."
    }
}


// MARK: - Tool activity (transcript rows)

/// One ephemeral tool execution, surfaced in the transcript as an activity row
/// while its turn is in flight. Wire-only — never persisted to the conversation
/// store (docs/agent-tools-plan.md): tool turns are display-transient.
struct ToolActivity: Identifiable, Sendable {
    let id = UUID()
    let toolName: String
    /// A short human-readable detail (e.g. the search query). Rendered in the
    /// transcript only; never logged (LoggingPrivacyDriftGuard precedent).
    let detail: String
}

/// Wraps a registry and reports each execution to the UI before delegating to
/// the wrapped registry. Pure observation — all real work happens in `inner`.
struct ActivityReportingToolRegistry: ToolRegistry {
    let inner: any ToolRegistry
    let onActivity: @Sendable (ToolActivity) -> Void

    func specs() -> [ToolCallSpec] { inner.specs() }

    func execute(_ call: ToolCall) async -> ToolResult {
        onActivity(ToolActivity(toolName: call.name, detail: Self.detail(for: call)))
        return await inner.execute(call)
    }

    /// A short human-readable detail for the activity row, pulled from the call
    /// arguments. Best-effort; empty when the arguments are absent or malformed.
    static func detail(for call: ToolCall) -> String {
        guard let data = call.arguments.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ""
        }
        if let query = object["query"] as? String { return query }
        if let path = object["path"] as? String { return path }
        if let prompt = object["prompt"] as? String { return prompt }
        return ""
    }
}

// MARK: - Tool consent (first-use opt-in)

/// Remembers which on-device tools the user has consented to. First use of a
/// tool requires consent (docs/agent-tools-plan.md); the grant is then kept.
/// Device-local (UserDefaults), NOT CloudKit-synced — consent is per-device.
enum ToolConsentStore {
    private static let defaultsKey = "agentToolConsentedTools"

    private static var defaults: UserDefaults { .standard }

    /// True when `tool` has been consented to.
    static func isConsented(_ tool: String) -> Bool {
        Set(defaults.stringArray(forKey: defaultsKey) ?? []).contains(tool)
    }

    /// Remember that `tool` has been consented to.
    static func grant(_ tool: String) {
        var set = Set(defaults.stringArray(forKey: defaultsKey) ?? [])
        set.insert(tool)
        defaults.set(Array(set), forKey: defaultsKey)
    }

    /// True when every tool in `tools` has been consented to (vacuously true
    /// for an empty list).
    static func areAllConsented(_ tools: [String]) -> Bool {
        tools.allSatisfy { isConsented($0) }
    }
}
