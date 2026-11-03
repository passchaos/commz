# commz device vendor adapters validation — 2026-11-03

## Scope

This evidence covers the vendor-adapter portion of milestone 5:

- dynamic NCCL loader (`libnccl.so.2`/`libnccl.so`) with version lookup
- dynamic NVSHMEM loader (`libnvshmem_host.so`/`libnvshmem.so`)
- missing-runtime reporting (`error.RuntimeNotFound`)
- GPUDirect model availability and network-link path check

It does **not** exercise real NCCL collectives, NVSHMEM symmetric allocation,
or GPUDirect RDMA transfers because the vendor libraries are not installed on
this host.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 116/116 tests passed
+- run test commz-unit-tests 101 pass (101 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
+- run test commz-rpc-arrow-tests 1 pass (1 total)
```

## What the tests prove

- NCCL/NVSHMEM adapters return `RuntimeNotFound` on this host instead of
  crashing, and would expose a version/session if the libraries were present.
- `gpudirect.canTransfer` accepts a topology path containing a network link and
  rejects the reverse direction when no such link exists.
- `gpudirect.memoryHandle` produces a `remote/rdma_mr` handle with the expected
  length.

## Known limits

- No real NCCL/NVSHMEM collective or symmetric-memory test.
- No real GPUDirect RDMA transfer; only the model and availability gate.
- `libibverbs`/vendor libraries are not installed on this host.
