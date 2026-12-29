import Darwin
import Foundation

/// The only values a system report can contribute to Settings. In particular,
/// exception reasons, paths, command lines and symbols never leave the parser.
enum PreviousRunSummary: Equatable, Sendable {
    enum Signal: String, Sendable {
        case abort = "SIGABRT", segmentation = "SIGSEGV", bus = "SIGBUS"
        case trap = "SIGTRAP", instruction = "SIGILL", arithmetic = "SIGFPE"
    }

    case interrupted
    case crash(Signal?)

    var text: String {
        switch self {
        case .interrupted:
            "Fastio didn’t finish quitting. This can happen after a force quit or a power loss."
        case .crash(let signal):
            "macOS recorded a Fastio crash" + (signal.map { " (\($0.rawValue))" } ?? "") + "."
        }
    }
}

/// A marker is evidence of an interrupted shutdown, not proof of a crash.
/// Only inspect Fastio reports matching the previous process and its lifetime.
/// This path has no dependency on MetricKit, reporting consent or transport.
struct NativeLaunchDiagnostics: Sendable {
    struct Marker: Codable, Equatable, Sendable {
        let pid: Int32
        let startedAt: Date
    }

    static var live: Self {
        Self(marker: StoreLocation.directory.appendingPathComponent("running.json"),
             reports: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
             run: Marker(pid: ProcessInfo.processInfo.processIdentifier, startedAt: Date()))
    }

    let marker: URL
    let reports: URL
    let run: Marker
    private let queue = DispatchQueue(label: "com.fastio.launch-marker", qos: .utility)

    init(marker: URL, reports: URL, run: Marker) {
        self.marker = marker
        self.reports = reports
        self.run = run
    }

    func start(_ present: @escaping @MainActor @Sendable (PreviousRunSummary) -> Void) {
        queue.async {
            guard let previous = recordLaunch() else { return }
            // Termination waits only for the tiny marker write, never a scan.
            Task.detached(priority: .utility) {
                let result = summary(for: previous)
                await present(result)
            }
        }
    }

    func finish() {
        queue.sync {
            guard readMarker() == run else { return }
            _ = Darwin.unlink(marker.path)
        }
    }

    private func readMarker() -> Marker? {
        guard let data = Self.read(marker, limit: 512),
              let previous = try? JSONDecoder().decode(Marker.self, from: data),
              previous.pid > 0 else { return nil }
        return previous
    }

    func recordLaunch() -> Marker? {
        let previous = readMarker()
        if let previous, previous.pid != run.pid,
           Darwin.kill(previous.pid, 0) == 0 || errno == EPERM {
            // Another running copy still owns the marker.
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(run).write(to: marker, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        } catch { return nil }
        guard let previous, previous.startedAt < run.startedAt else { return nil }
        return previous
    }

    func summary(for previous: Marker) -> PreviousRunSummary {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        var directory = stat()
        guard lstat(reports.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
              ) else { return .interrupted }
        let candidates = urls.compactMap { url -> (URL, Date)? in
            let name = url.lastPathComponent.lowercased()
            guard name.hasPrefix("fastio-") || name.hasPrefix("fastio_"),
                  ["ips", "crash"].contains(url.pathExtension),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let date = values.contentModificationDate, date >= previous.startedAt, date <= run.startedAt
            else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in candidates.prefix(8) {
            guard let bytes = Self.read(url, limit: 4 * 1024 * 1024) else { continue }
            let result = url.pathExtension == "ips"
                ? Self.parseIPS(bytes, pid: previous.pid) : Self.parseLegacy(bytes, pid: previous.pid)
            if let result { return result }
        }
        return .interrupted
    }

    private static func read(_ url: URL, limit: Int) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0, info.st_size <= limit,
              let bytes = try? file.read(upToCount: limit + 1), bytes.count == info.st_size else { return nil }
        return bytes
    }

    private struct Header: Decodable {
        let bundleID: String?
        let bug_type: String?
    }

    private struct Report: Decodable {
        struct Identity: Decodable { let CFBundleIdentifier: String? }
        struct Exception: Decodable { let type: String; let signal: String? }
        let procName: String
        let pid: Int32
        let bundleInfo: Identity?
        let exception: Exception
    }

    private static func parseIPS(_ bytes: Data, pid: Int32) -> PreviousRunSummary? {
        // macOS writes a one-line metadata object followed by the report.
        let decoder = JSONDecoder()
        let header: Header?
        let body: Data
        if let newline = bytes.firstIndex(of: 10),
           let metadata = try? decoder.decode(Header.self, from: bytes[..<newline]),
           bytes[bytes.index(after: newline)...].contains(where: { $0 > 32 }) {
            header = metadata
            body = bytes[bytes.index(after: newline)...]
        } else {
            // Some reports have a single JSON object, possibly newline-terminated.
            header = try? decoder.decode(Header.self, from: bytes)
            body = bytes
        }
        guard header?.bug_type == nil || header?.bug_type == "309",
              let report = try? decoder.decode(Report.self, from: body), report.pid == pid,
              report.procName.lowercased() == "fastio", report.exception.type.hasPrefix("EXC_"),
              (report.bundleInfo?.CFBundleIdentifier ?? header?.bundleID) == "com.fastio.app",
              header?.bundleID == nil || header?.bundleID == "com.fastio.app" else { return nil }
        return classify(report.exception.signal)
    }

    private static func parseLegacy(_ bytes: Data, pid: Int32) -> PreviousRunSummary? {
        let lines = String(decoding: bytes.prefix(16_384), as: UTF8.self).split(whereSeparator: \.isNewline).prefix(64)
        func field(_ label: String) -> String? {
            guard let line = lines.first(where: { $0.hasPrefix(label) }) else { return nil }
            return line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
        }
        guard field("Process:")?.lowercased() == "fastio [\(pid)]",
              field("Identifier:") == "com.fastio.app", let exception = field("Exception Type:"),
              exception.hasPrefix("EXC_") else { return nil }
        let code = exception.split(separator: " ").last?.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        return classify(code)
    }

    private static func classify(_ code: String?) -> PreviousRunSummary {
        if code == "SIGKILL" || code == "SIGTERM" { return .interrupted }
        return .crash(code.flatMap(PreviousRunSummary.Signal.init(rawValue:)))
    }
}
