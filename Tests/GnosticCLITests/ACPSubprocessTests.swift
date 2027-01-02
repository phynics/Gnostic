// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol
import Testing

@testable import GnosticACPFrontend
@testable import GnosticCLI

/// Clean ACP smoke coverage.
///
/// The suite keeps the filter name used by `make acp-smoke`. It checks how
/// `gnostic acp` selects among advertised Runtime instances, and that the
/// shipped command line has the command.
@Suite("ACP subprocess", .serialized)
struct ACPSubprocessTests {
    @Test("ACP selection uses the advertised Runtime instance")
    @MainActor
    func selectsCanonicalRuntimeAdvertisement() throws {
        let id = UUID(uuidString: "e51d0000-0000-4000-8000-000000000002")!
        let nodeID = UUID(uuidString: "e51d0000-0000-4000-8000-000000000001")!
        let runtime = NetworkCatalogEntry(
            objectID: id,
            objectType: GnosticObjectType.runtimeInstance,
            protocolMajor: GnosticProtocol.currentMajor,
            providerID: "provider",
            name: "ACP fixture Runtime",
            knownProperties: ["nodeID": .string(nodeID.uuidString)],
            dynamicProperties: [:],
            workspace: nil
        )

        let candidates = RemoteTurnClient.discoveredRuntimes(from: [runtime])
        let selected = try RemoteTurnClient.selectCandidate(from: candidates, id: id)
        #expect(candidates.count == 1)
        #expect(selected.runtimeID == id)
        #expect(selected.name == "ACP fixture Runtime")
        #expect(selected.nodeID == nodeID)
    }

    @Test("explicit Node selection requires a known matching Node ID")
    @MainActor
    func explicitNodeSelectionRequiresKnownMatch() throws {
        let runtimeID = UUID(uuidString: "e51d0000-0000-4000-8000-000000000002")!
        let requestedNodeID = UUID(uuidString: "e51d0000-0000-4000-8000-000000000001")!
        let otherNodeID = UUID(uuidString: "e51d0000-0000-4000-8000-000000000003")!
        let withoutNode = RemoteTurnClient.DiscoveredRuntimeInstance(
            runtimeID: runtimeID,
            name: "Runtime without Node metadata",
            providerID: "provider-a"
        )
        let matchingNode = RemoteTurnClient.DiscoveredRuntimeInstance(
            runtimeID: runtimeID,
            name: "Runtime on requested Node",
            providerID: "provider-a",
            nodeID: requestedNodeID
        )
        let wrongNode = RemoteTurnClient.DiscoveredRuntimeInstance(
            runtimeID: runtimeID,
            name: "Runtime on another Node",
            providerID: "provider-b",
            nodeID: otherNodeID
        )

        #expect(selectionErrorCode(from: [withoutNode]) == "nodeUnavailable")
        #expect(try RemoteTurnClient.selectCandidate(from: [matchingNode], id: runtimeID, nodeID: requestedNodeID) == matchingNode)
        #expect(selectionErrorCode(from: [wrongNode]) == "nodeUnavailable")

        // Provider-only profiles remain valid for Runtime advertisements without Node metadata.
        #expect(try RemoteTurnClient.selectCandidate(from: [withoutNode], providerID: "provider-a") == withoutNode)

        func selectionErrorCode(from candidates: [RemoteTurnClient.DiscoveredRuntimeInstance]) -> String? {
            do {
                _ = try RemoteTurnClient.selectCandidate(from: candidates, id: runtimeID, nodeID: requestedNodeID)
                return nil
            } catch let error as RemoteTurnClientError {
                return error.gnosticCode
            } catch {
                return nil
            }
        }
    }

    @Test("prompt selection follows the catalog even before an eviction notification arrives")
    @MainActor
    func promptSelectionDuringEviction() {
        let id = UUID(), node = UUID()
        let old = RemoteTurnClient.DiscoveredRuntimeInstance(runtimeID: id, name: "Runtime", providerID: "old", nodeID: node)
        let new = RemoteTurnClient.DiscoveredRuntimeInstance(runtimeID: id, name: "Runtime", providerID: "new", nodeID: node)
        let other = RemoteTurnClient.DiscoveredRuntimeInstance(runtimeID: id, name: "Runtime", providerID: "other", nodeID: UUID())
        func select(_ candidates: [RemoteTurnClient.DiscoveredRuntimeInstance], evicted: Set<String> = []) -> String? {
            RemoteTurnClient.promptCandidate(from: candidates, id: id, nodeID: node, evicted: evicted)?.providerID
        }
        #expect(select([new, other]) == "new")
        #expect(select([old, new]) == nil)
        #expect(select([old, new], evicted: ["old"]) == "new")
        #expect(select([other]) == nil)
    }

    @Test("final discovery failure formatting bounds and sanitizes the entire response")
    @MainActor
    func discoveryFailureFormattingIsBounded() {
        let selector = "provider\n\u{001B}" + String(repeating: "p", count: 4_000)
        let error = RemoteTurnClientError.providerUnavailable(selector)
        let formatted = RemoteTurnClient.discoveryFailureDescription(
            error: error,
            diagnostics: "catalog\r\n" + String(repeating: "d", count: 4_000)
        )

        #expect(formatted.count <= 1_320)
        #expect(!formatted.contains("\n"))
        #expect(!formatted.contains("\r"))
        #expect(!formatted.contains("\u{001B}"))
        #expect(formatted.contains("Provider provider"))
        #expect(formatted.contains("Discovery details: catalog"))
        #expect(formatted.contains("…"))
    }

    @Test("ACP discovery diagnostics bound and sanitize catalog details")
    @MainActor
    func discoveryDiagnosticsAreBounded() {
        let entries = (0..<24).map { index in
            NetworkCatalogEntry(
                objectID: UUID(),
                objectType: GnosticObjectType.runtimeInstance,
                protocolMajor: GnosticProtocol.currentMajor,
                providerID: "provider\n\u{001B}" + String(repeating: "x", count: 300),
                name: "Runtime \(index)",
                knownProperties: ["rawCapabilities": .object(Dictionary(uniqueKeysWithValues: (0..<2_000).map { ("cap-\($0)", NetworkDynamicValue.bool(true)) }))],
                dynamicProperties: [:],
                workspace: nil
            )
        }
        let summary = RemoteTurnClient.discoverySummary(entries)
        #expect(summary.count <= 1_024)
        #expect(!summary.contains("\n"))
        #expect(!summary.contains("\u{001B}"))
        #expect(summary.contains("truncated=true"))
        #expect(summary.contains("capabilityCount=999+"))
    }

    @Test(
        "the shipped command line advertises its ACP and serve commands",
        .timeLimit(.minutes(1)),
        .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_BINARY"] != nil, "GNOSTIC_ACP_BINARY is not set")
    )
    func advertisesItsCommands() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_BINARY"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--help"]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        while process.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let standardError = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, Comment(rawValue: standardError))
        let help = String(decoding: data, as: UTF8.self)
        #expect(help.contains("acp"))
        #expect(help.contains("serve"))
        #expect(help.contains("config"))
    }
}
