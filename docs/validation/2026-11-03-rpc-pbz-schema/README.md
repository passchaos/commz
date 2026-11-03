# commz RPC + generated protobuf schema validation — 2026-11-03

## Scope

This evidence covers the protobuf portion of the serialization milestone:

- `schemas/ping.proto` compiled by `protoc` + `protoc-gen-pbz` at build time
- generated typed `Ping` message encode/decode
- typed request -> unary RPC -> typed reply
- `codec = .protobuf` wire selection

It does **not** cover gRPC transport, streaming protobuf, schema registry, or
generic protobuf structural validation (generated decode performs it).

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 26/26 steps succeeded; 106/106 tests passed
+- run test commz-unit-tests 94 pass (94 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
```

## What the test proves

- A typed `Ping { value = 41, text = "ping" }` protobuf message is encoded by
  generated pbz code.
- The RPC handler decodes it, increments `value`, and encodes a typed reply.
- The client decodes the typed reply as `value = 42`, `text = "ping"`.

## Known limits

- No gRPC/HTTP2 protobuf transport integration.
- `.protobuf` payload validation is deferred to generated decode code; there is
  no schema-agnostic validator.
- No streaming protobuf or schema registry.
