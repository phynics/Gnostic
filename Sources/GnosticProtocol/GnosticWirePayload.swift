// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation

/// A Turn value that carries prompt or result text, so it may use the Turn
/// budget instead of the budget of every other embedded value.
package protocol TurnTextPayload {}

/// A value that names one Session option and its value, so it may use
/// ``GnosticWirePayload/maximumSessionOptionRequestBytes``.
package protocol SessionOptionRequestPayload {}

/// The payload budget shared by every Gnostic Axoloty event.
///
/// Axoloty validates the complete event payload, including its small protocol
/// envelope. Callers therefore validate the final encoded value at the
/// transport boundary instead of relying on the size of an embedded field.
///
/// Turn calls and replies, updates carrying a pending permission detail, and
/// Workspace tool results may exceed the 2,048-byte limit of the common Axoloty
/// profile.
public enum GnosticWirePayload {
    /// The largest encoded event a Node or consumer sends or accepts.
    /// JSON can spend six bytes on one byte of
    /// text, so the longest Turn text needs up to 393,216 bytes.
    public static let maximumBytes = 524_288

    /// The largest encoded event of every operation that carries no Turn text.
    package static let maximumStandardEventBytes = WireBufferConfig.maxPayloadSize

    /// Maximum Coaty topic bytes provided by the released Axoloty wire profile.
    package static let maximumTopicBytes = WireBufferConfig.maxTopicLength

    /// A conservative application-value budget leaves room for the Axoloty
    /// event envelope when an encoded value is embedded in a Call or Channel.
    public static let maximumEmbeddedValueBytes = 1_800

    /// The largest encoded Turn request or result, or Workspace tool result. The
    /// rest of ``maximumBytes`` is for the event envelope and the provider filter.
    package static let maximumLargeValueBytes = maximumBytes - 4_096

    /// The largest encoded Session option request. A Node keeps an option list of
    /// up to 65,536 bytes, and one of its IDs or values can take almost all of it.
    package static let maximumSessionOptionRequestBytes = 69_632

    /// Encoded update bytes per ordinary replay page. A larger pending
    /// permission with detail travels alone within the Turn reply bound (D77).
    package static let maximumReplayPageBytes = 65_536

    /// Shared bound for the text field in a Turn result, in UTF-8 bytes. The
    /// same value is used while constructing and decoding results.
    public static let maximumTurnResultTextBytes = 65_536

    /// The one canonical bound for a Turn prompt, in UTF-8 bytes. The client
    /// encoder and the serve decoder both apply it, so an accepted prompt is
    /// byte-identical on both sides. A larger prompt is rejected, never
    /// truncated.
    public static let maximumTurnMessageBytes = 65_536

    /// Fixed bounds for values whose source is user- or provider-controlled.
    /// Lists use a separate query/page operation when their size is not fixed.
    public static let maximumLabelBytes = 256
    /// The longest time a Node waits for its Runtime to end one Turn, from the
    /// prompt on. The start of the Runtime and of its Session comes before that.
    package static let maximumTurnDuration: Duration = .seconds(3_600)
    /// The time a client waits for a Turn by default. It is longer than the
    /// Node's limit, so the client gets the Node's answer about a Turn that
    /// reached the limit.
    package static let defaultTurnCallTimeout: Duration = maximumTurnDuration + .seconds(180)
    public static let maximumIdentifierBytes = 128
    public static let maximumAttachedWorkspaceIDs = 32
    public static let maximumListItems = 16

    public enum Error: Swift.Error, Equatable, Sendable, LocalizedError {
        case tooLarge(context: String, actualBytes: Int, maximumBytes: Int)
        case invalidIdentifier(context: String)

        public var errorDescription: String? {
            switch self {
            case let .tooLarge(context, actualBytes, maximumBytes):
                "\(context) is \(actualBytes) bytes; the maximum is \(maximumBytes) bytes."
            case let .invalidIdentifier(context):
                context
            }
        }
    }

