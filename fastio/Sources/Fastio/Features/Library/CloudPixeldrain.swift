import Foundation

/// An immutable selection and a single-use confirmation. The workspace can
/// publish this target without holding the Pixeldrain key or a request body.
actor CloudPixeldrainTarget: Identifiable {
    nonisolated let id = UUID()
    nonisolated let scope: CloudLibraryScope
    nonisolated let item: LibraryCloudItem
    nonisolated let file: LibraryCloudFile
    nonisolated let size: Int64
    private var submitted = false

    init?(scope: CloudLibraryScope, item: LibraryCloudItem, file: LibraryCloudFile) {
        guard scope.profile != nil, scope.account(for: .torbox) != nil,
              Self.unavailableReason(item: item, file: file) == nil, let size = file.size else { return nil }
        self.scope = scope
        self.item = item
        self.file = file
        self.size = size
    }

    static func unavailableReason(item: LibraryCloudItem, file: LibraryCloudFile?) -> String? {
        guard let file, !file.infected, file.directURL == nil,
              let raw = file.providerID, let fileID = Int(raw), fileID >= 0,
              String(fileID) == raw else { return "Choose a file" }
        guard let size = file.size, size > 0 else { return "Size unknown" }
        guard size < CloudDestination.pixeldrainLimit else { return "File too big" }
        guard item.ready, item.remoteID != nil, item.kind.uploadType != nil,
              !item.activity.inQueue, !item.activity.airlocked,
              item.activity.present == true, item.activity.finished == true,
              item.activity.expires.map({ $0 > Date() }) ?? true,
              item.activity.created != nil || item.hash?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              let total = item.knownSize, total >= size else { return "Not available" }

        // The same file number can occur under another download. Do not
        // accept aliases like "00" or two visually indistinguishable choices.
        guard safeName(file.name), safePath(file.path) else { return "Check file" }
        var found = false
        for candidate in item.files {
            if candidate == file {
                guard !found else { return "Ambiguous file" }
                found = true
            } else if candidate.providerID.flatMap(Int.init) == fileID ||
                candidate.name.caseInsensitiveCompare(file.name) == .orderedSame {
                return "Ambiguous file"
            }
        }
        return found ? nil : "Choose a file"
    }

    private static func safeName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." &&
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil &&
            !value.contains("/") && !value.contains("\\") && !value.contains(":")
    }

    private static func safePath(_ path: String?) -> Bool {
        guard let path else { return true }
        return !path.contains("://") && path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/").allSatisfy { safeName(String($0)) }
    }

    static func validKey(_ key: String) -> Bool {
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) } &&
            !key.contains("://")
    }

    /// The ordinary CloudCommand.send route remains unauthenticated and
    /// rejects Pixeldrain. Only this method can submit the one-file payload.
    func send(confirmed: Bool, key: String, torboxKey: String,
              current: @escaping TorBoxRegionClient.Current,
              fetch: TorBoxRegionClient.Fetch = { try await TorBoxRegionTransport.send($0, current: $1) }) async throws {
        guard !submitted, confirmed, Self.validKey(key), key != torboxKey, Self.validKey(torboxKey),
              DownloadItem.identity(for: torboxKey) == scope.account(for: .torbox),
              let download = item.remoteID, let type = item.kind.uploadType,
              let fileID = file.providerID.flatMap(Int.init) else { throw CloudRequestError.unsupported }
        // Spend the confirmation before the first suspension, including on
        // failure. A timeout or rejected upload must never cause a replay.
        submitted = true
        let base = TorBoxClient.defaultBaseURL
        var url = base.appendingPathComponent(item.kind.rawValue + "/myitem")
        url.append(queryItems: [.init(name: "id", value: String(download)), .init(name: "bypass_cache", value: "true")])
        let read = Self.request(url, method: "GET", torboxKey: torboxKey)
        let data = try await response(read, current: current, fetch: fetch)
        try validateFresh(data)

        var write = Self.request(base.appendingPathComponent("integration/pixeldrain"), method: "POST", torboxKey: torboxKey)
        write.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard var body = try? JSONSerialization.data(withJSONObject: [
            "id": download, "type": type, "file_id": fileID, "zip": false, "pixeldrain_token": key
        ]) else { throw CloudRequestError.unsupported }
        write.httpBody = body
        defer {
            write.httpBody = nil
            body.resetBytes(in: body.startIndex..<body.endIndex)
        }
        let result = try await response(write, current: current, fetch: fetch)
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: result) else {
            throw CloudRequestError.unconfirmed
        }
        guard receipt.success else { throw CloudRequestError.rejected }
        guard receipt.error == nil, let jobID = receipt.data?.job_id, jobID >= 0 else {
            throw CloudRequestError.unconfirmed
        }
    }

    private struct Receipt: Decodable {
        struct Job: Decodable { let job_id: Int }
        let success: Bool
        let error: String?
        let data: Job?
    }

    private func validateFresh(_ data: Data) throws {
        // The browser drops duplicate or unmappable rows. Check the raw
        // membership and count before relying on the mapped representation.
        guard let response = try? JSONDecoder().decode(CloudEnvelope<TorBoxCloudWireItem>.self, from: data),
              response.success == true, let raw = response.data, raw.cached != false, let rows = raw.files,
              rows.count == item.files.count, let latest = raw.mapped(kind: item.kind),
              latest.files.count == rows.count, latest.files == item.files,
              latest.isSameDownload(as: item), Self.unavailableReason(item: latest, file: file) == nil else {
            throw CloudRequestError.changed
        }
        for row in rows {
            guard let id = row.id?.value, let number = Int(id), number >= 0, String(number) == id else {
                throw CloudRequestError.changed
            }
            if id == file.providerID {
                guard row.link == nil else { throw CloudRequestError.changed }
                for value in [row.name, row.short_name, row.path, row.absolute_path].compactMap({ $0 }) {
                    let leaf = value.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last
                    guard Self.safePath(value), let leaf,
                          leaf == file.name || leaf == item.name else { throw CloudRequestError.changed }
                }
            }
        }
    }

    private static func request(_ url: URL, method: String, torboxKey: String) -> URLRequest {
        var request = HTTP.request(url: url, method: method, timeout: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer " + torboxKey, forHTTPHeaderField: "Authorization")
        return request
    }

    private func response(_ request: URLRequest, current: @escaping TorBoxRegionClient.Current,
                          fetch: TorBoxRegionClient.Fetch) async throws -> Data {
        try Task.checkCancellation()
        guard await current() else { throw CloudRequestError.changed }
        let result: (Data, HTTPURLResponse)
        do {
            // The protected transport checks current again after rate admission.
            result = try await fetch(request, current)
        } catch is CancellationError { throw CancellationError() }
        catch TorBoxRegionError.limited { throw CloudRequestError.throttled }
        catch TorBoxRegionError.changed { throw CloudRequestError.changed }
        catch { throw CloudRequestError.unconfirmed }
        try Task.checkCancellation()
        guard await current() else { throw CloudRequestError.changed }
        let (bytes, http) = result
        guard http.url == request.url else { throw CloudRequestError.unconfirmed }
        switch http.statusCode {
        case 200: return bytes
        case 401, 403: throw CloudRequestError.denied
        case 429: throw CloudRequestError.throttled
        case 400..<500: throw CloudRequestError.rejected
        default: throw CloudRequestError.unconfirmed
        }
    }
}
