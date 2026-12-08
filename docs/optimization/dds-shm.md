# DDS and shared-memory optimization acceptance

Baseline: `adf57fd10c6354b2537f2ecf92a63a3be703eac5`.
The scope is the complete DDS/SHM audit requested on 2026-12-08.

| Work | Acceptance | State |
| --- | --- | --- |
| Endpoint IPC capability | Mixed IPC switches, registries and external DDS peers deliver correctly; only a confirmed subscription skips RTPS | Complete: `8536e21`, verified/pulled/pushed; backpressure follow-up below |
| Shared DDS acceptance | Filters, matching, keys/status, coherent/ordered delivery, lifespan and resource limits apply to SHM | Complete: `8536e21`, common acceptance and full gates; backpressure follow-up below |
| Reliable fan-out | Every matching reader receives each sample once, including SHM/RTPS fallback overlap | Complete: `8536e21`, reliable/best-effort fan-out verified and pushed |
| Direct loan ownership | Only one outstanding direct loan; cancellation cannot invalidate another loan | Complete: `800ef33`, ReleaseFast/Debug verified, pulled and pushed |
| Dead borrower cleanup | Forked borrower death returns taken blocks without releasing live readers' references | Fan-out complete: `09a1783`; direct validated in the current stage; shared work-queue still pending |
| History arena | Mixed sizes reuse free chunks; idle capacity and descriptors remain bounded | Complete: `6730c79`, verified/pulled/pushed |
| Generation lifecycle | Immutable loan generation, prompt migration, safe retired-segment reclamation and an enforced total budget | Complete: `ae04184`, with final fixture follow-up `384dfdb`; verified/pulled/re-verified/pushed |
| SHM batching | Large records stay batched over SHM; first-record growth and fallback errors are handled | Complete: `1dc208a`, verified/pulled/re-verified/pushed; checked A/B below |
| Middleware API | Loan/batch paths, reusable/direct encoding, ownership and scheduling/budget options cover all mainline backends | Loan/view/batch and encoding complete: `cbae1bf`, `6494939`; Complete: `cbae1bf`, `6494939`, `05c34fe`, `7bc8a63`; final project qualification still pending |
| Endpoint lifecycle | Writer unregister, safe fast-path recovery and wake target cleanup survive repeated restarts | Writer/wake/restart/direct-fanout exhaustion complete: `bd6fe7c`, `0085d86`, `d57b82b`, `659cd28`; shared work-queue acceptance pending |
| Structure and validation | Cohesive modules; unit, real-process, DDS interop and comparable performance evidence | Pending |

Every functional change must be verified, committed, pulled, reconciled if
needed, verified again after reconciliation, and pushed before it is complete.

## History arena

`history_arena.zig` searches older free chunks when the most recently freed
one is too small. The fixed-size reuse path remains a last-entry lookup.
Idle backing capacity defaults to 64 MiB and can be configured through
`Arena.max_cached_bytes`. Trimming preserves reusable descriptors. The free
list reserves space when creating descriptors, so release does not allocate.

Validation: `zig test packages/ddsz/src/dds/history_arena.zig -OReleaseFast`.
Regression tests repeat 5 MiB/16 B allocations for 32 rounds, verify stable
chunk count and cached capacity, and exercise trimming with a live allocation.

## Direct loan ownership

Direct arenas keep the outstanding loan generation in producer-local state.
Scalar and batch allocation share the same ownership check; stale copied
loans cannot cancel or publish a newer loan. Publishing a direct batch uses
the block handoff rather than the ring. The shared-memory layout is unchanged.

ReleaseFast and Debug package verification: 102 passed, 1 skipped in each mode. The new regression
mixes scalar and batch APIs, exercises stale cancellation/publication and
verifies the pool is reusable after release.

## DDS subscription and acceptance work

Endpoint properties now carry the actual segment and subscriber generation.
All four writer shapes use that identity to decide whether to skip RTPS;
receiver-side application polling also accounts for peers without an IPC
route. User-supplied properties cannot impersonate the reserved runtime
capability fields. Generation changes bump a notice on existing reader wake
topics, so both background and application-thread polling migrate promptly.

`reader/acceptance.zig` owns filtering, keys/status, lifespan, ordering and
resource checks for both RTPS and IPC. IPC references can back queue entries
without copying. Deduplication precedes the DDS match fan-out; the direct
loan/borrow path is restricted to one eligible reader and preserves that same
deduplication. In-process endpoint views also enter the common match cache,
with direct local ACKs and no self-directed user-data packet. Volatile local
readers track their join sequence. Empty inline QoS normalizes to absent QoS,
which fixes heap-loan fallback framing.

