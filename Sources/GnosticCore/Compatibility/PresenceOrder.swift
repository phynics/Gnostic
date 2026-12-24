// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// One change of a peer's advertised objects.
enum PresenceEvent: Sendable {
    case advertised(AdvertiseEventSnapshot)
    /// The peer took its objects back. It may still be online.
    case withdrawn(DeadvertiseEventSnapshot)
    /// The peer stopped renewing the leases of its objects.
    case expired(DeadvertiseEventSnapshot)
}

/// Puts the advertisements and withdrawals of an object back in order.
///
/// Axoloty delivers the two event families and the expired leases through
/// separate streams. An expiry counts as a withdrawal here. A
/// withdrawal can reach Gnostic after the advertisement that followed it. A
/// peer withdraws an object before each change, and the late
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

    /// Longer than an advertisement waits in a queue, and shorter than a lease.
    /// Peers refresh a lease of 45 s every 10 s.
    static let expiryMarginMS: UInt32 = 10_000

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
    mutating func admitAdvertisement(of objectID: String, from sourceID: String?, receivedAtMS: UInt32) -> Bool {
        // A peer that leaves withdraws its own identity, and all its objects with it.
        if let sourceID, let last = newest[Key(sourceID: sourceID, objectID: sourceID)], !last.isAdvertisement,
           Self.isEarlier(Self.elapsed(from: last.receivedAtMS, to: receivedAtMS)) { return false }
        return admit(Change(receivedAtMS: receivedAtMS, isAdvertisement: true), objectID, sourceID)
    }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// A withdrawal and an advertisement can have the same receipt time. The
    /// advertisement is the later one, because peers withdraw an object before
    /// each change of it, and wait a moment before they remove one for good.
    mutating func admitWithdrawal(of objectID: String, from sourceID: String?, receivedAtMS: UInt32) -> Bool {
        admit(Change(receivedAtMS: receivedAtMS, isAdvertisement: false), objectID, sourceID)
    }

    /// Returns `false` when a later change of the object was already seen.
    ///
    /// Axoloty takes the expiry time when it looks at the leases, but the
    /// receipt time of an advertisement before that advertisement waits in a
    /// queue. An advertisement from just before the expiry is therefore a new
    /// one: an advertisement of the lease that ran out is a lease time old.
    mutating func admitExpiry(of objectID: String, from sourceID: String?, expiredAtMS: UInt32) -> Bool {
        admitWithdrawal(of: objectID, from: sourceID, receivedAtMS: expiredAtMS &- Self.expiryMarginMS)
    }

    private mutating func admit(_ change: Change, _ objectID: String, _ sourceID: String?) -> Bool {
        let key = Key(sourceID: sourceID, objectID: objectID)
        if let last = newest[key] {
            let age = Self.elapsed(from: last.receivedAtMS, to: change.receivedAtMS)
            let isEarlierHalf = last.isAdvertisement && !change.isAdvertisement
            if Self.isEarlier(age) || (age == 0 && isEarlierHalf) { return false }
        }
        newest[key] = change
        if newest.count > pruningThreshold {
            newest = newest.filter { Self.elapsed(from: $0.value.receivedAtMS, to: change.receivedAtMS) < Self.retentionMS }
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
