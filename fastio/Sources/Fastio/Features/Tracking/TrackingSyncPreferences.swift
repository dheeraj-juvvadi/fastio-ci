import Foundation
import Combine

public enum TrackingConflictPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case newest = "Newest change wins"
    case local = "Keep local changes"
    case remote = "Prefer remote changes"
    public var id: String { rawValue }

    func accepts(remote: Date, local: Date) -> Bool {
        switch self {
        case .newest: return remote > local
        case .local: return false
        case .remote: return true
        }
    }
}

@MainActor final class TrackingSyncPreferences: ObservableObject {
    static let shared = TrackingSyncPreferences()
    struct Document: Codable {
        var conflictPolicy = TrackingConflictPolicy.newest
        var lastSuccess: Date?
        var lastAttempt: Date?
        var lastError: String?
    }
    @Published private(set) var document = Document()
    private var profileID: UUID?
    private var file: URL { ProfileLibraryStorage.file("tracking-sync", profileID: profileID) }

    func load(_ profileID: UUID?) {
        self.profileID = profileID
        document = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Document.self, from: $0) } ?? Document()
    }

    func setPolicy(_ policy: TrackingConflictPolicy) {
        document.conflictPolicy = policy
        save()
    }

    func record(error: String?) {
        document.lastAttempt = Date()
        document.lastError = error
        if error == nil { document.lastSuccess = document.lastAttempt }
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(document).write(to: file, options: .atomic)
        } catch { document.lastError = "Could not save sync preferences on this Mac." }
    }
}
