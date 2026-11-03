# commz gRPC unary adapter validation — 2026-11-03

## Scope

This evidence covers the gRPC compatibility portion of milestones 2/3:

- `netz` HTTP/2 + gRPC runtime server/client
- opaque protobuf request/reply payloads
- typed pbz `Ping` encode/decode in the handler and client
- unary call over loopback

It does **not** cover streaming RPC, retries/hedging, full channel/service
config, TLS gRPC, or reflection.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 28/28 steps succeeded; 108/108 tests passed
+- run test commz-unit-tests 95 pass (95 total)
+- run test commz-integration-tests 10 pass (10 total)
+- run test commz-rpc-capnp-tests 1 pass (1 total)
+- run test commz-rpc-pbz-tests 1 pass (1 total)
+- run test commz-rpc-grpc-tests 1 pass (1 total)
```

## What the test proves

- A gRPC server serves one unary request over a `netz` HTTP/2 connection.
- The generated pbz `Ping` request (`value=41`) is decoded, incremented, and
  encoded as the response.
- The client receives the typed reply (`value=42`, `text="grpc ping"`).
- An opaque-payload echo test exercises the adapter without schema coupling.

## Known limits

- One unary call per connection; no persistent channel reuse.
- No streaming, retry/hedging policy, reflection, or TLS gRPC test.
- Typed schema handling is delegated to generated pbz code.
