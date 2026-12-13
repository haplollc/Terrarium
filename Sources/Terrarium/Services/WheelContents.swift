import Foundation
import ZIPFoundation

/// Expand into an isolated directory away from live imports. Names are
/// recorded because project names and Python import paths frequently differ.
struct WheelContents: Sendable {
    let directory: URL
    let entries: [String]
    let bytes: Int64
    private static let unsupported = PythonError.packageInstallFailed(
        "This wheel is damaged, too large or requires installation steps unsupported on this device."
    )

    static func stage(file: URL, under temp: URL, infoName: String) async throws -> Self {
        let manager = FileManager.default
        let directory = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let archive = try Archive(url: file, accessMode: .read)
            var total: UInt64 = 0
            let limit: UInt64 = 384 << 20
            for (number, entry) in archive.enumerated() {
                try Task.checkCancellation()
                guard number < 16_384, entry.uncompressedSize <= limit - total else { throw unsupported }
                total += entry.uncompressedSize
                try autoreleasepool { try extract(entry, from: archive, to: directory) }
            }
            let roots = try manager.contentsOfDirectory(atPath: directory.path).sorted()
            guard roots.contains(infoName), roots.contains(where: { !$0.hasSuffix(".dist-info") }),
                  roots.allSatisfy({ !$0.hasSuffix(".data") && (!$0.hasSuffix(".dist-info") || $0 == infoName) })
            else { throw unsupported }
            let metadata = directory.appendingPathComponent(infoName).appendingPathComponent("WHEEL")
            guard let bytes = try metadata.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  bytes <= 64 << 10 else { throw unsupported }
            let lines = try String(contentsOf: metadata, encoding: .utf8).lowercased().split(whereSeparator: \.isNewline)
            guard lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "root-is-purelib: true" }) else {
                throw unsupported
            }
            return Self(directory: directory, entries: roots, bytes: Int64(total))
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    private static func extract(_ entry: Entry, from archive: Archive, to directory: URL) throws {
        let manager = FileManager.default
        var path = entry.path
        if entry.type == .directory && path.last == "/" { path.removeLast() }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count <= 64, !segments.isEmpty, segments.allSatisfy({ safeComponent(String($0)) }),
              entry.type != .symlink else { throw unsupported }
        let destination = directory.appendingPathComponent(path)
        if entry.type == .directory {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            return
        }
        guard segments.count > 1 || path.hasSuffix(".py") || path.hasSuffix(".pyi"),
              !["so", "dylib", "pyd"].contains(destination.pathExtension.lowercased()) else {
            throw unsupported
        }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: destination, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var bytes: UInt64 = 0
        let crc = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard UInt64(chunk.count) <= entry.uncompressedSize - bytes else { throw unsupported }
            try handle.write(contentsOf: chunk)
            bytes += UInt64(chunk.count)
        }
        guard bytes == entry.uncompressedSize, crc == entry.checksum else { throw unsupported }
    }

    private static func safeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") &&
            !value.contains("\\") && !value.contains("\0")
    }

    /// Move within one app container, never overwrite a previous import. Keep
    /// the original package list if a move or the final metadata write fails.
    func move(to destination: URL, commit: () throws -> Void) throws {
        let manager = FileManager.default
        let changes = try entries.map { name -> (URL, URL) in
            guard Self.safeComponent(name) else { throw Self.unsupported }
            let target = destination.appendingPathComponent(name)
            guard !manager.fileExists(atPath: target.path) else {
                throw PythonError.packageInstallFailed("A file or package named \(name) already exists.")
            }
            return (directory.appendingPathComponent(name), target)
        }
        var applied = 0
        do {
            for (source, target) in changes {
                try Task.checkCancellation()
                try manager.moveItem(at: source, to: target)
                applied += 1
            }
            try commit()
        } catch {
            for (source, target) in changes.prefix(applied).reversed() {
                try manager.moveItem(at: target, to: source)
            }
            throw error
        }
    }
}
