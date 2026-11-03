# commz WebTransport validation — 2026-11-03

## Scope

This evidence covers the WebTransport datagram portion of milestone 3:

- `netz` WebTransport server/session construction
- commz frame encoding inside a WebTransport datagram
- session-id validation and peer-address retention
- bounded datagram payloads (4 KiB)

It does **not** cover certificate verification, TLS policy, compression, RDMA or
DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 91/91 tests passed
+- run test commz-unit-tests 81 pass (81 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A `netz` WebTransport server on `127.0.0.1:0` accepts a session, receives a
  datagram containing a commz frame, and echoes it to the same peer/session.
- The client sends `hello wt` with stream id 99 and receives the same payload.
- Datagram payloads over `max_payload_bytes` are rejected before sending.

## Known limits

- No certificate/WebPKI verification in the local adapter.
- Datagrams are capped at 4 KiB; large payloads should use IPC or a stream backend.
- No compression, reconnect policy, RDMA or DPDK.
