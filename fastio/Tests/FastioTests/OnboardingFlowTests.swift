import Foundation
import Testing
@testable import Fastio

struct OnboardingFlowTests {
    private let profile = UUID()
    private var guest: OnboardingAccess {
        OnboardingAccess(owner: "local-fixture", profile: profile, restoring: false)
    }

    @Test @MainActor func firstRunRequiresAnEmptyStoreAndUnauthenticatedSession() {
        let first = OnboardingLaunch.needsSetup(existingStore: false, completed: false, session: .unauthenticated)
        let done = OnboardingLaunch.needsSetup(existingStore: false, completed: true, session: .unauthenticated)
        let loading = OnboardingLaunch.needsSetup(existingStore: false, completed: false, session: .loading)
        #expect(first)
        #expect(!done)
        #expect(!loading)
        for anonymous in [true, false] {
            let session = AuthState.authenticated(userId: "fixture", email: nil, isAnonymous: anonymous)
            let existing = OnboardingLaunch.needsSetup(existingStore: false, completed: false, session: session)
            #expect(!existing)
        }
        var reads = 0
        func session() -> AuthState {
            reads += 1
            return .unauthenticated
        }
        let result = OnboardingLaunch.needsSetup(existingStore: true, completed: false, session: session())
        #expect(!result)
        #expect(reads == 0)
    }

    @Test func isolationAndBenchmarkModesNeverStartSetup() {
        #expect(OnboardingLaunch.isOrdinaryLaunch(arguments: ["fastio"], overridden: false))
        #expect(!OnboardingLaunch.isOrdinaryLaunch(arguments: ["fastio"], overridden: true))
        for option in ["--fastio-snapshots", "--fastio-isolated", "--fastio-offline-fixture",
                       "--fastio-startup-media", "--benchmark-scroll"] {
            #expect(!OnboardingLaunch.isOrdinaryLaunch(arguments: ["fastio", option], overridden: false))
        }
    }

    @Test func guestCanMoveBackThroughEveryStepAndFinish() {
        var flow = OnboardingFlow()
        #expect(flow.step == .account)
        flow.reconcile(guest)
        #expect(flow.step == .profile)
        _ = flow.advance(guest)
        #expect(flow.step == .sources)
        #expect(flow.selectedProfile == profile)
        _ = flow.advance(guest)
        #expect(flow.step == .tracking)
        flow.back()
        #expect(flow.step == .sources)
        flow.back()
        #expect(flow.step == .profile)
        #expect(flow.selectedProfile == nil)
        flow.back()
        #expect(flow.step == .account)
        for _ in 0..<3 { _ = flow.advance(guest) }
        #expect(flow.step == .tracking)
        let end = flow.advance(guest)
        #expect(end == .finish)
    }

    @Test func optionalStepsMayBeSkippedOnlyForTheCurrentAccount() {
        var flow = OnboardingFlow()
        let signedOut = OnboardingAccess(owner: nil, profile: profile, restoring: false)
        let noAccount = flow.skip(signedOut)
        #expect(noAccount == .stay)
        flow.reconcile(guest)
        _ = flow.advance(guest)
        let noSources = flow.skip(guest)
        #expect(noSources == .stay)
        #expect(flow.step == .tracking)
        let later = flow.skip(guest)
        #expect(later == .finish)
        let stale = flow.skip(OnboardingAccess(owner: "new", profile: profile, restoring: false))
        #expect(stale == .stay)
        #expect(flow.step == .profile)
        #expect(flow.selectedProfile == nil)
    }

    @Test @MainActor func neitherRemoteNorLocalPINCanBeSkippedIntoServices() {
        for locked in [Profile(name: "Local", pin: "0000"), Profile(name: "Restored", profileIndex: 1, pinEnabled: true)] {
            var flow = OnboardingFlow()
            let allowed = AppGateView.mayEnter(profile: locked, confirmedID: nil, profileCount: 1, rememberLast: true)
            let before = OnboardingAccess(owner: "fixture", profile: allowed ? locked.id : nil, restoring: false)
            flow.reconcile(before)
            let result = flow.advance(before)
            #expect(result == .chooseProfile)
            #expect(flow.step == .profile)
            #expect(flow.selectedProfile == nil)
            let entered = AppGateView.mayEnter(profile: locked, confirmedID: locked.id, profileCount: 2, rememberLast: false)
            let after = OnboardingAccess(owner: "fixture", profile: entered ? locked.id : nil, restoring: false)
            _ = flow.advance(after)
            #expect(flow.step == .sources)
            #expect(flow.visibleStep(before) == .profile)
            let lost = flow.advance(before)
            #expect(lost == .stay)
            #expect(flow.selectedProfile == nil)
        }
    }

