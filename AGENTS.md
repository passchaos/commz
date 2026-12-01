# AGENTS.md

## 项目定位

`commz` 是 Project-Z 的**统一单机通信中间件**。通用能力拆到 `packages/` 下的独立包（单机 IPC、单机服务发现、特殊硬件内存、DDS、ROS 2）；根目录 `src/` 是最终的统一中间件，基于这些包提供可切换 backend 的通用 API。

当前范围明确收敛为：

- **`packages/ipc`**：shm arena + UDS + `SCM_RIGHTS` + loan/publish/take/release + lock-free ring + stale reclaim + QoS/types/service 描述符。
- **`packages/discovery`**：本地 registry、UDS broker（含 fd 传递）、TTL purge、元数据持久化、daemonless filesystem registry。
- **`packages/device`**：DMA-BUF、CUDA alloc/copy/IPC、合成设备拓扑、NVML 本地探测。
- **`packages/ddsz`**：DDS/RTPS 协议库；同机 user data 可走 `packages/ipc` 共享内存 fast path。
- **`packages/ros2-client`**：ROS 2 客户端与 `.msg/.srv/.action` → Zig 代码生成。
- **`src`**：统一 `Middleware`（local IPC / DDS / ROS 2 backend）、本地 participant、本地 RPC、状态表。

**当前不做跨机通信。** TCP/QUIC/HTTP2/3/WebTransport、gRPC、RDMA/DPDK、mDNS/SSDP/gossip、Zenoh/MCAP 适配均标记为 deferred：源码可以保留在仓库中，但不进入默认构建、默认导出和主线测试。DDS 与 ROS 2 是 `packages/` 下的一等包，由统一中间件显式依赖。状态以 `src/status.zig` 与 `README.md` 为准，不得声称 deferred 模块已完成。

## Monorepo 包

本仓库是 monorepo。通用能力在 `packages/` 下，各自保留 `build.zig`/`build.zig.zon`；根目录 `src/` 是统一中间件：

- `packages/ipc`：通用单机 IPC（共享内存、UDS、fd passing、wakeup/event、QoS/types/service 描述符）。
- `packages/discovery`：单机服务发现（registry、UDS broker、metadata persistence、filesystem registry）。
- `packages/device`：特殊硬件内存（DMA-BUF、CUDA IPC、topology、NVML）。
- `packages/ddsz`：DDS/RTPS 协议库与 checked benchmark；同机 user data 使用 `packages/ipc` fast path。
- `packages/ros2-client`：基于 ddsz 的 ROS 2 客户端（context/node/typed pub-sub、service、action、parameter、graph discovery、`/clock`），并提供 `ros2-msg-gen`。

`vail`/`vort` 不放入本 monorepo；ddsz 通过 `../../../vail` 引用 Project-Z 的同级 checkout，vail 自己的 `../vort` 再解析到同级 `vort`。包依赖：

```text
src/commz -> ipc, discovery, device, ddsz, ros2-client
discovery -> ipc
device -> ipc
ddsz -> ipc, discovery, vail -> vort
ros2-client -> ddsz
```

包内验证：

```sh
cd packages/ipc && zig build test
cd packages/discovery && zig build test
cd packages/device && zig build test
cd packages/ddsz && zig build test -Doptimize=ReleaseFast
cd packages/ros2-client && zig build test
```

根目录 `zig build test` 只跑统一中间件、`src/local` 和 `src/rpc`；各 package 的测试由上面的命令独立执行。

## 目标能力

- 本地 IPC：共享内存 arena、loan/publish/take/release、refcount/lease、lock-free ring、崩溃清理。
- 最小本地 RPC：request/reply、deadline/timeout、payload 结构校验。
- 本地发现：registry、UDS broker、fd 传递、TTL/心跳清理、元数据持久化。
- 设备内存：DMA-BUF、CUDA IPC、设备拓扑模型、NVML 探测。
- QoS：reliability、history、durability、deadline、lifespan、liveliness。

## 边界与非目标

以下能力当前**不属于主线**，不要为其增加新的运行时依赖或跨机语义：

