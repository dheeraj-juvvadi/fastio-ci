import Testing
@testable import Fastio

@MainActor
struct SettingsWorkspaceLifetimeTests {
    @Test func opaqueWindowWithOnlyTheRailAndHeaderIsNotAValidCapture() {
        for alpha in [0, 3] {
            let stride = 832
            var bytes = [UInt8](repeating: 12, count: 200 * stride)
            func visible() -> Bool {
                bytes.withUnsafeBufferPointer {
                    SnapshotHarness.Coverage.containsSettingsBody(bytes: $0.baseAddress!, width: 200,
                        height: 200, bytesPerRow: stride, alphaOffset: alpha)
                }
            }
            for y in 0..<200 {
                for x in 0..<200 {
                    let base = y * stride + x * 4
                    bytes[base + alpha] = 255
                    if y < 32 || y > 170 || x < 20 { bytes[base + 1] = 210 }
                }
            }
            #expect(!visible())
            for y in 60..<105 { for x in 44..<62 { bytes[y * stride + x * 4 + 2] = 200 } }
            #expect(visible())
        }
    }

    @Test func onlyRetireInactiveWorkspacesThatCanLoseTheirChildViews() {
        func keeps(_ area: SettingsArea, _ chapter: SettingsChapter?, mounted: Bool = false,
                   selected: Bool? = false, search: Bool = false, changed: Bool = false) -> Bool {
            SettingsScreen.needsWorkspace(mounted: mounted, selected: selected, area: area,
                                          chapter: chapter, searchOpen: search, showingChanges: changed)
        }
        let integrations = SettingsChapter.route(.integrations)
        #expect(!keeps(.accounts, integrations))
        #expect(keeps(.accounts, integrations, selected: true))
        #expect(keeps(.accounts, integrations, selected: nil))
        #expect(keeps(.accounts, integrations, mounted: true))
        #expect(keeps(.accounts, integrations, search: true))
        #expect(keeps(.accounts, integrations, changed: true))
        #expect(!keeps(.overview, nil))
        #expect(keeps(.overview, nil, search: true))
        #expect(keeps(.overview, nil, changed: true))
        #expect(keeps(.sources, .connection))
        #expect(keeps(.accounts, .account))
        #expect(keeps(.appearance, .route(.home)))
    }
}
