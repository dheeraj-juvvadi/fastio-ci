import Foundation
import Combine

struct SkipSourceSettings: Codable, Equatable, Sendable {
    var introDBAddress = ""
    var introDBSubmissionEnabled: Bool?
    var animeSkipEnabled = false
    var animeSkipClientID = ""
    /// Optional so stored settings without the key still decode, and so the
    /// encoded form (the online cache key) is unchanged until the user sets it.
    var localDetectionEnabled: Bool?
    var localDetection: Bool { localDetectionEnabled ?? true }
}

@MainActor final class SkipSourceStore: ObservableObject {
    static let shared = SkipSourceStore()
    @Published var settings = SkipSourceSettings() { didSet { if !loading { save() } } }
    private(set) var profileID: UUID?
    private var loading = false
    private var subscription: AnyCancellable?
    private var file: URL { ProfileLibraryStorage.file("skip-sources", profileID: profileID) }

    private init() {
        load(Settings.shared.activeProfileID)
        subscription = Settings.shared.$activeProfileID.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.load($0) }
    }

    private func load(_ profileID: UUID?) {
        loading = true
        self.profileID = profileID
        settings = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode(SkipSourceSettings.self, from: $0)
        } ?? SkipSourceSettings()
        loading = false
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(settings).write(to: file, options: .atomic)
    }
}

struct SkipSegment: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    let kind: String
    let provider: String
    var isValid: Bool { start.isFinite && end.isFinite && start >= 0 && end > start && end < 86400 }
    var label: String {
        switch kind { case "intro": return "Intro"; case "recap": return "Recap"; default: return "Outro" }
    }
    var payload: String { "\(start)|\(end)|\(label)" }

    static func introDB(_ object: [String: Any], movie: Bool) -> [SkipSegment] {
        let kinds = movie ? ["outro"] : ["intro", "recap", "outro"]
        let scene = object["post_credits"] as? [String: Any]
        let sceneStart = scene?["start_sec"] as? Double ?? (scene?["start_ms"] as? Double).map { $0 / 1000 }
        return kinds.compactMap { kind in
            guard let value = object[kind] as? [String: Any],
                  let start = value["start_sec"] as? Double ?? (value["start_ms"] as? Double).map({ $0 / 1000 }),
                  let end = value["end_sec"] as? Double ?? (value["end_ms"] as? Double).map({ $0 / 1000 }) else { return nil }
            let safeEnd = movie && kind == "outro" ? min(end, sceneStart ?? end) : end
            let segment = SkipSegment(start: start, end: safeEnd, kind: kind, provider: "IntroDB")
            return segment.isValid ? segment : nil
        }
    }
}
