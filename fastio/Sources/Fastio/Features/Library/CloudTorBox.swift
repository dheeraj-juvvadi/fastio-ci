import Foundation

/// Contract references and the UI's deliberate capability limits are in
/// handoff/cloud-codex.md. All requests use CloudLibraryClient's transport
/// (including test doubles) and Fastio's existing TorBox rate budgets.
extension LibraryCloudKind {
    var queueType: String? {
        switch self {
        case .torrent: return "torrent"
        case .usenet: return "usenet"
        case .web: return "webdl"
        case .file: return nil
        }
    }

    var uploadType: String? { self == .web ? "webdownload" : queueType }
}

private struct CloudQueuedDownload: Decodable {
    let id: CloudWireID
    let name, name_override, type, hash, created_at: String?

    func mapped(_ kind: LibraryCloudKind) -> LibraryCloudItem? {
        guard !id.value.isEmpty, let queueType = kind.queueType,
              type == nil || type?.lowercased() == queueType else { return nil }
        let title = [name_override, name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "Queued \(kind.title.lowercased()) #\(id.value)"
        return LibraryCloudItem(kind: kind, providerID: id.value, name: title, status: "queued",
                                ready: false, files: [], hash: hash,
                                activity: .init(created: CloudActivity.date(created_at), inQueue: true))
    }
}

struct CloudExtras: Equatable, Sendable {
    enum AccountState: Equatable, Sendable {
        case disconnected, available(CloudAccount), unauthorized, unavailable
    }
    var account: AccountState = .disconnected
    var queued: [LibraryCloudItem] = []
    var queueFailures: [LibraryCloudKind] = []
    var transfers: [CloudTransfer] = []
    var transfersFailed = false
    var plan: CloudAccount? {
        guard case .available(let plan) = account else { return nil }
        return plan
    }
}

enum CloudControl: String, Sendable {
    case delete, resume, reannounce, start

    var title: String {
        switch self {
        case .delete: return "Remove"
        case .resume: return "Resume"
        case .reannounce: return "Reannounce"
        case .start: return "Start"
        }
    }

    func supports(_ item: LibraryCloudItem) -> Bool {
        guard item.remoteID != nil else { return false }
        if item.activity.inQueue { return self == .delete || self == .start }
        switch self {
        case .delete: return true
        case .resume: return item.kind == .torrent && item.phase == .paused
        case .reannounce: return item.kind == .torrent && item.phase == .stalled
        case .start: return false
        }
    }
}

enum CloudCommand: Sendable {
    case control(CloudControl)
    case tag(String)
    case send(CloudDestination, LibraryCloudFile)
}

enum CloudRequestError: Error, Equatable {
    case unsupported, changed, denied, throttled, rejected, unconfirmed
    static func needsBackoff(_ error: Error) -> Bool {
        (error as? CloudRequestError) == .throttled || error is RateLimiter.WaitError
    }
    var message: String {
        switch self {
        case .unsupported: return "This action is unavailable for this item."
        case .changed: return "The download changed. Refresh and review it again."
        case .denied: return "Check your TorBox account and plan."
        case .throttled: return "TorBox is limiting requests. Try again later."
        case .rejected: return "TorBox declined the request. Check the file or your plan."
        case .unconfirmed: return "Couldn’t confirm the result. Refresh before trying again."
        }
    }
}

extension CloudLibraryClient {
    func cloudExtras(key: String, fresh: Bool = false) async -> CloudExtras {
        guard !key.isEmpty, !Task.isCancelled else { return CloudExtras() }
        var extras = CloudExtras()
        do {
            let response = try await request(CloudEnvelope<CloudAccount>.self, provider: .torbox, path: "user/me", key: key)
            if response.success == true, let account = response.data {
                extras.account = .available(account)
            } else {
                extras.account = .unavailable
            }
        } catch {
            let denied = (error as? URLError)?.code == .userAuthenticationRequired
            if denied || CloudRequestError.needsBackoff(error) {
                extras.account = denied ? .unauthorized : .unavailable
                extras.queueFailures = LibraryCloudProvider.torbox.kinds
                extras.transfersFailed = true
                return extras
            }
            extras.account = .unavailable
        }
        let kinds = LibraryCloudProvider.torbox.kinds
        for (index, kind) in kinds.enumerated() {
            guard !Task.isCancelled else { return extras }
            do { extras.queued += try await queuedDownloads(kind, key: key, fresh: fresh) }
            catch {
                if CloudRequestError.needsBackoff(error) {
                    extras.queueFailures.append(contentsOf: kinds.dropFirst(index))
                    extras.transfersFailed = true
                    return extras
                }
                extras.queueFailures.append(kind)
            }
        }
        guard !Task.isCancelled else { return extras }
        do { extras.transfers = try await transfers(key: key) }
        catch { extras.transfersFailed = true }
        return extras
    }

