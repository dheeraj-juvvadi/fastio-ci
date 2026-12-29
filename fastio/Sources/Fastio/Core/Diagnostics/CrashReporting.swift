import Foundation
import Combine
import MetricKit
import AppKit

private final class CrashRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class CrashReporting: ObservableObject {
    struct Delivery: Equatable {
        let status: Int
        var retryAfter: TimeInterval? = nil
    }
    private struct Pending: Codable {
        var report: FastioCrashReport
        var attempts: Int
        var due: Date
        var expires: Date
    }
    private struct State: Codable {
        let endpoint: URL
        let since: Date
        var pending: [Pending]
        var seen: [String]
    }
    static let shared = CrashReporting(
        endpoint: validatedEndpoint(Bundle.main.object(forInfoDictionaryKey: "FastioCrashReportURL") as? String),
        file: StoreLocation.directory.appending(path: "crash-reporting.json"),
        localDiagnostics: .live)
    let endpoint: URL?
    @Published private(set) var enabled = false
    @Published private(set) var notice: String?
    @Published private(set) var previousRun: PreviousRunSummary?
    private let localDiagnostics: NativeLaunchDiagnostics?
    private var termination: AnyCancellable?
    private let file: URL
    private let now: () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let send: @MainActor (URLRequest) async throws -> Delivery
    private let useMetricKit: Bool
    private var state: State?
    private var generation = UUID()
    private var generationForWorker = UUID()
    private var subscriber: FastioCrashSubscriber?
    private var worker: Task<Void, Never>?
    private var started = false
    private var sleeping = false

    static func validatedEndpoint(_ raw: String?) -> URL? {
        guard let raw, let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url.url
    }

    init(endpoint: URL?, file: URL, now: @escaping () -> Date = Date.init,
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         localDiagnostics: NativeLaunchDiagnostics? = nil,
         send: (@MainActor (URLRequest) async throws -> Delivery)? = nil) {
        self.endpoint = Self.validatedEndpoint(endpoint?.absoluteString)
        self.file = file; self.now = now; self.sleep = sleep
        self.localDiagnostics = localDiagnostics
        useMetricKit = send == nil
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.urlCache = nil
        let session = URLSession(configuration: config, delegate: CrashRedirectPolicy(), delegateQueue: nil)
        self.send = send ?? { request in
            let (_, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return Delivery(status: response.statusCode,
                            retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        }
    }

    func start() {
        guard !started else { return }
        started = true
        // Local detection works in manual builds and never enters the
        // optional publisher queue, even when sharing is enabled.
        if let localDiagnostics {
            termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
                .sink { _ in localDiagnostics.finish() }
            localDiagnostics.start { [weak self] summary in self?.previousRun = summary }
        }
        guard let endpoint, let raw = try? Data(contentsOf: file), raw.count < 2_000_000,
              let restored = try? JSONDecoder().decode(State.self, from: raw),
              restored.endpoint == endpoint else {
            // A changed publisher address needs a new opt-in.
            try? FileManager.default.removeItem(at: file)
            return
        }
        var checked = restored
        checked.pending = Array(restored.pending.filter { (0...4).contains($0.attempts) && $0.expires > now() }.suffix(20))
        checked.seen = Array(restored.seen.suffix(160))
        state = checked; enabled = true
        subscribe()
        schedule()
    }

    func dismissPreviousRun() { previousRun = nil }

    func setEnabled(_ value: Bool) {
        guard let endpoint else { return }
        if !started { start() }
        guard value != enabled else { return }
        generation = UUID()
        if value {
            state = State(endpoint: endpoint, since: now(), pending: [], seen: [])
            guard save() else { state = nil; return }
            enabled = true; notice = nil; subscribe()
        } else {
            enabled = false; state = nil
            worker?.cancel(); worker = nil; sleeping = false
            if let subscriber { MXMetricManager.shared.remove(subscriber) }
            subscriber = nil
            do {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                notice = nil
            } catch { notice = "Reporting stopped. Could not clear saved consent on disk." }
        }
    }

    private func subscribe() {
        guard useMetricKit, subscriber == nil else { return }
        let token = generation
        let observer = FastioCrashSubscriber { [weak self] begin, end, ordinal, report in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.receive(report, begin: begin, end: end, index: ordinal)
            }
        }
        subscriber = observer
        MXMetricManager.shared.add(observer)
    }

    func receive(_ report: FastioCrashReport, begin: Date, end: Date, index: Int) {
        guard enabled, let since = state?.since, begin >= since, end >= begin else { return }
        let key = report.localKey(window: end, index: index)
        guard state?.seen.contains(key) == false else { return }
        state?.seen.append(key)
        if (state?.seen.count ?? 0) > 160 { state?.seen.removeFirst() }
        if (state?.pending.count ?? 0) >= 20 { state?.pending.removeFirst() }
        state?.pending.append(.init(report: report, attempts: 0, due: now(), expires: now().addingTimeInterval(7 * 86_400)))
        guard save() else { return }
        if sleeping {
            // A fresh report can be sent while an older one is backing off.
            generationForWorker = UUID()
            worker?.cancel(); worker = nil; sleeping = false
        }
        schedule()
    }

    @discardableResult private func save() -> Bool {
        guard let state else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { notice = "Could not save the crash-report queue."; return false }
    }

    private func schedule() {
        guard worker == nil, state?.pending.isEmpty == false else { return }
        let token = generation, job = generationForWorker
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if generation == token && generationForWorker == job { worker = nil; sleeping = false } }
            while !Task.isCancelled, enabled, generation == token, generationForWorker == job,
                  let first = state?.pending.min(by: { $0.due < $1.due }), let endpoint {
                if now() >= first.expires {
                    state?.pending.removeAll { $0.report.reportID == first.report.reportID }
                    _ = save()
                    continue
                }
                let delay = first.due.timeIntervalSince(now())
                if delay > 0 {
                    sleeping = true
                    do { try await sleep(min(3_600, delay)) } catch { return }
                    guard generationForWorker == job && generation == token else { return }
                    sleeping = false
                    continue
                }
                var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(first.report.reportID.uuidString, forHTTPHeaderField: "Idempotency-Key")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                guard let body = try? encoder.encode(first.report) else {
                    state?.pending.removeAll { $0.report.reportID == first.report.reportID }
                    _ = save()
                    continue
                }
                request.httpBody = body
                let result = try? await send(request)
                guard enabled, !Task.isCancelled, generation == token,
                      let index = state?.pending.firstIndex(where: { $0.report.reportID == first.report.reportID }) else { continue }
                let status = result?.status ?? 0
                let retryable = status == 0 || status == 408 || status == 429 || (500...599).contains(status)
                if retryable && first.attempts < 4 {
                    let backoff = [60.0, 300, 1_800, 21_600][first.attempts]
                    let after = result?.retryAfter ?? 0
                    state?.pending[index].attempts += 1
                    state?.pending[index].due = now().addingTimeInterval(max(backoff, min(7 * 86_400, after.isFinite ? after : 0)))
                } else { state?.pending.remove(at: index) }
                if !save() { return }
            }
        }
    }
}
