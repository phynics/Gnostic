// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// A registry of Runtime backend factories keyed by the manifest's
/// `backend.kind` field.
///
/// ``init()`` pre-registers no kind. A composition root registers each kind it
/// ships, so the neutral kernel depends on no backend implementation.
public struct RuntimeAdapterRegistry: Sendable {
    /// Builds one backend from its manifest slice and construction services.
    public typealias BackendFactory = @MainActor @Sendable (_ runtimeInstance: NodeManifest.RuntimeInstance, _ backend: RuntimeBackendConfiguration, _ services: RuntimeBackendServices, _ timelines: [NodeManifest.Timeline]) async throws -> any RuntimeBackend

    private var factories: [String: BackendFactory]
    private var schemas: [String: RuntimeBackendSettingsSchema]
    private var dispatchRecordingKinds: Set<String> = []

    /// Creates an empty registry.
    public init() {
        factories = [:]
        schemas = [:]
    }

    /// Every backend kind this registry can build.
    public var registeredKinds: Set<String> { Set(factories.keys) }

    /// The configuration keys one registered kind understands.
    ///
    /// - Parameter kind: The manifest `backend.kind` to look up.
    /// - Returns: The kind's schema, ``RuntimeBackendSettingsSchema/unspecified``
    ///   when it was registered without one, or `nil` when the kind is not
    ///   registered at all.
    public func settingsSchema(for kind: String) -> RuntimeBackendSettingsSchema? {
        guard factories[kind] != nil else { return nil }
        return schemas[kind] ?? .unspecified
    }

    /// Whether a kind stores a dispatch record before each prompt.
    func recordsDispatch(for kind: String) -> Bool { dispatchRecordingKinds.contains(kind) }

    /// Registers a backend factory for one manifest `kind` through host SPI.
    ///
    /// This seam is reserved for host composition and test fixtures. It is not
    /// a supported in-process Runtime extension point; Runtime integrations
    /// use ACP over stdio.
    /// Registering a kind that is already present replaces it.
    ///
    /// - Parameters:
    ///   - kind: The manifest `backend.kind` this factory serves.
    ///   - settings: The configuration keys this kind understands, so a
    ///     composition root can list and check them without knowing the kind.
    ///   - recordsDispatch: Whether this kind stores a dispatch record in the
    ///     Timeline journal before it sends a prompt, and sends none when it
    ///     cannot. A Turn that stopped without one then reads as not sent, and
    ///     a user runs it again. Set it only for a kind that keeps both.
    ///   - factory: Builds the backend for one Runtime instance.
    @_spi(RuntimeHost)
    public mutating func registerBackend(
        kind: String,
        settings: RuntimeBackendSettingsSchema = .unspecified,
        recordsDispatch: Bool = false,
        factory: @escaping BackendFactory
    ) {
        factories[kind] = factory
        schemas[kind] = settings
        if recordsDispatch { dispatchRecordingKinds.insert(kind) } else { dispatchRecordingKinds.remove(kind) }
    }

    @MainActor
    func makeBackend(for runtimeInstance: NodeManifest.RuntimeInstance, backend: RuntimeBackendConfiguration, services: RuntimeBackendServices, timelines: [NodeManifest.Timeline]) async throws -> any RuntimeBackend {
        try RuntimeBackendConfigurationValidator.validate(backend)
        guard let factory = factories[backend.kind] else { throw NodeRuntimeError.unsupportedRuntimeInstanceKind(backend.kind) }
        return try await factory(runtimeInstance, backend, services, timelines)
    }

    func validate(kinds: some Sequence<String>) throws {
        for kind in kinds where factories[kind] == nil {
            throw NodeRuntimeError.unsupportedRuntimeInstanceKind(kind)
        }
    }
}

/// A registry of local Workspace adapters keyed by the manifest's `kind` field.
public struct WorkspaceAdapterRegistry: Sendable {
    /// Builds one local Workspace from its manifest slice.
    public typealias ProductFactory = @MainActor @Sendable (_ configuration: NodeManifest.Workspace) throws -> any LocalWorkspace

    private var productFactories: [String: ProductFactory]

    /// Creates an empty registry.
    public init() {
        productFactories = [:]
    }

