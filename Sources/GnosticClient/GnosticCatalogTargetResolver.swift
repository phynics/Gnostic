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
}

/// Resolves consumer call targets from the session catalog under one policy.
///
/// ## Policy
///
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
///   ``CatalogTargetFailure/ambiguous``, unless the caller names one of them.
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
/// The resolver owns no public error type. It ships no wire call.
@MainActor
struct CatalogTargetResolver {
    let lookup: GnosticCatalogLookup

    /// How long a changed object can be out of the catalog.
    static let changeWindow = Duration.seconds(1)

    /// Resolves one object target to its provider and, when required, to its
    /// operating Runtime instance.
    ///
    /// - Parameters:
    ///   - kind: The object kind addressed by `id`.
    ///   - id: The object identifier.
    ///   - expectedProviderID: The provider the caller pinned, or `nil`.
    ///   - requiringRuntimeInstance: Whether the operating Runtime instance
    ///     must be advertised by the resolved provider.
    /// - Returns: The resolved target, or the one failure the client maps.
    func resolve(
        _ kind: CatalogTargetKind,
        id: UUID,
        expectedProviderID: String? = nil,
        requiringRuntimeInstance: Bool = false
    ) async -> Result<CatalogTarget, CatalogTargetFailure> {
        var entries = await lookup.catalog.networkObjects()
        var owner: TimelineOwner?
        if !lookup.contains(kind.objectType, id: id, in: entries) {
            var nodes = TimelineOwnerLookup(communication: lookup.manager, catalog: lookup.catalog)
            var answer = TimelineOwnerLookup.Answer.unknown
            if kind == .timeline { answer = await nodes.ask(about: id, expected: expectedProviderID) }
            switch answer {
            case .owner, .ambiguous: break
            case .unknown, .noAnswer:
                await lookup.refresh()
                entries = await lookup.catalog.networkObjects()
                if kind == .timeline, !lookup.contains(kind.objectType, id: id, in: entries) {
                    answer = await nodes.ask(about: id, expected: expectedProviderID)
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
            entries = await lookup.catalog.networkObjects()
        }
    }

    /// Resolves the single provider that advertises a Runtime instance, for a
    /// node-wide operation such as live diagnostics.
    ///
    /// - Parameter expectedProviderID: The provider the caller pinned, or `nil`.
    /// - Returns: The resolved provider, or the one failure the client maps.
    ///   When no provider advertises a Runtime instance, or the pinned provider
    ///   does not, the failure is ``CatalogTargetFailure/unavailable``.
    func resolveProviderAdvertisingRuntimeInstance(
        expectedProviderID: String? = nil
    ) async -> Result<CatalogTarget, CatalogTargetFailure> {
        var providers = GnosticCatalogLookup.providersAdvertisingRuntimeInstance(
            in: await lookup.catalog.networkObjects()
        )
        if providers.isEmpty {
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
        guard providers.count == 1, let providerID = providers.first else {
            return .failure(.ambiguous)
        }
        return .success(CatalogTarget(providerID: providerID, runtimeInstanceID: nil))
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
