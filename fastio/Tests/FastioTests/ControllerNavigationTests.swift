import AppKit
import GameController
import XCTest
@testable import Fastio

@MainActor
final class ControllerNavigationTests: XCTestCase {
    func testStickHysteresisAndDominantAxis() {
        XCTAssertNil(PadBinding.direction(x: 0.49, y: 0.1, previous: nil))
        XCTAssertEqual(PadBinding.direction(x: -0.52, y: 0.2, previous: nil), .left)
        XCTAssertEqual(PadBinding.direction(x: -0.39, y: 0.1, previous: .left), .left)
        XCTAssertNil(PadBinding.direction(x: -0.28, y: 0, previous: .left))
        XCTAssertEqual(PadBinding.direction(x: 0.21, y: -0.82, previous: .left), .down)
    }

    func testFieldEditingAndNativeActionKeys() {
        let editor = NSTextView()
        XCTAssertNil(PadAction.left.key(for: editor))
        XCTAssertNil(PadAction.down.key(for: editor))
        XCTAssertEqual(PadAction.back.key(for: editor)?.code, 53)
        XCTAssertEqual(PadAction.activate.key(for: editor)?.code, 36)
        XCTAssertEqual(PadAction.activate.key(for: NSButton())?.code, 49)
        XCTAssertEqual(PadAction.left.key(for: nil)?.code, 123)
        XCTAssertEqual(PadAction.previousFocus.key(for: nil)?.flags, .shift)
    }

    func testControllerButtonEdgesAndForegroundChanges() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        var foreground = true
        var actions: [PadAction] = []
        let binding = PadBinding(controller, canSend: { foreground }) { action, _ in actions.append(action) }
        defer { binding.disconnect() }
        pad.buttonA.setValue(1)
        binding.changed()
        binding.changed()
        XCTAssertEqual(actions, [.activate])
        foreground = false
        pad.buttonA.setValue(0)
        pad.buttonB.setValue(1)
        binding.changed()
        foreground = true
        binding.reset()
        binding.changed()
        XCTAssertEqual(actions, [.activate])
        pad.buttonB.setValue(0)
        binding.changed()
        pad.buttonB.setValue(1)
        binding.changed()
        XCTAssertEqual(actions, [.activate, .back])
    }

    func testVirtualPadRepeatStopsOnRelease() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let initial = expectation(description: "first event")
        let repeated = expectation(description: "held direction")
        var events: [Bool] = []
        let binding = PadBinding(controller, canSend: { true }) { action, repeatEvent in
            guard action == .right else { return }
            events.append(repeatEvent)
            if events.count == 1 { initial.fulfill() }
            if events.count == 2 { repeated.fulfill() }
        }
        defer { binding.disconnect() }
        pad.dpad.setValueForXAxis(1, yAxis: 0)
        // GameController snapshots expose writable values. Invoke the callback
        // a physical controller delivers when the sampled direction changes.
        let callback = try XCTUnwrap(pad.valueChangedHandler)
        callback(pad, pad.dpad)
        await fulfillment(of: [initial, repeated], timeout: 2, enforceOrder: true)
        pad.dpad.setValueForXAxis(0, yAxis: 0)
        binding.changed()
        let count = events.count
        try await Task.sleep(for: .milliseconds(240))
        XCTAssertEqual(events.count, count)
        XCTAssertEqual(events.first, false)
        XCTAssertTrue(events.dropFirst().allSatisfy { $0 })
    }
}
