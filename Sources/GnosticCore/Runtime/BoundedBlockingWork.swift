// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Dispatch
import Synchronization

/// Runs blocking calls on its own threads. A slot is free only after the call
/// really returned.
///
/// A caller that is cancelled stops waiting, but its call keeps its slot until
/// it returns, because a blocking call cannot be stopped.
package final class BoundedBlockingWork: Sendable {
    package enum Failure: Error, Equatable {
        /// Each slot holds a call that has not returned.
        case busy
    }

    /// One serial queue for each free slot. A serial queue gets a thread even
    /// while the other queues are blocked.
    private let idle: Mutex<[DispatchQueue]>

    package init(label: String, maximumOutstanding: Int) {
        idle = Mutex((0..<maximumOutstanding).map { DispatchQueue(label: "\(label).\($0)") })
    }

    /// Runs one blocking call.
    ///
    /// - Parameter work: The blocking call.
    /// - Returns: The value of `work`.
    /// - Throws: ``Failure/busy`` at once when no slot is free,
    ///   `CancellationError` when the caller is cancelled, and the error of `work`.
    package func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let queue = idle.withLock({ $0.popLast() }) else { throw Failure.busy }
        let answer = Answer<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                answer.deliver(to: continuation)
                queue.async {
                    let result = Result<T, any Error> { try work() }
                    // Before the caller resumes, so that its next call finds the slot.
                    self.idle.withLock { $0.append(queue) }
                    answer.give(result)
                }
            }
        } onCancel: {
            answer.give(.failure(CancellationError()))
        }
    }

    /// Resumes one caller with whichever answer comes first: the result of the
    /// call or the cancellation of the caller.
    private final class Answer<T: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<T, any Error>?
            var result: Result<T, any Error>?
        }

        private let state = Mutex(State())

        func deliver(to continuation: CheckedContinuation<T, any Error>) {
            let result = state.withLock { state -> Result<T, any Error>? in
                if state.result == nil { state.continuation = continuation }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }

        func give(_ result: Result<T, any Error>) {
            let continuation = state.withLock { state -> CheckedContinuation<T, any Error>? in
                guard state.result == nil else { return nil }
                state.result = result
                let continuation = state.continuation
                state.continuation = nil
                return continuation
            }
            continuation?.resume(with: result)
        }
    }
}
