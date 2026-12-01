# Positive ACK interval conversion

The previous Config.ack_interval_us conversion clamps microseconds to
1–1000000, multiplies by 1000, then casts to i64. The constrained integer
result overflows during multiplication before the cast: the standalone
reproduction in ack-interval-before.log crashes at 2000 microseconds. A
one-second configuration also exposed this through Participant.init while
constructing an application receive deadline regression.

reader/ack_interval.zig casts the clamped value to i64 before multiplication.
It preserves the existing one-microsecond minimum and one-second maximum,
including the full u64 configuration range. Participant.init uses this
single conversion helper.

ack-interval-after.log passes both meaningful boundary tests: 1000, 2000,
10000 and 1000000 microseconds, plus zero, one and maximum-u64 clamping.
The default 1000-microsecond result remains 1000000 nanoseconds. No
protocol settings or benchmark accounting gates change.

    zig test src/dds/reader/ack_interval.zig
