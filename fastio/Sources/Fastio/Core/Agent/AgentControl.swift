import Foundation
import Combine

// MARK: - Access, per profile

@MainActor
final class AgentControl: ObservableObject {
    static let shared = AgentControl()

    @Published private(set) var access: AgentAccess = .off
    @Published private(set) var problem: String?
    private var server: AgentServer?
    private var subscription: AnyCancellable?
    private var profileID: UUID?
    private(set) lazy var router = AgentRouter()

    private static var fileURL: URL { StoreLocation.directory.appendingPathComponent("agent-control.json") }

    func start() {
        guard subscription == nil else { return }
        subscription = Settings.shared.$activeProfileID.removeDuplicates().sink { [weak self] id in self?.activate(id) }
    }

    private func activate(_ id: UUID?) {
        if profileID != id { router = AgentRouter() }
        profileID = id
        access = id.map { Self.load()[$0.uuidString] ?? .off } ?? .off
        apply()
    }

    func setAccess(_ value: AgentAccess) {
        guard let profileID, value != access else { return }
        access = value
        var all = Self.load()
        all[profileID.uuidString] = value
        do {
            try FileManager.default.createDirectory(at: StoreLocation.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: Self.fileURL, options: .atomic)
        } catch { problem = "The choice could not be saved." }
        apply()
    }

    static func load() -> [String: AgentAccess] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONDecoder().decode([String: AgentAccess].self, from: data)) ?? [:]
    }

    private func apply() {
        guard access != .off else {
            server?.stop()
            server = nil
            problem = nil
            return
        }
        guard server == nil else { return }
        let server = AgentServer(url: AgentProtocol.socketURL) { line in
            await AgentControl.shared.handle(line)
        }
        do {
            try server.start()
            self.server = server
            problem = nil
        } catch AgentServer.StartError.inUse {
            problem = "Another copy of Fastio is already answering."
        } catch {
            problem = "The control socket could not be opened."
        }
    }

    func handle(_ line: Data) async -> Data {
        var id = ""
        do {
            let request = try AgentRequest.parse(line)
            id = request.id
            return AgentReply.success(id: id, try await router.run(request, access: access))
        } catch let error as AgentError {
            return AgentReply.failure(id: id, error)
        } catch {
            return AgentReply.failure(id: id, AgentError(code: .failed, message: "The command failed."))
        }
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
