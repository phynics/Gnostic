// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticCore
import Synchronization

/// Test-only serve-side scaffolding for the public turn client tests.
///
/// This file uses `@testable import` so the consumer-facing
/// `TurnClientFacadeTests.swift` compiles against the public `GnosticCore` API
/// only. The internal `TurnUpdateStore.events()` accessor is the only
/// testable symbol used here; the bridge stands in for a serve runtime's own
/// update publish loop.
@MainActor
enum TurnClientFacadeServeBridge {
    /// Where an injected stop hits an answer.
    enum StopPoint: CaseIterable, Sendable {
        /// Right after the journal write, before the write returns.
        case whileItRecords
        /// After the writes, before the Turn gets the decision.
        case beforeItReleases
    }

    /// A coordinator that records in `journals`, and whose Node stops at `point`.
    static func coordinator(stoppingAt point: StopPoint, journals: TimelineJournalStore) -> PermissionCoordinator {
        let node = StoppingNode()
        let updates = TurnUpdateStore(timelineJournals: journals)
        let coordinator = PermissionCoordinator(updates: updates, recordDecision: { request, decision in
            try await updates.recordPermissionDecision(request: request, decision: decision)
            if point == .whileItRecords { await node.stop() }
        }, willRelease: {
            if point == .beforeItReleases { await node.stop() }
        })
        node.coordinator.withLock { $0 = coordinator }
        return coordinator
    }

    /// The decisions that the journal of a Timeline holds for one request.
    static func decisions(
        of correlationID: String, timelineID: UUID, in journals: TimelineJournalStore
    ) async throws -> [String] {
        try await journals.journal(for: timelineID).replay().compactMap { record in
            guard case .permissionDecision(correlationID, _, let decision, _, _, _, _) = record.payload else { return nil }
            return decision
        }
    }

    private final class StoppingNode: Sendable {
        let coordinator = Mutex<PermissionCoordinator?>(nil)

        func stop() async {
            await coordinator.withLock { $0 }?.denyAll(reason: .connectionLost)
        }
    }

    /// Forwards retained Turn update events to the public update channel.
    ///
    /// - Parameters:
    ///   - store: The serve-side update store.
    ///   - manager: The provider's transport.
    /// - Returns: The forwarding task, which the caller cancels at teardown.
    static func forwardUpdates(
        from store: TurnUpdateStore,
        to manager: CommunicationManager
    ) -> Task<Void, Never> {
        Task {
            let events = await store.events()
            for await event in events {
                if let channel = try? TurnProvider.updateEvent(event) {
                    manager.publishChannel(channel)
                }
            }
        }
    }
}
