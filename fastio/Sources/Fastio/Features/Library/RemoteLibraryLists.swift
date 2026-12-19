import Foundation

extension RemoteLibraryClient {
    static func simkl() async throws -> RemoteLibrarySnapshot {
        let response = try checked(await SimklClient.shared.authorizedRequest(path: "/sync/all-items", query: ["extended": "full"]))
        let object = try response.jsonObject()
        var snapshot = RemoteLibrarySnapshot()
        for (bucket, type) in [("movies", "movie"), ("shows", "series"), ("anime", "series")] {
            for row in object[bucket] as? [[String: Any]] ?? [] {
                let status = row["status"] as? String ?? "unknown"
                let listID = "simkl:\(status)"
                if !snapshot.lists.contains(where: { $0.id == listID }) {
                    snapshot.lists.append(RemoteLibraryList(id: listID, title: status == "plantowatch" ? "Plan to watch" : status.capitalized,
                                                           privacy: "Private account status list"))
                }
                if let item = normalized(row, listID: listID, defaultType: type) {
                    merge(item, into: &snapshot)
                    if status == "completed" { snapshot.watchedKeys.insert(item.displayKey) }
                }
            }
        }
        return snapshot
    }

    static func mdblist() async throws -> RemoteLibrarySnapshot {
        var snapshot = RemoteLibrarySnapshot()
        let response = try checked(await MdbListClient.shared.request(path: "/lists/user", query: ["unified": "false", "sort": "ranked"]))
        let listRows = try response.jsonArray()
        guard listRows.count <= 50 else { throw TrackingError.invalidResponse("This account exceeds the current 50-list limit.") }
        for row in listRows {
            guard let id = ProviderListPolicy.listID(row) else { continue }
            let listID = "mdblist:\(id)"
            let privacy = (row["private"] as? Bool).map { $0 ? "Private" : "Public" }
            snapshot.lists.append(RemoteLibraryList(id: listID, title: row["name"] as? String ?? "List \(id)",
                                                    description: row["description"] as? String, privacy: privacy))
            var cursor: String?
            var seenCursors: Set<String> = []
            var finished = false
            for _ in 1...50 {
                try Task.checkCancellation()
                var query = ["limit": "100", "append_to_response": "genres,poster,description,ratings"]
                if let cursor { query["cursor"] = cursor }
                let page = try checked(await MdbListClient.shared.request(path: "/lists/\(id)/items", query: query))
                for itemRow in try rows(page) {
                    if let item = normalized(itemRow, listID: listID) { merge(item, into: &snapshot) }
                }
                let object = try? page.jsonObject()
                let next = object?["next_cursor"] as? String
                let hasMore = page.headers.first { $0.key.lowercased() == "x-has-more" }?.value.lowercased()
                guard let next, !next.isEmpty else {
                    guard hasMore != "true" else {
                        throw TrackingError.invalidResponse("MDBList did not supply the next page cursor.")
                    }
                    finished = true
                    break
                }
                guard seenCursors.insert(next).inserted else {
                    throw TrackingError.invalidResponse("MDBList returned a repeated page cursor.")
                }
                cursor = next
            }
            guard finished else { throw TrackingError.invalidResponse("This list exceeds the current 5,000-item limit.") }
        }
        for record in try await MdbListClient.shared.pullWatched() {
            let type = record.season != nil ? "series" : record.contentType
            snapshot.watchedKeys.insert("\(type):\(record.contentId)")
        }
        return snapshot
    }
}
