import Foundation
import Testing
@testable import Fastio

struct DownloadRowSampleTests {
    @Test func progressFollowsOnlyTheActiveTransfer() {
        var item = DownloadItem(title: "Test", fileName: "clip.mp4", bytesReceived: 17, bytesTotal: 34, state: .downloading)
        let first = DownloadRowSample(item: item, activeID: item.id, speed: 500)
        #expect(first.rate == 500)
        #expect(first.progress == 0.5)
        #expect(!first.advances(from: nil))
        #expect(!first.advances(from: first))
        item.bytesReceived += 1
        let second = DownloadRowSample(item: item, activeID: item.id, speed: 750)
        #expect(second.advances(from: first))
        #expect(!first.advances(from: second))
        #expect(DownloadRowSample(item: item, activeID: UUID(), speed: 750).rate == 0)
        item.state = .completed
        let complete = DownloadRowSample(item: item, activeID: item.id, speed: 750)
        #expect(complete.rate == 0)
        #expect(!complete.advances(from: second))
    }

    @Test func unknownLengthAndInvalidRateDoNotAnimate() {
        let item = DownloadItem(title: "Test", fileName: "clip.mp4", bytesReceived: 30, state: .downloading)
        let sample = DownloadRowSample(item: item, activeID: item.id, speed: .infinity)
        #expect(sample.received == 30)
        #expect(sample.progress == 0)
        #expect(sample.rate == 0)
        #expect(!sample.advances(from: nil))
    }
}
