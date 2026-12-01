# Annotation TypeObject interoperability

The converter accepts Complete and Minimal annotation TypeObjects. It
preserves parameter flags, type identifiers and literal default values;
Complete names become four-byte name hashes and parameters are reordered by
those hashes for the Minimal representation.

Applied annotations are parsed in type details, member details, aliases,
collection elements and union discriminators. Builtin type annotations use
the verbatim layout; builtin member annotations use unit, min, max and hash-id
optionals. Custom annotation identifiers and parameter values are walked with
DHEADER and string/count bounds. Canonical hashing normalizes only padding
proved by those layouts and records annotation identifier references for SCC
verification.

The independent byte oracle uses FastDDS 3.6.2 commit
`39303846fb8534ef69fa65f9fa4bcc9e6a7c995a` and Fast-CDR 2.5.0 commit
`1d6ceb8b570a3c8239c1134e77fe84ad97c833d2`. SDK registry-generated Minimal
objects independently verify parameter order and enum dependency remapping.
Fixtures cover boolean, byte, signed/unsigned integers, float32/64/binary128,
char/wchar, string/wstring and enum defaults, plus annotated structs, aliases
and unions.

```sh
tools/interop/annotations/check_oracles.sh
tools/interop/run_annotations_interop.sh 204 6
zig build test
zig build test-integration
```

The UDP peer uses the real SDK dynamic annotation API to apply a custom
annotation on both the topic type and its first member. The annotated and
unannotated types have equal Minimal hashes and different Complete hashes.
Final and mutable exchanges use the explicit Fast-CDR collection profile,
forced structural validation and disabled type widening. Builtin transports
are disabled, UDPv4 is selected, and data sharing is off.

Verified on 2026-11-25: independent fixture regeneration, release library/tools
build, 401 unit tests (one additional test skipped), 210/210 integration tests,
annotated final/mutable exchange in both UDP directions, ordinary FastDDS
profile exchange and strict CycloneDDS collection exchange all passed. Each
annotated ddsz subscriber received 49 valid samples, each SDK subscriber 50;
25 empty samples were received and no wrong values were observed.

Annotation parameter and application sequences are bounded to 128 entries;
annotation literal strings are bounded to 128 code units. Unknown nonempty
ExtendedAnnotationParameterValue payloads remain unsupported. TypeObject
canonicalization retains the existing object/reference bounds.
