# commz TCP transport validation — 2026-11-03

## Scope

This evidence covers the TCP portion of milestone 3:

- `netz` + `zio` TCP listener/client construction
- bounded commz frame header (magic/version/kind/stream id/length/sequence)
- frame send/receive with payload allocation bounds
- loopback server task + client echo round trip

It does **not** cover QUIC, HTTP/2, HTTP/3, WebTransport, TLS, compression,
RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 68/68 tests passed
+- run test commz-unit-tests 59 pass (59 total)
+- run test commz-integration-tests 9 pass (9 total)
```

## What the tests prove

- A `netz` TCP listener on `127.0.0.1:0` accepts a `netz.stream.connect.ip`
  client and echoes a 9-byte payload with the same stream id.
- Frame payloads over `max_frame_bytes` are rejected before allocation.
- Bad magic/version/kind headers are rejected.

## Known limits

- Only the TCP backend is available.
- Framing is commz-owned; no HTTP/QUIC/TLS integration yet.
- No reconnect, authentication, compression, or large-payload shared-memory
  handoff across machines.