- 跨机 transport：TCP/QUIC/HTTP2/3/WebTransport、RDMA、DPDK。
- 跨机 RPC：gRPC、protobuf/Parquet/Arrow RPC codec、streaming/cancel/capability/pipelining。
- 网络发现：mDNS、SSDP、UDP gossip。
- 兼容层：旧 `r2z` bridge、Zenoh wire protocol、MCAP 录制。
- 多机设备通信：NCCL、NVSHMEM、GPUDirect RDMA（保留 adapter 源码，默认不构建）。
- 媒体编解码/容器、HTTP/QUIC/TLS codec、RTP/RTCP/ICE；DDS/RTPS 由 `packages/ddsz` 提供，ROS 2 由 `packages/ros2-client` 提供，不在 `src/` 内重复实现。
- 不承诺跨机 zero-copy；本阶段只处理同机共享内存与本地设备内存。

上述 deferred 代码可以保留，但必须满足：

- 不出现在 `src/root.zig` 的默认导出中；
- 不进入 `src/tests.zig` 的默认单测聚合；
- 不进入 `zig build test` 的默认测试图；
- 在 `src/status.zig` 中标记为 `deferred`。

## 依赖方向

统一中间件依赖：

```text
src/commz -> packages/ipc, packages/discovery, packages/device
          -> packages/ddsz (-> ipc, discovery, vail, vort)
          -> packages/ros2-client (-> ddsz)
          -> cpz (Cap'n Proto payload 校验)
```

FlatBuffers (`fbz`) 校验当前 deferred；`zio`、`netz`、`pbz`、`boltha`、`mcap`、`r2z` 同样不进入主线依赖集；重新启用对应模块时再恢复。

不得反向依赖：任何相邻库都不应依赖 `commz` 的 IPC/RPC 语义。

## 规划模块

```text
packages/
  ipc/            abi, platform, core/{qos,types,endpoint,service}
                  shm/{segment,allocator,ring,topic}
                  ipc/{control,wakeup,event,waitword}
  discovery/      registry, broker, persist, fs_registry
  device/         dmabuf, cuda_ipc, topology, nvml
  ddsz/           DDS/RTPS + local_bus (packages/ipc fast path)
  ros2-client/    ROS 2 client + ros2-msg-gen
src/
  middleware.zig  unified backend-selecting facade
  local/          local participant
  rpc/            local request/reply
  status.zig
  deferred/       transport, ros, zenoh, record
```

以下目录保留但默认不构建：`src/deferred/transport/`、`src/deferred/ros/`、`src/deferred/zenoh/`、`src/deferred/record/`。

## 单机 zero-copy 设计约束

- 控制面用 Unix domain socket；数据面用 `memfd`/`shm_open` + `mmap(MAP_SHARED)`。
- 跨进程 bootstrap 用 `SCM_RIGHTS` 传 fd。
- 共享内存中只放 `segment_id + offset + length + generation`，禁止裸指针。
- 显式 ABI：固定布局、显式 padding/alignment、版本头、端序；不要依赖跨进程的 `auto` struct layout。
- loan/publish/take/release 语义；refcount/epoch/lease 防止 use-after-free。
- 有界队列；满时按 QoS block/drop/overwrite；热路径不分配。
- cache-line 对齐，避免 false sharing；可选 huge pages/NUMA/CPU affinity。
- 进程崩溃要能清理 stale segment；使用 lease/pidfd/`PR_SET_PDEATHSIG` 等机制。
- 所有 handle/offset/length 必须验证；共享内存是同机信任边界，不是安全边界。

## RPC 设计约束

- 只做本地 request/reply，不引入跨机 transport。
- 大 payload 走 shared memory loan，控制消息只传 handle/header。
- payload 校验支持 `raw`、Cap'n Proto（`cpz`）；FlatBuffers（`fbz`）当前 deferred。
- deadline 用绝对时间或调用超时表达；过期请求在 server 侧拒绝，client 返回 `DeadlineExceeded`。
- 不实现 streaming、cancel、capability、pipelining；这些能力保留在 deferred 设计中。
- RPC 语义与 QoS 解耦；service/topic 复用本地 IPC。

## 异构设备与特殊硬件

- 统一抽象 `MemoryDomain` + `MemoryHandle`：host/shm/device/remote；host_ptr/shm_offset/dma_buf_fd/cuda_ipc_handle。
- DMA-BUF：Linux 设备缓冲区共享，fd passing + mmap。
- CUDA IPC：`cudaIpcGetMemHandle`/`cudaIpcOpenMemHandle`，同机多进程 GPU 内存。
- `forge` 的 `DeviceLinkKind` 可复用为拓扑规划模型，但 `commz` 不拥有 transfer API。
- NCCL/NVSHMEM/GPUDirect 属于多机/多卡通信，deferred；不要作为核心依赖。
- NVLink/NVSwitch 是物理互连，不自己实现协议/驱动。