    @Test func aNewOwnerOrProfileCannotSeeOrFinishTheOldTrackingStep() {
        for next in [
            OnboardingAccess(owner: "other", profile: profile, restoring: false),
            OnboardingAccess(owner: "local-fixture", profile: UUID(), restoring: false),
            OnboardingAccess(owner: "local-fixture", profile: profile, restoring: true),
            OnboardingAccess(owner: "local-fixture", profile: nil, restoring: false)
        ] {
            var flow = OnboardingFlow()
            flow.reconcile(guest)
            _ = flow.advance(guest)
            _ = flow.advance(guest)
            #expect(flow.visibleStep(guest) == .tracking)
            #expect(flow.visibleStep(next) == .profile)
            let result = flow.advance(next)
            #expect(result == .stay)
            #expect(flow.selectedProfile == nil)
        }
    }

    @Test func lostAuthAndIncompleteRestoresStayBehindTheGate() {
        var flow = OnboardingFlow()
        flow.reconcile(guest)
        let restoring = OnboardingAccess(owner: guest.owner, profile: profile, restoring: true)
        let result = flow.advance(restoring)
        #expect(result == .stay)
        #expect(flow.step == .profile)
        _ = flow.advance(guest)
        let signedOut = OnboardingAccess(owner: nil, profile: profile, restoring: false)
        #expect(flow.visibleStep(signedOut) == .account)
        flow.reconcile(signedOut)
        _ = flow.advance(signedOut)
        #expect(flow.step == .account)
        #expect(flow.selectedProfile == nil)
    }

    @Test func sourceSummaryCountsOnlyEnabledAndDiscoverableOptions() {
        var source = InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json",
                                    manifest: AddonManifest(id: "fixture", name: "Fixture",
                                        resources: [AddonResource(name: "stream")],
                                        catalogs: [AddonCatalog(type: "movie", id: "top"),
                                                   AddonCatalog(type: "series", id: "other")]))
        source.catalogsEnabled = ["movie/top"]
        var disabled = source
        disabled.enabled = false
        let summary = OnboardingSources(addons: [source, disabled], debrid: DebridSettings())
        #expect(summary.installed == 2)
        #expect(summary.enabled == 1)
        #expect(summary.catalogs == 1)
        #expect(summary.streamSources == 1)
        #expect(!summary.torBoxConfigured)
        #expect(!summary.cached)
        #expect(summary.resolver == nil)
    }

    @Test func storedConfigurationDoesNotClaimAResolverIsEnabled() {
        let disabled = DebridSettings(enabled: false, torboxAPIKey: "fixture")
        let summary = OnboardingSources(addons: [], debrid: disabled)
        #expect(summary.torBoxConfigured)
        #expect(summary.resolver == nil)
        #expect(!summary.cached)
        #expect(summary.installed == 0)
        let enabled = OnboardingSources(addons: [], debrid: DebridSettings(enabled: true, torboxAPIKey: "fixture"))
        #expect(enabled.resolver == "TorBox")
        #expect(enabled.cached)
    }

    @Test func geometryMatchesTheApprovedDesktopAndStacksAtNarrowWidths() {
        let desktop = OnboardingLayout(CGSize(width: 1440, height: 900))
        #expect(desktop.leading == 104)
        #expect(desktop.top == 150)
        #expect(desktop.controls == 520)
        let inspectorX = desktop.leading + desktop.controls + desktop.gap
        #expect(inspectorX == 720)
        #expect(desktop.outcome == 680)
        let compact = OnboardingLayout(CGSize(width: 1024, height: 680))
        #expect(compact.wide)
        #expect(compact.outcome >= 360)
        #expect(compact.controls >= 400)
        let narrow = OnboardingLayout(CGSize(width: 390, height: 844))
        #expect(!narrow.wide)
        #expect(narrow.controls == 342)
        #expect(narrow.outcome == narrow.controls)
    }

    @Test func decorativeCoversAreDistinctPublicIdentifiers() {
        let urls = OnboardingPoster.covers.compactMap(\.publicURL)
        #expect(urls.count == OnboardingPoster.covers.count)
        #expect(Set(urls).count == urls.count)
        #expect(urls.allSatisfy { ImageURLSizer.isPublicTMDBAsset($0) })
    }
}
