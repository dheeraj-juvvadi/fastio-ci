import Foundation
import Combine

/// Upstream exposes metadata management only for MDBList owned static lists.
struct ProviderListRequest {
    var path: String
    var method: String
    var body: [String: CollectionJSON]?
}

enum ProviderListPolicy {
    static func listID(_ row: [String: Any]) -> Int? {
        let ids = row["ids"] as? [Int]
        let id = row["id"] as? Int ?? (ids?.count == 1 ? ids?.first : nil)
        return id.flatMap { $0 > 0 ? $0 : nil }
    }
    static func editable(_ row: [String: Any], accountID: Int) -> Bool {
        guard row["type"] as? String == "static", row["dynamic"] as? Bool != true,
              listID(row) != nil, row["private"] is Bool else { return false }
        if let owner = row["user_id"] as? Int, owner != accountID { return false }
        if let type = row["mediatype"] as? String, !["movie", "show", "tv", "series", "anime"].contains(type.lowercased()) { return false }
        return true
    }
    static func request(id: Int?, name: String, privacy: String, deleting: Bool = false) throws -> ProviderListRequest {
        if let id, id <= 0 { throw CollectionDefinitionError.invalid("Invalid list ID.") }
        if deleting {
            guard let id else { throw CollectionDefinitionError.invalid("Choose a list to delete.") }
            return ProviderListRequest(path: "/lists/\(id)", method: "DELETE")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CollectionDefinitionError.invalid("Enter a list name.") }
        guard ["private", "public"].contains(privacy) else { throw CollectionDefinitionError.invalid("MDBList supports private or public lists.") }
        return ProviderListRequest(path: id.map { "/lists/\($0)" } ?? "/lists/user/add", method: id == nil ? "POST" : "PUT", body: ["name": .string(name), "private": .bool(privacy == "private")])
    }
    static func membership(id: Int, item: LibraryItem, adding: Bool) throws -> ProviderListRequest {
        guard id > 0, ["movie", "series", "show", "tv"].contains(item.type) else { throw CollectionDefinitionError.invalid("This list accepts movies and shows only.") }
        var ids: [String: CollectionJSON] = [:]
        if let imdb = IDParser.imdb(from: item.id), imdb.dropFirst(2).allSatisfy(\.isNumber), imdb.count > 2 { ids["imdb"] = .string(imdb) }
        else {
            for key in ["tmdb", "tvdb", "trakt"] where item.id.hasPrefix(key + ":") {
                if let value = Int(item.id.dropFirst(key.count + 1)), value > 0 { ids[key] = .number(Decimal(value)) }
            }
        }
        guard !ids.isEmpty else { throw CollectionDefinitionError.invalid("An external IMDb, TMDB, TVDB or Trakt ID is required.") }
        let bucket = item.type == "movie" ? "movies" : "shows"
        return ProviderListRequest(path: "/lists/\(id)/items/\(adding ? "add" : "remove")", method: "POST", body: [bucket: .array([.object(ids)])])
    }
    static func verifyMembership(_ response: TrackingHTTPResponse, item: LibraryItem, adding: Bool) throws {
        guard response.isSuccess else { throw CollectionDefinitionError.invalid("MDBList could not confirm the membership change. Refresh before retrying.") }
        let object = try response.jsonObject()
        let bucket = item.type == "movie" ? "movies" : "shows"
        func count(_ key: String) -> Int? { (object[key] as? [String: Any])?[bucket] as? Int ?? object[key] as? Int }
        let unchanged = count(adding ? "existing" : "not_found") ?? 0
        guard let changed = count(adding ? "added" : "removed"), changed >= 0, unchanged >= 0,
              changed + unchanged == 1, !adding || (count("not_found") ?? 0) == 0 else {
            throw CollectionDefinitionError.invalid("MDBList did not confirm this title change. Refresh before retrying.")
        }
    }
    static func verify(_ response: TrackingHTTPResponse, request: ProviderListRequest, id: Int?) throws {
        guard response.isSuccess else { throw CollectionDefinitionError.invalid("MDBList request failed (HTTP \(response.status)). Refresh before retrying; the server may have received the change.") }
        if request.method == "DELETE", response.status == 204 { return }
        let row = try response.jsonObject()
        guard let returnedID = row["id"] as? Int, returnedID > 0,
              id == nil || returnedID == id,
              id == nil || row["success"] as? Bool == true else {
            throw CollectionDefinitionError.invalid("MDBList did not confirm the change. Refresh lists before retrying.")
        }
    }
}

