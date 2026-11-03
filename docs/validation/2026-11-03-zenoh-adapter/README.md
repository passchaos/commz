# commz Zenoh adapter subset validation — 2026-11-03

## Scope

This evidence covers the local Zenoh-shaped adapter subset:

- `KeyExpr` parsing and literal/`*`/`**` matching
- literal key -> `zn/<key>` commz topic mapping
- put/subscribe/poll dispatch with wildcard patterns
- key and derived-topic-name bounds

It does **not** implement the Zenoh wire protocol, peer discovery, session
resource model, or network interoperability.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 18/18 steps succeeded; 104/104 tests passed
+- run test commz-unit-tests 94 pass (94 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- `a/*/c` matches `a/b/c` but not `a/b/d/c`; `a/**` matches `a`, `a/b/c`.
- Invalid expressions such as `a//b` are rejected.
- A session subscribes to `a/**`, puts `a/b`, and `poll()` delivers the key and
  payload; a non-matching `other/key` is not delivered.
- Literal puts reject wildcard keys; empty keys are rejected.

## Known limits

- No Zenoh protocol/wire compatibility, peer discovery, or network transport.
- Only local commz IPC topics are used.
- Callback payload slices are valid only during the callback.
