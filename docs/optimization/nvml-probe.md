# NVML probe correctness

The adapter uses the `nvmlDeviceGetPciInfo_v3` C layout: a 16-byte legacy bus ID,
five u32 fields, then the full 32-byte bus ID. The former same-sized struct put
the full bus ID first, producing incorrect domain/bus/device values. An
independent C probe against `/usr/local/cuda/include/nvml.h` confirms size 68,
domain offset 16 and full bus-ID offset 36. The regression fills those C byte
offsets directly and verifies the public GPU identity fields.

Probe allocation now owns the temporary GPU name until the bus-ID allocation
succeeds. The original failure run detected one leaked name when that second
allocation failed. The repaired allocation-failure check completes without a
leak. Known unsupported/missing-driver/version-mismatch statuses have distinct
errors; permission and unknown errors continue to fail. The optional hardware
probe reports a skipped test for those specific unavailable runtime conditions.

Device Debug and ReleaseFast each pass 13 tests with two skips. The new NVML
hardware skip is explicitly DriverVersionMismatch: this host's NVML library
reports `13.595.113`, while its kernel driver is a custom TempVersion build on
`r595_00`; initialization returns status 18. An independent CUDA probe succeeds,
reports driver API 13020 and finds one device. The actual NVML hardware probe
therefore remains unqualified on this host. No system driver was changed.

Before/after logs, source hashes, the C layout probe and bounded host metadata
are under `evidence/nvml-probe/`. `0c50715` completed commit/pull/reverification/
push. Post-pull Debug and ReleaseFast each again pass 13 with two skips.
Generation changes were saved separately for this commit and will resume after
the acceptance record is synchronized.
