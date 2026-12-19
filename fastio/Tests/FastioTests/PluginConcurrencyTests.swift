import XCTest
@testable import Fastio

@MainActor
final class PluginConcurrencyTests: XCTestCase {
    func testPluginSlotsNeverRunMoreThanTheCap() async {
        XCTAssertEqual(PluginStreamSources.maxConcurrentPlugins, 2)
        let slots = PluginSlots(limit: PluginStreamSources.maxConcurrentPlugins)
        let probe = PeakProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await slots.acquire()
                    await probe.enter()
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    await probe.leave()
                    await slots.release()
                }
            }
        }

        let peak = await probe.peak
        let busy = await probe.busy
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(busy, 0)
    }
}

private actor PeakProbe {
    private(set) var peak = 0
    private(set) var busy = 0

    func enter() {
        busy += 1
        peak = max(peak, busy)
    }

    func leave() { busy -= 1 }
}
