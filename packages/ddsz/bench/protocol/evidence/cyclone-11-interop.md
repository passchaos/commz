# CycloneDDS 11.1.0 interop

ddsz's CycloneDDS coverage was originally verified against 0.10.5 from ROS 2
Humble. CycloneDDS 11.1.0 (commit `179ae6fe82c9954c73aa5e31bd28f994a853dcf1`)
was built from source on this host and the same scripts were re-run without
protocol changes.

## Build

```sh
git clone --depth 1 --branch 11.1.0 \
  https://github.com/eclipse-cyclonedds/cyclonedds.git /tmp/cyclonedds-11
cmake -S /tmp/cyclonedds-11 -B /tmp/cyclonedds-11/build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX=/tmp/cyclonedds-11/install \
  -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF
cmake --build /tmp/cyclonedds-11/build -j4
cmake --install /tmp/cyclonedds-11/build
```

`BUILD_DDSPERF` and `BUILD_IDLC` are on by default; the C API used by the
fixtures is unchanged.

## Results

| Path | Command | Result |
| --- | --- | --- |
| SPDP | `CYCLONE_PREFIX=/tmp/cyclonedds-11/install tools/interop/run_spdp_interop.sh 65 4` | PASS, Cyclone discovered the ddsz participant |
| XCDR2 final types | `CYCLONEDDS_PREFIX=/tmp/cyclonedds-11/install tools/interop/run_cyclone_xcdr2_interop.sh 63 5` | PASS both directions, `wrong=0`; XCDR1 reader did not match an XCDR2-only writer |
| 100 KiB fragmentation | `CYCLONEDDS_PREFIX=/tmp/cyclonedds-11/install tools/interop/run_cyclone_large_interop.sh 64 5` | PASS both directions, `wrong=0` |
| Runtime dynamic TypeInformation | `CYCLONE_PREFIX=/tmp/cyclonedds-11/install tools/interop/run_cyclone_dynamic_typeinfo_interop.sh 66 5` | PASS both directions, `wrong=0`, strict `DISALLOW_TYPE_COERCION` matching |

Observed sample counts in the two dynamic directions were 298 received by
ddsz (`wrong=0`) and 201 received by Cyclone (`wrong=0`). The large-sample
runs received 238 samples on the Cyclone side and 393 on the ddsz side, both
with `wrong=0`.

## Performance spot check

The same `ddsperf` commands as `bench/RESULTS.md` were run once per size
against the 11.1.0 build (same host, `SharedMemory/Enable=false`):

| Path | CycloneDDS 11.1.0 |
| --- | --- |
| 256 B best-effort | 1.19-1.27M samples/s (2437-2454 Mb/s), ~2% receiver loss |
| 1 KiB best-effort | 1.05-1.06M samples/s (8636-8708 Mb/s), ~10% receiver loss |
| 4 KiB best-effort | 779-783k samples/s (25531-25646 Mb/s), ~5% receiver loss |
| reliable ping/pong | p50 9.78-9.87 us, p99 10.6-11.3 us, min 6.8-9.1 us, ~49-50k round trips/s |

These are within the 0.10.5 range and do not change the ddsz lead. The
throughput and latency runs are single representative runs, not the five-run
medians used for the main tables.

## Notes

- The host's `/nav_env/conf/cyclonedds.xml` still contains the pre-11
  `SharedMemory/Enable` and `SharedMemory/LogLevel` elements, so Cyclone
  prints deprecation warnings. They do not affect the UDP interop.
- ddsz intentionally does not implement shared-memory transport; all of the
  above runs use UDP loopback.
- No ddsz source change was needed for 11.1.0. The scripts and fixtures are
  the same ones used for 0.10.5.
