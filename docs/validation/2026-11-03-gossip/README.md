# commz gossip validation — 2026-11-03

## Scope

This evidence covers the gossip portion of milestone 4:

- bounded binary gossip message encoding/decoding
- metadata entry merge by name (upsert)
- UDP broadcast/poll service
- convergence between two nodes

It does **not** cover durable persistence, authentication, or descriptor transfer.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 95/95 tests passed
+- run test commz-unit-tests 85 pass (85 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A two-entry gossip message round-trips through encode/decode and merges into a
  target node with the expected segment ids.
- Bad magic, truncated headers and oversized entry counts are rejected.
- Two UDP services on loopback converge: `from-a` and `from-b` propagate to the
  peer and remain stable on the reverse broadcast.

## Known limits

- Gossip carries metadata only; no segment descriptors/fds.
- No durable registry, authentication, or conflict resolution beyond
  last-writer-wins upsert.
