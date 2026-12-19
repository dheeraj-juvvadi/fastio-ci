import Foundation

/// Recovery for documents that fail to decode. The bad file is renamed next to
/// the original (never deleted) so a user can recover rows by hand, and the
/// next save cannot silently overwrite the only copy.
///
/// At most `keepLimit` backups stay beside the document; older ones move to a
/// `corrupt-archive` subfolder so a store that keeps failing at launch cannot
/// fill the profile directory.
enum UnreadableFile {
    static let keepLimit = 5
    static let archiveFolderName = "corrupt-archive"

    static func preserve(_ file: URL, error: Error? = nil) {
        let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        let aside = URL(fileURLWithPath: file.path + ".bak-\(stamp)")
        guard (try? FileManager.default.moveItem(at: file, to: aside)) != nil else { return }
        if let error {
            print("[fastio] unreadable \(file.lastPathComponent) moved to \(aside.lastPathComponent): \(error.localizedDescription)")
        }
        pruneBackups(for: file)
    }

    /// Oldest first, ordered by the time the copy was made (falling back to
    /// the name, which starts with a timestamp, for equal dates).
    static func backups(for file: URL) -> [URL] {
        let directory = file.deletingLastPathComponent()
        let prefix = file.lastPathComponent + ".bak-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names.filter { $0.hasPrefix(prefix) }
            .map { directory.appendingPathComponent($0) }
            .sorted { lhs, rhs in
                let left = modificationDate(lhs)
                let right = modificationDate(rhs)
                if left == right { return lhs.lastPathComponent < rhs.lastPathComponent }
                return left < right
            }
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }

    static func pruneBackups(for file: URL) {
        let all = backups(for: file)
        guard all.count > keepLimit else { return }
        let archive = file.deletingLastPathComponent()
            .appendingPathComponent(archiveFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        for old in all.prefix(all.count - keepLimit) {
            var destination = archive.appendingPathComponent(old.lastPathComponent)
            var suffix = 1
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = archive.appendingPathComponent(old.lastPathComponent + "-\(suffix)")
                suffix += 1
            }
            try? FileManager.default.moveItem(at: old, to: destination)
        }
    }
}