    /// Encodes one application value and rejects values that cannot safely be
    /// embedded in a bounded Gnostic operation payload.
    package static func encode<T: Encodable>(_ value: T, context: String) throws -> Data {
        let limit = if value is any TurnTextPayload {
            maximumLargeValueBytes
        } else if value is any SessionOptionRequestPayload {
            maximumSessionOptionRequestBytes
        } else {
            maximumEmbeddedValueBytes
        }
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else {
            throw Error.tooLarge(context: context, actualBytes: data.count, maximumBytes: limit)
        }
        return data
    }

    /// Validates a complete Axoloty event payload after its envelope has been
    /// assembled.
    package static func validateEvent(
        _ data: some Collection<UInt8>, context: String, maximumBytes: Int = maximumStandardEventBytes
    ) throws {
        guard data.count <= maximumBytes else {
            throw Error.tooLarge(context: context, actualBytes: data.count, maximumBytes: maximumBytes)
        }
    }

    /// Bounds a UTF-8 string without splitting a scalar. This is used only for
    /// diagnostic/status fields where retaining a prefix is preferable to
    /// allowing an otherwise valid event to overflow.
    package static func prefix(_ value: String, maximumBytes: Int) -> String {
        guard maximumBytes > 0 else { return "" }
        guard value.utf8.count > maximumBytes else { return value }
        var result = String()
        result.reserveCapacity(maximumBytes)
        for scalar in value.unicodeScalars {
            result.unicodeScalars.append(scalar)
            if result.utf8.count > maximumBytes {
                result.unicodeScalars.removeLast()
                break
            }
        }
        return result
    }

    package static func boundedLabel(_ value: String) -> String {
        prefix(value, maximumBytes: maximumLabelBytes)
    }

    /// Bounds a label by the bytes it takes in JSON, where a quote, a slash or a
    /// control character takes more than one.
    package static func boundedJSONLabel(_ value: String, maximumBytes: Int = maximumLabelBytes) -> String {
        var result = String.UnicodeScalarView()
        var size = 0
        for scalar in value.unicodeScalars {
            let bytes = switch scalar {
            case "\"", "\\", "/", "\n", "\r", "\t", "\u{8}", "\u{C}": 2
            case "\u{0}"..<" ": 6
            default: String(scalar).utf8.count
            }
            size += bytes
            guard size <= maximumBytes else { break }
            result.append(scalar)
        }
        return String(result)
    }

    package static func boundedIdentifier(_ value: String) -> String {
        prefix(value, maximumBytes: maximumIdentifierBytes)
    }

    /// Returns the one accepted representation of a Turn prompt.
    ///
    /// The client encoder and the serve decoder share this rule. A prompt that
    /// exceeds ``maximumTurnMessageBytes`` is rejected with
    /// ``Error/tooLarge(context:actualBytes:maximumBytes:)`` instead of being
    /// truncated, so a run and its replay always digest the same bytes.
    public static func canonicalTurnMessage(
        _ value: String,
        context: String = "turn message"
    ) throws -> String {
        guard value.utf8.count <= maximumTurnMessageBytes else {
            throw Error.tooLarge(
                context: context,
                actualBytes: value.utf8.count,
                maximumBytes: maximumTurnMessageBytes
            )
        }
        return value
    }

    /// Returns the one accepted representation of a client Turn ID.
    /// Surrounding whitespace is compatibility input, not part of identity.
    /// Invalid IDs are rejected instead of being truncated.
    public static func canonicalClientTurnID(_ value: String) throws -> String {
        let canonical = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonical.isEmpty else {
            throw Error.invalidIdentifier(context: "clientTurnID must not be empty")
        }
        guard canonical.utf8.count <= maximumIdentifierBytes else {
            throw Error.invalidIdentifier(context: "clientTurnID exceeds the maximum of \(maximumIdentifierBytes) bytes")
        }
        return canonical
    }

    package static func boundedWorkspaceIDs(_ values: [UUID]) -> [UUID] {
        Array(values.prefix(maximumAttachedWorkspaceIDs))
    }
}
