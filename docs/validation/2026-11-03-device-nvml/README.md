# commz NVML GPU probe validation — 2026-11-03

## Scope

This evidence covers the hardware-probe portion of milestone 5:

- dynamic load of `libnvidia-ml.so.1`
- NVML init/shutdown and device count
- GPU name and PCI bus id probe
- absence handling via `error.RuntimeNotFound`

It does **not** query NVLink state, topology ancestors, memory domains, or
transfer APIs.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 118/118 tests passed
+- run test commz-unit-tests 103 pass (103 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
+- run test commz-rpc-arrow-tests 1 pass (1 total)
```

## What the test proves

- On this host, NVML initializes, reports at least one GPU, and returns a
  non-empty device name and PCI bus id.
- The adapter reports `RuntimeNotFound` instead of crashing when NVML is absent.

## Known limits

- No NVLink/topology-ancestor query or memory-domain probe.
- No automatic merge into `device.topology`; callers feed `GpuInfo` into the
  synthetic model.
- NVML is an optional runtime dependency.
