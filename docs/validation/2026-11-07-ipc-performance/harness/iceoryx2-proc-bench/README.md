# iceoryx2 cross-process benchmark harness

This is evidence tooling for the commz/iceoryx2 comparison, not part of the
commz build. It measures the same ping-pong and throughput shapes as the commz
benchmark, but with the parent and child in **separate processes** using
iceoryx2's `ipc::Service`.

Build (adjust the `iceoryx2` path in `Cargo.toml` to your checkout):

```sh
CARGO_TARGET_DIR=/path/to/iceoryx2/target cargo build --release
```

Run:

```sh
# cross-process ping-pong, one-way latency from a total-loop timer
target/release/iceoryx2-proc-bench --payload 64 --iterations 1000000 --cpu 2

# cross-process delivered throughput (1024-sample subscriber buffer,
# safe overflow off, publisher retries on a full queue)
target/release/iceoryx2-proc-bench --mode throughput --payload 64 \
  --iterations 2000000 --cpu 2

# service/port lifecycle cost (create/open/drop; noisy on a shared host)
target/release/create_bench 100
```

The parent pins to `--cpu` and the child to `--cpu + 2`. Each run uses a unique
service prefix to avoid stale services. The ping-pong mode uses a 1-sample
subscriber buffer with safe overflow, matching iceoryx2's own
`benchmark-publish-subscribe` settings, and reports one-way latency from a
total-loop timer (not per-iteration clock reads); the throughput mode uses a
1024-sample buffer without safe overflow so every sent sample is delivered.
`create_bench` keeps the created services alive while measuring, then times
port churn and `open()` separately.
