# Cross-vendor interop after the send-path changes

The scatter/gather fragment send (scatter-send.md) and the ACK piggyback
(keep-last-ping.md) changed the user-data send path. These runs re-verify the
cross-vendor paths that the two-process three-engine benchmark cannot cover:
real FastDDS and CycloneDDS peers on the other end of the wire.

Environment: HEAD a4b2d6e, `zig build` (Debug library) for `ddsz-tool`,
FastDDS 2.6.11 and CycloneDDS 0.10.5 from ROS 2 Humble, UDP loopback unless
noted. Commands are the checked-in `tools/interop/run_*` scripts.

| Check | Direction | Result |
| --- | --- | --- |
| Cyclone 100 KiB reliable (`run_cyclone_large_interop.sh 180 10`) | Cyclone sub <- ddsz pub | 639 samples, wrong=0, PASS |
| | ddsz sub <- Cyclone pub | 893 samples, wrong=0, PASS |
| FastDDS basic (`run_fastdds_interop.sh 181 8`) | FastDDS sub <- ddsz pub | 404 samples, PASS |
| | ddsz sub <- FastDDS pub | 597 samples, wrong=0, PASS |
| FastDDS disable_positive_acks (`run_fastdds_positive_acks_interop.sh 182 8`) | ddsz writer -> FastDDS reader | PASS |
| | FastDDS writer -> ddsz reader | 596 samples, wrong=0, PASS |
| FastDDS wait_for_acknowledgments (`run_fastdds_wait_ack_interop.sh 183 8`) | FastDDS writer <- ddsz reader | 8 rounds, p50 999 us, PASS |
| FastDDS TCP (`run_fastdds_tcp_interop.sh 184 8`) | FastDDS sub <- ddsz pub | 337 samples, PASS |
| | ddsz sub <- FastDDS pub | 493 samples, wrong=0, PASS |
| FastDDS IPv6 (`run_fastdds_ipv6_interop.sh 185 8`) | FastDDS sub <- ddsz pub | 302 samples, wrong=0, PASS |
| | ddsz sub <- FastDDS pub | 447 samples, wrong=0, PASS |

The fragmented Cyclone runs exercise the scatter path with a foreign peer; the
TCP runs exercise the copied fallback; the IPv6 runs exercise `sendmsg` with
IPv6 destinations. The disable-positive-acks and wait-for-acknowledgments runs
exercise the deferred ACK bookkeeping that changed in keep-last-ping.md.

## Type-system, keyed and content-filter checks

The same HEAD also re-ran the type-system and filtering interop scripts:

| Check | Direction | Result |
| --- | --- | --- |
| FastDDS keyed (`run_fastdds_keyed_interop.sh 190 8`) | ddsz pub -> FastDDS sub | 1185 samples, dispose/unregister PASS |
| | FastDDS pub -> ddsz sub | 1193 samples, dispose/unregister PASS |
| FastDDS content filter (`run_fastdds_content_filter_interop.sh 191 8`) | ddsz filtered readers | 596 samples, wrong=0, PASS |
| FastDDS dynamic types (`run_fastdds_dynamic_interop.sh 192 8`) | ddsz dynamic sub | 595 samples, PASS |
| | FastDDS sub <- ddsz dynamic pub | 395 samples, PASS |
| Cyclone mutable (`run_mutable_interop.sh 193 8`) | both directions | 70 / 65 samples, wrong=0, PASS |
| Cyclone optional (`run_optional_interop.sh 194 8`) | both directions | 69 / 67 samples, wrong=0, PASS |
| Cyclone union (`run_union_interop.sh 195 8`) | both directions | 69 / 67 samples, wrong=0, PASS |

The keyed runs cover keyed samples plus dispose and unregister; the dynamic
runs cover comptime and runtime `DynamicData` in both directions; the mutable,
optional and union runs cover the XCDR2 type-system forms against CycloneDDS.

## Reproduce

    ./tools/interop/run_cyclone_large_interop.sh 180 10
    ./tools/interop/run_fastdds_interop.sh 181 8
    ./tools/interop/run_fastdds_positive_acks_interop.sh 182 8
    ./tools/interop/run_fastdds_wait_ack_interop.sh 183 8
    ./tools/interop/run_fastdds_tcp_interop.sh 184 8
    ./tools/interop/run_fastdds_ipv6_interop.sh 185 8
    ./tools/interop/run_fastdds_keyed_interop.sh 190 8
    ./tools/interop/run_fastdds_content_filter_interop.sh 191 8
    ./tools/interop/run_fastdds_dynamic_interop.sh 192 8
    ./tools/interop/run_mutable_interop.sh 193 8
    ./tools/interop/run_optional_interop.sh 194 8
    ./tools/interop/run_union_interop.sh 195 8
