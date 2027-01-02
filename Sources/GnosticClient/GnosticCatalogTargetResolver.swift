// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

/// The catalogued object kinds a consumer client addresses by identifier.
enum CatalogTargetKind: Sendable, Equatable {
    /// A Runtime instance, which operates itself.
    case runtimeInstance
    /// A Timeline, whose operating Runtime instance the catalog names.
    case timeline

    var objectType: String {
        switch self {
        case .runtimeInstance: GnosticObjectType.runtimeInstance
        case .timeline: GnosticObjectType.timeline
        }
    }
}

/// A catalog target resolved to the provider that serves it.
struct CatalogTarget: Sendable, Equatable {
    /// The provider that advertised the target, spelled as the catalog spells it.
    let providerID: String

    /// The Runtime instance that operates the target, when the resolution
    /// required it to be advertised. It is `nil` otherwise.
    let runtimeInstanceID: UUID?
}

/// How a caller names the Node of a call.
enum NodeAddress: Sendable, Equatable {
    /// The call names neither a Node nor a provider.
    case unnamed
    /// The stable ID of a Node.
    case node(UUID)
    /// The ID of one process of a Node, which changes with each start.
    case provider(String)

    init(nodeID: UUID?) {
        self = nodeID.map(NodeAddress.node) ?? .unnamed
    }

    init(providerID: String?) {
        self = providerID.map(NodeAddress.provider) ?? .unnamed
    }

    var providerID: String? {
        if case let .provider(providerID) = self { providerID } else { nil }
    }
}

/// What the resolution asks several providers to find the one that answers.
enum LivenessQuestion: Sendable {
    /// Which of them has this Timeline.
    case timeline(UUID)
    /// Which of them serves as a Node.
    case node
}

/// The Node of a Timeline that is not advertised, as that Node reported it.
struct TimelineOwner: Sendable, Equatable {
    let providerID: String
    let runtimeInstanceID: UUID?
}

/// The one failure set that every consumer client maps to ``GnosticClientError``.
///
/// Each client names the target it addressed in exactly one mapping function, and
/// the decision logic lives in ``CatalogTargetResolver`` alone.
enum CatalogTargetFailure: Error, Sendable, Equatable {
    /// No live provider advertises the target, or a Timeline names no single
    /// operating identity when its Runtime instance is required.
    case unavailable

    /// More than one provider advertises the target, and the caller named none.
    case ambiguous

    /// The expected provider does not own the target.
    case providerMismatch

    /// The Runtime instance that operates a Timeline is not advertised by the
    /// Timeline's provider.
    case runtimeInstanceUnavailable(UUID)

    /// No provider advertises an object with the named Node ID.
    case nodeUnavailable

    /// The named Node has several providers, and no single one answered.
    case nodeAmbiguous
}

/// Resolves consumer call targets from the session catalog under one policy.
///
/// ## Policy
///
/// - **Node ID.** A Node ID stands for the providers that advertise an object
///   with it. With none after a refresh, the result is
///   ``CatalogTargetFailure/nodeUnavailable``. With one, the resolution uses
///   it. With several, for example an old and a new process of the Node, each
///   one is asked, and the one that answers is used. The resolution then reads
///   only the catalog entries of that provider.
/// - **Several providers without an ID.** A call that names no Node and no
///   provider asks the same question when more than one provider advertises the
///   target and they can be one Node. Providers that report different Node IDs
///   are different Nodes: the client never chooses between them.
/// - **Refresh.** The catalog is refreshed at most once per resolution, and
///   only when the target is absent. For an object, absent means no advertised
///   object of its kind and identifier, so an unavailable object is absent. For
///   a provider-level target, absent means no provider advertises a Runtime
///   instance. The operating-instance check never triggers a refresh.
/// - **Timeline that is not advertised.** A Node with many Timelines advertises
///   only its newest ones. When the catalog has no entry for a Timeline, the
///   resolution asks the visible Nodes for it, or only the expected provider.
///   It asks before the refresh, and then the Nodes that the refresh found.
/// - **Ambiguity.** More than one provider advertising the target is
///   ``CatalogTargetFailure/ambiguous``, unless the caller names one of them or
///   only one of the providers of one Node answers. A question waits for at most
///   ``livenessTimeout``.
/// - **Expected provider.** When an expected provider is supplied and does not
///   own the object, the result is ``CatalogTargetFailure/providerMismatch``.
///   For a provider-level target, an expected provider outside the advertising
///   set is ``CatalogTargetFailure/unavailable``, because no node-wide target
///   can be mismatched against an object.
/// - **Runtime instance.** A provider offers a client operation when it
///   advertises at least one Runtime instance at the current protocol major:
///   the Node that hosts a Runtime instance owns Timeline management and
///   diagnostics, and ACP v2 requires `session/prompt`. Gnostic defines no
///   capability names (ADR 0020 section 8), so the resolver checks that the
///   operating Runtime instance is advertised by the resolved provider. For a
///   Timeline the operating instance is the one the Timeline names; a Timeline
///   without exactly one is ``CatalogTargetFailure/unavailable``. An operating
///   instance the provider does not advertise is
///   ``CatalogTargetFailure/runtimeInstanceUnavailable(_:)``. A Node on Zenoh
///   withdraws an object for a moment when it changes the object, so the
///   resolution first waits for up to ``changeWindow``.
///
/// The resolver owns no public error type. Its only wire calls are the
/// questions that find the live provider.
@MainActor
struct CatalogTargetResolver {
    let lookup: GnosticCatalogLookup

