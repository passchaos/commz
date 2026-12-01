# Receive-path fuzzing

The parser layers already had random-input tests (`cdr`, `rtps/wire`, `spdp`,
`sedp`, security tokens, permissions, signed documents, MultiTopic
expressions). Nothing exercised `Participant.handleDatagram`, which is the
entry point for every datagram arriving from the network and which dispatches
to builtin writers, user delivery, receive windows and ACK scheduling.

## Test

`fuzz: random RTPS datagrams do not panic in the receive path` creates a real
participant with one reliable reader and one writer, then runs three phases:

1. 3000 datagrams with a valid RTPS header and fully random bodies.
2. Every truncation length from 20 bytes to the 2048-byte buffer, each with
   random content, so short reads at every submessage boundary are covered.
3. 1500 messages built with `wire.Builder` from random but syntactically valid
   submessages — DATA, HEARTBEAT, ACKNACK, GAP, DATA_FRAG and HEARTBEAT_FRAG —
   with random reader and writer entity ids, including the builtin discovery
   endpoints.
4. 1500 messages from an announced reliable writer, so DATA and HEARTBEAT
   reach the receive window, ACK scheduling and delivery. Sequence numbers
   include 0, -1, 1, 255, 256, 65535, `maxInt(i32)` and `minInt(i32)`, with
   random payload lengths and inverted or oversized heartbeat ranges.

The participant uses `std.testing.allocator`, so any leak at teardown fails
the test, and the test runs in Debug, where integer overflow, bounds and
undefined behaviour are checked.

## Result

All phases pass: 507 unit tests with two skipped, 720 of 722 tests in
`test-all`, and `test-loss` still passes (fuzz-tests.log). No crash, leak,
overflow or invalid state was found.

That is a coverage result rather than a bug fix. It means the receive path is
known to reject or tolerate malformed headers, truncated submessages, builtin
entity ids used as user endpoints, zero and negative sequence numbers, extreme
sequence numbers, inverted heartbeat ranges and fragmented submessages shorter
than their advertised sample size.

The test is deterministic (fixed seed) and adds about 50 ms to the suite.
