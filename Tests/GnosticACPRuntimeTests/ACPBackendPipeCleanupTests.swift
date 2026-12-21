// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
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
        let backend = try makeBackend(retaining: .stdout, protocolVersion: nil, requestMarker: requestMarker)
        let clock = ContinuousClock()
        let launching = clock.now
        let startup = Task { try await backend.operatedTimelines() }
        let deadline = launching + .seconds(3)
        while !FileManager.default.fileExists(atPath: requestMarker.path), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: requestMarker.path), "The fixture must receive initialize")

        let start = clock.now
        await backend.shutdown()
        let elapsed = clock.now - start
        #expect(elapsed < .seconds(3), "Shutdown took \(elapsed) with initialize pending")
        #expect(clock.now - launching < .seconds(5), "The fixture must still retain stdout when shutdown returns")
        await #expect(throws: (any Error).self) { try await startup.value }
    }

    @Test("shutdown callers finish while the diagnostic destination is blocked")
    @MainActor
    func shutdownWhileDiagnosticDestinationIsBlocked() async throws {
        let receivedDiagnostic = DispatchSemaphore(value: 0)
        let releaseDiagnostic = DispatchSemaphore(value: 0)
        defer { releaseDiagnostic.signal() }
        let output = ACPDiagnosticOutput { record in
            guard case .stderr = record else { return }
            receivedDiagnostic.signal()
            _ = releaseDiagnostic.wait(timeout: .now() + .seconds(8))
        }
        let backend = try makeBackend(
            retaining: .stderr,
            protocolVersion: ACPv2Protocol.protocolVersion,
            diagnostic: "fixture diagnostic\n",
            output: output
        )
        _ = try await backend.operatedTimelines()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        var diagnosticStarted = false
        while clock.now < deadline {
            if receivedDiagnostic.wait(timeout: .now()) == .success {
                diagnosticStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(diagnosticStarted, "The destination must be handling a diagnostic before shutdown")
        let started = clock.now
        async let first: Void = backend.shutdown()
        async let second: Void = backend.shutdown()
        _ = await (first, second)
        #expect(clock.now - started < .seconds(3), "Shutdown must not wait for the diagnostic sink")
    }

    @MainActor
    private func makeBackend(
        retaining pipe: OutputPipe,
        protocolVersion: Int?,
        requestMarker: URL? = nil,
        diagnostic: String = "",
        output: ACPDiagnosticOutput = .shared
    ) throws -> ACPAscendantBackend {
        let script = #"""
            $| = 1;
            alarm 10;
            <STDIN> // exit;
            my ($response, $marker, $diagnostic) = @ARGV;
            if (length $marker) {
                open my $file, '>', $marker or die;
                close $file or die;
            }
            print STDERR $diagnostic if length $diagnostic;
            print $response, "\n" if length $response;
            1 while <STDIN>;
            """#
        let response = protocolVersion.map { version in
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":\#(version),"info":{"name":"pipe-fixture","version":"1"}}}"#
        } ?? ""
        let arguments = ["-e", script, "--", response, requestMarker?.path ?? "", diagnostic]
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: [
                "command": .string("/usr/bin/perl"),
                "args": .string(try String(decoding: JSONEncoder().encode(arguments), as: UTF8.self)),
            ]
        )
        return try ACPAscendantBackend(
            ascendant: .init(id: UUID(), name: "Pipe fixture", defaultTimelineID: UUID(), backend: configuration),
            configuration: configuration,
            services: .empty,
            timelines: [],
            protocolTimeoutSeconds: 15,
            diagnosticOutput: output,
            makeRuntimeOutputPipes: {
                let stdout = Pipe()
                let stderr = Pipe()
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
