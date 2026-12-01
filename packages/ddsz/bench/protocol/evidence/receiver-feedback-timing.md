# Receiver feedback timing diagnostics

The production baseline is 53bde96. The relay now records monotonic receive
and forwarding times, GUID prefixes, complete HEARTBEAT ranges and requested
bitmap values. Its parser and UDP tests verify unchanged datagram forwarding.

fragment-timing-before.json retains ten ordinary FastDDS 16-sample/64-KiB
fragment-loss runs: all passed at 45–51 ms. The earlier 3.04-second outlier
did not reproduce in these ten attempts. The initial-sample-loss-before and
initial-sample-fragment-loss-before datasets retain additional successful
whole-initial-sample and mixed-loss probes.

whole-feedback-loss-before.json exposed a relay startup handoff issue. One
FastDDS attempt did not exercise the requested feedback loss, and remains
marked failed. Early requests could leave directly for the SDK before the
benchmark redirected its writer locator. This dataset is not evidence that
feedback loss is handled promptly.

The benchmark now sends a separate readiness marker after matching and
redirecting feedback. With --wait-ready the relay queues SDK user datagrams
until it receives that marker from the actual reader socket. The queue is
limited to 4 MiB and 4096 datagrams. SDK RTPS datagrams remain unchanged; the
marker is confined to the test harness. Timings include any handoff delay.

whole-feedback-ready-before.json applies the stronger, fully observed case:
two samples, all three initial ranges of RTPS sequence one dropped, then
the first two ACKNACK datagrams requesting that sequence dropped. Both
FastDDS attempts passed complete delivery and both unchanged ACK barriers,
but took 3.008/3.006 seconds. CycloneDDS completed at 43.2/41.9 ms.
The packet timestamps show early lost requests followed by a long interval
until the next ordinary writer HEARTBEAT. This identifies missing local
whole-sample feedback rescheduling as a concrete receiver recovery gap.

All payload checks, unique delivery, data/end-marker ACKs, timeout gates,
CPUs 12/13, UDPv4 transport and shared-memory/data-sharing exclusion remain
in force. All probes and packet logs are retained. No throughput metric is
assigned to these relay diagnostics.
