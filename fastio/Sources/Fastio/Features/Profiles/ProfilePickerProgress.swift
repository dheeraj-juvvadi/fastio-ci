import Foundation

/// Only a short caption crosses back to the picker. Never point the live
/// WatchHistory store at another profile just to draw its avatar.
struct ProfilePickerProgress: Equatable, Sendable {
    let title: String
    let remaining: String?

    init(_ title: String, remaining: String? = nil) {
        self.title = title
        self.remaining = remaining
    }

    var label: String {
        guard let remaining else { return title }
        return "\(title) · \(remaining)"
    }

    static let empty = Self("Nothing in progress")
    static let protected = Self("PIN required")

    static func summary(_ rows: [WatchHistoryEntry], home: HomePreferences?) -> Self {
        let latest = rows.lazy.filter { entry in
            !entry.isEffectivelyCompleted && !WatchHistory.isShortPlaceholderDuration(entry.durationSeconds)
                && (entry.positionSeconds > 0 || entry.progress > 0)
                && home?.isDismissed(entry) != true
                && !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.max { $0.updatedAt < $1.updatedAt }
        guard let latest else { return .empty }
        let title = latest.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let seconds = latest.durationSeconds - latest.positionSeconds
        if latest.positionSeconds >= 0, seconds > 0,
           let total = Int(exactly: (seconds / 60).rounded(.up)) {
            let hours = total / 60, minutes = total % 60
            let units = [hours > 0 ? "\(hours) h" : nil, minutes > 0 ? "\(minutes) m" : nil]
            return Self(title, remaining: units.compactMap { $0 }.joined(separator: " ") + " left")
        }
        if latest.progress.isFinite, latest.progress > 0 {
            return Self(title, remaining: "\(max(1, latest.percent))% watched")
        }
        return Self(title, remaining: "In progress")
    }

    static func privateCaption(for profile: Profile, home: HomePreferences?) -> Self? {
        if profile.isLocked { return .protected }
        if home?.showContinueWatching == false {
            return Self(profile.profileIndex == nil ? "Local profile" : "Account profile")
        }
        return nil
    }

    static func caption(for profile: Profile, home: HomePreferences?,
                        read: (UUID) throws -> Data) -> Self {
        if let hidden = privateCaption(for: profile, home: home) { return hidden }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return summary(try decoder.decode([WatchHistoryEntry].self, from: read(profile.id)), home: home)
        } catch CocoaError.fileReadNoSuchFile {
            return .empty
        } catch {
            return Self("Progress unavailable")
        }
    }
}

/// Synchronise with any launch migration, then release the writer immediately.
/// Decoding even a long history must not hold up progress writes or a flush.
actor ProfilePickerHistory {
    func load(for profile: Profile, home: HomePreferences?) async -> ProfilePickerProgress {
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            PersistenceWriter.shared.enqueue { ready.resume() }
        }
        guard !Task.isCancelled else { return .empty }
        // WatchHistory.read moves corrupt files aside. A caption is read-only.
        return ProfilePickerProgress.caption(for: profile, home: home) { id in
            try Data(contentsOf: Settings.historyFile(profileKey: id.uuidString), options: .mappedIfSafe)
        }
    }
}