@MainActor final class ProviderListManager: ObservableObject {
    typealias Send = (ProviderListRequest) async throws -> TrackingHTTPResponse
    @Published private(set) var lists: [RemoteLibraryList] = []
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var loaded = false
    private let send: Send
    private let isCurrent: () -> Bool
    init(isCurrent: @escaping () -> Bool, send: Send? = nil) {
        self.isCurrent = isCurrent
        if let send { self.send = send }
        else {
            // Freeze authorization when the sheet opens. Never resolve credentials
            // from a newly active account after an async ownership check.
            let auth = TrackingCredentialStore.shared.state(for: .mdblist)
            self.send = { request in
                var headers: [String: String] = [:]
                var query: [String: String] = [:]
                if let token = auth.token {
                    guard !token.isExpired else { throw CollectionDefinitionError.invalid("MDBList authorization expired. Reconnect in Tracking settings, then reopen Manage lists.") }
                    headers["Authorization"] = "Bearer \(token.accessToken)"
                } else if request.method == "GET", let key = auth.apiKey, !key.isEmpty {
                    query["apikey"] = key
                } else { throw CollectionDefinitionError.invalid("Connect MDBList with OAuth in Tracking settings to change lists. An API key is read-only here.") }
                let url = try TrackingHTTP.url(MdbListClient.apiBase, path: request.path, query: query)
                let body = try request.body.map { try JSONEncoder().encode($0) }
                if body != nil { headers["Content-Type"] = "application/json" }
                return try await TrackingHTTP.request(url, method: request.method, headers: headers, body: body)
            }
        }
    }

    func refresh() async {
        guard !busy, isCurrent() else { return }
        busy = true; error = nil; loaded = false
        defer { busy = false }
        do {
            lists = try await fetchOwned()
            guard isCurrent(), !Task.isCancelled else { lists = []; return }
            loaded = true
        } catch { fail(error) }
    }
    private func fetchOwned() async throws -> [RemoteLibraryList] {
        guard isCurrent() else { throw CancellationError() }
        let user = try await send(ProviderListRequest(path: "/user", method: "GET"))
        guard isCurrent(), user.isSuccess, let account = try user.jsonObject()["id"] as? Int else { throw CollectionDefinitionError.invalid("Connect MDBList for this profile in Tracking settings.") }
        let response = try await send(ProviderListRequest(path: "/lists/user?unified=false", method: "GET"))
        guard isCurrent(), response.isSuccess else { throw CollectionDefinitionError.invalid("Could not refresh MDBList lists.") }
        return try response.jsonArray().filter { ProviderListPolicy.editable($0, accountID: account) }.compactMap { row in
            guard let id = ProviderListPolicy.listID(row) else { return nil }
            return RemoteLibraryList(id: "mdblist:\(id)", title: row["name"] as? String ?? "List", privacy: row["private"] as? Bool == true ? "private" : "public", mediaType: row["mediatype"] as? String)
        }
    }
    @discardableResult func submit(id: String?, name: String, privacy: String, deleting: Bool = false) async -> Bool {
        guard !busy, loaded, isCurrent() else { return false }
        busy = true; error = nil
        defer { busy = false }
        do {
            let numeric = id.flatMap { $0.hasPrefix("mdblist:") ? Int($0.dropFirst(8)) : nil }
            if id != nil && numeric == nil { throw CollectionDefinitionError.invalid("Invalid list.") }
            // Re-fetch ownership/type immediately before writes; cached list metadata never grants permission.
            let current = try await fetchOwned()
            guard isCurrent(), !Task.isCancelled else { return false }
            if let id, !current.contains(where: { $0.id == id }) { throw CollectionDefinitionError.invalid("This list is no longer an editable static list.") }
            let request = try ProviderListPolicy.request(id: numeric, name: name, privacy: privacy, deleting: deleting)
            let response = try await send(request)
            guard isCurrent(), !Task.isCancelled else { return false }
            try ProviderListPolicy.verify(response, request: request, id: numeric)
            lists = try await fetchOwned()
            guard isCurrent(), !Task.isCancelled else { lists = []; return false }
            return true
        } catch { fail(error); return false }
    }
    @discardableResult func setMembership(listID: String, item: LibraryItem, adding: Bool) async -> Bool {
        guard !busy, loaded, isCurrent() else { return false }
        busy = true; error = nil
        defer { busy = false }
        do {
            let current = try await fetchOwned()
            guard isCurrent(), !Task.isCancelled else { return false }
            guard let list = current.first(where: { $0.id == listID }), let numeric = Int(listID.dropFirst(8)) else { throw CollectionDefinitionError.invalid("This list is no longer editable.") }
            if let type = list.mediaType, (type == "movie") != (item.type == "movie") { throw CollectionDefinitionError.invalid("This list does not accept this media type.") }
            let request = try ProviderListPolicy.membership(id: numeric, item: item, adding: adding)
            let response = try await send(request)
            guard isCurrent(), !Task.isCancelled else { return false }
            try ProviderListPolicy.verifyMembership(response, item: item, adding: adding)
            return true
        } catch { fail(error); return false }
    }
    private func fail(_ error: Error) {
        guard isCurrent(), !Task.isCancelled else { lists = []; return }
        self.error = (error as? CollectionDefinitionError)?.localizedDescription ?? "Could not complete the request. Check the connection and refresh before retrying."
    }
}
