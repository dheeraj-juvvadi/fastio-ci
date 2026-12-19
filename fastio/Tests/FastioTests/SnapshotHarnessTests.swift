import XCTest
@testable import Fastio

final class SnapshotHarnessTests: XCTestCase {
    func testSelectionPreservesOrderAndRemovesDuplicates() throws {
        let config = try SnapshotHarness.Configuration(arguments: [
            "fastio", "--fastio-snapshots", "/tmp/fastio captures",
            "--fastio-snapshot-only", "profiles, account,profiles,pin-entry"
        ])
        XCTAssertEqual(config.directory.path, "/tmp/fastio captures")
        XCTAssertEqual(config.names, ["profiles", "account", "pin-entry"])
    }

    func testSnapshotSizes() throws {
        let base = ["fastio", "--fastio-snapshots", "/tmp/fastio-captures"]
        XCTAssertEqual(try SnapshotHarness.Configuration(arguments: base).size.width, 1440)
        let small = try SnapshotHarness.Configuration(arguments: base + ["--fastio-snapshot-size", "1024x680"])
        XCTAssertEqual(small.size.width, 1024)
        XCTAssertEqual(small.size.height, 680)
        for invalid in ["", "1023x680", "1024x679", "1921x900", "1440x1201", "nanx900", "1440x900x2"] {
            XCTAssertThrowsError(try SnapshotHarness.Configuration(arguments: base + ["--fastio-snapshot-size", invalid]))
        }
        XCTAssertThrowsError(try SnapshotHarness.Configuration(arguments: base + ["--fastio-snapshot-size"]))
    }

    func testRejectsMissingOutputDirectory() {
        for arguments in [
            ["fastio"],
            ["fastio", "--fastio-snapshots"],
            ["fastio", "--fastio-snapshots", ""],
            ["fastio", "--fastio-snapshots", "--fastio-snapshot-only", "home"]
        ] {
            XCTAssertThrowsError(try SnapshotHarness.Configuration(arguments: arguments))
        }
    }

    func testRejectsUnknownEmptyAndPathTraversalScreenNames() {
        for selection in ["", "home,", "home,,profiles", "unknown", "../account", "/tmp/account"] {
            XCTAssertThrowsError(try SnapshotHarness.Configuration(arguments: [
                "fastio", "--fastio-snapshots", "/tmp/fastio-captures",
                "--fastio-snapshot-only", selection
            ]))
        }
    }

    func testRejectsMissingSelectionValue() {
        XCTAssertThrowsError(try SnapshotHarness.Configuration(arguments: [
            "fastio", "--fastio-snapshots", "/tmp/fastio-captures", "--fastio-snapshot-only"
        ]))
    }
}
