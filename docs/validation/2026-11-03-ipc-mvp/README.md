# commz local IPC MVP validation — 2026-11-03

## Scope

This evidence covers milestone 1 from `AGENTS.md`:

- shared-memory arena (`memfd` + `mmap(MAP_SHARED)`)
- Unix-domain control plane with `SCM_RIGHTS` fd passing
- loan / publish / take / release
- refcount + generation lifetime guards
- bounded lock-free ring
- stale-owner reclamation
- QoS queue overflow (`drop_newest`, `drop_oldest`, `block`)

It does **not** cover RPC, network transport, device memory, ROS2/Zenoh adapters,
recording or blocking/timeout waits.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseFast --summary all
zig build demo
```

## Results

```text
Debug
Build Summary: 32/32 steps succeeded; 119/119 tests passed
+- run test commz-unit-tests 104 pass (104 total)
+- run test commz-integration-tests 10 pass (10 total)

ReleaseSafe
Build Summary: 32/32 steps succeeded; 119/119 tests passed
+- run test commz-unit-tests 104 pass (104 total)
+- run test commz-integration-tests 10 pass (10 total)

ReleaseFast
Build Summary: 32/32 steps succeeded; 119/119 tests passed
+- run test commz-unit-tests 104 pass (104 total)
+- run test commz-integration-tests 10 pass (10 total)

zig build demo
topic=demo/topic segment=<random> payload=hello queued=0
```

## What the tests prove

Unit tests (`src/tests.zig`, 54 cases):

- ABI sizes/alignments/field offsets are fixed; hostile block/ring/layout
  configurations are rejected.
- Allocator exhausts bounded segments instead of overrunning; stale, foreign,
  misaligned, out-of-range and oversized handles are rejected.
- Ring preserves FIFO order, reports full/empty, and wraps without corruption.
- Topic round-trips payload bytes zero-copy; forged ring entries are rejected.
- `drop_newest`, `drop_oldest` and `block` overflow policies behave as specified.
- Polling `takeBlocking` returns queued data immediately and times out on an
  empty queue; lifespan expiry drops old samples on take.
- `keep_last` history depth bounds the queue independently of ring capacity;
  best-effort publishers degrade `block` to `drop_newest`.
- Transient-local latching keeps the last sample alive after queue release and
  delivers it to a new subscriber; replacing/clearing the latch releases the
  extra block reference.
- Liveliness heartbeats and deadline intervals are observable through
  `livelinessAlive`/`deadlineMissed`; `takeDeadline` returns `DeadlineMissed`
  when the configured deadline expires with no sample.
- QoS values reject zero depth and zero deadlines/lifespans/leases.
- Control records reject bad magic/version/kind, too many descriptors, missing
  descriptors and mismatched layouts.
- Descriptor passing works over a socket pair.
- Participant/registry ownership and duplicate-name handling work.

Integration tests (`test/integration.zig`, 8 cases, real `fork` + `SCM_RIGHTS`):

1. A live segment transferred with `SCM_RIGHTS` attaches in a forked child and
   preserves segment id, name and layout.
2. A forked child publishes into the parent's segment; the parent takes the
   payload.
3. A child that creates a segment and then exits without cleanup leaves a
   detectable stale owner; the parent reclaims it, and publish/take works after
   the generation reset.
4. A real Unix-domain server/client path transfers a segment.
5. A live UDS server path is not hijacked by a second server; a stale socket path
   left by a closed fd is detected and replaced.
6. Hostile records with two descriptors are rejected and leave the fd count
   unchanged over 64 iterations (no descriptor leak).
7. A smuggled descriptor with `fd_count = 0`, and a record claiming a descriptor
   with none attached, are both rejected without leaking fds.
8. Four forked producers each publish 64 samples into one ring (256 total); the
   parent consumes all of them with no drops and verifies per-producer counts.

## Known limits

- `block` overflow returns `would_block`; there is no eventfd/io_uring wait or
  deadline-driven blocking take yet.
- QoS deadline/lifespan/liveliness values are validated but not enforced.
- Reclaim assumes the crashed owner is gone; it does not yet coordinate with
  other live participants via leases.
- The shared-memory region is a same-host trust boundary, not a security boundary.
- The allocator/ring use atomics but the tests are not yet a stress/fuzz suite for
  many concurrent processes.
