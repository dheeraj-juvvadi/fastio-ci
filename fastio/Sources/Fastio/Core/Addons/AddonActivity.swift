import Foundation
import Combine
import CryptoKit

enum AddonActivityKind: String, Codable, CaseIterable { case player, library }

struct AddonActivity: Equatable {
    let kind: AddonActivityKind
    let type: String
    let id: String
    let action: String
    var videos: [String] = []
    var positionMS: Int64?
    var durationMS: Int64?

    var valid: Bool {
        func safe(_ value: String) -> Bool {
            !value.isEmpty && value != "." && value != ".." && !value.hasPrefix("srv1:")
                && !value.contains("/") && !value.contains("?") && !value.contains("#")
                && !value.contains(where: { $0.isNewline })
        }
        return safe(type) && safe(id) && videos.allSatisfy(safe)
    }

    func request(for addon: InstalledAddon) -> URLRequest? {
        guard valid, let client = addon.makeClient() else { return nil }
        var pairs = [("action", action)]
        if let positionMS { pairs.append(("currentTime", String(max(0, positionMS)))) }
        if let durationMS { pairs.append(("duration", String(max(0, durationMS)))) }
        if !videos.isEmpty { pairs.append(("videoId", videos.joined(separator: ","))) }
        let encode = AddonClient.percentEncodeQueryComponent
        let extra = pairs.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
        guard let url = client.makeURL(path: "\(kind.rawValue)/\(encode(type))/\(encode(id))/\(extra).json") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }
}

extension InstalledAddon {
    var activityKinds: Set<AddonActivityKind> {
        Set(manifest?.resources.compactMap { AddonActivityKind(rawValue: $0.name) } ?? [])
    }

    /// Restrict a grant to this manifest ID, exact configured transport and the
    /// declared event resources' effective types and ID prefixes. Version-only
    /// changes do not interrupt a user's explicit choice.
    var activitySignature: String? {
        guard let manifest, !activityKinds.isEmpty, let client = makeClient() else { return nil }
        let rules = manifest.resources.filter { AddonActivityKind(rawValue: $0.name) != nil }.map {
            [[$0.name], ($0.types ?? manifest.types).sorted(), ($0.idPrefixes ?? manifest.idPrefixes ?? []).sorted()]
        }.map { (try? JSONEncoder().encode($0).base64EncodedString()) ?? "" }.sorted()
        let fields: [Any] = [client.manifestURL.absoluteString, manifest.id, rules]
        guard JSONSerialization.isValidJSONObject(fields), let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func receives(_ activity: AddonActivity) -> Bool {
        guard enabled, activity.valid, let manifest else { return false }
        return manifest.resources.contains { resource in
            let prefixes = resource.idPrefixes ?? manifest.idPrefixes ?? []
            return resource.name == activity.kind.rawValue
                && (resource.types ?? manifest.types).contains(activity.type)
                && (prefixes.isEmpty || prefixes.contains(where: { !$0.isEmpty && activity.id.hasPrefix($0) }))
        }
    }
}

private final class ActivityRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class AddonActivityCenter: ObservableObject {
    struct Grant: Codable, Equatable { let signature: String; let kinds: Set<AddonActivityKind>; let nonce: UUID }
    private struct Target: Hashable { let profile: UUID; let addon: UUID }
    private struct Pending { let grant: Grant; var event: AddonActivity }
    typealias Scope = () -> (UUID?, [InstalledAddon])
    static let shared = AddonActivityCenter(scope: { (Settings.shared.activeProfileID, Settings.shared.addons) })
    private let scope: Scope
    private let directory: (UUID) -> URL
    private let send: (URLRequest) async -> Void
    private var grants: [UUID: Grant] = [:]
    private var loadedProfile: UUID?
    private var sessionDenials = Set<Target>()
    private var queues: [Target: [Pending]] = [:]
    private var workers: [Target: (id: UUID, task: Task<Void, Never>)] = [:]
    private let suppressProductionEvents: Bool
    @Published private(set) var revision = 0
    @Published private(set) var storageError: String?

    init(scope: @escaping Scope, directory: @escaping (UUID) -> URL = {
        ProfileLibraryStorage.file("addon-activity-consent", profileID: $0)
    }, send: ((URLRequest) async -> Void)? = nil) {
        self.scope = scope; self.directory = directory
        suppressProductionEvents = send == nil && (ProcessInfo.processInfo.processName.lowercased().contains("xctest")
            || NSClassFromString("XCTestCase") != nil || SnapshotHarness.isActive || IsolatedRun.isActive
            || OfflinePlaybackHarness.isActive || StartupPlaybackHarness.isActive)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false; configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ActivityRedirectPolicy(), delegateQueue: nil)
        self.send = send ?? { request in
            // Event endpoints are write-only from the app's perspective.
            _ = try? await session.bytes(for: request)
        }
    }

    private func load(_ id: UUID) {
        guard loadedProfile != id else { return }
        loadedProfile = id
        grants = (try? JSONDecoder().decode([UUID: Grant].self, from: Data(contentsOf: directory(id)))) ?? [:]
        for target in sessionDenials where target.profile == id { grants.removeValue(forKey: target.addon) }
    }

    func allowed(_ addon: InstalledAddon, profile: UUID) -> Set<AddonActivityKind> {
        load(profile)
        guard let grant = grants[addon.id], grant.signature == addon.activitySignature else { return [] }
        return grant.kinds.intersection(addon.activityKinds)
    }