    func transfers(key: String) async throws -> [CloudTransfer] {
        let result = try await request(CloudEnvelope<[CloudTransfer]>.self, provider: .torbox,
                                       path: "integration/jobs", key: key)
        guard result.success == true, let values = result.data else { throw URLError(.cannotParseResponse) }
        var unique = Set<String>()
        return values.sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
            .filter { !$0.id.isEmpty && unique.insert($0.id).inserted }
    }

    func queuedDownloads(_ kind: LibraryCloudKind, key: String, fresh: Bool = false) async throws -> [LibraryCloudItem] {
        guard let type = kind.queueType else { throw CloudRequestError.unsupported }
        var offset = 0
        var seen = Set<String>()
        var downloads: [LibraryCloudItem] = []
        while true {
            var query = [URLQueryItem(name: "type", value: type), .init(name: "limit", value: "100"),
                         .init(name: "offset", value: String(offset))]
            if fresh { query.append(.init(name: "bypass_cache", value: "true")) }
            let page = try await request(CloudEnvelope<[CloudQueuedDownload]>.self, provider: .torbox,
                                         path: "queued/getqueued", key: key, query: query)
            guard page.success == true, let rows = page.data else { throw URLError(.cannotParseResponse) }
            let previousCount = downloads.count
            for row in rows {
                guard let item = row.mapped(kind) else { throw URLError(.cannotParseResponse) }
                if seen.insert(item.id).inserted { downloads.append(item) }
            }
            if rows.count < 100 { return downloads }
            guard downloads.count > previousCount else { throw URLError(.cannotParseResponse) }
            offset += rows.count
        }
    }

    func currentDownload(_ previous: LibraryCloudItem, key: String) async throws -> LibraryCloudItem {
        guard let id = previous.remoteID, let type = previous.kind.queueType else { throw CloudRequestError.unsupported }
        var query = [URLQueryItem(name: "id", value: String(id)), .init(name: "bypass_cache", value: "true")]
        let item: LibraryCloudItem?
        if previous.activity.inQueue {
            query.append(.init(name: "type", value: type))
            let response = try await request(CloudEnvelope<CloudQueuedDownload>.self, provider: .torbox,
                                             path: "queued/getqueued", key: key, query: query)
            item = response.success == true ? response.data?.mapped(previous.kind) : nil
        } else {
            let response = try await request(CloudEnvelope<TorBoxCloudWireItem>.self, provider: .torbox,
                                             path: previous.kind.rawValue + "/myitem", key: key, query: query)
            item = response.success == true ? response.data?.mapped(kind: previous.kind) : nil
        }
        guard let item, item.id == previous.id else { throw CloudRequestError.changed }
        return item
    }

    /// Each action addresses one verified object. There is deliberately no
    /// account-wide operation, automatic retry or fallback to another id.
    func perform(_ command: CloudCommand, item: LibraryCloudItem, key: String,
                 current: @Sendable () async -> Bool) async throws {
        guard !key.isEmpty, item.remoteID != nil, await current() else { throw CloudRequestError.unsupported }
        try Task.checkCancellation()
        let latest = try await currentDownload(item, key: key)
        guard latest.isSameDownload(as: item), let id = latest.remoteID else { throw CloudRequestError.changed }
        let endpoint: String
        let body: [String: Any]
        var method = "POST"
        switch command {
        case .control(let control):
            guard control.supports(item), control.supports(latest) else { throw CloudRequestError.changed }
            if control == .delete {
                // Never delete a newly completed download with an earlier
                // "remove stalled job" confirmation, or a changed file set.
                guard latest.phase == item.phase, latest.ready == item.ready,
                      latest.occupiesSlot == item.occupiesSlot, latest.files == item.files,
                      latest.activity.tags == item.activity.tags else { throw CloudRequestError.changed }
            }
            let field: String
            if latest.activity.inQueue {
                (endpoint, field) = ("queued/controlqueued", "queued_id")
            } else {
                switch latest.kind {
                case .torrent: (endpoint, field) = ("torrents/controltorrent", "torrent_id")
                case .usenet: (endpoint, field) = ("usenet/controlusenetdownload", "usenet_id")
                case .web: (endpoint, field) = ("webdl/controlwebdownload", "webdl_id")
                case .file: throw CloudRequestError.unsupported
                }
            }
            body = [field: id, "operation": control.rawValue]
        case .tag(let name):
            // The edit API replaces the whole array. Never write if the new
            // read did not include tags. Merge against that read, not the UI.
            guard latest.ready, !latest.activity.inQueue, let tags = latest.activity.tags,
                  let name = CloudTidy.tagName(name) else { throw CloudRequestError.unsupported }
            if tags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return }
            let field: String
            switch latest.kind {
            case .torrent: (endpoint, field) = ("torrents/edittorrent", "torrent_id")
            case .usenet: (endpoint, field) = ("usenet/editusenetdownload", "usenet_download_id")
            case .web: (endpoint, field) = ("webdl/editwebdownload", "webdl_id")
            case .file: throw CloudRequestError.unsupported
            }
            method = "PUT"
            body = [field: id, "tags": tags + [name]]
        case .send(let destination, let file):
            guard latest.ready, !latest.activity.inQueue, let type = latest.kind.uploadType,
                  item.files.contains(file), latest.files.contains(file),
                  destination.unavailableReason(file: file) == nil,
                  let raw = file.providerID, let fileID = Int(raw) else { throw CloudRequestError.unsupported }
            endpoint = "integration/" + destination.rawValue
            body = ["id": id, "type": type, "file_id": fileID, "zip": false]
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        guard await current() else { throw CancellationError() }
        try await sendCloudWrite(endpoint: endpoint, method: method, data: data,
                                 contentType: "application/json", key: key, budget: .torbox)
    }