    /// How long a changed object can be out of the catalog.
    static let changeWindow = Duration.seconds(1)

    /// The longest wait for the providers that a question asks. An old process
    /// of a Node answers nothing.
    static let livenessTimeout = Duration.seconds(2)

    private var answerTimeout: Duration { min(lookup.timeout, Self.livenessTimeout) }

    /// Resolves one object target to its provider and, when required, to its
    /// operating Runtime instance.
    ///
    /// - Parameters:
    ///   - kind: The object kind addressed by `id`.
    ///   - id: The object identifier.
    ///   - address: The Node or provider that the caller named.
    ///   - requiringRuntimeInstance: Whether the operating Runtime instance
    ///     must be advertised by the resolved provider.
    /// - Returns: The resolved target, or the one failure the client maps.
    func resolve(
        _ kind: CatalogTargetKind,
        id: UUID,
        at address: NodeAddress = .unnamed,
        requiringRuntimeInstance: Bool = false
    ) async -> Result<CatalogTarget, CatalogTargetFailure> {
        let question: LivenessQuestion = kind == .timeline ? .timeline(id) : .node
        var refreshed = false
        // The provider of a Node that the resolution is limited to.
        var chosen: String?
        switch address {
        case .provider: break
        case let .node(nodeID):
            switch await provider(ofNode: nodeID, asking: question, refreshed: &refreshed) {
            case let .success(providerID): chosen = providerID
            case let .failure(failure): return .failure(failure)
            }
        case .unnamed:
            switch await selection(of: kind, id: id) {
            case let .success(providerID): chosen = providerID
            case let .failure(failure): return .failure(failure)
            case nil: break
            }
        }
        let expectedProviderID = address.providerID
        var entries = await objects(of: chosen)
        var owner: TimelineOwner?
        if !lookup.contains(kind.objectType, id: id, in: entries) {
            var nodes = TimelineOwnerLookup(communication: lookup.manager, catalog: lookup.catalog)
            var answer = TimelineOwnerLookup.Answer.unknown
            if kind == .timeline { answer = await nodes.ask(about: id, expected: chosen ?? expectedProviderID) }
            switch answer {
            case .owner, .ambiguous: break
            case .unknown, .noAnswer:
                if !refreshed {
                    await lookup.refresh()
                    // The refreshed catalog can list several providers of the target.
                    if case .unnamed = address {
                        switch await selection(of: kind, id: id) {
                        case let .success(providerID): chosen = providerID
                        case let .failure(failure): return .failure(failure)
                        case nil: break
                        }
                    }
                }
                entries = await objects(of: chosen)
                if kind == .timeline, !lookup.contains(kind.objectType, id: id, in: entries) {
                    answer = await nodes.ask(about: id, expected: chosen ?? expectedProviderID)
                }
            }
            switch answer {
            case let .owner(providerID, status):
                owner = TimelineOwner(providerID: providerID, runtimeInstanceID: status.runtimeInstanceID)
            case .ambiguous: return .failure(.ambiguous)
            case .unknown, .noAnswer: break
            }
        }
        let deadline = ContinuousClock.now + Self.changeWindow
        while true {
            let result = Self.target(
                kind,
                id: id,
                expectedProviderID: expectedProviderID,
                requiringRuntimeInstance: requiringRuntimeInstance,
                in: entries,
                unadvertisedOwner: owner
            )
            guard case .failure(.runtimeInstanceUnavailable) = result, ContinuousClock.now < deadline,
                  (try? await Task.sleep(for: .milliseconds(50))) != nil else { return result }
            entries = await objects(of: chosen)
        }
    }

