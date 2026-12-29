import Foundation

extension SubtitleSyncController {
    func nudge(_ seconds: Double) {
        cancelSync()
        guard connected, track != nil, seconds.isFinite else { return }
        setDelay((max(-600, min(600, delay + seconds)) * 10).rounded() / 10)
        message = "Manual subtitle delay applied."
    }

    func reset() {
        cancelSync()
        guard connected else { return }
        setDelay(0)
        message = "Subtitle delay reset."
    }

    func openSubtitle(_ url: URL) {
        guard connected, url.isFileURL else { return }
        cancelSync()
        ipc?.command(["sub-add", url.path, "select"])
        message = "Opening subtitle…"
    }

    func setDelay(_ value: Double) {
        guard connected, value.isFinite else { return }
        pendingDelays.append(value)
        if pendingDelays.count > 100 { pendingDelays.removeFirst() }
        delay = value
        ipc?.command(["set_property", "sub-delay", value])
    }

    func autoSync() {
        cancelSync()
        guard connected, let track, let mediaURL else { return }
        guard abs(speed - 1) < 0.0001 else {
            message = "AutoSync requires normal subtitle speed. Use manual delay with retimed subtitles."
            return
        }
        busy = true
        message = "Comparing subtitle timing…"
        let revision = self.revision
        let generation = self.generation
        if indexTask == nil {
            let index = SubtitleMkvIndex(url: mediaURL, requestHeaders: requestHeaders, readSpot: readSpot)
            indexTask = Task.detached(priority: .utility) { try await index.read() }
        }
        let indexTask = self.indexTask!
        syncTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await SubtitleSyncFetch.read(track.url, limit: 4 * 1024 * 1024)
                try Task.checkCancellation()
                let references = try await indexTask.value
                try Task.checkCancellation()
                let work = Task.detached(priority: .utility) {
                    try SubtitleOffsetAligner.align(starts: SubtitleCueParser.starts(in: data), references: references)
                }
                let match = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                  onCancel: { work.cancel() })
                guard !Task.isCancelled, self.generation == generation, self.revision == revision,
                      self.track == track, self.connected else { return }
                if abs(match.delay - self.delay) < 0.15 {
                    self.message = "Subtitles are already synchronized."
                } else {
                    self.setDelay(match.delay)
                    self.message = String(format: "AutoSync applied %+.1f s.", match.delay)
                }
                self.busy = false
            } catch {
                guard !Task.isCancelled, self.generation == generation, self.revision == revision else { return }
                self.busy = false
                self.message = (error as? SubtitleSyncError)?.errorDescription
                    ?? SubtitleSyncError.unavailable.errorDescription!
                // Allow an explicit retry after transient network or index failures.
                self.indexTask?.cancel()
                self.indexTask = nil
            }
        }
    }
}
