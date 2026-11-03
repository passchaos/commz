# commz frame compression validation — 2026-11-03

## Scope

This evidence covers the compression portion of milestone 3:

- `vort` LZ4 frame compression for commz frame payloads
- opt-in threshold (>=256 bytes) and only-smaller-than-original policy
- compressed flag in `FrameHeader`
- TCP and HTTP/2/HTTP/3/WebTransport frame round trips
- decompression bounds

It does **not** cover TLS, RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 100/100 tests passed
+- run test commz-unit-tests 90 pass (90 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A repetitive payload compresses smaller and round-trips byte-identically.
- Payloads below the threshold are not compressed.
- A TCP loopback frame carrying a repetitive ~5.7 KiB payload round-trips
  byte-identically with `payload_len` restored and the compressed flag cleared.
- An HTTP/2 body carrying a repetitive 4.8 KiB payload is smaller than the
  header + original payload, decodes back to the exact bytes, clears the
  compressed flag, and restores `payload_len` to the logical length.
- Decompression output is bounded by `max_frame_bytes`.

## Known limits

- Compression is applied per frame on TCP/HTTP2/HTTP3/WebTransport.
- No per-frame codec negotiation or dictionary training.
- No TLS or RDMA/DPDK integration.