Tests live in `packages/ddsz/tests/reader/local_ipc.zig`, and package test
targets accept `-Dtest-filter`. Intermediate Debug validation passed 20 then
21 local IPC cases, including the existing cases, before the final QoS/join
changes. Final validation passed: 553 DDS unit tests (1 skipped), 253 DDS integration
tests, 21 Debug local IPC cases, 7 root middleware/Cap'n Proto checks, and
55 ROS 2 package tests. The real SDK matrix passed 18/18 cases with IPC enabled,
zero wrong payloads, zero loss and zero duplicates. The SDK evidence source
hashes match the current DDS tree. Commit `8536e21` was pulled and pushed. A post-pull action timeout triggered
the additional deterministic backpressure repair documented below.

The initial capability run exposed `expected 3, found 2` in the growth gate:
RTPS fallback arrived before the reader migrated, leaving the direct block
occupied. Explicit generation notices fixed that gate. The mixed-switch
loan gate also failed because empty inline QoS emitted an invalid QoS-present
DATA header; normalization fixed it. Raw RTPS fixtures use aligned serialized
bytes so transport padding is not mistaken for application payload length.


## Borrower recovery implementation constraints

The existing ring-only reaper cannot observe taken references. Updating an
ordinary refcount and a separate ledger in two writes is insufficient: a
crash between the writes can leak a block or release a live reader's reference.
The current fan-out implementation uses a single atomic state/reference word,
separate queued/held bits, pooled canonical local tokens and quiescent free-list
repair. It is wired into the ABI/topic path and completed the full acceptance
sequence in `09a1783`. Single-queue/direct recovery remains pending. The exact
implementation and the final-release crash regression are documented in
`docs/optimization/ownership.md`.

Integration must keep process-local loan views under a canonical subscriber
reference, validate block and slot generations, and defer subscriber-slot reuse
until all held references have gone. A local token's last release must exclude
new acquisition while it clears the shared owner bit. Work-queue handoff must
also be recoverable if the process exits between ring pop and token creation.
Retained/latched views and DDS batch views must use the same token ownership.
Reclaim must not reset a segment still held by a live borrower. ABI/attach,
counting-allocator, real fork, crash timing and live-owner tests are required
before integration can be committed as complete.


## Step-driven reliable backpressure follow-up

`writer/backpressure.zig` owns history pacing and ACK progress. A blocked
step-driven writer now drains UDP/IPC and due ACK work while waiting; its
poll set includes the user sockets, and its timeout stops at the next 10 ms
heartbeat or the write deadline. In-process ACKs signal a registered history
waiter. The no-backpressure path still returns before receiving or polling.

A deterministic before/after regression confirmed the old failure with an
ACK already queued on UDP. A second real-socket regression drops the initial
ACK and requires a heartbeat before the deadline. Both pass after repair.
Action tests also force a KEEP_LAST(1) status writer to block, restore ACK
routing, and complete the next goal/cancel/result without worker failure.

The action fixtures now require discovery of the intended peer, establish
status matching explicitly, and isolate topics by PID. Their support and
lifecycle tests moved into `tests/action.zig` and `tests/helpers.zig`.
All initial failures are retained. The corrected 20-round stability run
passed 40/40 normal/fault-injection action cases. Final validation passed
553 DDS unit tests (1 skipped), 255 DDS integration tests and 56 ROS 2 tests.
Follow-up commit `9db1893` was verified, pulled, re-verified and pushed.
Actual borrower recovery, generation retirement/budget, middleware APIs,
endpoint lifecycle and final performance qualification remain pending.

## Large shared-memory batches and view lifetime

SHM batches no longer split into individual sends merely because a record
exceeds the RTPS datagram limit. RTPS destinations fragment individually after
the IPC batch is published. The first oversized record requests growth before
chunk fitting gives up; up to 64 leading records inform that growth target.
Grouped writes, scalar sends, batch fallback and shared-memory write-loan
fallback propagate send errors. Terminal write-loan fallback failures close
the loan, while an unpublished native sample is cancelled.

Each native received reference belongs to a participant-pooled holder.
Queue entries and loans retain local holder references, including several
records on a single-reference native topic. One processing guard keeps the
entire envelope alive while subsequent records pass DDS acceptance. The last
view releases the native block. The holder count is atomic and its free list
has a dedicated mutex, allowing direct loans from different readers to return
concurrently. Single-sample direct takes route batch envelopes to this common
delivery path instead of dropping them.

