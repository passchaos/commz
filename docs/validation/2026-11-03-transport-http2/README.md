# commz HTTP/2 transport validation — 2026-11-03

## Scope

This evidence covers the HTTP/2 (h2c) portion of milestone 3:

- `netz` HTTP/2 runtime server/client construction
- commz frame body encoding/decoding over POST request/response bodies
- stream-id preservation on the server echo
- bounded body/frame validation

It does **not** cover TLS, QUIC, HTTP/3, WebTransport, compression, RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 88/88 tests passed
+- run test commz-unit-tests 78 pass (78 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A `netz` HTTP/2 server on `127.0.0.1:0` accepts one connection, reads a POST
  body containing a commz frame, and echoes it with the request stream id.
- The client sends `hello h2` with stream id 77 and receives the same payload.
- Truncated bodies and body-length mismatches are rejected.

## Known limits

- This is a request/response adapter, not a persistent HTTP/2 data stream.
- No TLS, ALPN, HTTP/3, WebTransport, compression or reconnect policy.
