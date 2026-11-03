# commz Arrow IPC payload validation — 2026-11-03

## Scope

This evidence covers the Arrow IPC payload portion of the serialization
milestone:

- boltha Arrow `RecordBatch` + `BolthaRecordBatchStreamWriter`
- Arrow IPC stream marker validation in `codec = .arrow`
- unary RPC carrying an Arrow IPC stream payload

It does **not** cover full Arrow record-batch decode/encode through the codec,
zero-copy Arrow buffers, gRPC Arrow transport, or Arrow file footers.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 32/32 steps succeeded; 110/110 tests passed
+- run test commz-unit-tests 95 pass (95 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
+- run test commz-rpc-parquet-tests 1 pass (1 total)
+- run test commz-rpc-arrow-tests 1 pass (1 total)
```

## What the test proves

- A boltha Arrow IPC stream containing one `i32` RecordBatch is produced.
- The RPC handler validates the stream marker and replies with another Arrow
  IPC stream.
- The client receives the reply stream and validates its marker.
- `codec = .arrow` rejects payloads without the continuation marker/`ARROW1`.

## Known limits

- The codec validates only the IPC stream/file marker; record-batch decoding is
  delegated to boltha IPC APIs and not wired into the codec.
- boltha's `readArrowStreamSummary` rejected the stream produced by its own
  `BolthaRecordBatchStreamWriter` in this environment, so the codec does not use
  it for validation.
- No zero-copy Arrow buffers, Arrow file footer handling, or gRPC Arrow path.
