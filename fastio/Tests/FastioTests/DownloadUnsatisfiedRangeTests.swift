import XCTest
@testable import Fastio

final class DownloadUnsatisfiedRangeTests: XCTestCase {
    func testUnsatisfiedByteRangeReportsRepresentationLength() {
        XCTAssertEqual(DownloadStream.unsatisfiedRangeLength("bytes */4"), 4)
        XCTAssertEqual(DownloadStream.unsatisfiedRangeLength(" Bytes */41 "), 41)
    }

    func testMalformed416CannotSupplyACompletionLength() {
        for header in [nil, "4", "garbage/4", "items */4", "bytes 0-3/4", "bytes *//4",
                       "bytes */", "bytes */+4", "bytes */-4", "bytes */9223372036854775808"] {
            XCTAssertNil(DownloadStream.unsatisfiedRangeLength(header), "Unexpected length for \(String(describing: header))")
        }
    }
}