    private struct WriteReceipt: Decodable {
        let success: Bool
    }

    /// A positive server receipt is mandatory. Never echo a provider body,
    /// download URL, or transport error back to the user.
    private func sendCloudWrite(endpoint: String, method: String, data: Data, contentType: String,
                                key: String, budget: RateLimiter.Kind) async throws {
        try Task.checkCancellation()
        guard !key.isEmpty else { throw CloudRequestError.denied }
        let url = TorBoxClient.defaultBaseURL.appendingPathComponent(endpoint)
        var request = HTTP.request(url: url, method: method, timeout: TorBoxClient.defaultTimeout)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = data
        let (bytes, response) = try await fetch(request, budget)
        try Task.checkCancellation()
        switch response.statusCode {
        case 401, 403: throw CloudRequestError.denied
        case 429: throw CloudRequestError.throttled
        case 400..<500: throw CloudRequestError.rejected
        case 200..<300: break
        default: throw CloudRequestError.unconfirmed
        }
        guard let receipt = try? JSONDecoder().decode(WriteReceipt.self, from: bytes) else {
            throw CloudRequestError.unconfirmed
        }
        guard receipt.success else { throw CloudRequestError.rejected }
    }
}

extension CloudLibraryClient {
    /// The existing playback resolver adds magnets immediately. Cloud also
    /// supports queue-only adds, NZBs and files through the same rate limiter.
    func add(_ candidate: CloudImport, queued: Bool, key: String) async throws {
        try Task.checkCancellation()
        var data = Data()
        let endpoint: String
        let contentType: String
        if case .web(let url) = candidate.payload {
            endpoint = "webdl/createwebdownload"
            contentType = "application/x-www-form-urlencoded"
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard let escaped = url.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw CloudRequestError.unsupported
            }
            data = Data("link=\(escaped)&as_queued=\(queued)".utf8)
        } else {
            let boundary = "fastio-\(UUID().uuidString)"
            contentType = "multipart/form-data; boundary=\(boundary)"
            func append(_ text: String) { data.append(Data(text.utf8)) }
            func part(_ field: String, _ bytes: Data, filename: String? = nil) {
                append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"")
                // Fixed filenames keep private paths and user input out of headers.
                if let filename { append("; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream") }
                append("\r\n\r\n")
                data.append(bytes)
                append("\r\n")
            }
            switch candidate.payload {
            case .magnet(let text):
                endpoint = "torrents/createtorrent"
                part("magnet", Data(text.utf8))
            case .torrent(let bytes):
                endpoint = "torrents/createtorrent"
                part("file", bytes, filename: "download.torrent")
            case .nzb(let bytes):
                endpoint = "usenet/createusenetdownload"
                part("file", bytes, filename: "download.nzb")
            case .nzbLink(let url):
                endpoint = "usenet/createusenetdownload"
                part("link", Data(url.utf8))
            case .web: throw CloudRequestError.unsupported
            }
            part("as_queued", Data(String(queued).utf8))
            append("--\(boundary)--\r\n")
        }
        try await sendCloudWrite(endpoint: endpoint, method: "POST", data: data, contentType: contentType,
                                 key: key, budget: .torboxCreateTorrentUncached)
    }
}
