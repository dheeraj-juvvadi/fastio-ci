import XCTest
@testable import Fastio

final class SubtitleWebVTTCommentTimingTests: XCTestCase {
    func testCommentedOutCueDoesNotContributeAnAlignmentAnchor() throws {
        let vtt = """
        WEBVTT

        NOTE old timing
        00:01.000 --> 00:02.000
        Removed caption

        00:05.000 --> 00:06.000
        NOTE this line is caption text

        00:08.000 --> 00:09.000
        Next caption
        """
        XCTAssertEqual(try SubtitleCueParser.starts(in: Data(vtt.utf8)), [5, 8])
    }
}
