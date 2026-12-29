import GameController
import SwiftUI
import Testing
@testable import Fastio

/// Pure presentation rules and virtual controllers. No windows, shared
/// stores, network requests or animation clocks are needed.
@MainActor
struct MotionAndNavigationTests {
    @Test func pressWinsImmediatelyOverReleaseAndHover() {
        let motion = Motion.Policy()
        #expect(motion.pressScale(false) == 1)
        #expect(motion.pressScale(true) == 0.97)
        #expect(motion.pressOpacity(true) == 1)
        #expect(motion.pressAnimation(true) == nil)
        #expect(motion.pressAnimation(false) != nil)
        #expect(Motion.releaseDuration == 0.09)

        var direct = Motion.immediate
        #expect(direct.disablesAnimations)
        motion.apply(Motion.lift, to: &direct)
        #expect(direct.animation == nil)

        var tracking = Transaction(animation: Motion.page)
        tracking.isContinuous = true
        motion.apply(Motion.snap, to: &tracking)
        #expect(tracking.animation == nil)
        tracking.isContinuous = false
        motion.apply(Motion.snap, to: &tracking)
        #expect(tracking.animation != nil)
    }

    @Test func reducedMotionKeepsFeedbackButRemovesSpatialEffects() {
        let motion = Motion.Policy(reduceMotion: true)
        #expect(!motion.allowsMotion)
        #expect(motion.pressScale(true) == 1)
        #expect(motion.pressOpacity(true) < motion.pressOpacity(false))
        #expect(motion.pressAnimation(true) == nil)
        #expect(motion.movement(Motion.flight) == nil)
        for desktop in [false, true] {
            #expect(motion.artworkScale(raised: true, desktop: desktop) == 1)
            #expect(Motion.Policy().artworkScale(raised: true, desktop: desktop) > 1)
        }
        #expect(motion.backdropOffset(rail: 76, panel: 480) == -76)
        #expect(Motion.Policy().backdropOffset(rail: 76, panel: 480) == -316)
        var inherited = Transaction(animation: Motion.sheet)
        motion.apply(Motion.lift, to: &inherited)
        #expect(inherited.animation == nil)
    }

    @Test func reducedFadesAreBoundedAndNeverLengthened() {
        let motion = Motion.Policy(reduceMotion: true)
        for invalid in [Double.nan, Double.infinity, -Double.infinity, -1, 0] {
            #expect(motion.opacityDuration(invalid) == 0)
            #expect(motion.fade(invalid) == nil)
        }
        for seconds in [0.01, 0.09, 0.12, 0.18, 0.7, 1.6] {
            #expect(motion.opacityDuration(seconds) == min(seconds, 0.12))
            #expect(Motion.Policy().opacityDuration(seconds) == seconds)
        }
    }

    @Test func contrastAndTransparencyCanChangeIndependentlyOfMotion() {
        for reduce in [false, true] {
            for contrast in [false, true] {
                for opaque in [false, true] {
                    let policy = Motion.Policy(reduceMotion: reduce, reduceTransparency: opaque,
                                               increaseContrast: contrast)
                    #expect(policy.opaqueSurfaces == (contrast || opaque))
                    #expect(policy.allowsMotion == !reduce)
                }
            }
        }
    }

    @Test func hiddenAndBackgroundPanesSuppressInheritedAndImplicitAnimations() {
        for selected in [false, true] {
            for key in [false, true] {
                let pane = ShellPaneVisibility(selected: selected, keyboard: key, reduceMotion: false)
                var transaction = Transaction(animation: Motion.sheet)
                pane.apply(to: &transaction)
                let active = selected && key
                #expect(pane.active == active)
                #expect(transaction.disablesAnimations == !active)
                #expect((transaction.animation != nil) == active)
                let motion = Motion.Policy(active: pane.active)
                #expect((motion.fade(0.1) != nil) == active)
                #expect((motion.movement(Motion.lift) != nil) == active)
                #expect((motion.pressAnimation(false) != nil) == active)
            }
        }
    }

