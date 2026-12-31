// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

@MainActor
final class NodeProjectionRelay {
    private weak var transport: NodeTransport?

    func bind(_ transport: NodeTransport) { self.transport = transport }

    func projectTimeline(_ timeline: AscendantRuntimeTimeline, replacing: Bool) {
        transport?.projectTimeline(timeline, replacing: replacing)
    }

    func turnStarts(on timelineID: UUID) async { await transport?.turnStarts(on: timelineID) }

    func turnEnds(on timelineID: UUID) { transport?.turnEnds(on: timelineID) }

    func projectRuntimeInstance(_ instance: GnosticRuntimeInstanceObject, replacing: Bool) {
        transport?.projectRuntimeInstance(instance, replacing: replacing)
    }

    func announceSessionConfig(_ snapshot: SessionConfigSnapshot, for target: SessionConfigTarget) {
        transport?.sessionConfig?.publish(snapshot, for: target)
    }
}
