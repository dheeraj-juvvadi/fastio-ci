import AppKit
import Combine
import Foundation

/// A grant belongs to one unlocked profile. New grants are deliberately
/// ephemeral. Changing level creates a new listener and cancels old requests.
@MainActor
final class AgentControl: ObservableObject {
    static let shared = AgentControl()

    @Published private(set) var access: AgentAccess = .off
    /// Adding downloads and other costly actions. Off unless chosen for this grant.
    @Published private(set) var allowsCostly = false
    @Published private(set) var problem: String?
    @Published private(set) var expiresAt: Date?
    private var server: AgentServer?
    private var subscription: AnyCancellable?
    private var gate: AnyCancellable?
    private var account: AnyCancellable?
    private var screen: AnyCancellable?
    private var userSession: AnyCancellable?
    private var expiry: Task<Void, Never>?
    private var profileID: UUID?
    private var grant: AgentGrant?
    private var router: AgentRouter?
    private var running: [UUID: Task<Data, Never>] = [:]
    private static var fileURL: URL { StoreLocation.directory.appendingPathComponent("agent-control.json") }

    func start() {
        guard subscription == nil else { return }
        subscription = Settings.shared.$activeProfileID.removeDuplicates().sink { [weak self] id in
            self?.activate(id)
        }
        gate = AppNavigator.shared.$tab.removeDuplicates().dropFirst().sink { [weak self] tab in
            if tab == nil { self?.closeGrant() }
        }
        account = AuthStore.shared.$state.map(\.userId).removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.closeGrant()
        }
    }

    private func activate(_ id: UUID?) {
        closeGrant()
        profileID = id
        // The command set has expanded. Do not turn a saved legacy grant
        // into a new listener on launch. Only the separate synthetic store
        // accepts a fixture grant, without ever reading the normal profile.
        guard Self.isolatedStore, let id,
              let existing = Self.load()[id.uuidString]?.migrated(isolatedStore: true),
              existing.access != .off else { return }
        setAccess(existing.access, duration: .hour, costly: existing.costly)
    }

    private static var isolatedStore: Bool { IsolatedRun.isActive && StoreLocation.overrideDirectory != nil }

    /// `costly` is honoured only with full control and lasts for this grant.
    func setAccess(_ value: AgentAccess, duration: AgentDuration = .hour, costly: Bool = false) {
        guard let profileID else { return }
        closeGrant()
        var saved = Self.load()
        if saved.removeValue(forKey: profileID.uuidString) != nil {
            do { try JSONEncoder().encode(saved).write(to: Self.fileURL, options: .atomic) }
            catch {
                problem = "Could not clear the previous permission. Access is off for this session."
                return
            }
        }
        guard value != .off else { return }
        let next = AgentGrant(profile: profileID, access: value, duration: duration, costly: costly)
        let id = next.id
        let server = AgentServer(url: AgentProtocol.socketURL) { line in
            await AgentControl.shared.handle(line, grantID: id)
        }
        do {
            try server.start()
        } catch AgentServer.StartError.inUse {
            problem = "Another copy of Fastio is already answering."
            return
        } catch {
            problem = "The control socket could not be opened."
            return
        }
        self.server = server
        grant = next
        router = AgentRouter(authorized: { [weak self] in self?.allows(id) == true })
        access = value
        if allowsCostly != next.costly { allowsCostly = next.costly }
        screen = WalkAwaySignals.listen { [weak self] signal in
            if signal == .lock, self?.grant?.id == id { self?.closeGrant() }
        }
        userSession = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                if self?.grant?.id == id { self?.closeGrant() }
            }
        if let deadline = next.deadline {
            expiresAt = Date().addingTimeInterval(Double(duration.rawValue))
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if self?.grant?.id == id { self?.closeGrant() }
            }
        }
    }

    static func load() -> [String: AgentLegacyRecord] {
        guard let data = try? Data(contentsOf: fileURL), data.count <= 64 * 1024 else { return [:] }
        return AgentLegacyRecord.decodeAll(data)
    }

    private func allows(_ id: UUID) -> Bool {
        grant?.permits(id, profile: Settings.shared.activeProfileID) == true
    }

    private func closeGrant() {
        grant = nil
        expiry?.cancel()
        expiry = nil
        screen = nil
        userSession = nil
        server?.stop()
        server = nil
        router = nil
        for task in running.values { task.cancel() }
        running.removeAll()
        if access != .off { access = .off }
        if allowsCostly { allowsCostly = false }
        if expiresAt != nil { expiresAt = nil }
        if problem != nil { problem = nil }
    }

    private func handle(_ line: Data, grantID: UUID) async -> Data {
        let denied = AgentError(code: .denied, message: "This grant has ended. Ask the user to allow access again.")
        guard let router, allows(grantID) else { return AgentReply.failure(id: "", denied) }
        let job = UUID()
        let task = Task { @MainActor [weak self] in
            var id = ""
            do {
                guard let self, self.allows(grantID), !Task.isCancelled else { throw denied }
                let request = try AgentRequest.parse(line)
                id = request.id
                guard let grant = self.grant, grant.id == grantID else { throw denied }
                let result = try await router.run(request, grant: grant)
                guard self.allows(grantID), !Task.isCancelled else { throw denied }
                return AgentReply.success(id: id, result)
            } catch let error as AgentError {
                return AgentReply.failure(id: id, error)
            } catch is CancellationError {
                return AgentReply.failure(id: id, denied)
            } catch {
                return AgentReply.failure(id: id, AgentError(code: .failed, message: "The command failed."))
            }
        }
        running[job] = task
        defer { running[job] = nil }
        return await task.value
    }
}

// MARK: - What the shell shows, and what it is asked to show

/// The seam between the router and the views: pages report where they are, and
/// pick up requests through the same state their own buttons use.
@MainActor
final class AppNavigator: ObservableObject {
    static let shared = AppNavigator()

    /// Reported by AppShell; nil while the gate or the profile picker is up.
    @Published var tab: AppTab?
    /// Titles open on top of the tab, outermost first.
    @Published private(set) var openTitles: [MediaItem] = []

    @Published var addonInvitation: (profile: UUID, address: URL)?
    @Published var partyInvitation: (profile: UUID, code: String)?
    @Published var requestedTab: AppTab?
    @Published var requestedTitle: TitleRequest?
    @Published var requestedSettings: SettingsRoute?
    @Published var requestedQuery: String?
    @Published var backRequests = 0

    struct TitleRequest: Equatable {
        let id = UUID()
        let item: MediaItem
    }

    func opened(_ item: MediaItem) { openTitles.append(item) }
    func closed(_ item: MediaItem) {
        if let index = openTitles.lastIndex(where: { $0.id == item.id }) { openTitles.remove(at: index) }
    }
}
