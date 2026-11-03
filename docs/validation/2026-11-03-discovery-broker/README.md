# commz discovery broker validation — 2026-11-03

## Scope

This evidence covers the broker portion of milestone 4:

- UDS broker with `register`, `lookup`, `unregister`, `heartbeat`, `shutdown`
- storing registered segment descriptors, including the memfd
- returning a descriptor to a lookup client with `SCM_RIGHTS`
- duplicate-registration rejection and not-found lookup
- attaching a looked-up topic and publishing/taking through it

It does **not** cover mDNS/SSDP, gossip, a durable central registry, or QoS
enforcement across discovery.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 111/111 tests passed
+- run test commz-unit-tests 96 pass (96 total)
+- run test commz-integration-tests 9 pass (9 total)
```

## What the broker test proves

- A forked broker serves a parent client over a real UDS path.
- `registerTopic` transfers the segment fd; `lookup` returns it; the client
  attaches the topic and successfully publishes/takes `via-broker`.
- `unregister` removes the entry and closes the broker's stored fd.
- A subsequent lookup reports not-found.
- `shutdown` terminates the broker loop cleanly.
- `heartbeat` refreshes a registration's TTL; `runWithTtl` purges expired
  entries and closes their descriptors before handling the next request.

## Known limits

- The broker is single-threaded: one request per accepted connection.
- Registry state is in memory only; a broker crash loses registrations.
- No mDNS/SSDP/gossip discovery, no QoS filtering, no lease/heartbeat expiry.
