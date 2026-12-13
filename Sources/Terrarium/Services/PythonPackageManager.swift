//
//  PythonPackageManager.swift
//  Terrarium
//
//  Created by Claude Code on 2026-02-01.
//

import Foundation
import Combine

/// Manages Python package installation and removal.
@MainActor
public final class PythonPackageManager: ObservableObject {

    // MARK: - Published State

    @Published public private(set) var installedPackages: [PythonPackage] = []
    @Published public private(set) var availablePackages: [PythonPackage] = []
    @Published public private(set) var packageStates: [String: PackageInstallState] = [:]
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var lastError: PythonError?

    // MARK: - Properties

    private let configuration: PythonConfiguration
    private let fileManager = FileManager.default
    private let session = URLSession.shared
    private var activeInstalls = Set<String>()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var packagesMetadataURL: URL {
        configuration.baseDirectory.appendingPathComponent("packages.json")
    }

    // MARK: - Initialization

    public init(configuration: PythonConfiguration) {
        self.configuration = configuration
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601

        // Initialize with bundled packages as installed
        installedPackages = BuiltinPackages.bundled

        // Mark bundled packages in state
        for pkg in BuiltinPackages.bundled {
            packageStates[pkg.name.lowercased()] = .bundled
        }

        // Initialize available packages with recommendations
        availablePackages = BuiltinPackages.recommended
    }

    // MARK: - Loading

    /// Load installed packages from disk.
    public func loadInstalledPackages() async {
        isLoading = true
        defer { isLoading = false }

        // Start with bundled packages
        var packages = BuiltinPackages.bundled
        for pkg in packages {
            packageStates[pkg.name.lowercased()] = .bundled
        }

        do {
            // Load user-installed packages
            if fileManager.fileExists(atPath: packagesMetadataURL.path) {
                let data = try Data(contentsOf: packagesMetadataURL)
                let metadata = try decoder.decode(PackagesMetadata.self, from: data)

                // Add user-installed packages (skip if already bundled)
                for pkg in metadata.packages {
                    if !BuiltinPackages.isBundled(pkg.name) {
                        var p = pkg
                        p.isInstalled = true
                        packages.append(p)
                        packageStates[pkg.name.lowercased()] = .installed
                    }
                }
            }

            installedPackages = packages

            // Update available packages with install status
            updateAvailablePackagesStatus()

            lastError = nil
        } catch {
            lastError = PythonError.packageInstallFailed(error.localizedDescription)
            installedPackages = packages // Still show bundled packages
        }
    }

    private func saveInstalledPackages(_ proposed: [PythonPackage]) throws {
        let metadata = PackagesMetadata(packages: proposed.filter { !$0.isBundled }, lastModified: Date())
        let data = try encoder.encode(metadata)
        try data.write(to: packagesMetadataURL, options: .atomic)
        installedPackages = proposed
    }

    private func updateAvailablePackagesStatus() {
        let installedNames = Set(installedPackages.map { $0.name.lowercased() })
        availablePackages = availablePackages.map { pkg in
            var p = pkg
            p.isInstalled = installedNames.contains(pkg.name.lowercased())
            return p
        }
    }

    // MARK: - Installation

    /// Install a Python package.
    ///
    /// - Parameters:
    ///   - packageName: The name of the package (e.g., "requests").
    ///   - onProgress: Optional callback invoked with pip-style progress
    ///     lines as the download progresses. Lines starting with `\r`
    ///     are intended to overwrite the previous line (terminal style).
    public func install(
        packageName: String,
        onProgress: ((String) -> Void)? = nil
    ) async throws {
        let normalizedName = try PythonWheel.normalized(packageName)

        // Check if already installed
        if installedPackages.contains(where: { (try? PythonWheel.normalized($0.name)) == normalizedName }) {
            return
        }

        guard !activeInstalls.contains(normalizedName) else {
            throw PythonError.packageInstallFailed("An installation is already in progress for this package.")
        }
        activeInstalls.insert(normalizedName)
        defer { activeInstalls.remove(normalizedName) }

        // Check if package requires native extensions
        if BuiltinPackages.requiresNativeExtensions(normalizedName) {
            throw PythonError.packageInstallFailed(
                "Package '\(packageName)' requires native extensions and cannot be installed on iOS. " +
                "Only pure-Python packages are supported."
            )
        }

        packageStates[normalizedName] = .installing(progress: 0)

        do {
            // Fetch package info from PyPI
            let packageInfo = try await fetchPackageInfo(name: normalizedName)
            packageStates[normalizedName] = .installing(progress: 0.2)

            // Download the package (with byte-level progress)
            let downloadedURL = try await downloadPackage(info: packageInfo, onProgress: onProgress)
            defer { try? fileManager.removeItem(at: downloadedURL) }
            packageStates[normalizedName] = .installing(progress: 0.6)

            let contents = try await WheelContents.stage(file: downloadedURL,
                                                         under: configuration.tempDirectory,
                                                         infoName: packageInfo.infoName)
            defer { try? fileManager.removeItem(at: contents.directory) }
            packageStates[normalizedName] = .installing(progress: 0.9)

            let package = PythonPackage(
                name: packageInfo.name, version: packageInfo.version,
                description: packageInfo.description, isInstalled: true, isPurePython: true,
                installedAt: Date(), dependencies: packageInfo.dependencies
            )
            try commit(package, files: contents)
            packageStates[normalizedName] = .installed

        } catch {
            packageStates[normalizedName] = .failed(error.localizedDescription)
            throw PythonError.packageInstallFailed(error.localizedDescription)
        }
    }

