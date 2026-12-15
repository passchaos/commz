# commz documentation

- [Architecture](architecture.md): layers, data plane, control plane, RPC,
  discovery, platforms and structural debt.
- [Middleware topics](middleware.md) covers roles, loans, network scope and QoS.
- [Validation index](validation/README.md): dated mainline evidence and
  deferred/archived validation documents.
- [Project README](../README.md): scope, status, design overview, validation
  and performance.
- [Benchmark README](../bench/README.md): benchmark options, methodology and
  raw results.

## Verification commands

| Command | Coverage |
| --- | --- |
| `tools/checkout-deps.sh` | Pin the Zig sibling checkouts from the dependency manifest. |
| `tools/verify.sh quick` | Format, root tests, package tests, DDS recovery and batch tests, ReleaseFast crypto linking, and benchmark runner tests. |
| `tools/verify.sh dds` | DDS ReleaseFast unit and integration suites. |
| `tools/verify.sh interop` | Cross-vendor DDS checks on a host with the test SDKs installed. |
| `tools/verify.sh hardware` | Device suite with the host's DMA-BUF, CUDA and NVML drivers. Inspect skips when qualifying hardware. |

Use `tools/checkout-deps.sh iceoryx2` or `tools/checkout-deps.sh rustdds`
for one benchmark dependency, or `tools/checkout-deps.sh bench` for both.
Set `COMMZ_RUSTDDS_URL` to the repository containing the pinned RustDDS revision
when creating that checkout. Cargo lockfiles capture registry dependencies, and
the dependency manifest captures path dependencies.