Pre-commit verification on Zig 0.16.0 / aarch64 Linux: 553 DDS ReleaseFast
unit tests passed (1 skipped), 260 ReleaseFast integration tests passed,
56 ROS 2 Debug tests passed, and 8 Debug large-batch tests passed. The last
set adds real-socket RTPS fragmentation and write-loan failure regressions
with IPC disabled on the peer. The final post-pull integration run must
include those new cases.
The batch regressions check shared holder identity, delayed block reuse,
first-record growth, unsupported-size errors, zero allocator calls across
32 warmed iterations and concurrent returns across two readers for 32 rounds.

The checked two-process A/B compares `c875692` with this change using the
same 4 MiB IPC blocks, lean mode, disabled growth, CPUs 12/13 and reliable
32-record batches of 64 KiB payloads. All six runs delivered 1,000 samples
with zero loss, duplicates, wrong payloads, rejected samples or sender errors;
all senders completed their ACK check. Median delivered rates were 2,254/s
before and 50,366/s after (22.35 times for this workload). Before ranged
2,169–2,619/s and after 46,190–55,511/s. Receiver application-polled datagrams
fell from 17,380–21,854 to 1–314, consistent with much less RTPS fallback.
These three alternating repetitions qualify this workload on a loaded host;
they do not establish a cross-engine ranking or replace the pending full
latency/CPU/memory qualification. The manifest and every raw log are retained
in `evidence/shm-large-batch-ab.json` and its `.logs` directory. See
`packages/ddsz/bench/RESULTS.md` for the exact reproduction command.

The additional write-loan fixture initially had no IPC subscriber and correctly
obtained a heap loan. After adding a local subscriber it exposed a second
fixture issue: a matched-count check could succeed on the local reader before
the intended RTPS peer matched the writer. The fixture now checks the peer's
exact GUID. Both failed attempts and the corrected 8/8 Debug output are
retained in `evidence/shm-write-loan-*`. The A/B uses `writeBatch`; the later
write-loan fallback correction does not change that measured call path.

Batch commit `1dc208a` was pulled, re-verified and pushed. Post-pull gates passed
553 DDS unit tests (1 skipped), 262 DDS integration tests, 56 ROS 2 tests and
48 root middleware/RPC tests (1 skipped).

## Outstanding loan during generation switch

`Bus.publishLoan` uses `loan.sample.topic` as its immutable native layout and
checks the current entry under the bus mutex. A loan from a retired generation
returns false before modifying its envelope, allowing the caller's ordinary
RTPS fallback to send the original payload and cancel the old native loan.

The regression holds a 4-byte direct writer loan, grows the topic through a
2 MiB SHM batch into a lean-ring generation, migrates the reader and publishes
the old loan. Before repair it timed out; after repair it receives `old!`.
The raw outputs are `evidence/loan-generation-before.log` and
`evidence/loan-generation-after-1.log`. Debug focused checks passed 2/2;
ReleaseFast passed 553 DDS unit tests (1 skipped) and 263 integration tests;
ROS 2 passed 56. Commit `aac93dd` was pulled, re-verified and pushed.
Native mapping pins, retired-generation reclamation and the strict total
budget remain separate unfinished parts of the same lifecycle item.

The generation fix's post-pull ROS 2 run exposed an ACK-injection fixture
window: an immediate nonblocking receive could run before the deferred status
ACK was due. The fixture now progresses the client for at most 100 ms while
observing the blackhole, still requires the ACK and blocked writer, then
verifies subsequent action completion. The full 56-case suite and 32 repeated
fault-injection cases passed. All outputs are retained in
`evidence/action-ack-capture-*`; fixture follow-up `bb8bb98` was pulled, re-verified and pushed.
Post-pull ROS 2 passed all 56 tests and the delayed-ACK injection fixture.

## Native writer-loan transfer and fallback reads

`dds/writer/loan_delivery.zig` partitions the matched-reader snapshot in place.
RTPS destinations without a confirmed IPC subscription, and any required
in-process copy, consume the loan while it is still writer-owned. Native
publication happens last. A successful native transfer performs no subsequent
payload or inline-QoS reads; a rejected transfer retains the bytes and sends
the previously skipped routes before cancelling the native loan. The snapshot
uses the existing 32-reader stack capacity and adds no per-route allocation.
Direct, flat single-reference and fan-out topics keep their shared ownership
and ABI unchanged.

The deterministic test overwrites the block immediately inside the native
publication callback and rejects any later payload read. Rejection sends each
snapshot route once; a terminal RTPS error closes an unpublished native loan.
The real socket regression on `bb8bb98` fails because its native sample is
already published when oversized RTPS fallback returns Overflow. The repaired
version cancels that loan and leaves the native reader empty. Before/after
outputs, the initial fixture compile error and all final package outputs are
retained in `evidence/loan-send-order-*`.

