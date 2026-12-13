import Foundation
import XCTest
import ZIPFoundation
@testable import Terrarium

final class WheelInstallTests: XCTestCase {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var config: PythonConfiguration { PythonConfiguration(baseDirectory: base) }

    override func setUpWithError() throws { try config.ensureDirectoriesExist() }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    private func fixture(pure: Bool = true) throws -> URL {
        let contents = base.appendingPathComponent("fixture")
        let info = contents.appendingPathComponent("demo_kit-1.0.dist-info")
        try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
        try Data("Wheel-Version: 1.0\nRoot-Is-Purelib: \(pure)\n".utf8).write(to: info.appendingPathComponent("WHEEL"))
        try Data("# demo".utf8).write(to: contents.appendingPathComponent("demo.py"))
        let url = base.appendingPathComponent("sample.whl")
        try FileManager.default.zipItem(at: contents, to: url, shouldKeepParent: false)
        return url
    }

    func testStagingRequiresPurelibMetadata() async throws {
        let url = try fixture(pure: false)
        do {
            _ = try await WheelContents.stage(file: url, under: config.tempDirectory, infoName: "demo_kit-1.0.dist-info")
            XCTFail("Expected purelib check")
        } catch {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: config.tempDirectory.path).isEmpty)
        }
    }

    func testInstallPreservesExistingFilesAndReversesFailedMetadataWrite() async throws {
        let contents = try await WheelContents.stage(file: fixture(), under: config.tempDirectory,
                                                     infoName: "demo_kit-1.0.dist-info")
        let target = config.sitePackagesDirectory
        let occupied = target.appendingPathComponent("demo.py")
        try Data("user file".utf8).write(to: occupied)
        XCTAssertThrowsError(try contents.move(to: target) { XCTFail("No commit on conflict") })
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "user file")
        try FileManager.default.removeItem(at: occupied)
        XCTAssertThrowsError(try contents.move(to: target) { throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        try contents.move(to: target) {}
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "# demo")
        XCTAssertEqual(contents.entries, ["demo.py", "demo_kit-1.0.dist-info"])
    }

    @MainActor
    func testUninstallUsesActualWheelFilesAfterReload() async throws {
        let contents = try await WheelContents.stage(file: fixture(), under: config.tempDirectory,
                                                     infoName: "demo_kit-1.0.dist-info")
        let manager = PythonPackageManager(configuration: config)
        let package = PythonPackage(name: "demo-kit", version: "1.0", isInstalled: true)
        try manager.commit(package, files: contents)
        let next = PythonPackageManager(configuration: config)
        await next.loadInstalledPackages()
        let unrelated = config.sitePackagesDirectory.appendingPathComponent("keep.py")
        try Data().write(to: unrelated)
        try await next.uninstall(packageName: "Demo_Kit")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: config.sitePackagesDirectory.path), ["keep.py"])
        await manager.loadInstalledPackages()
        XCTAssertFalse(manager.installedPackages.contains { $0.name == "demo-kit" })
    }

    /// Explicit network smoke test. Downloads a public wheel into this run's
    /// temporary directory without importing or executing its contents.
    @MainActor
    func testRealWheelWithProgressAndNoExecution() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TERRARIUM_LIVE_WHEEL"] == "1")
        let manager = PythonPackageManager(configuration: config)
        var lines = [String]()
        try await manager.install(packageName: "more-itertools") { lines.append($0) }
        let root = config.sitePackagesDirectory.appendingPathComponent("more_itertools")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("__init__.py").path))
        XCTAssertTrue(lines.last?.contains("100%") == true)
        try await manager.uninstall(packageName: "more-itertools")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: config.sitePackagesDirectory.path).isEmpty)
    }
}
