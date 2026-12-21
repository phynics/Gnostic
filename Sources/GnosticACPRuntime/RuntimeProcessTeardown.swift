// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum ProcessGroupSignalability: Equatable {
    case available
    case gone
    case inaccessible
    case failed
}

struct RuntimeProcessTeardownOutcome: Equatable {
    let leaderExited: Bool
    let groupGone: Bool

    var incompleteDescription: String? {
        switch (leaderExited, groupGone) {
        case (true, true): nil
        case (false, true): "Runtime leader exit was not confirmed"
        case (true, false): "Runtime process group exit was not confirmed"
        case (false, false): "Runtime leader and process group exits were not confirmed"
        }
    }
}

struct RuntimeProcessTeardownBounds {
    var termGraceNanoseconds: UInt64 = 1_000_000_000
    var killGraceNanoseconds: UInt64 = 1_000_000_000
    var groupExitNanoseconds: UInt64 = 1_000_000_000
}

@MainActor
final class RuntimeProcessTeardown {
    let process: Process
    let processGroupID: pid_t?
    private(set) var leaderWasReaped = false
    private var stopTask: Task<RuntimeProcessTeardownOutcome, Never>?

    init(process: Process, processGroupID: pid_t?) {
        self.process = process
        self.processGroupID = processGroupID
    }

    var isLeaderRunning: Bool {
        guard process.isRunning, !leaderWasReaped else { return false }
        var status: Int32 = 0
        let result = waitpid(process.processIdentifier, &status, WNOHANG)
        if result == process.processIdentifier || (result == -1 && errno == ECHILD) {
            leaderWasReaped = true
            return false
        }
        return true
    }

    func stop(bounds: RuntimeProcessTeardownBounds = .init()) async -> RuntimeProcessTeardownOutcome {
        if let stopTask { return await stopTask.value }
        // Rollback and shutdown can both reach this owner. Only the first
        // pass signals and reaps the process group.
        let task = Task { await stopOnce(bounds: bounds) }
        stopTask = task
        return await task.value
    }

    private func stopOnce(bounds: RuntimeProcessTeardownBounds) async -> RuntimeProcessTeardownOutcome {
        signal(SIGTERM)
        let graceful = await waitForExit(timeoutNanoseconds: bounds.termGraceNanoseconds)
        if graceful.leaderExited && graceful.groupGone { return graceful }

        signal(SIGKILL)
        let forced = await waitForExit(timeoutNanoseconds: bounds.killGraceNanoseconds)
        if forced.groupGone { return forced }
        return await waitForExit(timeoutNanoseconds: bounds.groupExitNanoseconds)
    }

    private func signal(_ signal: Int32) {
        if let processGroupID, processGroupID > 1 {
            if processGroupSignalability(processGroupID) == .available,
               kill(-processGroupID, signal) == 0 {
                return
            }

            // A Runtime that no longer belongs to the recorded group is
            // outside the group shutdown's scope.
            guard isLeaderRunning, getpgid(process.processIdentifier) == processGroupID else { return }
        } else {
            guard isLeaderRunning else { return }
        }

        let pid = process.processIdentifier
        if pid > 1 { _ = kill(pid, signal) }
    }

    private func waitForExit(timeoutNanoseconds: UInt64) async -> RuntimeProcessTeardownOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(timeoutNanoseconds)

        while true {
            let leaderExited = !isLeaderRunning
            let groupSignalability = processGroupID.flatMap { $0 > 1 ? processGroupSignalability($0) : nil } ?? .gone
            let outcome = RuntimeProcessTeardownOutcome(leaderExited: leaderExited, groupGone: groupSignalability == .gone)
            if leaderExited && groupSignalability != .available { return outcome }
            if clock.now >= deadline { return outcome }

            // Cleanup must remain bounded when the caller is cancelled.
            // A cancelled Task.sleep would turn the poll into a busy loop.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                    continuation.resume()
                }
            }
        }
    }

    private func processGroupSignalability(_ processGroupID: pid_t) -> ProcessGroupSignalability {
        guard kill(-processGroupID, 0) != 0 else { return .available }
        switch errno {
        case ESRCH: return .gone
        case EPERM: return .inaccessible
        default: return .failed
        }
    }
}
