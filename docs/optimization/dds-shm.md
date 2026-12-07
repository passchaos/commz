# DDS and shared-memory optimization acceptance

Baseline: `adf57fd10c6354b2537f2ecf92a63a3be703eac5`.
The scope is the complete DDS/SHM audit requested on 2026-12-08.

| Work | Acceptance | State |
| --- | --- | --- |
| Endpoint IPC capability | Mixed IPC switches, registries and external DDS peers deliver correctly; only a confirmed subscription skips RTPS | Pending |
| Shared DDS acceptance | Filters, matching, keys/status, coherent/ordered delivery, lifespan and resource limits apply to SHM | Pending |
| Reliable fan-out | Every matching reader receives each sample once, including SHM/RTPS fallback overlap | Pending |
| Direct loan ownership | Only one outstanding direct loan; cancellation cannot invalidate another loan | Implemented; ReleaseFast and Debug package tests passed |
| Dead borrower cleanup | Forked borrower death returns taken blocks without releasing live readers' references | Pending |
| History arena | Mixed sizes reuse free chunks; idle capacity and descriptors remain bounded | Complete: `6730c79`, verified/pulled/pushed |
| Generation lifecycle | Immutable loan generation, prompt migration, safe retired-segment reclamation and an enforced total budget | Pending |
| SHM batching | Large records stay batched over SHM; first-record growth and fallback errors are handled | Pending |
| Middleware API | Loan/batch paths, reusable/direct encoding, ownership and scheduling/budget options cover all mainline backends | Pending |
| Endpoint lifecycle | Writer unregister, safe fast-path recovery and wake target cleanup survive repeated restarts | Pending |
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
