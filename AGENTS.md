# AGENTS.md

## 项目定位

`commz` 是 Project-Z 的统一通信层，目标是提供类似 iceoryx2 / Zenoh / ROS 的单机与跨机 IPC/RPC/transport 能力，并在同一套 endpoint/topic/service 语义下支持本地 zero-copy、跨机传输和异构设备内存。

当前状态：本地 IPC MVP（shm arena + UDS + SCM_RIGHTS + loan/publish/take/release + lock-free ring + stale reclaim）已实现并有单元/多进程测试；本地 RPC 已具备 request/reply、server streaming、cancel、deadline、capability 与 raw/Cap'n Proto/FlatBuffers payload 校验，但尚未接入 cpz codegen/完整 RPC 状态机与跨机 transport；`commz.record` 已有 MCAP 录制/回放，`commz.discovery` 已有本地 registry + UDS broker（含 fd 传递）；`commz.transport` 已有基于 netz+zio 的 TCP、HTTP/2 (h2c)、HTTP/3 over QUIC 与 WebTransport datagram 有界帧适配器；`commz.device` 已有 DMA-BUF、CUDA alloc/copy/IPC、合成设备拓扑、NVML GPU 探测和动态 NCCL/NVSHMEM/GPUDirect adapter；QUIC/HTTP2/3/WebTransport 已具备有界帧适配器；生产 TLS trust policy、Zenoh wire protocol、ROS2 服务/action/自定义消息与 QoS 映射仍待完成；本地 Zenoh key-expression adapter 子集、build-time cpz/pbz/fbz schema codegen、RPC typed round trip、gRPC unary adapter、boltha Parquet 与 Arrow IPC marker payload 已实现。LZ4 帧压缩已接入 TCP/HTTP2/3/WebTransport，ROS2 ByteMultiArray bridge 已可选构建并通过测试。状态以 `src/status.zig` 与 `README.md` 为准，不得声称未实现模块已完成。

## 目标能力

- 本地 IPC：共享内存 arena、loan/publish/take/release、refcount/lease、lock-free ring、崩溃清理。
- 本地 RPC：request/reply、streaming、cancel、deadline、capability。
- 跨机传输：TCP/QUIC/HTTP2/3/WebTransport；可选 RDMA/DPDK。
- 序列化：Cap'n Proto/FlatBuffers 零拷贝；protobuf/gRPC 兼容；Arrow 大数据。
- 异构设备：DMA-BUF、CUDA IPC、NVSHMEM/NCCL/GPUDirect adapter；设备拓扑/内存域。
- QoS：reliability、history、durability、deadline、lifespan、liveliness。
- 发现：本地 registry、mDNS/SSDP、集中式 broker/gossip。
- 兼容层：ROS2（`r2z`）、Zenoh adapter、MCAP 录制。

## 边界与非目标

- 不实现媒体编解码/容器；使用 `meridian`。
- 不实现 HTTP/QUIC/TLS codec；使用 `netz`。
- 不实现 RTP/RTCP/ICE；使用 `horizon`。
- 不实现 P2P/VPN/代理/投屏；分别属于 `p2pz`/`vpnz`/`proxyz`/`castz`。
- 不重写 DDS/RTPS 全栈；ROS2 优先通过 `r2z` 桥接。
- 不一开始实现完整 Zenoh 协议；先做 adapter/子集。
- 不自己实现 NVLink/NVSHMEM/NCCL 驱动；只做厂商 API adapter。
- 不把 DPDK/RDMA 作为核心依赖；它们是可选后端。
- 不承诺跨机通用 zero-copy；除 RDMA 外都要序列化/传输。

## 依赖方向

