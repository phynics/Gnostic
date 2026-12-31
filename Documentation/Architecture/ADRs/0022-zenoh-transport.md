# ADR 0022 — Zenoh transport

## Status

Accepted. Proposed in [#763](https://github.com/phynics/Gnostic/issues/763) as an
opt-in transport. The owner made Zenoh the default transport in
[#843](https://github.com/phynics/Gnostic/issues/843) (D54 to D58 on
[#551](https://github.com/phynics/Gnostic/issues/551)).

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

**Original limits through 0.5.0-rc.1.** Both transports carry the same payload limits. A Turn request, a replay request
and a Turn result can have up to 524,288 encoded bytes, and a replay page can hold
65,536 bytes of updates. All other values keep the
2,048-byte limit. All participants of a namespace must run the same Gnostic
version, because an older participant refuses the larger frames.

**Amendment for 0.6.0, 2026-12-27**
([D76](https://github.com/phynics/Gnostic/issues/924#issuecomment-8103466143)
and [D77](https://github.com/phynics/Gnostic/issues/924#issuecomment-8107441364)).
On either transport, a pending permission with display detail can use up to
524,288 encoded bytes including the channel envelope. Without the detail,
the event must still fit 2,048 bytes. A 65,536-byte command plus its metadata
and escaping can exceed the ordinary replay page. If it does, that update
travels alone and the whole encoded reply must fit 524,288 bytes. The next
page continues after its sequence. All other pages keep the 65,536-byte
update budget. The exception adds no operation or new storage authority.
See [permission requests](../../Compatibility/0.6.0.md#permission-requests).

**Amendment for 0.6.0, 2026-12-31**
([#1007](https://github.com/phynics/Gnostic/issues/1007)). On either transport,
the answer to `me.atkn.gnostic.workspace.invoke` can use up to 524,288 encoded
bytes, so that a Workspace tool can return 65,536 bytes of text. Its request keeps
the 2,048-byte limit.

The Gnostic compatibility layer owns profile-specific encoding and decoding
for discovery, projections, calls, and channels. Only UUID fields defined by
the Axoloty envelope use UUID tags. Gnostic application fields keep their
existing meanings and the byte budgets in `GnosticWirePayload`.

Axoloty owns Zenoh reconnect notifications and soft-state leases. On both
transports a Node withdraws a changed projection before it publishes the new
value, because Axoloty refuses a second Advertise of the same object. The
Gnostic catalog consumes expiry through its existing provider and object
removal paths. A late consumer may receive a Resolve before a leased
Advertise. The catalog expires that provisional record if neither a leased
Advertise nor another Resolve arrives within the lease window. A Node
answers discovery from the projections with accepted Zenoh leases. A
participant on Zenoh tracks 256 objects of the namespace, and a new object of
its own takes the place of a peer's object when that table is full. A Timeline
still has one owner, and its journal remains the authority for Turn replay.
Runtime processes still connect over ACP stdio.
[ADR 0021](0021-gnostic-v0-5-architecture-reconciliation.md) governs these
boundaries.

### Only the newest Timelines are advertised

A Node advertises at most 32 objects on Zenoh and 63 on MQTT. Runtime instances
and Workspaces get their places before Timelines, because no Turn runs without
them. The other places go to the newest Timelines: the ones that changed last, or
that ran a Turn last. A Timeline on which a Turn runs keeps its place until the
Turn ends ([#861](https://github.com/phynics/Gnostic/issues/861)).

An advertisement is a hint and not the list of Timelines. A Timeline that is not
advertised still exists, and its Node serves it like any other. The Node returns
all its Timelines from `timeline.list` and answers `timeline.status` for each of
them. A client or Node that needs the owner of such a Timeline asks the visible
Nodes, and waits up to 3 seconds for all of them. It finds two owners only when both
answer in that time.

An Axoloty runtime that ends by itself cannot start again. The compatibility
layer then replaces it with a new one and keeps the identity, handlers and
projections. It does the same for a Zenoh session that lost messages because its
receive queue was full, and for one that does not recover within 10 seconds.

## Alternatives

A bridge between MQTT and Zenoh would need a cross-profile routing and
presence contract. This change uses same-transport discovery and routing.

MQTT as the default would keep the native library out of the default Linux
build. The owner rejected it: the main transport must be the one that the
release tests and the soak run use.

Zenoh in every macOS build would make each contributor install the native
library. There is no packaged library for macOS in this repository.

Advertising every Timeline would fill the table of 64 places that all
participants share in Axoloty 1.4: a Node with more Timelines than places could
then hide its own Runtime instance and those of other Nodes.

A larger limit for every value would let one participant fill the 128 MiB that
Axoloty retains for each direction. Only Turn text needs the larger frames.

## Consequences

- A default Linux build needs `zenohc` 1.10.2 (1.10.0 before 0.6.0, #928). `Scripts/install-zenoh.sh`
  installs the pinned release, and the development image contains it.
  `swift build --disable-default-traits` builds without it.
- Zenoh has no credentials in Gnostic. The router must be reachable only for
  trusted participants.
- Axoloty still labels its Zenoh adapter as experimental.
- A `deadvertise` of a Timeline does not mean that it is gone, and the catalog
  does not show every Timeline. A Workspace on another Node accepts calls only
  for a Timeline that is advertised, so a Turn waits up to 1 second for the
  advertisement of its Timeline.
- The limit of 32 objects on Zenoh had two reasons. Axoloty 1.4 kept one of its 64
  outbound frames for each of them, and leases of all participants shared one table
  with 64 slots. Both numbers are larger in Axoloty 1.6. The limit did not change
  with that version ([#915](https://github.com/phynics/Gnostic/issues/915)).

## Verification

`make zenoh-smoke` runs the Zenoh suite and the burst, two-Node, prompt size,
history and Project suites against a real router. `make verify` and
`make two-node-smoke` run the shared suites on MQTT. The checks cover discovery, directed calls, channel
payloads, updated projections, lease expiry, router recovery, message bursts,
and durable Timeline replay. The formal soak and the T4 acceptance run use Zenoh. Run
the two-Node VM test against the actual OCI image and the managed loopback
router before a change to the NixOS module.
