import AVFoundation
import AVKit
import AppKit
import CoreMedia

/// Playback state system PiP reads. Derived from the Now Playing snapshot so
/// PiP and the Control Center tile can never disagree.
struct PiPPlaybackState: Equatable, Sendable {
    var position: Double
    var duration: Double
    var paused: Bool
    var rate: Double

    init(position: Double = 0, duration: Double = 0, paused: Bool = false, rate: Double = 1) {
        self.position = position
        self.duration = duration
        self.paused = paused
        self.rate = rate
    }

    init(_ snapshot: NowPlayingSnapshot) {
        self.init(position: snapshot.elapsed, duration: snapshot.duration, paused: snapshot.paused, rate: snapshot.rate)
    }

    /// 0…duration on the layer's timebase; indefinite while duration is unknown
    /// (PiP then hides the scrubber, which is right for unknown-length media).
    var timeRange: CMTimeRange {
        guard duration.isFinite, duration > 0 else {
            return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    var timebaseRate: Double { paused ? 0 : (rate.isFinite && rate > 0 ? rate : 1) }

    /// mpv commands for the PiP window's own controls.
    static func command(setPlaying playing: Bool) -> [String] { ["set", "pause", playing ? "no" : "yes"] }
    static func command(skip interval: CMTime) -> [String]? {
        RemoteAction.skip(by: interval.seconds).mpvCommand
    }
}

/// The system Picture in Picture window for the mpv picture, fed by
/// `PiPFrameSink`. Created only when the user asks for PiP; gone afterwards.
@MainActor
final class SystemPictureInPicture: NSObject {
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    let sink: PiPFrameSink
    let hostView = NSView()
    private let mpv: EmbeddedMPV
    private var controller: AVPictureInPictureController?
    private var prepareController: Task<Void, Never>?
    private var startDeadline: Task<Void, Never>?
    private var timebase: CMTimebase?
    private(set) var state = PiPPlaybackState()
    private(set) var isActive = false
    private var ended = false

    /// The system window is up; the source view should show its placeholder.
    var onStarted: (() -> Void)?
    /// The PiP could not start (not possible in time, or an error).
    var onFailed: (() -> Void)?
    /// PiP ended for any reason; restore the in-app player.
    var onStopped: (() -> Void)?

    init(mpv: EmbeddedMPV, aspect: Double, state: PiPPlaybackState) {
        self.mpv = mpv
        let size = PiPFrameSizing.pixelSize(window: CGSize(width: 640, height: 360), scale: 2, aspect: aspect)
        sink = PiPFrameSink(width: size.width, height: size.height)
        self.state = state
        super.init()
        hostView.wantsLayer = true
        hostView.layer?.addSublayer(sink.displayLayer)
        hostView.setAccessibilityElement(false)
        var created: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(),
                                           timebaseOut: &created) == noErr, let created {
            timebase = created
            sink.displayLayer.controlTimebase = created
        }
        applyTimebase()
    }

    static func validGeometry(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width >= 1 && rect.size.height >= 1
    }

    // AVKit can report PiP as possible before the layer has a video size.
    // Never give it an empty layer to lay out. The existing timeout returns
    // to the floating panel if the first frame does not arrive.
    func start(timeout: Duration = .milliseconds(1500)) {
        guard !ended, hostView.window != nil, Self.validGeometry(hostView.bounds) else {
            fail()
            return
        }
        layout()
        mpv.setPictureInPictureSink(sink)
        startDeadline = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, !self.isActive, !self.ended else { return }
            self.fail()
        }
        prepareController = Task { [weak self] in
            while let self, !Task.isCancelled, !self.ended, !self.isActive {
                if self.hostView.window != nil, Self.validGeometry(self.hostView.bounds),
                   self.sink.displayLayer.isReadyForDisplay {
                    self.layout()
                    if self.controller == nil {
                        let source = AVPictureInPictureController.ContentSource(
                            sampleBufferDisplayLayer: self.sink.displayLayer, playbackDelegate: self)
                        let controller = AVPictureInPictureController(contentSource: source)
                        controller.delegate = self
                        self.controller = controller
                    }
                    if let controller = self.controller, controller.isPictureInPicturePossible {
                        controller.startPictureInPicture()
                        return
                    }
                }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
        }
    }

    func layout() {
        guard !ended, Self.validGeometry(hostView.bounds) else { return }
        sink.displayLayer.frame = hostView.bounds
    }

    func update(_ next: PiPPlaybackState) {
        guard next != state else { return }
        let seeked = abs(next.position - expectedPosition) > 1.0
        let changedPlayback = next.paused != state.paused || next.timebaseRate != state.timebaseRate
        let changedRange = next.duration != state.duration
        state = next
        if seeked || changedPlayback { applyTimebase() }
        if changedRange || changedPlayback { controller?.invalidatePlaybackState() }
    }

    /// Ends PiP and releases everything. Safe to call more than once.
    func stop() {
        guard !ended else { return }
        ended = true
        startDeadline?.cancel()
        prepareController?.cancel()
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.delegate = nil
        controller = nil
        mpv.setPictureInPictureSink(nil)
        sink.displayLayer.removeFromSuperlayer()
        hostView.removeFromSuperview()
        isActive = false
    }

    private var expectedPosition: Double {
        guard let timebase else { return state.position }
        return CMTimebaseGetTime(timebase).seconds
    }

    private func applyTimebase() {
        guard let timebase else { return }
        CMTimebaseSetRateAndAnchorTime(timebase, rate: state.timebaseRate,
                                       anchorTime: CMTime(seconds: max(0, state.position), preferredTimescale: 600),
                                       immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func fail() {
        let failed = onFailed
        stop()
        failed?()
    }
}

extension SystemPictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard !ended else { return }
            startDeadline?.cancel()
            isActive = true
            onStarted?()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated { fail() }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard !ended else { return }
            let stopped = onStopped
            stop()
            stopped?()
        }
    }
}

extension SystemPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated {
            mpv.command(PiPPlaybackState.command(setPlaying: playing))
            update(PiPPlaybackState(position: expectedPosition, duration: state.duration, paused: !playing, rate: state.rate))
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated { state.timeRange }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { state.paused }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        let width = Int(newRenderSize.width), height = Int(newRenderSize.height)
        guard width > 1, height > 1 else { return }
        let size = PiPFrameSizing.pixelSize(window: CGSize(width: width, height: height), scale: 1,
                                            aspect: Double(width) / Double(height))
        MainActor.assumeIsolated { sink.resize(width: size.width, height: size.height) }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated {
            if let command = PiPPlaybackState.command(skip: skipInterval) { mpv.command(command) }
            let target = max(0, expectedPosition + skipInterval.seconds)
            update(PiPPlaybackState(position: state.duration > 0 ? min(target, state.duration) : target,
                                    duration: state.duration, paused: state.paused, rate: state.rate))
        }
        completionHandler()
    }
}
