import AppKit
import SwiftUI

struct WindowLayoutMarker: View {
    let name: String
    var body: some View {
        if SnapshotHarness.isActive { Marker(name: name).allowsHitTesting(false).accessibilityHidden(true) }
    }
    private struct Marker: NSViewRepresentable {
        let name: String
        func makeNSView(context: Context) -> NSView {
            let view = NSView(frame: .zero)
            view.identifier = .init("layout-fixture-" + name)
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

extension SnapshotHarness {
    @MainActor static func measureWindowResize(in directory: URL) async throws {
        let start = NSRect(x: -30_000, y: -30_000, width: 1512, height: 982)
        let root = AppShell()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(SubtitleSyncPresentation()).background(WindowChromeConfigurator())
            .frame(minWidth: 1024, minHeight: 680).overlay { EmbeddedPlayerHost() }
        let host = NSHostingView(rootView: root)
        let window = SnapshotWindow(contentRect: start, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        window.contentView = host
        window.setFrame(start, display: false)
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var output: [String] = []
        var failures: [String] = []
        for (step, tab, height) in [("initial", AppTab.home, 982), ("search", .search, 982),
                ("retained home", .home, 982), ("player", .home, 982), ("exit", .home, 879), ("focused search", .search, 879)] {
            if step == "player" {
                EmbeddedPlayerPresenter.shared.overlay = EmbeddedPlayerOverlay(mpv: EmbeddedMPV(), title: "Fixture")
            } else if step == "exit" {
                EmbeddedPlayerPresenter.shared.overlay = nil
                // AppKit can restore windowed decoration independently of a
                // SwiftUI update. Exercise the final notification on this window.
                window.titlebarAppearsTransparent = false
                window.titleVisibility = .visible
                NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
            }
            window.setFrame(NSRect(x: start.minX, y: start.minY, width: 1512, height: CGFloat(height)), display: false)
            AppNavigator.shared.requestedTab = tab
            if tab == .search { SearchFocusState.shared.request(); AppNavigator.shared.requestedQuery = "dune" }
            try await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
            var views: [NSView] = [host]
            var index = 0
            while index < views.count { views.append(contentsOf: views[index].subviews); index += 1 }
            func rect(_ view: NSView?) -> NSRect {
                guard let view else { return .null }
                return view.convert(view.bounds, to: nil)
            }
            let nav = views.first { $0.identifier?.rawValue == "layout-fixture-rail" }
            let shell = views.first { $0.identifier?.rawValue == "layout-fixture-shell" }
            let light = window.standardWindowButton(.closeButton)
            if abs(rect(host).width - 1512) > 0.5 || abs(rect(shell).minX) > 0.5 || abs(rect(shell).width - 1512) > 0.5 {
                failures.append("\(step) has an oversized or displaced shell")
            }
            if step != "player", abs(rect(nav).minX) > 0.5 || rect(nav).width != RailMetrics.width {
                failures.append("\(step) has a cropped rail")
            }
            if light?.isHiddenOrHasHiddenAncestor != false || rect(light).minX < 0
                || !window.titlebarAppearsTransparent || window.titleVisibility != .hidden {
                failures.append("\(step) has damaged windowed chrome")
            }
            let scroll = views.compactMap { $0 as? NSClipView }.filter { $0.bounds.width > 900 }.map { NSStringFromRect(rect($0)) }.joined(separator: " ")
            output.append("\(step) \(tab.rawValue) \(height) host=\(NSStringFromRect(rect(host))) root=\(NSStringFromRect(rect(shell))) rail=\(NSStringFromRect(rect(nav))) close=\(NSStringFromRect(rect(light))) hidden=\(light?.isHiddenOrHasHiddenAncestor ?? true) clips=\(scroll)")
        }
        // Recreate the measured live geometry: one retained page continues to
        // request the full 1512 points after the 76-point rail has returned.
        // Compare the legacy and current shell proposal in the same window.
        for bounded in [false, true] {
            let retained = NSHostingView(rootView: RetainedWidthFixture(bounded: bounded))
            window.contentView = retained
            retained.layoutSubtreeIfNeeded()
            func findRail(in view: NSView) -> NSView? {
                if view.identifier?.rawValue == "layout-fixture-pressure" { return view }
                return view.subviews.lazy.compactMap { findRail(in: $0) }.first
            }
            guard let rail = findRail(in: retained) else {
                failures.append("Missing retained-width geometry marker")
                continue
            }
            let x = rail.convert(rail.bounds, to: nil).minX
            output.append("retained-page demand=1512 bounded=\(bounded) rail x=\(x)")
            if abs(x - (bounded ? 0 : -RailMetrics.width / 2)) > 0.5 { failures.append("Unexpected retained-page origin") }
        }
        try (output.joined(separator: "\n") + "\n").write(to: directory.appendingPathComponent("window-resize.txt"), atomically: true, encoding: .utf8)
        if !failures.isEmpty { throw Failure(message: failures.joined(separator: ". ")) }
    }
}

private struct RetainedWidthFixture: View {
    let bounded: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            pages.safeAreaPadding(.leading, RailMetrics.width)
            WindowLayoutMarker(name: "pressure").frame(width: RailMetrics.width)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var pages: some View {
        let wide = Color.clear.frame(minWidth: 1512)
        if bounded {
            ZStack {
                wide.shellViewport()
                NavigationStack { ScrollView { Text("Active page") } }.shellViewport()
            }.shellViewport()
        } else {
            ZStack {
                wide
                NavigationStack { ScrollView { Text("Active page") } }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
