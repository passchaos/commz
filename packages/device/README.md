# device

Special hardware memory adapters built on `packages/ipc`:

- DMA-BUF allocation/import/export;
- CUDA allocation, copy and CUDA IPC handles across processes;
- synthetic device topology and local NVML probing.

NCCL, NVSHMEM and GPUDirect adapters are deferred and not exported.

```sh
zig build test
```
