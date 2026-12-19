import Testing
@testable import Fastio

struct GalleryTrackTests {
    @Test func exactlyOneCoverAndBothNeighboursAtEveryStop() {
        for count in 3...7 {
            for cursor in (-3 * count)...(3 * count) {
                let poses = (0..<count).map { GalleryTrack.pose(offset: Double($0 - cursor), count: count) }
                let selected = GalleryTrack.index(cursor, count: count)
                #expect(poses[selected].x == 0)
                #expect(poses[selected].opacity == 1)
                #expect(poses.filter { $0.x == 0 }.count == 1)
                #expect(poses.contains { $0.x < 0 && $0.opacity > 0 })
                #expect(poses.contains { $0.x > 0 && $0.opacity > 0 })
                #expect(Set(poses.map(\.x)).count == count)
            }
        }
    }

    @Test func oppositeCoverDisappearsBeforeChangingSides() {
        for count in 3...7 {
            let half = Double(count) / 2
            let before = GalleryTrack.pose(offset: half - 0.001, count: count)
            let after = GalleryTrack.pose(offset: half + 0.001, count: count)
            #expect(before.opacity < 0.003 && after.opacity < 0.003)
            #expect(before.x > 0 && after.x < 0)
            #expect(GalleryTrack.pose(offset: half, count: count).opacity == 0)
            #expect(GalleryTrack.pose(offset: 1, count: count, reduceMotion: true).turn == 0)
        }
    }

    @Test func stepCanWrapWithoutDuplicatingAShortList() {
        #expect(GalleryTrack.target(from: 0, by: -1, count: 1) == 0)
        #expect(GalleryTrack.target(from: 0, by: -1, count: 2) == 0)
        #expect(GalleryTrack.target(from: 1, by: 1, count: 2) == 1)
        #expect(GalleryTrack.index(GalleryTrack.target(from: 0, by: -1, count: 6), count: 6) == 5)
        #expect(GalleryTrack.index(GalleryTrack.target(from: 5, by: 1, count: 6), count: 6) == 0)
    }

    @Test func releaseDistinguishesSmallMovementsAndFlicks() {
        #expect(GalleryTrack.release(translation: 12, predicted: 23, pitch: 220) == 0)
        #expect(GalleryTrack.release(translation: 20, predicted: 220, pitch: 220) == -1)
        #expect(GalleryTrack.release(translation: -70, predicted: -70, pitch: 220) == 1)
        #expect(GalleryTrack.release(translation: -420, predicted: -430, pitch: 220) == 2)
        #expect(GalleryTrack.release(translation: .nan, predicted: 120, pitch: 220) == 0)
    }
}
