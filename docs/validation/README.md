# Validation index

Validation documents are dated evidence, not a second status table. The
authoritative implementation status is `src/status.zig`; the default test gate
is `zig build test`.

## Mainline evidence

| Date | Area | Document |
| --- | --- | --- |
| 2026-11-03 | IPC MVP | `2026-11-03-ipc-mvp/README.md` |
| 2026-11-03 | RPC MVP | `2026-11-03-rpc-mvp/README.md` |
| 2026-11-03 | RPC + cpz schema | `2026-11-03-rpc-cpz-schema/README.md` |
| 2026-11-03 | RPC + FlatBuffers | `2026-11-03-rpc-flatbuffers/README.md` |
| 2026-11-03 | Discovery broker | `2026-11-03-discovery-broker/README.md` |
| 2026-11-03 | Registry persistence | `2026-11-03-registry-persist/README.md` |
| 2026-11-03 | DMA-BUF | `2026-11-03-device-dmabuf/README.md` |
| 2026-11-03 | CUDA IPC | `2026-11-03-cuda-ipc/README.md` |
| 2026-11-03 | Device topology | `2026-11-03-device-topology/README.md` |
| 2026-11-03 | NVML | `2026-11-03-device-nvml/README.md` |
| 2026-11-07 | IPC performance (Linux) | `2026-11-07-ipc-performance/README.md` |
| 2026-11-15 | macOS vs iceoryx2 | `2026-11-15-macos-iceoryx2/README.md` |
| 2026-12-18 | UDS control plane | `2026-12-18-uds-control/README.md` |

## Deferred / archived evidence

These documents are retained for the deferred modules. They are not part of the
default build or test graph and must not be read as current mainline claims.

- `2026-11-03-transport-{tcp,tls,http2,http3,webtransport}/`
- `2026-11-03-rpc-{grpc,pbz-schema,parquet,arrow}/`
- `2026-11-03-{mdns-codec,ssdp,gossip}/`
- `2026-11-03-{ros-bridge,zenoh-adapter,record-mvp,frame-compression}/`
- `2026-11-03-device-vendor-adapters/`

## Adding validation

Record the date, host, toolchain/commit, exact commands, raw output and
caveats. Keep historical raw files unchanged; add a new dated directory for a
new run instead of editing old evidence.
