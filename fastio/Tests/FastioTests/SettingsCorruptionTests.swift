import XCTest
@testable import Fastio

final class SettingsCorruptionTests: XCTestCase {
    private var directory: URL!
    private let profileID = UUID()
    private var key: String { profileID.uuidString }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() async throws {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func addon() -> InstalledAddon {
        InstalledAddon(name: "A", manifestURL: "https://a/manifest.json")
    }

    private func baseObject() throws -> [String: Any] {
        var data = ProfileData(
            addons: [addon()],
            debrid: DebridSettings(
                enabled: true, providerID: "torbox", torboxAPIKey: "key",
                useCachedStreams: true, extraKeys: [:], cloudLibraryEnabled: false,
                instantPlaybackLimit: 0, maxResults: 5
            ),
            playback: PlaybackSettings()
        )
        data.playback.bufferingProfile = .high
        let app = AppData(
            profiles: [Profile(id: profileID, name: "P")],
            activeProfileID: profileID,
            perProfile: [key: data]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let raw = try encoder.encode(app)
        return try JSONSerialization.jsonObject(with: raw) as! [String: Any]
    }

    private func write(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: StoreLocation.settingsFile)
    }

    private func corruptProfile(_ field: String, value: Any) throws {
        var root = try baseObject()
        var perProfile = root["perProfile"] as! [String: Any]
        var profile = perProfile[key] as! [String: Any]
        profile[field] = value
        perProfile[key] = profile
        root["perProfile"] = perProfile
        try write(root)
    }

    private func profile(_ data: AppData) -> ProfileData? {
        data.perProfile[key] ?? data.perProfile[key.lowercased()]
    }

    func testAddonsCorruptKeepsDebridAndPlayback() throws {
        try corruptProfile("addons", value: "not-an-array")
        let loaded = Settings.loadFromDisk()
        XCTAssertEqual(profile(loaded)?.addons, [])
        XCTAssertEqual(profile(loaded)?.debrid.torboxAPIKey, "key")
        XCTAssertEqual(profile(loaded)?.playback.bufferingProfile, .high)
        XCTAssertEqual(loaded.profiles.first?.id, profileID)
    }

    func testDebridCorruptKeepsAddonsAndPlayback() throws {
        try corruptProfile("debrid", value: 7)
        let loaded = Settings.loadFromDisk()
        XCTAssertEqual(profile(loaded)?.debrid.torboxAPIKey, "")
        XCTAssertEqual(profile(loaded)?.addons.first?.manifestURL, "https://a/manifest.json")
        XCTAssertEqual(profile(loaded)?.playback.bufferingProfile, .high)
    }

    func testPlaybackCorruptKeepsAddonsAndDebrid() throws {
        try corruptProfile("playback", value: ["bufferingProfile": 12])
        let loaded = Settings.loadFromDisk()
        XCTAssertEqual(profile(loaded)?.playback.bufferingProfile, PlaybackSettings().bufferingProfile)
        XCTAssertEqual(profile(loaded)?.addons.count, 1)
        XCTAssertEqual(profile(loaded)?.debrid.torboxAPIKey, "key")
    }

    func testProfilesCorruptKeepsPerProfileDomains() throws {
        var root = try baseObject()
        root["profiles"] = "not-an-array"
        try write(root)
        let loaded = Settings.loadFromDisk()
        XCTAssertEqual(loaded.profiles, [])
        XCTAssertEqual(profile(loaded)?.addons.count, 1)
        XCTAssertEqual(profile(loaded)?.debrid.torboxAPIKey, "key")
    }

    func testUnknownKeysAreIgnored() throws {
        var root = try baseObject()
        root["futureFlag"] = ["x": 1]
        var perProfile = root["perProfile"] as! [String: Any]
        var profileDict = perProfile[key] as! [String: Any]
        profileDict["futureDomain"] = [1, 2, 3]
        perProfile[key] = profileDict
        root["perProfile"] = perProfile
        try write(root)
        let loaded = Settings.loadFromDisk()
        XCTAssertEqual(loaded.profiles.first?.id, profileID)
        XCTAssertEqual(profile(loaded)?.addons.count, 1)
    }

    func testTruncatedAndEmptyFilesArePreservedNotOverwritten() throws {
        for raw in ["{\"profiles\": [", ""] {
            try Data(raw.utf8).write(to: StoreLocation.settingsFile)
            let loaded = Settings.loadFromDisk()
            XCTAssertTrue(loaded.profiles.isEmpty)
            XCTAssertTrue(loaded.perProfile.isEmpty)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: StoreLocation.settingsFile.path),
                "corrupt settings.json must not remain in place to be overwritten"
            )
            let backups = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasPrefix("settings.json.corrupt-") }
            XCTAssertEqual(backups.count, 1, "the raw bytes must be preserved")
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(backups[0])), Data(raw.utf8))
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(backups[0])
            )
        }
    }
}
