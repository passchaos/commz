# commz RPC + generated cpz schema validation — 2026-11-03

## Scope

This evidence covers the schema portion of milestone 2:

- `schemas/ping.capnp` compiled by cpz's `cpzc` at build time
- generated typed `Ping.Builder`/`Ping` reader
- typed request encode, unary RPC dispatch, typed reply decode
- `codec = .capnp` payload validation on both sides

It does **not** cover generated interface method dispatch, full `cpz.rpc` wire
events, capability lifetimes/pipelining, or RPC over `netz`.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 22/22 steps succeeded; 105/105 tests passed
+- run test commz-unit-tests 94 pass (94 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
```

## What the test proves

- A typed `Ping { value = 41, text = "ping" }` request is encoded to Cap'n Proto
  flat bytes by generated code.
- The RPC handler decodes the typed request, increments `value`, and encodes a
  typed reply.
- The client decodes the typed reply as `value = 42`, `text = "ping"`.
- Both sides validate the payload with the `capnp` codec before handler/result
  use.

## Known limits

- The schema is compiled at build time via `cpzc`, but interface/method
  dispatch remains commz-owned.
- No full `cpz.rpc` wire-event decoding, capability lifetimes/pipelining, or
  network RPC transport.
