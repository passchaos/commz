# commz device topology validation — 2026-11-03

## Scope

This evidence covers the synthetic device-topology portion of milestone 5:

- device ids/names and memory-domain masks
- PCIe/NVLink/XGMI/CXL/network link kinds
- direct-link lookup and bounded path reachability
- duplicate device/link and unknown-endpoint rejection

It does **not** probe real hardware, query NVML/CUDA topology, or own transfer
APIs.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 113/113 tests passed
+- run test commz-unit-tests 98 pass (98 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
+- run test commz-rpc-arrow-tests 1 pass (1 total)
```

## What the tests prove

- A host + two GPUs topology with PCIe host links and an NVLink GPU-GPU link
  validates and exposes the expected direct link kinds.
- `hasPath` finds host -> GPU and GPU -> GPU paths.
- Memory-domain masks distinguish host/shm from device-only nodes.
- Duplicate devices, duplicate links, self-links and unknown endpoints are
  rejected.

## Known limits

- No hardware topology probe (NVML, CUDA, sysfs, forge adapter).
- Directed links only; no bandwidth-aware path selection.
- No transfer API ownership.
