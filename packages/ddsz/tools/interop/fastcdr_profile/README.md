# Explicit Fast-CDR container encoding

`cdr.CollectionProfile.standard` is the default. It retains OMG/CycloneDDS
XCDR2 delimiters for enum/bitmask collections and maps with non-primitive keys.
`fast_cdr_2` follows the observed Fast-CDR 2.5 container format: enum/bitmask
holders are primitive containers and map delimiters depend on the value type.
The profile affects payload encoding; it adds no RTPS parameter or QoS policy.
CDR1 uses its existing representation under either profile.

Select it when constructing typed or dynamic endpoints:

```zig
.{ .collection_profile = .fast_cdr_2,
   .qos = .{ .data_representation = 2 } }
```

For standalone codecs use `Encoder.initWithProfile`, `Decoder.initWithProfile`,
or dynamic `encodeWithProfile` / `decodeWithProfile`. The choice is explicit:
ambiguous first words are never guessed. The same reader setting reaches key
extraction, content filters and query conditions, including refreshed filters.

The standalone oracle uses Fast-CDR 2.5.0 commit
`1d6ceb8b570a3c8239c1134e77fe84ad97c833d2`. The real UDP DDS reference is
FastDDS 3.6.2, tag commit `39303846fb8534ef69fa65f9fa4bcc9e6a7c995a`.
`fastdds_peer.cpp` registers semantic TypeObjects through the SDK's dynamic
type builder and uses the public Fast-CDR C++ serializer for the sample data.
Shared-memory transports and data sharing are disabled in the peer.

The SDK's default collection element flags differ from the CycloneDDS/OMG
TypeObjects emitted by ddsz. These are distinct minimal identifiers, so the
wire gate uses ALLOW_TYPE_COERCION with `force_type_validation` and
`prevent_type_widening`; the type objects must be resolved and structurally
checked. The peer retains FastDDS default Complete type propagation.
ddsz verifies Complete hashes using the canonical serialization, normalizing
only alignment padding proved by the schema. It derives absent dependency
mappings from validated Complete objects, verifies the advertised root Minimal
hash, and retries parents after resolving dependencies. LC4
and LC5 TypeInformation headers are accepted. TypeLookup requests, replies and
retransmissions use the advertised metatraffic locators and sockets, and the
request instance name identifies the remote type server. Complete identifiers
are retained on the server request path. Zero enum flags from XTypes 1.2
use final enum assignability with strict literal checks.

Identical-type DISALLOW gates remain covered by the standard
CycloneDDS collection and autoid scripts.

Fast-CDR 2.5's automatic mutable map header can retain a string key's length
hint and emit LC5 for a headerless map. The peer serializes the opaque map
with an explicit long header and a zero-byte final-type boundary to clear
that stale hint using public SDK APIs. The ddsz decoder continues to enforce
the member size; it does not accept a map which exceeds its declared LC5 size.

Build the SDK using the pinned source, the existing Asio/tinyxml2 submodules,
the installed foonathan-memory package, and a PIC-enabled Fast-CDR library:

```sh
git clone --depth 1 --branch v3.6.2 --recurse-submodules --shallow-submodules \
  https://github.com/eProsima/Fast-DDS.git /tmp/ddsz-fastdds-reference
cmake -S /tmp/ddsz-fastcdr-reference -B /tmp/ddsz-fastcdr-reference/build \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DCMAKE_INSTALL_PREFIX=/tmp/ddsz-fastcdr-reference/install
cmake --build /tmp/ddsz-fastcdr-reference/build -j4
cmake --install /tmp/ddsz-fastcdr-reference/build
cmake -S /tmp/ddsz-fastdds-reference -B /tmp/ddsz-fastdds-reference/build \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF -DCOMPILE_EXAMPLES=OFF \
  -DCMAKE_INSTALL_PREFIX=/tmp/ddsz-fastdds-reference/install \
  '-DCMAKE_PREFIX_PATH=/tmp/ddsz-fastcdr-reference/install;/opt/ros/humble' \
  -Dfoonathan_memory_DIR=/opt/ros/humble/lib/foonathan_memory/cmake \
  -DTHIRDPARTY_Asio=ON -DTHIRDPARTY_TinyXML2=ON
cmake --build /tmp/ddsz-fastdds-reference/build -j4
cmake --install /tmp/ddsz-fastdds-reference/build
tools/interop/run_fastdds_profile_interop.sh 181 6
```

`src/cdr/testdata/fastcdr_profile/` retains both endian variants of final,
mutable, empty, enum-array and bitmask-holder oracle values. The unit suite
also checks the original standard profile. The integration suite exercises
typed and dynamic key caches, refreshed content filters and query predicates.

`src/dds/xtypes/testdata/fastdds_profile/` contains SDK Complete and Minimal
objects for the final/mutable sample and its enum dependency. The wire script
regenerates and compares these objects as well as the sample-byte oracles.
`src/discovery/testdata/fastdds_profile_publication.bin` is a captured SDK
publication with LC5 TypeInformation and omitted default writer reliability.
For a separately built peer, set `DDSZ_PROFILE_TOOL` to its executable path.

Complete conversion is bounded (16 levels of TypeIdentifier nesting and
16 KiB of Minimal output); pending objects/mappings are limited to 1024.
Builtin and custom annotation layouts are normalized by the shared parser. Complete SCC component verification and conversion are
handled by the sibling SCC module; see `tools/interop/scc/README.md`. Annotation
TypeObjects are covered by `tools/interop/annotations/README.md`; this gate
covers the named profile samples.

Verified at `bc8541c` on 2026-11-25 against the pinned SDK: final and mutable samples passed
in both UDP directions with forced structural type validation and type
widening disabled. Each ddsz subscriber received 49 valid samples (25 empty),
resolved the sample and enum objects, and matched one writer; each SDK
subscriber received 50 valid samples (25 empty). No wrong samples were seen.
The sample-byte and Complete/Minimal TypeObject oracle comparisons passed.
