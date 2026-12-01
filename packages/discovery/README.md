# discovery

Local single-host service discovery built on `packages/ipc`:

- in-process registry of topics and metadata;
- Unix-domain broker with descriptor and fd transfer, heartbeat and TTL purge;
- durable metadata snapshots;
- daemonless filesystem registry with named `shm_open` segments and pid
  liveness reaping.

Network discovery (mDNS/SSDP/UDP gossip) is deferred and not exported.

```sh
zig build test
```
