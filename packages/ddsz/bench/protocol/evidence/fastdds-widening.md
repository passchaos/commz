# FastDDS 3.6.2 XTypes primitive widening probe

Question: does FastDDS 3.6.2 match a reader with `struct { int16 v }` to a
writer with `struct { int8 v }` under the same type name, as XTypes
assignability requires when `prevent_type_widening = false`?

Answer: no. FastDDS requires the two endpoints' minimal (or complete)
TypeIdentifiers to be equal. Primitive widening is only available inside the
DynamicData accessor API (for example `get_int32_value` on an `int8` member),
not in endpoint matching.

## Source evidence

`src/cpp/rtps/builtin/discovery/endpoint/EDP.cpp` in the v3.6.2 tree:

```cpp
static bool is_same_type(
        const dds::xtypes::TypeInformation& t1,
        const dds::xtypes::TypeInformation& t2)
{
    return (dds::xtypes::TK_NONE != t1.complete().typeid_with_size().type_id()._d()
           && t1.complete().typeid_with_size() == t2.complete().typeid_with_size())
           || (dds::xtypes::TK_NONE != t1.minimal().typeid_with_size().type_id()._d()
           && t1.minimal().typeid_with_size() == t2.minimal().typeid_with_size());
}
```

`valid_matching` calls this before QoS checks, so a widened reader never
matches even when both endpoints advertise XTypes type information. The
promotion table in `src/cpp/fastdds/xtypes/dynamic_types/TypeForKind.hpp`
(used by `DynamicData::get_*_value`/`set_*_value`) is not consulted by
discovery.

## Probe

`tools/interop/widening/widen_probe.cpp` builds two processes with the
FastDDS 3.6.2 DynamicTypes API. Both register a dynamic struct named
`WidenProbe` with one member `v`; the reader uses `int16`, the writer uses
`int8`. The probe prints `MATCHED` when `get_subscription_matched_status` /
`get_publication_matched_status` reports a peer, and the reader prints the
decoded value when a sample arrives.

Build and run:

```sh
tools/interop/widening/run_fastdds_widening_probe.sh 231
```

Observed output on 2026-11-27:

```
== widening int8 -> int16: writer=int8 reader=int16 writer_exit=10 reader_exit=10 ==
registered type name='WidenProbe'
NO_MATCH after 6000ms
registered type name='WidenProbe'
NO_MATCH after 8000ms
== control int16 -> int16: writer=int16 reader=int16 writer_exit=0 reader_exit=0 ==
registered type name='WidenProbe'
MATCHED current_count=1 at_ms=200
...
registered type name='WidenProbe'
MATCHED current_count=1 at_ms=700
SAMPLE valid_data=1 instance_state=1 ...
decoded kind=3 int16 rc=0 v=-5
RECEIVED samples=3
FastDDS 3.6.2 widening probe: PASS
```

The control confirms the probe itself is sound: identical int16 types match
and deliver `-5`. The widening case never matches on either side.

## Consequence for ddsz

Primitive widening is not a parity gap against FastDDS 3.6.2 or CycloneDDS
0.10.5. ddsz implements it for final structs whose members are primitives,
sequences/arrays/maps of primitives, nested final structs, string8/string16 or
identical enum types, between peers that advertise
`ddsz.type_coercion=flat_primitive_v1` (flat structs),
`ddsz.type_coercion_v2=primitive_collections_v1` (primitive collections),
`ddsz.type_coercion_v3=nested_structs_v1` (nested final structs),
`ddsz.type_coercion_v4=strings_v1` (string members) and
`ddsz.type_coercion_v5=enums_v1` (identical enums). Key members keep
identical types and relative order, so the writer KeyHash remains valid;
non-key members may widen. The writer-typed payload is transcoded into the
reader layout on the receive path, so typed readers, dynamic readers and
content filters all see the local layout. Peers without the capability
(including FastDDS and CycloneDDS) keep the strict type-id rule, so no phantom
matches are created.