    /// Resolves the single provider that advertises a Runtime instance, for a
    /// node-wide operation such as live diagnostics.
    ///
    /// - Parameter address: The Node or provider that the caller named.
    /// - Returns: The resolved provider, or the one failure the client maps.
    ///   When no provider advertises a Runtime instance, or the named one does
    ///   not, the failure is ``CatalogTargetFailure/unavailable``.
    func resolveProviderAdvertisingRuntimeInstance(
        at address: NodeAddress = .unnamed
    ) async -> Result<CatalogTarget, CatalogTargetFailure> {
        var refreshed = false
        var expectedProviderID = address.providerID
        if case let .node(nodeID) = address {
            switch await provider(ofNode: nodeID, asking: .node, refreshed: &refreshed) {
            case let .success(providerID): expectedProviderID = providerID
            case let .failure(failure): return .failure(failure)
            }
        }
        var providers = GnosticCatalogLookup.providersAdvertisingRuntimeInstance(
            in: await lookup.catalog.networkObjects()
        )
        if providers.isEmpty, !refreshed {
            await lookup.refresh()
            providers = GnosticCatalogLookup.providersAdvertisingRuntimeInstance(
                in: await lookup.catalog.networkObjects()
            )
        }
        guard !providers.isEmpty else {
            return .failure(.unavailable)
        }
        if let expectedProviderID {
            guard let match = providers.first(where: {
                $0.caseInsensitiveCompare(expectedProviderID) == .orderedSame
            }) else {
                return .failure(.unavailable)
            }
            return .success(CatalogTarget(providerID: match, runtimeInstanceID: nil))
        }
        if providers.count > 1, Self.canBeOneNode(providers, in: await lookup.catalog.networkObjects()) {
            switch await answering(providers, to: .node) {
            case let .success(providerID): return .success(CatalogTarget(providerID: providerID, runtimeInstanceID: nil))
            case let .failure(failure): return .failure(failure)
            }
        }
        guard providers.count == 1, let providerID = providers.first else {
            return .failure(.ambiguous)
        }
        return .success(CatalogTarget(providerID: providerID, runtimeInstanceID: nil))
    }

    /// Chooses among the providers that advertise a target, or `nil` when at
    /// most one does. Providers of different Nodes are never chosen between.
    func selection(of kind: CatalogTargetKind, id: UUID) async -> Result<String, CatalogTargetFailure>? {
        let entries = await lookup.catalog.networkObjects()
        let holders = Self.providers(in: entries) { $0.objectType == kind.objectType && $0.objectID == id }
        guard holders.count > 1 else { return nil }
        guard Self.canBeOneNode(holders, in: entries) else { return .failure(.ambiguous) }
        return await answering(holders, to: kind == .timeline ? .timeline(id) : .node)
    }

    /// Resolves a Node ID to the one provider that serves the Node now.
    ///
    /// - Parameters:
    ///   - nodeID: The stable ID of the Node.
    ///   - question: What several providers of the Node are asked.
    func provider(ofNode nodeID: UUID, asking question: LivenessQuestion) async -> Result<String, CatalogTargetFailure> {
        var refreshed = false
        return await provider(ofNode: nodeID, asking: question, refreshed: &refreshed)
    }

    private func provider(
        ofNode nodeID: UUID, asking question: LivenessQuestion, refreshed: inout Bool
    ) async -> Result<String, CatalogTargetFailure> {
        var providers = Self.providers(in: await lookup.catalog.networkObjects()) { $0.nodeID == nodeID }
        if providers.isEmpty {
            await lookup.refresh()
            refreshed = true
            providers = Self.providers(in: await lookup.catalog.networkObjects()) { $0.nodeID == nodeID }
        }
        guard let first = providers.first else { return .failure(.nodeUnavailable) }
        guard providers.count > 1 else { return .success(first) }
        let result = await answering(providers, to: question)
        if case .node = question, case .failure(.ambiguous) = result { return .failure(.nodeAmbiguous) }
        return result
    }

