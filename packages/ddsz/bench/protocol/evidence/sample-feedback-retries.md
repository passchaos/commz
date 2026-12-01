# Bounded receive-side whole-sample feedback

Reliable readers now repeat lost whole-sample ACKNACK requests independently
of the writer heartbeat period. The frozen baseline is 7b903fd in
/nav_env/project-z/ddsz-sample-feedback-before. Its ReleaseFast binary was
copied unchanged before the production retry implementation. Both variants
use the same explicit relay routing-ready handoff and unchanged SDK adapters.

The preceding receiver-feedback-timing.md documents why the routing barrier
is necessary and preserves the initial probes, including the attempt that
did not actually exercise the requested feedback loss. The fully observed
baseline case drops all initial DATA_FRAG ranges of sequence one and the
first two ACKNACK requests for that sequence. FastDDS then waits about three
seconds for its next ordinary HEARTBEAT.

## Implementation

reader/sample_feedback_retry.zig stores each writer proxy's cumulative gap
base, deadline and automatic retry count. Actual whole-sample request bits
arm a 20 ms deadline. There are at most three automatic repeats, separated
by 20/40/80 ms; ordinary incoming events do not consume those repeats or
postpone an already armed deadline. A changing cumulative gap base renews
the budget. An empty request clears the state.

The existing participant control timer observes the new deadline and calls
sendPendingAck using a fresh receive-window bitmap. Before sending it
refreshes the delivery cache when topology changed. Whole-sample requests
still pass through the partial-assembly selection: if fragments have since
arrived, the ACKNACK is cut before that sample and NACK_FRAG takes over. The
unchanged ACK base cannot falsely acknowledge that sample. Completion
clears the timer, and SEDP endpoint rebuilding preserves the remaining
retry budget and deadline. Reader key material remains applied to control
submessages.

Shared UDP collection and decryption helpers are now in
reader/feedback_wire_tests.zig. The adjacent sample_feedback_tests.zig
exercises real feedback datagrams, all three repeats, completion, conversion
to fragment repair, mid-retry SEDP refresh and protected requests.

## Repeated SDK evidence

whole-feedback-comparison.json and its .runs directory retain five rounds,
alternating both variant and SDK order. Every case uses two 65536-byte
samples, a fully dropped initial sequence-one sample, two independently
dropped whole-sample ACKNACKs, and the observed routing-ready marker.
The original payload, uniqueness, complete delivery, data ACK, end-marker
ACK and timeout gates remain unchanged. All 20 attempts passed.

| SDK writer | Before median / range | After median / range |
| --- | --- | --- |
| FastDDS 3.6.2 | 3011.4 ms / 3009.0–3012.5 ms | 33.5 ms / 30.2–35.8 ms |
| CycloneDDS 0.10.5 | 45.1 ms / 41.8–49.8 ms | 27.7 ms / 25.1–29.6 ms |

FastDDS diagnostic delivery elapsed improves by about 89.8 times in this
specific feedback-loss workload. The timestamps show local repeat requests
replacing the wait for the next periodic writer heartbeat. This is recovery
timing evidence; it does not establish overall library performance leadership.

sample-feedback-fragment-validation.json retains six repeated 16-sample
fragment-loss attempts, all passing. FastDDS delivered at 45.5/49.4/48.3 ms
and Cyclone at 34.1/35.0/31.8 ms. The six checks preserve the original two
targeted drops per sample, including the end marker.

sample-feedback-wide.json combines 64 samples, three targeted fragment
drops per sample, complete initial-sample loss and two dropped whole-sample
requests. Both SDKs passed full delivery and both ACK barriers. FastDDS
delivered at 99.9 ms and Cyclone at 155.9 ms.

sample-feedback-no-loss.json records two 64-sample checks with no injected
loss. Both passed, with zero NACK_FRAG responses. All 18 ordinary reliable
throughput/ping-pong engine pairings passed in sample-feedback-validation.json.

## Ordinary delivery and remaining evidence limits

sample-feedback-ordinary-comparison.json retains all twelve alternating
20000-sample/256-byte ddsz-to-ddsz attempts. All passed complete delivery,
uniqueness and both ACK barriers. The unbatched delivered-rate median was
255.9k/s before and 339.8k/s after. The batched median was 421.1k/s before
and 402.6k/s after, with wide variation in both variants.

One after/batched attempt delivered at 24.4k/s: writes completed in 7.9 ms,
but delivery took 820.0 ms. This slow result is retained and remains an
unresolved ordinary burst-recovery concern. No failing gate or slow attempt
was discarded or replaced, and no broad throughput gain is claimed.

The first full Debug run passed all 473 unit tests (one skipped), but the
app-thread polling integration test observed zero app-polled datagrams
while optimized compilers were running. Its unchanged failure is retained
in sample-feedback-full-debug-app-poll-failure.log. The subsequent sequential
full run, after compiler completion, passed all 473 unit and 210 integration
tests in sample-feedback-full-debug.log. The cause of the earlier observation
failure is not established; no assertion was relaxed.

sample-feedback-release.log records 64/64 optimized receive-feedback,
repair and security checks, and the ReleaseFast benchmark build. The
independent relay's six UDP/parsing/readiness checks also pass. All final
source and binary fingerprints are checked before saving the checkpoint.

Reproduce the verification:

    zig build test-receive-feedback --summary all
    zig build test-receive-feedback test-recovery protocol-bench -Doptimize=ReleaseFast --summary all
    zig build test-all -j1 --summary all
    python3 -B bench/protocol/fragment_relay_tests.py
    python3 -B bench/protocol/fragment_relay.py --wait-ready --count 2 --drops 0 --drop-initial-sample --drop-whole-requests 2 --repeats 5 --domain 20 --output /tmp/whole-feedback.json
    python3 -B bench/protocol/fragment_relay.py --wait-ready --count 64 --drops 3 --drop-initial-sample --drop-whole-requests 2 --repeats 1 --domain 50 --output /tmp/whole-feedback-wide.json