Pre-commit gates passed 3 ReleaseFast sequencing tests, 2 focused Debug checks,
556 DDS ReleaseFast unit tests (1 skipped), 263 ReleaseFast integration tests
and 56 ROS 2 Debug tests. `4bce129` completed commit/pull/reverification/push;
post-pull counts were unchanged.
No throughput ranking is claimed; mapping pins, generation retirement, total
budget, direct/single-queue crash recovery and the rest of the audit remain open.

## Bounded mapping admission primitive

`ipc.shm.segment.Config` and `ipc.shm.topic.CreateConfig` accept
`max_mapping_bytes`. Creation checks the exact ABI layout before opening a
shared descriptor; bounded attach probes the header and rejects an oversized
full mapping before mmap. Re-reading the full header also rejects a size
change during attach. Filesystem registry create/open and its race-loser path
honor the same limit. A losing creator releases its temporary mapping before
attaching the winner, and failed QoS attach releases its adopted descriptor.
Existing calls retain their default unlimited per-call behavior; the DDS total
budget is the next integration step.

Exact-size admission and one-byte-too-small rejection, descriptor preservation,
valid registry metadata retention and failed QoS descriptor cleanup are covered.
Mainline gates passed 128 IPC tests (1 skipped) in Debug and ReleaseFast,
12 discovery tests, 48 root middleware/RPC tests (1 skipped), and 21 Debug DDS
local-IPC integration tests. Complete outputs and hashes are retained in
`evidence/bounded-mapping-*`. Primitive `de00368` completed commit/pull/reverification/push. The generation
integration below extends admission to actual VMA page rounding and removes
the temporary header-probe mapping.

## Generation leases, retirement and complete mapping budgets

Native DDS writer loans pin their captured topic until publication/cancellation.
Received samples carry an optional process-local mapping pin when growth is
active; canonical holders retain it until the last queue/loan view returns.
Native release/free-list work finishes before the pin drops. Migration detaches
old subscriptions and maintenance unmaps a retired topic only after its local
pins and borrower tokens are gone. The process-local fields preserve ABI 15
and the direct shared-header handoff. Growth-enabled direct loans use the
bound take path; a waiting direct producer releases the bus mutex while a
short-lived pin keeps its mapping alive.

`local_ipc_block_budget` now bounds the complete per-topic VMA, including
metadata and host page rounding. `local_ipc_total_budget` defaults to 256 MiB
per bus and includes active/retired generations, the participant wake topic
and attached wake targets. Admission charges migration overlap; an insufficient
budget retains RTPS fallback. `memoryStats()` reports current/peak mapped
bytes and retired generations. The planner can use one large flat block
instead of forcing eight blocks. Overflowing reserve sizes reject the native
loan and return its block. Header admission uses bounded `pread` snapshots
and a declared-last-byte check before the sole full mmap, eliminating the
extra probe VMA and rejecting short/truncated fds. The wire layout remains
unchanged. Host validation uses 4 KiB pages; the arithmetic tests also cover
16/64 KiB page rounding and integer overflow.

`reader/delivery_cache.zig` reuses target storage across SEDP refresh. Mandatory
endpoint field allocation completes before replacing the live record; OOM
preserves its strings, receive window and target cache, and a failed first
announcement leaves no uninitialized table entry. The new fault fixture
checks both paths and a successful follow-up refresh. The growth counting
fixture exposed three old rebuild calls, then one after vector reuse alone;
retaining that vector across refresh removes all of them. The hot-path check
covers 32 batches and 32 native writer loans with fixed capacity and after
migration, with zero allocation/resize/remap calls after warmup.

Debug generation verification passed nine reported tests, including held
direct/flat/fan-out views, a real forked receiver, old writer loans, per-topic
and total-budget rejection with correct RTPS delivery, a single large flat
block and overflowing reserves. Early failures are retained: the initial
fixture type/pipe compilation issues, the retired-list deinit/reset crash and
the allocation traces. Completed checks and every output are retained in
`evidence/generation-lifecycle/`. Final package/SDK validation and the
commit/pull/reverification/push sequence are still in progress. Single-queue/
direct borrower death recovery, stale fast-path restart, middleware APIs and
full comparable performance qualification remain open audit items.

Final pre-commit gates passed 132 IPC tests (1 skipped) in both modes,
558 DDS unit tests (1 skipped), 268 integration tests, 56 ROS 2 tests,
12 discovery tests and 48 root tests (1 skipped). The strengthened nine-case
Debug generation check passed eight rounds (72 reported tests), including
concurrent last-return/retirement and the forked receiver. The real SDK matrix
passed 18/18, and its source fingerprints match the current DDS/IPC/discovery
files. Raw logs, all failures and command/hash manifests are retained. The
commit/pull/post-pull verification/push sequence remains outstanding.

