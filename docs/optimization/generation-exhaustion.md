# Finite IPC generations and native replacement

Baseline: `e93f73a`. `659cd28` completed commit/pull/reverification/push.

Block handles and subscriber/producer epochs have a finite u32 range. A direct
block may issue its final generation, but the next reservation retires it.
Fan-out and flat blocks retire on their last release instead of returning an
aliased generation to the free pool. The reserved u64 block-generation marker
and empty fan-out `taken` word distinguish retirement from a reusable free
block. A segment's atomic `generation_exhausted` flag also marks it stale.
Existing references may finish; scalar allocation reports GenerationExhausted
and batch allocation returns zero. Subscriber/process epochs cannot wrap or
reuse a terminal slot. Repeated sweeps leave retired slots and blocks untouched.

Forced reset checks all relevant block, subscriber, producer and segment
counters before changing the owner, header or allocator. It preserves each
block's monotonic generation, including flat SPSC arrays and MPMC headers,
instead of rebasing on an unrelated random segment epoch. Fan-out references
also prevent a forced reset from invalidating a live producer loan. A raw ring
reset at the final segment epoch preserves its queued data and marks exhaustion.
The handle validator rejects the retired block even in trusted local mode.

ABI minor 19 reserves the new retirement semantics. Header and handle field
sizes stay fixed. Minors 17/18 belong to the isolated, unaccepted work-queue
experiments; their mappings must not be adopted as this mainline layout. Attach
requires an exact ABI minor. This changes no network DDS wire format. The
shared work-queue experiment remains outside mainline and still needs its own
integration and performance acceptance.

DDS follows the same prepared-generation transaction used by native restart.
It replaces a stale exhausted mapping within the existing overlap budgets;
canonical views and producer leases retain the old mapping until release.
If replacement cannot proceed, the existing RTPS/local-copy fallback remains
available. First-reader slot storage failure now enters the retry state.
Growth uses a bounded temporary name and removes only its newly created
registration if preparation or current-name publication fails.

The four initial IPC cases reproduced block/slot wrapping and reset aliasing.
The original error formatter also crashed while printing an uninitialized
Subscriber payload; the corrected before run uses bounded boolean diagnostics
and reports all four failures. Expanded checks cover direct and fan-out epoch
limits, SPSC/MPMC scalar and batch returns, trusted local validation, complete
reset preflight, queued data at a terminal ring epoch, held views and an actual
forked producer exit. Final IPC Debug and ReleaseFast each pass 157 tests with
one existing skip.

The DDS before run confirmed missing reader retry and a persistent third
registry record after failed growth. Its first budget assertion also included
a separately attached wake mapping; the corrected fixture warms that mapping
before measuring replacement rollback. After repair the focused Debug run
passes five reported tests, including native direct recovery and an old fan-out
view retained while a different block exhausts. Complete ReleaseFast DDS passes
560 unit tests (one skip) and 289 integration tests. Middleware Debug passes
59 tests (one skip), ROS 2 Debug passes 56 and discovery Debug passes 13. Device
Debug passes 13 with two skips after the independent NVML fix `0c50715`; the
actual NVML hardware probe remains skipped for the documented host mismatch.
Matching IPC and DDS ReleaseFast benchmark builds also pass. The real SDK
matrix passes all 18 DDSZ/FastDDS/CycloneDDS pub/ping combinations, with zero
wrong payloads, losses and duplicates. Post-pull checks retain every package
count and again pass all 18 SDK combinations. The complete audit is still active
for the shared queue and final project qualification.
Every command, failure and passing output is under
`evidence/generation-exhaustion/`.

## Comparable performance qualification

The internal before/after uses a rebuilt `0c50715` code baseline and the
current generation source on CPUs 6/8 with performance governors. All 48
latency, 12 throughput and 12 resource runs exit zero. This is a handle/length
handoff benchmark; it does not copy or validate the entire payload. Payload
correctness comes from the package/fork and actual SDK checks.

| Shape / payload | p50 before / after (ns) | p99 before / after (ns) | p999 before / after (ns) |
| --- | --- | --- | --- |
| Threads / 1 B | 805 / 842 | 926 / 1046 | 990 / 1065 |
| Threads / 64 B | 843 / 852 | 963 / 1046 | 1038 / 1157 |
| Threads / 4 KiB | 861 / 880 | 982 / 1074 | 1037 / 1093 |
| Threads / 1 MiB | 815 / 805 | 954 / 1037 | 1056 / 1139 |
| Processes / 1 B | 852 / 843 | 991 / 1064 | 1074 / 1102 |
| Processes / 64 B | 861 / 834 | 999 / 1065 | 1065 / 1075 |
| Processes / 4 KiB | 834 / 851 | 973 / 1065 | 1047 / 1093 |
| Processes / 1 MiB | 806 / 815 | 991 / 1037 | 1139 / 1102 |

Thread throughput medians are 60.645 M/s before and 58.211 after; process
medians are 61.949 and 59.334 M/s. The enforced finite-epoch checks therefore
have a measured roughly four-percent throughput cost, and several latency
tails also rise. This change qualifies ownership/exhaustion behavior and is
not claimed as a throughput improvement. Further hot-path qualification remains
part of the complete audit.

Separate 64 B million-round resource runs report median combined benchmark and
waited-descendant CPU times of 1.952190 / 2.012124 seconds for threads and
1.945875 / 1.954163 for processes. Largest-process RSS medians are 16516 / 16516
KiB and 16520 / 16516 KiB, respectively. These include startup, warmup and the
latency array, rather than isolating arena footprint. The initial attempt lacked
`/usr/bin/time`; the corrected wrapper obtains per-run child rusage without that
external command. The failed attempt is retained.

The independent compact/batch work-queue candidate passes 188 IPC tests with
one skip in both modes. Its checked throughput improves relative to the prior
candidate, but still fails mainline acceptance: thread medians are 58.752 M/s
mainline versus 37.211 candidate, and processes are 59.825 versus 41.896. It
remains outside mainline; the full audit and final performance gates are active.

```sh
cd packages/ipc
zig build test -j1 --summary all
zig build test -Doptimize=ReleaseFast -j1 --summary all
cd ../ddsz
zig build test-integration '-Dtest-filter=generation replacement' -j1 --summary all
zig build test test-integration -Doptimize=ReleaseFast -j1 --summary all
```