## 与相邻库的关系

- `cpz`：主线 payload 校验；`fbz` deferred。
- `zio`：deferred；当前 IPC 使用 futex wakeup，不依赖事件循环。
- `vail`/`vort`：不在 monorepo 内；ddsz 通过外部同级路径依赖它们，commz 主线不依赖。
- `netz`/`pbz`/`boltha`/`mcap`/`r2z`：deferred，仅在重新启用 transport/RPC codec/record/ROS 时恢复。
- `zkv`、`timez`、`forge`：按需参考，不进入主线依赖。

## 里程碑

1. `commz.ipc` MVP：shm arena + UDS + fd passing + loan/publish/take/release + lock-free ring。
2. `commz.rpc`：最小本地 request/reply + deadline + raw/capnp payload 校验。
3. `commz.discovery`：本地 registry + UDS broker + TTL purge + 元数据快照。
4. `commz.device`：DMA-BUF、CUDA IPC、拓扑模型、NVML。
5. `commz.qos`：QoS 值、overflow/history/durability/deadline/lifespan/liveliness。
6. 包拆分与统一中间件：`packages/ipc`、`packages/discovery`、`packages/device`、`packages/ddsz`（含同机 IPC fast path）、`packages/ros2-client`，以及 `src/middleware.zig`。
7. deferred 评估：跨机 transport、gRPC、Zenoh、MCAP、NCCL/NVSHMEM/GPUDirect。

## 验证策略

- 单元测试贴近实现；多进程集成测试放 `test/`。
- 先跑最小单测和模块测试；共享内存/ABI 改动再跑多进程和崩溃测试。
- 所有 wire parser、handle、offset、QoS 输入必须有界、可 fuzz。
- 必须测试：use-after-free、stale segment、进程崩溃、fd 泄漏、重复 fd、恶意 handle、队列溢出、断线重连、权限不足。
- 性能指标：1B/64B/4KB/1MB payload 的 p50/p99/p999 延迟、吞吐、CPU、内存、分配次数。
- `zig build bench` 运行本地 IPC ping-pong 基准；低延迟配置使用 SPSC、单 block、关闭统计计数和 spin-wait。`spsc + block_count==1 + keep_all + block + volatile` 的 topic 走 direct single-block handoff：block header 的 state 就是队列，热路径不经过 ring，每次 handoff 只跨一条 cache line。volatile SPSC topic 使用 compact free-list array（producer pop / consumer push，publish 不写 block header），MPMC 继续使用 intrusive free list。非 direct topic 仍可使用 inline 小消息（默认 ≤32B）。
- `--throughput` 跑单生产者/单消费者吞吐，`--process-throughput` 跑跨进程吞吐，`--mpmc --producers N --consumers M` 跑多生产者/多消费者吞吐，`--processes` 跑 fork + `SCM_RIGHTS` 多进程 ping-pong，`--rpc` 跑最小 RPC request/reply（`--rpc-loan` 零拷贝 request loan + reply view，`--rpc-copy` 对比复制路径）；吞吐路径使用 `loanBatch`/`publishBatch`、`takeBatch`/`releaseBatch` 和 MPMC reservation batch push/pop 合并 CAS。
- 热路径必须保持零分配；用 counting allocator 断言 publish/take/release 不分配。
- 与 iceoryx2 做同形状对比（如果本地有 checkout）；记录命令、主机、governor 和原始输出，不要先宣称领先。

## Zig 约定

- 使用 Zig 0.16.x 语义和标准库 API。
- `zig fmt .`；显式 allocator/ownership；热路径避免不必要分配。
- 共享内存 ABI、RPC codec、device adapter 分层，便于独立测试。
- 平台相关代码放 adapter 层；核心协议/内存模型保持可测试。

## 当前待办

- 补齐 IPC 的 eventfd/zio wakeup、lease 协调与并发/崩溃压力测试。
- 补齐最小 RPC 的 deadline 测试、payload 校验覆盖和错误路径。
- 补齐 discovery broker 的 descriptor 持久化与 TTL 边界测试。
- 设备侧继续完善 DMA-BUF/CUDA IPC；NCCL/NVSHMEM/GPUDirect 保持 deferred。
- 跨机 transport、gRPC、Zenoh、MCAP 仅在明确重新扩大范围后再恢复。
- 继续完善 `Middleware` 的 service/action 统一抽象、DDS/ROS2 的 local IPC 覆盖范围（batch/action 路径）以及各 package 的独立测试。
