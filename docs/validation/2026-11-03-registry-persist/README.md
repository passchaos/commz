# commz registry persistence validation — 2026-11-03

## Scope

This evidence covers the durable-registry metadata portion of milestone 4:

- bounded binary registry snapshot encoding/decoding
- name, segment metadata, generation and QoS persistence
- libc file save/load
- hostile snapshot rejection

It does **not** persist descriptors/fds, broker state, or live ownership.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 97/97 tests passed
+- run test commz-unit-tests 87 pass (87 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- A registry entry (`camera/front`, segment 42, generation 7, best-effort,
  keep-last depth 8, lifespan 1000 ns) saves to a file and loads back with the
  same metadata and QoS.
- A truncated file is rejected with `Truncated`.

## Known limits

- Descriptors/fds are not persisted; a loaded snapshot is metadata-only and
  requires re-registration by a live owner.
- No broker snapshot, compaction, or authentication.
