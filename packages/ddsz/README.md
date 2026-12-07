# ddsz

A DDS/RTPS implementation written in Zig, targeting the strongest protocol
implementation available: full wire-level interoperability with FastDDS,
CycloneDDS and other OMG DDS implementations, with a zero-copy receive path and
a low-allocation send path.

The DDS protocol itself remains the focus: RTPS 2.5 framing, CDR
serialization, SPDP/SEDP discovery, reliable and best-effort data delivery over
UDP and TCP. Same-host user data can additionally take a shared-memory fast
path through the sibling `packages/ipc` and `packages/discovery` packages.

## Same-host IPC acceleration

Set `Config.local_ipc = true` on both peers (and optionally
`local_ipc_registry_dir`) to publish user data into a per-topic shared-memory
IPC topic. Matched readers with a confirmed same-host IPC subscription receive
the sample through `packages/ipc`; other destinations use normal RTPS. Both ends must enable the option and share the IPC registry directory
(default `/tmp/commz-ddsz-<uid>-<domain>`).

- The fast path covers single writes (`writeUserSample` / `writeUserInline`,
  including related-sample-identity inline QoS) and `writeBatch`.
- Reliable writers keep their history on the RTPS side. Local readers send a
  cumulative ACKNACK after draining the IPC ring, so acknowledged history is
  released and `waitForHistorySpace` unblocks without heartbeats on the data
  path. Reliable samples that also arrive over UDP are deduplicated through the
  same receive window.
- Block size follows the writer's XTypes `type_max_size` when known;
  otherwise `Config.local_ipc_max_payload` (default 64 KiB) is used.
  `Config.local_ipc_block_budget` (default 64 MiB) caps one complete topic
  mapping, including headers/rings and actual page rounding. The IPC ring
  depth is capped independently of DDS history. `local_ipc_total_budget`
  (default 256 MiB per bus) includes all active/retired mappings and wake
  targets; rejected admission keeps RTPS fallback available.
- `local_ipc_grow = true` enables power-of-two segment growth for single-writer
  topics. Loans/views keep their captured mapping alive across migration;
  maintenance releases retired maps after their last local pin/token returns.
  `Bus.memoryStats()` reports current/peak VMA bytes and retired generations.
  The admission budget includes simultaneous old/new generations.
- Protected writers (DDS-Security) stay on the encrypted RTPS path; the local
  bus is plaintext.
- A participant with `local_ipc` creates a tiny wake topic. Readers register
  it in the registry directory, writers bump the reader's shared futex word
  after a publish, and a dedicated wake thread drains the IPC topics and
  signals the participant eventfd. A reactor blocked in `ppoll` therefore
  wakes immediately, and threaded consumers measured p50 14 us (was 1056 us
  before the wake channel; UDP is 7 us). The wake thread starts with `start()`
  and stops with `stop()`; applications that drive `step` themselves do not
  need it.
- Cross-process runs share the registry directory and both processes must
  enable `local_ipc`. Two-process measurements at 64 B batch-32 delivered
  9.0-10.6M samples/s versus 7.5M over UDP; round-trip latency is 13.6-16 us
  versus 8.2 us for loopback UDP because the wake thread adds one scheduling
  hop per direction (see `bench/RESULTS.md`).
- `writeBatch` packs the whole batch into batch envelopes, so one IPC loan and
  ring push covers many samples, and the reader queues each envelope under one
  participant lock. Shared memory now wins for every measured batch size
  (64 B: 11.95M vs 4.15M samples/s; 4 KiB: 4.28M vs 991k; see
  `bench/RESULTS.md`).
- Payloads at or above `local_ipc_zero_copy_threshold` (default 4 KiB) are
  delivered zero-copy: the reader queue holds the shared block and `takeLoan`
  returns slices into it, while `take`/`takeInto` copy once. Zero-copy slots
  come from a recycled pool so the queue entry stays small and steady-state
  delivery does not allocate. Measured against the copy path at 1 MiB: 20.0k
  vs 10.0k samples/s; 64 KiB batch: 345k vs 176k. Smaller payloads keep the
  arena copy because block bookkeeping costs more than the copy.
- `writer.loan(inline_qos, max_payload)` reserves a shared block up front:
  serialize into `WriterLoan.payload` and call `publish(len)` to send without
  copying the payload; `discard()` cancels an unused loan. Fallback payload
  reads finish before the native block transfers to readers. An old-generation
  loan retains its original bytes for RTPS fallback and cancellation. When the local bus
  is inactive or the sample does not fit, the loan falls back to a heap buffer
  and the normal write path. `throughput-loan` measured 64 KiB publishes at
  985k samples/s versus 261k for `write` (3.8x), and 1 MiB transport overhead
  at about 1.2 us per sample (payload production excluded).
- `TypedWriter(T).write` uses the loan path automatically when `local_ipc` is
  enabled, the type advertises `type_max_size`, and the write carries no
  content filter or explicit parameters: the CDR encoder serializes into the
  shared block through a fixed-buffer allocator. `ros2-client` typed
  publishers inherit this, so same-host ROS 2 publishes are zero-copy when
  the context enables `local_ipc`.

## Status

