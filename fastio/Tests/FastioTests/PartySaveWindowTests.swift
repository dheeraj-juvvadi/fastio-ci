import Testing
@testable import Fastio

struct PartySaveWindowTests {
    @Test func slowReplyConsumesTheWindowWithoutLosingNewActions() {
        var window = PartySaveWindow()
        let start = ContinuousClock.now
        window.request(at: start)
        window.request(at: start + .seconds(1))
        #expect(window.deadline == start + .milliseconds(1_500))
        let sent = start + .seconds(2)
        window.sending(at: sent)
        #expect(window.deadline == nil)
        window.request(at: sent + .milliseconds(100))
        window.request(at: sent + .seconds(2))
        window.finished()
        #expect(window.deadline == sent + .milliseconds(1_500))
        window.sending(at: sent + .seconds(3))
        window.finished()
        #expect(window.deadline == nil)
    }

    @Test func separateBurstsGetAFreshWindow() {
        var window = PartySaveWindow()
        let start = ContinuousClock.now
        window.request(at: start)
        window.sending(at: start + .seconds(2))
        window.finished()
        window.request(at: start + .seconds(10))
        #expect(window.deadline == start + .milliseconds(11_500))
    }
}
