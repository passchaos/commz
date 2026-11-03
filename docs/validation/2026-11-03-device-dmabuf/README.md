# commz DMA-BUF validation — 2026-11-03

## Scope

This evidence covers the DMA-BUF portion of milestone 5:

- wrapping a sealed memfd through `/dev/udmabuf`
- `/dev/dma_heap/system` allocation path
- `mmap(MAP_SHARED)` of a DMA-BUF descriptor
- `DMA_BUF_IOCTL_SYNC` bracketing
- transferring a DMA-BUF descriptor with `SCM_RIGHTS` into a forked child

It does **not** cover CUDA IPC, NVSHMEM/NCCL/GPUDirect, device topology, or
NVLink/XGMI/CXL transfer APIs.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 79/79 tests passed
+- run test commz-unit-tests 69 pass (69 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A sealed memfd containing `0x5A` is wrapped with `/dev/udmabuf`, mapped, synced
  and read through the DMA-BUF mapping.
- Non-page-aligned allocation requests are rejected.
- A DMA-BUF descriptor is sent over `SCM_RIGHTS` to a forked child; the child
  adopts it, maps it, and observes the same `0xA5` byte.
- `DmaBuf.handle()` produces a `device/dma_buf_fd` `MemoryHandle` with the
  correct length.
- `device.cuda_ipc` dynamically loads `libcudart`, allocates 4 KiB on device 0,
  writes/reads a pattern, and generates a non-zero 64-byte IPC handle.

On this host `/dev/udmabuf` is accessible to the `kvm` group; `/dev/dma_heap/system`
is root-only (0600), so the heap path returns `PermissionDenied` without root and
the tests skip if udmabuf is unavailable.

## Known limits

- The udmabuf path requires the source memfd to have `F_SEAL_SHRINK`.
- CUDA IPC handle opening is implemented but not covered by a cross-process test;
  CUDA contexts cannot be used across `fork`, so a separately launched process is
  required.
- No NVSHMEM/NCCL/GPUDirect adapters or topology-aware placement.
- No implicit synchronization with a GPU; callers must bracket CPU access and
  coordinate device work themselves.
