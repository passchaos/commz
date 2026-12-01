# XTypes member-id oracles

`run_autoid_interop.sh` checks the checked-in Zig fixture against the IDL
compiler, regenerates the TypeObject/TypeInformation and payload references,
and exchanges reliable XCDR2 samples with CycloneDDS in both directions.
Both readers require `DISALLOW_TYPE_COERCION` and type validation.

The independent references use CycloneDDS 0.10.5 `idlc` and its CDR stream
writer from `/opt/ros/humble`. The local reference source used for the
annotation rules is `/tmp/cyclonedds-src` at `2cdd114`.

- `Hashed.idl`: hash member ids and nested mutable structs in a fixed array.
- `Ids.idl`: hash union ids, module policy inheritance, mixed explicit and
  sequential ids, `@hashid` metadata, and reordered mutable members.
- `extract_oracles.py`: extracts the root minimal/complete TypeObjects and
  TypeInformation directly from `idlc` output.
- `payload_oracle.c`: writes unpadded XCDR2 sample bodies in both byte orders
  using CycloneDDS's stream writer.
- `generated_test.zig`: compiles newly generated structs/unions and compares
  their minimal/complete TypeObjects and TypeInformation with CycloneDDS.
- `src/dds/xtypes/autoid_tests.zig`: compares the ddsz objects and encoded
  bytes with these references and decodes the same bodies through both
  borrowed and owned data paths.

The binary fixtures live in `src/dds/xtypes/testdata/autoid/`. Regenerate them
from the repository root with:

```sh
mkdir -p /tmp/ddsz-autoid-oracle
for name in Hashed Ids; do
    /opt/ros/humble/bin/idlc -o /tmp/ddsz-autoid-oracle tools/interop/autoid/$name.idl
    python3 tools/interop/autoid/extract_oracles.py /tmp/ddsz-autoid-oracle/$name.c \
        src/dds/xtypes/testdata/autoid
done
gcc -O2 -I/opt/ros/humble/include -I/tmp/ddsz-autoid-oracle \
    tools/interop/autoid/payload_oracle.c /tmp/ddsz-autoid-oracle/Hashed.c \
    /tmp/ddsz-autoid-oracle/Ids.c -L/opt/ros/humble/lib -lddsc \
    -Wl,-rpath,/opt/ros/humble/lib -o /tmp/ddsz-autoid-oracle/payload-oracle
/tmp/ddsz-autoid-oracle/payload-oracle src/dds/xtypes/testdata/autoid
zig build test
tools/interop/run_autoid_interop.sh 170 6
```

The nested-array sample distinguishes the array delimiter from each mutable
element's own delimiter. Mutable DHEADER lengths exclude final padding;
following members supply their own alignment, and the top-level writer records
final padding in the encapsulation options.

Mutable unions and multiple labels remain outside CycloneDDS 0.10.5 `idlc`'s
supported generator surface. The mutable union header/id agreement is checked
by a local regression; the final hash union's metadata and payload are checked
against CycloneDDS.

Verification on 2026-11-25: `zig build` succeeded; unit tests passed 356 with
one skipped, and integration tests passed 207/207. All 365 ROS 2 Humble IDL
files compiled. The generated-code oracle test passed, and strict reliable
autoid exchange received 49 correct samples in ddsz and 47 in CycloneDDS,
with zero wrong samples in either direction.
