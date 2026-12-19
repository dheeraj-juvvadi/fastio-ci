import CReleaseUpdater
import XCTest
@testable import Fastio

final class SignedReleaseInstallerTests: XCTestCase {
    // RFC 8032 public verification point. No publisher identity or private key.
    private var keys: [String: Any] {
        ["CFBundleIdentifier":"com.fastio.app", "FastioPublisherTeamID":"A123456789",
         "SUPublicEDKey":"11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
         "SUFeedURL":"https://updates.invalid/appcast.xml", "SUVerifyUpdateBeforeExtraction":true,
         "SURequireSignedFeed":true, "SUSignedFeedFailureExpirationInterval":0]
    }

    func testMatchingPublisherConfigurationAndChannels() {
        let config = SignedReleaseInstaller.configuration(keys) { $0 == "A123456789" }
        XCTAssertEqual(config?.team, "A123456789")
        XCTAssertTrue(UpdateAudience.stable.sparkleChannels.isEmpty)
        XCTAssertEqual(UpdateAudience.beta.sparkleChannels, ["beta"])
        XCTAssertEqual(UpdateAudience.all.sparkleChannels, ["beta","nightly"])
    }

    func testManualBuildAndBadConfigurationsCannotInstall() {
        XCTAssertNil(SignedReleaseInstaller.configuration(keys) { _ in false })
        XCTAssertFalse(FastioHasPublisherSignature("INVALID!"))
        for (key,value): (String,Any) in [("CFBundleIdentifier","com.other.app"),
            ("SUPublicEDKey","not-a-public-key"), ("SUFeedURL","http://bad.invalid/feed"),
            ("FastioPublisherTeamID","BAD\" OR true"), ("SURequireSignedFeed",false),
            ("SUVerifyUpdateBeforeExtraction",false), ("SUSignedFeedFailureExpirationInterval",1)] {
            var changed = keys
            changed[key] = value
            XCTAssertNil(SignedReleaseInstaller.configuration(changed) { _ in true }, key)
        }
    }
}
