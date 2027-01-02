// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import GnosticProtocol

/// What a Timeline journal has of the last admission of one client Turn ID.
struct RecordedTurn: Sendable, Equatable {
    enum End: Sendable, Equatable {
        /// Admitted, with no end. This process runs it.
        case running
        /// A later epoch or admission, or a quarantined journal, left it without an
        /// end, and its prompt may have left. A Turn whose prompt did not is
        /// `ended(.failed)`.
        case interrupted
        case ended(TurnTerminalOutcome)
    }

    let admissionDigest: String
    let end: End
    /// Why the Turn ended, as its own completion record says, or
    /// `promptNotSent` for a Turn without one that sent no prompt.
    let reasonCode: String?
    /// The folded assistant text, as history has it. `nil` while the Turn runs,
    /// and when the journal has no ACP update of this Turn.
    let assistantText: String?
}
