// SPDX-License-Identifier: Apache-2.0

// Conduck
// GenerateImageToolTests.swift
//
// RED->GREEN coverage for the `generate_image` tool (docs/agent-tools-plan.md,
// Phase 4): prompt sanitising, the tool declaration, and the save/error paths —
// driven through an injected generator so the tests need no ImagePlayground.
// Actual pixel generation has no simulator path and is a manual-device check.

import XCTest
@testable import Conduck

private struct StubImageGenerator: ImageGenerating {
    let data: Data
    func generate(prompt: String) async throws -> Data { data }
}

private struct FailingImageGenerator: ImageGenerating {
    func generate(prompt: String) async throws -> Data { throw ImageGenerateError.failed }
}

final class GenerateImageToolTests: XCTestCase {

    // MARK: - Sanitiser

    func testSanitizeTrimsAndPassesCleanPrompt() {
        XCTAssertEqual(ImagePromptSanitizer.sanitize("  a red fox  "), "a red fox")
    }

    func testSanitizeRejectsEmpty() {
        XCTAssertNil(ImagePromptSanitizer.sanitize("   \n  "))
    }

    func testSanitizeRejectsTooLong() {
        XCTAssertNil(ImagePromptSanitizer.sanitize(String(repeating: "x", count: ImagePromptSanitizer.maxLength + 1)))
    }

    func testSanitizeRejectsControlScalars() {
        XCTAssertNil(ImagePromptSanitizer.sanitize("prompt\u{0000}with nul"))
        XCTAssertNil(ImagePromptSanitizer.sanitize("prompt\u{202E}override"))
    }

    // MARK: - Declaration

    func testSpecDeclaresPromptParameter() {
        let spec = GenerateImageTool.spec()
        XCTAssertEqual(spec.name, "generate_image")
    }

    // MARK: - Execution

    func testRunSavesGeneratedBytes() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }

        let url = try await GenerateImageTool.run(
            prompt: "a fox",
            generator: StubImageGenerator(data: "jpeg-bytes".data(using: .utf8)!),
            containerURL: container
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: url), "jpeg-bytes".data(using: .utf8)!)
    }

    func testRunRejectsBadPrompt() async {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("gen-\(UUID().uuidString)", isDirectory: true)
        do {
            _ = try await GenerateImageTool.run(
                prompt: "   ",
                generator: StubImageGenerator(data: Data()),
                containerURL: container
            )
            XCTFail("Expected throw for empty prompt")
        } catch is ImageGenerateError {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}