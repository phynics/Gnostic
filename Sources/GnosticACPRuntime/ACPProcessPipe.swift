// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A parent-side pipe endpoint. Its I/O task owns the handle until it exits.
/// Cancellation lets the task stop I/O before closing the descriptor.
struct ACPProcessPipe: Sendable {
    private let handle: FileHandle
    private let descriptor: Int32

    /// Order only the nonblocking system calls. Neither waiting on a full
    /// pipe nor appending to a journal can hold up the other direction.
    final class FrameOrder: Sendable {
        let completedWrites = Mutex<UInt64>(0)
    }

    private let order: FrameOrder

    init(_ handle: FileHandle, order: FrameOrder = FrameOrder()) throws {
        self.order = order
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw Self.posixError()
        }
        self.handle = handle
        self.descriptor = descriptor
    }

    func readChunk() throws -> (data: Data, completedWrites: UInt64)? {
        var buffer = Data(count: 4096)
        var completedWrites: UInt64 = 0
        let count = try buffer.withUnsafeMutableBytes { bytes in
            try transfer(whenReadyFor: Int16(POLLIN)) {
                try order.completedWrites.withLock { writes in
                    completedWrites = writes
                    return try Self.checkedResult(read(descriptor, bytes.baseAddress, bytes.count))
                }
            }
        }
        guard count > 0 else { return nil }
        buffer.removeLast(buffer.count - count)
        return (buffer, completedWrites)
    }

    func writeAll(_ data: Data, didWrite: (UInt64) -> Void) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = try transfer(whenReadyFor: Int16(POLLOUT)) {
                    try BrokenPipeSignal.suppressed {
                        try order.completedWrites.withLock { writes in
                            let remaining = bytes.count - offset
                            let written = try Self.checkedResult(write(descriptor, bytes.baseAddress?.advanced(by: offset), remaining))
                            if written == remaining {
                                writes += 1
                                didWrite(writes)
                            }
                            return written
                        }
                    }
                }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
    }

    func close() {
        try? handle.close()
    }

    private func transfer(whenReadyFor events: Int16, _ operation: () throws -> Int) throws -> Int {
        while true {
            try Task.checkCancellation()
            do {
                return try operation()
            } catch let error as POSIXError where error.code == .EINTR {
                continue
            } catch let error as POSIXError where error.code == .EAGAIN {
                try waitUntilReady(for: events)
            }
        }
    }

    private func waitUntilReady(for events: Int16) throws {
        var readiness = pollfd(fd: descriptor, events: events, revents: 0)
        while true {
            try Task.checkCancellation()
            // I/O readiness returns immediately. The timeout bounds the wait
            // when the peer keeps its end open without reading or writing.
            let ready = poll(&readiness, 1, 100)
            if ready > 0 { return }
            if ready < 0, errno != EINTR { throw Self.posixError() }
        }
    }

    private static func checkedResult(_ result: Int) throws -> Int {
        guard result >= 0 else { throw posixError() }
        return result
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