The post-pull root gate exposed the generated Cap'n Proto round-trip fixture's
1 ms absolute request deadline, which also covered handler allocation/encoding
and scheduling. That codec fixture now uses a bounded 1 s window; independent
expired-request/server rejection and client receive-timeout tests remain
unchanged. The corrected root suite passed 48 tests (1 skipped). Failed and
passing logs are retained beside the lifecycle evidence, and the focused codec
binary passed 32 repeated runs. This follow-up must finish its own commit/pull/
reverification/push sequence before the lifecycle commits are pushed.

The final ReleaseFast post-pull run exposed another fixture assumption: the
forked receiver checked retirement immediately after large payload delivery,
although RTPS fallback may arrive before its native subscription migrates.
The parent now confirms the intended IPC capability before the first loan;
the child requires a native held reference and observes the segment capability
change before checking retired maps. Debug and ReleaseFast focused checks each
passed 2 reported tests and 32 repeated runs (128 reported tests combined).
The failed full run and corrected runs are retained. Full integration and this
fixture's commit/pull/reverification/push sequence are still in progress.

The corrected fork fixture also passed the complete 268-case ReleaseFast
integration run. Its final full output is `fork-fixture-full-release.log`.
The remaining acceptance step for this follow-up is commit/pull/post-pull
verification/push.

The generation group's recorded checkpoints above preceded its final push.
`ae04184`, `7fa3fc9` and `384dfdb` completed commit/pull/reverification/push.
Shared work-queue recovery, automatic stale fast-path restart, Middleware APIs
and the final complete-project performance qualification remain open.

## Recoverable direct handoff

ABI minor 16 attributes unpublished loans to process epochs and queued/held
samples to subscriber epochs in the existing atomic block-header word.
`direct_runtime.zig` owns cold recovery and canonical local views. It preserves
live owners, defers slot reuse across retained views and recovers exited
maintenance owners. No shared operation counter is updated on the direct
hot path. `ownership.md` records the invariants and wait strategy.

Two final crash/reset checks exposed additional gaps. An allocation can die
before clearing its old free count; recovery now stores the one-block count
idempotently before returning the ownership word. The last-release CAS leaves
no counter update pending. A forced reset previously rebased block generation
on an unrelated random segment generation, allowing a cancelled copied loan
to match a new loan. Direct reset now advances the existing block generation.
The bounded fixture uses a valid deterministic segment-generation seed.

Current-source checks passed 148 IPC tests (1 skipped) in Debug and ReleaseFast,
9 Debug DDS generation tests, 21 local IPC tests, 56 ROS 2 tests, 12 discovery
tests and 48 root tests (1 skipped). The focused direct suite passed 32 rounds:
448 reported tests, including aggregation, and 416 actual direct cases.
The earlier complete ABI-stage DDS runs passed 558 unit tests (1 skipped) and
268 integration tests before the final accounting/reset follow-ups. Their
separate source snapshot and outputs are retained rather than attributed to
the later code. The current ReleaseFast SDK matrix with IPC enabled and lean
mode selected passed 18/18, with zero loss, duplicates, wrong payloads and send
errors. All 156 recorded build/library source fingerprints match this tree.
SDK correctness does not imply every sample selected IPC; native held-view
coverage is established by the focused real-fork generation tests.

Final same-configuration thread/process handoff A/B covers 1 B, 64 B, 4 KiB and
1 MiB, with three alternating repetitions each. All 48 runs exited normally;
median p50/p99/p999 improved in each shape. This benchmark exercises handles
and payload lengths without copying/validating the whole payload. It qualifies
the ownership/handoff workload; it does not rank DDS engines. Every failed
attempt, current output and command/source/binary hash is retained under
`evidence/direct-recovery/`. See `packages/ddsz/bench/RESULTS.md` for commands.

## Middleware encoding storage and module boundaries

`TypedTopic.publish` retains its CDR encoding buffer between calls and releases
it at topic teardown. Repeated fixed-size messages no longer allocate encoding
storage after warmup. The facade is split into API, typed topics, QoS conversion
and local/DDS/ROS 2 backends under `src/middleware/`; the public entry points
remain in `src/middleware.zig`. Calls on one typed publisher are serialized by
the caller, as required by its mutable encoding buffer.

