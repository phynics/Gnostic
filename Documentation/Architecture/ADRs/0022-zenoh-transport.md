# ADR 0022 — Zenoh transport

## Status

Accepted. Proposed in [#763](https://github.com/phynics/Gnostic/issues/763) as an
opt-in transport. The owner made Zenoh the default transport in
[#843](https://github.com/phynics/Gnostic/issues/843) (D54 to D58 on
[#551](https://github.com/phynics/Gnostic/issues/551)).

The default of new configurations stays MQTT until Gnostic pins an Axoloty
release that fixes [axoloty#1255](https://github.com/phynics/axoloty/issues/1255).
Axoloty 1.3.0 loses Zenoh messages in a burst. Then
`GnosticTransport.preferred` changes to Zenoh.

## Decision

Gnostic Nodes and consumers choose one Axoloty transport for a session.
Router-assisted Zenoh with the `axoloty/1` CBOR profile is the default when the
condition in Status is met. MQTT with the `coaty/3` JSON profile stays supported. Node manifests select the carrier with
`broker.transport` and use the existing host, port, and namespace fields.
A manifest without `broker.transport` keeps MQTT, so an existing file does not
change its meaning. New manifests name the transport.
A Zenoh endpoint uses TCP. The MQTT credential fields apply to MQTT only, and a
manifest that sets them for Zenoh is not valid.

The SwiftPM `Zenoh` trait links the native Zenoh C library. It is on by default
on Linux. On macOS it is on when `pkg-config` finds the library. A build without
the trait has no Zenoh adapter, uses MQTT as its default, and refuses a Zenoh
manifest. `GnosticConsumerSession` has no default transport: a client program
names the one that its Nodes use.

Both transports carry the same payload limits. A Turn request, a replay request
and a Turn result can have up to 524,288 encoded bytes, and a replay page can hold
65,536 bytes of updates. All other values keep the
2,048-byte limit. All participants of a namespace must run the same Gnostic
version, because an older participant refuses the larger frames.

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
defers publication while the shared Axoloty presence table is full. The table
has 64 slots. Runtime instances and Workspaces get their slots before Timelines,
because no Turn runs without them. A Timeline
still has one owner, and its journal remains the authority for Turn replay.
Runtime processes still connect over ACP stdio.
[ADR 0021](0021-gnostic-v0-5-architecture-reconciliation.md) governs these
boundaries.

An Axoloty runtime that ends by itself cannot start again. The compatibility
layer then replaces it with a new one and keeps the identity, handlers and
projections.

## Alternatives

A bridge between MQTT and Zenoh would need a cross-profile routing and
presence contract. This change uses same-transport discovery and routing.

MQTT as the default would keep the native library out of the default Linux
build. The owner rejected it: the main transport must be the one that the
release tests and the soak run use.

Zenoh in every macOS build would make each contributor install the native
library. There is no packaged library for macOS in this repository.

A larger limit for every value would let one participant fill the 128 MiB that
Axoloty retains for each direction. Only Turn text needs the larger frames.

## Consequences

- A default Linux build needs `zenohc` 1.10.0. `Scripts/install-zenoh.sh`
  installs the pinned release, and the development image contains it.
  `swift build --disable-default-traits` builds without it.
- Zenoh has no credentials in Gnostic. The router must be reachable only for
  trusted participants.
- Axoloty still labels its Zenoh adapter as experimental.
- A Node advertises at most 32 objects on Zenoh. Axoloty keeps one of its 64
  outbound frames for each of them, and a reply that finds no free frame is
  lost. Leases of all participants also share one table with 64 slots.

## Verification

`make zenoh-smoke` runs the Zenoh suite against a real router. The burst, two-Node,
prompt size, history and Project suites also support Zenoh. Select them with
`FILTER`. They join the default filter with the Axoloty release that fixes
axoloty#1255, because they lose messages with 1.3.0. `make verify` and
`make two-node-smoke` run these suites on MQTT. The checks cover discovery, directed calls, channel
payloads, updated projections, lease expiry, router recovery, message bursts,
and durable Timeline replay. The formal soak and the T4 acceptance run use Zenoh. Run
the two-Node VM test against the actual OCI image and the managed loopback
router before a change to the NixOS module.
