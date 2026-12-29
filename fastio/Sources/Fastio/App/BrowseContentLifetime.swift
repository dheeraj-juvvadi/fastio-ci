import SwiftUI
import CoreFoundation

/// Mount the first controls immediately. Append the rest at layout
/// boundaries rather than constructing a full page in the input event.
/// Each screen owns its progress so reopening it is synchronous.
enum BrowseMount: Equatable {
    case primary, secondary, complete

    @MainActor static func finish(_ state: Binding<BrowseMount>) async {
        while !Task.isCancelled, state.wrappedValue != .complete {
            await afterLayout()
            guard !Task.isCancelled, state.wrappedValue != .complete else { return }
            state.wrappedValue = state.wrappedValue == .primary ? .secondary : .complete
        }
    }

    @MainActor static func afterLayout() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                              false, .max) { _, _ in continuation.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }
}

private struct BrowseContentKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False only when a tab has finished leaving, its window is covered, or
    /// playback has taken over. Losing keyboard focus does not unmount a tab.
    var mountsBrowseContent: Bool {
        get { self[BrowseContentKey.self] }
        set { self[BrowseContentKey.self] = newValue }
    }
}

/// Keep model, routes and the outgoing view for the entire page transition.
/// A quick return cancels retirement and reuses the existing scroll view.
struct BrowseContentLifetime: ViewModifier {
    let selected: Bool
    @State private var leaving = false

    func body(content: Content) -> some View {
        let visible = selected || leaving
        content
            .environment(\.mountsBrowseContent, visible && !ArtworkVisibility.shared.suspended)
            .onChange(of: selected, initial: true) { _, shown in
                if shown && !leaving { leaving = true }
            }
            .task(id: selected) {
                guard !selected, leaving else { return }
                do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                guard !Task.isCancelled else { return }
                leaving = false
            }
    }
}

/// This reference belongs to the page, outside the expendable scroll view.
/// Scrolling records the latest offset without publishing view updates.
@MainActor final class BrowseScrollMemory {
    private(set) var offset: CGFloat = 0
    private var restoring = false

    func beginRestore() -> CGFloat? {
        restoring = offset > 0
        return restoring ? offset : nil
    }

    func record(_ y: CGFloat, userInitiated: Bool) {
        guard y.isFinite else { return }
        if restoring && !userInitiated && y <= 0 { return }
        restoring = false
        offset = max(0, y)
    }

    func reset() {
        restoring = false
        offset = 0
    }
}

private struct BrowseScrollRestoration: ViewModifier {
    let memory: BrowseScrollMemory
    @State private var position = ScrollPosition()
    @State private var userScrolling = false
    @State private var mounted = false

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onAppear {
                if let y = memory.beginRestore() { position.scrollTo(y: y) }
                mounted = true
            }
            .onDisappear { mounted = false }
            .onScrollPhaseChange { _, phase in
                let active = phase == .interacting || phase == .decelerating
                if active != userScrolling { userScrolling = active }
            }
            .onScrollGeometryChange(for: CGFloat?.self) { geometry in
                guard geometry.containerSize.height > 0, geometry.contentSize.height > 0 else { return nil }
                return BrowseRowScrollMemory.offset(geometry.contentOffset.y, top: geometry.contentInsets.top,
                    bottom: geometry.contentInsets.bottom, height: geometry.contentSize.height,
                    viewport: geometry.containerSize.height)
            } action: { _, offset in
                if mounted, let offset { memory.record(offset, userInitiated: userScrolling) }
            }
    }
}

extension View {
    func restoreBrowseScroll(_ memory: BrowseScrollMemory) -> some View {
        modifier(BrowseScrollRestoration(memory: memory))
    }
}
