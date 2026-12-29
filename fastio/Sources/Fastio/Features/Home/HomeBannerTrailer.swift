import SwiftUI
import WebKit

enum HomeBannerTrailer {
    static func videoKey(_ value: String?) -> String? {
        guard let value else { return nil }
        let key: String?
        if let url = URLComponents(string: value), url.scheme == "https", let host = url.host?.lowercased() {
            switch host {
            case "youtu.be":
                key = url.path.split(separator: "/").count == 1 ? String(url.path.dropFirst()) : nil
            case "youtube.com", "www.youtube.com", "m.youtube.com", "www.youtube-nocookie.com":
                let path = url.path.split(separator: "/")
                if url.path == "/watch" { key = url.queryItems?.first(where: { $0.name == "v" })?.value }
                else if path.count == 2 && path[0] == "embed" { key = String(path[1]) }
                else { key = nil }
            default: key = nil
            }
        } else { key = value }
        guard let key, key.utf8.count == 11,
              key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 95 || $0 == 45 }) else { return nil }
        return key
    }

    static func embeddedKey(in item: MediaItem) -> String? {
        let references = (item.trailers ?? []) + (item.trailerStreams ?? [])
        for reference in references {
            if let kind = reference.type, !["trailer", "teaser"].contains(kind.lowercased()) { continue }
            if let key = videoKey(reference.ytId) ?? videoKey(reference.source) { return key }
        }
        return nil
    }

    @MainActor static func resolve(_ item: MediaItem) async -> String? {
        if let key = embeddedKey(in: item) { return key }
        guard !Task.isCancelled else { return nil }
        let detail = MetaDetailLoader(item: item)
        await detail.load(settings: Settings.shared)
        guard !Task.isCancelled else { return nil }
        if let key = embeddedKey(in: detail.item) { return key }
        let client = TmdbClient(settings: EnrichmentStore.shared.settings)
        guard client.configuration.isConfigured else { return nil }
        return try? await client.bannerTrailerKey(for: item)
    }

    static func shouldRequest(active: Bool, visible: Bool, movieActive: Bool,
                              explicit: Bool, automatic: Bool, reduceMotion: Bool, scrolling: Bool = false) -> Bool {
        active && visible && !movieActive && !scrolling && (explicit || (automatic && !reduceMotion))
    }
}

/// A single visible official YouTube embed. No movie source lookup, prebuffer,
/// cookies shared with Safari, or intercepted media requests.
struct HomeTrailerPlayer: NSViewRepresentable {
    let videoID: String
    var muted = true
    var startSeconds = 0
    var onPlaying: () -> Void = {}
    var onCompleted: () -> Void = {}
    let onFinish: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var finish: (() -> Void)?
        var started: (() -> Void)?
        var muted = true
        var completed: (() -> Void)?
        var timeout: Task<Void, Never>?

        @MainActor func stop() {
            timeout?.cancel()
            timeout = nil
            finish = nil
            completed = nil
            started = nil
        }
        @MainActor func end() {
            let callback = finish
            stop()
            callback?()
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let event = message.body as? String else { return }
            if event == "playing" {
                timeout?.cancel()
                started?()
                started = nil
            } else if event == "completed" {
                completed?()
                end()
            } else if event == "finished" { end() }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.targetFrame else { decisionHandler(.cancel); return }
            // Keep navigation within the official embed, including its own frames.
            // User-selected outbound links must not replace Home with a website.
            if target.isMainFrame, action.navigationType == .linkActivated {
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { end() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { end() }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { end() }
    }

    @MainActor private static weak var activeView: WKWebView?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let coordinator = context.coordinator
        configuration.userContentController.add(coordinator, name: "trailer")
        coordinator.finish = onFinish
        coordinator.completed = onCompleted
        coordinator.started = onPlaying
        coordinator.muted = muted
        // A poster can take over on the same view-update pass as a hero.
        // Stop the previous embed before starting its replacement.
        if let previous = Self.activeView {
            previous.pauseAllMediaPlayback(completionHandler: nil)
            previous.stopLoading()
            previous.loadHTMLString("", baseURL: nil)
        }
        let web = WKWebView(frame: .zero, configuration: configuration)
        Self.activeView = web
        web.navigationDelegate = coordinator
        let identity = Bundle.main.bundleIdentifier ?? "com.fastio.app"
        let base = URL(string: "https://\(identity)/")!
        if let html = Self.playerPage(videoID: videoID, muted: muted, start: startSeconds) {
            web.loadHTMLString(html, baseURL: base)
        }
        coordinator.timeout = Task { @MainActor [weak coordinator] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            coordinator?.end()
        }
        return web
    }
    static func playerPage(videoID: String, muted: Bool, start: Int) -> String? {
        guard let id = HomeBannerTrailer.videoKey(videoID) else { return nil }
        return """
            <!doctype html><meta name="referrer" content="strict-origin-when-cross-origin">
            <style>html,body,#player{width:100%;height:100%;padding:0;margin:0;border:0;background:#111}</style>
            <div id="player"></div>
            <script>
            function tell(value){window.webkit.messageHandlers.trailer.postMessage(value)}
            function onYouTubeIframeAPIReady(){
              window.trailerPlayer = new YT.Player('player',{host:'https://www.youtube-nocookie.com',videoId:'\(id)',
                playerVars:{playsinline:1,start:\(min(5, max(0, start))),origin:location.origin},
                events:{onReady:e=>{e.target.\(muted ? "mute" : "unMute")();e.target.playVideo()},
                  onStateChange:e=>{if(e.data===1)tell('playing');if(e.data===0)tell('completed')},
                  onAutoplayBlocked:()=>tell('finished'),onError:()=>tell('finished')}});
            }
            </script><script src="https://www.youtube.com/iframe_api"></script>
            """
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.muted != muted else { return }
        context.coordinator.muted = muted
        let action = muted ? "mute" : "unMute"
        webView.evaluateJavaScript("window.trailerPlayer?.\(action)()")
    }
    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        if activeView === webView { activeView = nil }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "trailer")
        webView.navigationDelegate = nil
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }
}
