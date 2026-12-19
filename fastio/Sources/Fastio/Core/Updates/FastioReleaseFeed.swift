import Foundation

enum UpdateAudience: String, CaseIterable, Identifiable {
    case stable, beta, all
    var id: Self { self }
    var title: String {
        switch self {
        case .stable: "Stable"
        case .beta: "Stable and beta"
        case .all: "All releases"
        }
    }
    func includes(_ stage: FastioRelease.Stage) -> Bool {
        switch self {
        case .stable: stage == .stable
        case .beta: stage != .nightly
        case .all: true
        }
    }
}

/// Release metadata only. There is deliberately no executable or download URL in the schema.
struct FastioRelease: Decodable, Equatable, Identifiable {
    enum Stage: String, Decodable { case stable, beta, nightly }
    let version: String
    let build: Int
    let stage: Stage
    let minimumMacOS: String
    let architectures: [String]
    let notes: String?
    var id: Int { build }
}

struct FastioReleaseFeed {
    static let maximumBytes = 512 * 1024
    enum FeedError: Error, Equatable { case invalidFeed, wrongProduct, tooLarge, badResponse }

    private struct Feed: Decodable {
        let schema: Int
        let bundleID: String
        let releases: [FastioRelease]
    }

    static func trustedURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    static var architecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    static func releases(in data: Data, audience: UpdateAudience, os: OperatingSystemVersion,
                         architecture: String) throws -> [FastioRelease] {
        guard data.count <= maximumBytes else { throw FeedError.tooLarge }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        guard feed.schema == 1 else { throw FeedError.invalidFeed }
        guard feed.bundleID == "com.fastio.app" else { throw FeedError.wrongProduct }
        var builds = Set<Int>()
        var matches: [FastioRelease] = []
        for release in feed.releases {
            guard release.build > 0, builds.insert(release.build).inserted,
                  !release.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !release.architectures.isEmpty,
                  let minimum = osComponents(release.minimumMacOS) else { throw FeedError.invalidFeed }
            let current = [os.majorVersion, os.minorVersion, os.patchVersion]
            guard audience.includes(release.stage), !current.lexicographicallyPrecedes(minimum),
                  release.architectures.contains(architecture) || release.architectures.contains("universal") else { continue }
            matches.append(release)
        }
        return matches.sorted { $0.build > $1.build }
    }

    private static func osComponents(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(part) else { return nil }
            result.append(number)
        }
        guard result.first != 0 else { return nil }
        return result + Array(repeating: 0, count: 3 - result.count)
    }

    /// The code-signed bundle selects the feed. No account tokens, cookies,
    /// signed media links or identifying profile data accompany a check.
    static func fetch(_ url: URL, session: URLSession? = nil) async throws -> Data {
        guard trustedURL(url.absoluteString) != nil else { throw FeedError.invalidFeed }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let transport = session ?? URLSession(configuration: configuration)
        defer { if session == nil { transport.invalidateAndCancel() } }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await transport.bytes(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw FeedError.badResponse }
        guard http.expectedContentLength <= Int64(maximumBytes) else { throw FeedError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw FeedError.tooLarge }
            data.append(byte)
        }
        return data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
