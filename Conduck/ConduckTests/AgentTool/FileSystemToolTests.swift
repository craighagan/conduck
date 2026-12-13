// SPDX-License-Identifier: Apache-2.0

// Conduck
// FileSystemToolTests.swift
//
// RED->GREEN coverage for the `filesystem` tool (docs/agent-tools-plan.md,
// Phase 3). The security tests are the point: traversal, absolute-path escapes,
// symlink escapes, and out-of-root writes must all be REFUSED, while a bounded
// round-trip inside an allow-listed root succeeds.

#if !os(watchOS)
import XCTest
@testable import Conduck

final class FileSystemToolTests: XCTestCase {

    private var root: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fst-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("root", isDirectory: true)
        outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret".data(using: .utf8)!.write(to: outside.appendingPathComponent("secret.txt"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func tool(maxWrite: Int = 1 << 20) -> FileSystemTool {
        FileSystemTool(roots: [root], maxReadBytes: 1 << 20, maxWriteBytes: maxWrite)
    }

    func testRoundTripInsideAllowedRoot() throws {
        try tool().write("notes/a.txt", "hello".data(using: .utf8)!)
        XCTAssertEqual(try tool().read("notes/a.txt"), "hello".data(using: .utf8)!)
        let entries = try tool().list("notes")
        XCTAssertEqual(entries.map(\.name), ["a.txt"])
    }

    func testTraversalIsRejected() {
        XCTAssertThrowsError(try tool().list("../outside")) { error in
            XCTAssertEqual(error as? FileSystemToolError, .pathTraversal)
        }
    }

    func testAbsolutePathEscapeIsRejected() {
        XCTAssertThrowsError(try tool().list(outside.path)) { error in
            XCTAssertEqual(error as? FileSystemToolError, .pathEscape)
        }
    }

    func testSymlinkEscapeIsRejected() throws {
        let link = root.appendingPathComponent("sneaky")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try tool().list("sneaky")) { error in
            XCTAssertEqual(error as? FileSystemToolError, .pathEscape)
        }
    }

    func testWriteOutsideRootIsRejected() {
        XCTAssertThrowsError(try tool().write("../pwned.txt", "x".data(using: .utf8)!)) { error in
            XCTAssertEqual(error as? FileSystemToolError, .pathTraversal)
        }
    }

    func testSizeCapIsEnforced() {
        XCTAssertThrowsError(try tool(maxWrite: 4).write("big.bin", Data(count: 10))) { error in
            XCTAssertEqual(error as? FileSystemToolError, .exceedsLimit)
        }
    }

    func testMissingPathIsNotFound() {
        XCTAssertThrowsError(try tool().read("nope.txt")) { error in
            XCTAssertEqual(error as? FileSystemToolError, .notFound)
        }
    }
}
#endif
