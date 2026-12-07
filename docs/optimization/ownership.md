# Atomic ownership core for borrower recovery

`packages/ipc/src/shm/ownership.zig` implements a bounded atomic reference
word: 16 canonical subscriber-owner bits and a 16-bit count for publisher,
queue and history references. Removing a dead borrower's bit cannot remove
another borrower's bit or a publisher/history reference. Queue-to-borrower
ownership can transfer in one CAS. Invalid owners and count overflow fail
without changing the word.

Validation: `zig test packages/ipc/src/shm/ownership.zig -OReleaseFast`.

This is a tested building block, not yet the topic/ABI crash-recovery path.
The remaining integration must provide generation-checked process-local
loan tokens, coordinate their last release with new acquisition, defer slot
reuse while a canonical reference is held, and recover work-queue handoff
when a process dies during take. DDS retained and batched views must share
the canonical token. Existing ring/refcount code remains active until this
integration and its real-process crash tests are complete.
