import AppKit
import QuartzCore
import SwiftUI

/// Keep the changing bounds of the vertical clip outside the SwiftUI document.
/// The document has a stable width and reports height only on a real reflow.
@MainActor
struct HomeScrollSurface<Content: View>: NSViewRepresentable {
    let activity: HomeScrollActivity
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> HomePageScroll {
        let view = HomePageScroll(frame: .zero)
        view.install(activity)
        return view
    }

    func updateNSView(_ view: HomePageScroll, context: Context) {
        view.install(activity)
        view.desktopScroll = context.environment.nuvioNavigationScroll
        view.host.rootView = HomeScrollDocument(bodyContent: AnyView(content()),
            environment: context.environment, activity: activity)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HomePageScroll, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleNSView(_ view: HomePageScroll, coordinator: ()) { view.detach() }
}

struct HomeScrollDocument: View {
    let bodyContent: AnyView
    let environment: EnvironmentValues
    let activity: HomeScrollActivity

    var body: some View {
        bodyContent
            .nuvioStickScrollTarget()
            .environment(\.homeScrollActivity, activity)
            .environment(\.self, environment)
            .coordinateSpace(name: "home-document")
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                activity.page?.documentChanged(size)
            }
            .onPreferenceChange(AmbientArtKey.self) { value in
                if activity.ambient != value { activity.ambient = value }
            }
            .onPreferenceChange(NuvioBackdropTintKey.self) { value in
                if activity.surfaceTint != value { activity.surfaceTint = value }
            }
            .onPreferenceChange(ArtContextPreferenceKey.self) { value in
                if activity.overArt != value { activity.overArt = value }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Own only the bounds-origin animation. Replacing it at the live clip
/// position leaves native elasticity, scrollers and artwork layers alone.
@MainActor
final class HomeScrollReveal {
    private weak var clip: NSClipView?
    private weak var activity: HomeScrollActivity?
    private var completion: (() -> Void)?
    private var generation: UInt64 = 0
    private(set) var isRunning = false

    func move(_ scroll: NSScrollView, to point: CGPoint, activity: HomeScrollActivity?,
              duration: TimeInterval, timing: CAMediaTimingFunction? = nil, completion: (() -> Void)? = nil) {
        let clip = scroll.contentView
        // Retargeting the same clip should not publish an idle frame or
        // resample the pointer between two keyboard presses.
        if self.clip !== clip || self.activity !== activity || self.completion != nil { cancel() }
        guard duration > 0, point != clip.bounds.origin else {
            if point != clip.bounds.origin {
                activity?.update(.animating, source: self)
                cancel()
                clip.scroll(to: point)
                scroll.reflectScrolledClipView(clip)
                activity?.update(.idle, source: self)
            } else { cancel() }
            completion?()
            return
        }
        generation &+= 1
        let token = generation
        self.clip = clip
        self.activity = activity
        self.completion = completion
        isRunning = true
        activity?.started(self)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timing ?? CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(point)
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token, self.isRunning else { return }
                self.finish()
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        generation &+= 1
        if let clip {
            let here = clip.bounds.origin
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                clip.animator().setBoundsOrigin(here)
            }
        }
        finish()
    }

    private func finish() {
        let activity = self.activity
        let completion = self.completion
        self.activity = nil
        self.completion = nil
        clip = nil
        isRunning = false
        completion?()
        activity?.finished(self)
    }
}

final class HomePageScroll: NSScrollView {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }
    private let paper = Document(frame: .zero)
    fileprivate private(set) lazy var host: NSHostingView<HomeScrollDocument> = {
        let result = NSHostingView(rootView: HomeScrollDocument(bodyContent: AnyView(EmptyView()),
            environment: EnvironmentValues(), activity: HomeScrollActivity()))
        result.sizingOptions = []
        result.safeAreaRegions = []
        return result
    }()
    private weak var activity: HomeScrollActivity?
    private let revealMotion = HomeScrollReveal()
    weak var desktopScroll: NuvioNavigationScroll?
    private var requestedHeight: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        horizontalScrollElasticity = .none
        wantsLayer = true
        contentView.wantsLayer = true
        automaticallyAdjustsContentInsets = false
        scrollerStyle = .overlay
        autohidesScrollers = true
        contentView.drawsBackground = false
        contentView.postsBoundsChangedNotifications = true
        documentView = paper
        paper.wantsLayer = true
        paper.addSubview(host)
        // Home's full-width hero extends under the navigation rail.
        clipsToBounds = false
        contentView.clipsToBounds = false
        paper.clipsToBounds = false
        host.clipsToBounds = false
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didMoveClip), name: NSView.boundsDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(began), name: NSScrollView.willStartLiveScrollNotification, object: self)
        center.addObserver(self, selector: #selector(ended), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    required init?(coder: NSCoder) { nil }
    func install(_ activity: HomeScrollActivity) {
        guard self.activity !== activity else { return }
        if self.activity?.page === self {
            self.activity?.page = nil
            self.activity?.reset()
        }
        self.activity = activity
        activity.page = self
        didMoveClip()
    }
    func detach() {
        if activity?.page === self {
            activity?.page = nil
            activity?.reset()
        }
        revealMotion.cancel()
        activity = nil
        NotificationCenter.default.removeObserver(self)
    }
    override func layout() {
        super.layout()
        resizeHost()
    }
    func documentChanged(_ size: CGSize) {
        guard size.height.isFinite, size.height > 0, abs(contentSize.width - size.width) < 1 else { return }
        let next = ceil(size.height)
        guard requestedHeight != next else { return }
        requestedHeight = next
        resizeHost()
    }
    private func resizeHost() {
        let size = contentSize
        guard size.width > 0, size.height > 0 else { return }
        let next = CGSize(width: size.width, height: max(size.height, requestedHeight))
        guard host.frame.size != next else { return }
        paper.setFrameSize(next)
        host.setFrameSize(next)
        didMoveClip()
        reflectScrolledClipView(contentView)
    }
    @objc private func didMoveClip() {
        desktopScroll?.update(.home, moved: contentView.bounds.minY > 35)
        activity?.viewport.move(to: contentView.bounds)
    }
    override func scrollWheel(with event: NSEvent) {
        activity?.scrollWheel(event)
        super.scrollWheel(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        activity?.directInput()
        super.mouseDragged(with: event)
    }
    @objc private func began() { activity?.update(.interacting, source: self) }
    @objc private func ended() { activity?.update(.idle, source: self) }

    /// Hit test once at rest. A row can move under a stationary mouse
    /// without receiving a mouseMoved event, or disappear during a pan.
    func refreshPointer() {
        var documentPoint: CGPoint? = nil
        defer { activity?.refreshHover(at: documentPoint) }
        guard let window, window.isKeyWindow, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, let root = window.contentView else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard contentView.bounds.contains(contentView.convert(point, from: nil)) else { return }
        var target = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        guard target?.isDescendant(of: host) == true else { return }
        let local = host.convert(point, from: nil)
        documentPoint = CGPoint(x: local.x, y: host.isFlipped ? local.y : host.bounds.maxY - local.y)
        while let view = target, view !== self {
            if let row = view as? HomePosterLane.Scroller {
                row.refreshPointer()
                return
            }
            target = view.superview
        }
    }

    func reveal(_ id: String, animated: Bool) {
        let clip = contentView
        let target: CGFloat
        if id == "home-top" {
            target = 0
        } else if let rect = activity?.viewport.rectangle(of: id) {
            if rect.minY < clip.bounds.minY { target = rect.minY }
            else if rect.maxY > clip.bounds.maxY { target = rect.maxY - clip.bounds.height }
            else { revealMotion.cancel(); return }
        } else { return }
        let point = CGPoint(x: 0, y: max(0, min(target, host.bounds.height - clip.bounds.height)))
        revealMotion.move(self, to: point, activity: activity, duration: animated ? 0.22 : 0)
    }
}
