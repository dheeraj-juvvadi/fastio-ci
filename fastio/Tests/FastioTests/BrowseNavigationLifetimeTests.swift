import SwiftUI
import Testing
@testable import Fastio

@MainActor
struct BrowseNavigationLifetimeTests {
    @Test func releasingAnInactiveStackKeepsTheScreenModelAndRestoresItsScrollPosition() {
        let offsets = BrowseScrollMemory()
        offsets.record(612, userInitiated: true)
        var builds = 0
        func content() -> Color {
            builds += 1
            return Color.clear
        }
        let path = NavigationPath()
        _ = BrowseScrollHost(mounted: false, path: path, presenting: false, content: content)
        #expect(builds == 0)
        _ = BrowseScrollHost(mounted: true, path: path, presenting: false, content: content)
        #expect(builds == 1)
        #expect(offsets.beginRestore() == 612)
    }

    @Test func pushedPagesAndSheetsStayMountedUntilDismissed() {
        var path = NavigationPath()
        var builds = 0
        func content() -> Color {
            builds += 1
            return Color.clear
        }
        path.append("details")
        _ = BrowseScrollHost(mounted: false, path: path, presenting: false, content: content)
        #expect(builds == 1)
        path.removeLast()
        _ = BrowseScrollHost(mounted: false, path: path, presenting: true, content: content)
        #expect(builds == 2)
        _ = BrowseScrollHost(mounted: false, path: path, presenting: false, content: content)
        #expect(builds == 2)
    }
}
