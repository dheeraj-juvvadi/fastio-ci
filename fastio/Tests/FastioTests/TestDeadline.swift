import Foundation
import XCTest

/// A hard deadline for a socket or daemon operation. The suite must never hang
/// because a stub child stopped answering; a missed deadline is a test failure,
/// not an infinite wait.
final class DeadlineBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T??
    private var waiter: CheckedContinuation<T?, Never>?

    func finish(_ value: T?) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func wait() async -> T? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
}

/// Runs `operation`, or gives up after `seconds`. The abandoned operation is a
/// detached task so it cannot hold the test run open.
func bounded<T: Sendable>(
    _ seconds: TimeInterval = 5,
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    let box = DeadlineBox<T>()
    Task {
        let value = await operation()
        box.finish(value)
    }
    Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        box.finish(nil)
    }
    return await box.wait()
}
