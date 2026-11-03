# commz TLS transport validation — 2026-11-03

## Scope

This evidence covers the TLS portion of milestone 3:

- `netz` TLS 1.2/1.3 server/client streams backed by `vail`
- deterministic localhost test identity from `netz.tls.testing`
- pinned P-256 public-key verification on the client
- commz frame send/receive with LZ4 compression over TLS
- loopback round trip

It also covers PEM certificate/key files (`Server.createFromFiles`) and CA-bundle
verification with DNS hostname checks (`Client.connectWithCa`) using committed
test fixtures. It does **not** cover system WebPKI stores, ALPN selection,
OCSP/CRL policy, RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 117/117 tests passed
+- run test commz-unit-tests 102 pass (102 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A TLS server accepts a client connection with the test identity and pinned
  P-256 key.
- A CA-signed localhost server identity loaded from PEM files is verified by a
  client using a PEM CA bundle and `verify_host = true`.
- A ~5.7 KiB repetitive payload is compressed, sent over TLS, echoed, decoded
  back to the exact bytes, with `payload_len` restored and the compressed flag
  cleared.
- Hostile frame headers are rejected before payload handling.

## Known limits

- The deterministic test identity is localhost-only. File-backed identity and
  CA bundle paths are available, but system WebPKI/OCSP/CRL policy is not wired.
- No ALPN requirement, OCSP/CRL policy, or certificate rotation.
- No RDMA/DPDK.
