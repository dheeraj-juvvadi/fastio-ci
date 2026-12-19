import XCTest
@testable import Fastio

/// Pure bookkeeping tests for libmpv's render context lifetime. No GL call is
/// made: pointers are opaque tokens and all work is injected closures.
final class RenderContextGateTests: XCTestCase {
    private let cgl = 0x100
    private let context = OpaquePointer(bitPattern: 0x200)!

    private final class Counts {
        var creates = 0
        var frees = 0
        var renders = 0
    }

    private func makeGate(_ counts: Counts) -> RenderContextGate<Int> {
        RenderContextGate<Int>(
            create: { _ in
                counts.creates += 1
                return self.context
            },
            free: { _, _ in counts.frees += 1 },
            render: { _, _, _ in counts.renders += 1 }
        )
    }

    func testDrawBeforeAttachDoesNothing() {
        let counts = Counts()
        makeGate(counts).draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 0)
        XCTAssertEqual(counts.renders, 0)
    }

    func testFirstDrawCreatesAndRendersExactlyOnce() {
        let counts = Counts()
        let gate = makeGate(counts)
        gate.attach()
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.renders, 1)
        XCTAssertEqual(counts.frees, 0)
    }

    func testSecondDrawReusesTheContext() {
        let counts = Counts()
        let gate = makeGate(counts)
        gate.attach()
        gate.draw(cgl: cgl, width: 10, height: 10)
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.renders, 2)
    }

    func testStopFreesOnceAfterAContextExists() {
        let counts = Counts()
        let gate = makeGate(counts)
        gate.attach()
        gate.draw(cgl: cgl, width: 10, height: 10)
        gate.stop()
        XCTAssertEqual(counts.frees, 1)
        gate.stop()
        XCTAssertEqual(counts.frees, 1)
    }

    func testStopWithoutADrawFreesNothing() {
        let counts = Counts()
        let gate = makeGate(counts)
        gate.attach()
        gate.stop()
        XCTAssertEqual(counts.creates, 0)
        XCTAssertEqual(counts.frees, 0)
    }

    func testDrawAfterStopNeitherCreatesNorRenders() {
        let counts = Counts()
        let gate = makeGate(counts)
        gate.attach()
        gate.draw(cgl: cgl, width: 10, height: 10)
        gate.stop()
        XCTAssertFalse(gate.acceptsDraws)
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.renders, 1)
        XCTAssertEqual(counts.frees, 1)
    }

    func testAFailedCreateIsRetriedByTheNextDraw() {
        let counts = Counts()
        var shouldCreate = false
        let gate = RenderContextGate<Int>(
            create: { _ in
                guard shouldCreate else { return nil }
                counts.creates += 1
                return self.context
            },
            free: { _, _ in counts.frees += 1 },
            render: { _, _, _ in counts.renders += 1 }
        )
        gate.attach()
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.renders, 0)
        shouldCreate = true
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.renders, 1)
    }

    func testPrepareCreatesBeforeAnyDrawAndDrawsReuseIt() {
        let counts = Counts()
        let gate = makeGate(counts)
        XCTAssertFalse(gate.prepare(cgl: cgl))
        gate.attach()
        XCTAssertTrue(gate.prepare(cgl: cgl))
        XCTAssertTrue(gate.prepare(cgl: cgl))
        XCTAssertTrue(gate.isReady)
        XCTAssertEqual(counts.creates, 1)
        gate.draw(cgl: cgl, width: 10, height: 10)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.renders, 1)
        gate.stop()
        XCTAssertFalse(gate.isReady)
        XCTAssertFalse(gate.prepare(cgl: cgl))
        XCTAssertEqual(counts.frees, 1)
    }

    func testDeferredFrameRequiresTheExistingLiveGraphicsContext() {
        let counts = Counts()
        let gate = makeGate(counts)
        var acknowledgements = [OpaquePointer]()
        let accept: (OpaquePointer) -> Void = { acknowledgements.append($0) }
        XCTAssertFalse(gate.withContext(for: cgl, accept))
        gate.attach()
        XCTAssertFalse(gate.withContext(for: cgl, accept))
        XCTAssertEqual(counts.creates, 0)
        XCTAssertTrue(gate.prepare(cgl: cgl))
        XCTAssertFalse(gate.withContext(for: cgl + 1, accept))
        XCTAssertTrue(gate.withContext(for: cgl, accept))
        gate.stop()
        XCTAssertFalse(gate.withContext(for: cgl, accept))
        XCTAssertEqual(acknowledgements, [context])
        XCTAssertEqual(counts.renders, 0)
        XCTAssertEqual(counts.creates, 1)
        XCTAssertEqual(counts.frees, 1)
    }
}
