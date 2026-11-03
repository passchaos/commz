# commz local RPC MVP validation — 2026-11-03

## Scope

This evidence covers the local part of milestone 2:

- request/reply over shared-memory IPC topics
- server streaming (multiple reply chunks, final marker)
- cancel via a control topic
- deadline propagation and rejection
- capability checks
- raw / Cap'n Proto / FlatBuffers payload validation
- cross-process client via `SCM_RIGHTS` topic offers

It does **not** cover generated Cap'n Proto interfaces, `cpz.rpc` wire events,
capability lifetime/pipelining, or RPC over `netz`/network transports.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseFast --summary all
```

## Results

```text
Build Summary: 6/6 steps succeeded; 61/61 tests passed
+- run test commz-unit-tests 52 pass (52 total)
+- run test commz-integration-tests 9 pass (9 total)
```

## What the RPC tests prove

- Unary echo: client request -> server handler -> client final reply, with the
  payload copied from the reply loan.
- Method-not-found and handler-error replies carry the expected status.
- Streaming: three chunks (`one`, `two`, `three`) arrive in order and the final
  flag terminates the call.
- Capability mismatch and malformed Cap'n Proto payloads are rejected before
  dispatch.
- Cancel published before dispatch produces a `cancelled` reply without running
  the handler.
- Client-side deadline expiry returns `DeadlineExceeded`; an already-expired
  request is rejected by the server with `deadline_exceeded`.
- A real Cap'n Proto flat message validates through `cpz`; malformed Cap'n Proto
  and FlatBuffers payloads fail validation.
- `cpz.rpc.State` tracks the call lifecycle: one open question after
  `sendRequest`, zero after a final reply, server dispatch, cancel or deadline
  abandonment.
- A forked client attaches the three offered segments (`request`, `reply`,
  `control`) with `SCM_RIGHTS`, performs a unary call against the parent server,
  and exits successfully.

## Known limits

- The client assumes one outstanding call at a time for reply matching; replies
  for other request ids are dropped.
- No capability lifecycle or promise pipelining. `cpz.rpc` question tracking is
  wired, but full wire-event decoding and generated schemas are still absent.
- No generated interface code; handlers receive raw payload bytes after codec
  validation.
- Streaming cancel is checked between handler chunks, not preemptively inside a
  long-running handler.
- RPC is local-only; no `netz`/QUIC/HTTP transport integration.
