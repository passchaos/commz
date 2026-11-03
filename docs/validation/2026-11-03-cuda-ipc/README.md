# commz CUDA IPC adapter validation — 2026-11-03

## Scope

This evidence covers the CUDA portion of milestone 5:

- dynamic loading of `libcudart.so` (13/12/generic fallback)
- device selection and allocation
- host -> device and device -> host copies
- `cudaIpcGetMemHandle` generation
- `MemoryHandle` projection (`device/cuda_ipc_handle`)

It does **not** cover cross-process `cudaIpcOpenMemHandle`, NVSHMEM/NCCL/
GPUDirect, or topology-aware placement.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 95/95 tests passed
+- run test commz-unit-tests 85 pass (85 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- On the host RTX 4090 D, the adapter selects device 0, allocates 4 KiB, writes
  `DE AD BE EF`, reads it back, and generates a non-zero 64-byte IPC handle.
- `DeviceBuffer.memoryHandle()` reports a 4096-byte `device/cuda_ipc_handle`.
- Zero-size allocations are rejected.
- Tests skip if `libcudart` or device 0 is unavailable.

## Known limits

- `cudaIpcOpenMemHandle` is exercised across processes: the test spawns the
  `commz-cuda-ipc-child` helper with `execve`, passes the handle and expected
  pattern through the environment, and verifies the child reads `deadbeef`.
  CUDA contexts cannot survive `fork`, so `exec` is required.
- No NVSHMEM/NCCL/GPUDirect adapters or NVLink/XGMI/CXL topology model.
