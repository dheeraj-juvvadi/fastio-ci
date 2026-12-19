import Foundation
import Testing
@testable import Fastio

struct EmbeddedPlaybackLifetimeTests {
    @Test func retirementIsFinalAndIsolatedToOneRenderer() {
        let outgoing = EmbeddedPlaybackLifetime()
        let incoming = EmbeddedPlaybackLifetime()
        #expect(outgoing.isIdle)
        #expect(!outgoing.retire())
        outgoing.start()
        incoming.start()
        #expect(outgoing.isRunning)
        #expect(outgoing.retire())
        outgoing.start()
        #expect(!outgoing.isRunning)
        #expect(!outgoing.isIdle)
        #expect(incoming.isRunning)
        #expect(!outgoing.retire())
    }

    @Test func overlappingShutdownRequestsHaveASingleOwner() async {
        let lifetime = EmbeddedPlaybackLifetime()
        lifetime.start()
        let owners = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<64 { group.addTask { lifetime.retire() } }
            var count = 0
            for await retired in group where retired { count += 1 }
            return count
        }
        #expect(owners == 1)
        #expect(!lifetime.isRunning)
    }
}
