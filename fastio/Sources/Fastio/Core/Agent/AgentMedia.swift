import Foundation

/// Only already available media can cross this boundary. IPC clients never
/// supply a player property, local file name, provider link or IPC command.
@MainActor enum AgentMedia {
    nonisolated static func identifier(_ value: String) -> String {
        guard !value.isEmpty, value.utf8.count <= 512, !value.hasPrefix("/"),
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.contains("?"), !value.contains("="), !value.contains("@"), !value.contains("://"),
              !value.contains("\\"), !value.contains(".."), !value.contains("//"),
              AgentRedactor.clean(value) == value else { return "" }
        return value
    }

    static func downloads(_ request: AgentRequest) throws -> [String: Any] {
        let queue = DownloadManager.shared
        guard let profile = Settings.shared.activeProfileID, queue.profileID == profile else {
            throw AgentError(code: .notReady, message: "Downloads are switching profiles.")
        }
        if request.command == "downloads.list" {
            let count = try request.optionalInt("limit") ?? 20
            let offset = try request.optionalInt("offset") ?? 0
            let items = queue.items.dropFirst(offset).prefix(count).map { item -> [String: Any] in
                var row: [String: Any] = ["id": item.id.uuidString, "title": AgentRedactor.clean(item.title),
                                          "status": item.state.rawValue, "received": item.bytesReceived]
                if let size = item.bytesTotal { row["total"] = size; row["percent"] = Int((item.progress * 100).rounded()) }
                if let type = item.mediaType, let itemID = item.itemID {
                    let title = identifier("\(type)/\(itemID)")
                    if !title.isEmpty { row["titleID"] = title }
                }
                if let season = item.season, let episode = item.episode { row["season"] = season; row["episode"] = episode }
                if item.state == .failed, let error = item.error { row["error"] = AgentRedactor.clean(error) }
                if queue.activeID == item.id { row["active"] = true }
                return row
            }
            return ["items": items, "total": queue.items.count]
        }
        if request.command == "downloads.pauseAll" || request.command == "downloads.resumeAll" {
            let pausing = request.command == "downloads.pauseAll"
            let targets = queue.items.filter { pausing ? ($0.state == .queued || $0.state == .downloading) : $0.state == .paused }
            for item in targets { if pausing { queue.pause(item.id) } else { queue.resume(item.id) } }
            let changed = targets.filter { target in
                queue.items.first { $0.id == target.id }?.state != target.state
            }.count
            var counts: [String: Int] = [:]
            for item in queue.items { counts[item.state.rawValue, default: 0] += 1 }
            return ["requested": targets.count, "changed": changed, "counts": counts]
        }
        guard let id = UUID(uuidString: try request.string("id")),
              let item = queue.items.first(where: { $0.id == id }) else {
            throw AgentError(code: .notFound, message: "Choose a download from downloads.list.")
        }
        switch (request.command, item.state) {
        case ("downloads.pause", .downloading), ("downloads.pause", .queued): queue.pause(id)
        case ("downloads.resume", .paused), ("downloads.retry", .failed): queue.resume(id)
        case ("downloads.play", .completed): queue.play(id)
        default: throw AgentError(code: .notReady, message: "That download is not in the required state.")
        }
        let row = queue.items.first { $0.id == id }
        guard let status = row?.state, status != .failed else {
            if let type = item.mediaType, let itemID = item.itemID, row?.canResolveAgain == false {
                throw AgentError(code: .needsSource, message: "The original link is gone. Choose the source again.",
                                 hint: "sources.list \(type)/\(itemID)" + (item.season.map { " season=\($0) episode=\(item.episode ?? 1)" } ?? ""))
            }
            throw AgentError(code: .failed, message: "Check Downloads for the next step.")
        }
        return ["requested": true, "id": id.uuidString, "status": status.rawValue]
    }

    static func perform(_ request: AgentRequest) throws -> [String: Any] {
        guard let session = PlayerBridge.shared.agentSession, let sample = session.playbackControlSample else {
            throw AgentError(code: .noPlayer, message: "Nothing is playing.")
        }
        guard sample.ready else { throw AgentError(code: .notReady, message: "The player is still starting.") }
        switch request.command {
        case "player.tracks":
            let rows = (session.automationTracks?.availableTracks ?? []).prefix(256).map { track -> [String: Any] in
                var row: [String: Any] = ["id": track.id, "kind": track.kind.rawValue,
                    "selected": track.selected, "forced": track.forced, "hearingImpaired": track.hearingImpaired]
                if let name = track.lang, name.count <= 35, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) {
                    row["language"] = name
                }
                if let channels = track.channels { row["channels"] = channels }
                return row
            }
            return ["session": sample.sessionID.uuidString, "tracks": rows]
        case "player.track":
            guard let kind = MpvTrack.Kind(rawValue: try request.string("kind")),
                  let id = try request.optionalInt("id"),
                  session.automationTracks?.choose(kind, id: id) == true else {
                throw AgentError(code: .invalidArgument, message: "Use player.tracks to select an available track.")
            }
        case "player.next":
            guard session.advanceFromAgent() else {
                throw AgentError(code: .notReady, message: "No next episode is available.")
            }
        case "player.fullscreen":
            let window = EmbeddedPlayerWindowController.shared
            guard session is EmbeddedPlaybackSession, window.isVisible, !window.isPictureInPicture else {
                throw AgentError(code: .notReady, message: "Return to the embedded player first.")
            }
            window.setFullscreen(try request.bool("active"))
        default: throw AgentError(code: .unknownCommand, message: "Unknown playback command.")
        }
        return ["requested": true, "session": sample.sessionID.uuidString]
    }
}
