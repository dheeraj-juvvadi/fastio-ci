import Combine
import Foundation

enum AgentDuration: Int, CaseIterable, Identifiable, Sendable {
    case quarterHour = 900, hour = 3600, session = 0

    var id: Self { self }
    var title: String {
        switch self {
        case .quarterHour: "15 minutes"
        case .hour: "1 hour"
        case .session: "Until quit"
        }
    }
}

/// Checked both before dispatch and after every suspension. The continuous
/// clock includes sleep and cannot be extended by a wall-clock adjustment.
struct AgentGrant: Sendable {
    let id = UUID()
    let profile: UUID
    let access: AgentAccess
    /// Costly actions (adding downloads) are a separate consent: off unless the
    /// person turned it on for this grant, and only ever with full control.
    let costly: Bool
    let deadline: ContinuousClock.Instant?

    init(profile: UUID, access: AgentAccess, duration: AgentDuration, costly: Bool = false,
         now: ContinuousClock.Instant = .now) {
        self.profile = profile
        self.access = access
        self.costly = costly && access == .control
        deadline = duration == .session ? nil : now + .seconds(duration.rawValue)
    }

    /// Whole seconds left, or nil until quit.
    func remaining(now: ContinuousClock.Instant = .now) -> Int? {
        deadline.map { max(0, Int(($0 - now).components.seconds)) }
    }

    func permits(_ id: UUID, profile: UUID?, now: ContinuousClock.Instant = .now) -> Bool {
        self.id == id && profile == self.profile && access != .off && (deadline.map { now < $0 } ?? true)
    }
}

/// Wait on a state transition with one deadline and no polling. @Published
/// emits in willSet, so re-read the stored state on the next main-queue turn.
@MainActor final class AgentWait {
    private var token: AnyCancellable?
    private var timer: Task<Void, Never>?
    private var continuation: CheckedContinuation<Bool, Error>?

    static func until<P: Publisher>(_ updates: P, timeout: Double,
                                    when ready: @escaping @MainActor () -> Bool) async throws -> Bool
        where P.Failure == Never {
        try Task.checkCancellation()
        if ready() { return true }
        let wait = AgentWait()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wait.continuation = continuation
                wait.token = updates.map { _ in () }.receive(on: DispatchQueue.main).sink { [weak wait] _ in
                    if ready() { wait?.finish(.success(true)) }
                }
                wait.timer = Task { [weak wait] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    wait?.finish(.success(ready()))
                }
                if Task.isCancelled { wait.finish(.failure(CancellationError())) }
                else if ready() { wait.finish(.success(true)) }
            }
        } onCancel: {
            Task { @MainActor in wait.finish(.failure(CancellationError())) }
        }
    }

    /// Runs `work` and waits for it for at most `timeout` seconds. On timeout
    /// or cancellation the work is cancelled. No polling and no idle timer.
    static func run(timeout: Double, _ work: @escaping @MainActor () async -> Void) async throws -> Bool {
        let done = CurrentValueSubject<Bool, Never>(false)
        let task = Task { @MainActor in
            await work()
            done.send(true)
        }
        let finished: Bool
        do {
            finished = try await until(done, timeout: timeout) { done.value }
        } catch {
            task.cancel()
            throw error
        }
        if !finished { task.cancel() }
        return finished
    }

    private func finish(_ result: Result<Bool, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        token?.cancel()
        token = nil
        continuation.resume(with: result)
    }
}
