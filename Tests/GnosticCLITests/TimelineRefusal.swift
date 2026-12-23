// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import GnosticClient
import Testing

/// Expects that a Node refuses a Timeline operation for good, and says why.
@MainActor
func expectRefusal<Value>(
    _ code: String, _ status: Int, sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: @MainActor () async throws -> Value
) async {
    do {
        _ = try await operation()
        Issue.record("The operation succeeded.", sourceLocation: sourceLocation)
    } catch let GnosticTimelineClientError.callFailed(reasonCode, statusCode, retryable, message) {
        #expect(reasonCode == code, sourceLocation: sourceLocation)
        #expect(statusCode == status, sourceLocation: sourceLocation)
        #expect(!retryable, sourceLocation: sourceLocation)
        #expect(message?.isEmpty == false, sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}
