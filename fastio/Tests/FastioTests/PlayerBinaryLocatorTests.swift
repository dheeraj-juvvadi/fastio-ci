import XCTest
@testable import Fastio

final class PlayerBinaryLocatorTests: XCTestCase {
    func testBundledHelperWinsOverLegacyInstallerPinButExplicitOverridesSurvive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled-nvp")
        let pinned = root.appendingPathComponent("nvp")
        for url in [bundled, pinned] {
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let override = root.appendingPathComponent("player_path")
        try pinned.path.write(to: override, atomically: true, encoding: .utf8)
        XCTAssertEqual(PlayerBinaryLocator.resolve(environment: [:], support: root, bundled: bundled), bundled.path)
        XCTAssertEqual(PlayerBinaryLocator.resolve(environment: ["FASTIO_NVP_EXECUTABLE": pinned.path], support: root, bundled: bundled), pinned.path)
        try "/explicit/custom/nvp".write(to: override, atomically: true, encoding: .utf8)
        XCTAssertEqual(PlayerBinaryLocator.resolve(environment: [:], support: root, bundled: bundled), "/explicit/custom/nvp")
        try FileManager.default.removeItem(at: override)
        try FileManager.default.removeItem(at: bundled)
        XCTAssertEqual(PlayerBinaryLocator.resolve(environment: [:], support: root, bundled: bundled), pinned.path)
    }

    func testDiagnosticsDiscardSecretsAndUnknownEvents() {
        XCTAssertEqual(DaemonDiagnostic.safeLine("nvp: origin offset=0 status=206 ttfb_ms=12.1 url=https://secret/token"), "origin offset=0 status=206 ttfb_ms=12.1")
        XCTAssertNil(DaemonDiagnostic.safeLine("nvp: error https://secret/token"))
        XCTAssertEqual(DaemonDiagnostic.safeLine("nvp: origin_down reason=https://secret/token"), "origin_down")
    }
}
