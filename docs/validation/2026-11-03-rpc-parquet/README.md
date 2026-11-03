# commz Parquet payload validation — 2026-11-03

## Scope

This evidence covers the large-data payload portion of the serialization
milestone:

- `boltha` Arrow `RecordBatch` construction
- Parquet simple writer/reader
- `codec = .parquet` validation on both RPC sides
- unary RPC carrying a Parquet payload

It does **not** cover Arrow IPC streams/files, zero-copy Arrow buffers over
shared memory, Parquet compression codecs beyond the uncompressed test, or
gRPC Parquet transport.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 30/30 steps succeeded; 109/109 tests passed
+- run test commz-unit-tests 95 pass (95 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
```

## What the test proves

- A one-column `i32` Arrow RecordBatch (`value=41`) is written to Parquet bytes
  by boltha.
- The RPC handler decodes the Parquet payload, increments the value, and writes
  a new Parquet reply.
- The client decodes the reply batch as `value=42`.

## Known limits

- Arrow IPC itself is not wired; Parquet is the current large-data payload path.
- The test uses the uncompressed Parquet codec.
- No shared-memory zero-copy Arrow buffers or streaming large-data RPC.
