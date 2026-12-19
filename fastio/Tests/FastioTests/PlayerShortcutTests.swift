import AppKit
import SwiftUI
import XCTest
@testable import Fastio

final class PlayerShortcutTests: XCTestCase {
    func testProfileReopenKeepsBothSlotsAndIndependentReset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var one = PlaybackSettings(), two = PlaybackSettings()
        try one.playerShortcuts.set("h", at: .init(action: .seekForward, index: 0))
        try one.playerShortcuts.set("Alt+j", at: .init(action: .seekForward, index: 1))
        try two.playerShortcuts.set("Ctrl+Shift+k", at: .init(action: .pause, index: 1))
        let first = root.appendingPathComponent("first.json"), second = root.appendingPathComponent("second.json")
        try JSONEncoder().encode(one).write(to: first)
        try JSONEncoder().encode(two).write(to: second)
        var reopened = try JSONDecoder().decode(PlaybackSettings.self, from: Data(contentsOf: first))
        let other = try JSONDecoder().decode(PlaybackSettings.self, from: Data(contentsOf: second))
        XCTAssertEqual(reopened.playerShortcuts.keys(.seekForward), ["h","Alt+j"])
        XCTAssertEqual(other.playerShortcuts.keys(.seekForward), ["RIGHT",nil])
        XCTAssertTrue(other.playerShortcuts.payload.contains("pause=SPACE|Ctrl+K"))
        try reopened.playerShortcuts.reset(.seekForward)
        XCTAssertEqual(reopened.playerShortcuts.keys(.seekForward), ["RIGHT",nil])
        XCTAssertEqual(other.playerShortcuts.keys(.pause)[1], "Ctrl+Shift+k")
        let legacy = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.playerShortcuts, PlayerShortcuts())
    }

    func testConflictIsExplicitAtomicAndClearingReallyUnbinds() throws {
        var map = PlayerShortcuts()
        let right = PlayerShortcuts.Slot(action: .seekForward, index: 0)
        XCTAssertThrowsError(try map.set("LEFT", at: right)) { error in
            XCTAssertEqual(error as? PlayerShortcuts.EditError, .occupied(.init(action: .seekBack, index: 0)))
        }
        XCTAssertEqual(map, PlayerShortcuts())
        try map.set("LEFT", at: right, replacing: true)
        XCTAssertEqual(map.keys(.seekBack), [nil,nil])
        XCTAssertEqual(map.holder("LEFT"), right)
        let before = map
        XCTAssertThrowsError(try map.reset(.seekBack))
        XCTAssertEqual(map, before)
        try map.reset(.seekBack, replacing: true)
        XCTAssertNil(map.holder("RIGHT"))
        XCTAssertTrue(map.payload.contains("seekForward=\n"))
        XCTAssertEqual(try JSONDecoder().decode(PlayerShortcuts.self, from: Data(#"{"pause":["LEFT",null]}"#.utf8)), PlayerShortcuts())
    }

    func testPersistedShortcutMapDrivesHeadlessMpvAndReset() throws {
        for tool in ["/opt/homebrew/bin/mpv", "/opt/homebrew/bin/ffmpeg", "/usr/bin/python3"] {
            guard FileManager.default.isExecutableFile(atPath: tool) else { throw XCTSkip("Fixture requires local mpv, ffmpeg and Python.") }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = PlaybackSettings()
        try settings.playerShortcuts.set("h", at: .init(action: .seekForward, index: 0))
        try settings.playerShortcuts.set("Ctrl+Shift+j", at: .init(action: .seekForward, index: 1))
        let saved = root.appendingPathComponent("playback.json")
        try JSONEncoder().encode(settings).write(to: saved)
        let restored = try JSONDecoder().decode(PlaybackSettings.self, from: Data(contentsOf: saved))
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [package.appendingPathComponent("scripts/tests/player_shortcuts.py").path, "--swift-maps"]
        process.environment = ["PATH": "/opt/homebrew/bin:/usr/bin:/bin", "HOME": root.path, "TMPDIR": root.path, "LC_ALL": "C"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode([restored.playerShortcuts.payload, PlayerShortcuts().payload]))
        try input.fileHandleForWriting.close()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, log)
        XCTAssertTrue(log.contains("restored RIGHT to 25 s"), log)
    }

    @MainActor func testNativeEditorFitsACompactWindow() async throws {
        let size = NSSize(width: 540, height: 500)
        let host = NSHostingView(rootView: PlayerShortcutsEditor(profileID: nil).frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
        XCTAssertFalse(window.isVisible)
        if let file = ProcessInfo.processInfo.environment["FASTIO_SHORTCUT_RENDER"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: file))
        }
    }

    func testAppKitCommandEditingAndAccessibilityChordsStayReserved() throws {
        func event(_ code: UInt16, _ char: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: char, charactersIgnoringModifiers: char,
                isARepeat: false, keyCode: code))
        }
        XCTAssertNil(PlayerShortcuts.chord(for: try event(13, "w", .command)))
        XCTAssertNil(PlayerShortcuts.chord(for: try event(123, "", .control)))
        XCTAssertNil(PlayerShortcuts.chord(for: try event(49, " ", [.control,.option])))
        XCTAssertNil(PlayerShortcuts.chord(for: try event(48, "\t")))
        XCTAssertEqual(PlayerShortcuts.chord(for: try event(124, "", [.shift])), "Shift+RIGHT")
        XCTAssertEqual(PlayerShortcuts.mpvKey("Ctrl+Shift+j"), "Ctrl+J")
        for key in ["ESC","ENTER","Meta+w","Shift+Ctrl+j","Ctrl+Alt+x","Ctrl+SPACE","WHEEL_UP","a\nquit"] {
            XCTAssertFalse(PlayerShortcuts.valid(key), key)
        }
    }
}
