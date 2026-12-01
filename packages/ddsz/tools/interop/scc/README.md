# SCC TypeObject verification

DDS-XTypes 1.3 section 7.3.4.9.2 specifies an XCDR2 little-endian
`TypeObjectSeq` for the component hash. The input includes the sequence
DHEADER, count, alignment before each TypeObject, and SCC references with a
zero component hash. `StronglyConnectedComponentId` is APPENDABLE and has its
own DHEADER inside the TypeIdentifier.

The independent oracle uses FastDDS 3.6.2 commit
`39303846fb8534ef69fa65f9fa4bcc9e6a7c995a` and Fast-CDR 2.5.0 commit
`1d6ceb8b570a3c8239c1134e77fe84ad97c833d2`. It constructs the public SDK IDL
objects directly and serializes one-, two- and nine-member components, including non-aligned
member boundaries.
`src/dds/xtypes/testdata/scc/` contains final and placeholder sequences,
component hashes, member TypeObjects and standalone identifiers.

```sh
tools/interop/scc/check_oracles.sh
zig build test
zig build test-integration
```

The client waits for every component member, normalizes schema-proven padding,
checks the canonical sequence hash and strongly-connected internal graph,
and projects the complete component to minimal objects. Cache insertion is
atomic across the component and rolls back if an allocation fails. Incomplete
and invalid components cannot expose individual members to matching. Corrupt
components are discarded so a later valid reply can replace them.

The UDP integration test injects the independent nine-member Complete
TypeObjects in two replies, with the root last. A one-member recursive reader
uses forced structural validation to compare the different SCC identifiers
and receives a sample only after the full component is resolved. The oracle
exercises the official SDK serializer; it does not use FastDDS's dynamic
factory, whose SCC TypeIdentifier branch returns no constructed type in this
pinned SDK. CycloneDDS 0.10.5's IDL compiler did not finish the recursive fixture
within 71 seconds and produced no C/header contents, so it is not used as the
recursive-generation oracle.

Components are bounded to 64 members and canonical inspection to 128 hash
references per object. Conversion retains the existing 16 KiB Minimal object
limit. Annotation TypeObjects and builtin/custom annotation layouts are handled by the
shared annotation parser; see `tools/interop/annotations/README.md`. Unknown
nonempty extended annotation value payloads remain unsupported.

Validated on 2026-11-25: SDK oracle regeneration passed; 396 unit tests passed
with one skipped (including the owning module's UDP wire integration), and
210/210 package integration tests passed. Allocation failure leaves zero
partial component members; a corrupted component can be replaced by a later
valid reply. Nested assignability rejects different SCC member indices with
incompatible uint32/uint16 layouts despite their shared component hash.

The release library/tools build passed. FastDDS default-propagation profile
exchange passed for final and mutable samples in both directions; CycloneDDS
strict collection exchange and type-evolution gates passed. All decoded sample
checks reported zero wrong values.
