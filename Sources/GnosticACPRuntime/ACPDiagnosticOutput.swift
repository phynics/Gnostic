// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore

/// Keeps ACP diagnostics off the Runtime cleanup path. A stalled destination
/// can occupy one writer and a bounded queue. New records are dropped when
/// the queue is full so a Runtime can continue to drain its pipe.
final class ACPDiagnosticOutput: Sendable {
    enum Record: Sendable {
        case stderr(Data)
        case warning(String, component: String)
    }

    static let shared = ACPDiagnosticOutput { record in
        switch record {
        case let .stderr(data):
            BrokenPipeSignal.writeToStandardError(data)
        case let .warning(message, component):
            ServeLogging.warn(message, component: component)
        }
    }

    private let continuation: AsyncStream<Record>.Continuation

    init(write: @escaping @Sendable (Record) -> Void) {
        let (records, continuation) = AsyncStream<Record>.makeStream(bufferingPolicy: .bufferingOldest(16))
        self.continuation = continuation
        Task.detached(executorPreference: BlockingIOTaskExecutor(label: "me.atkn.gnostic.acp.diagnostics")) {
            for await record in records {
                write(record)
            }
        }
    }

    deinit {
        continuation.finish()
    }

    func writeStderr(_ data: Data) {
        // Limit each buffered record independently of the way it was produced.
        guard !data.isEmpty, data.count <= 64 * 1024 else { return }
        continuation.yield(.stderr(data))
    }

    func warn(_ message: String, component: String) {
        continuation.yield(.warning(message, component: component))
    }
}
