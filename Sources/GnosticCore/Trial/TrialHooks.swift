// Disposable experiment for phynics/axoloty#1384. Not for merge.

import Axoloty
import Dispatch
import Foundation
import Synchronization

/// Test control over time and runtime construction. Without hooks every call
/// site behaves as in production.
package struct TrialHooks: Sendable {
    package let nowMS: @Sendable () -> UInt64
    package let sleepUntilMS: @Sendable (UInt64) async -> Void
    package let makeRuntime: @Sendable (RuntimeDefinition, any AxolotyRuntimeTransport) -> AxolotyRuntime
    /// `false` removes the full-table sample from the released adapter, to
    /// test whether Gnostic could delete it.
    package let samplesTable: Bool

    package init(
        nowMS: @escaping @Sendable () -> UInt64, sleepUntilMS: @escaping @Sendable (UInt64) async -> Void,
        samplesTable: Bool = true,
        makeRuntime: @escaping @Sendable (RuntimeDefinition, any AxolotyRuntimeTransport) -> AxolotyRuntime
    ) {
        self.nowMS = nowMS; self.sleepUntilMS = sleepUntilMS; self.makeRuntime = makeRuntime
        self.samplesTable = samplesTable
    }

    package static let active = Mutex<TrialHooks?>(nil)
}

package enum TrialClock {
    private static let origin = SuspendingClock.now
    private static var hooks: TrialHooks? { TrialHooks.active.withLock { $0 } }

    static var nanoseconds: UInt64 {
        hooks.map { $0.nowMS() * 1_000_000 } ?? DispatchTime.now().uptimeNanoseconds
    }
    static var samplesTable: Bool { hooks?.samplesTable ?? true }
    static var requestMS: UInt32? { hooks.map { UInt32(truncatingIfNeeded: $0.nowMS()) } }
    static var instant: SuspendingClock.Instant { hooks.map { instant(atMS: $0.nowMS()) } ?? .now }
    static func instant(atMS ms: UInt64) -> SuspendingClock.Instant { origin + .milliseconds(Int64(ms)) }

    static func sleep(_ duration: Duration) async throws {
        guard let hooks else { return try await Task.sleep(for: duration, clock: .suspending) }
        let (seconds, attoseconds) = duration.components
        let ms = seconds * 1_000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        if ms > 0 { await hooks.sleepUntilMS(hooks.nowMS() + UInt64(ms)) }
        try Task.checkCancellation()
    }

    static func runtime(_ definition: RuntimeDefinition, _ transport: any AxolotyRuntimeTransport) -> AxolotyRuntime {
        hooks?.makeRuntime(definition, transport) ?? AxolotyRuntime(definition: definition, transport: transport)
    }
}
