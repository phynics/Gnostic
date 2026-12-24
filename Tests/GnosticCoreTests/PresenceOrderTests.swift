// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing

@testable import GnosticCore

@Suite("Order of advertisements and withdrawals")
struct PresenceOrderTests {
    private enum Change {
        case advertise(String, from: String = "node", at: UInt32)
        case withdraw(String, from: String = "node", at: UInt32)
    }

    /// Whether each change was admitted, in order of arrival.
    private func admitted(_ changes: [Change], withdrawsBeforeChange: Bool = true) -> [Bool] {
        var order = PresenceOrder(withdrawsBeforeChange: withdrawsBeforeChange)
        return changes.map { change in
            switch change {
            case let .advertise(id, source, time): order.admitAdvertisement(of: id, from: source, receivedAtMS: time)
            case let .withdraw(id, source, time): order.admitWithdrawal(of: id, from: source, receivedAtMS: time)
            }
        }
    }

    @Test("a withdrawal that arrives after the newer advertisement is ignored", arguments: [UInt32(1_000), 1_001])
    func lateWithdrawal(advertisedAt: UInt32) {
        let result = admitted([
            .advertise("A", at: 500), .advertise("A", at: advertisedAt), .withdraw("a", from: "NODE", at: 1_000),
        ])
        #expect(result == [true, true, false])
    }

    @Test("an advertisement that arrives after the newer withdrawal is ignored")
    func lateAdvertisement() {
        let result = admitted([
            .withdraw("a", at: 1_000), .advertise("a", at: 999), .advertise("a", from: "other", at: 999),
            .advertise("b", at: 999), .advertise("a", at: 1_000),
        ])
        #expect(result == [true, false, true, true, true])
    }

    @Test("on MQTT an object that is removed at once stays removed, in both orders of arrival")
    func removalAtTheSameTime() {
        let inOrder = admitted([.advertise("a", at: 1_000), .withdraw("a", at: 1_000)], withdrawsBeforeChange: false)
        #expect(inOrder == [true, true])
        let reversed = admitted([.withdraw("a", at: 1_000), .advertise("a", at: 1_000)], withdrawsBeforeChange: false)
        #expect(reversed == [true, false])
    }

    @Test("a peer that left does not come back with an older advertisement")
    func departedPeer() {
        let result = admitted([.withdraw("node", at: 1_000), .advertise("a", at: 999), .advertise("a", at: 1_001)])
        #expect(result == [true, false, true])
    }

    @Test("the receipt clock can wrap")
    func wrappingClock() {
        let result = admitted([.advertise("a", at: .max), .withdraw("a", at: 5), .advertise("a", at: .max)])
        #expect(result == [true, true, false])
    }

    @Test("old changes are forgotten")
    func pruning() {
        var order = PresenceOrder(withdrawsBeforeChange: true, pruningThreshold: 2)
        for (id, time) in [("a", UInt32(0)), ("b", 1), ("c", 120_000)] {
            _ = order.admitAdvertisement(of: id, from: "node", receivedAtMS: time)
        }
        #expect(order.trackedObjectCount == 1)
    }
}