The regression first failed on the previous implementation with OutOfMemory
at the second CDR encapsulation. With reuse enabled, allocation and resize are
disabled after warmup and 64 publishes complete with verified decoded values.
The test uses a separate allocator for copied receives; it establishes encoding
reuse. Loan/view and batch APIs were verified separately in the next
checkpoint below. The focused Debug run passed 8 tests; full root Debug validation passed
49 tests with one existing skip. Before/after and full logs are retained under
`evidence/middleware-encoding/`. `cbae1bf` completed commit/pull/reverification/push. Post-pull Debug
validation again passed 49 tests with one existing skip.

## Middleware send loans, received views and batches

The raw facade exposes `loan`, native-only `tryLoan` without heap fallback,
`publishLoan`, `publishBatch`, `takeView` and `takeBatch`. Loans reject foreign
topics and oversized lengths and close on successful publication/discard.
A would-block outcome leaves a send loan available for retry. Views retain
backend ownership until explicit idempotent release; all loans/views must be
finished before their raw topic is destroyed. Inline IPC bytes are stored in
the view so the next take cannot overwrite them. Large IPC views hold the
original shared block. DDS/ROS 2 views use native borrowed samples or the
reader's loan path; heap loans remain available when SHM cannot serve a write.

Local batches use native loan and ring batches for large records and preserve
an accepted prefix. DDS/ROS 2 publication uses `writeBatch`; received batches
collect independent native views, retaining each sample until its release.
Underlying DDS queued/heap receive paths retain their existing allocation
behavior. Fixed-size typed messages encode directly into native loan storage;
variable-size messages retain the reusable CDR buffer. Typed takes decode from
a received view without a temporary raw payload copy. The public VTable keeps
new operations optional for existing custom backends.

Final Debug validation passed 53 tests with one existing skip, including real
inline IPC configuration. Regression coverage checks native payload pointer identity, held views across
later takes, foreign and oversize loans, repeated cancellation/release, 80
mixed inline/large records spanning native batches, DDS/ROS 2 heap-loan and
batch round trips, variable-size encoding reuse and fixed-size native
publish/take with allocation and resize prohibited. ReleaseFast also passed
53 tests with one existing skip. `6494939` completed commit/pull/
reverification/push; the post-pull Debug run again passed 53 with one skip. Logs and source
fingerprints are retained under `evidence/middleware-loan/`. The first expanded
compile was rejected because source changed during Zig compilation; it is
retained alongside the stable-source passing runs.

## Middleware scheduling and mapping options

`Options.start_reactor` controls DDS/ROS 2 background execution and
`app_thread_data_poll` controls caller-side user-data reception. A DDS
Middleware step drains application user data when a reactor owns the control
loop, with the same bounded sleep policy as ROS 2; without a reactor it drives
the complete participant loop. The deterministic ownership regression models
an active reactor without racing a live worker's counters and verifies that
only an explicitly driven full step changes the control-loop state.

`local_ipc_options` forwards registry, per-sample payload, per-topic complete
VMA budget, total budget, zero-copy threshold, lean mode and generation growth
to DDS and ROS 2. ROS 2 ContextOptions exposes the same settings. Local raw
topics accept exact mapping admission, SPSC and statistics controls, including
filesystem create/open. Tests inspect both backend configs and actual mapping
charges, reject a one-byte mapping limit and exercise a direct one-block SPSC
loan with statistics disabled. The initial full Debug run passed 56 tests with
one existing skip. Additional foreground DDS/ROS 2 native typed cases probe
a real bus loan, warm the target cache and forbid allocator operations for
32 publish/take iterations. The final root Debug run passed 57 tests with one
existing skip. ROS 2 independent Debug validation passed all 56 tests.
`05c34fe` completed commit/pull/reverification/push; post-pull counts stayed
57 root tests (one skip) and 56 ROS 2 package tests. Evidence is retained
under `evidence/middleware-scheduling/`.

## Middleware QoS configuration boundary

The boundary regression reproduced an integer-conversion panic when u64::MAX
reached the deadline adapter. Durations at or above RTPS's reserved maximum
seconds now use its infinite sentinel; finite values retain nanosecond/fraction
conversion. Root topic creation validates IPC QoS before selecting a backend,
so zero deadlines, lifespan/lease values and invalid depth return the same
error before any DDS/ROS 2 endpoint allocation. Tests check the maximum finite
boundary, exact half-second fractions, all duration policies and unchanged
endpoint counts after rejection on all three backends. Full root Debug passed
59 tests with one existing skip. Focused ReleaseFast boundary validation
`7bc8a63` completed commit/pull/reverification/push. Post-pull root Debug
again passed 59 with one existing skip; the focused ReleaseFast run passed 4. Before/after outputs and
source fingerprints are under `evidence/middleware-qos/`.

## Native writer unregister and endpoint membership

