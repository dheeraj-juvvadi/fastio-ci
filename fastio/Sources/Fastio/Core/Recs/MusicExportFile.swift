import Darwin
import Foundation

enum MusicExportIssue: Error, Equatable {
    case unreadable, tooLarge, invalid, empty, changed, busy, storage
}

/// Access lasts for one bounded read of the file chosen in the native picker.
/// The preview and confirmation never need the URL or a security bookmark.
enum MusicExportFile {
    static let byteLimit = 32 * 1_024 * 1_024

    @concurrent static func read(_ url: URL) async throws -> MusicExportPreview {
        try Task.checkCancellation()
        do {
            return try MusicExportXML.decode(contents(of: url))
        } catch is CancellationError {
            throw CancellationError()
        } catch let problem as MusicExportIssue {
            throw problem
        } catch {
            // System and parser errors can include a path or library metadata.
            throw MusicExportIssue.unreadable
        }
    }

    static func accepts(_ url: URL) -> Bool {
        guard url.isFileURL, url.baseURL == nil, url.absoluteString.hasPrefix("file:///"),
              !url.absoluteString.hasPrefix("file:////"), url.host?.isEmpty != false,
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, !url.hasDirectoryPath,
              url.pathExtension.lowercased() == "xml" else { return false }
        let encoded = url.path(percentEncoded: true).lowercased()
        guard !encoded.contains("%00"), !encoded.contains("%2f"), !encoded.contains("%5c") else { return false }
        let path = url.path(percentEncoded: false)
        return path.hasPrefix("/") && !path.hasPrefix("//") && !path.contains("\\") && !path.utf8.contains(0)
    }

    private static func contents(of url: URL) throws -> Data {
        guard accepts(url) else { throw MusicExportIssue.unreadable }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        // Check placeholders before opening the file, then bind the check to
        // the actual descriptor. Never open a pipe, alias, symlink or remote volume.
        var before = stat()
        guard lstat(url.path, &before) == 0, isLocalFile(before),
              let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey, .isAliasFileKey]),
              values.volumeIsLocal == true, values.isUbiquitousItem != true, values.isAliasFile != true
        else { throw MusicExportIssue.unreadable }
        guard before.st_size > 0 else { throw MusicExportIssue.invalid }
        guard before.st_size <= byteLimit else { throw MusicExportIssue.tooLarge }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else { throw MusicExportIssue.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }

        func unchanged() -> Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && isLocalFile(info)
                && info.st_dev == before.st_dev && info.st_ino == before.st_ino && info.st_size == before.st_size
                && info.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
                && info.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        }
        guard unchanged() else { throw MusicExportIssue.unreadable }
        let size = Int(before.st_size)
        var bytes = Data(capacity: size)
        while bytes.count < size {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: min(256 * 1_024, size - bytes.count)), !chunk.isEmpty
            else { throw MusicExportIssue.unreadable }
            bytes.append(chunk)
        }
        guard unchanged() else { throw MusicExportIssue.unreadable }
        return bytes
    }

    private static func isLocalFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
    }
}