    /// Asks each of these providers, and returns the only one that answers.
    ///
    /// For a Timeline, an answer says that the provider has it. The result is
    /// ``CatalogTargetFailure/unavailable`` when each one says that it does not,
    /// and ``CatalogTargetFailure/ambiguous`` when more than one answers or none
    /// does.
    private func answering(
        _ providers: [String], to question: LivenessQuestion
    ) async -> Result<String, CatalogTargetFailure> {
        switch question {
        case let .timeline(timelineID):
            var nodes = TimelineOwnerLookup(
                communication: lookup.manager, catalog: lookup.catalog, answerTimeout: answerTimeout
            )
            switch await nodes.ask(about: timelineID, among: providers) {
            case let .owner(providerID, _): return .success(providerID)
            case .unknown: return .failure(.unavailable)
            case .ambiguous, .noAnswer: return .failure(.ambiguous)
            }
        case .node:
            let live = await lookup.providersAnsweringDiagnostics(providers, timeout: answerTimeout)
            guard live.count == 1, let providerID = live.first else { return .failure(.ambiguous) }
            return .success(providerID)
        }
    }

    /// The catalog entries, of one provider when the resolution chose one.
    private func objects(of providerID: String?) async -> [NetworkCatalogEntry] {
        let entries = await lookup.catalog.networkObjects()
        guard let providerID else { return entries }
        return entries.filter { $0.providerID.caseInsensitiveCompare(providerID) == .orderedSame }
    }

    /// The distinct providers of the entries that match, as the catalog spells them.
    static func providers(
        in entries: [NetworkCatalogEntry], where matches: (NetworkCatalogEntry) -> Bool
    ) -> [String] {
        var providers: [String] = []
        var seen: Set<String> = []
        for entry in entries where matches(entry) && seen.insert(entry.providerID.lowercased()).inserted {
            providers.append(entry.providerID)
        }
        return providers
    }

    /// Whether these providers can be processes of one Node: together they
    /// report at most one Node ID.
    static func canBeOneNode(_ providers: [String], in entries: [NetworkCatalogEntry]) -> Bool {
        let named = Set(providers.map { $0.lowercased() })
        return Set(entries.filter { named.contains($0.providerID.lowercased()) }.compactMap(\.nodeID)).count <= 1
    }

    /// Applies the resolution rules to a catalog snapshot. Pure, so the policy
    /// is testable without a broker.
    ///
    /// - Parameter unadvertisedOwner: The Node that has the Timeline without an
    ///   advertisement. An advertisement of the Timeline goes first.
    static func target(
        _ kind: CatalogTargetKind,
        id: UUID,
        expectedProviderID: String?,
        requiringRuntimeInstance: Bool,
        in entries: [NetworkCatalogEntry],
        unadvertisedOwner: TimelineOwner? = nil
    ) -> Result<CatalogTarget, CatalogTargetFailure> {
        let providerID: String
        var unadvertised: TimelineOwner?
        switch GnosticCatalogLookup.provider(
            of: kind.objectType,
            id: id,
            in: entries,
            expected: expectedProviderID
        ) {
        case let .provider(resolved): providerID = resolved
        case .unavailable:
            guard let unadvertisedOwner else { return .failure(.unavailable) }
            unadvertised = unadvertisedOwner
            providerID = unadvertisedOwner.providerID
        case .ambiguous: return .failure(.ambiguous)
        case .mismatch: return .failure(.providerMismatch)
        }
        guard requiringRuntimeInstance else {
            return .success(CatalogTarget(providerID: providerID, runtimeInstanceID: nil))
        }
        let runtimeInstanceID: UUID
        switch kind {
        case .runtimeInstance:
            runtimeInstanceID = id
        case .timeline:
            let named = unadvertised.map(\.runtimeInstanceID) ?? GnosticCatalogLookup.runtimeInstanceID(
                ofTimeline: id,
                providerID: providerID,
                in: entries
            )
            guard let operating = named else {
                return .failure(.unavailable)
            }
            runtimeInstanceID = operating
        }
        guard GnosticCatalogLookup.advertisesRuntimeInstance(
            runtimeInstanceID,
            providerID: providerID,
            in: entries
        ) else {
            return .failure(.runtimeInstanceUnavailable(runtimeInstanceID))
        }
        return .success(CatalogTarget(providerID: providerID, runtimeInstanceID: runtimeInstanceID))
    }
}