```text
commz -> zio       (事件循环/io_uring/协程/超时；sendmsg/recvmsg + fd passing)
      -> netz      (TCP/QUIC/HTTP2/3/WebTransport/gRPC/TLS)
      -> weft      (可选，HTTP 应用层/RPC endpoint)
      -> cpz       (Cap'n Proto 零拷贝/schema/RPC 状态机基础)
      -> fbz       (FlatBuffers 零拷贝 payload)
      -> pbz       (protobuf/gRPC 兼容)
      -> boltha    (Arrow/Parquet 大数据)
      -> zkv       (cache/registry；参考共享映射模式)
      -> r2z       (ROS2 RMW bridge/loaned messages)
      -> mcap      (录制/回放/诊断)
      -> vail      (TLS/AEAD)
      -> vort      (压缩)
      -> timez     (deadline/时间源)
      -> forge     (DeviceTopology/NVLink/XGMI/CXL 模型)
```

不得反向依赖。`netz`/`zio`/`r2z` 不拥有 `commz` 的 IPC/RPC 语义。

## 规划模块

```text
src/
  core/        participant, endpoint, topic, service, action, qos, types
  shm/         memfd/shm_open, mmap arena, block allocator, ring, loan, refcount
  ipc/         unix domain socket, SCM_RIGHTS, eventfd/io_uring wakeup
  rpc/         schema, client, server, stream, call
  transport/   tcp, quic, http2, http3, webtransport, rdma(optional), dpdk(optional)
  device/      dma_buf, cuda_ipc, nvshmem(optional), nccl(optional), topology
  discovery/   registry, mdns, ssdp, gossip
  ros/         r2z RMW bridge, ROS-like topics/services/actions/QoS
  zenoh/       Zenoh protocol subset/bridge (optional)
  record/      mcap recording/diagnostics
  root.zig
```

## 单机 zero-copy 设计约束

- 控制面用 Unix domain socket；数据面用 `memfd`/`shm_open` + `mmap(MAP_SHARED)`。
- 跨进程 bootstrap 用 `SCM_RIGHTS` 传 fd；`zio` 已具备 `sendmsg/recvmsg` 和 fd passing 基础。
- 共享内存中只放 `segment_id + offset + length + generation`，禁止裸指针。
- 显式 ABI：固定布局、显式 padding/alignment、版本头、端序；不要依赖跨进程的 `auto` struct layout。
- loan/publish/take/release 语义；refcount/epoch/lease 防止 use-after-free。
- 有界队列；满时按 QoS block/drop/overwrite；热路径不分配。
- cache-line 对齐，避免 false sharing；可选 huge pages/NUMA/CPU affinity。
- 进程崩溃要能清理 stale segment；使用 lease/pidfd/`PR_SET_PDEATHSIG` 等机制。
- 所有 handle/offset/length 必须验证；共享内存是同机信任边界，不是安全边界。

## RPC 设计约束

- 优先 `cpz` Cap'n Proto 零拷贝 schema；`cpz` 已有 RPC 状态机基础，但完整 transport 仍需在 `commz.rpc` 补齐。
- 大 payload 走 shared memory loan，控制消息只传 handle；小消息可直接序列化。
- 兼容性路径用 `pbz` + `netz.grpc`；FlatBuffers 用 `fbz`。
- 支持 request/reply、streaming、cancel、deadline、capability；QoS 与 ROS-like 语义解耦。

## 异构设备与特殊硬件

- 统一抽象 `MemoryDomain` + `MemoryHandle`：host/shm/device/remote；host_ptr/shm_offset/dma_buf_fd/cuda_ipc_handle/nvshmem_ptr/rdma_mr。
- DMA-BUF：Linux 设备缓冲区共享，fd passing + mmap；`udmabuf`/dma-buf heaps/`vfio`/`iommufd` 可选。
- CUDA IPC：`cudaIpcGetMemHandle`/`cudaIpcOpenMemHandle`，同机多进程 GPU 内存；底层可能走 NVLink/P2P。
- NVSHMEM/NCCL/GPUDirect RDMA：厂商库 adapter，不作为核心依赖。
- NVLink/NVSwitch 是物理互连，不是用户态协议；不要自己实现 NVLink 协议/驱动，使用 CUDA IPC/NVSHMEM/NCCL/GPUDirect。
- `forge/src/runtime/topology.zig` 已有 `nvlink`/`xgmi`/`cxl` 的 `DeviceLinkKind`，可复用为规划模型，但它不拥有 transfer API。
- `horizon/src/webrtc/desktop_capture/pipewire_dmabuf.zig` 可作为 DMA-BUF 导入的参考，但不是通用 IPC 实现。
- DPDK：用户态 poll-mode NIC、huge pages、专用核；只作为跨机高吞吐可选后端。
- RDMA：InfiniBand/RoCE，远程零拷贝；只作为可选后端，依赖硬件/OFED。

