import Foundation

/// An automatic choice may change sources only before its first playback
/// restart. Replacing/stopping the session invalidates its timer and callbacks.
@MainActor final class AutomaticSourceStartup {
    private let wait: @MainActor (Int) async throws -> Void
    private var timer: Task<Void, Never>?
    private var retry: (() -> Bool)?
    private var success: (() -> Void)?
    private var token = UUID()

    init(wait: @escaping @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.wait = wait
    }

    func cancel() {
        guard timer != nil || retry != nil || success != nil else { return }
        token = UUID(); timer?.cancel(); timer = nil; retry = nil; success = nil
    }

    func arm(seconds: Int, retry: (() -> Bool)?, success: @escaping () -> Void, expired: @escaping () -> Void) {
        cancel()
        self.retry = retry; self.success = success
        let active = token
        timer = Task { [weak self, wait] in
            guard !Task.isCancelled else { return }
            do { try await wait(min(45, max(5, seconds))) } catch { return }
            guard let self, !Task.isCancelled, token == active else { return }
            if !failed() { expired() }
        }
    }

    func started() {
        let didStart = success
        cancel()
        didStart?()
    }

    func failed() -> Bool {
        let next = retry
        cancel()
        return next?() ?? false
    }
}
