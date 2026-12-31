import Foundation
import Testing
@testable import Fastio

@MainActor
struct PreheatSourceButtonTests {
    @Test func onlyTheManualPickerCanEnableItsOwnButtonsOverAModal() {
        #expect(PreheatTrackingMode(enabled: true, context: [], sourcePicker: false) == .browse)
        #expect(PreheatTrackingMode(enabled: true, context: .modal, sourcePicker: false) == .disabled)
        #expect(PreheatTrackingMode(enabled: true, context: .modal, sourcePicker: true) == .streams)
        #expect(PreheatTrackingMode(enabled: false, context: .modal, sourcePicker: true) == .disabled)
        #expect(PreheatTrackingMode(enabled: true, context: [.modal, .pin], sourcePicker: true) == .disabled)
        #expect(PreheatTrackingMode(enabled: true, context: [.modal, .profile], sourcePicker: true) == .disabled)

        func permits(_ autoplay: StreamAutoplayMode?, explicit: Bool = false, picked: Bool = false,
                     replacing: Bool = false, panel: Bool = false, playing: Bool = false, external: Bool = false) -> Bool {
            StreamButtonPreheat.permitsHover(explicit: explicit, picked: picked, autoplay: autoplay,
                replacing: replacing, inPlayer: panel, playing: playing, external: external)
        }
        #expect(!permits(nil))
        #expect(!permits(.firstStream))
        #expect(!permits(.bestScore))
        #expect(permits(.manual))
        #expect(permits(.firstStream, explicit: true))
        #expect(permits(.firstStream, picked: true))
        #expect(!permits(.manual, replacing: true))
        #expect(!permits(.manual, panel: true))
        #expect(!permits(.manual, playing: true))
        #expect(!permits(.manual, external: true))
    }

    @Test func linkIdentityIsOpaqueAndChangesWhenTheSignedURLOrResumeChoiceChanges() {
        let item = MediaItem(id: "film", type: .movie, name: "Fixture")
        let target = DetailSourceTarget(item: item, video: nil, profile: UUID())
        var row = ScoredStream(stream: Stream(url: "https://media.invalid/file?tag=first", infoHash: "same"),
                               addonName: "Fixture", addonLogo: nil)
        let id = StreamButtonPreheat.id(for: row, target: target, startOver: false)
        #expect(!id.contains("media.invalid"))
        #expect(!id.contains("first"))
        #expect(id == StreamButtonPreheat.id(for: row, target: target, startOver: false))
        #expect(id != StreamButtonPreheat.id(for: row, target: target, startOver: true))
        row.stream.url = "https://media.invalid/file?tag=second"
        #expect(id != StreamButtonPreheat.id(for: row, target: target, startOver: false))
        #expect(StreamButtonPreheat.allowsLink(row.stream))
        var hints = BehaviorHints()
        hints.proxyHeaders = .init(request: ["X-Fixture": "required"])
        row.stream.behaviorHints = hints
        #expect(!StreamButtonPreheat.allowsLink(row.stream))
        #expect(!StreamButtonPreheat.allowsLink(Stream(infoHash: "hash-only")))
        #expect(!StreamButtonPreheat.allowsLink(Stream(url: "magnet:?xt=urn:btih:example")))
        #expect(!StreamButtonPreheat.allowsLink(Stream(url: "file:///offline")))
        #expect(!StreamButtonPreheat.allowsLink(Stream(url: "https://media.invalid", name: "[TB⏳] Pending")))
    }

    @Test func onlyHighConfidenceCanClaimTheLinkAndNeverStartsAnotherDetailsRead() async {
        let hover = StreamHoverWarmup()
        let item = MediaItem(id: "film", type: .movie, name: "Fixture")
        let source = PlayerBridge.PlaybackSource(addonBase: nil, type: "movie", id: item.id,
            season: nil, episode: nil, matchToken: nil, matchName: nil)
        let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        let action = PreheatPlayback.Action.stream(Stream(url: "https://media.invalid/film"),
                                                   source: source, startFromBeginning: false)
        let intent = PreheatPlayback(item: item, action: action, scope: scope,
                                    claimStream: { hover.claim("one", predicted: true) })
        let viewport = PreheatViewport(size: CGSize(width: 1280, height: 800), scale: 2)
        var starts = 0
        let model = PreheatCoordinator(read: { _, _ in Issue.record("Repeated the picker lookup") },
                                       playback: { _ in starts += 1 })
        defer { model.reset(endingSession: true) }
        #expect(hover.update("one", hot: true))
        let pending = AsyncStream<Void>.makeStream()
        defer { pending.continuation.finish() }
        let fallback = Task { for await _ in pending.stream { break } }
        hover.task = fallback
        model.consider(id: "one", confidence: 0.899, destination: .playback(intent), viewport: viewport)
        #expect(model.activeID == nil)
        for _ in 0..<4 {
            model.consider(id: "one", confidence: 0.90, destination: .playback(intent), viewport: viewport)
        }
        for _ in 0..<3 { await Task(priority: .utility) { @MainActor in }.value }
        #expect(starts == 1)
        #expect(fallback.isCancelled)
        #expect(!hover.claim("one", predicted: false))
        #expect(hover.update("two", hot: true))
        #expect(!hover.update("one", hot: false))
        #expect(hover.claim("two", predicted: false))
        #expect(!hover.claim("two", predicted: true))
        hover.setScrolling(true)
        #expect(!hover.update("three", hot: true))
        #expect(!hover.claim("two", predicted: true))
        hover.setScrolling(false)
        #expect(hover.update("three", hot: true))
        hover.cancel()
        #expect(!hover.claim("three", predicted: true))
    }
}
