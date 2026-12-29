import Foundation

/// The client and the app compile the same typed surface. No network or
/// profile needs to be present to inspect the manifest.
package enum ControlCatalog {
    package static let requestLimit = 64 * 1024
    package static let responseLimit = 1024 * 1024
    package enum Access: String, Codable, CaseIterable, Sendable {
        case off, read, control
        package var title: String {
            switch self {
            case .off: "Off"
            case .read: "Read only"
            case .control: "Full control"
            }
        }
        package func allows(_ needed: Self) -> Bool {
            self == .control || needed == .off || (self == .read && needed == .read)
        }
    }
    package struct Argument: Sendable {
        package let key: String
        package let kind: String
        package let required: Bool
        package let values: [String]

        init(_ token: Substring) {
            let parts = token.split(separator: ":", maxSplits: 1)
            required = !parts[0].hasSuffix("?")
            key = String(parts[0].prefix(while: { $0 != "?" }))
            let type = parts.count == 1 ? "string" : String(parts[1])
            values = type.contains("|") ? type.split(separator: "|").map(String.init) : []
            kind = values.isEmpty ? type : "string"
        }

        package var schema: [String: Any] {
            var result: [String: Any] = ["type": kind]
            if !values.isEmpty { result["enum"] = values }
            if kind == "string" { result["maxLength"] = 512; result["minLength"] = 1 }
            if kind == "array" { result["items"] = ["type": "string"]; result["maxItems"] = 32 }
            return result
        }

        package func accepts(_ value: Any) -> Bool {
            switch kind {
            case "string":
                guard let text = value as? String, text.utf8.count <= 2048, text.count <= 512,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !text.unicodeScalars.contains(where: { $0.value < 32 }) else { return false }
                return values.isEmpty || values.contains(text)
            case "array":
                guard let list = value as? [String] else { return false }
                return list.count <= 32 && list.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 }
            default:
                guard let number = value as? NSNumber else { return false }
                let boolean = CFGetTypeID(number) == CFBooleanGetTypeID()
                if kind == "boolean" { return boolean }
                guard !boolean, number.doubleValue.isFinite else { return false }
                if kind == "integer" {
                    return abs(number.doubleValue) <= 9_007_199_254_740_991 && Int(exactly: number.doubleValue) != nil
                }
                return kind == "number"
            }
        }
    }

    package struct Entry: Sendable {
        package let name: String
        package let access: Access
        package let args: String
        package let summary: String
        package let parameters: [Argument]
        /// Spends something the person pays for (disk, provider quota). Needs
        /// the separate costly consent and a fresh review token, never a legacy grant.
        package let costly: Bool
        package let example: String?

        init(_ name: String, _ access: Access, _ args: String, _ summary: String,
             costly: Bool = false, example: String? = nil) {
            self.name = name
            self.access = access
            self.args = args
            self.summary = summary
            self.costly = costly
            self.example = example
            parameters = args.split(separator: " ").map(Argument.init)
        }

        package var manifest: [String: Any] {
            let fields = Dictionary(uniqueKeysWithValues: parameters.map { ($0.key, $0.schema) })
            var schema: [String: Any] = ["type": "object", "properties": fields,
                    "additionalProperties": false, "required": parameters.filter(\.required).map(\.key)]
            if name == "player.seek" {
                schema["oneOf"] = [["required": ["by"]], ["required": ["seconds"]]]
            }
            var out: [String: Any] = ["name": name, "access": access.rawValue, "args": args,
                                      "summary": summary, "inputSchema": schema]
            if costly { out["costly"] = true }
            if let example { out["example"] = example }
            return out
        }

        /// One short line per command: what a model needs to choose a call.
        package var brief: String {
            let tags = [access == .control ? "control" : nil, costly ? "costly" : nil].compactMap { $0 }
            let suffix = tags.isEmpty ? "" : " [" + tags.joined(separator: ",") + "]"
            return ([name, args].filter { !$0.isEmpty }.joined(separator: " ")) + suffix + " - " + summary
        }

        package func problem(_ input: [String: Any]) -> String? {
            if input.keys.contains(where: { key in !parameters.contains { $0.key == key } }) {
                return "Unknown argument. Use fastioctl help \(name) for the accepted keys."
            }
            for field in parameters {
                guard let value = input[field.key] else {
                    if field.required { return "\(field.key) is required." }
                    continue
                }
                guard field.accepts(value) else {
                    let expected = field.values.isEmpty ? field.kind : field.values.joined(separator: " or ")
                    return "\(field.key) must be \(expected)."
                }
            }
            if name == "player.seek", (input["seconds"] == nil) == (input["by"] == nil) {
                return "Specify either seconds or by."
            }
            if let value = input["limit"] as? NSNumber, !(1...100).contains(value.intValue) { return "limit must be 1 through 100." }
            if let value = input["offset"] as? NSNumber, !(0...100_000).contains(value.intValue) { return "offset must be 0 through 100000." }
            if ["play", "sources.list", "episodes.list"].contains(name) {
                if let value = input["season"] as? NSNumber, !(0...9999).contains(value.intValue) { return "Invalid season." }
                if let value = input["episode"] as? NSNumber, !(1...1_000_000).contains(value.intValue) { return "Invalid episode." }
            }
            if ["play", "sources.list"].contains(name), (input["season"] == nil) != (input["episode"] == nil) {
                return "Supply both season and episode, or neither."
            }
            if let value = input["timeout"] as? NSNumber, !(0.1...30).contains(value.doubleValue) {
                return "timeout is 0.1 to 30 seconds."
            }
            if name == "wait" {
                let targets = ["route", "playing", "download"].filter { input[$0] != nil }.count
                if targets != 1 { return "Wait for exactly one of route, playing or download." }
                if (input["download"] == nil) != (input["status"] == nil) { return "download and status go together." }
            }
            return nil
        }
    }

    private static let page = "limit?:integer offset?:integer"
    package static let entries: [Entry] = [
        .init("hello", .read, "", "App version, protocol and current permission."),
        .init("commands", .read, "brief?:boolean", "Commands, argument schemas and current permission. brief=true lists one line per command."),
        .init("context", .read, "", "One call to orient: grant, expiry, page, selection, player, downloads and allowed commands.",
              example: "fastioctl context"),
        .init("state", .read, "", "Selected page, current title and player."),
        .init("routes", .read, "", "Available pages and settings destinations."),
        .init("wait", .read, "route? playing?:boolean download? status?:queued|downloading|paused|completed|failed timeout?:number",
              "Wait up to 30 seconds for a page, a playback condition or a download status.",
              example: "fastioctl wait download=<id> status=completed timeout=30"),
        .init("continue.list", .read, page, "Unfinished titles in the current profile."),
        .init("library.list", .read, page, "Saved titles in the current profile."),
        .init("search", .read, "query type?:movie|series limit?:integer show?:boolean", "Search catalogues. Showing the search on screen needs control.",
              example: "fastioctl search \"North Coast\" limit=5"),
        .init("stats", .read, "period?", "Viewing totals by YYYY or YYYY-MM."),
        .init("title.get", .read, "id", "Details for a title already known to the app."),
        .init("episodes.list", .read, "id season?:integer " + page,
              "Seasons of a known series, or the episodes of one season.", example: "fastioctl episodes.list series/tt0944947 season=1"),
        .init("sources.list", .read, "id season?:integer episode?:integer all?:boolean refresh?:boolean timeout?:number " + page,
              "Sources for a known title or episode, ranked by this profile's selection settings. No links or hashes.",
              example: "fastioctl sources.list movie/tt0133093 limit=5"),
        .init("navigate", .control, "route", "Select a page returned by routes."),
        .init("settings.open", .control, "page", "Open a settings page."),
        .init("settings.list", .read, "group?", "Preferences available for automation, their values and allowed options."),
        .init("settings.set", .control, "key value preview?:boolean", "Change one allowlisted preference. Set preview=true for a dry run."),
        .init("theme.get", .read, "", "Both interfaces' look: accent (this profile for Nuvio), black level, navigation and presets."),
        .init("theme.set", .control, "interface?:nuvio|fastio target?:nuvio|fastio preset? colors?:array amoled?:boolean navigation?:sidebar|topBar style? glow?:boolean sounds?:boolean preview?:boolean",
              "Validate and change the look together. target edits one interface without switching. Supply one or three RGB hex colours.",
              example: "fastioctl theme.set target=fastio preset=ocean amoled=true preview=true"),
        .init("theme.reset", .control, "target?:nuvio|fastio preview?:boolean",
              "Restore one interface's defaults: Nuvio white accent on AMOLED black, Fastio crimson on AMOLED black."),
        .init("open", .control, "id", "Open a known title by type/id."),
        .init("back", .control, "", "Close the current detail page."),
        .init("library.set", .control, "id saved:boolean", "Save or unsave a known title."),
        .init("play", .control, "id season?:integer episode?:integer", "Play a completed download or resume a remembered source."),
        .init("sources.play", .control, "source", "Play one source from the latest sources.list, as a person picking it would.",
              example: "fastioctl sources.play source=<token>"),
        .init("downloads.list", .read, page, "Local download progress without links, file paths or provider IDs."),
        .init("downloads.add", .control, "source start?:now|paused confirm?",
              "Review, then add one listed source to Downloads. The first call returns the review and a confirm token.",
              costly: true, example: "fastioctl downloads.add source=<token> start=paused, then repeat with confirm=<token>"),
        .init("downloads.pause", .control, "id", "Pause one queued or running download."),
        .init("downloads.resume", .control, "id", "Continue a paused download without discarding data."),
        .init("downloads.retry", .control, "id", "Retry a failed download from the bytes already saved."),
        .init("downloads.pauseAll", .control, "", "Pause every queued and running download."),
        .init("downloads.resumeAll", .control, "", "Queue every download paused by a person or agent again."),
        .init("downloads.play", .control, "id", "Play a completed download."),
        .init("player.state", .read, "", "Position, duration, session ID and playback state."),
        .init("player.tracks", .read, "", "Audio and subtitle tracks for the active session."),
        .init("player.track", .control, "kind:audio|sub id:integer session?", "Select a listed track. Subtitle ID 0 turns captions off."),
        .init("player.pip", .control, "active:boolean session?", "Enter or leave Picture in Picture."),
        .init("player.fullscreen", .control, "active:boolean session?", "Enter or leave full screen."),
        .init("player.pause", .control, "session?", "Pause the current player."),
        .init("player.resume", .control, "session?", "Resume the current player."),
        .init("player.seek", .control, "seconds?:number by?:number session?", "Seek to a time or by an offset, in seconds."),
        .init("player.volume", .control, "percent:number session?", "Player volume, 0 to 100."),
        .init("player.speed", .control, "rate:number session?", "Playback speed, 0.25 to 4.2."),
        .init("player.next", .control, "session?", "Advance to the next available episode."),
        .init("player.retryRelease", .control, "", "Retry the selected release in the recovery picker."),
        .init("player.stop", .control, "session?", "Stop playback and save progress.")
    ]

    /// Workflows that save a model several discovery calls.
    package static let recipes: [String] = [
        "Orient: context",
        "Find and play: search \"<title>\" -> sources.list <id> [season= episode=] -> sources.play source=<token> -> wait playing=true",
        "Series: episodes.list <id> -> episodes.list <id> season=<n> -> sources.list <id> season=<n> episode=<m>",
        "Download (needs costly consent): sources.list ... -> downloads.add source=<token> start=paused -> show the review -> downloads.add source=<token> start=paused confirm=<token>",
        "Queue: downloads.list -> downloads.pause|resume|retry id=<id>, downloads.pauseAll, downloads.resumeAll, wait download=<id> status=completed",
        "Look: theme.get -> theme.set target=nuvio|fastio ... preview=true -> theme.set ... -> theme.reset target=...",
        "Errors carry code and message; stale or expired means list again, denied means ask the person in Fastio.",
    ]

    package static let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
}
