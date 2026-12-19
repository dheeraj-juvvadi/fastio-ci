import Testing
@testable import Fastio

struct StatsViewportTests {
    @Test func layoutChangesOnlyAtTheExistingRecapBreakpoints() {
        let compact = StatsViewport(width: 959.5)
        #expect(!compact.inlineTasteLinks)
        #expect(compact.totalSize == 72)
        #expect(compact.trailingInset == 32)

        let inline = StatsViewport(width: 960)
        #expect(inline.inlineTasteLinks)
        #expect(inline.totalSize == 72)
        #expect(inline.trailingInset == 32)
        #expect(StatsViewport(width: 999.5) == inline)

        let large = StatsViewport(width: 1000)
        #expect(large.inlineTasteLinks)
        #expect(large.totalSize == 96)
        #expect(large.trailingInset == 32)
        #expect(StatsViewport(width: 1203.5) == large)

        let wide = StatsViewport(width: 1204)
        #expect(wide.inlineTasteLinks)
        #expect(wide.totalSize == 96)
        #expect(wide.trailingInset == 48)
        #expect(StatsViewport(width: 1364) == wide)
    }
}