`Participant.destroyWriter` now unregisters its native bus membership before
taking the participant mutex, matching reader destruction's lock order.
`local_ipc/lifecycle.zig` owns registered writer counts and reader removal.
Writer registration is idempotent; unregister clears the cached entry and
decrements only the entry owned by that writer. A retained writer vector
limits capability advertisement to the active registered GUIDs; failed native
registration preserves existing native membership and uses ordinary fallback;
unregistered writers cannot enter the native publisher path. Reader removal also updates
the swapped reader's cached slot index. Existing reader no-replay/degradation
policy is preserved pending safe fast-path restart.

The before regression sent and received a native sample, destroyed its writer
and failed because writer_count stayed at one. The repair exercises 32
recreations with one live reader, duplicated registrations, actual native
loans/views and zero residual writer count after each destruction. A separate
registration OOM case keeps the existing native writer active, delivers both
native and local-copy fallback data, and keeps native delivery after deleting
the unregistered writer. Final focused Debug validation passed 3 reported
tests, including aggregation. Complete ReleaseFast DDS validation passed
558 unit tests (one skip) and 270 integration tests. The final build status is
successful; its initial diagnostic fragment was not a test failure. A separate
direct execution of the same unit binary also passed 558 with one skip.
Middleware Debug validation passed 59 tests with one existing skip and ROS 2
independent Debug passed all 56. `bd6fe7c` completed commit/pull/
reverification/push; post-pull DDS, root and ROS 2 counts were unchanged. Before/after outputs and source fingerprints are retained under
`evidence/dds-writer-lifecycle/`. Wake target retirement, recovery from degraded
reader/multi-writer configurations and shared-queue recovery remain open.

## Wake mapping ownership and stale target cleanup

`local_ipc/wakeup.zig` owns wake topic creation, target refresh and release.
Creation rejects borrowed names and retries unique candidates; destruction
removes only its owned wake registration. The bus mutex protects publication
and target retirement, so missing readers and dead owners immediately return
their VMA and fd charges. A generation-aware registration grace period keeps
the existing wake mapping while readers asynchronously migrate. Periodic
maintenance also reaps dead fan-out subscribers, using the existing canonical
reference recovery.

Filesystem registry metadata queries read one bounded record without heap
allocation or mmap and distinguish missing records from malformed/I/O failures.
Wake lookup validates the actual registered segment identity; read failures
preserve live mappings. This also uses the registry's hashed metadata paths
instead of guessing a filename from the topic name.

The before cases failed because a removed reader left wake_count at one and
participant destruction left its own metadata. The current cases exercise
40 peer restarts with constant mapped bytes/fds, stable target scans with
allocator operations prohibited, owned-name collision, a real child exit
without deinit, dead fan-out membership and an actual generation migration.
Discovery metadata tests pass 13 cases. Final focused Debug wake validation
passed 11 reported tests, including the migration case. Complete ReleaseFast
DDS validation passed 560 unit tests (one skip) and 274 integration tests.
Middleware Debug passed 59 tests with one existing skip, ROS 2 Debug passed
all 56, and discovery Debug passed all 13. `0085d86` completed commit/pull/
reverification/push; all post-pull counts stayed unchanged; outputs and fingerprints are under `evidence/dds-wakeup/`.

## Remaining complete-audit work

The audit is still active. Producer-generation leases now cover ordinary and
growth modes. Safe fast-path restart completed verification and push in
`d57b82b`. Direct/fan-out finite generations, monotonic reset, native replacement,
first reader-slot retry and failed-growth registration cleanup completed
verification and push in `659cd28`. Producer generation leases completed
verification and push in `cc6a47d`. Shared work-queue integration/performance
acceptance and the final full-project qualification remain pending.
The shared work-queue stage remains outside mainline at
`/nav_env/project-z/.commz-workqueue-stage-g8dhqdix`. Its new raw-retain fixes
passed 186 IPC tests with one skip in Debug and ReleaseFast; throughput must
be requalified because the ownership transitions changed. The corrected single-CAS version was remeasured on CPUs 6/8 with
performance governors: thread medians were 61.086 M/s baseline versus
19.060 M/s candidate; process medians were 62.391 versus 19.121 M/s.
All 12 alternating runs exited normally. The candidate remains far below
acceptance; earlier roughly 29 M/s figures describe the unsafe earlier version.
Full SDK, comparable throughput/latency/CPU/RSS/allocation qualification and
the remaining changes' commit/pull/reverification/push sequences are pending.

## Producer generation leases in ordinary and growth modes

Each native generation has a process-local lease. Begin/publish/cancel and
retirement update its producer count under the existing bus mutex. Native
writer loans always retain their captured generation, including when growth
was disabled at reservation. Retired topics are released only after their
producer leases, received mapping pins and canonical borrower lifetimes have
ended. Waiting for a direct block also holds this lease while temporarily
releasing the bus mutex. The shared-memory ABI remains unchanged.

