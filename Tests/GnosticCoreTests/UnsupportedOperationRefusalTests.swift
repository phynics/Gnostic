// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import Testing

@testable import GnosticCore

struct UnsupportedOperationRefusalTests {
    @Test("Only a Node that is up and that the Call names refuses an operation")
    func onlyAnAddressedNodeThatIsUpRefuses() async {
        let participantID = UUID().uuidString.lowercased()
        let dispatch = CompatibilityDispatch(codec: AxolotyPayloadCodec(profile: .coaty3JSON), participantID: participantID)
        func refuses(_ providerID: String?) async -> Bool {
            let filter = providerID.map { #"{"conditions":["objectId",[7,"\#($0)"]]}"# }
            if case .noResponse = await dispatch.refusal(of: "me.atkn.gnostic.test.unknown", filter: filter) {
                return false
            }
            return true
        }
        // A client session, and a Node that did not register its operations yet.
        #expect(await refuses(participantID) == false)
        await dispatch.setAnswersUnsupportedOperations(true)
        #expect(await refuses(participantID))
        #expect(await refuses(nil) == false)
        #expect(await refuses(UUID().uuidString.lowercased()) == false)
        // A Node whose stop began.
        await dispatch.setAnswersUnsupportedOperations(false)
        #expect(await refuses(participantID) == false)
    }
}
