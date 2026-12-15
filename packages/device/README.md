# device

Special hardware memory adapters built on `packages/ipc`:

- DMA-BUF allocation/import/export;
- CUDA allocation, copy and CUDA IPC handles across processes;
- synthetic device topology and local NVML probing.

NCCL, NVSHMEM and GPUDirect adapters are deferred and not exported.

```sh
zig build test
```

Use `supported(kind)` to check platform support for a handle type. Use
`probe(kind)` for allocation availability in the current process. DMA-BUF
descriptor import can work without access to `/dev/udmabuf` or
`/dev/dma_heap/system`. CUDA probing queries the device count without changing
the calling thread's selected device.

Run `tools/verify.sh hardware` from the repository root on a machine with the
device driver installed. The device suite reports CUDA IPC, DMA-BUF and NVML
results and skips unavailable hardware.
