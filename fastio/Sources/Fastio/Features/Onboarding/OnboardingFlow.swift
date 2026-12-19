import Combine
import Foundation

/// Opt in only from the normal app launch, before Settings creates a default
/// profile. An existing local store, even a signed-out one, keeps its old gate.
@MainActor
final class OnboardingLaunch: ObservableObject {
    static let shared = OnboardingLaunch()
    @Published private(set) var isPresented = false
    private static let completedKey = "fastio.onboarding.completed"
    private var prepared = false

    private init() {}

    func prepare() {
        guard !prepared else { return }
        prepared = true
        guard Self.isOrdinaryLaunch(arguments: ProcessInfo.processInfo.arguments,
                                    overridden: StoreLocation.overrideDirectory != nil),
              NSClassFromString("XCTestCase") == nil else { return }
        let existing = FileManager.default.fileExists(atPath: StoreLocation.directory.path)
        guard Self.needsSetup(existingStore: existing, completed: UserDefaults.standard.bool(forKey: Self.completedKey),
                              session: AuthStore.shared.state) else { return }
        isPresented = true
    }

    static func needsSetup(existingStore: Bool, completed: Bool, session: @autoclosure () -> AuthState) -> Bool {
        !existingStore && !completed && session() == .unauthenticated
    }

    nonisolated static func isOrdinaryLaunch(arguments: [String], overridden: Bool) -> Bool {
        !overridden && !arguments.dropFirst().contains { argument in
            argument.hasPrefix("--fastio-") || argument.hasPrefix("--bench")
        }
    }

    func finish() {
        guard isPresented else { return }
        UserDefaults.standard.set(true, forKey: Self.completedKey)
        isPresented = false
    }
}

enum OnboardingStep: Int, CaseIterable {
    case account = 1, profile, sources, tracking

    var title: String {
        switch self {
        case .account: "Fastio"
        case .profile: "Profile"
        case .sources: "Sources"
        case .tracking: "Tracking"
        }
    }
}

/// No credentials or draft values are retained by navigation. The shell's
/// actual PIN and profile eligibility check supplies the permitted profile.
struct OnboardingAccess: Equatable {
    let owner: String?
    let profile: UUID?
    let restoring: Bool

    var availableProfile: UUID? {
        guard let owner, !owner.isEmpty, !restoring else { return nil }
        return profile
    }
}

struct OnboardingFlow: Equatable {
    enum Result: Equatable { case stay, chooseProfile, finish }

    private(set) var step = OnboardingStep.account
    private(set) var selectedProfile: UUID?
    private var owner: String?

    /// Resolve the safe view synchronously. A SwiftUI onChange may run a
    /// frame later, including while an account restore replaces the profile.
    func visibleStep(_ access: OnboardingAccess) -> OnboardingStep {
        guard let account = access.owner, !account.isEmpty else { return .account }
        if owner != account { return .profile }
        guard step == .sources || step == .tracking else { return step }
        guard let profile = access.availableProfile, selectedProfile == profile else { return .profile }
        return step
    }

    mutating func reconcile(_ access: OnboardingAccess) {
        step = visibleStep(access)
        owner = access.owner
        if step == .account || step == .profile { selectedProfile = nil }
    }

    mutating func advance(_ access: OnboardingAccess) -> Result {
        let before = step
        reconcile(access)
        guard before == step, let owner, !owner.isEmpty else { return .stay }
        switch step {
        case .account:
            step = .profile
        case .profile:
            guard !access.restoring else { return .stay }
            guard let profile = access.availableProfile else { return .chooseProfile }
            selectedProfile = profile
            step = .sources
        case .sources:
            step = .tracking
        case .tracking:
            return .finish
        }
        return .stay
    }

    /// A source skip advances one step. Other skips return to AppGate,
    /// keeping profile selection and unlock fully under its control.
    mutating func skip(_ access: OnboardingAccess) -> Result {
        guard let owner, owner == access.owner, !owner.isEmpty, visibleStep(access) == step else {
            reconcile(access)
            return .stay
        }
        return step == .sources ? advance(access) : .finish
    }

    mutating func back() {
        switch step {
        case .account: break
        case .profile: step = .account
        case .sources:
            selectedProfile = nil
            step = .profile
        case .tracking: step = .sources
        }
    }
}

/// Only safe display values leave the service stores.
struct OnboardingSources {
    let installed: Int
    let enabled: Int
    let catalogs: Int
    let streamSources: Int
    let torBoxConfigured: Bool
    let resolver: String?
    let cached: Bool

    init(addons: [InstalledAddon], debrid: DebridSettings) {
        let active = addons.filter(\.enabled)
        installed = addons.count
        enabled = active.count
        catalogs = HomeCatalogSection.sections(addons: active).count
        streamSources = active.filter { $0.serves("stream") }.count
        torBoxConfigured = !debrid.apiKey(for: "torbox").isEmpty
        resolver = debrid.enabled && debrid.hasCredentials
            ? DebridSettings.providers.first(where: { $0.id == debrid.providerID })?.displayName : nil
        cached = resolver != nil && debrid.useCachedStreams
    }
}
