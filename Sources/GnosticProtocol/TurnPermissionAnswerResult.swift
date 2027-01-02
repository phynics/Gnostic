// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// What happened to an answer to a permission request.
///
/// An answer that the Node refused for another reason, or that was not sent, is
/// an error instead of a case.
public enum TurnPermissionAnswerResult: Sendable, Equatable {
    /// The Node recorded this decision. It does not prove that the Runtime acted
    /// on it.
    case accepted
    /// The Node had no such open request. It was answered, withdrawn or timed
    /// out, also when another client sent the same choice first.
    case noLongerPending
    /// It cannot be told whether the Node recorded the decision. Read the updates
    /// of the Turn. Do not read this as a refusal.
    case unknown
}
