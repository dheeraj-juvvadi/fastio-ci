import Foundation
import WebKit

@MainActor final class PluginFetchBridge: NSObject, WKScriptMessageHandlerWithReply {
    private var requests = 0
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        requests += 1
        guard requests <= 40, let input = message.body as? [String: Any],
              let raw = input["url"] as? String, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme ?? ""), url.host != nil,
              url.user == nil, url.password == nil else { replyHandler(nil, "Unsupported plugin request."); return }
        var request = HTTP.request(url: url, method: input["method"] as? String ?? "GET")
        for (key, value) in input["headers"] as? [String: String] ?? [:] {
            guard !["host", "content-length"].contains(key.lowercased()),
                  !key.contains("\n"), !key.contains("\r"), !value.contains("\n"), !value.contains("\r") else { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body = input["body"] as? String { request.httpBody = Data(body.utf8) }
        Task {
            do {
                let data = try await SourceHTTP.data(request, maximumBytes: 4 * 1024 * 1024)
                guard let text = String(data: data, encoding: .utf8) else { throw SourceServiceError.invalidResponse }
                replyHandler(["text": text, "status": 200], nil)
            } catch { replyHandler(nil, "Plugin network request failed.") }
        }
    }
}

/// WebKit executes untrusted repository code in a separate web content process.
/// No page is presented, no credentials are injected, and each run is bounded.
@MainActor final class PluginExecution: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Data, Error>?
    private var timeout: Task<Void, Never>?
    private let source: PluginExecutionSource
    private let arguments: [String: Any]
    private var readingSettings = false

    init(source: PluginExecutionSource, tmdbID: String, type: String, video: Video?) {
        self.source = source
        arguments = ["tmdbID": tmdbID, "mediaType": type == "series" ? "tv" : type, "scraperID": source.scraper.id,
                     "settings": (source.repository.scraperSettings?[source.scraper.id] ?? [:]).mapValues(\.javascriptValue),
                     "season": video?.season as Any? ?? NSNull(), "episode": video?.episode as Any? ?? NSNull()]
    }

    func run() async throws -> [PluginStreamResult] {
        let data = try await execute()
        let items = try JSONDecoder().decode([PluginStreamResult].self, from: data)
        return Array(items.prefix(500))
    }

    func settingsLayout() async throws -> [PluginSettingsField] {
        readingSettings = true
        let data = try await execute()
        return try JSONDecoder().decode([PluginSettingsField].self, from: data)
    }

    private func execute() async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                config.userContentController.addScriptMessageHandler(PluginFetchBridge(), contentWorld: .defaultClient, name: "pluginFetch")
                let view = WKWebView(frame: .zero, configuration: config)
                view.navigationDelegate = self
                webView = view
                view.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(PluginStreamSources.perPluginTimeout))
                    guard !Task.isCancelled else { return }
                    self?.finish(.failure(SourceServiceError.unsupported("This plugin timed out. Retry or disable it.")))
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) } }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let call = readingSettings
            ? "let layout = module.exports.onSettings || globalThis.onSettings; return JSON.stringify(typeof layout === 'function' ? await layout() : []);"
            : "let get = module.exports.getStreams || globalThis.getStreams; if (typeof get !== 'function') throw new Error('Missing getStreams'); return JSON.stringify(await get(tmdbID, mediaType, season ?? undefined, episode ?? undefined) || []);"
        let script = Self.bridge + "\nglobalThis.SCRAPER_ID = scraperID; globalThis.SCRAPER_SETTINGS = settings;"
            + "globalThis.global = globalThis;\nvar module = {exports:{}}; var exports = module.exports;\n"
            + source.code + "\n" + call
        Task { [weak self] in
            guard let arguments = self?.arguments, self?.webView === webView,
                  self?.continuation != nil else { return }
            do {
                let value = try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .defaultClient)
                guard let text = value as? String, text.utf8.count <= 2 * 1024 * 1024 else {
                    self?.finish(.failure(SourceServiceError.invalidResponse)); return
                }
                self?.finish(.success(Data(text.utf8)))
            } catch {
                self?.finish(.failure(SourceServiceError.unsupported("This plugin could not run. It may require unsupported runtime features.")))
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(SourceServiceError.invalidResponse)) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(SourceServiceError.invalidResponse)) }

    private func finish(_ result: Result<Data, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel(); timeout = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pluginFetch", contentWorld: .defaultClient)
        webView?.navigationDelegate = nil
        webView = nil
        continuation.resume(with: result)
    }

    private static let bridge = """
    globalThis.console = {log(){}, warn(){}, error(){}, info(){}, debug(){}};
    globalThis.fetch = async function(input, options = {}) {
        const url = typeof input === 'string' ? input : input.url;
        const headers = Object.fromEntries(new Headers(options.headers || {}));
        const result = await window.webkit.messageHandlers.pluginFetch.postMessage({
            url, method: options.method || 'GET', headers, body: options.body == null ? null : String(options.body)
        });
        return new Response(result.text, {status: result.status});
    };
    """
}
