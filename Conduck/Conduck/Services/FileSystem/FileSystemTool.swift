// SPDX-License-Identifier: Apache-2.0

// Conduck
// FileSystemTool.swift
//
// The `filesystem` tool for the agent-tools lane (docs/agent-tools-plan.md,
// Phase 3). Lists, reads, and writes inside an allow-list of roots — the app
// container plus whatever directories the person has explicitly granted (a
// security-scoped bookmark on iOS, a folder on macOS). Every path is resolved
// against a root AFTER symlinks are followed, and must land inside one; `..`
// traversal, absolute escapes, and symlink escapes are all rejected. Size caps
// bound reads and writes.
//
// Privacy: this type never logs. A file name, a path, and a file's contents are
// never printed — the whole point of the tool is that the agent may touch files
// the person chose, and nothing about WHICH files leaves the device.

#if !os(watchOS)
import Foundation

/// Why a filesystem operation was refused. Distinct cases let the caller tell
/// the model "that path is out of bounds" from "that file is too big".
enum FileSystemToolError: Error, Equatable {
    /// The input contained a `..` component.
    case pathTraversal
    /// The resolved path landed outside every allow-listed root (absolute path,
    /// traversal that escaped, or a symlink pointing out).
    case pathEscape
    /// The path does not exist under any root.
    case notFound
    /// A read or write exceeded `maxReadBytes` / `maxWriteBytes`.
    case exceedsLimit
    /// The underlying file operation failed.
    case ioFailed
}

/// One entry returned by `list`.
struct FileSystemEntry: Equatable, Sendable {
    let name: String
    let isDirectory: Bool
}

/// A bounded list/read/write surface over an allow-list of roots.
///
/// Resolution is the security boundary: a candidate path is joined to each root,
/// run through `resolvingSymlinksInPath()`, and only accepted when the result is
/// the root itself or lies strictly beneath it. That single check defeats `..`
/// traversal, absolute-path escapes, and symlink escapes alike, because all
/// three resolve to something outside the root.
struct FileSystemTool: Sendable {
    /// Roots the agent may touch, already canonicalised by the caller.
    let roots: [URL]
    /// Upper bound on a single read, in bytes.
    let maxReadBytes: Int
    /// Upper bound on a single write, in bytes.
    let maxWriteBytes: Int

    init(roots: [URL], maxReadBytes: Int = 1 << 20, maxWriteBytes: Int = 1 << 20) {
        self.roots = roots.map { $0.resolvingSymlinksInPath().standardizedFileURL }
        self.maxReadBytes = maxReadBytes
        self.maxWriteBytes = maxWriteBytes
    }

    // MARK: - Operations

    func list(_ relativePath: String) throws -> [FileSystemEntry] {
        let url = try resolve(relativePath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw FileSystemToolError.notFound
        }
        guard isDir.boolValue else { throw FileSystemToolError.notFound }
        let contents = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        let entries = try contents.map { child in
            let values = try child.resourceValues(forKeys: [.isDirectoryKey])
            return FileSystemEntry(name: child.lastPathComponent, isDirectory: values.isDirectory == true)
        }
        // Directories first, then alphabetically — a stable, predictable order.
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name < rhs.name
        }
    }

    func read(_ relativePath: String) throws -> Data {
        let url = try resolve(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw FileSystemToolError.notFound }
        let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxReadBytes else { throw FileSystemToolError.exceedsLimit }
        return try Data(contentsOf: url)
    }

    func write(_ relativePath: String, _ data: Data) throws {
        guard data.count <= maxWriteBytes else { throw FileSystemToolError.exceedsLimit }
        let url = try resolve(relativePath)
        // Create intermediate directories so a write does not require the parent
        // to exist first; the path is already inside an allow-listed root.
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    // MARK: - Resolution (the security boundary)

    /// Joins `relativePath` to a root and confirms the resolved result stays
    /// inside it. Throws before touching the disk on any escape.
    private func resolve(_ relativePath: String) throws -> URL {
        guard !relativePath.hasPrefix("/") else { throw FileSystemToolError.pathEscape }
        let components = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." }
        guard !components.contains("..") else { throw FileSystemToolError.pathTraversal }

        let joined = components.joined(separator: "/")
        for root in roots {
            let candidate = root.appendingPathComponent(joined).resolvingSymlinksInPath().standardizedFileURL
            if candidate == root || candidate.path.hasPrefix(root.path + "/") {
                return candidate
            }
        }
        // Nothing accepted it: an empty join lists the first root, otherwise the
        // path escaped every root (or the roots list is empty).
        if joined.isEmpty, let first = roots.first { return first }
        throw FileSystemToolError.pathEscape
    }
}
#endif