    /// Registers a Workspace factory for one manifest `kind`.
    ///
    /// - Parameters:
    ///   - kind: The manifest `workspaces[].kind` this factory serves.
    ///   - factory: Builds the Workspace for one configuration.
    public mutating func registerProduct(kind: String, factory: @escaping ProductFactory) {
        productFactories[kind] = factory
    }

    /// Every Workspace kind this registry can build.
    public var registeredKinds: Set<String> { Set(productFactories.keys) }

    @MainActor
    func makeWorkspace(for configuration: NodeManifest.Workspace) throws -> any LocalWorkspace {
        guard let factory = productFactories[configuration.kind] else {
            throw NodeRuntimeError.unsupportedWorkspaceKind(configuration.kind)
        }
        return try factory(configuration)
    }

    func validate(kinds: some Sequence<String>) throws {
        for kind in kinds where productFactories[kind] == nil {
            throw NodeRuntimeError.unsupportedWorkspaceKind(kind)
        }
    }
}

/// Testable lifecycle seams used to prove startup rollback without depending
/// on a live broker failure. Production callers use the no-op default.
public struct NodeRuntimeLifecycleHooks: Sendable {
    public var afterConnection: @Sendable () throws -> Void
    public var afterRegistration: @Sendable () throws -> Void
    public var beforeAdvertisement: @Sendable () throws -> Void
    public var afterAdvertisement: @Sendable () async throws -> Void

    public init(
        afterConnection: @escaping @Sendable () throws -> Void = {},
        afterRegistration: @escaping @Sendable () throws -> Void = {},
        beforeAdvertisement: @escaping @Sendable () throws -> Void = {},
        afterAdvertisement: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.afterConnection = afterConnection
        self.afterRegistration = afterRegistration
        self.beforeAdvertisement = beforeAdvertisement
        self.afterAdvertisement = afterAdvertisement
    }
}

/// Dependency-injection boundary for NodeRuntime. The default registries are
/// deterministic, empty, and require no backend implementation, LLM, or broker
/// credentials.
public struct NodeRuntimeAdapters: Sendable {
    /// Builds the network Workspace invoker for a resolved catalog and
    /// communication manager.
    public typealias NetworkWorkspaceInvokerFactory = @MainActor @Sendable (_ catalog: NetworkCatalog, _ communication: CommunicationManager) -> any NetworkWorkspaceInvoking
    /// Builds the durable timeline store capability for one Runtime instance.
    public typealias TimelineStoreFactory = @MainActor @Sendable (_ runtimeInstanceID: UUID, _ directory: URL) async throws -> any RuntimeBackendOptionalCapability

    /// Runtime backend factories.
    public var runtimeInstances: RuntimeAdapterRegistry
    /// Local Workspace factories.
    public var workspaces: WorkspaceAdapterRegistry
    /// Lifecycle fault-injection seams.
    public var lifecycle: NodeRuntimeLifecycleHooks
    /// Host-installed observers for backend-neutral terminal Turn records.
    public var terminalTurnObservers: [any TerminalTurnObserving]
    /// Builds the network Workspace invoker, when the host offers one.
    public var networkWorkspaceInvoker: NetworkWorkspaceInvokerFactory?
    /// Builds the durable timeline store capability, when the host offers one.
    public var timelineStore: TimelineStoreFactory?

    /// Creates the runtime adapter bundle.
    public init(
        runtimeInstances: RuntimeAdapterRegistry = .init(),
        workspaces: WorkspaceAdapterRegistry = .init(),
        lifecycle: NodeRuntimeLifecycleHooks = .init(),
        terminalTurnObservers: [any TerminalTurnObserving] = [],
        networkWorkspaceInvoker: NetworkWorkspaceInvokerFactory? = nil,
        timelineStore: TimelineStoreFactory? = nil
    ) {
        self.runtimeInstances = runtimeInstances
        self.workspaces = workspaces
        self.lifecycle = lifecycle
        self.terminalTurnObservers = terminalTurnObservers
        self.networkWorkspaceInvoker = networkWorkspaceInvoker
        self.timelineStore = timelineStore
    }

    /// The empty, implementation-free adapter bundle.
    public static var `default`: NodeRuntimeAdapters { .init() }
}
