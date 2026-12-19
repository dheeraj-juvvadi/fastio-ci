import SwiftUI

extension EnvironmentValues {
    /// Opt in a single embedded row, such as Library's Continue Watching.
    @Entry var horizontalBrowseMemory: BrowseHorizontalScrollMemory? = nil
}

/// The owner keeps scalars only. Geometry callbacks never publish per-frame
/// changes to the tab or retain the titles, views or scroll proxy.
@MainActor
final class BrowseHorizontalScrollMemory {
    struct Sample: Equatable {
        let offset: CGFloat
        let limit: CGFloat

        init?(x: CGFloat, leading: CGFloat, trailing: CGFloat, width: CGFloat, viewport: CGFloat) {
            let extent = width + leading + trailing - viewport
            guard width > 0, viewport > 0, extent.isFinite, (x + leading).isFinite else { return nil }
            limit = max(0, extent)
            offset = min(limit, max(0, x + leading))
        }
    }

    private let scroll = BrowseScrollMemory()
    private var index = 0

    func beginRestore() -> CGFloat? { scroll.beginRestore() }

    func recordPage(_ page: Int) { index = max(0, page) }

    func restorePage(count: Int) -> Int {
        index = count > 0 ? min(index, count - 1) : 0
        return index
    }

    /// A compact bar can temporarily fit as the window grows. Retain its
    /// previous location until it can scroll again, including on remount.
    func record(_ sample: Sample, previous: Sample?, userInitiated: Bool) -> CGFloat? {
        guard sample.limit > 0 else { return nil }
        if !userInitiated, let previous, previous.limit < scroll.offset, sample.limit > previous.limit {
            let target = min(sample.limit, scroll.offset)
            if target != sample.offset { return target }
        }
        // Mark even a clipped restore complete. A subsequent keyboard or
        // chevron jump to the origin must be allowed to replace it.
        let clipped = !userInitiated && sample.offset == sample.limit && scroll.offset > sample.limit
        scroll.record(clipped ? scroll.offset : sample.offset, userInitiated: userInitiated)
        return nil
    }
}

private struct BrowseHorizontalRestoration: ViewModifier {
    let memory: BrowseHorizontalScrollMemory
    let pageIndex: Binding<Int>?
    let pageCount: Int
    @State private var position = ScrollPosition()
    @State private var mounted = false
    @State private var userScrolling = false

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onAppear {
                if let pageIndex { pageIndex.wrappedValue = memory.restorePage(count: pageCount) }
                if let x = memory.beginRestore() { position.scrollTo(x: x) }
                mounted = true
            }
            .onDisappear {
                mounted = false
                userScrolling = false
            }
            .onChange(of: pageIndex?.wrappedValue) { _, index in
                if mounted, let index { memory.recordPage(index) }
            }
            .onScrollPhaseChange { _, phase in
                let active = phase == .interacting || phase == .decelerating
                if userScrolling != active { userScrolling = active }
            }
            .onScrollGeometryChange(for: BrowseHorizontalScrollMemory.Sample?.self) { geo in
                BrowseHorizontalScrollMemory.Sample(x: geo.contentOffset.x, leading: geo.contentInsets.leading,
                    trailing: geo.contentInsets.trailing, width: geo.contentSize.width, viewport: geo.containerSize.width)
            } action: { previous, sample in
                guard mounted, let sample else { return }
                if let x = memory.record(sample, previous: previous, userInitiated: userScrolling) {
                    position.scrollTo(x: x)
                }
            }
    }
}

extension View {
    @ViewBuilder
    func restoreHorizontalBrowseScroll(_ memory: BrowseHorizontalScrollMemory?,
                                       pageIndex: Binding<Int>? = nil, pageCount: Int = 0) -> some View {
        if let memory {
            modifier(BrowseHorizontalRestoration(memory: memory, pageIndex: pageIndex, pageCount: pageCount))
                .id(ObjectIdentifier(memory))
        } else {
            self
        }
    }
}
