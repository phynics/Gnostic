# ADR 0023 — Automatic discovery and entry Nodes

## Status

Accepted on 2026-12-24 by the owner
([D61](https://github.com/phynics/Gnostic/issues/551#issuecomment-8029721504)).
Not delivered. [#892](https://github.com/phynics/Gnostic/issues/892) owns the
delivery, and [phynics/axoloty#1281](https://github.com/phynics/axoloty/issues/1281)
owns the part in Axoloty.

[ADR 0022](0022-zenoh-transport.md) describes the released behavior until then:
each session is a client of one Zenoh router. This record adds other layouts to
it. It does not change the default transport, the payload limits or the wire
profile.

This lands before 1.0, and 0.5.0 does not wait for it
([D62](https://github.com/phynics/Gnostic/issues/551#issuecomment-8030131242)).
The owner has not decided if the new layout is the default in 1.0 or an option
next to the central router.

## Context

The owner chose Zenoh because it is distributed. The present layout does not use
that. All sessions connect to one `zenohd`, so the network stops when that
process stops, as it does with an MQTT broker.

## Decision

Nodes find each other automatically, and no single process is necessary for the
network. Gnostic builds this on Zenoh, through Axoloty. A participant joins in one
of these ways:

- **Local.** A Node finds others on its LAN by multicast and connects to them
  directly.
- **Entry.** An entry Node also accepts connections at a fixed address, and
  forwards traffic between the participants that it connects. This runs in the
  Node process, with no separate `zenohd`. Entry Nodes connect LANs to each other.
- **Outside.** A Node or client that others cannot reach connects to one or more
  entry Nodes. It joins as a Zenoh client, because a Zenoh session does not forward
  between two of its own peers.

A central router stays possible.

These rules apply:

1. **An entry Node has no authority.** It forwards messages. A Timeline keeps its
   one owning Node, and the journal of that Node stays the authority (ADR 0021).
2. **A started session can have no connections yet.** Gnostic does not report a
   missing Node or Runtime only because connections are still forming.
3. **Axoloty solves late connections.** It reports its links and announces again
   when a link appears. Gnostic tries again as a second defence. Neither uses a
   fixed delay at the start.
4. **A network without trust needs proof of identity.** An entry Node that is
   reachable from such a network requires encryption and a certificate from each
   participant. A certificate shows who may join. It does not limit what a member
   may do, which [#780](https://github.com/phynics/Gnostic/issues/780) owns.

Axoloty owns modes, links, presence and encryption, and stays free of Gnostic
types. Gnostic owns the configuration, the errors that a user sees, and the
deployment.

## Alternatives

- **Direct gRPC connections over a VPN.** Gnostic would have to write discovery and
  forwarding, and each user would need a VPN.
- **iroh.** It connects hosts through most firewalls, but has no Swift support on
  Linux. Gnostic would maintain Rust bindings.
- **libp2p.** It has discovery, relays and hole punching. Its Swift version is not
  ready.
- **NATS.** The official Swift client does not support Linux.
- **Two central routers.** This removes the single point of failure and adds no
  discovery.
- **A fixed delay at the start.** It makes each start slower and misses each later
  connection.

## Consequences

- At least one Node must be reachable when two LANs or an outside participant are
  involved. We found no NAT hole punching in Zenoh, so two unreachable
  participants always communicate through an entry Node. Reconsider iroh if that is
  not acceptable.
- The manifest and `GnosticConsumerSession` must describe more than one host and
  port.
- Axoloty adds liveliness, router mode and certificates, which its first Zenoh
  version excluded.
- The set of tested layouts grows. Each one needs its own evidence.
- The network layer changes after the 0.5.0 soak, so 1.0 needs another soak.
- The owner decides about the removal of MQTT after entry Nodes work.

## Verification

Short runs on one Mac showed that the layouts can work. #892 has the results and
their limits. Linux, real networks, and the loss of an entry Node are not tested.

This record is delivered when
[#896](https://github.com/phynics/Gnostic/issues/896) and
[phynics/axoloty#1286](https://github.com/phynics/axoloty/issues/1286) pass on two
real LANs with one outside client.