    func commit(_ package: PythonPackage, files: WheelContents) throws {
        var recorded = package
        recorded.sizeBytes = files.bytes
        recorded.installedEntries = files.entries
        try files.move(to: configuration.sitePackagesDirectory) {
            try saveInstalledPackages(installedPackages + [recorded])
        }
        updateAvailablePackagesStatus()
    }

    /// Uninstall the files we recorded. Legacy metadata had no receipt, so
    /// retain the original directory-only behavior for those packages.
    public func uninstall(packageName: String) async throws {
        let normalizedName = try PythonWheel.normalized(packageName)
        guard let index = installedPackages.firstIndex(where: {
            (try? PythonWheel.normalized($0.name)) == normalizedName
        }) else { throw PythonError.packageNotFound(packageName) }
        let package = installedPackages[index]
        guard !package.isBundled, !BuiltinPackages.isBundled(package.name) else {
            throw PythonError.packageUninstallFailed(
                "'\(packageName)' is a bundled package and cannot be uninstalled."
            )
        }
        packageStates[normalizedName] = .uninstalling
        let directory = configuration.sitePackagesDirectory
        let staging = configuration.tempDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            var next = installedPackages
            next.remove(at: index)
            let names = (package.installedEntries ?? [package.name.lowercased()]).filter {
                fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
            let files = WheelContents(directory: directory, entries: names, bytes: 0)
            try files.move(to: staging) { try saveInstalledPackages(next) }
            try? fileManager.removeItem(at: staging)
            updateAvailablePackagesStatus()
            packageStates[normalizedName] = .notInstalled
        } catch {
            // Never delete a nonempty recovery directory after a failed rollback.
            if (try? fileManager.contentsOfDirectory(atPath: staging.path).isEmpty) == true {
                try? fileManager.removeItem(at: staging)
            }
            packageStates[normalizedName] = .failed(error.localizedDescription)
            throw PythonError.packageUninstallFailed(error.localizedDescription)
        }
    }

    // MARK: - PyPI Integration

    private func fetchPackageInfo(name: String) async throws -> PythonWheel {
        let normalized = try PythonWheel.normalized(name)
        let url = URL(string: "https://pypi.org/pypi/")!
            .appendingPathComponent(normalized).appendingPathComponent("json")
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PythonError.packageNotFound(normalized)
        }
        return try PythonWheel.release(named: normalized, from: data)
    }

    private func downloadPackage(
        info: PythonWheel, onProgress: ((String) -> Void)? = nil
    ) async throws -> URL {
        let reporter = WheelProgress(onProgress)
        defer { reporter.finish() }
        onProgress?("  Downloading \(info.fileURL.lastPathComponent)\n     \(WheelProgress.progressBar(fraction: 0))   0%")
        let (file, response) = try await session.download(from: info.fileURL, delegate: reporter)
        do {
            try await info.verify(file: file, response: response)
            try Task.checkCancellation()
            reporter.report(info.byteCount, of: info.byteCount)
            return file
        } catch {
            try? fileManager.removeItem(at: file)
            throw error
        }
    }

    // MARK: - Search

    /// Search for packages on PyPI.
    public func searchPackages(query: String) async throws -> [PythonPackage] {
        // PyPI doesn't have a simple search API, so we'll return filtered recommendations
        // In a real implementation, you might use a different approach

        let lowercasedQuery = query.lowercased()
        let filtered = availablePackages.filter {
            $0.name.lowercased().contains(lowercasedQuery) ||
            ($0.description?.lowercased().contains(lowercasedQuery) ?? false)
        }

        return filtered
    }
}

private struct PackagesMetadata: Codable {
    var packages: [PythonPackage]
    var lastModified: Date
}