## 与相邻库的关系

- `zio`：事件循环、io_uring、`sendmsg/recvmsg`、fd passing；`commz` 不重写 runtime。
- `netz`：跨机 transport 和 HTTP/2 over Unix socket；`commz` 不重写 HTTP/QUIC/TLS。
- `cpz`/`fbz`/`pbz`/`boltha`：序列化/RPC/数据帧；`commz` 不重写 wire format。
- `zkv`：共享映射/reader registry 参考；不是通用 shm allocator。
- `r2z`：ROS2 互操作；`commz.ros` 用它桥接，不重写 DDS。
- `mcap`：录制/回放；`commz.record` 用它。
- `vail`/`vort`/`timez`：TLS/压缩/时间源。
- `horizon`/`meridian`：媒体传输/媒体处理；`commz` 不作为媒体库。

## 里程碑

1. `commz.ipc` MVP：shm arena + UDS + fd passing + loan/publish/take/release + lock-free ring。
2. `commz.rpc`：Cap'n Proto/FlatBuffers schema + request/reply/streaming/cancel/deadline。
3. `commz.transport`：`netz` QUIC/HTTP2/3/WebTransport + `vail` TLS + `vort` 压缩。
4. `commz.qos`/`discovery`：QoS、registry、mDNS/SSDP、broker。
5. `commz.device`：DMA-BUF、CUDA IPC；可选 NVSHMEM/NCCL/GPUDirect。
6. `commz.ros`/`commz.zenoh`/`commz.record`：ROS2 bridge、Zenoh adapter、MCAP 录制。
7. 可选 `commz.rdma`/`commz.dpdk`。

## 验证策略

- 单元测试贴近实现；多进程/多机集成测试放 `test/`。
- 先跑最小单测和模块测试；共享内存/ABI/协议改动再跑多进程和崩溃测试。
- 所有 wire parser、handle、offset、QoS 输入必须有界、可 fuzz。
- 必须测试：use-after-free、stale segment、进程崩溃、fd 泄漏、重复 fd、恶意 handle、队列溢出、断线重连、权限不足。
- 性能指标：1B/64B/4KB/1MB payload 的 p50/p99/p999 延迟、吞吐、CPU、内存、分配次数。
- 与 iceoryx2/Zenoh/ROS2 做同形状对比（如果本地有 checkout）；不要先宣称领先。

## Zig 约定

- 使用 Zig 0.16.x 语义和标准库 API。
- `zig fmt .`；显式 allocator/ownership；热路径避免不必要分配。
- 共享内存 ABI、序列化 schema、transport backend、device adapter 分层，便于独立测试。
- 平台相关代码放 adapter 层；核心协议/内存模型保持可测试。

## 当前待办

- 在 `commz.rpc` 中接入 `cpz` 生成 schema、完整 `cpz.rpc` wire event 解码、capability 生命周期/pipelining 与更完整的 cancel/streaming 测试。
- 补齐 IPC 的 eventfd/zio wakeup、lease 协调与并发/崩溃压力测试。
- 接入 `netz` QUIC/HTTP2/3/WebTransport + `vail` TLS + `vort` 压缩。
- 补齐 automatic liveliness 定时器、deadline 回调与 gossip/durable registry。
- CUDA 跨进程 open 需独立进程启动；NVSHMEM/NCCL/GPUDirect、ROS2 `r2z`、Zenoh、RDMA/DPDK 后续评估。
