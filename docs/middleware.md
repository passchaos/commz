# Unified middleware topics

`Middleware` selects `.local`, `.dds` or `.ros2`. All three provide raw
publication, send loans, received views and batches. Typed topics use ddsz CDR.
Destroy topics before their Middleware; finish every loan and received view
before destroying its topic. Loans and views are move-only owners: copying a
Zig value does not acquire another reference.

## Opening endpoints

`createRawPublisher` and `createRawSubscriber` allocate one endpoint.
`createRawTopic` and `createTypedTopic` use `TopicSpec.role`, which defaults
to `.duplex`. Equal local topic names in one Middleware share a mapping.
Other processes can join through `registry_dir` or `broker_path`. Drive `step`
periodically to refresh broker registrations. A local creator retires its
registration after its last endpoint in that Middleware closes. Existing
peers hold their own mappings. Serialize endpoint creation and destruction on
one Middleware instance.

ROS 2 relative names resolve against the node namespace. DDS and ROS 2 facade
instances bind IPv4 unicast and join multicast on loopback by default. Pass
`Options.interface_ip` with the desired address for external RTPS peers.
The wildcard address selects the interface on the multicast route.

| Behavior | Local | DDS / ROS 2 |
| --- | --- | --- |
| Backpressure | IPC `overflow` and bounded queue or arena. | DDS history, reliability and resource limits. |
| Writable loan | Shared block. | Shared block when eligible, with heap fallback for `loan`. |
| Reactor | Application refreshes broker registrations with `step`. | Background or caller-driven participant. |

## Sending a loan

```zig
var loan = try topic.loan(4);
defer loan.discard();
@memcpy(loan.payload[0..4], "ping");
try topic.publishLoan(&loan, 4);
```

`loan(max_payload)` reserves writable storage. Local IPC rejects a size larger
than its block. DDS and ROS 2 can return a heap-backed loan when native SHM is
unavailable. `tryLoan(max_payload)` only probes native storage and returns null
instead of allocating a heap fallback. `publishLoan` rejects another topic's
loan. A size error or `WouldBlock` leaves the loan available for retry or
discard; terminal backend failures may consume it. Discard is idempotent.

## Receiving a view

```zig
if (try topic.takeView()) |received| {
    var view = received;
    defer view.release();
    consume(view.payload(), view.info);
}
```

A view remains valid across subsequent takes. Large IPC payloads keep their
shared block; inline bytes are stored inside the view. DDS and ROS 2 use their
native borrowed/loaned receive path. `info` contains optional source timestamp,
sequence number and publisher GID, plus the DDS valid-data flag. Release is
idempotent. The existing `take(allocator)` API returns an owned payload copy.

## Batches and typed messages

`publishBatch(payloads)` returns the accepted prefix length. An error may
follow partial publication. Use `publishBatchProgress(payloads, &accepted)`
to obtain the writer-accepted prefix on success and error, then retry
`payloads[accepted..]`. Subscriber delivery is measured separately.
`takeBatch(out_views)` fills caller-provided storage and returns its populated
length; release every populated view. Do not overwrite active views with a new
batch. An error releases the prefix acquired by that call. Local IPC sends
large records with native loan/ring batches. DDS/ROS 2 publication uses
`writeBatch`; received batches hold independent sample views. Their queued/heap
receive paths retain the DDS library's allocation behavior.

Fixed-size `TypedTopic(T).publish` encodes directly into native loan storage
when available. Other messages reuse the topic's encoding buffer, avoiding
encoding allocations after capacity has warmed. Serialize calls on one typed
publisher. Typed takes decode from a view without an intermediate payload copy.
Variable-length decoded fields are caller-owned and can be released with
`ddsz.cdr.freeDecoded(T, &value, allocator)`.

## Scheduling and memory limits

DDS/ROS 2 start their reactor by default. Set `Options.start_reactor = false`
to drive discovery, timers and receive with `Middleware.step(timeout_ms)`.
With a reactor active, Middleware steps poll caller-side user data and leave
the control loop to that reactor. `app_thread_data_poll = false` gives receive
control to the reactor, or to complete explicit steps when no reactor runs.

`Options.local_ipc_options` configures the DDS/ROS 2 registry directory, payload
limit, complete per-topic VMA limit, total native mapping budget, zero-copy
threshold, lean mode and dynamic growth. `dds_local_ipc` and `ros2_local_ipc`
remain their respective switches. Admission includes headers, metadata and
page rounding; insufficient native budget preserves RTPS fallback. ROS 2
ContextOptions also exposes these settings directly.

For local topics, `TopicSpec.max_mapping_bytes` bounds creation and registry
attach. `spsc` requires exactly one publisher/subscriber; `track_stats = false`
disables shared statistics updates. A volatile SPSC topic with one block,
KEEP_ALL and block overflow uses the direct one-block handoff.

Topic creation validates the common QoS before allocating backend endpoints.
Invalid zero durations and history depth return the same errors on all three
backends. Durations too large for RTPS's finite seconds use its infinite
sentinel, preventing integer-conversion traps in DDS/ROS 2 adapters.