    @Test func activePaneClearsInheritedMovementForReductionAndContinuousInput() {
        let reduced = ShellPaneVisibility(selected: true, keyboard: true, reduceMotion: true)
        var transition = Transaction(animation: Motion.page)
        reduced.apply(to: &transition)
        #expect(transition.animation == nil)
        #expect(!transition.disablesAnimations)
        let standard = ShellPaneVisibility(selected: true, keyboard: true, reduceMotion: false)
        var drag = Transaction(animation: Motion.lift)
        drag.isContinuous = true
        standard.apply(to: &drag)
        #expect(drag.animation == nil)
        #expect(drag.disablesAnimations)
    }

    @Test func searchAndTabShortcutsActivateSynchronouslyIncludingRepeats() {
        let focus = SearchFocusState()
        var selection = ShellSelection()
        var calls: [AppTab] = []
        func activate(_ tab: AppTab) {
            tab.activate(searchFocus: focus) { destination in
                calls.append(destination)
                selection.display(destination)
            }
        }
        withAnimation(Motion.page) {
            activate(.search)
            #expect(selection.tab == .search)
            #expect(selection.visited == [.home, .search])
            #expect(focus.generation == 1)
            activate(.search)
            #expect(focus.generation == 2)
            activate(.library)
            activate(.home)
            #expect(selection.tab == .home)
            #expect(selection.visited == [.home, .search, .library])
            #expect(focus.generation == 2)
        }
        #expect(calls == [.search, .search, .library, .home])
        for tab in AppTab.allCases {
            #expect(tab.searchShortcutDestination == (tab == .settings ? AppTab.settings : .search))
        }
    }

    @Test func watchPartyRemovesBothNavigationLayoutsAndOnlyTheirOwnInsets() {
        var destinations = NuvioDestinations()
        for top in [true, false] {
            func chrome(_ tab: AppTab, nuvio: Bool = true, accepts: Bool = true) -> ShellChrome {
                ShellChrome(tab: tab, nuvio: nuvio, destinations: destinations,
                            acceptsNavigation: accepts, usesTopBar: top, sidebarWidth: 192)
            }
            // Before the page has even published its immersive preference.
            let party = chrome(.party)
            #expect(!party.visible && !party.topBar && party.leading == 0)
            let classic = chrome(.party, nuvio: false)
            #expect(classic.visible && classic.topBar == top)
            #expect(classic.leading == (top ? 0 : 192))
            destinations.setExpanded(true, on: .party)
            #expect(chrome(.party) == party)
            let home = chrome(.home)
            #expect(home.visible && home.topBar == top)
            #expect(home.leading == (top ? 0 : 192))
            #expect(chrome(.settings, accepts: false) == party)
            destinations.setExpanded(false, on: .party)
        }
    }

    @Test func partyRemembersEveryOriginAndPreservesDownloadsHistory() {
        var selection = ShellSelection()
        var destinations = NuvioDestinations()
        func display(_ tab: AppTab) {
            destinations.leaving(selection.tab, for: tab)
            selection.display(tab)
        }
        #expect(selection.partyBackTab == .settings)
        for origin in AppTab.allCases where origin != .party {
            display(origin)
            display(.party)
            display(.party)
            #expect(selection.returnTab(in: destinations) == origin)
            display(selection.returnTab(in: destinations))
            #expect(selection.tab == origin)
        }
        display(.series)
        display(.downloads)
        display(.party)
        #expect(selection.returnTab(in: destinations) == .downloads)
        display(.downloads)
        #expect(selection.returnTab(in: destinations) == .series)
    }

