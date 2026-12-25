// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// One change of a peer's advertised objects.
enum PresenceEvent: Sendable {
    case advertised(AdvertiseEventSnapshot)
    /// The peer took its objects back. It may still be online.
    case withdrawn(DeadvertiseEventSnapshot)
    /// The peer stopped renewing the leases of its objects.
    case expired(DeadvertiseEventSnapshot)
}

/// Puts the advertisements, withdrawals and expiries of an object back in order.
///
/// Axoloty delivers the two event families and the expired leases through
/// separate streams. A withdrawal can reach Gnostic after the advertisement that
/// followed it. A peer withdraws an object before each change, and the late
/// withdrawal would then remove the changed object for good.
///
/// Two events of a peer are in the order in which Axoloty received them. An
/// expiry is different: Axoloty makes it itself, and an advertisement that was
/// received before it can still wait in a queue. Axoloty forgets the object when
/// it reports the expiry. An advertisement that it delivers later therefore
/// tracks the object again, also when it was received earlier. If the peer is
/// gone after all, a second expiry follows. So the delivery time of an
/// advertisement decides, and no time limit has to be guessed.
struct PresenceOrder {
    private struct Key: Hashable {
        let sourceID: String?
        let objectID: String

        init(sourceID: String?, objectID: String) {
            self.sourceID = sourceID?.lowercased()
            self.objectID = objectID.lowercased()
        }
    }

    private struct Change {
        enum Kind {
            case advertisement(deliveredAtMS: UInt32)
            case withdrawal
            case expiry
        }

        /// The receipt time of a peer's event, or the time of the expiry.
        let atMS: UInt32
        let kind: Kind

        /// Whether `last` is the newer state, although this change arrived later.
        func isOutdated(by last: Change) -> Bool {
            switch (last.kind, kind) {
            case let (.advertisement(deliveredAtMS), .expiry):
                let age = PresenceOrder.elapsed(from: deliveredAtMS, to: atMS)
                return age == 0 || PresenceOrder.isEarlier(age)
            case let (.expiry, .advertisement(deliveredAtMS)):
                return PresenceOrder.isEarlier(PresenceOrder.elapsed(from: last.atMS, to: deliveredAtMS))
            case (.advertisement, .withdrawal):
                let age = PresenceOrder.elapsed(from: last.atMS, to: atMS)
                return age == 0 || PresenceOrder.isEarlier(age)
            default:
                return PresenceOrder.isEarlier(PresenceOrder.elapsed(from: last.atMS, to: atMS))
            }
        }
    }

    /// An event waits in a stream for much less than this time.
    static let retentionMS: Int32 = 60_000

    /// An event is late by seconds at most. A larger negative age means that the
    /// clock went through half its range since the last change, after 24.9 days.
    private static let latestArrivalMS: Int32 = 600_000

    private let pruningThreshold: Int
    private var newest: [Key: Change] = [:]

    init(pruningThreshold: Int = 1_024) {
        self.pruningThreshold = pruningThreshold
    }

    var trackedObjectCount: Int { newest.count }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// - Parameters:
    ///   - receivedAtMS: When Axoloty received the advertisement.
    ///   - deliveredAtMS: When Axoloty delivered it, on the same clock.
    mutating func admitAdvertisement(
        of objectID: String, from sourceID: String?, receivedAtMS: UInt32, deliveredAtMS: UInt32
    ) -> Bool {
        let change = Change(atMS: receivedAtMS, kind: .advertisement(deliveredAtMS: deliveredAtMS))
        // A peer that leaves withdraws its own identity, and all its objects with it.
        if let sourceID, let last = newest[Key(sourceID: sourceID, objectID: sourceID)] {
            if case .advertisement = last.kind {} else if change.isOutdated(by: last) { return false }
        }
        return admit(change, objectID, sourceID)
    }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// A withdrawal and an advertisement can have the same receipt time. The
    /// advertisement is the later one, because peers withdraw an object before
    /// each change of it, and wait a moment before they remove one for good.
    mutating func admitWithdrawal(of objectID: String, from sourceID: String?, receivedAtMS: UInt32) -> Bool {
        admit(Change(atMS: receivedAtMS, kind: .withdrawal), objectID, sourceID)
    }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// An advertisement from shortly before the expiry does not keep the object.
    /// On Zenoh, a killed peer expires 2.5 seconds after its last sign of life,
    /// and Axoloty reports that only once.
    mutating func admitExpiry(of objectID: String, from sourceID: String?, expiredAtMS: UInt32) -> Bool {
        admit(Change(atMS: expiredAtMS, kind: .expiry), objectID, sourceID)
    }

    private mutating func admit(_ change: Change, _ objectID: String, _ sourceID: String?) -> Bool {
        let key = Key(sourceID: sourceID, objectID: objectID)
        if let last = newest[key], change.isOutdated(by: last) { return false }
        newest[key] = change
        if newest.count > pruningThreshold {
            newest = newest.filter { Self.elapsed(from: $0.value.atMS, to: change.atMS) < Self.retentionMS }
        }
        return true
    }

    private static func isEarlier(_ age: Int32) -> Bool {
        age < 0 && age > -latestArrivalMS
    }

    /// The receipt clock is a wrapping 32-bit millisecond count.
    private static func elapsed(from start: UInt32, to end: UInt32) -> Int32 {
        Int32(bitPattern: end &- start)
    }
}
