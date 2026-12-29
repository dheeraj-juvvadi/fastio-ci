import AppKit
import QuartzCore

extension SnapshotHarness {
    /// Opt in only on the populated, offline Home fixture. An offscreen window
    /// can time layout and CA submission, but cannot measure panel presentation.
    @MainActor static func measureScrolling(in root: NSView, directory: URL, deep: Bool) async throws {
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Offline Home scroll measurement")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        func scrollViews() -> [NSScrollView] {
            var stack = [root]
            var results = [NSScrollView]()
            while let view = stack.popLast() {
                if let scroll = view as? NSScrollView, scroll.documentView != nil {
                    results.append(scroll)
                }
                stack.append(contentsOf: view.subviews)
            }
            return results
        }
        var log = "pass,step,offset,scroll_ms,layout_ms,display_ms,commit_ms,work_ms,gap_ms\n"
        let url = directory.appendingPathComponent("home-scroll.csv")
        // Keep the cadence independent of the offscreen app's run-loop
        // timer coalescing. Discard missed ticks rather than queuing a burst
        // of synthetic scrolls after a slow layout or display commit.
        // Relative pacing is retained for paired runs with the original
        // benchmark. Both modes use the same offsets and measurement points.
        let relative = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_SCROLL_PACING"] == "relative"
        let endToEnd = deep && ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_SCROLL_RANGE"] == "all"
        let audit = deep && ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_SCROLL_VERIFY"] == "1"
        var coverage = "pass,step,y,attached,visible,painted\n"
        var misses = 0
        // Run this separately from the timing comparison. Inspect actual
        // contents at regular intervals as well as the final screenshot.
        func inspectPosters(_ name: String, step: Int, offset: CGFloat) {
            var queue = [root]
            var attached = 0, visible = 0, painted = 0
            while let view = queue.popLast() {
                queue += view.subviews
                guard let shelf = view as? HomeShelfArtwork.Strip else { continue }
                attached += 1
                let rect = root.convert(shelf.bounds, from: shelf)
                let metrics = shelf.metrics
                let center = rect.minY + metrics.size.height * 0.5
                guard center > root.bounds.minY, center < root.bounds.maxY,
                      let clip = shelf.enclosingScrollView?.contentView else { continue }
                let viewport = root.convert(clip.bounds, from: clip).intersection(root.bounds)
                let count = Int(round((shelf.bounds.width + metrics.spacing) / metrics.step))
                for index in 0..<max(0, count) {
                    let left = rect.minX + CGFloat(index) * metrics.step
                    guard left >= viewport.minX, left + metrics.size.width <= viewport.maxX else { continue }
                    visible += 1
                    if shelf.containsImage(at: index) { painted += 1 }
                }
            }
            if visible != painted || (offset > 1600 && visible == 0) { misses += 1 }
            coverage += "\(name),\(step),\(offset),\(attached),\(visible),\(painted)\n"
        }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        let (ticks, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        timer.setEventHandler { signal.yield(()) }
        if !relative {
            timer.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333), leeway: .microseconds(80))
        }
        timer.resume()
        defer { timer.cancel(); signal.finish() }
        func sweep(_ view: NSScrollView, vertical: Bool, target: CGFloat, name: String) async throws {
            let clip = view.contentView
            let initial = clip.bounds.origin
            let start = vertical ? initial.y : initial.x
            let count = deep && vertical ? (endToEnd ? 720 : 360) : 120
            var frames = ticks.makeAsyncIterator()
            if !relative { _ = await frames.next() }
            var previous: CFTimeInterval?
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: view)
            defer { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: view) }
            for i in 1...count {
                try Task.checkCancellation()
                if !relative {
                    guard await frames.next() != nil else { throw CancellationError() }
                }
                let t = CACurrentMediaTime()
                let p = start + (target - start) * CGFloat(i) / CGFloat(count)
                clip.scroll(to: vertical ? NSPoint(x: initial.x, y: p) : NSPoint(x: p, y: initial.y))
                view.reflectScrolledClipView(clip)
                let a = CACurrentMediaTime()
                root.layoutSubtreeIfNeeded()
                let b = CACurrentMediaTime()
                root.displayIfNeeded()
                let c = CACurrentMediaTime()
                CATransaction.flush()
                let end = CACurrentMediaTime()
                let offset = vertical ? clip.bounds.minY : clip.bounds.minX
                let values = [a - t, b - a, c - b, end - c, end - t, t - (previous ?? t)]
                log += "\(name),\(i),\(offset)," + values.map { String($0 * 1000) }.joined(separator: ",") + "\n"
                previous = t
                if audit, vertical, i.isMultiple(of: 8) { inspectPosters(name, step: i, offset: offset) }
                if relative {
                    let remaining = 1.0 / 120.0 - (CACurrentMediaTime() - t)
                    if remaining > 0 {
                        try await Task.sleep(for: .nanoseconds(Int64(remaining * 1e9)), tolerance: .microseconds(80))
                    } else {
                        await Task.yield()
                    }
                }
            }
            try log.write(to: url, atomically: true, encoding: .utf8)
            if audit {
                try coverage.write(to: directory.appendingPathComponent("home-coverage.csv"), atomically: true, encoding: .utf8)
            }
        }
        root.layoutSubtreeIfNeeded()
        guard let page = scrollViews().filter({
            ($0.documentView?.frame.height ?? 0) > $0.contentSize.height + 100
        }).max(by: { $0.frame.height < $1.frame.height }), let pageContent = page.documentView else {
            throw Failure(message: "Expected a scrollable Home page.")
        }
        let origin = page.contentView.bounds.minY
        for round in 1...2 {
            try await Task.sleep(for: .milliseconds(300))
            let limit = pageContent.frame.height - page.contentSize.height
            let bottom = endToEnd ? limit : min(deep ? 4800 : 1200, limit)
            guard !deep || bottom >= 4000 else { throw Failure(message: "Missing deep scroll fixture.") }
            try await sweep(page, vertical: true, target: bottom, name: "down\(round)")
            try await Task.sleep(for: .milliseconds(350))
            if deep {
                try await sweep(page, vertical: true, target: origin, name: "up\(round)")
                continue
            }
            let shelves = scrollViews().filter {
                ($0.documentView?.frame.width ?? 0) > $0.contentSize.width + 100 && !$0.visibleRect.isEmpty
            }
            guard let shelf = shelves.max(by: {
                ($0.documentView?.frame.width ?? 0) < ($1.documentView?.frame.width ?? 0)
            }), let row = shelf.documentView else { throw Failure(message: "Expected a long visible shelf.") }
            let leading = shelf.contentView.bounds.minX
            let trailing = min(1800, row.frame.width - shelf.contentSize.width)
            try await sweep(shelf, vertical: false, target: trailing, name: "right\(round)")
            try await Task.sleep(for: .milliseconds(300))
            try await sweep(shelf, vertical: false, target: leading, name: "left\(round)")
            try await Task.sleep(for: .milliseconds(300))
            try await sweep(page, vertical: true, target: origin, name: "up\(round)")
        }
        try await Task.sleep(for: .milliseconds(400))
        if audit, misses > 0 { throw Failure(message: "Missing posters at \(misses) scroll samples. See home-coverage.csv.") }
    }
}
