import AppKit
import XCTest
@testable import Fastio

@MainActor
final class SubtitleDropTests: XCTestCase {
    func testOnlyOneReadableSubtitleIsAccepted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drop(_ files: [URL]) -> URL? {
            board.clearContents()
            board.writeObjects(files.map { $0 as NSURL })
            return EmbeddedPlayerView.subtitleFile(from: board)
        }
        let caption = root.appendingPathComponent("my captions.SRT")
        let movie = root.appendingPathComponent("movie.mp4")
        try Data().write(to: caption)
        try Data().write(to: movie)
        XCTAssertEqual(drop([caption])?.path, caption.path)
        XCTAssertNil(drop([movie]))
        XCTAssertNil(drop([caption, movie]))
        XCTAssertNil(drop([root.appendingPathComponent("missing.vtt")]))
    }
}
