import CryptoKit
import Foundation

/// Selected from the current PyPI release, never from a build script or a
/// platform-specific distribution. Verification happens before ZIP parsing.
struct PythonWheel: Sendable {
    let name: String
    let version: String
    let description: String?
    let dependencies: [String]
    let fileURL: URL
    let infoName: String
    let byteCount: Int64
    private let sha256: String
    static let maximumSize: Int64 = 128 << 20

    private struct Release: Decodable {
        struct Info: Decodable {
            let name: String
            let version: String
            let summary: String?
            let requires_dist: [String]?
        }
        struct File: Decodable {
            let filename: String
            let url: String
            let packagetype: String
            let size: Int64?
            let digests: [String: String]?
            let yanked: Bool?
        }
        let info: Info
        let urls: [File]
    }

    /// Use the same canonical name in the index URL and for duplicate checks.
    static func normalized(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard name.utf8.count <= 200, name.range(
            of: #"\A[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9])?\z"#,
            options: .regularExpression
        ) != nil else {
            throw PythonError.packageInstallFailed("Enter a valid Python project name.")
        }
        return name.lowercased().replacingOccurrences(of: "[-_.]+", with: "-", options: .regularExpression)
    }

    static func release(named name: String, from data: Data) throws -> Self {
        let project = try normalized(name)
        let release = try JSONDecoder().decode(Release.self, from: data)
        let info = release.info
        guard try normalized(info.name) == project else {
            throw PythonError.packageInstallFailed("PyPI returned a different project.")
        }
        for file in release.urls where file.packagetype == "bdist_wheel" && file.yanked != true {
            let parts = file.filename.split(separator: "-", omittingEmptySubsequences: false)
            guard (5...6).contains(parts.count),
                  (try? normalized(String(parts[0]))) == project,
                  parts[1] == info.version[...],
                  parts[parts.count - 3].split(separator: ".").contains("py3"),
                  parts.suffix(2).elementsEqual(["none", "any.whl"]),
                  let size = file.size, (1...maximumSize).contains(size),
                  let hash = file.digests?["sha256"], hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit),
                  let url = URL(string: file.url), url.scheme == "https", url.host == "files.pythonhosted.org",
                  url.port == nil || url.port == 443, url.user == nil, url.password == nil,
                  url.lastPathComponent == file.filename else { continue }
            let dependencies = (info.requires_dist ?? []).compactMap { requirement -> String? in
                let token = requirement.prefix { $0.isLetter || $0.isNumber || "._-".contains($0) }
                return token.isEmpty ? nil : String(token)
            }
            return Self(name: info.name, version: info.version, description: info.summary, dependencies: dependencies,
                        fileURL: url, infoName: parts.prefix(2).joined(separator: "-") + ".dist-info",
                        byteCount: size, sha256: hash.lowercased())
        }
        throw PythonError.packageInstallFailed(
            "No compatible pure Python 3 wheel for \(project). Native wheels and source builds are unsupported."
        )
    }

    func verify(file: URL, response: URLResponse) async throws {
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https", response.url?.host == fileURL.host,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(size) == byteCount else {
            throw PythonError.packageInstallFailed("The package download failed or is incomplete.")
        }
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var hasher = SHA256()
        while let bytes = try stream.read(upToCount: 256 << 10), !bytes.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: bytes)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else {
            throw PythonError.packageInstallFailed("The download does not match PyPI’s SHA-256 digest.")
        }
    }
}

/// Keep mutable progress and its UI callback on the main actor. The structured
/// download retains this delegate and cancels the transfer with its Swift task.
@MainActor
final class WheelProgress: NSObject, URLSessionDownloadDelegate {
    private var callback: ((String) -> Void)?
    private var lastFraction = 0.0

    init(_ callback: ((String) -> Void)?) { self.callback = callback }

    func finish() { callback = nil }

    func report(_ written: Int64, of total: Int64) {
        guard let callback, written >= 0, total > 0 else { return }
        let fraction = min(1.0, Double(written) / Double(total))
        guard fraction > lastFraction, fraction - lastFraction >= 0.02 || fraction == 1 else { return }
        lastFraction = fraction
        let bar = Self.progressBar(fraction: fraction)
        let percent = String(format: "%3d", Int(fraction * 100))
        callback("\r     \(bar) \(percent)%  \(Self.humanBytes(written))/\(Self.humanBytes(total))")
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten written: Int64,
                                totalBytesExpectedToWrite total: Int64) {
        guard total <= PythonWheel.maximumSize, written <= PythonWheel.maximumSize else {
            downloadTask.cancel()
            return
        }
        Task { @MainActor [weak self] in self?.report(written, of: total) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The async download API hands ownership of the temporary URL to its caller.
    }
    /// Render a pip-style heavy/light horizontal-rule progress bar.
    static func progressBar(fraction: Double, width: Int = 32) -> String {
        let clamped = max(0.0, min(1.0, fraction))
        let filled = Int((Double(width) * clamped).rounded())
        let empty = max(0, width - filled)
        return String(repeating: "━", count: filled) + String(repeating: "╺", count: empty)
    }

    /// "62.0 KB" / "18.0 MB" style. Matches what pip prints.
    private static func humanBytes(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b >= 1_000_000 { return String(format: "%.1f MB", b / 1_000_000) }
        if b >= 1_000     { return String(format: "%.1f KB", b / 1_000) }
        return "\(bytes) B"
    }
}
