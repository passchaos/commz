# RPC metadata in the block header

Date: 2026-11-08. Host: Intel Core i9-13900K, CPUs 4/6, `powersave`, shared
host. Zig 0.16.0, `ReleaseFast`.

## Problem

The local RPC header was a 64-byte record at the start of the payload region.
Each request/reply therefore touched three cache lines: the block-header
handoff line, the RPC-header line, and the application payload line. The RPC
header duplicated the loan length and cost a line transfer per hop.

## Design

- `wire.RequestHeader`/`wire.ReplyHeader` are now 32 bytes and live in the
  block header's 32-byte metadata scratch area (`BlockHeader.metadata()`),
  which is already on the handoff cache line the consumer acquires for
  validation. The payload region is exactly the application payload.
- The request no longer carries `payload_len` (the loan length is the payload
  length). The reply keeps `payload_len` for client-side validation.
- `abi.BlockHeader.metadata()`/`metadataConst()` expose the scratch area.
- The server reads the request metadata from `Received.block`; the client reads
  the reply metadata from the reply block. The loan/reply payload copies only
  the application bytes.
- `wire.header_bytes` is 32 and equals `metadata_bytes`; the benchmark's RPC
  block size is `block_header_bytes + payload_size` (no wire-header slack).

## Results

RPC round-trip average (`--rpc-loan`, 1 M iterations, CPUs 4/6):

| Payload | before (one-way) | after (one-way) |
| --- | --- | --- |
| 1 B | ~302 ns | **~196 ns** |
| 64 B | ~296 ns | **~200 ns** |
| 4 KiB | ~265 ns | **~196 ns** |

Alternating A/B at 64 B: before ~592 ns round trip, after ~417 ns (about 30%
lower).

`--rpc-copy` (both directions copied) improved less because the copies
dominate: 64 B ~233 ns one-way (was ~327 ns), 4 KiB ~829 ns (was ~891 ns).

The raw direct ping-pong is ~96-115 ns one-way on the same host, so the RPC
now adds roughly 80-100 ns of machinery over two handoffs instead of ~180-200
ns.

## Verification

- `zig build test` (Debug and `ReleaseFast`) passes, including the generated
  Cap'n Proto / FlatBuffers round trips and the forked client/server
  integration test.
- The wire-layout unit tests pin both headers to 32 bytes and check
  magic/version/codec/payload-length rejection.

## Caveats

- The metadata scratch area is part of the block header ABI; it is zeroed at
  block init and is not otherwise used by the allocator.
- The request payload length is implicit in the loan length; the server
  validates magic/version/codec and the codec's own payload bounds.