The previous mode-dependent atomic mapping pin has been replaced for producer
loans by the mutex-protected generation count. Cancellation now follows the
same bus lock order as publication. This prepares safe replacement without
adding another hot-path mutex or per-loan allocation.

A new default-mode regression reserved an ordinary native loan, enabled
replacement and grew the segment; it failed because the old mapping was
already retired. The repaired version keeps it alive through fallback publish.
Original growth-mode coverage remains. Focused Debug generation verification
passed 11 reported tests, including held views, real-process migration and
budget cases. Complete ReleaseFast DDS validation passed 560 unit tests
(one skip) and 275 integration tests. Middleware Debug passed 59 tests with one skip and ROS 2 Debug passed all
56. `cc6a47d` completed commit/pull/reverification/push. Post-pull counts
were unchanged. Evidence is under
`evidence/producer-generation-lease/`.

Safe restart regressions now live in
`packages/ddsz/tests/reader/restart.zig`. They preserve an old native producer
loan and an old borrowed view across reader recreation, then require fresh
native delivery and correct retired-generation release. Full/downstream
qualification and commit/pull/reverification/push completed in `d57b82b`.

## Safe native restart after endpoint recreation

A prepared generation transaction allocates the topic lease, replacement
subscriber storage and name before publishing the new current-generation
pointer. Commit detaches old subscribers, retains the old generation and
announces actual native identities. Producer loans and borrowed/queued views
keep their captured mappings alive until the final release. The replacement
charges migration overlap against the existing complete VMA budgets.

The bus tracks requested readers as well as active native slots, so unsupported
lean topologies remain on fallback and may recover when they return to one
writer/reader. Marking a replaced mapping stale lets writer-only participants
follow the current pointer even with growth disabled. Existing old queued
records are drained before local subscription migration. Ordinary canonical
direct views keep their existing lifetime; untracked legacy views receive an
explicit mapping pin.

Both original before cases failed because a recreated reader had no native
loan. The first repaired Debug run passed 3 reported tests, preserving old
producer payloads and borrowed views. Expanded checks include repeated
recreation, overlap-budget fallback, cross-participant following and topology
restoration. Expanded/full package/downstream validation and the required
commit/pull/reverification/push sequence completed in `d57b82b`. Evidence is under
`evidence/native-restart/`. Generation-exhaustion policy and shared work-queue
performance/interop qualification remain separate unfinished audit items.

Expanded restart checks exposed compact-ring capacity being copied as logical
capacity and doubled again on each new generation. Restart now preserves its
physical ring capacity and exact mapped size. The topology-restoration case
also accepts the native loan-view path while processing a generation notice,
verifying a held IPC reference and payload. Failed diagnostics are retained;
the final focused and full recovery verification passes below supersede them.

The stable focused Debug run passes 11 reported tests (10 scenarios plus the
integration aggregator). Additional cases restore native delivery after a
second requested reader leaves, reject duplicate registration, preserve old
views through all five preparation-allocation failures, and force current-name
rename failure after subscriptions have been prepared. Each failure retains
the original generation and mapping charge, delivers fallback data and recovers
when the obstruction ends. Direct and fan-out migration both deliver old queued
records before detaching their subscriptions, preserving the held record while
the newer generation is attached. The first drain fixture assumed migration
completed as soon as RTPS fallback arrived; its corrected gate waits for both
delivery and native migration. That failed attempt remains in evidence.

Complete ReleaseFast DDS validation passes 560 unit tests (one existing skip)
and 285 integration tests. The final build summary and exit status are
successful. Middleware Debug passes 59 tests with one existing skip and ROS 2
Debug passes all 56. `d57b82b` completed commit/pull/reverification/push; post-pull
checks again pass 560 DDS unit tests (one skip), 285 integration tests, 59 root
tests (one skip) and 56 ROS 2 tests. The later generation checkpoint `659cd28`
passes 157 IPC tests (one skip) in both modes, 560 DDS unit tests (one skip),
289 integration tests and the same root/ROS 2 counts. Discovery passes 13 and
device passes 13 with two hardware skips. An independent NVML correction in
`0c50715` fixes PCI ABI and allocation cleanup; this host's actual NVML probe is
skipped for an explicit driver/library mismatch while CUDA works. The real SDK
matrix passes all 18 combinations with zero wrong payloads, loss or duplicates
before and after pull. Generation safety's measured throughput cost is reported
in `generation-exhaustion.md`. The audit remains active for shared work-queue
performance/interop and final complete-project qualification.