    @Test func openSwitcherAlwaysReservesTheInlineKeypad() {
        #expect(NuvioNavigationMetrics.profileWidth == 156)
        let keypad = NuvioPINLayout.rail
        #expect(keypad.keyWidth <= NuvioNavigationMetrics.profileWidth)
        let rows: CGFloat = 4 * keypad.key + 3 * keypad.gap
        let prompt: CGFloat = 38 + keypad.top + keypad.fieldHeight + keypad.keypadTop + rows
        for height: CGFloat in [680, 720, 820, 900, 1080] {
            let centered = (height - 56 * CGFloat(NuvioNavigationMetrics.tabs.count)) / 2
            let reserved = NuvioNavigationMetrics.columnOffset(height: height, profiles: 5)
            #expect(NuvioNavigationMetrics.columnOffset(height: height, profiles: 0) == 0)
            for count in 1...4 {
                let offset = NuvioNavigationMetrics.columnOffset(height: height, profiles: count)
                #expect(offset == reserved)
                #expect(centered + offset >= 18 + 56 + 6 + prompt + 12)
            }
            #expect(NuvioNavigationMetrics.columnOffset(height: height, profiles: 6) >= reserved)
        }
        #expect(NuvioNavigationMetrics.columnOffset(height: 680, profiles: 2) == 100)
        #expect(NuvioNavigationMetrics.columnOffset(height: 680, profiles: 6) == 148)
        #expect(NuvioNavigationMetrics.columnOffset(height: 100, profiles: 2) == 0)
        #expect(NuvioNavigationMetrics.columnOffset(height: .nan, profiles: 2) == 0)
    }

    @Test func sidebarDirectionsWrapAndScrubbingMirrorsImmediately() {
        let order: [AppTab?] = [nil, .home, .search, .library, .settings]
        for index in order.indices {
            let next = NuvioNavigationMetrics.sidebarTarget(from: order[index], by: 1)
            #expect(next == order[(index + 1) % order.count])
            #expect(NuvioNavigationMetrics.sidebarTarget(from: next, by: -1) == order[index])
        }
        for x: CGFloat in [-10, 4, 26, 48, 92, 153, 500] {
            let forward = NuvioTopBar.position(x: x, width: 44, rtl: false)
            let backward = NuvioTopBar.position(x: x, width: 44, rtl: true)
            #expect(forward >= 0 && forward <= 3)
            #expect(abs(forward + backward - 3) < 0.0001)
        }
        #expect(NuvioTopBar.position(x: 92, width: 44, rtl: false) == 1.5)
        #expect(NuvioTopBar.position(x: .nan, width: 44, rtl: false) == 0)
    }

    @Test func unfocusedPadMustReleaseHeldInputsBeforeNavigatingAgain() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        var foreground = false
        var actions: [PadAction] = []
        let binding = PadBinding(controller, canSend: { foreground }) { action, _ in actions.append(action) }
        defer { binding.disconnect() }
        // Drive each snapshot synchronously, including simultaneous inputs.
        pad.valueChangedHandler = nil
        pad.leftThumbstick.setValueForXAxis(1, yAxis: 0)
        pad.rightThumbstick.setValueForXAxis(0, yAxis: 1)
        pad.buttonA.setValue(1)
        binding.changed()
        #expect(actions.isEmpty)
        #expect(binding.scrollVector == .zero)

        foreground = true
        binding.reset()
        pad.leftThumbstick.setValueForXAxis(0, yAxis: -1)
        pad.rightThumbstick.setValueForXAxis(-1, yAxis: 0)
        binding.changed()
        #expect(actions.isEmpty)
        #expect(binding.scrollVector == .zero)

