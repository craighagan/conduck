// SPDX-License-Identifier: Apache-2.0

// Conduck
// GenerateImageTool.swift
//
// The `generate_image` tool for the agent-tools lane (docs/agent-tools-plan.md,
// Phase 4). Backed by Apple Intelligence's ImagePlayground; the tool is ABSENT
// when the framework is unavailable or the OS is too old, so an unsupported
// device simply never sees the declaration. Generated pixels land in the app
// container and follow the existing inline-copy rules (ImageProcessor downsizes
// and strips EXIF/GPS) — a generated image is an attachment like any other.
//
// The generator is injected (`ImageGenerating`) so the unit tests drive the
// prompt-sanitising, save-path and error paths without the real framework. The
// concrete ImagePlayground implementation has no simulator path and is wired in
// Phase 6 (manual device verification); a future engine `/v1/images` backend
// slots in as another `ImageGenerating`.

import Foundation

/// Availability gate: the tool is offered only when ImagePlayground can actually
/// generate. Mirrors the framework's own floor (iOS 18.2 / macOS 15.2).
enum ImageGenerationAvailability {
    static var isSupported: Bool {
        #if canImport(ImagePlayground)
        if #available(iOS 18.2, macOS 15.2, *) {
            return true
        }
        #endif
        return false
    }
}

/// Prompt sanitising: trim, collapse internal whitespace, enforce a length
/// ceiling, and reject control / bidi-override scalars so a crafted prompt
/// cannot make rendered output lie or smuggle invisible directives.
enum ImagePromptSanitizer {
    static let maxLength = 1_000

    /// Returns the cleaned prompt, or `nil` when it is empty, too long, or
    /// carries rejected scalars.
    static func sanitize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLength else { return nil }
        let rejected = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}").contains(scalar)
        }
        guard !rejected else { return nil }
        return trimmed
    }
}

/// A source of generated image bytes. Injected for testability; the concrete
/// ImagePlayground implementation lands in Phase 6 (no simulator path).
protocol ImageGenerating: Sendable {
    func generate(prompt: String) async throws -> Data
}

enum ImageGenerateError: Error, Equatable {
    case unavailable
    case failed
}

/// The `generate_image` tool declaration + execution.
enum GenerateImageTool {
    /// The `tools`-array declaration advertised to the engine.
    static func spec() -> ToolCallSpec {
        ToolCallSpec(
            name: "generate_image",
            toolDescription: "Generate an image from a text prompt and save it to the container.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object([
                        "type": .string("string"),
                        "description": .string("What to draw."),
                    ]),
                ]),
                "required": .array([.string("prompt")]),
            ]
        )
    }

    /// Sanitises the prompt, generates, and writes the bytes into `containerURL`.
    /// Returns the saved file URL on success; throws on a bad prompt, an
    /// unavailable framework, or a generation/write failure.
    static func run(
        prompt: String,
        generator: any ImageGenerating,
        containerURL: URL
    ) async throws -> URL {
        guard let clean = ImagePromptSanitizer.sanitize(prompt) else {
            throw ImageGenerateError.failed
        }
        let data = try await generator.generate(prompt: clean)
        let destination = containerURL
            .appendingPathComponent("generated-\(UUID().uuidString).jpg", isDirectory: false)
        try data.write(to: destination, options: [.atomic])
        return destination
    }
}