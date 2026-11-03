# commz mDNS codec/UDP validation — 2026-11-03

## Scope

This evidence covers the mDNS/DNS-SD codec portion of milestone 4:

- bounded announcement encoding (PTR/SRV/TXT/A)
- bounded query encoding
- parsing with compression-pointer loop protection
- UDP socket send/receive round trip on loopback

It does **not** cover a multicast responder/querier loop, conflict resolution,
SSDP, gossip, or a durable central registry.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 80/80 tests passed
+- run test commz-unit-tests 70 pass (70 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- An announcement for `commz-1._commz._tcp.local`, port 7000, `127.0.0.1`,
  TXT `topic=camera/front` round-trips through the parser.
- A query encodes `_commz._tcp.local` PTR with `qdcount = 1`.
- Truncated packets and a self-referential compression pointer are rejected.
- A UDP unicast announcement sent to a second loopback socket is received and
  parsed with the same instance and port.
- A multicast `Browser` query is answered by a `Responder`, and the announced
  instance/port are parsed by the browser.

## Known limits

- No mDNS cache, conflict resolution, or interface enumeration; the caller
  chooses the multicast interface address.
- The responder answers queries by re-announcing but does not implement the
  full mDNS state machine.
- Parser bounds are intentionally conservative; full DNS features (additional
  records, class/type filtering, OPT) are not implemented.
