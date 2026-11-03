# commz RPC + generated FlatBuffers schema validation — 2026-11-03

## Scope

This evidence covers the FlatBuffers schema portion of milestone 2:

- `schemas/ping.fbs` compiled by `fbzc` at build time
- generated typed `Ping` builder/reader
- typed request -> unary RPC -> typed reply
- `codec = .flatbuffers` payload validation

It does **not** cover FlatBuffers unions/vectors beyond the test schema, gRPC
FlatBuffers transport, or full Arrow record-batch decode.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 36/36 steps succeeded; 120/120 tests passed
+- run test commz-unit-tests 104 pass (104 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
+- run test commz-rpc-arrow-tests 1 pass (1 total)
+- run test commz-rpc-flatbuffers-tests 1 pass (1 total)
```

## What the test proves

- A typed `Ping { value=41, text="ping" }` FlatBuffer is built by generated
  `CreatePing`.
- The RPC handler verifies/reads it, increments `value`, and builds a typed
  reply.
- The client decodes the reply as `value=42`, `text="ping"`.

## Known limits

- Only a simple table schema is exercised.
- No FlatBuffers union/vector/service schema coverage.
- No gRPC FlatBuffers transport.