    @discardableResult func set(_ permissions: Set<AddonActivityKind>, addon: InstalledAddon, profile: UUID) -> Bool {
        let (current, installed) = scope()
        guard current == profile, let signature = addon.activitySignature,
              installed.contains(where: { $0.id == addon.id && $0.activitySignature == signature }) else { return false }
        load(profile)
        let allowed = permissions.intersection(addon.activityKinds)
        var next = grants
        next[addon.id] = allowed.isEmpty ? nil : Grant(signature: signature, kinds: allowed, nonce: UUID())
        let file = directory(profile)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        } catch {
            grants[addon.id] = nil
            sessionDenials.insert(Target(profile: profile, addon: addon.id))
            stop(Target(profile: profile, addon: addon.id))
            revision += 1
            storageError = "Sharing is off for this session. Permissions could not be saved to disk."
            return false
        }
        sessionDenials.remove(Target(profile: profile, addon: addon.id))
        grants = next; revision += 1; storageError = nil
        stop(Target(profile: profile, addon: addon.id))
        return true
    }

    func invalidate(installation: UUID, profiles: [UUID], revoke: Bool) {
        for profile in profiles {
            let target = Target(profile: profile, addon: installation)
            stop(target)
            if revoke {
                load(profile)
                guard grants.removeValue(forKey: installation) != nil else { continue }
                do { try JSONEncoder().encode(grants).write(to: directory(profile), options: .atomic) }
                catch {
                    sessionDenials.insert(target)
                    storageError = "Could not remove stored permissions. Activity sharing is off for this session."
                }
                revision += 1
            }
        }
    }

    nonisolated static func changedInstallation(_ id: UUID, profiles: [UUID], revoke: Bool) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            if !shared.suppressProductionEvents { shared.invalidate(installation: id, profiles: profiles, revoke: revoke) }
        }
    }

    func emit(_ event: AddonActivity, profile: UUID) {
        guard !suppressProductionEvents else { return }
        let (current, installed) = scope()
        guard current == profile, event.valid else { return }
        load(profile)
        var transports = Set<String>()
        for addon in installed where addon.receives(event) {
            guard let grant = grants[addon.id], grant.signature == addon.activitySignature,
                  grant.kinds.contains(event.kind), let canonical = addon.makeClient()?.manifestURL.absoluteString,
                  transports.insert(canonical).inserted else { continue }
            let target = Target(profile: profile, addon: addon.id)
            var queue = queues[target] ?? []
            if !event.videos.isEmpty, let last = queue.last, last.grant == grant,
               last.event.id == event.id, last.event.type == event.type, last.event.action == event.action,
               last.event.videos.count + event.videos.count <= 100 {
                var seen = Set(last.event.videos)
                queue[queue.count - 1].event.videos += event.videos.filter { seen.insert($0).inserted }
            } else if queue.count < 200 { queue.append(Pending(grant: grant, event: event)) }
            queues[target] = queue
            if workers[target] == nil {
                let id = UUID()
                workers[target] = (id, Task { [weak self] in await self?.drain(target, worker: id) })
            }
        }
    }

    private func stop(_ target: Target) {
        workers.removeValue(forKey: target)?.task.cancel()
        queues[target] = nil
    }

    func discardQueued(profile: UUID) {
        for key in Array(workers.keys) where key.profile == profile { stop(key) }
    }

    nonisolated static func switched(from oldProfile: UUID?) {
        guard let oldProfile, Thread.isMainThread else { return }
        MainActor.assumeIsolated { shared.discardQueued(profile: oldProfile) }
    }

    private func drain(_ target: Target, worker: UUID) async {
        defer { if workers[target]?.id == worker { workers[target] = nil; queues[target] = nil } }
        while !Task.isCancelled, workers[target]?.id == worker, var queue = queues[target], !queue.isEmpty {
            let delivery = queue.removeFirst(); queues[target] = queue
            let (current, installed) = scope()
            guard current == target.profile else { return }
            load(target.profile)
            guard grants[target.addon] == delivery.grant,
                  let addon = installed.first(where: { $0.id == target.addon }),
                  addon.activitySignature == delivery.grant.signature,
                  addon.receives(delivery.event), let request = delivery.event.request(for: addon) else { continue }
            await send(request)
        }
    }

    /// These existing stores are synchronous. Capture consent on the thread
    /// which owns the profile; never defer an unscoped event into another user.
    nonisolated static func record(_ event: AddonActivity, ownerFile: URL, library: Bool = false) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            guard !shared.suppressProductionEvents, let profile = Settings.shared.activeProfileID else { return }
            let expected = library ? ProfileLibraryStorage.file("library", profileID: profile)
                : Settings.historyFile(profileKey: profile.uuidString)
            guard ownerFile == expected else { return }
            shared.emit(event, profile: profile)
        }
    }
}

/// One instance per player session; buffering, duplicate first-frame notices,
/// reconnects and repeated observations of the same pause state are silent.
struct AddonPlayerActivity {
    private var playing: Bool?
    mutating func transition(to next: Bool?) -> String? {
        if next == nil {
            guard playing != nil else { return nil }
            playing = nil; return "stop"
        }
        guard playing != next, playing != nil || next == true else { return nil }
        playing = next
        return next == true ? "start" : "pause"
    }

    @MainActor mutating func emit(_ next: Bool?, identity: PlaybackIdentity, profile: UUID?,
                                  position: Double, duration: Double) {
        guard let profile, Settings.shared.activeProfileID == profile,
              let id = identity.addonEventID, let action = transition(to: next) else { return }
        func milliseconds(_ seconds: Double) -> Int64 {
            seconds.isFinite ? Int64(min(Double(Int64.max / 2), max(0, seconds * 1000))) : 0
        }
        AddonActivityCenter.shared.emit(.init(kind: .player, type: identity.mediaType.rawValue, id: id,
            action: action, positionMS: milliseconds(position), durationMS: milliseconds(duration)), profile: profile)
    }
}
