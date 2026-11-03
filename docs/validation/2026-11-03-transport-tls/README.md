# commz TLS transport validation — 2026-11-03

## Scope

This evidence covers the TLS portion of milestone 3:

- `netz` TLS 1.2/1.3 server/client streams backed by `vail`
- deterministic localhost test identity from `netz.tls.testing`
- pinned P-256 public-key verification on the client
- commz frame send/receive with LZ4 compression over TLS
- loopback round trip

It does **not** cover production certificate provisioning, WebPKI trust policy,
ALPN selection, OCSP/CRL policy, RDMA or DPDK.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 102/102 tests passed
+- run test commz-unit-tests 92 pass (92 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A TLS server accepts a client connection with the test identity and pinned
  P-256 key.
- A ~5.7 KiB repetitive payload is compressed, sent over TLS, echoed, decoded
  back to the exact bytes, with `payload_len` restored and the compressed flag
  cleared.
- Hostile frame headers are rejected before payload handling.

## Known limits

- The test identity is deterministic and localhost-only; production callers
  must supply their own `ServerIdentity` and `ClientVerifier`/trust policy.
- No ALPN requirement, OCSP/CRL policy, or certificate rotation.
- No RDMA/DPDK.
