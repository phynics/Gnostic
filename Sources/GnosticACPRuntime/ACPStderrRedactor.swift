// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Redacts registered secrets across arbitrary pipe-read boundaries.
final class ACPStderrRedactor: @unchecked Sendable { // SAFETY: The buffer is accessed only while holding lock.
    private static let replacement = Data("[REDACTED]".utf8)
    private let lock = NSLock()
    private let secretsByFirstByte: [UInt8: [[UInt8]]]
    private var pending = Data()

    init(secrets: [String]) {
        let orderedSecrets = secrets.map { Array($0.utf8) }.sorted { $0.count > $1.count }
        var secretsByFirstByte: [UInt8: [[UInt8]]] = [:]
        for secret in orderedSecrets {
            // An empty environment value supplies no bytes to redact.
            guard let firstByte = secret.first else { continue }
            secretsByFirstByte[firstByte, default: []].append(secret)
        }
        self.secretsByFirstByte = secretsByFirstByte
    }

    func consume(_ data: Data, finishing: Bool = false) -> Data {
        guard !secretsByFirstByte.isEmpty else { return data }
        lock.lock()
        defer { lock.unlock() }

        pending.append(data)
        var output = Data()
        var cursor = pending.startIndex
        scan: while cursor < pending.endIndex {
            let suffix = pending[cursor...]
            for secret in secretsByFirstByte[pending[cursor], default: []] {
                if suffix.starts(with: secret) {
                    output.append(Self.replacement)
                    cursor += secret.count
                    continue scan
                }
                // Keep a possible match for the next read, even if a shorter
                // secret also matches these bytes.
                if !finishing, suffix.count < secret.count, secret.starts(with: suffix) {
                    break scan
                }
            }
            output.append(pending[cursor])
            cursor += 1
        }
        pending.removeFirst(cursor - pending.startIndex)
        return output
    }
}