        pad.leftThumbstick.setValueForXAxis(0, yAxis: 0)
        pad.rightThumbstick.setValueForXAxis(0, yAxis: 0)
        pad.buttonA.setValue(0)
        binding.changed()
        pad.leftThumbstick.setValueForXAxis(0, yAxis: -1)
        pad.rightThumbstick.setValueForXAxis(-1, yAxis: 0)
        pad.buttonA.setValue(1)
        binding.changed()
        #expect(actions == [.down, .activate])
        #expect(binding.scrollVector.x == -1)
        foreground = false
        binding.changed()
        #expect(binding.scrollVector == .zero)
        #expect(actions == [.down, .activate])
    }

    @Test func newDirectionRetargetsWithoutNeutralUnlessWindowChanged() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        var actions: [PadAction] = []
        let binding = PadBinding(controller, canSend: { true }) { action, _ in actions.append(action) }
        pad.valueChangedHandler = nil
        func move(_ x: Float, _ y: Float) {
            pad.dpad.setValueForXAxis(x, yAxis: y)
            binding.changed()
        }
        move(1, 0)
        move(-1, 0)
        move(0, 1)
        #expect(actions == [.right, .left, .up])
        binding.reset()
        move(0, -1)
        #expect(actions == [.right, .left, .up])
        move(0, 0)
        move(0, -1)
        #expect(actions == [.right, .left, .up, .down])
        binding.disconnect()
        move(1, 0)
        #expect(actions.count == 4)
        #expect(PadBinding.direction(x: .nan, y: 1, previous: .left) == nil)
        #expect(PadBinding.direction(x: 0, y: .infinity, previous: nil) == nil)
    }

    @Test func pointerOrKeyboardTakesOverHeldDirectionAndScroll() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        var actions: [PadAction] = []
        let binding = PadBinding(controller, canSend: { true }) { action, _ in actions.append(action) }
        defer { binding.disconnect() }
        pad.valueChangedHandler = nil
        pad.dpad.setValueForXAxis(1, yAxis: 0)
        pad.rightThumbstick.setValueForXAxis(0, yAxis: 1)
        binding.changed()
        #expect(actions == [.right])
        #expect(binding.scrollVector.y == 1)
        binding.interruptHeldInput()
        pad.dpad.setValueForXAxis(0, yAxis: -1)
        pad.rightThumbstick.setValueForXAxis(1, yAxis: 0)
        binding.changed()
        #expect(actions == [.right])
        #expect(binding.scrollVector == .zero)
        pad.dpad.setValueForXAxis(0, yAxis: 0)
        pad.rightThumbstick.setValueForXAxis(0, yAxis: 0)
        binding.changed()
        pad.dpad.setValueForXAxis(-1, yAxis: 0)
        binding.changed()
        #expect(actions == [.right, .left])
    }

    @Test func responderCallbacksCannotReenterOrLeakInputToANewWindow() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        var actions: [PadAction] = []
        var duringDelivery: (() -> Void)?
        let binding = PadBinding(controller, canSend: { true }) { action, _ in
            actions.append(action)
            duringDelivery?()
        }
        defer { binding.disconnect() }
        pad.valueChangedHandler = nil
        duringDelivery = { [weak binding] in
            pad.dpad.setValueForXAxis(0, yAxis: 1)
            binding?.changed()
        }
        pad.dpad.setValueForXAxis(1, yAxis: 0)
        binding.changed()
        #expect(actions == [.right])
        pad.dpad.setValueForXAxis(0, yAxis: 0)
        binding.changed()

        // The first event opens another window. Do not send the A button
        // from that same snapshot to the new responder.
        duringDelivery = { [weak binding] in binding?.reset() }
        pad.dpad.setValueForXAxis(-1, yAxis: 0)
        pad.buttonA.setValue(1)
        binding.changed()
        #expect(actions == [.right, .left])
        duringDelivery = nil
        pad.dpad.setValueForXAxis(0, yAxis: 0)
        pad.buttonA.setValue(0)
        binding.changed()
        pad.buttonA.setValue(1)
        binding.changed()
        #expect(actions == [.right, .left, .activate])
    }

    @Test func focusCallbacksAreIdempotentAndStaleBlurCannotClearANewerCell() {
        final class Cell: NuvioFocusedCell {
            var events: [Bool] = []
            var callback: (() -> Void)?
            func showKeyboardRing(_ enabled: Bool) {
                events.append(enabled)
                if events.count == 1 { callback?() }
            }
        }
        let state = NuvioInputState()
        let first = Cell()
        let second = Cell()
        first.callback = { [weak first] in
            if let first { state.focus(first) }
        }
        state.beginControllerInput()
        state.focus(first)
        state.focus(first)
        state.focus(second)
        state.blur(first)
        #expect(first.events == [true, false])
        #expect(second.events == [true])
        #expect(state.nativeOptions)
        state.endControllerInput(clearFocus: true)
        #expect(second.events == [true, false])
        state.blur(second)
        #expect(!state.nativeOptions)
    }
}
