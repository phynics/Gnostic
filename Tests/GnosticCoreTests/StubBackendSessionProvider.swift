// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

@testable import GnosticCore

/// The single test double for ``BackendSessionProviding``.
///
/// It enforces the same backend-identity, generation, and lease checks as
/// ``RuntimeBackendSupervisor``. A service test therefore cannot pass under a
/// stale-session rule that is looser than production's.
@MainActor
final class StubBackendSessionProvider: BackendSessionProviding {
    private var sessions: [UUID: RuntimeBackendSession] = [:]
    private(set) var lifecycleFailures: [RuntimeBackendLifecycleFailure] = []
    /// How long a missing session takes to start. Cancellation does not end it.
    var startDuration: Duration?

    var isRunning: Bool
    var lifecycleGeneration: UInt64
    var isClosed: Bool { !isRunning }

    init(isRunning: Bool = true, lifecycleGeneration: UInt64 = 0) {
        self.isRunning = isRunning
        self.lifecycleGeneration = lifecycleGeneration
    }

    /// Installs the live session for one Runtime instance.
    ///
    /// - Returns: The installed session, for the caller to assert against.
    @discardableResult
    func install(
        _ backend: any RuntimeBackend,
        for runtimeInstanceID: UUID,
        lease: UUID = UUID(),
        generation: UInt64? = nil
    ) -> RuntimeBackendSession {
        let session = RuntimeBackendSession(
            runtimeInstanceID: runtimeInstanceID,
            backend: backend,
            lease: lease,
            generation: generation ?? lifecycleGeneration
        )
        sessions[runtimeInstanceID] = session
        return session
    }

    func session(for runtimeInstanceID: UUID) -> RuntimeBackendSession? {
        guard isRunning, let session = sessions[runtimeInstanceID], session.generation == lifecycleGeneration else {
            return nil
        }
        return session
    }

    func sessionForTurn(_ runtimeInstanceID: UUID) async throws -> RuntimeBackendSession {
        guard isRunning else { throw NodeRuntimeError.notRunning }
        if let startDuration { await Task.detached { try? await Task.sleep(for: startDuration) }.value }
        guard let session = session(for: runtimeInstanceID) else { throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID) }
        return session
    }

    func isCurrentBackend(_ runtimeInstanceID: UUID, backend: any RuntimeBackend, generation: UInt64) -> Bool {
        guard isRunning,
              generation == lifecycleGeneration,
              let session = sessions[runtimeInstanceID],
              session.generation == generation else { return false }
        return (session.backend as AnyObject) === (backend as AnyObject)
    }

    func isCurrentSession(_ session: RuntimeBackendSession) -> Bool {
        guard isRunning,
              session.generation == lifecycleGeneration,
              let live = sessions[session.runtimeInstanceID] else { return false }
        return live.lease == session.lease
            && (live.backend as AnyObject) === (session.backend as AnyObject)
    }

    func lease(for runtimeInstanceID: UUID, backend: any RuntimeBackend) -> UUID? {
        guard let live = sessions[runtimeInstanceID],
              (live.backend as AnyObject) === (backend as AnyObject) else { return nil }
        return live.lease
    }

    func markLifecycleFailure(
        _ session: RuntimeBackendSession,
        failure: RuntimeBackendLifecycleFailure
    ) async {
        guard isCurrentSession(session) else { return }
        sessions.removeValue(forKey: session.runtimeInstanceID)
        lifecycleFailures.append(failure)
    }

    func markLifecycleFailure(
        _ runtimeInstanceID: UUID,
        backend: any RuntimeBackend,
        failure: RuntimeBackendLifecycleFailure
    ) async {
        guard let live = sessions[runtimeInstanceID],
              (live.backend as AnyObject) === (backend as AnyObject) else { return }
        sessions.removeValue(forKey: runtimeInstanceID)
        lifecycleFailures.append(failure)
    }
}
