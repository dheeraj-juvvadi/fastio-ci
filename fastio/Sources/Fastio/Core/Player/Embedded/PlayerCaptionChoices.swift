import Foundation

@MainActor
final class PlayerCaptionChoices: ObservableObject {
    typealias Entry = PlayerMenuPayload.Entry
    struct Choice {
        let caption: AddonCaption
        let entry: Entry
    }
    private(set) var choices: [Choice] = []
    private let cloud: CloudCaptionSource?
    private var cloudFiles: [DebridFile] = []
    private var cloudLookup: Task<Void, Never>?
    private var cloudLabel: String?
    private var seen = Set<URL>()
    private var providers: [InstalledAddon] = []
    private let request: AddonCaptionRequest?
    private let profile: UUID?
    private let files: CaptionFiles
    private var lookup: Task<Void, Never>?
    private var selection: Task<Void, Never>?
    private var selectionID = UUID()
    private var lookupLabel: String?
    private var status: String?
    var changed: () -> Void = {}
    var install: (URL, String, String) -> Void = { _, _, _ in }

    init(identity: PlaybackIdentity, settings: Settings, files: CaptionFiles = CaptionFiles()) {
        cloud = identity.cloudCaptions
        request = identity.captionRequest
        self.files = files
        profile = settings.activeProfileID
        if let request {
            providers = settings.addons.filter {
                $0.enabled && $0.manifest?.supports(resource: "subtitles", type: request.type, id: request.videoID) == true
            }
            if !providers.isEmpty { lookupLabel = "Find addon subtitles" }
        }
        if let cloud {
            if let known = cloud.knownFiles { cloudFiles = cloud.matchingFiles(known) }
            else { cloudLabel = "Find subtitles in this torrent" }
        }
        append(identity.sourceCaptions, provider: "Included with this source")
    }

    var entries: [Entry] {
        let local = cloudFiles.map { Entry(id: "cloud-caption-\($0.id)",
            name: ($0.name as NSString).lastPathComponent, meta: "TorBox file", selected: false) }
        let actions = [lookupLabel.map { Entry(id: lookup == nil ? "find-captions" : nil, name: $0, meta: nil, selected: false) },
            cloudLabel.map { Entry(id: cloudLookup == nil ? "find-cloud-captions" : nil, name: $0, meta: nil, selected: false) },
            status.map { Entry(id: nil, name: $0, meta: nil, selected: false) }].compactMap { $0 }
        return local + choices.map(\.entry) + actions
    }

    private var cloudClient: TorBoxClient? {
        let key = Settings.shared.debrid.torboxAPIKey
        guard let cloud, !key.isEmpty, profile == Settings.shared.activeProfileID,
              DownloadItem.identity(for: key) == cloud.account else { return nil }
        return TorBoxClient(apiKey: key)
    }

    private func discoverCloud() {
        guard cloudLookup == nil, let cloud, let client = cloudClient else { return }
        cloudLabel = "Finding torrent subtitles…"
        cloudLookup = Task { [weak self] in
            do {
                let torrent = try await client.torrent(torrentID: cloud.torrentID)
                guard let self, !Task.isCancelled, self.cloudClient != nil else { return }
                self.cloudFiles = torrent?.id == cloud.torrentID ? cloud.matchingFiles(torrent?.files ?? []) : []
                self.cloudLabel = nil
                if self.cloudFiles.isEmpty { self.status = "No matching subtitle files in this torrent" }
            } catch {
                self?.cloudLabel = "Retry torrent subtitle lookup"
            }
            self?.cloudLookup = nil
            self?.changed()
        }
        changed()
    }

    func handle(_ id: String) -> Bool {
        if id == "find-captions" { discover(); return true }
        if id == "find-cloud-captions" { discoverCloud(); return true }
        if let choice = choices.first(where: { $0.entry.id == id }), let url = choice.caption.remoteURL {
            select(name: choice.caption.label, language: choice.caption.lang, isCloud: false) { url }
        } else if let file = cloudFiles.first(where: { "cloud-caption-\($0.id)" == id }),
                  let cloud, let client = cloudClient {
            select(name: (file.name as NSString).lastPathComponent, language: "", isCloud: true) {
                try await client.requestDownloadURL(torrentID: cloud.torrentID, fileID: file.id)
            }
        } else { return false }
        return true
    }

    private func select(name: String, language: String, isCloud: Bool, resolve: @escaping () async throws -> URL) {
        cancelSelection()
        guard profile == Settings.shared.activeProfileID else { return }
        let selectionID = self.selectionID
        status = "Opening subtitles…"
        changed()
        selection = Task { [weak self, files] in
            do {
                let url = try await resolve()
                try Task.checkCancellation()
                let file = try await files.file(for: url, cloudTransfer: isCloud)
                guard let self, !Task.isCancelled, self.selectionID == selectionID,
                      self.profile == Settings.shared.activeProfileID, !isCloud || self.cloudClient != nil else { return }
                self.status = nil
                self.install(file, name, language)
                self.changed()
            } catch {
                guard let self, !Task.isCancelled, self.selectionID == selectionID else { return }
                self.status = "Couldn’t open these subtitles. Choose another or try again."
                self.changed()
            }
        }
    }

    private func append(_ items: [AddonCaption], provider: String) {
        for item in items {
            guard choices.count < 250 else { break }
            guard let url = item.remoteURL, seen.insert(url).inserted else { continue }
            let title = item.id.flatMap { id in
                id == item.lang || id.contains("://") || id.count > 64 ? nil : id
            }
            let detail = [provider, title].compactMap { $0 }.joined(separator: " · ")
            choices.append(Choice(caption: item, entry: Entry(id: "caption-\(choices.count)",
                name: item.label, meta: detail, selected: false)))
        }
    }

    private func discover() {
        guard lookup == nil, let request, profile == Settings.shared.activeProfileID else { return }
        let retry = lookupLabel == "Retry unavailable subtitle addons"
        lookupLabel = "Finding subtitles…"
        let addons = providers
        lookup = Task { [weak self] in
            var failures: [InstalledAddon] = []
            await withTaskGroup(of: (InstalledAddon, [AddonCaption]?).self) { group in
                var pending = addons.makeIterator()
                func enqueue() {
                    guard let addon = pending.next() else { return }
                    group.addTask {
                        let captions = try? await addon.makeClient()?.subtitles(request, retry: retry)
                        return (addon, captions)
                    }
                }
                for _ in 0..<min(4, addons.count) { enqueue() }
                for await (addon, items) in group {
                    guard let self, !Task.isCancelled, self.profile == Settings.shared.activeProfileID else {
                        group.cancelAll()
                        return
                    }
                    if let items { self.append(items, provider: addon.name); self.changed() }
                    else { failures.append(addon) }
                    enqueue()
                }
            }
            guard let self, !Task.isCancelled, self.profile == Settings.shared.activeProfileID else { return }
            self.lookup = nil
            self.providers = failures
            self.lookupLabel = failures.isEmpty ? nil : "Retry unavailable subtitle addons"
            if self.choices.isEmpty && failures.isEmpty { self.status = "No addon subtitles found" }
            self.changed()
        }
        changed()
    }

    func cancelSelection() {
        selectionID = UUID()
        selection?.cancel()
        selection = nil
        status = nil
    }

    deinit { lookup?.cancel(); cloudLookup?.cancel(); selection?.cancel() }
}
