# commz HTTP/3 transport validation — 2026-11-03

## Scope

This evidence covers the HTTP/3 over QUIC portion of milestone 3:

- `netz` HTTP/3 handshake server/client construction
- commz frame body encoding/decoding over HTTP/3 POST request/response bodies
- stream-id preservation on the server echo
- generated connection ids and keys for the local adapter

It does **not** cover WebTransport, certificate verification, TLS policy,
compression, RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 89/89 tests passed
+- run test commz-unit-tests 79 pass (79 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A `netz` HTTP/3 handshake server on `127.0.0.1:0` accepts a QUIC session,
  receives a POST body containing a commz frame, and echoes it with the request
  stream id.
- The client sends `hello h3` with stream id 88 and receives the same payload.
- Connection ids, random values and X25519 secrets are generated per run.

## Known limits

- No certificate/WebPKI verification in the local adapter.
- Request/response only; no persistent QUIC streams or WebTransport datagrams.
- No compression, reconnect policy, RDMA or DPDK.
