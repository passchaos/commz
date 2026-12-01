# Unkeyed SampleInfo rank calculation

`LocalReader.takeInto` used to scan the remaining reader queue for every
sample, including readers containing only the single unkeyed instance. A
large backlog therefore incurred quadratic work under the participant lock.
The reader now uses its existing unkeyed queued-sample count to prove that
the active queue contains only that instance, then computes the remaining
sample rank in constant time. Mixed/keyed queues retain the prior algorithm.
The helper and its semantic tests live in `src/dds/reader/ranks.zig`.

Five repetitions alternate baseline `5629e5e` and the modified executable,
reversing their order every repetition. Each run uses two processes pinned
to CPUs 12/13, UDP loopback, 256 payload bytes, 50000 reliable samples,
KEEP_ALL with a 32768-sample limit, and the same background receive threads.
All 20 runs delivered every sample: 1000000 checked deliveries in total,
with zero invalid payloads, loss or duplicates. Reordering is retained in
the raw results.

| Mode | Before median (samples/s) | After median (samples/s) | After range (samples/s) |
| --- | ---: | ---: | ---: |
| Single | 13204 | 334573 | 23839–372458 |
| Bursts of 32 | 13574 | 15369 | 15251–16942 |

The median single-sample gain is 25.3x, but one optimized run still took
2.1 seconds and achieved only 23.8k/s. Aggregation improved by 13.2% and
still took about three seconds for complete delivery despite much shorter
submission times. These results support removing the rank scan and also
show that recovery/tail behavior needs separate work.

Both variants were built with `zig build`: their adapter module is
ReleaseFast and their imported DDS library is Debug. This is an identical
configuration comparison of the rank change. It must not be used to claim
release performance against FastDDS or CycloneDDS.

Reproduce from a detached baseline checkout with sibling dependencies:

```sh
git worktree add --detach ../ddsz-protocol-before 5629e5e
(cd ../ddsz-protocol-before && zig build)
zig build
PYTHONDONTWRITEBYTECODE=1 python3 bench/protocol/compare_ddsz.py \
  --before ../ddsz-protocol-before --repeats 5 \
  --output /tmp/rank-fast-path.json
```

`rank-fast-path.json` preserves all measurements, source and executable
SHA-256 fingerprints, revisions and settings; `rank-fast-path.logs/`
contains every peer log. Verification: helper tests 2/2, unit suite
404 passed and 1 skipped, integration suite 210/210, packet-loss recovery
target 2/2. Zig version is 0.16.0.
