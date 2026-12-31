// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Dispatch
import Foundation
@testable import GnosticACPFrontend
import Synchronization
import Testing

struct ACPConnectionOutputTests {
    @Test("a permission request cannot split a large Session reply on the editor pipe")
    func concurrentEditorFrames() {
        let reply = Data("reply".utf8), request = Data("request".utf8)
        let pipe = Mutex(Data())
        let isPartial = DispatchSemaphore(value: 0), hasSecond = DispatchSemaphore(value: 0)
        let output = ACPServer.wholeFrames { frame in
            // The first frame takes two writes, and the second frame can start between them.
            pipe.withLock { $0 += frame.prefix(2) }
            if frame == reply {
                isPartial.signal()
                _ = hasSecond.wait(timeout: .now() + 0.5)
            }
            pipe.withLock { $0 += frame.dropFirst(2) }
            if frame == request { hasSecond.signal() }
        }
        let writes = DispatchGroup()
        DispatchQueue.global().async(group: writes) { output(reply) }
        DispatchQueue.global().async(group: writes) {
            _ = isPartial.wait(timeout: .now() + 5)
            output(request)
        }
        writes.wait()
        #expect(pipe.withLock { $0 } == reply + request)
    }
}
