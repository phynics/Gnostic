// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("ACP backend pipe cleanup", .serialized)
struct ACPBackendPipeCleanupTests {
    enum OutputPipe: CaseIterable {
        case stdout
        case stderr
    }

    private final class DiagnosticObservation: Sendable {
        private let received = Mutex(false)

        var wasReceived: Bool { received.withLock { $0 } }

        func record() {
            received.withLock { $0 = true }
        }
    }

    @Test("direct shutdown finishes while the Runtime output pipe still has a writer", arguments: OutputPipe.allCases)
    @MainActor
    func directShutdown(pipe: OutputPipe) async throws {
        let backend = try makeBackend(retaining: pipe, protocolVersion: ACPv2Protocol.protocolVersion)
        let clock = ContinuousClock()
        let launching = clock.now
        _ = try await backend.operatedTimelines()
        let start = clock.now
        await backend.shutdown()
        let elapsed = clock.now - start
        #expect(elapsed < .seconds(3), "Shutdown took \(elapsed) with \(pipe) held open")
        #expect(clock.now - launching < .seconds(5), "The fixture must still retain \(pipe) when shutdown returns")
    }

    @Test("initialization rollback finishes while the Runtime output pipe still has a writer", arguments: OutputPipe.allCases)
    @MainActor
    func initializationRollback(pipe: OutputPipe) async throws {
        let backend = try makeBackend(retaining: pipe, protocolVersion: ACPv2Protocol.protocolVersion - 1)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await backend.operatedTimelines()
            Issue.record("Initialization accepted the fixture's incompatible ACP version")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            #expect(failure.code == "acpProtocolVersionMismatch")
        }
        let elapsed = clock.now - start
        #expect(elapsed < .seconds(3), "Initialization rollback took \(elapsed) with \(pipe) held open")
        await backend.shutdown()
    }

    @Test("shutdown releases an outstanding initialize request while stdout still has a writer")
    @MainActor
    func shutdownWhileInitializeIsPending() async throws {
        let requestMarker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: requestMarker) }
        let pipes = (stdout: Pipe(), stderr: Pipe())
        let backend = try makeBackend(retaining: .stdout, protocolVersion: nil, requestMarker: requestMarker, pipes: pipes)
        defer { await backend.shutdown() }
        let clock = ContinuousClock()
        let launching = clock.now
        let startup = Task { try await backend.operatedTimelines() }
        let deadline = launching + .seconds(3)
        while !FileManager.default.fileExists(atPath: requestMarker.path), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: requestMarker.path), "The fixture must receive initialize")

        let start = clock.now
        let readDescriptors = [pipes.stdout.fileHandleForReading.fileDescriptor, pipes.stderr.fileHandleForReading.fileDescriptor]
        var pipeStats = [stat(), stat()]
        for index in pipeStats.indices {
            try #require(fstat(readDescriptors[index], &pipeStats[index]) == 0)
        }
        let readers = zip(readDescriptors, pipeStats).map { fd, info in
            (fd: fd, inode: info.st_ino, device: info.st_dev)
        }
        @MainActor
        func closeAndCheck() async -> Bool {
            await backend.shutdown()
            return readers.allSatisfy { reader in
                var current = stat()
                return fstat(reader.fd, &current) == -1 || current.st_ino != reader.inode || current.st_dev != reader.device
            }
        }
        async let firstClosed = closeAndCheck()
        async let secondClosed = closeAndCheck()
        let (first, second) = await (firstClosed, secondClosed)
        #expect(first, "The first caller must join descriptor cleanup")
        #expect(second, "The second caller must join descriptor cleanup")
        let elapsed = clock.now - start
        #expect(elapsed < .seconds(3), "Shutdown took \(elapsed) with initialize pending")
        #expect(clock.now - launching < .seconds(5), "The fixture must still retain stdout when shutdown returns")
        await #expect(throws: (any Error).self) { try await startup.value }
    }

    @Test("retirement handles an exited Runtime leader with inherited and retained writers")
    @MainActor
    func shutdownAfterLeaderExitWithRetainedWriter() async throws {
        let descendantMarker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: descendantMarker) }
        let backend = try makeBackend(
            retaining: .stdout, protocolVersion: ACPv2Protocol.protocolVersion, descendantMarker: descendantMarker
        )
        defer { await backend.shutdown() }
        let launching = ContinuousClock.now
        _ = try await backend.operatedTimelines()
        let group = try #require(backend.testProcessGroupID)
        while backend.testLeaderIsRunning, ContinuousClock.now - launching < .seconds(3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!backend.testLeaderIsRunning, "The leader must exit before retirement")
        let child = try #require(Int32(String(contentsOf: descendantMarker, encoding: .utf8)))
        #expect(getpgid(child) == group, "The descendant retains the original Runtime process group")
        let started = ContinuousClock.now
        await backend.shutdown()
        #expect(ContinuousClock.now - started < .seconds(3), "The retained writer must not delay shutdown")
        #expect(ContinuousClock.now - launching < .seconds(5), "The test retains the pipe until after shutdown")
    }

    @Test("shutdown finishes while the diagnostic destination is blocked", arguments: [false, true])
    @MainActor
    func shutdownWhileDiagnosticDestinationIsBlocked(useJournalWarning: Bool) async throws {
        let receivedDiagnostic = DiagnosticObservation()
        let releaseDiagnostic = DispatchSemaphore(value: 0)
        defer { releaseDiagnostic.signal() }
        let output = ACPDiagnosticOutput { record in
            switch record {
            case .stderr where !useJournalWarning: break
            case let .warning(message, component) where useJournalWarning &&
                component == "acp.backend" && message.contains("unknown Session"): break
            default: return
            }
            receivedDiagnostic.record()
            _ = releaseDiagnostic.wait(timeout: .now() + .seconds(8))
        }
        let journalDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: journalDirectory) }
        let services = useJournalWarning
            ? AscendantBackendServices(permission: AscendantBackendServices.empty.permission, optionalCapabilities: [
                TimelineJournalRecorder(journals: TimelineJournalStore(directoryURL: journalDirectory)),
            ])
            : .empty
        let update = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown-session","update":"untyped"}}"#
        let backend = try makeBackend(
            retaining: .stderr,
            protocolVersion: ACPv2Protocol.protocolVersion,
            diagnostic: useJournalWarning ? "" : "fixture diagnostic\n",
            output: output,
            initialUpdate: useJournalWarning ? update : "",
            services: services
        )
        defer { await backend.shutdown() }
        _ = try await backend.operatedTimelines()
        try await waitForDiagnostic(receivedDiagnostic)
        let started = ContinuousClock.now
        await backend.shutdown()
        #expect(ContinuousClock.now - started < .seconds(3), "Shutdown must not wait for the diagnostic sink")
    }

    @Test("shutdown does not flush an interrupted secret prefix")
    @MainActor
    func shutdownDropsInterruptedSecretPrefix() async throws {
        let receivedDiagnostic = DiagnosticObservation()
        let drained = DiagnosticObservation()
        let captured = Mutex(Data())
        let output = ACPDiagnosticOutput { record in
            switch record {
            case let .stderr(data):
                captured.withLock { $0.append(data) }
                receivedDiagnostic.record()
            case .warning("all diagnostics queued", component: "test"):
                drained.record()
            default: break
            }
        }
        let backend = try makeBackend(
            retaining: .stderr,
            protocolVersion: ACPv2Protocol.protocolVersion,
            diagnostic: "safe text before the interrupted value: private-prefix",
            output: output,
            secrets: ["env-secret.TOKEN": .string("private-prefix-with-remainder")]
        )
        defer { await backend.shutdown() }
        _ = try await backend.operatedTimelines()
        try await waitForDiagnostic(receivedDiagnostic)
        await backend.shutdown()
        output.warn("all diagnostics queued", component: "test")
        try await waitForDiagnostic(drained)
        let text = captured.withLock { String(decoding: $0, as: UTF8.self) }
        #expect(text.hasPrefix("safe text"))
        #expect(!text.contains("private-prefix"))
    }

    private func waitForDiagnostic(_ observation: DiagnosticObservation) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !observation.wasReceived, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(observation.wasReceived, "The diagnostic sink did not receive its expected record")
    }

    @MainActor
    private func makeBackend(
        retaining pipe: OutputPipe,
        protocolVersion: Int?,
        requestMarker: URL? = nil,
        diagnostic: String = "",
        output: ACPDiagnosticOutput = .shared,
        initialUpdate: String = "",
        services: AscendantBackendServices = .empty,
        secrets: [String: ManifestJSONValue] = [:],
        pipes: (stdout: Pipe, stderr: Pipe) = (Pipe(), Pipe()),
        descendantMarker: URL? = nil
    ) throws -> ACPAscendantBackend {
        let script = #"""
            $| = 1;
            alarm 10;
            <STDIN> // exit;
            my ($response, $marker, $diagnostic, $update, $descendant) = @ARGV;
            if (length $marker) {
                open my $file, '>', $marker or die;
                close $file or die;
            }
            print STDERR $diagnostic if length $diagnostic;
            print $update, "\n" if length $update;
            print $response, "\n" if length $response;
            if (length $descendant) {
                my $pid = fork;
                defined($pid) or die;
                if ($pid == 0) {
                    close STDIN;
                    sleep 10;
                    exit;
                }
                open my $file, '>', $descendant or die;
                print $file $pid;
                close $file or die;
                exit;
            }
            1 while <STDIN>;
            """#
        let response = protocolVersion.map { version in
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":\#(version),"info":{"name":"pipe-fixture","version":"1"}}}"#
        } ?? ""
        let arguments = [
            "-e", script, "--", response, requestMarker?.path ?? "", diagnostic, initialUpdate, descendantMarker?.path ?? "",
        ]
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: [
                "command": .string("/usr/bin/perl"),
                "args": .string(try String(decoding: JSONEncoder().encode(arguments), as: UTF8.self)),
            ],
            secrets: secrets
        )
        return try ACPAscendantBackend(
            ascendant: .init(id: UUID(), name: "Pipe fixture", defaultTimelineID: UUID(), backend: configuration),
            configuration: configuration,
            services: services,
            timelines: [],
            protocolTimeoutSeconds: 15,
            diagnosticOutput: output,
            makeRuntimeOutputPipes: {
                let (stdout, stderr) = pipes
                let writer = (pipe == .stdout ? stdout : stderr).fileHandleForWriting
                // Keep the extra writer in the test process. It supplies the same
                // EOF condition as an inherited writer without changing signal scope.
                let descriptor = fcntl(writer.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                let retainedWriter = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                // Even an implementation that waits for EOF can finish the test.
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5)) {
                    try? retainedWriter.close()
                }
                return (stdout, stderr)
            }
        )
    }
}
