# Borrower ownership and recovery invariants

The implementation covers fan-out and recoverable direct topics in
`packages/ipc`. Shared work-queue recovery and stale fast-path restart remain
open acceptance items. Generation mapping leases/retirement and total-budget
integration completed verification/pull/reverification/push in `ae04184`, with
the final fork fixture follow-up in `384dfdb`.
Fan-out recovery completed full verification and commit/pull/push in
`09a1783`. DDS writer-loan transfer now finishes payload reads before native
publication; its separate acceptance sequence is recorded in `dds-shm.md`.

## Shared references and local views

ABI minor 15 retains the 64-byte block header. Its adjacent `refcount` and
`state` fields at offsets 16 and 20 form one native-endian atomic u64 in
`Flags.recover_borrowers` mode. `shm/ownership.zig` packs two state bits,
16 queued-owner bits, 16 held-owner bits and 16 publisher/history references.
The word's bit positions account for native endianness; shared memory remains
single-host. Older minor versions are rejected before attach.

Publication assigns queue bits before exposing ring entries. Pop transfers
the subscriber's queue bit to its held bit in one CAS. Queue eviction clears
only the queue bit, so an application-held or latched view survives even when
the same subscriber also has a queued reference. Reaping a dead subscriber
clears only its queued/held categories, preserving live owners and history.

`shm/borrower.zig` allocates one local token per block during subscription.
`Received.retain` and queue/latched views share the token's canonical held bit.
A token mutex serializes its last local release with reacquisition. Release
validates both block and subscriber generations. The endpoint can detach
while views remain: its shared slot stays retired and cannot be reused until
the last held bit disappears. These pointers and view counts are process-local;
no host pointer is stored in shared memory.

## Last release and free-list recovery

An ownership CAS alone does not finish allocator recovery. A process can die
after clearing its last held bit but before pushing the block onto the free
list. The initial integrated implementation reproduced that leak: the real
fork regression expected one free block and observed zero. Its raw output is
`evidence/borrower-recovery/final-release-before.log`.

`shm/operation.zig` adds a bounded table of 32 process identities and active
operation counts. Each process row occupies one cache line. Normal data-plane
operations enter and leave a count without taking the maintenance gate.
Nested operations use a bounded, process-local thread scope and do not repeat
the shared count. A process identity includes PID and a start-time cookie;
PID descriptors are polled so an exited, unreaped child is already dead.

Maintenance first excludes new operations, then drains live operation counts.
Only a dead process's unfinished count is cleared. Under that quiescence,
recovery removes dead subscriber bits and rebuilds the intrusive free list from
zero-reference blocks. A live loan or held view remains nonzero and is preserved.
Rebuilding also returns a block whose last ownership CAS succeeded before the
process exited. The free-head ABA tag, free count and membership count are
updated together during the exclusive sweep. Another process can take over
an interrupted maintenance gate and finish repair before allocation resumes.

Subscriber claim/history replay and detach use the same maintenance gate.
The first claim CAS embeds its PID, so death before writing ordinary slot
metadata remains observable. Data-plane ring algorithms remain unchanged.
Direct and flat single-reference topics currently retain their existing path;
they do not enter this gate.

## Retention and owner-dead segments

Fan-out history replay and latched acquisition keep the retention lock while
acquiring a canonical reference. The retention lock identifies its process
row. A waiter can park its operation while a dead retention owner is repaired,
avoiding a wait between the maintenance gate and the dead lock.

Incomplete retention metadata is not used to release an arbitrary history
reference. Repair clears its published metadata, marks the generation stale,
and preserves already-held payloads. Replacement/retirement of that generation
must reclaim its unreachable history references; that integration is pending.
An in-place segment reset, including `force`, refuses live subscriber data.

## Verification and remaining work

Debug and ReleaseFast IPC suites each passed 126 cases (1 skipped). The final
32-round run passed 640 reported tests, including its aggregation entry.
DDS passed 553 unit cases (1 skipped) and 262 integration cases; ROS 2 passed
56, discovery passed 11, and root middleware/RPC passed 48 (1 skipped). The
real SDK matrix passed all 18 cases with zero wrong payloads, loss or duplicates;
its DDS/IPC/discovery source fingerprints match this tree.

