// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// A change retained by the catalog after ingesting a network lifecycle event.
public enum NetworkCatalogChange: Sendable {
    /// A supported object was advertised or resolved.
    case advertised(NetworkCatalogEntry)

    /// A listed object was deadvertised by the given provider.
    case deadvertised(objectID: UUID, providerID: String)

    /// A provider left the network or was lost.
    ///
    /// Its identity was deadvertised, its last record expired, or this client
    /// lost its own connection. Every record owned by that provider was removed
    /// from the catalog, without a ``deadvertised(objectID:providerID:)`` for each.
    case providerEvicted(String)

    /// This reader fell behind, and the stream dropped changes.
    ///
    /// Read the whole catalogue. Changes that follow apply to it.
    case changesLost
}
