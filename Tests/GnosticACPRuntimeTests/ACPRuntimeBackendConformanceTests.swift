// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticRuntimeConformance
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import Testing

extension ACPRuntimeBackendTests {
    // MARK: - RuntimeBackend conformance (GNO-PLAT-060, #452)

    @Test("conformance: identity and configuration")
    @MainActor
    func conformanceIdentityAndConfiguration() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkIdentityAndConfiguration()
    }

    @Test("conformance: capability declaration agrees with conformance and fixture surfaces")
    @MainActor
    func conformanceCapabilityDeclarationAgrees() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkCapabilityDeclarationAgrees()
    }

    @Test("conformance: Workspace attachment is projected")
    @MainActor
    func conformanceWorkspaceAttachmentProjects() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkWorkspaceAttachmentProjects()
    }

    @Test("conformance: Timeline lifecycle")
    @MainActor
    func conformanceTimelineLifecycle() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkTimelineLifecycle()
    }

    @Test("conformance: a successful Turn streams and returns text")
    @MainActor
    func conformanceSuccessfulTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkSuccessfulTurnStreamsText()
    }

    @Test("conformance: a terminal failure leaves the backend usable")
    @MainActor
    func conformanceTerminalFailure() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkTerminalFailureKeepsBackendUsable()
    }

    @Test("conformance: backend cancellation interrupts a stalled Turn")
    @MainActor
    func conformanceBackendCancellation() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkBackendCancellationInterruptsStall()
    }

    @Test("conformance: scoped cancellation interrupts a stalled Turn")
    @MainActor
    func conformanceScopedCancellation() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: RuntimeConformanceTurnSignal())
        try await fixture.suite().checkScopedCancellationInterruptsStall()
    }

    @Test("conformance: health, quarantine, reconstruction, and replay")
    @MainActor
    func conformanceHostHealthQuarantineAndReplay() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceHostFixture(stateHome: stateHome.url)
        try await fixture.suite().checkHealthQuarantineAndReplay()
    }

    /// The ACP backend implements the Workspace capability through the Gnostic gateway.
    @MainActor
    private func conformanceFixture(stateHome: URL, signal: RuntimeConformanceTurnSignal) -> RuntimeConformanceFixture {
        let workspace = RuntimeConformanceWorkspaceService()
        return RuntimeConformanceFixture(
            kind: ACPRuntimeBackend.kind,
            surfaces: [.scopedCancellation, .terminalUpdate, .workspaceAttachment],
            workspaceService: workspace,
            expectedReply: { "fixture reply: \($0)" },
            awaitTurnStarted: { _ = await signal.waitUntilStarted() },
            makeBackend: { runtimeInstance, timelines in
                let startedFile = stateHome.appendingPathComponent("prompt-started-\(UUID().uuidString).txt")
                watchACPStallStart(url: startedFile, signal: signal)
                let settings = try self.fixtureSettings(stateHome: stateHome, promptStartedFile: startedFile)
                let configured = NodeManifest.RuntimeInstance(
                    id: runtimeInstance.id,
                    name: runtimeInstance.name,
                    defaultTimelineID: runtimeInstance.defaultTimelineID,
                    backend: .init(kind: ACPRuntimeBackend.kind, settings: settings)
                )
                return try ACPRuntimeBackend(
                    runtimeInstance: configured,
                    configuration: configured.backend,
                    services: RuntimeBackendServices(workspace: workspace, permission: RuntimeConformancePermissionService()),
                    timelines: timelines
                )
            }
        )
    }

    /// A host-level ACP fixture. `shutdown()` makes the live backend report
    /// lifecycle-unusable, so that breaks it until reconstruction.
    @MainActor
    private func conformanceHostFixture(stateHome: URL) -> RuntimeHostConformanceFixture {
        let box = RuntimeConformanceBackendBox()
        return RuntimeHostConformanceFixture(
            kind: ACPRuntimeBackend.kind,
            makeAdapters: {
                var adapters = NodeRuntimeAdapters.default
                adapters.runtimeInstances.registerBackend(
                    kind: ACPRuntimeBackend.kind,
                    settings: ACPRuntimeBackend.settingsSchema
                ) { runtimeInstance, _, services, timelines in
                    let settings = try self.fixtureSettings(stateHome: stateHome)
                    let configured = NodeManifest.RuntimeInstance(
                        id: runtimeInstance.id,
                        name: runtimeInstance.name,
                        defaultTimelineID: runtimeInstance.defaultTimelineID,
                        backend: .init(kind: ACPRuntimeBackend.kind, settings: settings)
                    )
                    let backend = try ACPRuntimeBackend(
                        runtimeInstance: configured,
                        configuration: configured.backend,
                        services: services,
                        timelines: timelines
                    )
                    box.hold(backend)
                    return backend
                }
                return adapters
            },
            breakLiveBackend: {
                await box.backend?.shutdown()
            }
        )
    }

    /// Marks the shared signal once the ACP fixture writes its prompt-started file.
    private func watchACPStallStart(url: URL, signal: RuntimeConformanceTurnSignal) {
        Task {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if FileManager.default.fileExists(atPath: url.path) {
                    await signal.markStarted()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