Current regressions cover real fork exits while queued, after pop, after the
ownership CAS, after take, with retained views, with a queued/latched overlap,
during initial claim and after the final reference clear. They also cover
maintenance-owner death, a dead retention lock, slot reuse, malformed handles,
concurrent latched acquisition/last release, pidfd leakage and zero allocations
across 32 loan/batch/publish/take/retain/release iterations. Every failed attempt
is retained alongside the passing outputs. The original pre-maintenance
32-round run remains evidence for its recorded source hashes, not for later
source changes.

Before closing the complete borrower recovery item:

- Complete commit/pull/post-pull verification/push for this fan-out stage; its
  live-releaser interleaving, final stress and interoperability gates passed.
- Cover single-queue pop/reservation attribution and direct SPSC borrower death
  while retaining its one shared-cache-line handoff.
- Integrate stale-generation replacement, immutable outstanding loans and
  safe reclamation of retired mappings under an enforced total memory budget.
- Qualify the hot-path cost with comparable latency, throughput, CPU, memory
  and allocation evidence; no performance ranking is claimed from this repair.

## Mapping lease and retirement boundary

DDS keeps a process-local `Topic.mapping_pins` count independently of the native
shared block ownership. `Received.pinMapping` pins before the view leaves the
bus lock; retain adds a pin and final native release drops it after all shared
metadata/free-list updates. DDS canonical holders keep one native pin across
their local record/reader views. A writer loan pins its captured native topic
until native completion or cancellation. Retired maps are released only while
new acquisition is excluded by the bus mutex and both pins and borrower-token
counts are zero. Thus subscriber detach can coexist with a held old view.

A bus budget counts complete VMAs, including actual page rounding, wake maps
and simultaneous old/new generations. The attach header is read into a stack
snapshot rather than mapped separately. Rejected admission leaves normal RTPS
fallback available. These mapping leases do not clear references in a live
segment owned by a dead work-queue borrower; that ownership recovery and
automatic stale-segment replacement remain pending.

## Direct single-block ownership

ABI minor 16 adds `Flags.recover_direct`. The 64-byte block header's adjacent
`refcount/state` fields form a native-endian atomic u64 containing state,
actor kind/index and a 32-bit actor epoch. A loan carries its producer process
row epoch; a published/held sample carries the consumer slot epoch. Anonymous
publication before initial subscription remains valid. A direct segment has
one subscriber slot and 32 fixed, cache-line-aligned process rows. No process
counter or shared maintenance lock is updated in the normal handoff.

`direct_runtime.zig` owns cold claim/recovery and the canonical local token.
The producer claims a free word with CAS, validates the maintenance gate and
process epoch, then changes block generation while exclusively owning that
word. Publication releases the completed header to the consumer. A live slot
excludes reset/reuse, and the token mutex serializes take, retained-view
release and detach. Thus the held transition needs a store, while the exact
last-release/recovery CAS prevents an older sweep from returning a successor's
word. Empty producer retries poll without CAS; PID checks are throttled to
100 ms on the NoSpace slow path. These intervals do not delay explicit reaps.

The token caches immutable block/layout fields and occupies aligned local
storage. Scalar and batch take use its small receive path rather than the
generic ring/retention frame. Retained views share one held owner word. Detach
retires the slot until all views return; malformed handles do not decrement
the canonical reference. Mapping pins remain independent of ownership.

Forced segment reset rejects live producer loans, subscribers and retained
views. Under its gate it advances process epochs before clearing identities,
so an allocation delayed across reset cannot alias the replacement owner.
Block generation advances on the next exclusive allocation, avoiding an
interrupted generation-clear/free window. Forced reset also advances the
existing block epoch, preserving cancelled-loan staleness across reset.
Free-count accounting is idempotent and precedes the last ownership CAS;
allocation stores zero only after exclusively claiming and validating its
word. An exited maintenance owner can be
replaced using its PID/start cookie. All shared owner changes use the existing
single block-header cache line.

Fast read-only probes need fewer instructions than the previous ring/CAS
path. `takeSpinBlocking` reads the clock once per tick: the first tick starts
the timed interval, and the next checks its budget. Direct probes amortize
that read over 128 attempts; other paths use 64. Even with zero timed spin,
the initial bounded window therefore permits up to 256/128 attempts. Idle
waits still register before rechecking and sleep on eventfd/futex. The local
and attached timeout/wakeup regression covers both paths.
