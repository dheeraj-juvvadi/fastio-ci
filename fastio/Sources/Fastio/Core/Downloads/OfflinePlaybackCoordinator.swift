import Foundation

/// Adapts verified offline files to the public player entry. Playback, seeking
/// and history remain owned by PlayerBridge and its profile-bound session.
@MainActor
final class OfflinePlaybackCoordinator {
    struct Request {
        let item: DownloadItem
        let url: URL
        let startFromBeginning: Bool

        var itemID: String {
            let original = item.itemID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let original, !original.isEmpty { return original }
            return "offline:\(item.id.uuidString)"
        }
        var mediaType: MediaType {
            item.mediaType.flatMap(MediaType.init(rawValue:)) ?? (item.season == nil ? .movie : .series)
        }
    }

    static let shared = OfflinePlaybackCoordinator { request in
        PlayerBridge.shared.play(
            stream: Stream(url: request.url.absoluteString), title: request.item.title,
            itemID: request.itemID, mediaType: request.mediaType, poster: request.item.poster,
            season: request.item.season, episode: request.item.episode,
            startFromBeginning: request.startFromBeginning,
            resumeOverride: !request.startFromBeginning && OfflinePlaybackCoordinator.resumePosition(request.item) != nil)
    }

    private let launch: (Request) -> Void

    init(launch: @escaping (Request) -> Void) { self.launch = launch }

    func play(_ item: DownloadItem, rootURL: URL, startFromBeginning: Bool = false) throws {
        let url = try Self.localFile(item, rootURL: rootURL)
        launch(Request(item: item, url: url, startFromBeginning: startFromBeginning))
    }

    static func localFile(_ item: DownloadItem, rootURL: URL) throws -> URL {
        guard item.state == .completed else {
            throw DownloadError.message("Finish downloading this title before playing it offline.")
        }
        guard rootURL.isFileURL, !item.fileName.isEmpty, item.fileName != ".", item.fileName != "..",
              !item.fileName.contains("/"), !item.fileName.contains("\0"),
              !item.fileName.lowercased().hasSuffix(".part") else {
            throw DownloadError.message("This download has an invalid file name. Download it again.")
        }
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let original = root.appendingPathComponent(item.fileName, isDirectory: false)
        let url = original.resolvingSymlinksInPath().standardizedFileURL
        guard url.deletingLastPathComponent().path == root.path,
              (try? original.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            throw DownloadError.message("The saved file is outside the downloads folder.")
        }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey])
        guard values?.isRegularFile == true, values?.isReadable == true,
              let size = values?.fileSize, size > 0,
              let expected = item.bytesTotal ?? item.sizeBytes ?? (item.bytesReceived > 0 ? item.bytesReceived : nil),
              Int64(size) == expected else {
            throw DownloadError.message("The saved file is missing or incomplete. Choose a source to download it again.")
        }
        return url
    }

    static func resumePosition(_ item: DownloadItem) -> Double? {
        let id = Request(item: item, url: URL(fileURLWithPath: "/"), startFromBeginning: false).itemID
        return resumePosition(item, entry: WatchHistory.shared.entry(itemID: id, season: item.season, episode: item.episode))
    }

    static func resumePosition(_ item: DownloadItem, entry: WatchHistoryEntry?) -> Double? {
        let request = Request(item: item, url: URL(fileURLWithPath: "/"), startFromBeginning: false)
        guard item.state == .completed, let entry, entry.itemID == request.itemID,
              entry.season == item.season, entry.episode == item.episode,
              watchedTypeAliases(entry.mediaType).contains(request.mediaType.rawValue),
              !entry.isEffectivelyCompleted,
              entry.positionSeconds.isFinite, entry.durationSeconds.isFinite,
              WatchHistory.shouldStoreProgress(positionSeconds: entry.positionSeconds, durationSeconds: entry.durationSeconds),
              entry.durationSeconds > 0,
              entry.positionSeconds / entry.durationSeconds < PlayerBridge.resumeProgressCeiling else { return nil }
        return entry.positionSeconds
    }
}
