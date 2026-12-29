// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import Testing

// Consumer-facing tests for the public Timeline client. This file must compile
// against the public `GnosticCore` API alone: it deliberately avoids testable
// imports, so passing here proves that an external consumer can create and
// rename a remote Timeline over a consumer session without the CLI module or a
// second connection.
//
// The serve-side fixture lives in `TimelineClientFacadeBridge.swift`, which
// uses the production `TimelineManagementProvider` handlers. The consumer never
// advertises.

@Suite("Public timeline client", .timeLimit(.minutes(1)))
@MainActor
struct TimelineClientFacadeTests {
    private let host = "127.0.0.1"
    private let port = 1883

    @Test("consumer creates and renames a remote Timeline")
    func createsAndRenamesTimeline() async throws {
        let namespace = namespaced("lifecycle")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            let created = try await client.create(title: "Research", runtimeInstanceID: fixture.ascendantID)
            #expect(created.timelineID == fixture.createdTimelineID)
            #expect(created.title == "Research")
            #expect(await fixture.recorder.createTitles == ["Research"])

            let renamed = try await client.update(timelineID: fixture.timelineID, title: "Renamed")
            #expect(renamed.timelineID == fixture.timelineID)
            #expect(renamed.title == "Renamed")
            #expect(await fixture.recorder.updateRequests.first?.timelineID == fixture.timelineID)
            #expect(await fixture.recorder.updateRequests.first?.title == "Renamed")
        }
    }

    @Test("resolves the serving provider from discovery when the catalog is empty")
    func resolvesProviderFromDiscovery() async throws {
        let namespace = namespaced("discovery")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .seconds(2))
            let created = try await client.create(title: "Auto", runtimeInstanceID: fixture.ascendantID)
            #expect(created.title == "Auto")
            #expect(await fixture.recorder.createTitles == ["Auto"])
        }
    }

    @Test("creates a Timeline for an advertised Runtime instance")
    func createsTimelineForCanonicalRuntime() async throws {
        let namespace = namespaced("runtime-only")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .seconds(2))
            let created = try await client.create(title: "Runtime Timeline", runtimeInstanceID: fixture.ascendantID)
            let renamed = try await client.update(timelineID: fixture.timelineID, title: "Runtime Timeline Renamed")

            #expect(created.timelineID == fixture.createdTimelineID)
            #expect(renamed.timelineID == fixture.timelineID)
            #expect(renamed.title == "Runtime Timeline Renamed")
            #expect(await fixture.recorder.createTitles == ["Runtime Timeline"])
        }
    }

    @Test("status reads a discovered Timeline and can address a provider directly")
    func readsTimelineStatus() async throws {
        let namespace = namespaced("status")
        let unadvertised = UUID()
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            options: .init(unadvertisedTimelineIDs: [unadvertised])
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .seconds(2))

            let discovered = try await client.status(timelineID: fixture.timelineID)
            #expect(discovered.timelineID == fixture.timelineID)
            #expect(discovered.title == "Status")

            // An explicit provider is asked directly, without a catalog lookup.
            let direct = try await client.status(timelineID: unadvertised, providerID: fixture.providerID)
            #expect(direct.timelineID == unadvertised)
        }
    }

    @Test("a Timeline that its Node does not advertise is listed and can be used")
    func usesUnadvertisedTimeline() async throws {
        let namespace = namespaced("unadvertised")
        // More than one page.
        let hidden = (0..<150).map { _ in UUID() }
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            // The Node can repeat an entry when a Timeline is created meanwhile.
            options: .init(unadvertisedTimelineIDs: hidden + [hidden[0]], waitingTimelineID: hidden[149])
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .seconds(2))
            #expect(await session.object(id: hidden[149], providerID: fixture.providerID) == nil)
            let listed = try await client.list()
            #expect(listed.map(\.timelineID) == [fixture.timelineID] + hidden)
            #expect(listed.last?.activity == .waiting)
            #expect(await session.object(id: hidden[149], providerID: fixture.providerID) == nil)
            #expect(listed.allSatisfy { $0.runtimeInstanceID == fixture.ascendantID })
            #expect(try await client.list(providerID: fixture.providerID.uppercased()).count == 151)
            #expect(await session.networkObjects().contains { $0.objectID == hidden[0] } == false)

            #expect(try await client.status(timelineID: hidden[0]).timelineID == hidden[0])
            // An update also needs the Runtime instance of the Timeline.
            #expect(try await client.update(timelineID: hidden[149], title: "Found").title == "Found")

            let unknown = UUID()
            await #expect(throws: GnosticTimelineClientError.timelineUnavailable(unknown)) {
                _ = try await client.status(timelineID: unknown)
            }
        }
    }

    @Test("a list that the Node cannot complete fails")
    func incompleteList() async throws {
        let namespace = namespaced("list-stands-still")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace, host: host, port: port, options: .init(listStandsStill: true)
        )
        defer { fixture.teardown() }
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .seconds(2))
            let error = await #expect(throws: GnosticTimelineClientError.self) { _ = try await client.list() }
            #expect(error?.reasonCode == "invalidResponse")
        }
    }

    @Test("a list without a visible Node fails")
    func listWithoutNode() async throws {
        try await withSession(broker: .init(host: host, port: port, namespace: namespaced("no-node"), transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .milliseconds(300))
            let error = await #expect(throws: GnosticTimelineClientError.self) { _ = try await client.list() }
            #expect(error?.reasonCode == "nodeUnavailable")
        }
    }

    @Test("create rejects an Ascendant addressed to another provider")
    func createRejectsUnexpectedProvider() async throws {
        let namespace = namespaced("create-mismatch")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError.providerMismatch) {
                _ = try await client.create(title: "Elsewhere", runtimeInstanceID: fixture.ascendantID, providerID: "another-provider")
            }
            #expect(await fixture.recorder.createTitles.isEmpty)
        }
    }

    @Test("maps a create protocol failure to a structured error")
    func createProtocolFailureMapsToStructuredError() async throws {
        let namespace = namespaced("create-conflict")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            options: .init(create: .protocolFailure)
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError
                .callFailed(reasonCode: "timelineConflict", statusCode: 409, retryable: false, message: "The Timeline already exists.")) {
                _ = try await client.create(title: "Conflict", runtimeInstanceID: fixture.ascendantID)
            }
        }
    }

    @Test("maps an update protocol failure to a structured error")
    func updateProtocolFailureMapsToStructuredError() async throws {
        let namespace = namespaced("update-missing")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            options: .init(update: .protocolFailure)
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError
                .callFailed(reasonCode: "timelineNotFound", statusCode: 404, retryable: false, message: "The Timeline does not exist.")) {
                _ = try await client.update(timelineID: fixture.timelineID, title: "Nope")
            }
        }
    }

    @Test("maps a missing responder to a retryable timeout")
    func missingResponderMapsToTimeout() async throws {
        let namespace = namespaced("create-timeout")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            options: .init(create: .timeout)
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .milliseconds(300), runtimeStartTimeout: .milliseconds(300))

            await #expect(throws: GnosticTimelineClientError
                .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true)) {
                _ = try await client.create(title: "Slow", runtimeInstanceID: fixture.ascendantID)
            }
        }
    }

    @Test("a response from a different provider is ignored")
    func forgedResponseIsIgnored() async throws {
        let namespace = namespaced("forged-provider")
        let fixture = try await TimelineClientFacadeBridge.makeForgedResponseFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(1), runtimeStartTimeout: .seconds(1))

            await #expect(throws: GnosticTimelineClientError
                .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true)) {
                _ = try await client.create(title: "Forged", runtimeInstanceID: fixture.ascendantID)
            }
        }
    }

    @Test("a Timeline whose Runtime instance is not advertised is rejected")
    func unadvertisedRuntimeInstanceIsRejected() async throws {
        let namespace = namespaced("runtime-instance")
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace,
            host: host,
            port: port,
            options: .init(advertisesRuntimeInstance: false)
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError.runtimeInstanceUnavailable(fixture.ascendantID)) {
                _ = try await client.create(title: "Gated", runtimeInstanceID: fixture.ascendantID)
            }
            await #expect(throws: GnosticTimelineClientError.runtimeInstanceUnavailable(fixture.ascendantID)) {
                _ = try await client.update(timelineID: fixture.timelineID, title: "Gated")
            }
        }
    }

    @Test("an undiscovered Ascendant is rejected")
    func undiscoveredAscendantIsRejected() async throws {
        let namespace = namespaced("missing-ascendant")
        let ascendantID = UUID()

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .milliseconds(300))
            await #expect(throws: GnosticTimelineClientError.runtimeInstanceUnavailable(ascendantID)) {
                _ = try await client.create(title: "Missing", runtimeInstanceID: ascendantID)
            }
        }
    }

    @Test("an undiscovered Timeline is rejected")
    func undiscoveredTimelineIsRejected() async throws {
        let namespace = namespaced("missing-timeline")
        let timelineID = UUID()

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.timelineClient(timeout: .milliseconds(300))
            await #expect(throws: GnosticTimelineClientError.timelineUnavailable(timelineID)) {
                _ = try await client.update(timelineID: timelineID, title: "Missing")
            }
        }
    }

    @Test("an Ascendant advertised by two providers is ambiguous")
    func ambiguousAscendantIsRejected() async throws {
        let namespace = namespaced("ambiguous-ascendant")
        let fixture = try await TimelineClientFacadeBridge.makeAmbiguousAscendantFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError.runtimeInstanceAmbiguous(fixture.ascendantID)) {
                _ = try await client.create(title: "Ambiguous", runtimeInstanceID: fixture.ascendantID)
            }
        }
    }

    @Test("a Timeline advertised by two providers is ambiguous")
    func ambiguousTimelineIsRejected() async throws {
        let namespace = namespaced("ambiguous-timeline")
        let fixture = try await TimelineClientFacadeBridge.makeAmbiguousTimelineFixture(
            namespace: namespace,
            host: host,
            port: port
        )
        defer { fixture.teardown() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2))

            await #expect(throws: GnosticTimelineClientError.timelineAmbiguous(fixture.timelineID)) {
                _ = try await client.update(timelineID: fixture.timelineID, title: "Ambiguous")
            }
        }
    }

    @Test("timeline client requires a running session")
    func requiresRunningSession() async throws {
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: port, namespace: namespaced("not-started"), transport: .mqtt),
            connectTimeout: .milliseconds(500)
        )
        defer { Task { @MainActor in await session.stop() } }

        do {
            _ = try session.timelineClient()
            Issue.record("a timeline client was created without a running session")
        } catch let error as GnosticConsumerSessionError {
            #expect(error == .notStarted)
        }
    }

    @Test("reason codes are stable")
    func reasonCodesAreStable() {
        let id = UUID()
        #expect(GnosticTimelineClientError.runtimeInstanceUnavailable(id).reasonCode == "runtimeInstanceUnavailable")
        #expect(GnosticTimelineClientError.runtimeInstanceAmbiguous(id).reasonCode == "runtimeInstanceAmbiguous")
        #expect(GnosticTimelineClientError.timelineUnavailable(id).reasonCode == "timelineUnavailable")
        #expect(GnosticTimelineClientError.timelineAmbiguous(id).reasonCode == "timelineAmbiguous")
        #expect(GnosticTimelineClientError.providerMismatch.reasonCode == "providerMismatch")
        #expect(GnosticTimelineClientError
            .callFailed(reasonCode: "timelineConflict", statusCode: 409, retryable: false)
            .reasonCode == "timelineConflict")
    }

    private func namespaced(_ label: String) -> String {
        "gnostic-timeline-client-\(label)-\(UUID().uuidString.prefix(8))"
    }

    private func withSession(
        broker: GnosticBrokerSettings,
        connectTimeout: Duration = .seconds(3),
        discoverTimeout: Duration = .seconds(2),
        _ body: (GnosticConsumerSession) async throws -> Void
    ) async throws {
        let session = try GnosticConsumerSession(
            broker: broker,
            connectTimeout: connectTimeout,
            discoverTimeout: discoverTimeout
        )
        do {
            try await session.start()
            try await body(session)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}