| Area | State |
| --- | --- |
| CDR1 codec (LE/BE, alignment, strings, sequences, comptime structs) | implemented + tested |
| CDR wide characters (IDL `wchar`/`wstring` via `cdr.WChar`/`cdr.WStr`: 16-bit code units, 32-bit element count, NUL-terminated writes with tolerant reads, XCDR2 mutable member framing, LE/BE) | implemented + tested (byte-exact CDR1/CDR2 layouts; typed writer/reader exchange under `DISALLOW_TYPE_COERCION` with `TK_CHAR16`/`TI_STRING16` TypeObjects; runtime dynamic values and bounded wstring TypeObjects) |
| CDR long double (IDL `long double` / XTypes `TK_FLOAT128`: IEEE 754 binary128, 16 bytes with 8-byte XCDR1 alignment and the XCDR2 4-byte cap) | implemented + tested (byte-exact against Fast-CDR 1.0.24 binary128 output on aarch64; typed writer/reader exchange under `DISALLOW_TYPE_COERCION` with `TK_FLOAT128` TypeObjects; runtime dynamic values) |
| XCDR2 codec (final types, opt-in via `data_representation = 2`) | implemented + tested (ddsz-to-ddsz; CycloneDDS 0.10.5 and 11.1.0 final-type interop in both directions via `tools/interop/run_cyclone_xcdr2_interop.sh`, with payload field verification) |
| XCDR2 collections (non-primitive sequence/map delimiters, nested collections, mutable length codes, typed/dynamic bounds checks and explicit container profiles) | implemented + tested (CycloneDDS/Fast-CDR byte oracles in both byte orders; standard final/mutable strict exchanges; explicit `fast_cdr_2` profile reaches keys, content filters and queries; FastDDS 3.6.2 default-propagation UDP exchanges in both directions via `tools/interop/run_fastdds_profile_interop.sh`; details in `tools/interop/fastcdr_profile/README.md`) |
| XCDR2 mutable headers (DHEADER/EMHEADER, length codes) | implemented + tested |
| XTypes type information (minimal/complete TypeObject and TypeInformation generation, nested struct, enum, union, bitmask and typedef-alias dependencies, PID_TYPE_INFORMATION LC4/LC5 parsing) | implemented + tested (byte-exact against CycloneDDS `idlc`, including unions, aliases and bitmasks) |
| XTypes annotation TypeObjects and applied annotations (literal defaults, name-hash ordering, builtin type/member layouts, custom parameter sequences) | implemented + tested (FastDDS SDK independent Complete/Minimal objects and literal bytes; canonical padding and dependency-resolution regressions; real SDK annotated final/mutable UDP exchange with forced validation via `tools/interop/run_annotations_interop.sh`) |
| XTypes TypeLookup service (getTypes request/reply, minimal and complete TypeObject serving; multi-pair replies follow CDR sequence element packing) | implemented + tested (CycloneDDS resolves ddsz types; a two-pair reply with a complete TypeObject is parsed by CycloneDDS 0.10.5, and `run_evolved_interop.sh` exercises the peer TypeLookup client path) |
| XTypes TypeLookup client (minimal/complete requests, verified caching, dependency resolution and retransmission) | implemented + tested (CycloneDDS type resolution; FastDDS 3.6.2 default Complete propagation, canonical padding normalization, Complete-to-Minimal dependency derivation and advertised Minimal hash validation; builtin metadata routing and remote type-server instance names; Complete SCC component hash/graph verification and atomic cache insertion; annotation TypeObject conversion and builtin/custom annotation canonicalization verified against SDK registry output and annotated UDP peers) |
| XTypes type consistency matching (minimal type-id equality, struct, bitset, enum, bitmask and union assignability, primitive widening for flat primitive structs, recursive nested resolution through the type-object cache, name fallback) | implemented + tested (CycloneDDS bounded-string assignability interop; a ddsz reader with a shorter nested bitset matches a writer with extra trailing bitfields; an appendable enum reader with RED/GREEN matches a writer with RED/GREEN/BLUE; a union with an evolved enum member matches and delivers data; FastDDS legacy TypeInformation is parsed and dynamic types match through the type-name fallback) |
| XTypes TypeConsistencyEnforcement QoS (`ALLOW`/`DISALLOW_TYPE_COERCION`, `ignore_string_bounds`, `ignore_sequence_bounds`, `ignore_member_names`, `prevent_type_widening`, `force_type_validation`; SEDP `PID_TYPE_CONSISTENCY_ENFORCEMENT` 0x0074) | implemented + tested (DDS defaults: coercion allowed, string/sequence bounds ignored, member names checked; strict policies reject unbounded-to-bounded, mismatched names and writer-only required members; `prevent_type_widening` and `DISALLOW_TYPE_COERCION` also disable flat primitive widening; CycloneDDS 0.10.5 interop: default bounded reader accepts an unbounded ddsz writer, DISALLOW rejects a structurally different type and accepts an identical one) |
| XTypes primitive widening (final structs whose members are primitives, sequences/arrays/maps of primitives, nested final structs, string8/string16 or identical enum types; XTypes numeric, char, byte and boolean widening table; receive-path transcoding into the reader layout before content filters, key extraction and typed/dynamic decode; `ddsz.type_coercion=flat_primitive_v1`, `ddsz.type_coercion_v2=primitive_collections_v1`, `ddsz.type_coercion_v3=nested_structs_v1`, `ddsz.type_coercion_v4=strings_v1` and `ddsz.type_coercion_v5=enums_v1` participant capabilities; key members must keep identical types and relative order; nested collections, unions, optional and extensible types stay strict) | implemented + tested (typed and runtime dynamic readers widen int8/char8 -> int16, uint32 -> uint64, sequence<int8> -> sequence<int16>, map<int8,int8> -> map<int16,int16>, nested struct members, string members with compatible bounds and identical enum members in both byte orders and XCDR1/XCDR2; keyed samples preserve the writer KeyHash and `getKeyValue`; content filters evaluate the widened layout; v1 peers keep flat-struct widening, v2 peers add primitive collections, v3 peers add nested final structs, v4 peers add strings and v5 peers add identical enums; narrowing and capability-disabled peers do not match; FastDDS 3.6.2 and CycloneDDS 0.10.5 require identical TypeIdentifiers, verified by `tools/interop/widening/run_fastdds_widening_probe.sh` and recorded in `bench/protocol/evidence/fastdds-widening.md`) |
| XTypes unions and typedef aliases (TK_UNION/TK_ALIAS TypeObjects, tagged-union CDR codec, `Alias(T, name)` wrapper) | implemented + tested (byte-exact idlc oracles; CycloneDDS union data exchange both directions) |
| XTypes custom unions (`UnionInfo` descriptor: integer or enum discriminators, multiple case labels, `default:` members, final/appendable/mutable extensibility, CDR codec and TypeObject generation) | implemented + tested (generated IDL and hand-written descriptors produce identical CDR and minimal TypeObjects; `default:` decoding, multi-label dispatch, DHEADER and mutable discriminator member-0 encoding covered; final and appendable unions interoperate with CycloneDDS 0.10.5 in both directions via `tools/interop/run_ext_union_interop.sh`) |
| XTypes bitmasks (TK_BITMASK TypeObjects, packed-struct mapping with explicit backing integer, integer CDR encoding) | implemented + tested (byte-exact idlc oracles, typed endpoint exchange) |
| XTypes bitsets (TK_BITSET TypeObjects, holder-typed bitfields, reserved bit gaps, fastddsgen wire layout, minimal-bitset assignability) | implemented + tested (TypeObject round-trip and CDR byte-exact against fastddsgen 2.1.4; FastDDS 2.6.11 bitset data exchange in both directions) |
| XTypes appendable enums (`AppendableEnum(E, name)`, IS_APPENDABLE TypeObjects, literal-set evolution) | implemented + tested (appendable enum assignability merges literal sets; ddsz-to-ddsz reader with RED/GREEN matches a writer with RED/GREEN/BLUE) |
| XTypes enum values and default literals (`@value` explicit values, `xtypes_default_literal`, `IS_DEFAULT` TypeObject flags) | implemented + tested (generated and hand-written enums produce identical TypeObjects; the default flag is parsed back) |
| XTypes maps (`Map(K, V, bound)`, plain-map TypeIdentifiers with key/value nodes, entry-count CDR encoding, sequence-bound assignability) | implemented + tested (typed endpoint exchange with string keys; map TypeIdentifier and bound rules; FastDDS 2.6.11 map data exchange in both directions) |
| XTypes arrays (1-D and multi-dimensional array TypeIdentifiers, flattened bound sequences, row-major CDR, XCDR2 delimiters for non-primitive elements in typed and dynamic data) | implemented + tested (TypeIdentifier round-trip; `[2][3]` CDR byte layout; CycloneDDS byte oracles for arrays of nested mutable structs in both byte orders; dynamic 2-D struct arrays match the typed codec in CDR1/CDR2) |
| XTypes appendable types (IS_APPENDABLE TypeObjects, XCDR2 delimiter headers, `Appendable(T)`/`AppendableNamed(T, name)` wrappers) | implemented + tested (byte-exact idlc oracles; CycloneDDS XCDR2 data exchange both directions) |
| XTypes appendable/mutable evolution (readers may add members; absent members are filled from their IDL `@default`, otherwise zero) | implemented + tested (a ddsz V2 reader with an added defaulted member receives V1 samples with the default; CycloneDDS 0.10.5 accepts the same evolution in both directions via `tools/interop/run_evolved_interop.sh`) |
| XTypes mutable types (IS_MUTABLE TypeObjects, XCDR2 PL_CDR2 encapsulation, EMHEADER member encoding with all length codes, explicit `@id` member ids via `xtypes_member_ids`, must-understand members, `Mutable(T)`/`MutableNamed(T, name)` wrappers) | implemented + tested (byte-exact idlc oracles; CycloneDDS PL_CDR2 data exchange both directions; non-sequential member ids and must-understand EMHEADER/TypeObject flags covered) |
| XTypes automatic member ids (`@autoid(HASH)` / `@autoid(SEQUENTIAL)`, enclosing-module inheritance and local overrides, mixed `@id` / `@hashid`, struct and union ids, `IS_AUTOID_HASH` and complete builtin hash-id annotations) | implemented + tested (CycloneDDS minimal/complete TypeObject and TypeInformation byte oracles; mutable payloads, reordered members, final unions and nested mutable arrays in both byte orders; strict reliable data exchange via `tools/interop/run_autoid_interop.sh`) |
| XTypes non-serialized members (`@non_serialized`, `xtypes_non_serialized`, omitted from CDR and TypeObjects) | implemented + tested (wire bytes omit the member, decode zero-initializes it, and the TypeObject has no member entry) |
| XTypes optional members (`?T` fields, IS_OPTIONAL TypeObject flags, XCDR2 presence bytes, mutable members omitted when absent) | implemented + tested (byte-exact idlc oracles; CycloneDDS XCDR2 present/absent data exchange both directions) |
| XTypes recursive types (SCC TypeIdentifiers for self-recursive and mutually recursive components, component hash over the ordered member TypeObjects, SCC-aware TypeInformation, SEDP matching and TypeLookup by hash plus length/index, coinductive structural assignability) | implemented + tested (ddsz-to-ddsz self-recursive and mutual samples; FastDDS SDK byte oracles verify SCC DHEADERs, component sequence hashes and protocol-name ordering; a nine-member Complete component resolves over UDP before a one-member recursive reader receives data; atomic cache insertion rejects partial/corrupt components; SCC member identity includes length and index) |
| Runtime dynamic types and data (`DynamicTypeBuilder`/`DynamicType`, `DynamicValue`/`DynamicData`, `DynamicWriter`/`DynamicReader`, CDR1 and XCDR2 final encode/decode for structs of primitives, strings, sequences, fixed arrays, maps, enums, tagged unions, optional members and nested structs, DDS big-endian key serialization/KeyHash with `lookupInstance`/`getKeyValue`/`dispose`/`unregister`, instance iteration, full DDS SampleInfo, `waitForData`, `takeInstance`/`readInstance`, writer/reader status getters, matched subscription/publication GUIDs and data, `waitForAcknowledgments`, `waitForHistoricalData`, `writeAt`/`disposeAt`/`unregisterAt`, `instanceHandle`/`enable`, dynamic `QueryCondition` with expression parameters and state masks (`take_w_condition`/`read_w_condition`), dynamic content filtering in both directions (reader evaluation and writer-provided PID_CONTENT_FILTER_INFO) with live parameter updates, runtime TypeInformation/TypeObject generation for struct graphs (nested structs, enums, unions, sequences, arrays and maps included) with strict type matching, type-name fallback only for descriptors outside the runtime builder's limits) | implemented + tested (byte-exact against the comptime CDR encoder and TypeObject builder; ddsz-to-ddsz round-trip and strict matching; a runtime DynamicData reader decodes FastDDS 2.6.11's dynamic `DynSample` publisher alongside the comptime reader, and a runtime DynamicData writer feeds a FastDDS dynamic subscriber, via `tools/interop/run_fastdds_dynamic_interop.sh`; CycloneDDS 0.10.5 and 11.1.0 resolve the runtime `DdszSample` TypeObject under `DISALLOW_TYPE_COERCION` and exchange samples in both directions via `tools/interop/run_cyclone_dynamic_typeinfo_interop.sh`) |
| RTPS message framing and all standard submessages | implemented + tested |
| ParameterList codec (SPDP/SEDP/inline QoS) | implemented + tested |
| UDP transport, multicast, domain port mapping | implemented + tested |
| Multicast-less UDP discovery (`multicast = false` + `initial_peers`) | implemented + tested (ddsz-to-ddsz unicast-only discovery and reliable data; no multicast sockets are opened) |
| FastDDS Discovery Server client (`Config.discovery_servers` + `discovery_server_prefixes`: unicast SPDP with the DS client properties, per-server GUID prefixes following the FastDDS `44.53.<id>...` position schema, multi-server redundancy, server-relayed PDP, reliable SPDP ACKNACK/GAP handling, endpoint discovery exchanged through the server, UDPv4/UDPv6 or FastDDS TCP server locators (`TCPv4:[address]:port`); `discovery_server_super_client` / `DDSZ_DS_SUPER_CLIENT` advertises the FastDDS SUPER_CLIENT role, which receives the server's whole discovery database) | implemented + tested (FastDDS 2.6.11 `fast-discovery-server` 1.0.0 interop in both directions, best-effort and reliable QoS, via `tools/interop/run_fastdds_discovery_server_interop.sh`; two-server redundancy and failover with `tools/interop/run_fastdds_ds_multiserver_interop.sh`; TCP discovery servers via `tools/interop/run_fastdds_ds_tcp_interop.sh`; IPv6 discovery servers ddsz-to-ddsz because the FastDDS 2.6 server binary rejects IPv6 listen addresses; SEDP is sent to the configured servers only, so the server's relevance filtering and super-client fan-out are authoritative) |
| FastDDS-compatible Discovery Server (`Config.discovery_server_mode` + `metatraffic_port`, default 11811: participant/endpoint discovery database, PDP/SEDP relay with per-client ACK/GAP tracking, heartbeats, lease expiry and dispose relay, topic-relevant endpoint filtering for normal clients, whole-database relay for SUPER_CLIENT peers, optional crash-recovery backup file via `discovery_server_backup_path` / `DDSZ_DS_BACKUP`, server-to-server peering via `discovery_server_peers` / `DDSZ_DS_PEERS`, UDPv4/UDPv6 and FastDDS-dialect TCP listeners (`tcp_port`/`DDSZ_TCP_PORT`, `tcp_only`); `ddsz-tool discovery-server`) | implemented + tested (FastDDS 2.6.11 clients in both directions via `tools/interop/run_ddsz_discovery_server_interop.sh`; ddsz clients through the same server in the integration suite; TCP-only server with FastDDS clients and TCP ddsz clients through `fast-discovery-server` via `tools/interop/run_fastdds_ds_tcp_interop.sh`; super-client fan-out, IPv6 relay, backup restore and two-server peering with clients isolated on different servers covered by the integration suite) |
| TCP transport (CycloneDDS-compatible RTPS stream framing, TCP-only participants, unicast bootstrap peers, TCPv4 locators in SPDP/SEDP, bidirectional connection reuse, reliable readers proactively connect to matched TCP writers) | implemented + tested (ddsz-to-ddsz TCP-only reliable delivery; CycloneDDS 0.10.5 TCP interop in both directions; FastDDS TCP discovery-server subscriber receives promptly instead of waiting for the writer to dial) |
| FastDDS RTCP TCP dialect (14-byte `RTCP` header, CRC, logical-port routing, bind/open/check/keep-alive control messages, `physical \| logical << 16` locator encoding, inbound dialect auto-detection) | implemented + tested (ddsz-to-ddsz FastDDS-dialect discovery and data; FastDDS 2.6.11 LARGE_DATA interop in both directions, best-effort and reliable QoS) |
| TLS 1.3 over TCP (`Config.tcp_tls`: mutual X.509 authentication, CA chain verification, encrypted RTPS stream, 16 KiB record fragmentation, sends queued until the handshake completes) | implemented + tested (ddsz-to-ddsz TCP-only discovery and reliable data over TLS; FastDDS 2.6.11 TLS interop in both directions, best-effort and reliable) |
| IPv6 locators and dual-stack traffic (kind-2 user and metatraffic unicast locators in SPDP/SEDP, IPv6 user and metatraffic unicast sockets, v6-preferred endpoint and metatraffic selection) | implemented + tested (ddsz-to-ddsz reliable delivery over ::1 including SEDP/ACKNACK over IPv6 metatraffic; CycloneDDS dual-stack discovery) |
| IPv6 multicast discovery (`multicast_v6`, link-local multicast group with interface scope, IPv6 multicast locators in SPDP, source-family reply selection) | implemented + tested (ddsz-to-ddsz IPv6-only discovery and data with IPv4 multicast disabled and zero IPv4 packets observed; CycloneDDS 0.10.5 `udp6` and FastDDS 2.6.11 UDPv6 interop in both directions over `ff02::ffff:efff:1`) |
| SPDP participant discovery | implemented + tested (CycloneDDS 0.10.5 and 11.1.0 interop verified, key-only dispose) |
| DomainParticipant listener (`Config.listener`: `on_participant_discovery`, writer/reader status and data callbacks as the final delegation fallback) | implemented + tested (alive, dispose and lease-expiry events carry a copied GUID, name, user data and locators) |
| SEDP endpoint discovery and matching | implemented + tested (CycloneDDS interop verified, QoS-change reconciliation; 1000-topic ddsz-to-ddsz scale test matches all endpoints in 15 ms and delivers 1000 samples in 8 ms; 10000 topics match in 1.3 s and deliver in 0.8 s; a late joiner at 10000 topics matches in 0.11 s; per-topic indexes and ACK coalescing keep discovery near-linear, history replay batches multiple DATA submessages per datagram, unacknowledged SEDP history is retained per peer, `Config.sedp_history_limit` defaults to 16384, and the 8 KiB reliable receive window is allocated only for remote writers that actually send traffic, so a two-participant 10000-topic domain peaks at 134 MB instead of 330 MB, via `ddsz-bench scale`/`scale-late`, see `bench/RESULTS.md`) |
| SEDP endpoint dispose/unregister (full and key-only) | implemented + tested |
| Local endpoint lifecycle (`destroyWriter`/`destroyReader`, typed `deinit`, `deleteContainedEntities`) | implemented + tested |
| Runtime endpoint QoS updates (`setWriterQos`/`setReaderQos`) | implemented + tested |
| Best-effort user data path | implemented + tested (CycloneDDS interop verified) |
| Reliable user data (HEARTBEAT/ACKNACK, per-reader acks, gap recovery, history backpressure) | implemented + tested (loss injection + CycloneDDS interop) |
| RTPS 2.4 DisablePositiveACKsQoS (`PID_DISABLE_POSITIVE_ACKS` 0x8005; readers suppress positive ACKs, writers do not wait on them for history space or `wait_for_acknowledgments`, both reliable endpoints must enable it) | implemented + tested (ddsz-to-ddsz no-ACK/backpressure assertions; FastDDS 2.6.11 interop in both directions via `tools/interop/run_fastdds_positive_acks_interop.sh`) |
| Durability replay (transient-local while the writer exists; transient/persistent writers are retained in memory after `deleteDataWriter` and replayed to late joiners; best-effort durable writers keep history too; `DurabilityService.cleanup_delay` frees them after the last matched reader leaves) | implemented + tested (late-joining best-effort transient-local reader receives history written before it existed) |
| Disk persistence for TRANSIENT/PERSISTENT writers (`Config.persistence_dir` and a pinned `guid_prefix`: append-only CRC-protected per-writer logs, history and sequence numbers restored on recreation, torn tails truncated, log compaction on close, optional per-sample fsync) | implemented + tested (reliable and best-effort writers: write, restart, restore history and sequence numbers; a late-joining reader receives the restored history; unit tests cover round-trip, torn-tail truncation and compaction) |
| Participant lease expiry / liveliness cleanup, automatic writer liveliness asserted by participant announcements | implemented + tested |
| ParticipantMessage liveliness endpoints | implemented + tested |
| Manual-by-participant writer liveliness + participant `assert_liveliness` (manual ParticipantMessage) | implemented + tested |
| Manual-by-topic writer liveliness + `assertLiveliness` (HEARTBEAT L flag) | implemented + tested |
| Reader listener + SubscriberListener/ParticipantListener `on_data_on_readers`/`on_data_available` + blocking `waitForData` | implemented + tested (reader-level listeners take precedence; `on_data_on_readers` fires once per subscriber batch) |
| DataWriter/DataReader status listener callbacks with Publisher/Subscriber/Participant delegation | implemented + tested (a writer/reader without its own listener falls back to the PublisherListener/SubscriberListener, then ParticipantListener; listeners can be set or cleared at runtime; `setStatusMask` gates listener/StatusCondition triggers while `statusChanges` still reports all changes) |
| WaitSet / ReadCondition / QueryCondition / GuardCondition | implemented + tested (state masks, content-filter expressions with parameters, attach/detach conditions, `getConditions`) |
| DataReader `read()` (non-destructive) and `take()`, bulk `readMany`/`takeMany` with `max_samples` and the three DDS state masks (`freeSamples` releases them), `queuedCount`, `read_next_sample`/`take_next_sample`, `read_w_condition`/`take_w_condition`, `read_next_instance_w_condition`/`take_next_instance_w_condition` (QueryCondition predicates and ReadCondition masks, typed `createQueryCondition`/`createReadCondition`), typed `read`/`readAlloc`/`take`/`takeAlloc`, typed `waitForHistoricalData`/`instanceHandle`/`enable` | implemented + tested |
| DataReader loan API (`takeLoan` returns arena-backed payload slices without copying; `returnLoan`/`Loan.deinit` reclaims the detached arena; partial loans move the remaining samples) | implemented + tested |
| DataWriter `write_w_timestamp` / `dispose_w_timestamp` / `unregister_w_timestamp` (typed and untyped `writeAt`/`writeKeyedAt`/`writeDisposeAt`/`writeUnregisterAt`; typed `disposeAt`/`unregisterAt`; source-timestamp override) | implemented + tested |
| SampleInfo (`sample_state`, `view_state`, `instance_handle`, `disposed_generation_count`, `no_writers_generation_count`, `sample_rank`, `instance_rank`, generation ranks, RTPS `sample_identity`, `related_sample_identity`), exposed via `ReceivedSample.info()` and typed `readSample`/`takeSample` | implemented + tested |
| DDS-RPC request/reply correlation (RTPS SampleIdentity in inline QoS under both `PID_RELATED_SAMPLE_IDENTITY` 0x0083 and legacy 0x800f; `writeWithParams`/`writeKeyedWithParams` with source timestamp and related identity; related identity preserved through reliable history, ordered access, coherent sets and DATA_FRAG reassembly) | implemented + tested (ddsz-to-ddsz; FastDDS 2.6.11 interop in both directions via `tools/interop/run_fastdds_identity_interop.sh`) |
| DDS-RPC 1.0 request/reply (`RequestHeader`/`ReplyHeader`, request SampleIdentity correlation, `rq/<service>` / `rr/<service>` topics, `Requester`/`Replier`, replies carry `related_sample_identity`, `LocalWriter.writeWithIdentity` returns the RTPS identity a request used) | implemented + tested (ddsz-to-ddsz; FastDDS 2.6 does not ship an RPC service API in this environment) |
| StatusCondition + DDS status accounting (matched with `last_handle`, deadline, liveliness changed/lost, sample rejected with `last_reason`/`last_instance_handle`, sample lost, incompatible QoS `last_policy_id`, topic `INCONSISTENT_TOPIC`), `LocalReader.statusCondition`/`LocalWriter.statusCondition`/`Topic.statusCondition`, entity `instanceHandle()` | implemented + tested |
| Per-status getters (`get_publication_matched_status`, `get_subscription_matched_status`, offered/requested deadline missed, liveliness changed/lost, sample rejected/lost, offered/requested incompatible QoS, `get_datawriter_cache_status`, `get_datareader_cache_status`) on Local/typed writers and readers, each resetting its own change counters | implemented + tested (matched counts, per-status change clearing, queue/history sample counts and high-water marks) |
| DataWriter `wait_for_acknowledgments` (prompt heartbeat cadence plus a reader-side rate-limited ACK timer, so a writer that stops after its last sample does not wait for the 100 ms periodic heartbeat) | implemented + tested (ddsz-to-ddsz barrier at 1.08 ms p50; FastDDS 2.6.11 writer waiting on a ddsz reader at 1.08 ms p50 / 1.36 ms p99 via `tools/interop/run_fastdds_wait_ack_interop.sh`) |
| DataReader `wait_for_historical_data` | implemented + tested |
| Remote endpoint snapshot and matched-endpoint introspection (`snapshotEndpoints`, `endpointInfo`, typed `get_matched_publications`/`get_matched_publication_data` and `get_matched_subscriptions`/`get_matched_subscription_data`, including reliability/durability/deadline/latency budget/liveliness/ownership/presentation/type-consistency/data-representation QoS and user/topic/group data) | implemented + tested |
| SEDP type maximum serialized size (`PID_TYPE_MAX_SIZE_SERIALIZED` 0x0060: comptime-typed and runtime-dynamic fixed-size endpoints advertise their computed maximum including the 4-byte encapsulation header; variable-size types omit the parameter; peers' values are parsed and exposed by endpoint snapshots) | implemented + tested (ddsz-to-ddsz typed and dynamic endpoints; FastDDS 2.6.11 advertises 20 bytes for the interop sample and ddsz parses it) |
| Topic discovery (`discoveredTopics`, `findTopic`, per-topic remote writer/reader counts and QoS from the first discovered endpoint: reliability/durability/deadline/latency budget/lifespan/ownership/ownership strength/destination order/presentation/history depth/transport priority/data representation/topic data) | implemented + tested (ddsz-to-ddsz; FastDDS 2.6.11 `get_discovered_topics` returns `RETCODE_UNSUPPORTED`) |
| Topic entities (`createTopic`/`createTopicDefault`/`deleteTopic`/`lookupTopic`/`findTopicWait`/`findTopicEntity`, `createWriterOnTopic`/`createReaderOnTopic`, `getName`/`getTypeName`/`getQos`/`setQos` (TOPIC_DATA is mutable, other policies return `ImmutablePolicy`)/`getParticipant`, `getDefaultTopicQos`/`setDefaultTopicQos`, `getInconsistentTopicStatus`/`readInconsistentTopicStatus`, `statusCondition`/`setStatusMask`, `TopicListener.on_inconsistent_topic` with `setListener`/`getListener`, TopicQos with durability/deadline/latency budget/lifespan/ownership/destination order/history/resource limits/reliability/transport priority/topic data, `copy_from_topic_qos`) | implemented + tested (reference counting, in-use deletion guard, type-name mismatch rejection; listener callbacks are dispatched outside the participant mutex and coalesce repeated status changes) |
| Publisher/Subscriber entities (`createPublisher`/`createSubscriber` and `...WithListener` variants, `PublisherListener`/`SubscriberListener`/`getListener`/`setListener`, runtime `setQos` for future endpoints, partition/presentation inheritance for created endpoints, EntityFactory autoenable, `lookupDataWriter`/`lookupDataReader`, `getDataWriters`, `deleteContainedEntities`, endpoint `getTopic`/`getPublisher`/`getTopicDescription`/`getSubscriber`/`getParticipant` accessors and reader `createReadCondition`, default QoS getters/setters (`getDefaultDataWriterQos`/`setDefaultDataWriterQos`, `getDefaultDataReaderQos`/`setDefaultDataReaderQos`) with `createDataWriterDefault`/`createDataReaderDefault`, Subscriber `createDataReaderOnTopicDescription`/`getDataReaders`/`getDataReadersWithStates`/`notifyDataReaders`, `Publisher.setQos`/`Subscriber.setQos`, `Publisher.beginCoherentChanges`/`endCoherentChanges`, `Publisher.suspendPublications`/`resumePublications`, `Publisher.waitForAcknowledgments`, `Subscriber.beginAccess`/`endAccess`) | implemented + tested (nested publisher sets, writers created during a set join it, GROUP/TOPIC access scopes release publisher group coherent sets across contained readers; suspend/resume coalesce a burst until resume; publisher-wide ack wait) |
| Ignore remote entities (`ignoreParticipant`/`ignoreWriter`/`ignoreReader`/`ignoreTopic`) | implemented + tested (removes discovered state and drops subsequent SPDP/SEDP/user traffic; ignored topics also drop future endpoint announcements) |
| DCPS entity queries (`lookupWriter`/`lookupReader`, `getCurrentTime`, `containsEntity` over topics, content-filtered topics, publishers, subscribers, writers, readers and builtin readers, `statusChanges` without clearing, `discoveredParticipantData` for one peer) | implemented + tested (synthetic participant-scoped instance handles for entities without RTPS GUIDs) |
| Multi-reader delivery (growable matched set, 40-reader test) | implemented + tested |
| Discovery fan-out (growable SEDP destination and removal lists) | implemented + tested (70-endpoint dispose) |
| Builtin discovery readers (participant, topic, publication, subscription) and `getBuiltinSubscriber` | implemented + tested (the four readers are created lazily on first use; DCPSTopic is synthesized from SEDP: alive on the first remote endpoint, disposed when the last one is removed) |
| Automatic write coalescing for `write()` | implemented + tested (adaptive sync/async) |
| Multi-writer scaling (per-writer lock and transmit buffer) | implemented + benchmarked |
| Fuzz tests (RTPS framing, CDR, SPDP, SEDP, ContentFilterProperty/Info, XTypes TypeInformation/TypeObject parsers, data tags, permissions XML, S/MIME signed documents, security token exchange) | implemented (randomized payloads must not panic or leak) |
| DDS QoS and endpoint matching | implemented (reliability, durability, partition, lifespan with late-sample drop, deadline (per-instance for keyed topics, `last_instance_handle` reported), latency budget, liveliness kind/lease, exclusive ownership, destination order, time-based filter, presentation, history keep-last/keep-all, durability service, writer data lifecycle autodispose, reader data lifecycle autopurge, resource limits including per-instance enforcement, disable positive acks, EntityFactory `autoenable_created_entities`, TransportPriority; SEDP advertises and parses `PID_LIVELINESS`, `PID_LATENCY_BUDGET`, `PID_DISABLE_POSITIVE_ACKS` and `PID_TRANSPORT_PRIORITY`) |
| Entity lifecycle (`EntityFactory.autoenable_created_entities`, disabled writers/readers defer SEDP announcement and matching until `enable()`, writes/typed reads report `NotEnabled`) | implemented + tested |
| TransportPriority QoS (advertised/parsed as an i32 transport hint; ddsz shares one participant socket, so it does not change per-sample scheduling) | implemented + tested |
| DDS PropertyQosPolicy (`PID_PROPERTY_LIST` string and binary properties on participants and endpoints, propagated-only entries, owned discovery snapshots through `copyParticipantProperties` and `RemoteEndpointInfo.properties`) | implemented + tested (ddsz-to-ddsz round trip; FastDDS 2.6.11 participant property list parsed via `tools/interop/run_fastdds_property_interop.sh`) |
| QoS XML profiles (`dds.qos_profiles.Profiles`: FastDDS 2.6/ROS 2 `<profiles>` documents with `data_writer`/`data_reader`/`publisher`/`subscriber` profiles plus ddsz `topic` profiles, camelCase and snake_case policy names, `<sec>`/`<nanosec>` durations, hexadecimal dotted octet vectors, partition lists, `publishMode` and `is_default_profile` lookup; `participant` profiles and `<transport_descriptors>` with UDPv4/UDPv6 interface whitelists, TCP listening ports, buffer sizes and TLS file references; `Config.applyProfile` maps domain, name, GUID prefix, participant id, lease/announce, interfaces, TCP-only mode and SIMPLE/CLIENT/SUPER_CLIENT/SERVER discovery; `userTransports` accepts both the XSD `<id>` and the FastDDS 2.6 `<transport_id>` spelling; unknown policies are ignored) | implemented + tested (value parity with FastDDS 2.6.11 for the policies it parses, via `tools/interop/run_fastdds_qos_profile_interop.sh`; ddsz additionally parses ownership, ownership strength, destination order, history, resource limits, data representation, type consistency and TopicQos profiles; profile-driven participants discover over unicast and exchange data in the integration suite; a ddsz participant created from a FastDDS XML profile exchanges samples with a FastDDS participant created from the same document in both directions via `tools/interop/run_participant_profile_interop.sh`; TLS file paths are returned to the caller because ddsz's TLS config takes DER) |
| Runtime participant QoS update (`getQos`/`setQos`/`setParticipantQos`: UserData and PropertyQosPolicy are copied and SPDP is re-announced immediately; `getName`/`domainId`/`guidPrefix` accessors) | implemented + tested |
| Coherent sets (`PID_COHERENT_SET` 0x0056, writer and publisher begin/end APIs, end-of-coherent-set marker, reader atomic release, publisher group sets via `PID_GROUP_COHERENT_SET` 0x0063 and `PID_GROUP_SEQ_NUM` 0x0064, GROUP/TOPIC access scopes, `Subscriber.begin_access`/`end_access`) | implemented + tested (ddsz-to-ddsz atomic delivery, reliable repair before release, timeout discard, publisher-wide release order, group access gating) |
| Ordered access (`PRESENTATION.ordered_access`, per-writer sequence-order gate, reliable gap hold, best-effort gap skip, timeout release) | implemented + tested (ddsz-to-ddsz loss-injection ordering tests) |
| DDS Security crypto primitives (HMAC-SHA256 session/receiver key derivation, AES-128/256-GCM payload encryption via vail reusable contexts, AES-128/256-GMAC, CryptoHeader/CryptoFooter, SEC_PREFIX/SEC_BODY/SEC_POSTFIX codec) | implemented + tested (byte-exact CycloneDDS 0.10.5 `libdds_security_crypto` oracle vectors; 3.6M 256 B payloads/s encrypted, 2.2M/s round-trip) |
| DDS Security handshake/key-exchange wire format (participant generic message with DataHolder/Property/BinaryProperty sequences, `KeyMaterial_AES_GCM_GMAC` tokens) | implemented + tested (byte-exact CycloneDDS 0.10.5 generic-message and key-material serializer oracle vectors) |
| DDS Security identity token carrier (SPDP `ParticipantBuiltinTopicData` parameter list: participant key, user data, identity/permissions `DataHolder` tokens, property QoS list, participant security info) | implemented + tested (byte-exact CycloneDDS 0.10.5 serializer oracle vector) |
| DDS Security authentication handshake contents (request/reply/final token property order, hash_c1/hash_c2 over `BinaryPropertyArray`, reply/final signature payloads, RSA-PSS/SHA-256 signing via vail and auto-salt verification compatible with OpenSSL/CycloneDDS default maximum salt) | implemented + tested (byte-exact CycloneDDS serialization vectors; OpenSSL PSS signatures at digest-length and maximum salt; CycloneDDS-style replies with PEM `c.id`, NUL-terminated algorithm strings and omitted optional properties) |
| DDS Security ECDH prime256v1 key agreement (uncompressed SEC1 public keys, SHA-256 shared secret, constant-schedule P-256 via vail) | implemented + tested (byte-exact CycloneDDS `dh_public_key_to_oct` vector and OpenSSL ECDH shared-secret cross-check) |
| DDS Security X.509 identity certificates (DER/PEM parsing, RSA-2048/EC-prime256v1 public-key extraction, chain and validity verification, SPDP identity token, certificate-based RSA-PSS/ECDSA handshake signature verification) | implemented + tested (OpenSSL-generated CA/leaf fixtures; RSA-PSS and ECDSA signatures verified with the certificate keys) |
| DDS Security key-exchange material (master salt/sender key derivation from the shared secret and both challenges, `DDS:Crypto:AES_GCM_GMAC` tokens) | implemented + tested (DDS-Security 1.1 table 67/68 vectors cross-checked with OpenSSL SHA-256/HMAC) |
| DDS Security authentication state machine (request/reply/final exchange, certificate-chain validation, hash/signature checks, ECDH shared secret, key-exchange material derivation) | implemented + tested (in-process full handshake with RSA-PSS identities through the wire format; tampered and untrusted-CA cases rejected) |
| DDS-Security SPDP identity advertisement (`PID_IDENTITY_TOKEN`/`PID_PERMISSIONS_TOKEN` parameters, ParticipantStatelessMessage endpoint bits and entity ids) | implemented + tested (X.509-derived identity token round-trips through SPDP) |
| DDS-Security participant integration (SPDP identity/permissions token advertisement, certificate-adjusted participant GUID, full security builtin-endpoint bits, AuthRequest future_challenge, CDR-framed ParticipantStatelessMessage send/receive including DATA_FRAG reassembly, per-peer handshake state, authenticated participant accessors) | implemented + tested (two participants authenticate over UDP and agree on the shared secret; unsecured peers do not authenticate; adjusted GUID and stateless CDR framing verified against CycloneDDS) |
| DDS-Security endpoint protection (SEDP `PID_ENDPOINT_SECURITY_INFO`, protected SEDP discovery in both directions over the secure writers/readers, secure ParticipantMessage (liveliness) endpoints, secure `DCPSParticipantsSecure` (SPDP) endpoints with reliable heartbeats/ACKNACK, participant-data updates and dispose, `KeyMaterial_AES_GCM_GMAC` writer/reader tokens over ParticipantVolatileMessageSecure, AES-256-GCM payload and SEC_PREFIX/SEC_BODY/SEC_POSTFIX submessage protection with receiver-specific MACs for origin-authenticated metadata, protected ACKNACK/HEARTBEAT/NACK_FRAG control submessages, reader-side payload decryption, handshake retransmission and simultaneous-initiation resolution) | implemented + tested (live CycloneDDS 0.10.5 interop in both directions: handshake, permissions match, secure discovery, token exchange, endpoint approval, and encrypted samples decrypted by the Cyclone subscriber and by a ddsz subscriber; ddsz-to-ddsz secure SPDP traffic counters prove protected participant data flows over DCPSParticipantsSecure; discovery-protected interop with `discovery_protection_kind=ENCRYPT` matches endpoints and delivers samples in both directions) |
| DDS-Security certificate revocation (X.509 CRL parsing and signature verification against the trusted CA, revoked local identity rejected at participant creation, revoked peer identity rejected during authentication, expired and foreign-issuer CRLs rejected; CA-signed OCSP responses checked for peer certificates with revoked and unknown statuses rejected) | implemented + tested (RSA-2048 CA/leaf/CRL/OCSP fixtures generated by `tools/oracle/gen_crl_fixtures.sh`; handshake and participant-level rejection tests, good/revoked/unknown OCSP cases) |
| DDS-Security logging plugin (DDS-Security 1.1 §9.5.5: authentication start/success/failure events and access-control denials reported through an application sink, builtin stderr sink, severity filtering; local-only, no wire protocol) | implemented + tested (sink capture asserts handshake start/complete events, untrusted handshake warnings, and local endpoint denials) |
| DDS-Security permissions documents (clear-signed S/MIME parsing, subject and per-operation topic/partition rules, validity periods, local endpoint enforcement, `c.perm` advertisement to peers, PKCS#7 SignedData verification of local and peer documents with SHA-256 messageDigest, RSA PKCS#1 v1.5/ECDSA P-256 signatures, certificate-subject binding, and remote topic rules gating SEDP endpoint matching) | implemented + tested (CycloneDDS 0.10.5 access-control interop with signed permissions: encrypted samples flow on allowed topics; a denied topic fails endpoint creation with `NotAllowedByPermissions`; RSA and ECDSA signed permission fixtures verified, tampered documents and untrusted CAs rejected; expired local permissions are rejected at participant creation) |
| DDS-Security data tagging (DDS-Security 1.1 §8.7/§9.4.1.3.2.3: `data_tags` in publish/subscribe rules with exact name/value matching, allow-rule containment and deny-rule intersection semantics with the specified empty/all-tags defaults, document-order rule precedence, writer/reader tags advertised through SEDP `PID_DATA_TAGS` 0x1003 and exposed by `snapshotEndpoints`, local `createWriter`/`createReader` enforcement, and remote permission checks that evaluate the discovered endpoint's tags) | implemented + tested (signed tagged permissions fixtures allow `classification=secret` endpoints and reject other tags with `NotAllowedByPermissions` while untagged endpoints remain allowed by a tagged allow rule; tags round-trip through SEDP between secured participants and are visible in endpoint snapshots; matching and delivery are unaffected because DATATAG is not an RxO policy) |
| DDS-Security governance policies (governance XML parsing for domain/topic rules, per-topic NONE/SIGN/ENCRYPT metadata and data protection, discovery/liveliness/RTPS protection switches, participant and endpoint security-info advertisement, protection contexts derived from governance, participant crypto tokens, SRTPS_PREFIX/SRTPS_BODY/SRTPS_POSTFIX message protection) | implemented + tested (CycloneDDS 0.10.5 interop with signed custom governance documents: all-NONE, metadata-ENCRYPT/data-NONE, payload-only-ENCRYPT, SIGN/GMAC, and RTPS-level ENCRYPT alone and combined with endpoint encryption, in both directions) |
| Participant user data (SPDP) and endpoint user/topic/group data (SEDP) | implemented + tested |
| Typed public API (`TypedWriter(T)` / `TypedReader(T)` / `KeyedWriter(T, key_fields)`, matched endpoint data via `matchedSubscriptions`/`matchedPublications` and `getMatchedSubscriptionData`/`getMatchedPublicationData`, `Publisher`/`Subscriber` `copyFromTopicQos`, default publisher/subscriber QoS with `createPublisherDefault`/`createSubscriberDefault` and `get/setDefaultPublisherQos`/`get/setDefaultSubscriberQos`) | implemented + tested |
| IDL compiler (`ddsz-idlc`: modules, structs, enums, unions, bitmasks, bitsets, typedefs, consts, sequences/maps/arrays, string and sequence bounds, `@key`, `@optional`, `@appendable`/`@mutable`/`@final`, `@bit_bound`, `@verbatim`, `@default` member values, predefined `TRUE`/`FALSE`, IDL keywords as member names, `#include`, `--ros2` type names) | implemented + tested (generated Zig compiles against the typed API; CDR bytes and minimal TypeObjects match hand-written equivalents for every construct; the integration suite recompiles the fixture so checked-in output cannot drift; every one of the 365 IDL files shipped by ROS 2 Humble compiles via `tools/idl/check_ros2_idl.sh`) |
| Bounded strings and sequences (`cdr.BoundedStr(N)`/`cdr.BoundedWStr(N)`, `xtypes.Sequence(T, N)`) | implemented + tested (bounds are carried into XTypes TypeIdentifiers and enforced by strict bound assignability; the IDL compiler emits them for `string<N>`/`sequence<T, N>`) |
| Content-filtered topics (SQL-like expressions with `%0`..`%9` expression parameters, comparison operators, `LIKE` with `%`/`_` wildcards, `BETWEEN`, `AND`/`OR`/`NOT`, queue-level filtering, keyed filtered readers with payload key derivation; filtered samples leave no instance/key state; `PID_CONTENT_FILTER_PROPERTY` advertisement with the RTPS 2.5 §9.6.4.1 MD5 signature, decoded remote-filter snapshots, `PID_CONTENT_FILTER_INFO` consumption, and typed-writer evaluation of remote reader filters for unkeyed and keyed writers) | implemented + tested (FastDDS 2.6.11 matches a ddsz filtered reader and only matching samples reach the application via `tools/interop/run_fastdds_content_filter_interop.sh`; ddsz parses a FastDDS dynamic content-filtered reader's property via `tools/interop/run_fastdds_filter_reader_interop.sh`; writer-provided filter results take precedence over local evaluation, and typed ddsz writers evaluate matched remote reader filters to emit those results) |
| ContentFilteredTopic entities (`createContentFilteredTopic`/`deleteContentFilteredTopic`/`lookupContentFilteredTopic`/`lookupTopicDescription`, related-topic lifetime, `getRelatedTopic`/`getFilterExpression`/`getExpressionParameters`, `setExpressionParameters` recompiles typed filters and re-announces readers, readers created on a TopicDescription advertise the description name, expression and parameters) | implemented + tested (typed and untyped readers; parameter changes take effect on attached readers; FastDDS 2.6.11 matches both the reader-level and ContentFilteredTopic paths via `tools/interop/run_fastdds_content_filter_interop.sh`) |
| MultiTopic entities (`createMultiTopic`/`deleteMultiTopic`/`lookupMultiTopic`, `lookupTopicDescription`, `createReaderOnMultiTopic`, runtime DynamicData source descriptors, `SELECT`/`FROM`/`WHERE` expression subset with `%0`..`%9` parameters, inner latest-value join over any number of sources (`WHERE a.k = b.k [AND b.k = c.k ...]`, chained equalities supported, every source must participate), result schema supplied as a runtime `DynamicType`, `waitForData`) | implemented + tested (ddsz-to-ddsz two- and three-source joins: matching keys produce joined values, unmatched keys produce none, updating one source re-joins with the other latest values; expression parser rejects unknown fields, type mismatches and disconnected join groups; entity lifecycle blocks deletion while readers exist) |
| Nested keyed structs (`xtypes_key_fields` declarations, recursive KeyHash serialization/deserialization, nested IS_KEY TypeObject flags) | implemented + tested (generated and hand-written nested keys produce the same KeyHash; TypeObject flags cover nested key fields) |
| Keyed topics, DDS KeyHash (big-endian CDR + MD5), instance handles, `register_instance`/`lookup_instance`/`get_key_value` on both writer and typed keyed reader (including variable-length keys: strings and wide strings are decoded into owned results), reader-side key derivation for plain keyed writes (payload decode when the typed reader has key fields), keyed TypeInformation annotations, take/read_instance, next-instance iteration | implemented + tested (FastDDS 2.6.11 computes the same instance handles for a uint32-keyed topic in both directions via `tools/interop/run_fastdds_keyed_interop.sh`) |
| Typed dispose/unregister (serialized key payload) and instance state | implemented + tested (dead instances are removed once their last sample is taken; a later sample of the same key starts a new instance with reset generation counters; FastDDS 2.6.11 accepts ddsz dispose/unregister control samples and ddsz accepts FastDDS dispose and dispose+unregister samples via `tools/interop/run_fastdds_keyed_interop.sh`; control samples use FastDDS's encoding — no D/K flag, empty payload, inline `PID_KEY_HASH` plus `PID_STATUS_INFO` `00 00 00 <status>`) |
| Batched send and receive (multiple DATA per datagram; the receive path holds the participant mutex across one datagram's unsecured user DATA run and performs reader notifications and ACKNACK transmission once after unlocking) | implemented + tested (interleaved A/B in `bench/RESULTS.md`: best-effort 256 B batch 32 moved from ~45% loss at 3.9M received/s to zero loss at 6.0-6.2M received/s on the loaded host; reliable batch 32 rose from 3.71-3.77M to 3.87-3.95M samples/s) |
| Fragmentation (DATA_FRAG/HEARTBEAT_FRAG/NACK_FRAG; multiple fragments per DATA_FRAG submessage and multiple submessages per datagram; one contiguous copy per DATA_FRAG; reusable reassembly buffers with a bounded in-flight set and expiry; reassembly-buffer ownership transferred to the reader queue) | implemented + tested (100 KiB / 200 KiB samples ddsz-to-ddsz; 100 KiB interop with CycloneDDS 0.10.5, CycloneDDS 11.1.0 and FastDDS 2.6.11 over UDP and TCP; 100 KiB best-effort throughput in `bench/RESULTS.md`) |
| CycloneDDS interop (SPDP, SEDP, best-effort + reliable data, IPv4/IPv6, UDP/TCP, comptime and runtime dynamic TypeInformation) | verified against CycloneDDS 0.10.5 and 11.1.0 (`bench/protocol/evidence/cyclone-11-interop.md`) |
| ROS 2 message interop (the real `sensor_msgs/msg/Imu` IDL compiled to Zig by `ddsz-idlc --ros2` and to C by CycloneDDS `idlc`; nested structs, string, fixed `double[9]` arrays, typedef aliases, the generated TypeObjects and the ROS 2 `sensor_msgs::msg::dds_::Imu_` type name exchanged in both directions) | verified (`tools/interop/run_ros2_msg_interop.sh`) |
| ROS 2 CLI interop (a real `ros2 topic echo` / `ros2 topic pub` node, topic `rt/imu`, type `sensor_msgs::msg::dds_::Imu_`, all Imu fields verified in both directions) | verified (`tools/interop/run_ros2_cli_interop.sh`) with the FastDDS (`rmw_fastrtps_cpp`) and CycloneDDS (`rmw_cyclonedds_cpp`) RMW implementations |
| ROS 2 service interop (`dds.rpc.Ros2Client`/`Ros2Service`, request topic `rq/<service>Request`, reply topic `rr/<service>Reply`, `<pkg>::srv::dds_::<Srv>_Request_`/`_Response_` type names; FastDDS bare-body dialect correlated through `related_sample_identity`, CycloneDDS 16-byte `{guid, seq}` header dialect echoed by the reply, per-request server detection) | implemented + tested (real rclpy `AddTwoInts` service and `ros2 service call` in both directions with `rmw_fastrtps_cpp` and `rmw_cyclonedds_cpp` via `tools/interop/run_ros2_service_interop.sh`) |
| FastDDS interop (SPDP, SEDP, best-effort and reliable data; comptime and runtime dynamic types via the type-name fallback) | verified |
| Latency/throughput benchmark | implemented; CycloneDDS and FastDDS comparisons in `bench/RESULTS.md` (`tools/interop/run_fastdds_bench.sh`) |
| Collection codec benchmark (full wire-byte equality, fixed CPU, five rotated runs, saved source baseline) | measured against Fast-CDR 2.5 in `tools/interop/collections/README.md`; owned decode is faster at all four sizes, while the 512-element encode point remains about 9% slower |

## Remaining gaps

The protocol and API surface described above is implemented and verified. The
following items are deliberate scope limits or known gaps:

- CycloneDDS 0.10.5 `idlc` rejects mutable unions and multiple case labels,
  so those custom-union forms are verified against the XTypes encoding and
  ddsz-to-ddsz rather than cross-vendor; final unions with a default and
  appendable unions are covered by `run_ext_union_interop.sh`.
- XTypes strongly-connected components: self-recursive and mutually
  recursive types generate SCC TypeIdentifiers, component hashes,
  TypeInformation and TypeLookup entries; endpoints match by component hash
  plus length/index. Evolved recursive types are compared structurally with a
  coinductive assumption set, so recursive appendable/mutable types can evolve
  without losing assignability.
- Primitive widening is implemented for final structs whose members are
  primitives, sequences/arrays/maps of primitives, nested final structs,
  string8/string16 or identical enum types, and only between ddsz peers that
  advertise the capability (`flat_primitive_v1`, `primitive_collections_v1`,
  `nested_structs_v1`, `strings_v1`, `enums_v1`). Key members cannot widen;
  nested collections, unions, optional and extensible types remain
  unsupported. FastDDS 3.6.2 and CycloneDDS 0.10.5 require identical
  TypeIdentifiers and do not widen at all; see
  `bench/protocol/evidence/fastdds-widening.md`.
- Ordered access and coherent sets are enforced by ddsz; CycloneDDS 0.10.5 and
  FastDDS 2.6 accept the QoS but do not implement the guarantees, so these
  features are verified ddsz-to-ddsz and against the RTPS byte layout rather
  than cross-vendor.
- DDS Security optional features: the builtin Authentication, AccessControl,
  Cryptography and Logging plugins are implemented (including permissions,
  governance, data tags, CRL and OCSP revocation). PKCS#11 key storage, relay
  rules and multiple simultaneous plugin configurations are not implemented.
- Disk persistence covers reliable TRANSIENT/PERSISTENT writers with a
  pinned participant `guid_prefix`; it is a per-writer history log, not a
  separate Persistence Service process. Multi-process log sharing is not
  supported.
- Discovery Server support covers the FastDDS CLIENT, SUPER_CLIENT and SERVER
  roles over UDP and TCP, including multi-server client lists with per-server
  GUID prefixes (`discovery_server_prefixes`, or the FastDDS `44.53.<id>...`
  position schema), a crash-recovery backup file for the server database, and
  server-to-server peering that forwards client PDP/SEDP with the original
  GUID prefix. Clients send endpoint discovery only to their servers; the
  server relays topic-relevant endpoints to normal clients and its whole
  database to SUPER_CLIENT peers. FastDDS-dialect TCP servers use
  `tcp_port`/`DDSZ_TCP_PORT` and the `TCPv4:[address]:port` locator syntax.
  IPv6 discovery servers are supported through `interface_ip_v6` and
  `[address]:port` client locators; the FastDDS 2.6
  `fast-discovery-server` binary rejects IPv6 listen addresses, so that path
  is verified ddsz-to-ddsz.
- The IDL compiler covers the DDS topic-type subset. Unions whose
  discriminator is an enum, with one same-named label per member and full
  literal coverage, use Zig tagged unions; other unions (integer
  discriminators, multiple labels, `default:`) use the `xtypes_union`
  descriptor with a discriminator plus payload union. Structs and unions
  support `@autoid(HASH)` / `@autoid(SEQUENTIAL)`, inherited module policies,
  mixed explicit `@id` and `@hashid` annotations, and collision diagnostics.
  The resolved ids drive mutable CDR and TypeObjects; complete TypeObjects
  retain the builtin hash-id annotation. Nested keyed structs contribute
  their key fields to the KeyHash. Unions support final, appendable and
  mutable extensibility.
  `@external` is accepted as a value-semantics no-op because the wire format
  is identical to a non-external member; `@non_serialized` members are
  omitted from CDR and TypeObjects. `@verbatim` is accepted and ignored, and
  `@default` scalar and string values initialize members that are absent from
  an XCDR2 payload (mutable members and appendable evolution) and are emitted
  as Zig field defaults. Composite `@default` values for one-dimensional
  arrays and for bounded or unbounded sequences of primitive or string
  elements are materialized from rosidl's string form (`"(0, 1, 255)"`);
  nested array, struct, map and union defaults are accepted but not
  materialized.
  Self-recursive and mutually recursive IDL types generate SCC
  TypeInformation. The compiler accepts the whole ROS 2 Humble IDL corpus
  (365 files, checked by `tools/idl/check_ros2_idl.sh`).
- Shared-memory transports are out of scope by design; transports are UDP,
  IPv6, TCP and TLS over TCP.
- QoS XML profiles cover the FastDDS/ROS 2 `<profiles>` subset implemented by
  `dds.qos_profiles`: `data_writer`/`data_reader`/`publisher`/`subscriber`
  profiles, the common QoS policies, durations, octet vectors and partitions,
  plus ddsz `topic` profiles for TopicQos. FastDDS `publishMode` is honored
  (`SYNCHRONOUS` bypasses the coalescing queue, `ASYNCHRONOUS` queues for the
  event thread; the `*_PUBLISH_MODE` enum spellings are accepted too, and
  ddsz defaults to adaptive batching). `participant` profiles and
  `<transport_descriptors>` are parsed too: UDPv4/UDPv6 interface whitelists,
  TCP listening ports and TLS file references, plus domain, name, GUID prefix,
  participant id, socket buffer sizes, lease/announce durations, initial peers
  and SIMPLE/CLIENT/SUPER_CLIENT/SERVER discovery; `Config.applyProfile`
  applies them. TLS file paths are returned to the caller rather than loaded,
  because `Config.tcp_tls` takes DER slices. SHM-only and transport-less
  profiles are rejected; `data_sharing`, type registration, throughput
  controllers and transport tuning beyond the socket buffer sizes are ignored.
  A ddsz participant created from a FastDDS XML profile exchanges samples with
  a FastDDS participant created from the same document in both directions
  (`run_participant_profile_interop.sh`).
- IPv4 discovery and data can use multiple interfaces through
  `Config.interface_ips`; IPv6 remains limited to one interface per
  participant.
- Threaded low-latency mode: `Config.app_thread_data_poll` is enabled by
  default. `waitForData` and empty nonblocking
  `take`/`takeInto` calls then receive user-unicast datagrams on the calling
  thread, which removes the cross-thread handoff from the latency path.
  Reception grows adaptively from one to at most 32 datagrams per family and
  uses 2 MiB of exclusive buffers; concurrent callers return without waiting
  for buffer access. Listener callbacks stay on the event thread, which
  resumes user sockets after 1 ms of application inactivity; reception stays
  single-threaded because sharing it with the reactor measured slower bulk
  delivery. Set
  `app_thread_data_poll = false` for reactor-only reception; the reactor's
  idle spin then stops as soon as it hands samples over so a polling consumer
  is not starved. The checked
  [application receive evidence](bench/protocol/evidence/nonblocking-poll.md)
  and [default receive evidence](bench/protocol/evidence/default-receive.md)
  record mode/version comparisons, the kernel wakeup floor and all retained
  losses and slow observations.
- FastDDS 2.6 `wchar` uses a non-standard 32-bit encoding; ddsz implements the
  OMG CDR 16-bit form used by Fast-CDR 2.x and OpenDDS, so wide-character
  interop with FastDDS 2.6 is not available.

## Build

Requires Zig 0.16.0 or newer. Cryptographic primitives are provided by the
sibling pure-Zig [`vail`](../vail) package (path dependency; `vail` in turn
uses [`vort`](../vort)).

```sh
zig build test        # unit tests
zig build test-all    # unit + integration tests
zig build bench -Doptimize=ReleaseFast   # benchmark harness (ReleaseFast)
zig build             # installs zig-out/bin/ddsz-idlc
```

`ddsz-idlc` compiles an IDL file into Zig types for the typed API:

```sh
./zig-out/bin/ddsz-idlc schema.idl -o schema.zig
./zig-out/bin/ddsz-idlc -I include schema.idl -o schema.zig
./zig-out/bin/ddsz-idlc --ros2 -I /opt/ros/humble/share sensor_msgs/msg/Imu.idl -o imu.zig
```

`--ros2` emits the DDS type names real ROS 2 nodes advertise
(`pkg::msg::dds_::Type_`, likewise for `srv` and `action`); without it the
plain IDL names are used.

For every struct/union the generated file exposes `<Name>TypeName` (the
fully-qualified IDL name to pass to `createWriter`/`createReader`) and, for
keyed structs, `<Name>Keys` (the key-field list for
`ddsz.KeyedWriter`/`ddsz.KeyedReader`). The generated file imports the
library as `ddsz`; add it to your module imports when compiling the output.

`tools/idl/check_ros2_idl.sh` compiles every IDL file of a ROS 2 installation
(default `/opt/ros/humble`) as a corpus regression check.

Interoperability checks against CycloneDDS and FastDDS (ROS 2 Humble):

```sh
# Every interoperability script, with a single pass/fail summary:
tools/interop/run_all.sh 0 5

tools/interop/run_spdp_interop.sh 0 6
tools/interop/run_fastdds_interop.sh 0 5
FASTDDS_RELIABLE=1 DDSZ_RELIABLE=1 tools/interop/run_fastdds_interop.sh 0 5
tools/interop/run_fastdds_discovery_server_interop.sh 0 8
tools/interop/run_ddsz_discovery_server_interop.sh 0 8
tools/interop/run_fastdds_ds_tcp_interop.sh 0 8
tools/interop/run_fastdds_ds_multiserver_interop.sh 0 8
tools/interop/run_discovery_bench.sh 123 10
tools/interop/run_fastdds_identity_interop.sh 0 8
tools/interop/run_fastdds_property_interop.sh 0 6
tools/interop/run_fastdds_content_filter_interop.sh 0 6
tools/interop/run_fastdds_filter_reader_interop.sh 0 6
tools/interop/run_fastdds_positive_acks_interop.sh 0 8
tools/interop/run_union_interop.sh 0 8
tools/interop/run_ext_union_interop.sh 0 8
tools/interop/run_appendable_interop.sh 0 8
tools/interop/run_mutable_interop.sh 0 8
tools/interop/run_optional_interop.sh 0 8
tools/interop/run_tcp_interop.sh 0 8
tools/interop/run_unicast_interop.sh 20 8
tools/interop/run_fastdds_tcp_interop.sh 0 8
tools/interop/run_fastdds_tls_interop.sh 0 8
tools/interop/run_ipv6_multicast_interop.sh 0 8
tools/interop/run_cyclone_ipv6_interop.sh 0 8
tools/interop/run_cyclone_large_interop.sh 0 8
tools/interop/run_cyclone_bounded_interop.sh 0 8
tools/interop/run_cyclone_xcdr2_interop.sh 0 8
tools/interop/run_ros2_msg_interop.sh 0 6
tools/interop/run_ros2_cli_interop.sh 0 6
tools/interop/run_ros2_service_interop.sh 100
tools/interop/run_evolved_interop.sh 0 6
tools/interop/run_fastdds_qos_profile_interop.sh test_writer
tools/interop/run_participant_profile_interop.sh 0 6
tools/interop/run_fastdds_bitset_interop.sh 0 6
tools/interop/run_fastdds_map_interop.sh 0 6
tools/interop/run_fastdds_ipv6_interop.sh 0 6
tools/interop/run_fastdds_keyed_interop.sh 0 6
tools/interop/run_fastdds_bench.sh 60 6 5000
```

`run_tcp_interop.sh` runs a TCP-only CycloneDDS participant with a unicast
bootstrap peer; no UDP multicast is used. `ddsz-tool` accepts
`DDSZ_TCP_PORT=<port>`, `DDSZ_TCP_ONLY=1` and `DDSZ_TCP_PEER=<ip>:<port>` to
select the stream transport.

`run_cyclone_bounded_interop.sh` verifies TypeConsistencyEnforcement against
CycloneDDS 0.10.5: a bounded Cyclone reader accepts an unbounded ddsz writer
under the default policy (string bounds ignored), a ddsz reader with
`DDSZ_TYPE_CONSISTENCY=disallow` rejects a structurally different writer, and
the same reader accepts an identical type with a different type name.

`run_cyclone_large_interop.sh` exchanges 100 KiB reliable samples with
CycloneDDS in both directions and verifies the payload contents, covering
DATA_FRAG/HEARTBEAT_FRAG/NACK_FRAG interop.

`run_cyclone_xcdr2_interop.sh` restricts both endpoints to the XCDR2 data
representation and exchanges the final `DdszSample` struct (PLAIN_CDR2,
0x0007 encapsulation) in both directions. The CycloneDDS subscriber verifies
the `key` and `baggage` fields, and the ddsz subscriber verifies the baggage
bytes and matched-writer count. A third case checks the data-representation
RxO rule: an XCDR1-only ddsz reader does not match an XCDR2-only CycloneDDS
writer.

`run_ros2_msg_interop.sh` compiles the real ROS 2 `sensor_msgs/msg/Imu` IDL
with both toolchains: `ddsz-idlc --ros2` produces the Zig type with the ROS 2
DDS type name, and CycloneDDS `idlc` produces the C type (generated at run
time from `/opt/ros/humble/share`, with its root descriptor renamed to the
same ROS 2 name). The topic carries
`sensor_msgs::msg::dds_::Imu_`, and both directions verify the nested header,
`frame_id` string, quaternion/vector fields and all three `double[9]`
covariance arrays. This exercises the ROS 2 IDL constructs end to end,
including `@verbatim`/`@default` parsing, typedef aliases and the generated
TypeObjects.

`run_ros2_cli_interop.sh` runs real ROS 2 nodes through the `ros2` CLI on the
same host. ddsz publishes `sensor_msgs/msg/Imu` on the ROS 2 topic `rt/imu`
and `ros2 topic echo` prints every field; then `ros2 topic pub` feeds a ddsz
subscriber. The script tests the default RMW and, when installed, explicit
`rmw_fastrtps_cpp` and `rmw_cyclonedds_cpp` runs (separate domains), all with
the mangled ROS 2 type name.

`run_ros2_service_interop.sh` runs a real rclpy `AddTwoInts` service and the
`ros2 service call` CLI against `ddsz-tool ros2-service-client`/
`ros2-service-server` with both RMW implementations. ROS 2 services are
RMW-specific on the wire: FastDDS serializes the bare request/response and
correlates the reply through `related_sample_identity`, while CycloneDDS
prefixes a 16-byte `{guid, seq}` header to both messages. The ddsz client
selects the dialect, and the ddsz server detects it per request (a bare decode
of a CycloneDDS payload consumes the body and leaves exactly the 16-byte
header). The script checks the ddsz client against rclpy servers and the ddsz
server against `ros2 service call` for both RMWs.

`run_participant_profile_interop.sh` loads the same FastDDS XML document
(`tools/interop/profile/fastdds_profile.xml`) in both stacks: ddsz through
`dds.qos_profiles` + `Config.applyProfile`, FastDDS through
`load_XML_profiles_file` + `create_participant_with_profile`. The profile
selects a UDPv4 user transport and disables the builtin transports. A ddsz
publisher and a FastDDS subscriber exchange samples, then the roles reverse,
so the script proves that the participant profile mapping is cross-vendor
compatible. It also caught that FastDDS 2.6 writes `<transport_id>` inside
`<userTransports>` even though the XSD spells the entry `<id>`; ddsz accepts
both.

`run_evolved_interop.sh` checks appendable type evolution: V2 adds
`@default(9) long second` to the V1 type. CycloneDDS 0.10.5 matches the
evolution in both directions and zero-fills the added member; ddsz matches it
and fills the declared default. The script also runs a ddsz V1 reader against
a CycloneDDS V2 writer, covering both reader-only and writer-only members.

`run_fastdds_bitset_interop.sh` exchanges a struct containing an IDL bitset
with a FastDDS 2.6.11 peer that uses the fastddsgen wire layout: a 3-bit
`char`, a 1-bit `bool`, a reserved 4-bit gap, a 10-bit `unsigned short` and
three 12-bit `short` fields. Both directions verify every bitfield, so a wrong
holder type, width, alignment or reserved-gap position is detected.

`run_fastdds_map_interop.sh` exchanges `map<string, unsigned long>` entries
with a FastDDS 2.6.11 peer. Both directions verify the entry count, key
strings, values and alignment, covering the plain-map CDR layout.

`run_fastdds_keyed_interop.sh` exchanges a `KeyedSample { uint32 id; uint32
seq; }` topic with FastDDS 2.6.11 and checks instance handles (RTPS KeyHash),
dispose and unregister. Both sides compute the same 16-byte handle for the
uint32 key (`00000001` padded to 16 bytes). The ddsz publisher sends dispose
for id 1 and dispose+unregister for id 2; FastDDS reports both instances as
disposed with matching handles. The FastDDS publisher disposes id 1 and
unregisters id 2 with autodispose (a single `PID_STATUS_INFO` with both
status bits); ddsz reports both as disposed, and every alive sample's
locally-computed handle matches the wire handle (`handle_mismatch=0`).

`run_fastdds_dynamic_interop.sh` uses a FastDDS `DynamicPubSubType`, which
advertises TypeInformation in FastDDS's XTypes 1.2 layout. ddsz parses that
legacy TypeInformation (including the CDR encapsulation prefix) and recovers
the minimal/complete type hashes and object sizes. FastDDS 2.6 does not
deliver the TypeObject body to ddsz's TypeLookup request (`resolved=0`), so
the default TypeConsistency policy falls back to the shared type name;
samples are then delivered normally. The script runs both a comptime
`TypedReader` and a runtime `DynamicReader` with the same `DynSample`
descriptor against the FastDDS publisher, then runs a runtime `DynamicWriter`
against a FastDDS dynamic subscriber; all three directions deliver samples.
`DISALLOW_TYPE_COERCION` and `force_type_validation` keep the strict
type-id/type-object requirements.

`run_cyclone_dynamic_typeinfo_interop.sh` builds the `DdszSample` type at
runtime and advertises the generated TypeObject. CycloneDDS 0.10.5 resolves
that TypeObject against its `idlc`-generated type, so the ddsz reader matches
under `DISALLOW_TYPE_COERCION` (identical minimal type-id) and receives every
Cyclone sample; a runtime `DynamicWriter` also feeds a Cyclone subscriber with
the expected payload.

`run_fastdds_ipv6_interop.sh` runs the same bitset exchange over IPv6 with
IPv4 multicast disabled. FastDDS 2.6 defaults to the global-scope group
`ff1e::ffff:efff:1` and derives IPv6 unicast locators from `::1`, so the
script writes a UDPv6 profile that joins ddsz's link-local group
`ff02::ffff:efff:1` and advertises the interface's link-local address as the
metatraffic and user unicast locator.

`run_ipv6_multicast_interop.sh` picks the first multicast-capable IPv6
interface, disables IPv4 multicast, and verifies that two ddsz participants
discover each other over `ff02::ffff:efff:1` and exchange data over IPv6
unicast locators.

`run_cyclone_ipv6_interop.sh` repeats that deployment against CycloneDDS
0.10.5 configured with `<Transport>udp6</Transport>` on the same interface.
CycloneDDS joins the IPv6 SPDP group derived from the IPv4 default, and the
script verifies discovery and data in both directions (Cyclone subscriber and
ddsz publisher, then ddsz subscriber and Cyclone publisher).

`run_fastdds_tcp_interop.sh` runs FastDDS 2.6.11's LARGE_DATA profile: SPDP is
bootstrapped over UDP multicast while SEDP and user data use FastDDS's RTCP
dialect. ddsz selects it with `DDSZ_TCP_DIALECT=fastdds` and advertises TCP
locators whose logical ports are the standard RTPS metatraffic/user port
numbers. FastDDS's TCP transport waits for a connection when its listening
port is higher than the peer's, so the script keeps the ddsz port
(`DDSZ_TCP_PORT`, default 60000) above the FastDDS port
(`FASTDDS_TCP_PORT`, default 5100). `RELIABLE=1` switches both sides to
reliable QoS and `LARGE=1` uses 100 KiB samples, which exercises
DATA_FRAG/HEARTBEAT_FRAG/NACK_FRAG over the RTCP stream.

`run_fastdds_tls_interop.sh` repeats that deployment with TLS 1.3: FastDDS
uses `TCPv4TransportDescriptor` with `apply_security=true` and OpenSSL PEM
files, ddsz uses the same X.509 material as DER (`DDSZ_TLS_CERT`,
`DDSZ_TLS_KEY`, `DDSZ_TLS_CA`), and both directions verify mutual
authentication plus encrypted RTCP/RTPS traffic. `RELIABLE=1` selects
reliable QoS.

`run_unicast_interop.sh` runs the UDP data path with multicast disabled on
both sides. It fixes the participant indexes (and therefore the RTPS unicast
ports) and points each side at the other's metatraffic port. `ddsz-tool`
accepts `DDSZ_NO_MULTICAST=1`, `DDSZ_PARTICIPANT_ID=<n>` and
`DDSZ_UDP_PEER=<ip>:<port>` for that deployment model.

`run_fastdds_identity_interop.sh` verifies DDS-RPC request/reply correlation
against FastDDS 2.6.11 in both directions: a ddsz writer attaches a related
sample identity (`PID_RELATED_SAMPLE_IDENTITY` 0x0083 plus the legacy 0x800f
FastDDS/RTI PID) and the FastDDS reader reports it, then a FastDDS writer
attaches one and the ddsz reader exposes it through `SampleInfo`.

`run_fastdds_positive_acks_interop.sh` verifies the RTPS 2.4
DisablePositiveACKsQoS against FastDDS 2.6.11: a FastDDS reliable reader with
the policy enabled advertises it, ddsz parses it from SEDP and keeps
delivering, and a ddsz reliable reader with the policy matches a FastDDS
writer that also enables it.

`run_fastdds_filter_reader_interop.sh` runs a FastDDS dynamic-type reader with
a `ContentFilteredTopic` (`seq > 100`). ddsz parses the reader's
`PID_CONTENT_FILTER_PROPERTY` (class, related topic, expression and
parameters), and FastDDS receives only samples above sequence 100.

`run_fastdds_content_filter_interop.sh` creates ddsz content-filtered readers
against a FastDDS publisher through both supported paths: a reader-level
filter (`DDSZ_CONTENT_FILTER='seq > 100'`) and a DDS `ContentFilteredTopic`
entity (`DDSZ_CONTENT_FILTER_TOPIC=ddsz/interop-filtered`). ddsz advertises
`PID_CONTENT_FILTER_PROPERTY` in SEDP, FastDDS matches the reader, and the
application only observes samples above sequence 100.

`run_fastdds_property_interop.sh` verifies `PID_PROPERTY_LIST` parsing: ddsz
decodes FastDDS 2.6.11's built-in participant property
`PARTICIPANT_TYPE=SIMPLE`. FastDDS 2.6 drops arbitrary application properties
from SPDP/SEDP, so application property round-trips are covered by the
ddsz-to-ddsz integration test.

DDS-Security oracle vectors (CycloneDDS 0.10.5 plugins) can be regenerated
with `tools/oracle/run_security_oracles.sh`. `ddsz-tool` loads a governance
XML with `DDSZ_SEC_GOVERNANCE=<path>` (unsigned local copy; peers receive the
signed document through their access-control plugin).

## Performance

Historical measurements on the development Jetson Thor are in
[`bench/RESULTS.md`](bench/RESULTS.md). Those workloads mix process layouts and
aggregation/drain paths, and the historical table below is kept as a record.

The current checked comparison is the two-process, three-engine UDP comparison
in [`bench/protocol/README.md`](bench/protocol/README.md), run with an equal
8 MiB receive buffer on all engines (ddsz's default) and full payload,
uniqueness, delivery and ACK validation. ddsz leads every category measured on
that host:

| 256 B workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort ping p50 / p99 | 7.4–7.8 / 11.6–23.7 us | 24.3–24.7 / 26.1–35.9 us | 16.4–17.0 / 37.7–44.2 us |
| Reliable ping p50 / p99 | 8.3 / 20.4–21.5 us | 35.5–35.9 / 40.4–41.4 us | 16.0 / 53.3–361.6 us |
| Best-effort unbatched | 442.7k/s | 146.0k/s | 282.1k/s |
| Best-effort batch-32 | 2189.0k/s | 184.3k/s | 530.5k/s |
| Reliable unbatched | 313.3k/s | 126.5k/s | 131.7k/s |
| Reliable batch-32 | 1416.5k/s | 131.6k/s | 380.1k/s |
| One writer, four readers | 6.6 ms | 54.2 ms | 87.1 ms |
| One writer, nine readers, all matched | 9.8–13.7 ms | 235.5–254.6 ms | 43.6–50.6 ms |
| Two / four interleaved writers | 2.63 / 3.48 ms | 21.44 / 21.31 ms | 9.97 / 8.72 ms |

Large-payload and history-mode checkpoints on the same host and setup
(3000x64 KiB for 64 KiB, 300x1 MiB for 1 MiB, three runs per engine):

| Workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| 64 KiB reliable KEEP_ALL p50 | 45.1–46.4 us | 78.4–78.7 us | 52.7–54.4 us |
| 64 KiB reliable KEEP_LAST depth 1 p50 | 45.3–45.6 us | 85.6–89.4 us | 51.9–53.3 us |
| 1 MiB reliable p50 | 805–818 us | 1504–1700 us | 7989–7996 us |
| 1 MiB best-effort p50 | 733–736 us | 1444–1469 us | 1181–1226 us |

The 64 KiB KEEP_LAST depth 1 case was 1106 us before the ACK-piggyback change
(keep-last-ping.md); the fragmented send path now uses scatter/gather
(scatter-send.md), and acknowledged volatile payloads are released from
history (history-chunks.md). ddsz's 1 MiB reliable p99 is about 12 ms in the
default application-poll mode because of the reactor handoff at 34-fragment
bursts; stopping the reactor after matching gives 1.2 ms (megabyte-ping.md).

Those numbers are one host, one payload family, UDP loopback and no shared
memory; they are not a claim about every deployment. Best-effort traffic still
drops samples when a burst outruns the host's UDP receive ceiling (about
1.65 GB/s here, capped by `net.core.rmem_max`), and the earlier 126-attempt
ReleaseFast run with its failures remains preserved under
`bench/protocol/evidence/`.

The [reader fragment recovery evidence](bench/protocol/evidence/fragment-feedback.md)
records receive-window-safe feedback and bounded retries under repeated
real SDK fragment loss. Its final larger checks deliver all 64 samples from
both FastDDS and CycloneDDS, with complete data and end-marker ACKs. The
report retains the preceding failures and scopes its timing to that recovery
workload.

The [RTPS message feedback evidence](bench/protocol/evidence/datagram-feedback.md)
records ACKNACK coalescing after complete message processing, genuine-gap and
protected-feedback packet regressions, alternating ordinary delivery runs and
owned reader UDP socket observations. It retains slow observations and relay
capacity failures alongside the final verification.

The [application receive evidence](bench/protocol/evidence/nonblocking-poll.md)
connects best-effort burst loss to the owned UDP socket drop counter, verifies
concurrent receive-buffer ownership and optional nonblocking take ingress,
and compares both receive modes against a frozen library with the same adapter.
It preserves default-mode losses and the timing variation in enabled mode.

`Config.receive_buffer_bytes` defaults to 8 MiB. It is a kernel cap, not an
allocation, and it raised burst absorption from 3-of-10 lossy runs to none in
the checked 20000-sample best-effort burst; the kernel clamps it to
`net.core.rmem_max` where that is lower.

Secured participants use the same application-thread receive path and decrypt
on the calling thread; a writer that advertises payload encryption but whose
key material has not arrived yet is dropped rather than delivered as
ciphertext. See [secured receive evidence](bench/protocol/evidence/secured-receive.md).

The [multi-writer evidence](bench/protocol/evidence/multiwriter.md) records a
direct-mapped remote-writer cache that replaced the single-entry burst cache:
two interleaved writers deliver 2.3x faster and four 1.6x faster with no loss.

The receive path is fuzzed at the participant entry point, not only at the
parsers: random, truncated, structured and extreme-sequence-number datagrams
are all handled without a crash, leak or overflow
([receive fuzz evidence](bench/protocol/evidence/receive-fuzz.md)).

The [receive cost attribution](bench/protocol/evidence/receive-cost.md) breaks
the receive path into per-message, per-sample and payload-size terms with an
in-tree measurement: taking costs about 40-44 ns, message parsing and lookup
about 54 ns per sample, and delivery about 80 ns plus a cache-bound payload
term. Removing the per-datagram feedback-batch zeroing took the one-sample
datagram path from 905 ns to 410 ns per sample.

The [receive throughput evidence](bench/protocol/evidence/receive-throughput.md)
records the application-only versus shared-reception comparison, the kernel
receive cost that bounds burst absorption, and a 1024/4096-byte cross-engine
matrix with every failed and lossy attempt retained.

The [cooperative reactor evidence](bench/protocol/evidence/reactor-spin.md)
records application-lease resumption, event-thread spin suppression and
NACK_FRAG emission ordering. Its repeated reliable application-mode p99
median changes from 217.6 us to 19.9 us with the same adapter; throughput
regressions, best-effort losses and failed reference cases are retained.

| Metric | ddsz | CycloneDDS 0.10.5 |
| --- | --- | --- |
| 256 B throughput, batched (batch 28) | 6.7M samples/s, 1640 MiB/s, 0 lost | 1.33M samples/s, 325 MiB/s, 0-6% lost |
| 1 KiB throughput, batched (batch 32) | 3.61M samples/s, 3530 MiB/s, <=0.1% lost | 1.18M samples/s, 1155 MiB/s, ~5% lost |
| 4 KiB throughput, batched (batch 32) | 1.33M samples/s, 5200 MiB/s, <=0.5% lost | 831k samples/s, 3247 MiB/s, 0 lost |
| 256 B throughput, plain `write()` | 3.55M samples/s, 868 MiB/s | not measured |
| 256 B throughput, batch 32 peak | 7.5M samples/s, 1850 MiB/s, 6-9% lost on this host | not measured |
| 256 B throughput, reliable batch 128 | 4.4M samples/s, 1085 MiB/s, 0 lost | 616k samples/s, 0 lost (`ddsperf` reliable) |
| Ping-pong latency, single-threaded `step(0)` (in-process) | 5.6 us p50, 7.1 us p99 | 8.1 us p50, 9.1 us p99 |
| Ping-pong latency, single-threaded `step(0)` (cross-process) | 7.0-7.3 us p50, 8.3-9.2 us p99 | 7.9-8.1 us p50, 9.0-9.6 us p99 |
| Ping-pong latency, reliable `step(0)` (cross-process) | 7.8-8.3 us p50, 10.4-11.1 us p99 | 7.9-8.1 us p50, 9.0-9.6 us p99 |
| Discovery + endpoint match, single-threaded `step(0)` | **0.62 ms median** (0.55-0.72 ms) | 1.2 ms median |
| Discovery + endpoint match, background event thread | 1.85 ms median (1.2-2.5 ms) | 1.2 ms median |
| Cross-process 256 B (batch 8) | 2.24M samples/s, 546 MiB/s, 0 lost | 1.33M samples/s, 325 MiB/s, 0-6% lost |
| Cross-process 256 B reliable (batch 32) | 2.21M-3.65M samples/s, 539-892 MiB/s, every sample acked | not measured |
| Cross-process 1 KiB reliable (batch 16) | 1.64M samples/s, 1604 MiB/s, every sample acked | not measured |
| Cross-process reliable ack barrier (`waitForAcknowledgments`) | 1.05 ms p50 default; **0.15 ms p50** with `ack_interval_us` 100 (100.5/145.9 ms without heartbeat prompting) | not measured |
| Cross-process ping-pong, background event threads | 10.3 us p50, 13.7 us p99 | 8.1 us p50, 9.1 us p99 |
| Cross-process ping-pong, `waitForData` with `spin_us` 200 | 10.5 us p50, 13.3-13.8 us p99 (19.0/21.1 without the spin phase) | not measured |
| Cross-process ping-pong, `waitForData` + `app_thread_data_poll` | **6.8-7.6 us p50, 8.3-8.9 us p99** | 7.9-8.1 us p50, 9.0-9.6 us p99 (`ddsperf`) |
| Multi-writer 4x, 256 B | 18.34M samples/s, 4479 MiB/s, 0 lost | not measured |
| Multi-writer 4x, batch 128 | 30.36M samples/s, 7413 MiB/s, 0 lost | not measured |
| TCP-only 256 B throughput, batch 32 | 5.50M samples/s, 1342 MiB/s | not measured |
| TCP-only 256 B reliable, batch 32 | 4.73M samples/s, 1155 MiB/s, 0 lost | not measured |
| TCP-only 1 KiB throughput, batch 32 | 2.75M samples/s, 2689 MiB/s, 0 lost | not measured |
| Checked UDP comparison, reliable aggregated (50k samples) | **2.34M/1.39M/614k samples/s** at 256 B/1 KiB/4 KiB, every sample delivered | 386k/282k/167k |
| Checked UDP comparison, pinned ping-pong | **6.6/6.9 us p50** best-effort/reliable | 17.0/16.0 us p50 |

FastDDS 3.6.2 in the same checked comparison measures 91k/39k/failed
samples/s reliable aggregated and 24.6/36.2 us p50; the three-repetition
medians and every retained failure are in
`bench/protocol/evidence/ack-feedback-3rep.md`.

RustDDS 0.14.3 on the same harness (`evidence/rustdds-comparison.md`) is
1.5x-8x slower in delivered best-effort throughput and 5x-8x higher in
ping-pong latency, and it fails every reliable 50k-sample case (256 B, 1 KiB,
4 KiB) that ddsz completes with every sample delivered.

FastDDS 2.6.11 on the same host delivers 114k/108k/117k samples/s at 256 B,
1 KiB and 4 KiB under line-rate best-effort publishing; the ddsz zero-loss
operating points are 59x, 33x and 11x higher (`bench/RESULTS.md`).

Ping-pong latency against FastDDS 2.6.11 with the same harness
(`tools/interop/fastdds_bench.cpp`): FastDDS p50 34.3 us / p99 43-48 us versus
ddsz single-threaded `step(0)` p50 7.0-7.3 us / p99 8.3-9.2 us.

Discovery convergence under the same two-participant writer/reader harness:
ddsz 0.62 ms median with a single-threaded `step(0)` loop and 1.85 ms with
background event threads, versus CycloneDDS 0.10.5 1.2 ms and FastDDS 2.6.11
4.9 ms (`tools/interop/run_discovery_bench.sh`).

```sh
# Benchmarks must be built optimized; the default zig build is Debug.
zig build bench -Doptimize=ReleaseFast
./zig-out/bin/ddsz-bench throughput 150 5 256 32
./zig-out/bin/ddsz-bench latency-sync 151 5000
# Cross-process single-threaded ping-pong (lowest latency):
./zig-out/bin/ddsz-bench pong-sync 151 12
./zig-out/bin/ddsz-bench ping-sync 151 5000
./zig-out/bin/ddsz-bench pong-wait 151 12
./zig-out/bin/ddsz-bench ping-wait 151 5000
./zig-out/bin/ddsz-bench pong-sync-reliable 151 12
./zig-out/bin/ddsz-bench ping-sync-reliable 151 5000
# Cross-process reliable: start the subscriber first, then the publisher.
./zig-out/bin/ddsz-bench sub-reliable 152 8
./zig-out/bin/ddsz-bench pub-reliable 152 2 256 32
# TCP-only loopback throughput (unicast bootstrap peer, no UDP sockets).
DDSZ_BENCH_TCP=1 ./zig-out/bin/ddsz-bench throughput 210 3 256 32
DDSZ_BENCH_TCP=1 ./zig-out/bin/ddsz-bench throughput-reliable 211 3 256 32
```

## Layout

```
src/cdr.zig                 CDR1 codec
src/rtps/types.zig          GUIDs, sequence numbers, locators, time
src/rtps/wire.zig           RTPS message/submessage framing
src/rtps/parameter.zig      ParameterList codec
src/transport/socket.zig    UDP sockets and address helpers
src/transport/tcp.zig       RTPS-over-TCP stream transport
src/sync.zig                Shared spin lock
src/idl/                    IDL lexer, parser, semantic analysis and Zig codegen
src/discovery/              SPDP and SEDP
src/dds/                    QoS, participant, reader state (reader.zig),
                            writer state and listeners (writer.zig), sample
                            value types (sample.zig), discovered endpoint
                            records and match sets (endpoint_record.zig),
                            discovery snapshots (endpoint_info.zig), reliable
                            receive window (reliable.zig), fragment
                            reassembly (fragment.zig)
bench/                      performance harness and measured results
tools/                      interop command-line tool and ddsz-idlc
tests/                      integration tests
```

## License

MIT. See [LICENSE](LICENSE).

## Design notes

- Local writer and reader destruction is deferred to the end of the current
  `step`: status dispatch, data notification and discovery callbacks run
  outside the participant mutex, and their pointer snapshots stay valid until
  the step finishes. Reader-match cache rebuilds triggered by application
  threads only set a dirty flag; the event thread rebuilds the cache before
  the next delivery.
- The receive path is zero-copy: parsed submessages borrow the receive buffer.
- The send path serializes into a reusable buffer per writer; no per-sample
  allocation in steady state.
- Alignment is tracked relative to the CDR stream origin, as required by
  DDS-XTypes, not to the enclosing datagram.
- Discovery and user traffic use the standard RTPS port mapping, so ddsperf,
  ROS 2, FastDDS and CycloneDDS participants can interoperate without custom
  configuration.
- Content filters run before a sample enters the reader queue, so
  ReadCondition/WaitSet only observe matching samples.

- Content-filtered readers advertise their original expression and parameters
  as `PID_CONTENT_FILTER_PROPERTY` with filter class `DDSSQL` and the RTPS 2.5
  §9.6.4.1 MD5 signature. Remote endpoint snapshots decode and expose the
  advertised filter. Samples carrying `PID_CONTENT_FILTER_INFO` use the
  writer's per-signature result when it matches the reader's signature, and
  fall back to local evaluation otherwise. Typed ddsz writers (both `Writer(T)` and `KeyedWriter(T, keys)`) compile
  the filters advertised by matched remote readers, evaluate each sample
  against them, and attach the resulting bitmap to their own samples.
- Coherent sets follow DDSI-RTPS 2.5 §8.7.6: every member carries
  `PID_COHERENT_SET` with the set's first sequence number, and
  `endCoherentSet` emits an end-of-coherent-set marker (empty DATA tagged
  `SEQUENCENUMBER_UNKNOWN`) whose sequence number tells the reader where the
  set ends. `Publisher.beginCoherentChanges`/`endCoherentChanges` open the set
  on every contained writer (writers created during the set join it), and
  each member additionally carries `PID_GROUP_COHERENT_SET` (the publisher
  group set id) and `PID_GROUP_SEQ_NUM` (publisher-wide write order).
  Coherent-access readers buffer members and release them in write order only
  after the whole set is present; reliable readers wait for retransmission
  instead of exposing a partial set, and a set that never completes is
  discarded after five seconds. With TOPIC or GROUP access scope the
  Subscriber tracks every contributing writer's end marker and releases the
  whole publisher set only when all of them closed; `begin_access`/
  `end_access` additionally gate delivery until the application is ready.
  Readers without coherent access ignore the markers. CycloneDDS 0.10.5 and
  FastDDS 2.6 both leave `begin_coherent_changes` unimplemented, so this
  feature is verified ddsz-to-ddsz and against the RTPS byte layout rather
  than cross-vendor.
- Tagged Zig unions map to IDL unions: the tag enum is the discriminator,
  declaration order gives the member ids and the tag values are the case
  labels. `xtypes.Alias(T, "name")` wraps a type as a named typedef: it
  encodes exactly like `T` (one field at offset zero) but advertises a
  `TK_ALIAS` TypeObject, so idlc-generated typedefs resolve to the same type
  id. Union member and enum literal names must match the IDL exactly for the
  minimal type id to match; complete type ids for nested named types use
  synthesized Zig names, which does not affect assignability because DDSI
  matching compares the minimal type objects.
- IDL bitmasks map to `packed struct(uN)` with one `bool` field per named
  flag and a `_reserved: uM` field for the unused bits; the backing integer
  is the `@bit_bound`. CDR serializes the packed struct as that integer, and
  the TypeObject records each flag's bit offset and name hash.
- `xtypes.Appendable(T)` (and `AppendableNamed(T, name)`) wraps a struct as
  an IDL `@appendable` type: the TypeObject carries IS_APPENDABLE, XCDR2
  writes a delimiter header before the body and advertises the delimited-CDR
  encapsulation (0x0009), while XCDR1 ignores extensibility. Nested
  appendable fields keep their own delimiter headers.
- Nested keyed structs declare their key fields with `pub const
  xtypes_key_fields = &[_][]const u8{...}`. Key serialization recurses into
  those fields (not the whole nested value), and TypeObject generation marks
  the nested members with IS_KEY.
- `xtypes.Mutable(T)` (and `MutableNamed(T, name)`) wraps a struct as an IDL
  `@mutable` type: the TypeObject carries IS_MUTABLE, XCDR2 advertises
  PL_CDR2 (0x000b) and writes a delimiter header followed by one
  EMHEADER-tagged member per field. A `pub const xtypes_member_ids =
  [_]u32{...}` declaration overrides the default declaration-order member
  ids for the mutable codec and TypeObjects. A `pub const
  xtypes_must_understand = &[_][]const u8{...}` declaration sets the
  EMHEADER must-understand bit and the TypeObject `IS_MUST_UNDERSTAND`
  flag; an unknown must-understand member makes the sample undecodable.
  A `pub const xtypes_non_serialized = &[_][]const u8{...}` declaration keeps
  the field in the Zig type but omits it from the wire format and
  TypeObject. The writer uses size-based length codes
  for primitives, ALSO_NEXT_INT for strings and NEXTINT for constructed
  types; the decoder accepts every length code, skips unknown members and
  zero-initializes absent fields. XCDR1 keeps the final-type layout.
- Ordered-access readers gate each writer on an expected sequence number:
  out-of-order samples are buffered (reliable) or skipped (best-effort) and
  released strictly in write order. Reliable gaps are held for
  retransmission; a gap that stays blocked for five seconds is released and
  counted as sample_lost. The gate sits in front of the normal acceptance
  pipeline, so coherent-set releases and retransmissions keep their order.
- IPv6 support covers unicast and multicast discovery: participants with
  `interface_ip_v6` open IPv6 user and metatraffic unicast sockets, advertise
  kind-2 locators in SPDP and SEDP, and prefer a peer's IPv6 locator. Setting
  `multicast_v6` additionally joins the link-local SPDP group
  (`ff02::ffff:efff:1`) on the configured interface, so IPv6-only deployments
  do not need IPv4 multicast. `ddsz-tool` exposes these as
  `DDSZ_IP6=<address>` and `DDSZ_MULTICAST6=1`
  when both sides have one. SPDP/SEDP metatraffic stays on IPv4 so dual-stack
  hosts can still discover each other. CycloneDDS 0.10.5 with
  `<Transport>udp6</Transport>` and FastDDS 2.6.11 with a UDPv6 profile
  interoperate over this path in both directions
  (`tools/interop/run_cyclone_ipv6_interop.sh`,
  `tools/interop/run_fastdds_ipv6_interop.sh`).
- Optional IDL members map to Zig `?T` fields. The TypeObject member carries
  IS_OPTIONAL; XCDR2 final/appendable structs write a presence byte before
  the value, while mutable members are omitted entirely when absent. XCDR1
  cannot represent absence, so optional members must be present there.
- IDL bitsets map to a Zig struct whose fields are the bitfields' holder types
  (`bool`, `i8`, `u16`, `i16`, ...) plus an `xtypes_bitset_fields` declaration
  listing the bit widths in declaration order. An empty name reserves bits
  without a struct field. The wire format matches fastddsgen: each named
  bitfield is serialized as its holder type with normal CDR alignment, and
  values are masked to the declared width on write and read. The TypeObject
  carries the computed bit positions, widths and holder types.
- IDL enums map to Zig enums. `@value(n)` sets explicit literal values and
  `@default_literal` emits `xtypes_default_literal`, which the TypeObject
  marks with `IS_DEFAULT`. `AppendableEnum(E, name)` wraps an enum with
  IS_APPENDABLE so peers may add literals; the wrapper encodes exactly like
  the enum. Enum assignability requires the same bit bound and, for final
  enums, identical literals; appendable enums merge literal sets and keep the
  names of shared values. Bitmask assignability requires the same bit bound
  and matching shared flag positions. Union assignability matches members by
  id, checks discriminator types, key flags and case labels, and recursively
  checks member types; a writer member missing from the reader is only
  accepted when the reader has a default member.
- IDL maps map to `Map(K, V, bound)`, a slice of key/value entries. CDR
  encodes the entry count followed by each key and value; the TypeIdentifier
  is a plain map carrying key and element type identifiers. Map bounds follow
  the `ignore_sequence_bounds` TypeConsistency policy.
- Nested Zig arrays flatten into one XTypes array TypeIdentifier with a bound
  sequence; the CDR layout remains row-major, so nested array encoding and a
  true multi-dimensional array descriptor describe the same bytes.
- `READER_DATA_LIFECYCLE` autopurge removes disposed or no-writer samples
  after the configured delays. The check runs on reader access and on incoming
  samples, throttled to one queue scan per 10 ms.
- A DataWriter with TRANSIENT or PERSISTENT durability is retired instead of
  freed when the application deletes it: the participant keeps its SEDP
  announcement and history, re-announces it to newly discovered participants,
  and replays the retained samples to late-joining readers. When
  `DurabilityService.cleanup_delay` is enabled and positive, the retired
  writer is freed (and its SEDP endpoint disposed) once the delay elapses
  after the last matched reader leaves. With `Config.persistence_dir` and a
  pinned `guid_prefix`, reliable TRANSIENT/PERSISTENT writers also keep a
  CRC-protected append-only log and restore their history and sequence
  numbers when the same writer is recreated after a restart.
- IDL unions that cannot map to a Zig tagged union use `UnionInfo`: the
  generated type is a struct with `discriminator` and a `payload` tagged
  union, plus a comptime `xtypes_union` descriptor listing each member's
  labels and default flag. CDR writes the discriminator followed by the
  active payload; decoding selects by label or falls back to the default.
  Appendable unions add a DHEADER in XCDR2; mutable unions encode the
  discriminator as member 0 (must-understand) and the selected case as the
  next EMHEADER member, matching CycloneDDS. TypeObjects carry the
  corresponding extensibility flag, `IS_DEFAULT` and the full label list.
- Recursive types use the DDS-XTypes SCC identifier: every component member's
  TypeObject is emitted with zero-hash placeholder SCC references, the
  component hash is `MD5(XCDR2(TypeObjectSeq))[0..14]`, including the sequence
  DHEADER, count and member alignment (members sorted by protocol type name).
  The final TypeObjects are re-emitted
  with that hash. Endpoints advertise the SCC TypeIdentifier in
  `TypeInformation`; SEDP matching and TypeLookup compare/encode the
  component hash plus `scc_length`/`scc_index`, and the TypeObject registry
  keys members by the full SCC id. Assignability resolves SCC members by the
  full id and keeps a coinductive pair set so recursive comparisons
  terminate.
- `string<N>` maps to `cdr.BoundedStr(N)` (and `wstring<N>` to
  `cdr.BoundedWStr(N)`); the wire encoding is identical to the unbounded
  wrapper, while the TypeObject advertises the bound. `sequence<T, N>` maps to
  `xtypes.Sequence(T, N)`, a slice with an `items` field and a bounded plain
  sequence TypeIdentifier. Unbounded strings/sequences keep the simpler
  `cdr.Str`/`[]const T` forms with an unbounded TypeIdentifier.
- `ddsz-idlc` emits file-scope type aliases (`__t_demo_Point = demo.Point`)
  for every named type and uses them in generated field types. This keeps the
  ergonomic nested-module layout while remaining correct when an IDL
  declaration shadows a module name. Key fields, typedef aliases and
  `@appendable`/`@mutable` wrappers are unwrapped by the key serialization
  and content-filter paths, so generated keyed extensible types work with
  `KeyedWriter`, `KeyedReader` and filtered readers.
- IDL `wchar`/`wstring` map to `cdr.WChar`/`cdr.WStr` and follow OMG CDR:
  16-bit code units, a 32-bit element count, and a terminating NUL included in
  the count on write. Reads also accept Fast-CDR 2.x's count-without-NUL form.
  FastDDS 2.6 (Fast-CDR 1.x) serializes wchar as 32-bit values, which is not
  CDR-conformant; newer FastDDS (Fast-CDR 2.x) uses 16-bit code units.
  CycloneDDS 0.10.5's `idlc` rejects wide characters, so no reference stack on
  this host can act as a wide-character interop peer; the feature is verified
  with byte-exact CDR layouts, strict TypeObject matching and ddsz-to-ddsz
  typed/dynamic exchange.
- IDL `long double` maps to Zig `f128` and is serialized as IEEE 754
  binary128: 16 bytes, aligned to 8 in XCDR1 and to 4 under the XCDR2 cap.
  The byte layout matches Fast-CDR 1.0.24 on aarch64 (`sizeof(long double)`
  is 16 and the encoding is binary128). On targets where `long double` is
  80-bit extended precision the reference stack uses a different value
  layout, so cross-implementation interop requires matching binary128
  semantics.
- Endpoint matching follows the DDS offered/requested rules: a reliable reader
  needs a reliable writer, offered durability must cover the request, offered
  deadline/latency budget/liveliness lease must be at least as strict, offered
  liveliness kind and destination order must be at least as strong, and
  partition names must overlap. Liveliness and latency budget travel in SEDP
  (`PID_LIVELINESS`, `PID_LATENCY_BUDGET`).
- FastDDS 2.6 serializes `TypeInformation` as a CDR-encapsulated plain struct
  (minimal then complete `TypeIdentifierWithDependencies`, no XCDR2 delimiter
  or EMHEADER framing). ddsz tries the XTypes 1.3 layout first and falls back
  to this legacy layout, recovering the type hashes and object sizes.
