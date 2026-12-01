# XCDR collection conformance and performance

The codec supports XCDR2 DHEADER framing for non-primitive sequences and maps,
and mutable collection length codes 5, 6 and 7. Primitive collections retain
their count and scalar layout. Both typed and dynamic decoders enforce the
delimiter boundary before decoding elements. Bounded typed sequences/maps
reject values above their declared bound.

The independent byte fixtures in `src/cdr/testdata/collections/` come from:

- CycloneDDS 0.10.5 `idlc` and its CDR stream writer from `/opt/ros/humble`.
  Reference source: `/tmp/cyclonedds-src`, commit `2cdd114`.
- Fast-CDR 2.5.0, commit `1d6ceb8b570a3c8239c1134e77fe84ad97c833d2`.
  The public C++ API produces the standalone scalar/aggregate collection
  fixtures, including both byte orders and binary128 on this aarch64 host.

`Collections.idl` exercises integers, strings, structs, enums, nested
sequences and arrays as sequence elements, plus empty values. Its final and
mutable topics exchange empty/nonempty values in both directions with strict
type equality and reliable XCDR2 delivery. `generated_test.zig` checks the
generated minimal/complete TypeObjects and TypeInformation against CycloneDDS.
Generated named structs, enums, unions, bitmasks and bitsets retain their
qualified IDL name as `xtypes_type_name`, so nested complete TypeObjects use
the protocol name independently of the Zig module importing the declaration.

`Maps.idl` uses the Entry-sequence mapping specified by DDS-XTypes 1.3
section 7.4.1.1.4. Primitive key/value maps use the plain count/pair layout;
other maps use a delimiter around the equivalent count/pair sequence.
Fast-CDR 2.5.0's direct `std::map<string, uint32>` serializer omits that
delimiter because its overload selects framing using the mapped value alone.
Its enum-vector overload also omits the non-primitive delimiter. The vendor
outputs are retained separately; they do not prove XCDR2 interoperability for
these cases. The default codec follows the OMG/CycloneDDS layout. CDR1 map
interoperability is covered by `run_fastdds_map_interop.sh`.

Build the pinned Fast-CDR reference and run the wire gate:

```sh
git clone https://github.com/eProsima/Fast-CDR.git /tmp/ddsz-fastcdr-reference
git -C /tmp/ddsz-fastcdr-reference checkout 1d6ceb8b570a3c8239c1134e77fe84ad97c833d2
cmake -S /tmp/ddsz-fastcdr-reference -B /tmp/ddsz-fastcdr-reference/build \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
  -DCMAKE_INSTALL_PREFIX=/tmp/ddsz-fastcdr-reference/install
cmake --build /tmp/ddsz-fastcdr-reference/build -j4
cmake --install /tmp/ddsz-fastcdr-reference/build
tools/interop/run_collections_interop.sh 173 6
```

The performance harness compares `uint32 + sequence<uint64> + uint32` samples
from commit `e6615d5`, the current codec, and Fast-CDR 2.5.0. It verifies every
serialized byte before timing, uses malloc-backed owned decoding and exactly
preallocated encoder buffers, pins runs to one CPU, rotates engine order and
retains five runs per point. It measures codec cost, separately from DDS
discovery, transport and application scheduling.

```sh
RESULTS_PATH=/tmp/ddsz-collections-bench.json \
  tools/interop/collections/run_codec_bench.sh
```

The scalar send path copies contiguous native scalar storage, and reverses
elements for the opposite byte order. Plain scalar structs reserve their
whole body once while serializing fields in IDL order, independently of Zig
struct layout. Existing writer allocation and encoding APIs remain usable.

Measured on 2026-11-25 on CPU 13 of the aarch64 development host.
Numbers are median nanoseconds per sample; full byte equality passed at all points.

| u64 elements | Operation | e6615d5 | ddsz | Fast-CDR 2.5 |
| --- | --- | ---: | ---: | ---: |
| 32 | encode | 164.37 | 15.61 | 25.53 |
| 32 | decode | 40.43 | 21.15 | 39.81 |
| 128 | encode | 579.06 | 25.94 | 37.11 |
| 128 | decode | 114.94 | 32.69 | 58.14 |
| 512 | encode | 2306.86 | 78.83 | 72.15 |
| 512 | decode | 435.68 | 91.89 | 135.36 |
| 4096 | encode | 17422.84 | 439.79 | 455.32 |
| 4096 | decode | 3991.55 | 456.39 | 706.49 |

The 128-element encoding case improves about 22x over the saved baseline and
is about 1.43x faster than Fast-CDR. Owned decoding is faster at all four
measured sizes. The 512-element encode case remains about 9% slower than
Fast-CDR; these measurements do not establish an overall DDS performance lead.
Every timing run and the source fingerprint are retained in `benchmark-results.json`.

Final verification on 2026-11-25: the library/tools built successfully, unit
tests passed 370 with one skipped, integration tests passed 207/207, and all
365 ROS 2 Humble IDL files compiled. Generated TypeObjects/TypeInformation
matched CycloneDDS exactly. Strict reliable XCDR2 exchange passed in both
directions for both final and mutable topics: ddsz received 49 samples
(25 empty), CycloneDDS received 47 samples (24 empty), with zero wrong samples.
