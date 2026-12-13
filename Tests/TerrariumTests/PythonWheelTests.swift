import Foundation
import XCTest
@testable import Terrarium

final class PythonWheelTests: XCTestCase {
    private let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private func metadata(
        filename: String = "demo_app-1.0-py3-none-any.whl", type: String = "bdist_wheel",
        host: String = "files.pythonhosted.org", size: Int = 3, yanked: Bool = false,
        sha: String? = nil, project: String = "Demo.App"
    ) throws -> Data {
        let file: [String: Any] = [
            "filename": filename, "url": "https://\(host)/packages/sample/\(filename)",
            "size": size, "digests": ["sha256": sha ?? digest], "yanked": yanked, "packagetype": type
        ]
        return try JSONSerialization.data(withJSONObject: [
            "info": ["name": project, "version": "1.0"], "urls": [file]
        ])
    }

    func testNormalizedProjectNames() throws {
        XCTAssertEqual(try PythonWheel.normalized(" Demo._-App2 "), "demo-app2")
        for value in ["", "hello/world", "test?x", ".", "--sample", "sample.", "📎", "a\nb"] {
            XCTAssertThrowsError(try PythonWheel.normalized(value))
        }
    }

    func testOnlyMatchingPurePythonWheelsAreSelected() throws {
        let item = try PythonWheel.release(named: "demo-app", from: metadata())
        XCTAssertEqual(item.name, "Demo.App")
        XCTAssertEqual(item.fileURL.host, "files.pythonhosted.org")
        XCTAssertNoThrow(try PythonWheel.release(named: "demo-app",
            from: metadata(filename: "demo_app-1.0-py2.py3-none-any.whl")))
        for data in try [
            metadata(filename: "demo_app-1.0.tar.gz", type: "sdist"),
            metadata(filename: "demo_app-1.0-cp313-none-any.whl"),
            metadata(filename: "demo_app-1.0-py3-none-any.whl.exe"),
            metadata(filename: "other-1.0-py3-none-any.whl"),
            metadata(filename: "demo_app-1.1-py3-none-any.whl"),
            metadata(host: "example.org"), metadata(size: -1), metadata(size: 1 << 30),
            metadata(yanked: true), metadata(sha: "invalid"), metadata(project: "other")
        ] {
            XCTAssertThrowsError(try PythonWheel.release(named: "demo-app", from: data))
        }
    }

    func testBothDownloadPathsVerifyHTTPSizeAndDigest() async throws {
        let item = try PythonWheel.release(named: "demo-app", from: metadata())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for (text, code) in [("abc", 200), ("abc", 403), ("abc", 206), ("def", 200), ("ab", 200)] {
            try Data(text.utf8).write(to: file)
            let response = try XCTUnwrap(HTTPURLResponse(url: item.fileURL, statusCode: code,
                                                         httpVersion: "HTTP/1.1", headerFields: nil))
            do {
                try await item.verify(file: file, response: response)
                XCTAssertEqual(text, "abc")
                XCTAssertEqual(code, 200)
            } catch {
                XCTAssertTrue(text != "abc" || code != 200, "\(error)")
            }
        }
    }

    @MainActor
    func testProgressIgnoresLateOrIndeterminateEvents() {
        var lines = [String]()
        let progress = WheelProgress { lines.append($0) }
        progress.report(50, of: -1)
        progress.report(1, of: 100)
        progress.report(3, of: 100)
        progress.report(2, of: 100)
        progress.report(100, of: 100)
        progress.finish()
        progress.report(101, of: 100)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.contains("3%") == true)
        XCTAssertTrue(lines.last?.contains("100%") == true)
    }
}
