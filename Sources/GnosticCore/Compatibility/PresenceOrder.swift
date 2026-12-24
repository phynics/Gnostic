// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// One change of a peer's advertised objects.
enum PresenceEvent: Sendable {
    case advertised(AdvertiseEventSnapshot)
    case withdrawn(DeadvertiseEventSnapshot)
}

/// Puts the advertisements and withdrawals of an object back in order.
///
/// Axoloty delivers the two event families through separate streams, so a
/// withdrawal can reach Gnostic after the advertisement that followed it. A
/// peer on Zenoh withdraws an object before each change, and the late
/// withdrawal would then remove the changed object for good.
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
        let receivedAtMS: UInt32
        let isAdvertisement: Bool
    }

    /// An event waits in a stream for much less than this time.
    static let retentionMS: Int32 = 60_000

    private let withdrawsBeforeChange: Bool
    private let pruningThreshold: Int
    private var newest: [Key: Change] = [:]

    /// - Parameter withdrawsBeforeChange: Whether peers withdraw an object
    ///   before each change of it, as they do on Zenoh.
    init(withdrawsBeforeChange: Bool, pruningThreshold: Int = 1_024) {
        self.withdrawsBeforeChange = withdrawsBeforeChange
        self.pruningThreshold = pruningThreshold
    }

    var trackedObjectCount: Int { newest.count }

    /// Returns `false` when a later change of the object was already seen.
    mutating func admitAdvertisement(of objectID: String, from sourceID: String?, receivedAtMS: UInt32) -> Bool {
        // A peer that leaves withdraws its own identity, and all its objects with it.
        if let sourceID, let last = newest[Key(sourceID: sourceID, objectID: sourceID)], !last.isAdvertisement,
           Self.elapsed(from: last.receivedAtMS, to: receivedAtMS) < 0 { return false }
        return admit(Change(receivedAtMS: receivedAtMS, isAdvertisement: true), objectID, sourceID)
    }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// A withdrawal and an advertisement can have the same receipt time. The
    /// advertisement is the later one if peers withdraw before each change.
    /// Otherwise a peer withdraws only to remove, so the withdrawal is.
    mutating func admitWithdrawal(of objectID: String, from sourceID: String?, receivedAtMS: UInt32) -> Bool {
        admit(Change(receivedAtMS: receivedAtMS, isAdvertisement: false), objectID, sourceID)
    }

    private mutating func admit(_ change: Change, _ objectID: String, _ sourceID: String?) -> Bool {
        let key = Key(sourceID: sourceID, objectID: objectID)
        if let last = newest[key] {
            let age = Self.elapsed(from: last.receivedAtMS, to: change.receivedAtMS)
            let isEarlierHalf = last.isAdvertisement != change.isAdvertisement && change.isAdvertisement != withdrawsBeforeChange
            if age < 0 || (age == 0 && isEarlierHalf) { return false }
        }
        newest[key] = change
        if newest.count > pruningThreshold {
            newest = newest.filter { Self.elapsed(from: $0.value.receivedAtMS, to: change.receivedAtMS) < Self.retentionMS }
        }
        return true
    }

    /// The receipt clock is a wrapping 32-bit millisecond count.
    private static func elapsed(from start: UInt32, to end: UInt32) -> Int32 {
        Int32(bitPattern: end &- start)
    }
}
