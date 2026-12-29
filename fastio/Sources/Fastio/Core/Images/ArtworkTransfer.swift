import Foundation
import os

/// One URLSession data task per encoded URL. A later tile can promote an
/// active prefetch without starting another transfer. Limit compressed bytes
/// before appending each chunk, including for servers that omit a length.
final class ArtworkTransfer: NSObject, URLSessionDataDelegate, Sendable {
    enum Failure: Error { case oversized }
    private typealias Output = (Data, URLResponse)
    private struct State: Sendable {
        var visible: Bool
        var cancelled = false
        var oversized = false
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<Output, Error>?
        var data = Data()

        var priority: Float { visible ? URLSessionTask.highPriority : URLSessionTask.lowPriority }
    }

    private let limit: Int
    private let state: OSAllocatedUnfairLock<State>

    init(limit: Int, visible: Bool) {
        self.limit = max(1, limit)
        state = OSAllocatedUnfairLock(initialState: State(visible: visible))
    }

    func setVisible(_ visible: Bool) {
        state.withLock { state in
            state.visible = visible
            state.task?.priority = state.priority
        }
    }

    func load(_ request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLock { state in
                    guard !state.cancelled else { return false }
                    task.priority = state.priority
                    state.task = task
                    state.continuation = continuation
                    return true
                }
                if ready { task.resume() }
                else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let active = self.state.withLock { state in
                state.cancelled = true
                return state.task
            }
            active?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let allowed = state.withLock { state in
            guard !state.cancelled, state.task === dataTask else { return false }
            if response.expectedContentLength > Int64(limit) { state.oversized = true }
            return !state.oversized
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let allowed = state.withLock { state in
            guard !state.cancelled, !state.oversized, state.task === dataTask else { return false }
            guard chunk.count <= limit - state.data.count else {
                state.oversized = true
                return false
            }
            if state.data.isEmpty { state.data = chunk }
            else { state.data.append(chunk) }
            return true
        }
        if !allowed { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let completed = state.withLock { state -> (CheckedContinuation<Output, Error>, Result<Output, Error>)? in
            guard state.task === task, let continuation = state.continuation else { return nil }
            defer {
                state.task = nil
                state.continuation = nil
                state.data = Data()
            }
            if state.cancelled { return (continuation, .failure(CancellationError())) }
            if state.oversized { return (continuation, .failure(Failure.oversized)) }
            if let error { return (continuation, .failure(error)) }
            guard let response = task.response else { return (continuation, .failure(URLError(.badServerResponse))) }
            return (continuation, .success((state.data, response)))
        }
        if let (continuation, result) = completed { continuation.resume(with: result) }
    }
}
