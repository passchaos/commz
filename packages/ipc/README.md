# ipc

Generic single-host IPC primitives used by the unified `commz` middleware and
by `ddsz`'s same-host fast path:

- versioned shared-memory ABI, `memfd`/`shm_open` segments, block arena and
  lock-free rings;
- topics with loan/publish/take/release, fan-out subscribers, history,
  overflow policies, lifespan and transient-local latch;
- Unix-domain control plane with `SCM_RIGHTS` fd passing (up to 8 descriptors
  per `fd_offer`), generic descriptor offers, Linux abstract sockets, batch
  send and a poll-driven `Reader`;
- eventfd/pipe wakeups, futex/ulock event sets, and UDS-passed wake fds for
  cross-process polling;
- shared QoS, type and service descriptors.

Build and test from this directory:

```sh
zig build test
```
