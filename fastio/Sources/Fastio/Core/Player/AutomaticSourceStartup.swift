import Foundation

/// An automatic choice may change sources only before its first playback
/// restart. Replacing/stopping the session invalidates its timer and callbacks.
@MainActor final class AutomaticSourceStartup {
    private let wait: (Int) async throws -> Void
    private var timer: Task<Void, Never>?
    private var retry: (() -> Bool)?
    private var success: (() -> Void)?
    private var token = UUID()

    init(wait: @escaping (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.wait = wait
    }

    func cancel() {
        token = UUID(); timer?.cancel(); timer = nil; retry = nil; success = nil
    }

    func arm(seconds: Int, retry: (() -> Bool)?, success: @escaping () -> Void, expired: @escaping () -> Void) {
        cancel()
        self.retry = retry; self.success = success
        let active = token
        timer = Task { [weak self] in
            guard let self else { return }
            do { try await wait(min(45, max(5, seconds))) } catch { return }
            guard !Task.isCancelled, token == active else { return }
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
