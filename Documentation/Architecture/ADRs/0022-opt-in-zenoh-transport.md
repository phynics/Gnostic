# ADR 0022 — Opt-in Zenoh transport

## Status

Proposed in [#763](https://github.com/phynics/Gnostic/issues/763).

## Decision

Gnostic Nodes and consumers choose one Axoloty transport for a session.
MQTT remains the default and uses the `coaty/3` JSON profile. A build with
the SwiftPM `Zenoh` trait can select router-assisted Zenoh with the
`axoloty/1` CBOR profile. Node manifests select the carrier with
`broker.transport` and use the existing host, port, and namespace fields.
A Zenoh endpoint uses TCP. The MQTT credential fields apply to MQTT.

The Gnostic compatibility layer owns profile-specific encoding and decoding
for discovery, projections, calls, and channels. Only UUID fields defined by
the Axoloty envelope use UUID tags. Gnostic application fields keep their
existing meanings and the byte budgets in `GnosticWirePayload`.

Axoloty owns Zenoh reconnect notifications and soft-state leases. A changed
projection withdraws its old lease before publishing the new value. The
Gnostic catalog consumes expiry through its existing provider and object
removal paths. A late consumer may receive a Resolve before a leased
Advertise. The catalog expires that provisional record if neither a leased
Advertise nor another Resolve arrives within the lease window. A Node
answers discovery from the projections with accepted Zenoh leases and
defers publication while the shared Axoloty presence table is full. A Timeline
still has one owner, and its journal remains the authority for Turn replay. Runtime processes still connect over ACP stdio.
[ADR 0021](0021-gnostic-v0-5-architecture-reconciliation.md) governs these
boundaries.

## Alternatives

A bridge between MQTT and Zenoh would need a cross-profile routing and
presence contract. This change uses same-transport discovery and routing.
Enabling Zenoh in all builds would add a native SDK dependency to the
default MQTT build. The optional trait narrows that dependency to builds
that need the adapter.

## Verification

Use an Axoloty 1.2.0 build and Zenoh 1.10.0 SDK and router. Check discovery,
directed calls, channel payloads, updated projections, lease expiry, router
recovery, and durable Timeline replay across the Node and client boundaries.
Run `make verify` and the two-Node MQTT smoke on the default trait set.
Run the two-Node VM test against the actual OCI image and the managed
loopback router before exposing the NixOS module option.
