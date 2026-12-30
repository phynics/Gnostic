// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Measures how deeply a JSON text nests, without decoding it.
///
/// A recursive decoder spends stack for each level of nesting. A Runtime writes
/// the text, so a hostile or faulty Runtime picks the depth, and a small thread
/// stack such as a macOS secondary thread's 512 KiB can overflow and end the
/// host process. Gnostic bounds the depth before any recursive decode sees the
/// text. The scan itself is a single loop and uses constant stack.
enum JSONNesting {
    /// The deepest nesting that Gnostic decodes in a message from a Runtime.
    ///
    /// A `session/update` frame needs three levels for its envelope, `params`,
    /// and `update`. 128 leaves a Runtime 125 levels of its own, and decoding
    /// that much fits a 512 KiB thread stack with room to spare.
    static let maximumDecodedDepth = 128

    /// The deepest nesting of `[` and `{` in `bytes`, counting only brackets
    /// outside JSON strings.
    ///
    /// The scan stops as soon as the depth exceeds `limit` and returns that
    /// depth, so it never reads more of a hostile text than it has to. It does
    /// not check that the text is valid JSON, and an unmatched closing bracket
    /// does not lower the depth below zero.
    static func deepest(in bytes: some Sequence<UInt8>, stoppingAbove limit: Int = .max) -> Int {
        var scan = Scan()
        var deepest = 0
        for byte in bytes {
            scan.consume(byte)
            if scan.depth > deepest {
                deepest = scan.depth
                if deepest > limit { return deepest }
            }
        }
        return deepest
    }

    /// Keep the outer fields and empty any deeper containers. Only for
    /// identifying a discarded message, never for delivering its contents.
    static func outerFields(in bytes: Data, through limit: Int) -> Data {
        var scan = Scan()
        var result = Data()
        for byte in bytes {
            let before = scan.depth
            scan.consume(byte)
            // Keep both delimiters of a container just beyond the limit.
            if before <= limit || scan.depth <= limit { result.append(byte) }
        }
        return result
    }

    private struct Scan {
        var depth = 0
        private var insideString = false
        private var escaped = false

        mutating func consume(_ byte: UInt8) {
            if insideString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    insideString = false
                }
                return
            }
            switch byte {
            case UInt8(ascii: "\""):
                insideString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth = max(0, depth - 1)
            default:
                break
            }
        }
    }

    /// Whether a recursive decoder can safely read `bytes`.
    ///
    /// The depth counts UTF-8 bytes, but `JSONDecoder` detects UTF-16 and UTF-32
    /// from the NUL bytes in a text, and then reads escapes differently, so the
    /// count would not hold for that text. UTF-8 JSON never has a raw NUL, because
    /// a string must escape it, so a text with one is refused.
    static func isSafeToDecode(_ bytes: some Sequence<UInt8>) -> Bool {
        !bytes.contains(0) && deepest(in: bytes, stoppingAbove: maximumDecodedDepth) <= maximumDecodedDepth
    }
}
