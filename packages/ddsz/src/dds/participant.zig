//! DDS DomainParticipant with RTPS SPDP discovery.
//!
//! The participant owns four UDP sockets (metatraffic multicast/unicast and
//! user multicast/unicast), announces itself with SPDP, tracks remote
//! participants and expires their leases. SEDP and user endpoints build on the
//! same event loop.

const std = @import("std");
const posix = std.posix;
const cdr = @import("../cdr.zig");
const type_lookup_client = @import("xtypes/type_lookup_client.zig");
const types = @import("../rtps/types.zig");
const wire = @import("../rtps/wire.zig");
const parameter = @import("../rtps/parameter.zig");
const spdp = @import("../discovery/spdp.zig");
const sedp = @import("../discovery/sedp.zig");
const pmd = @import("../discovery/participant_message.zig");
const security_participant = @import("security_participant.zig");
const security_log = @import("security_log.zig");
const persistence_mod = @import("persistence.zig");
const sec_crypto = @import("security.zig");
const security_endpoint = @import("security_endpoint.zig");
const security_exchange = @import("security_exchange.zig");
const security_governance = @import("security_governance.zig");
const security_permissions = @import("security_permissions.zig");
const security_signed_document = @import("security_signed_document.zig");
const security_keyexchange = @import("security_keyexchange.zig");
const qos = @import("../dds/qos.zig");
const qos_profiles = @import("qos_profiles.zig");
const key_mod = @import("key.zig");
const coherent = @import("coherent.zig");
const ordered = @import("ordered.zig");
const status = @import("status.zig");
const builtin = @import("builtin.zig");
const reliable_mod = @import("reliable.zig");
const sample_mod = @import("sample.zig");
const history_arena = @import("history_arena.zig");
const endpoint_info_mod = @import("endpoint_info.zig");
const endpoint_record_mod = @import("endpoint_record.zig");
const writer_mod = @import("writer.zig");
const HeartbeatRange = @import("writer/heartbeat.zig").Range;
const recovery_mod = @import("writer/recovery.zig");
const backpressure_mod = @import("writer/backpressure.zig");
const fragment_repair_mod = @import("writer/fragment_repair.zig");
const sample_repair_mod = @import("writer/sample_repair.zig");
const datagram_feedback = @import("reader/datagram_feedback.zig");
const application_poll_mod = @import("reader/application_poll.zig");
const reactor_loop_mod = @import("reactor_loop.zig");
const discovery_server_mod = @import("discovery_server.zig");

pub const LocalWriter = writer_mod.LocalWriter;
pub const LocalReader = @import("reader.zig").LocalReader;
pub const InstanceOwner = @import("reader.zig").InstanceOwner;
pub const ReaderListener = writer_mod.ReaderListener;
pub const WriterListener = writer_mod.WriterListener;
const StatusEvent = writer_mod.StatusEvent;

/// A pending INCONSISTENT_TOPIC notification for a local Topic.
const TopicStatusEvent = struct {
    topic: *Topic,
    mask: u32,
};

pub const EndpointRecord = endpoint_record_mod.EndpointRecord;

/// Remote endpoint usage of one topic, for the DCPSTopic builtin reader.
/// `type_name` is owned by the participant.
const TopicEndpointCount = struct {
    count: u32,
    type_name: []u8,
};

/// Local endpoints on one topic. A remote SEDP announcement only revisits
/// these instead of scanning every writer and reader in the participant,
/// which turned discovery into O(endpoints^2) for many-topic domains.
const LocalTopicEndpoints = struct {
    writers: std.ArrayListUnmanaged(*LocalWriter) = .empty,
    readers: std.ArrayListUnmanaged(*LocalReader) = .empty,
};

/// Remote endpoints on one topic, keyed by GUID so record pointers stay
/// stable across map rehashes. Matching a local endpoint then costs one
/// lookup plus the endpoints that can actually share its topic.
const RemoteTopicEndpoints = struct {
    writers: std.ArrayListUnmanaged(types.Guid) = .empty,
    readers: std.ArrayListUnmanaged(types.Guid) = .empty,
};
pub const MatchedReader = endpoint_record_mod.MatchedReader;
pub const MatchedWriter = endpoint_record_mod.MatchedWriter;
pub const OriginKey = endpoint_record_mod.OriginKey;
const RemoteWriterKeys = endpoint_record_mod.RemoteWriterKeys;

pub const DiscoveredParticipant = endpoint_info_mod.DiscoveredParticipant;
pub const RemoteEndpointInfo = endpoint_info_mod.RemoteEndpointInfo;

pub const Sample = sample_mod.Sample;
pub const InstanceState = sample_mod.InstanceState;
pub const SampleState = sample_mod.SampleState;
pub const ViewState = sample_mod.ViewState;
pub const ReceivedSample = sample_mod.ReceivedSample;
pub const SampleInfo = sample_mod.SampleInfo;
pub const WriteParams = sample_mod.WriteParams;
pub const QueuedSample = sample_mod.QueuedSample;
const queuedSampleMatches = sample_mod.queuedSampleMatches;
const fragment_mod = @import("fragment.zig");
const property = @import("property.zig");
const content_filter = @import("content_filter.zig");
const content_filtered_topic_mod = @import("content_filtered_topic.zig");
const data_tags = @import("data_tags.zig");
const dynamic_data_mod = @import("dynamic_data.zig");
const multi_topic_mod = @import("multi_topic.zig");
const topic_mod = @import("topic.zig");
const pubsub_mod = @import("pubsub.zig");
pub const Topic = topic_mod.Topic;
pub const TopicQos = topic_mod.TopicQos;
pub const ContentFilteredTopic = content_filtered_topic_mod.ContentFilteredTopic;
pub const MultiTopic = multi_topic_mod.MultiTopic;

/// DDS TopicDescription: a Topic, ContentFilteredTopic or MultiTopic.
pub const TopicDescription = union(enum) {
    topic: *Topic,
    content_filtered_topic: *ContentFilteredTopic,
    multi_topic: *MultiTopic,

    pub fn getName(self: TopicDescription) []const u8 {
        return switch (self) {
            .topic => |topic| topic.name,
            .content_filtered_topic => |cft| cft.name,
            .multi_topic => |mt| mt.name,
        };
    }

    pub fn getTypeName(self: TopicDescription) []const u8 {
        return switch (self) {
            .topic => |topic| topic.type_name,
            .content_filtered_topic => |cft| cft.getTypeName(),
            .multi_topic => |mt| mt.getTypeName(),
        };
    }

    pub fn getParticipant(self: TopicDescription) *Participant {
        return switch (self) {
            .topic => |topic| topic.participant,
            .content_filtered_topic => |cft| cft.participant,
            .multi_topic => |mt| mt.participant,
        };
    }
};
pub const Publisher = pubsub_mod.Publisher;
pub const Subscriber = pubsub_mod.Subscriber;
pub const PublisherQos = pubsub_mod.PublisherQos;
pub const SubscriberQos = pubsub_mod.SubscriberQos;
pub const PublisherListener = pubsub_mod.PublisherListener;
pub const SubscriberListener = pubsub_mod.SubscriberListener;

pub const RX_WINDOW = reliable_mod.RX_WINDOW;
pub const ACK_BITMAP_BITS = reliable_mod.ACK_BITMAP_BITS;
pub const ReliableRxState = reliable_mod.ReliableRxState;
pub const FragKey = fragment_mod.FragKey;
pub const FragmentAssembly = fragment_mod.FragmentAssembly;
const xtypes = @import("xtypes.zig");
const coercion = @import("xtypes/coercion.zig");
const transport = @import("../transport/socket.zig");
const local_bus_mod = @import("../local_bus.zig");
pub const local_background = @import("../local_ipc/background_poll.zig");
const acceptance_mod = @import("reader/acceptance.zig");
const ipc_capability_mod = @import("../local_ipc/capability.zig");
const in_process_mod = @import("in_process.zig");
const tcp_transport = @import("../transport/tcp.zig");

pub const Error = error{
    InvalidDomain,
    InvalidConfig,
    NoFreeParticipantPort,
    OutOfMemory,
    SocketFailed,
    ThreadSpawnFailed,
    Timeout,
    CoherentAccessNotEnabled,
    NoCoherentSet,
    NotEnabled,
    TopicTypeMismatch,
    TopicInUse,
    UnknownTopic,
    ContainsEntities,
    InvalidExpression,
    TooManyParameters,
    PreconditionNotMet,
    TypeMismatch,
    UnknownField,
    InvalidValue,
    MissingMember,
    ValueOutOfRange,
    SecurityInitFailed,
    SecurityFailed,
    NotAllowedByPermissions,
    PersistenceFailed,
} || cdr.Error || transport.Error || tcp_transport.Error;

/// TLS 1.3 identity for RTPS over TCP (DDS-Security transport binding).
pub const TcpTlsConfig = struct {
    certificate_chain: []const []const u8,
    private_key_der: []const u8,
    trusted_ca_der: []const u8,
    server_name: ?[]const u8 = null,
    require_client_certificate: bool = true,
};

/// Remote participant state passed to ParticipantListener.on_participant_discovery.
/// Name and user data are copied into fixed buffers so the callback owns them.
pub const ParticipantDiscoveryInfo = struct {
    guid_prefix: types.GuidPrefix = .{},
    lease_duration: types.Duration = .{},
    builtin_endpoints: u32 = 0,
    metatraffic_unicast: ?types.Locator = null,
    default_unicast: ?types.Locator = null,
    name_buf: [128]u8 = [_]u8{0} ** 128,
    name_len: usize = 0,
    user_data_buf: [128]u8 = [_]u8{0} ** 128,
    user_data_len: usize = 0,
    alive: bool = true,

    pub fn name(self: *const ParticipantDiscoveryInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn userData(self: *const ParticipantDiscoveryInfo) []const u8 {
        return self.user_data_buf[0..self.user_data_len];
    }
};

/// DDS builtin subscriber view over the participant's discovery readers.
pub const BuiltinSubscriber = struct {
    participant: *Participant,

    pub fn getDataReaders(self: *const BuiltinSubscriber, gpa: std.mem.Allocator) ![]*builtin.Reader {
        const participant = self.participant;
        participant.mutex.lock();
        defer participant.mutex.unlock();
        return gpa.dupe(*builtin.Reader, participant.builtin_readers.items);
    }

    pub fn participantReader(self: *const BuiltinSubscriber) ?*builtin.Reader {
        return self.readerOf(.participant);
    }

    pub fn topicReader(self: *const BuiltinSubscriber) ?*builtin.Reader {
        return self.readerOf(.topic);
    }

    pub fn publicationReader(self: *const BuiltinSubscriber) ?*builtin.Reader {
        return self.readerOf(.publication);
    }

    pub fn subscriptionReader(self: *const BuiltinSubscriber) ?*builtin.Reader {
        return self.readerOf(.subscription);
    }

    fn readerOf(self: *const BuiltinSubscriber, kind: builtin.Kind) ?*builtin.Reader {
        const participant = self.participant;
        participant.mutex.lock();
        defer participant.mutex.unlock();
        for (participant.builtin_readers.items) |reader| {
            if (reader.kind == kind) return reader;
        }
        return null;
    }
};

/// Mutable DomainParticipant QoS. The slices borrow participant-owned
/// storage and remain valid until the next `setQos` or participant
/// destruction.
pub const ParticipantQos = struct {
    user_data: []const u8 = "",
    properties: property.Set = .{},
};

/// DomainParticipant-level listener. Status and data callbacks act as the
/// last fallback when neither the entity nor its Publisher/Subscriber has a
/// listener.
pub const ParticipantListener = struct {
    context: ?*anyopaque = null,
    on_participant_discovery: ?*const fn (context: ?*anyopaque, participant: *Participant, peer: ParticipantDiscoveryInfo) void = null,
    on_publication_matched: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.MatchedStatus) void = null,
    on_offered_deadline_missed: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.DeadlineMissedStatus) void = null,
    on_liveliness_lost: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.CountStatus) void = null,
    on_offered_incompatible_qos: ?*const fn (context: ?*anyopaque, writer: *LocalWriter, st: status.IncompatibleQosStatus) void = null,
    on_subscription_matched: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.MatchedStatus) void = null,
    on_liveliness_changed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.LivelinessChangedStatus) void = null,
    on_requested_deadline_missed: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.DeadlineMissedStatus) void = null,
    on_sample_rejected: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.SampleRejectedStatus) void = null,
    on_sample_lost: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.CountStatus) void = null,
    on_requested_incompatible_qos: ?*const fn (context: ?*anyopaque, reader: *LocalReader, st: status.IncompatibleQosStatus) void = null,
    on_data_on_readers: ?*const fn (context: ?*anyopaque, subscriber: *Subscriber) void = null,
    on_data_available: ?*const fn (context: ?*anyopaque, reader: *LocalReader) void = null,
};

pub const Config = struct {
    domain_id: u32 = 0,
    /// Enable same-host shared-memory delivery for user data. Both peers must
    /// enable this; local readers then receive samples through `packages/ipc`
    /// instead of UDP/TCP.
    local_ipc: bool = false,
    /// Local IPC registry directory. Null uses
    /// `/tmp/commz-ddsz-<uid>-<domain>`.
    local_ipc_registry_dir: ?[]const u8 = null,
    /// Payload budget for local IPC topics when the writer does not advertise
    /// an XTypes type size. Bounds the per-sample shared-memory block.
    local_ipc_max_payload: u32 = 64 * 1024,
    /// Complete mapping budget for one local IPC topic, including rings,
    /// headers and page padding. Deep histories are clamped to this limit.
    local_ipc_block_budget: u64 = 64 * 1024 * 1024,
    /// Total mapped bytes owned by this local bus, including active/retired
    /// generations and wake topics. Admission includes migration overlap;
    /// insufficient capacity keeps delivery on RTPS.
    local_ipc_total_budget: u64 = 256 * 1024 * 1024,
    /// Payloads at or above this size are delivered zero-copy: the reader
    /// queue keeps the shared block instead of copying it. Smaller samples
    /// are copied because the block bookkeeping costs more than the copy.
    /// Set to 0 to force zero-copy for every sample.
    local_ipc_zero_copy_threshold: u32 = 4096,
    /// Single-writer/single-reader local fast path: topics use the IPC SPSC
    /// cached/compact ring, flat free list and single-reference blocks. A
    /// second local writer or reader on a topic degrades that topic to UDP.
    local_ipc_lean: bool = false,
    /// Dynamic local-IPC segment growth: a sample that does not fit the
    /// topic's block creates a new generation of the segment with a
    /// power-of-two block size (iceoryx2 PowerOfTwo semantics), migrates the
    /// local readers and advertises the new name through the registry so
    /// readers in other processes follow. Single-writer topics only (lean
    /// mode enforces that). Off by default; without it oversized samples
    /// fall back to RTPS.
    local_ipc_grow: bool = false,
    /// Read the coarse monotonic clock for the per-sample write time and
    /// source timestamp. `clock_gettime(MONOTONIC)` costs 65-70 ns on hosts
    /// without a fast vDSO; the coarse clock costs ~9 ns but quantizes
    /// timestamps to the kernel tick (typically 1-4 ms). `null` (the default)
    /// means "auto": lean participants use the coarse clock for best-effort
    /// volatile writers with no remote matched reader, where the timestamp
    /// only ever reaches local readers. Set `true`/`false` to force a mode.
    coarse_source_timestamps: ?bool = null,
    /// DDSI domain tag. Participants only discover each other when their tags
    /// are identical; the empty tag only matches other untagged participants.
    /// The slice must outlive the participant.
    domain_tag: []const u8 = "",
    /// Optional DomainParticipant listener.
    listener: ?ParticipantListener = null,
    participant_id: ?u16 = null,
    name: []const u8 = "",
    /// Local interface address used in locators. 0.0.0.0 selects the route to
    /// the default multicast group automatically.
    interface_ip: [4]u8 = .{ 0, 0, 0, 0 },
    /// Additional local IPv4 interface addresses. They are advertised as
    /// unicast locators and join the multicast group alongside
    /// `interface_ip`, so the participant is reachable on every listed
    /// subnet.
    interface_ips: []const [4]u8 = &.{},
    /// Local IPv6 address advertised for user traffic. When set, the
    /// participant opens an IPv6 user-unicast socket and advertises a kind-2
    /// default-unicast locator in addition to the IPv4 one.
    interface_ip_v6: ?[16]u8 = null,
    /// Pinned participant GUID prefix. A stable prefix keeps writer GUIDs
    /// stable across restarts, which disk persistence uses to find the
    /// previous history. Null generates a random prefix.
    guid_prefix: ?types.GuidPrefix = null,
    /// Directory for TRANSIENT/PERSISTENT writer logs. Null keeps durable
    /// history in memory only.
    persistence_dir: ?[]const u8 = null,
    /// fsync every persisted sample. False batches durability to close, which
    /// keeps the write path fast at the cost of losing the last writes on a
    /// hard crash.
    persistence_fsync: bool = false,
    lease_duration_ms: u64 = 10_000,
    announce_interval_ms: u64 = 3_000,
    /// Number of SEDP samples retained for retransmission to late joiners.
    /// Raise this for creation bursts with more endpoints. Unacknowledged
    /// samples are never evicted below the peer watermark, so initial
    /// discovery survives bursts larger than the limit; the limit only
    /// bounds history that every known peer already acknowledged. 16384
    /// covers the tested 10000-topic late-join case. Zero is rejected.
    sedp_history_limit: usize = 16384,
    /// Requested kernel receive buffer per UDP socket. This is a cap, not an
    /// allocation: memory is committed only as datagrams queue up. 8 MiB
    /// (doubled by Linux, capped by net.core.rmem_max) absorbed a 20000-sample
    /// best-effort burst with no loss where 4 MiB dropped packets, and costs
    /// nothing for idle participants.
    receive_buffer_bytes: u32 = 8 * 1024 * 1024,
    /// Reliable-writer pacing window in unacknowledged payload bytes. Zero
    /// uses `receive_buffer_bytes`, which approximates the peer's receive
    /// buffering when both sides share the configuration. A burst larger than
    /// the peer's socket buffer is dropped and repaired, so pacing to this
    /// window trades a little burst rate for a much shorter repair tail.
    max_inflight_bytes: usize = 0,
    max_participants: usize = 1024,
    debug_packets: bool = false,
    /// Maximum UDP payload used when coalescing samples. 32000 is the best
    /// zero-loss operating point measured on the reference host; lower it to
    /// the path MTU for wide-area deployments.
    max_datagram_bytes: usize = 32000,
    /// Fragment size for samples that do not fit in one datagram.
    fragment_size: u16 = 1024,
    /// Reject fragmented samples larger than this.
    max_sample_size: usize = 16 * 1024 * 1024,
    /// Test hook: drop roughly one in N outgoing user packets (0 disables).
    drop_every_n: u32 = 0,
    /// Busy-poll the sockets for this many microseconds before blocking.
    /// Zero uses a normal blocking poll.
    spin_us: u64 = 0,
    /// Let `waitForData` and empty nonblocking `take`/`takeInto` calls receive
    /// user-unicast datagrams directly. This is the default because it removes
    /// the cross-thread handoff from the latency path; secured participants
    /// decrypt on the calling thread and the reactor resumes user sockets
    /// after 1 ms of application inactivity, so listener-only applications
    /// keep working. Saturated receives grow to 32 packets per family and
    /// sparse replies use one. Reserves 2 MiB of receive buffers; listener
    /// callbacks stay on the event thread. Concurrent callers do not wait for
    /// buffer access. Set false for reactor-only reception.
    app_thread_data_poll: bool = true,
    /// Minimum interval between positive ACKs from a reader endpoint, in
    /// microseconds. Lower it (on both peers) to shorten acknowledged-write
    /// barriers at the cost of more ACK traffic; the default is the
    /// historical 1 ms throttle.
    ack_interval_us: u64 = 1000,
    /// Enable ParticipantMessage liveliness transmissions.
    pmd_enabled: bool = true,
    /// Participant user data announced in SPDP.
    user_data: []const u8 = "",
    /// Participant PropertyQosPolicy announced in SPDP. Slices must outlive
    /// the participant.
    properties: property.Set = .{},
    /// DDS EntityFactory.autoenable_created_entities. When false, writers and
    /// readers start disabled: they are not announced through SEDP and do not
    /// join match sets until `enable()` is called.
    autoenable_created_entities: bool = true,
    /// TCP listener port for RTPS over TCP. When set, a stream listener is
    /// opened and TCP unicast locators are advertised alongside UDP ones.
    /// Zero asks the kernel for an ephemeral port.
    tcp_port: ?u16 = null,
    /// Open only the TCP transport: no UDP sockets or multicast are used.
    /// Requires `tcp_port` and at least one `initial_peers` entry (or an
    /// inbound connection) to bootstrap discovery.
    tcp_only: bool = false,
    /// TCP stream framing used for outbound connections. `.fastdds` selects
    /// the RTCP dialect (logical ports, bind/open handshake) used by
    /// FastDDS's LARGE_DATA deployments; `.cyclone` is the CycloneDDS
    /// MSG_LEN dialect. Inbound framing is detected automatically.
    tcp_dialect: tcp_transport.Dialect = .cyclone,
    /// TLS 1.3 protection for every RTPS-over-TCP connection. Requires
    /// `tcp_port` (or `tcp_only`). All DER slices must outlive the
    /// participant.
    tcp_tls: ?TcpTlsConfig = null,
    /// Unicast discovery peers. `kind` selects UDP or TCP; these are the
    /// bootstrap addresses in multicast-less deployments.
    initial_peers: []const transport.Address = &.{},
    /// FastDDS Discovery Server client mode: announce to these server
    /// addresses (unicast, addressed to the server GUID prefix) instead of
    /// multicasting. The server relays participant discovery between clients.
    discovery_servers: []const transport.Address = &.{},
    /// GUID prefix of the discovery server. Null uses the FastDDS default
    /// `44.53.00.5f.45.50.52.4f.53.49.4d.41` ("DS._EPROSIMA") for every server
    /// in `discovery_servers`.
    discovery_server_guid_prefix: ?types.GuidPrefix = null,
    /// Per-server GUID prefixes, parallel to `discovery_servers`. Missing
    /// entries fall back to `discovery_server_guid_prefix` and then to the
    /// FastDDS server-id schema (`44.53.<index>...`). This supports FastDDS
    /// multi-server redundancy, where each server has its own prefix.
    discovery_server_prefixes: []const types.GuidPrefix = &.{},
    /// FastDDS SUPER_CLIENT role: a client that receives every piece of
    /// discovery information known by its server, not only the endpoints that
    /// match its own topics. Requires `discovery_servers`; mutually exclusive
    /// with `discovery_server_mode`.
    discovery_server_super_client: bool = false,
    /// Run as a FastDDS-compatible Discovery Server. The participant listens
    /// for client SPDP on its metatraffic unicast locator (default port
    /// 11811), keeps the discovery database and relays PDP/SEDP between
    /// clients. Multicast discovery is disabled in this mode.
    discovery_server_mode: bool = false,
    /// Optional Discovery Server crash-recovery file. The server writes its
    /// participant/endpoint database here and restores it on startup.
    discovery_server_backup_path: []const u8 = "",
    /// Other Discovery Servers this server forwards client discovery to.
    /// `discovery_server_peer_prefixes` is parallel and supplies each peer's
    /// GUID prefix.
    discovery_server_peers: []const transport.Address = &.{},
    discovery_server_peer_prefixes: []const types.GuidPrefix = &.{},
    /// Override the metatraffic unicast port. Discovery servers normally
    /// listen on 11811 regardless of the domain/participant id mapping.
    metatraffic_port: ?u16 = null,
    /// RTPS vendor id advertised in SPDP/SEDP. Null uses ddsz's id, except in
    /// Discovery Server client mode where the FastDDS server only accepts its
    /// own vendor id (0x010f).
    vendor_id: ?[2]u8 = null,
    /// XTypes primitive widening between ddsz peers. Both participants must
    /// advertise the `ddsz.type_coercion` capability; widening is then
    /// enabled only for final structs whose members are all primitives.
    /// Disabling it also stops advertising the capability.
    allow_primitive_widening: bool = true,
    /// Open the UDP multicast sockets and send SPDP to the domain multicast
    /// group. Disable for cloud/container networks without multicast; pair
    /// with `initial_peers` so discovery still converges.
    multicast: bool = true,
    /// IPv6 multicast discovery. Requires `interface_ip_v6` to name a
    /// multicast-capable interface; independent from the IPv4 `multicast`
    /// switch so IPv6-only deployments can disable IPv4 multicast.
    multicast_v6: bool = false,
    /// DDS-Security identity. When set, the participant advertises an SPDP
    /// identity token and authenticates peers over the stateless message
    /// endpoint.
    security: ?security_participant.Config = null,
};

/// Result of applying a FastDDS participant profile to a `Config`.
pub const AppliedParticipantProfile = struct {
    /// TLS files referenced by the selected TCP transport. The caller loads
    /// and converts them and sets `Config.tcp_tls`; the mapping never
    /// silently downgrades a TLS transport to plaintext.
    tls: ?qos_profiles.TlsFiles = null,
    /// Transport descriptor that supplied `tls`.
    tls_transport: []const u8 = "",
};

/// Apply a parsed FastDDS `<participant>` profile and the transports it
/// selects to `config`. Slices assigned to the config borrow the `Profiles`
/// arena, so keep the `Profiles` value alive for the participant's lifetime.
/// Unsupported transports (SHM, or a profile that selects no transport at
/// all) return `error.UnsupportedTransport` instead of silently changing the
/// requested transport.
pub fn applyParticipantProfile(
    config: *Config,
    profiles: *const qos_profiles.Profiles,
    name: []const u8,
) !AppliedParticipantProfile {
    const profile = profiles.participant(name) orelse return error.ProfileNotFound;
    if (profile.domain_id) |id| config.domain_id = id;
    if (profile.rtps_name.len != 0) config.name = profile.rtps_name;
    if (profile.guid_prefix) |prefix| config.guid_prefix = .{ .bytes = prefix };
    if (profile.participant_id) |id| config.participant_id = id;
    if (profile.receive_buffer_bytes) |bytes| config.receive_buffer_bytes = bytes;
    if (profile.lease_duration_ms) |ms| config.lease_duration_ms = ms;
    if (profile.announce_interval_ms) |ms| config.announce_interval_ms = ms;

    var applied = AppliedParticipantProfile{};
    var selected_udp = false;
    var selected_tcp = false;
    var assigned_v4 = false;
    var assigned_v6 = false;
    for (profile.user_transports) |transport_id| {
        const descriptor = profiles.transport(transport_id) orelse continue;
        switch (descriptor.kind) {
            .udp_v4 => {
                selected_udp = true;
                if (!assigned_v4 and descriptor.interfaces_v4.len > 0) {
                    config.interface_ip = descriptor.interfaces_v4[0];
                    config.interface_ips = descriptor.interfaces_v4[1..];
                    assigned_v4 = true;
                }
                if (descriptor.receive_buffer_bytes) |bytes| config.receive_buffer_bytes = bytes;
            },
            .udp_v6 => {
                selected_udp = true;
                if (!assigned_v6 and descriptor.interfaces_v6.len > 0) {
                    config.interface_ip_v6 = descriptor.interfaces_v6[0];
                    assigned_v6 = true;
                }
                if (descriptor.receive_buffer_bytes) |bytes| config.receive_buffer_bytes = bytes;
            },
            .tcp_v4, .tcp_v6 => {
                selected_tcp = true;
                config.tcp_port = if (descriptor.listening_ports.len > 0) descriptor.listening_ports[0] else 0;
                if (descriptor.tls) |files| {
                    applied.tls = files;
                    applied.tls_transport = descriptor.id;
                }
                if (descriptor.receive_buffer_bytes) |bytes| config.receive_buffer_bytes = bytes;
            },
            .shm, .unknown => {},
        }
    }
    if (selected_tcp and !selected_udp) config.tcp_only = true;
    if (profile.builtin_transports) |value| {
        const kind = std.mem.trim(u8, value, " \t\r\n");
        if ((std.ascii.eqlIgnoreCase(kind, "NONE") or std.ascii.eqlIgnoreCase(kind, "SHM")) and
            !selected_udp and !selected_tcp)
        {
            return error.UnsupportedTransport;
        }
    } else if (profile.use_builtin_transports) |enabled| {
        if (!enabled and !selected_udp and !selected_tcp) return error.UnsupportedTransport;
    }

    switch (profile.discovery_protocol orelse .simple) {
        .client, .super_client => {
            if (profile.discovery_servers.len > 0) {
                config.discovery_servers = profile.discovery_servers;
                if (hasExplicitServerPrefixes(profile.discovery_server_prefixes)) {
                    config.discovery_server_prefixes = profile.discovery_server_prefixes;
                }
            } else {
                config.discovery_servers = profile.initial_peers;
            }
            config.discovery_server_super_client = profile.discovery_protocol == .super_client;
        },
        .server => {
            config.discovery_server_mode = true;
            if (profile.metatraffic_unicast.len > 0) {
                config.metatraffic_port = profile.metatraffic_unicast[0].port;
            }
        },
        .simple => {
            if (profile.initial_peers.len > 0) config.initial_peers = profile.initial_peers;
            if (profile.avoid_builtin_multicast orelse false) config.multicast = false;
        },
        .none, .backup => {},
    }
    return applied;
}

fn hasExplicitServerPrefixes(prefixes: []const types.GuidPrefix) bool {
    if (prefixes.len == 0) return false;
    for (prefixes) |prefix| {
        var any = false;
        for (prefix.bytes) |byte| {
            if (byte != 0) {
                any = true;
                break;
            }
        }
        if (!any) return false;
    }
    return true;
}

test "participant profile maps transport, lease and discovery settings" {
    const xml =
        \\<dds>
        \\  <transport_descriptors>
        \\    <transport_descriptor>
        \\      <transport_id>udp4</transport_id>
        \\      <type>UDPv4</type>
        \\      <interfaceWhiteList><address>127.0.0.1</address><address>192.168.1.5</address></interfaceWhiteList>
        \\      <receiveBufferSize>4194304</receiveBufferSize>
        \\    </transport_descriptor>
        \\    <transport_descriptor>
        \\      <transport_id>tcp4</transport_id>
        \\      <type>TCPv4</type>
        \\      <listening_ports><port>5100</port></listening_ports>
        \\      <tls>
        \\        <cert_chain_file>/tmp/cert.pem</cert_chain_file>
        \\        <private_key_file>/tmp/key.pem</private_key_file>
        \\        <verify_file>/tmp/ca.pem</verify_file>
        \\      </tls>
        \\    </transport_descriptor>
        \\  </transport_descriptors>
        \\  <profiles>
        \\    <participant profile_name="udp">
        \\      <domainId>33</domainId>
        \\      <rtps>
        \\        <name>mapped</name>
        \\        <prefix>01.02.03.04.05.06.07.08.09.0a.0b.0c</prefix>
        \\        <participantID>9</participantID>
        \\        <userTransports><id>udp4</id></userTransports>
        \\        <builtin>
        \\          <discovery_config>
        \\            <leaseDuration><sec>4</sec></leaseDuration>
        \\            <leaseAnnouncement><sec>2</sec></leaseAnnouncement>
        \\          </discovery_config>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\    <participant profile_name="tcp">
        \\      <domainId>33</domainId>
        \\      <rtps>
        \\        <userTransports><id>tcp4</id></userTransports>
        \\        <builtin>
        \\          <discovery_config>
        \\            <discoveryProtocol>CLIENT</discoveryProtocol>
        \\            <discoveryServersList>
        \\              <RemoteServer prefix="44.53.00.5f.45.50.52.4f.53.49.4d.41">
        \\                <metatrafficUnicastLocatorList>
        \\                  <locator><udpv4><address>127.0.0.1</address><port>11811</port></udpv4></locator>
        \\                </metatrafficUnicastLocatorList>
        \\              </RemoteServer>
        \\            </discoveryServersList>
        \\          </discovery_config>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\  </profiles>
        \\</dds>
    ;
    var profiles = try qos_profiles.Profiles.init(std.testing.allocator, xml);
    defer profiles.deinit();

    var udp_config = Config{};
    _ = try applyParticipantProfile(&udp_config, &profiles, "udp");
    try std.testing.expectEqual(@as(u32, 33), udp_config.domain_id);
    try std.testing.expectEqualStrings("mapped", udp_config.name);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 0x0a, 0x0b, 0x0c },
        &udp_config.guid_prefix.?.bytes,
    );
    try std.testing.expectEqual(@as(?u16, 9), udp_config.participant_id);
    try std.testing.expectEqual(@as(u32, 4194304), udp_config.receive_buffer_bytes);
    try std.testing.expectEqual(@as(u64, 4000), udp_config.lease_duration_ms);
    try std.testing.expectEqual(@as(u64, 2000), udp_config.announce_interval_ms);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &udp_config.interface_ip);
    try std.testing.expectEqual(@as(usize, 1), udp_config.interface_ips.len);
    try std.testing.expectEqualSlices(u8, &.{ 192, 168, 1, 5 }, &udp_config.interface_ips[0]);
    try std.testing.expect(udp_config.multicast);

    var tcp_config = Config{};
    const applied = try applyParticipantProfile(&tcp_config, &profiles, "tcp");
    try std.testing.expect(tcp_config.tcp_only);
    try std.testing.expectEqual(@as(?u16, 5100), tcp_config.tcp_port);
    try std.testing.expectEqualStrings("/tmp/cert.pem", applied.tls.?.cert_chain_file);
    try std.testing.expectEqualStrings("tcp4", applied.tls_transport);
    try std.testing.expectEqual(@as(usize, 1), tcp_config.discovery_servers.len);
    try std.testing.expectEqual(@as(u16, 11811), tcp_config.discovery_servers[0].port);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x44, 0x53, 0x00, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 },
        &tcp_config.discovery_server_prefixes[0].bytes,
    );
    try std.testing.expect(!tcp_config.discovery_server_super_client);
    try std.testing.expectError(error.ProfileNotFound, applyParticipantProfile(&tcp_config, &profiles, "missing"));
}

pub const WriterOptions = struct {
    qos: qos.WriterQos = .{},
    /// XCDR2 payload codec used by typed/dynamic writers. Not a wire QoS.
    collection_profile: cdr.CollectionProfile = .standard,
    with_key: bool = false,
    entity_name: []const u8 = "",
    /// Overrides `Config.autoenable_created_entities` (used by Publisher).
    enabled: ?bool = null,
    /// XTypes type description advertised in SEDP and served through the
    /// TypeLookup service. The typed API fills this in automatically.
    type_info: ?xtypes.Registration = null,
};

pub const ReaderOptions = struct {
    qos: qos.ReaderQos = .{},
    /// XCDR2 payload codec used by typed/dynamic readers and their conditions.
    collection_profile: cdr.CollectionProfile = .standard,
    with_key: bool = false,
    entity_name: []const u8 = "",
    /// Overrides `Config.autoenable_created_entities` (used by Subscriber).
    enabled: ?bool = null,
    type_info: ?xtypes.Registration = null,
};

const MAX_EXPIRED_PER_PASS = 64;

/// XTypes TypeLookup service builtin endpoints (RTPS builtin entity ids).
const TL_REQUEST_WRITER = types.EntityId.fromU32(0x000300c3);
const TL_REQUEST_READER = types.EntityId.fromU32(0x000300c4);
const TL_REPLY_WRITER = types.EntityId.fromU32(0x000301c3);
const TL_REPLY_READER = types.EntityId.fromU32(0x000301c4);

/// SEDP heartbeat cadence while a peer has not acknowledged the history,
/// and the slower keepalive that lets late or missed readers request history
/// after all currently-known peers have acknowledged.
const SEDP_HEARTBEAT_INTERVAL_NS: i64 = 200 * std.time.ns_per_ms;
const SEDP_KEEPALIVE_INTERVAL_NS: i64 = std.time.ns_per_s;
/// Minimum spacing between positive SEDP ACKNACKs. Without this every
/// received endpoint announcement produced its own ACKNACK, so a peer that
/// replayed a large history triggered one ACK per sample.
const SEDP_ACK_INTERVAL_NS: i64 = 10 * std.time.ns_per_ms;
/// Upper bound for one batched SEDP datagram during history replay. Multiple
/// DATA submessages share the INFO_DST/INFO_TS prefix, which turns a
/// 10000-endpoint replay from 10000 datagrams into a few hundred without
/// making a single lost IP fragment discard a very large announcement range.
const SEDP_BATCH_BYTES: usize = 8192;

/// A local writer only allows deferring ACKs when it has sent data this
/// recently; an idle writer would leave the ACK waiting for the peer's
/// prompt heartbeat.
const ACK_PIGGYBACK_WINDOW_NS: i64 = 5 * std.time.ns_per_ms;

/// Minimum interval between piggybacked ACKNACKs that request retransmission.
/// Data arrives much faster than a repair round trip, so an unthrottled gap
/// ACK would ask for the same samples many times before the first
/// retransmission arrives.
const NACK_INTERVAL_NS: i64 = std.time.ns_per_ms;

/// A repeated ACKNACK with the same first missing sequence number is answered
/// at most once per this window. This bounds retransmission work when the
/// reader keeps requesting a batch that is already in flight.
const RETRANSMIT_SUPPRESSION_NS: i64 = 2 * std.time.ns_per_ms;

/// Minimum interval between heartbeats emitted by the write path. Periodic
/// heartbeats and retransmission still use their own cadence.
const WRITE_HEARTBEAT_INTERVAL_NS: i64 = std.time.ns_per_ms;

/// Incomplete fragment assemblies expire after this long without a new
/// fragment. Reliable samples get a longer window so NACK_FRAG repair can
/// finish.
const FRAGMENT_EXPIRY_NS: i64 = std.time.ns_per_s;
const FRAGMENT_EXPIRY_RELIABLE_NS: i64 = 5 * std.time.ns_per_s;

/// Hard bound on in-flight fragment assemblies. A sender that outpaces the
/// receiver would otherwise grow the reassembly map without bound.
const MAX_INCOMPLETE_FRAGMENTS: usize = 128;

/// FastDDS Discovery Server default GUID prefix ("DS\x00_EPROSIMA").
pub const default_discovery_server_prefix: types.GuidPrefix = .{
    .bytes = .{ 0x44, 0x53, 0x00, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 },
};

/// FastDDS derives a server's GUID prefix from its zero-based position in
/// `ROS_DISCOVERY_SERVER`: `44.53.<id>.5f.45.50.52.4f.53.49.4d.41`.
pub fn discoveryServerPrefixForId(server_id: u8) types.GuidPrefix {
    var prefix = default_discovery_server_prefix;
    prefix.bytes[2] = server_id;
    return prefix;
}

test "Discovery Server prefix follows the FastDDS server id schema" {
    const second = discoveryServerPrefixForId(2);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x44, 0x53, 0x02, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 },
        &second.bytes,
    );
}

/// Record a reader status change and wake StatusCondition waiters. The
/// participant mutex must be held.
pub fn notifyReaderStatus(reader: *LocalReader, kind: status.StatusKind) void {
    const changed = status.bit(kind);
    reader.status_changed |= changed;
    if ((reader.status_mask & changed) == 0) return;
    reader.status_pending |= changed;
    if (reader.data_fd >= 0 and reader.waiters > 0) {
        const one: u64 = 1;
        _ = std.os.linux.write(reader.data_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }
    queueStatusEvent(reader.participant, .{ .reader = .{ .entity = reader, .mask = status.bit(kind) } });
}

/// Record a writer status change and wake StatusCondition waiters. The
/// participant mutex must be held.
fn notifyWriterStatus(writer: *LocalWriter, kind: status.StatusKind) void {
    const changed = status.bit(kind);
    writer.status_changed |= changed;
    if ((writer.status_mask & changed) == 0) return;
    writer.status_pending |= changed;
    if (writer.status_fd >= 0 and writer.status_waiters > 0) {
        const one: u64 = 1;
        _ = std.os.linux.write(writer.status_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }
    queueStatusEvent(writer.participant, .{ .writer = .{ .entity = writer, .mask = status.bit(kind) } });
}

/// Queue a status event for listener dispatch. The participant mutex must be
/// held. Events for the same entity are coalesced.
fn queueStatusEvent(participant: *Participant, event: StatusEvent) void {
    switch (event) {
        .writer => |incoming| {
            for (participant.status_events.items) |*existing| {
                switch (existing.*) {
                    .writer => |*w| {
                        if (w.entity == incoming.entity) {
                            w.mask |= incoming.mask;
                            return;
                        }
                    },
                    .reader => {},
                }
            }
        },
        .reader => |incoming| {
            for (participant.status_events.items) |*existing| {
                switch (existing.*) {
                    .writer => {},
                    .reader => |*r| {
                        if (r.entity == incoming.entity) {
                            r.mask |= incoming.mask;
                            return;
                        }
                    },
                }
            }
        },
    }
    participant.status_events.append(participant.gpa, event) catch {};
}

/// Join wire partition names into the internal comma-separated form.
fn joinPartitions(gpa: std.mem.Allocator, names: []const []const u8) ![]u8 {
    if (names.len == 0) return &.{};
    var total: usize = names.len - 1;
    for (names) |name| total += name.len;
    const out = try gpa.alloc(u8, total);
    var offset: usize = 0;
    for (names, 0..) |name, i| {
        @memcpy(out[offset..][0..name.len], name);
        offset += name.len;
        if (i + 1 < names.len) {
            out[offset] = ',';
            offset += 1;
        }
    }
    return out;
}

/// Extract the endpoint GUID from a key-only SEDP dispose's inline key hash.
fn endpointGuidFromInlineQos(inline_qos: ?[]const u8, endian: types.Endian) ?types.Guid {
    const qos_data = inline_qos orelse return null;
    const value = (parameter.find(qos_data, endian, parameter.PID_KEY_HASH) catch return null) orelse return null;
    if (value.len < 16) return null;
    var bytes: [16]u8 = undefined;
    @memcpy(&bytes, value[0..16]);
    return types.Guid.fromBytes(bytes);
}

/// Inline QoS fields the user-data receive path cares about.
const ParsedInlineQos = struct {
    status_info: u32 = 0,
    key_hash: ?[16]u8 = null,
    /// PID_COHERENT_SET value: null when absent, `SEQUENCENUMBER_UNKNOWN`
    /// for an end-of-coherent-set marker, otherwise the set's first SN.
    coherent_set_first: ?i64 = null,
    /// Publisher-wide coherent-set identifiers, when the peer sent them.
    coherent_group_set: ?i64 = null,
    coherent_group_sn: ?i64 = null,
    /// PID_RELATED_SAMPLE_IDENTITY: the sample this one replies to.
    related_identity: ?types.SampleIdentity = null,
    /// PID_CONTENT_FILTER_INFO: writer-side content filter results.
    content_filter_info: ?content_filter.FilterInfoView = null,
};

fn parseInlineQos(inline_qos: ?[]const u8, endian: types.Endian) ParsedInlineQos {
    const qos_data = inline_qos orelse return .{};
    var parsed: ParsedInlineQos = .{};
    const status_value = parameter.find(qos_data, endian, parameter.PID_STATUS_INFO) catch null;
    if (status_value) |value| parsed.status_info = parameter.readStatusInfo(value);
    const hash_value = parameter.find(qos_data, endian, parameter.PID_KEY_HASH) catch null;
    if (hash_value) |value| {
        if (value.len >= 16) {
            var hash: [16]u8 = undefined;
            @memcpy(&hash, value[0..16]);
            parsed.key_hash = hash;
        }
    }
    const tags = coherent.findTags(qos_data, endian);
    parsed.coherent_set_first = tags.set_first;
    parsed.coherent_group_set = tags.group_set;
    parsed.coherent_group_sn = tags.group_sn;
    // FastDDS sends the standard PID and the legacy 0x800f one; accept both.
    const identity_value = (parameter.find(qos_data, endian, parameter.PID_RELATED_SAMPLE_IDENTITY) catch null) orelse
        (parameter.find(qos_data, endian, parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM) catch null);
    if (identity_value) |value| {
        parsed.related_identity = types.SampleIdentity.decodeValue(value, endian);
    }
    const filter_value = parameter.find(qos_data, endian, parameter.PID_CONTENT_FILTER_INFO) catch null;
    if (filter_value) |value| {
        parsed.content_filter_info = content_filter.decodeFilterInfo(value, endian) catch null;
    }
    return parsed;
}

/// Append the related sample identity under both the standard DDS-RPC PID
/// and the legacy FastDDS/RTI PID.
fn addRelatedIdentity(qb: *parameter.Builder, identity: types.SampleIdentity) !void {
    const bytes = identity.encodeValue(.little);
    try qb.addRaw(parameter.PID_RELATED_SAMPLE_IDENTITY, &bytes);
    try qb.addRaw(parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM, &bytes);
}

/// How long a reader buffers a coherent set before giving up on the rest of
/// it. A writer that stops mid-set (or a best-effort writer whose end marker
/// was lost) must not pin reader memory forever.
pub const COHERENT_SET_TIMEOUT_NS: i64 = 5 * std.time.ns_per_s;

/// How long a reliable ordered-access reader waits for a missing sequence
/// number before releasing the samples behind it.
pub const ORDERED_GAP_TIMEOUT_NS: i64 = 5 * std.time.ns_per_s;

pub const SedpWriterState = struct {
    entity_id: types.EntityId,
    next_sn: i64 = 1,
    samples: std.ArrayListUnmanaged(Sample) = .empty,
    acked_through: i64 = 0,
    /// Per-peer acknowledged sequence number. History is only trimmed below
    /// the lowest peer watermark, so a burst of endpoint creations cannot
    /// evict announcements a peer has not received yet. A newly discovered
    /// peer starts at zero and pins history until it acknowledges.
    peer_acks: std.AutoHashMapUnmanaged(types.GuidPrefix, i64) = .empty,
    last_heartbeat_ns: i64 = 0,
    last_resend_hb_ns: i64 = 0,
    heartbeat_count: i32 = 0,
    pub fn deinit(self: *SedpWriterState, gpa: std.mem.Allocator) void {
        for (self.samples.items) |sample| {
            gpa.free(sample.payload);
            if (sample.inline_qos) |qos_bytes| gpa.free(qos_bytes);
        }
        self.samples.deinit(gpa);
        self.peer_acks.deinit(gpa);
    }
};

/// One SEDP sample queued for a batched history replay.
const SedpBatchItem = struct {
    writer_id: types.EntityId,
    sn: types.SequenceNumber,
    payload: []const u8,
    inline_qos: ?[]const u8,
    key: bool,
};

pub const SedpReaderState = struct {
    reader_id: types.EntityId,
    rx: ReliableRxState = .{},
    last_hb_count: i32 = -1,
    last_addr: transport.Address = .{},
    last_seen_ns: i64 = 0,
    /// Last time an ACKNACK was sent. Positive ACKs for contiguous samples
    /// are coalesced to this interval; a gap is reported immediately.
    last_ack_ns: i64 = 0,
};

/// Small futex-free spin lock used for the discovery database. Discovery
/// traffic is low-rate and critical sections are tiny, so a spin lock avoids
/// dragging the whole participant API into the new async I/O model.
pub const SpinLock = @import("../sync.zig").SpinLock;

/// Key for the participant's TypeObject registry. Non-SCC objects use
/// `scc_length == 0`; SCC members are distinguished by length and index.
const TypeObjectKey = struct {
    hash: [14]u8,
    scc_length: i32 = 0,
    scc_index: i32 = 0,
};

const TlRequestRecord = struct {
    sn: i64 = 0,
    payload: []u8 = &.{},
};

const heartbeat_tests = @import("writer/heartbeat_tests.zig");

fn emitHeartbeatForTest(participant: *Participant, writer: *LocalWriter, dest: transport.Address, mode: heartbeat_tests.Mode) !void {
    switch (mode) {
        .user => try participant.sendUserHeartbeat(dest, .unknown, writer, .unknown, false),
        .fragment => try participant.sendUserHeartbeatFrag(writer, dest, .unknown, .unknown, writer.guid.entity, types.SequenceNumber.fromI64(writer.next_sn), 8, false),
        .sedp => {
            participant.sedp_pub.next_sn = 2;
            try participant.sendSedpHeartbeat(dest, .unknown, &participant.sedp_pub);
        },
        .lookup_request => try participant.sendTypeLookupRequestHeartbeat(5, dest, .unknown),
        .lookup_reply => try participant.sendTypeLookupHeartbeat(5, 5, dest, .unknown),
        .server_spdp => try participant.sendSpdpToServer(dest, .unknown, types.SequenceNumber.fromI64(5)),
        .request_ack, .reply_ack => {
            const view: wire.HeartbeatView = .{
                .reader_id = if (mode == .request_ack) TL_REQUEST_READER else TL_REPLY_READER,
                .writer_id = if (mode == .request_ack) TL_REQUEST_WRITER else TL_REPLY_WRITER,
                .first_sn = types.SequenceNumber.fromI64(5),
                .last_sn = types.SequenceNumber.fromI64(5),
                .count = 1,
            };
            if (mode == .request_ack) {
                participant.tl_request_prefix = .unknown;
                participant.tl_request_sn = 5;
                participant.handleTypeLookupHeartbeat(view, dest, .unknown);
            } else {
                participant.tl_reply_reader_sn = 5;
                participant.handleTypeLookupReplyHeartbeat(view, dest, .unknown);
            }
        },
    }
}

test "heartbeat emission user count advances without new DATA" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .user);
}
test "heartbeat emission fragment count advances for the same sample" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .fragment);
}
test "heartbeat emission SEDP starts at a fresh count" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .sedp);
}
test "heartbeat emission TypeLookup requests advance on retry" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .lookup_request);
}
test "heartbeat emission TypeLookup replies advance on retry" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .lookup_reply);
}
test "heartbeat emission discovery-server SPDP advances on retry" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .server_spdp);
}

test "SEDP history replay batches multiple DATA submessages per datagram" {
    var observer = try transport.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer observer.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var bound_len: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.getsockname(observer.fd, @ptrCast(&bound), &bound_len)));
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));

    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 218,
        .participant_id = 0,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();

    const payload = [_]u8{0xab} ** 32;
    var items: [3]SedpBatchItem = undefined;
    for (&items, 0..) |*item, index| {
        item.* = .{
            .writer_id = types.EntityId.sedp_publications_writer,
            .sn = types.SequenceNumber.fromI64(@intCast(index + 1)),
            .payload = &payload,
            .inline_qos = null,
            .key = false,
        };
    }
    participant.sendSedpBatch(dest, .unknown, &items);

    var bytes: [4096]u8 = undefined;
    const n = (try observer.recvFrom(&bytes, null)) orelse return error.MissingDatagram;
    var message = try wire.Message.parse(bytes[0..n]);
    var data_count: usize = 0;
    while (try message.next()) |sub| {
        if (sub.kind == .data) data_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), data_count);
    try std.testing.expect((try observer.recvFrom(&bytes, null)) == null);
}
test "heartbeat emission TypeLookup request ACK advances without new requests" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .request_ack);
}
test "heartbeat emission TypeLookup reply ACK advances without new replies" {
    try heartbeat_tests.verify(Participant, emitHeartbeatForTest, .reply_ack);
}

test "NACK_FRAG repair uses the discovered reader locator instead of the control source port" {
    try @import("writer/fragment_repair_tests.zig").verify(Participant, Participant.handleNackFrag, 32000, true);
}

test "NACK_FRAG repair separates heartbeat when the datagram budget is tight" {
    try @import("writer/fragment_repair_tests.zig").verify(Participant, Participant.handleNackFrag, 1120, false);
}

test "NACK_FRAG repair retries an unacknowledged fragment without another request and stops after ACK" {
    try @import("writer/fragment_repair_tests.zig").verifyRetry(Participant, Participant.handleNackFrag, Participant.handleUserAckNack);
}

test "NACK_FRAG repair timed protected payload retries retain complete ciphertext and source time" {
    try @import("writer/fragment_repair_security_tests.zig").verify(Participant, Participant.handleNackFrag, Participant.handleUserAckNack);
}

test "fragment recovery concurrent payload protection keeps nonce allocation unique" {
    try @import("writer/fragment_repair_security_tests.zig").verifyConcurrentPayloads(Participant, Participant.protectedPayload);
}

test "NACK_FRAG repair breaks the dropped packet phase for periodic fragment loss" {
    try @import("writer/fragment_repair_periodic_tests.zig").verify(Participant, Participant.handleNackFrag, Participant.retryRequestedData);
}

test "NACK_FRAG repair complementary protected fragment loss retains one ciphertext" {
    try @import("writer/fragment_repair_security_tests.zig").verifyComplementaryLoss(Participant, Participant.handleNackFrag, Participant.handleUserAckNack);
}

test "NACK_FRAG repair protected ACKNACK retransmission reuses one ciphertext" {
    try @import("writer/fragment_repair_security_tests.zig").verifyAckRepair(Participant, Participant.handleNackFrag, Participant.sendUserRetransmitBatch, Participant.handleUserAckNack);
}

test "ACKNACK repair packs data and its heartbeat into one datagram" {
    try @import("writer/sample_repair_tests.zig").verifyPacking(Participant, Participant.handleUserAckNack, 32000, true);
}

test "ACKNACK repair retries without another reader request and stops after ACK" {
    try @import("writer/sample_repair_tests.zig").verifyRetry(Participant, Participant.handleUserAckNack);
}

test "ACKNACK repair splits the heartbeat when the datagram budget is tight" {
    try @import("writer/sample_repair_tests.zig").verifyPacking(Participant, Participant.handleUserAckNack, 216, false);
}

test "ACKNACK repair retries small data when fragmentation is disabled" {
    try @import("writer/sample_repair_tests.zig").verifyWithoutFragments(Participant, Participant.handleUserAckNack);
}

test "ACKNACK repair ignores an unmatched reader identity" {
    try @import("writer/sample_repair_tests.zig").verifyUnmatched(Participant, Participant.handleUserAckNack);
}

test "fragment feedback repeated NACK_FRAG advances its transmission count" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .nack_counts);
}
test "fragment feedback missing sample ACKNACK advances its transmission count" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .ack_counts);
}
test "fragment feedback whole-sample loss preserves earlier missing sequences" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .missing_prefix);
}
test "fragment feedback completed sample reports ACK instead of requesting it again" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .complete_sample);
}
test "fragment feedback NACK_FRAG requests only advertised fragments" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .advertised_limit);
}
test "fragment feedback waits when every advertised fragment has arrived" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .advertised_complete);
}
test "fragment feedback selects the addressed reliable reader" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .directed_reader);
}
test "fragment feedback NACK_FRAG wraps independently of ACKNACK serials" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .nack_wrap);
}
test "fragment feedback NACK_FRAG emits prepared requests in transmission serial order" {
    try @import("reader/feedback_serial_tests.zig").verify(Participant, Participant.sendNackFragWithKey, false, false);
}
test "fragment feedback NACK_FRAG late transmission preserves serial wrap" {
    try @import("reader/feedback_serial_tests.zig").verify(Participant, Participant.sendNackFragWithKey, true, false);
}
test "fragment feedback NACK_FRAG transmission ordering retains protection" {
    try @import("reader/feedback_serial_tests.zig").verify(Participant, Participant.sendNackFragWithKey, false, true);
}
test "fragment feedback limits a large missing fragment set to 256 bits" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .bitmap_limit);
}
test "fragment feedback suppresses disabled positive acknowledgments" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .no_positive_ack);
}
test "fragment feedback keeps missing-data requests with positive ACKs disabled" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .negative_ack);
}
test "fragment feedback ignores a disabled reliable reader" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .disabled_reader);
}
test "fragment feedback ordinary HEARTBEAT requests missing fragments and preserves earlier samples" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, .ordinary_partial);
}
test "fragment feedback ordinary HEARTBEAT cannot acknowledge a partial first sample" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, .ordinary_prefix);
}
test "fragment feedback protects repeated NACK_FRAG from HEARTBEAT_FRAG" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .protected_fragment);
}
test "fragment feedback protects both fragment and sample feedback from ordinary HEARTBEAT" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, .protected_ordinary);
}
test "fragment feedback automatically repeats lost requests with bounded counts" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .automatic_retry);
}
test "fragment feedback completed reassembly cancels pending requests" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .completed_retry);
}
test "fragment feedback timed repeats stay inside the advertised fragment prefix" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .advertised_retry);
}
test "fragment feedback DATA_FRAG gaps start recovery without a HEARTBEAT" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleDataFrag, .data_gap_retry);
}
test "fragment feedback automatic repeats retain submessage protection" {
    try @import("reader/fragment_feedback_tests.zig").verify(Participant, Participant.handleHeartbeatFrag, .protected_retry);
}
test "fragment feedback NACK_FRAG serial survives endpoint SEDP refresh" {
    try @import("reader/fragment_feedback_tests.zig").verifyRefresh(Participant, Participant.handleHeartbeatFrag, Participant.handleSedpData);
}
test "sample feedback automatically repeats whole-sample requests with bounded serials" {
    try @import("reader/sample_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, Participant.handleSedpData, .repeats);
}
test "sample feedback completion cancels requests without acknowledging an old hole" {
    try @import("reader/sample_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, Participant.handleSedpData, .completed);
}
test "sample feedback transitions to fragment recovery when reassembly appears" {
    try @import("reader/sample_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, Participant.handleSedpData, .fragmented);
}
test "SEDP failed allocation preserves endpoint ownership and delivery cache" {
    try @import("reader/endpoint_refresh_tests.zig").verify(Participant, Participant.handleSedpData);
}

test "sample feedback SEDP refresh preserves retry deadlines and budget" {
    try @import("reader/sample_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, Participant.handleSedpData, .refresh);
}
test "sample feedback timed requests retain control submessage protection" {
    try @import("reader/sample_feedback_tests.zig").verify(Participant, Participant.handleUserHeartbeat, Participant.handleSedpData, .protected);
}
test "datagram feedback does not request later DATA from the same packet" {
    try @import("reader/datagram_feedback_tests.zig").verify(Participant, Participant.handleSedpData, Participant.handleUserHeartbeat, Participant.handleDatagram, 32, .none);
}
test "datagram feedback retains genuinely missing later samples" {
    try @import("reader/datagram_feedback_tests.zig").verify(Participant, Participant.handleSedpData, Participant.handleUserHeartbeat, Participant.handleDatagram, 16, .none);
}
test "datagram feedback retains the addressed reader for heartbeat-fragment ACKs" {
    try @import("reader/datagram_feedback_tests.zig").verify(Participant, Participant.handleSedpData, Participant.handleUserHeartbeat, Participant.handleDatagram, 0, .none);
}
test "datagram feedback DATA batches retain reader control protection" {
    try @import("reader/datagram_feedback_tests.zig").verify(Participant, Participant.handleSedpData, Participant.handleUserHeartbeat, Participant.handleDatagram, 32, .control);
}
test "datagram feedback decrypted RTPS batches preserve gaps and control protection" {
    try @import("reader/datagram_feedback_tests.zig").verify(Participant, Participant.handleSedpData, Participant.handleUserHeartbeat, Participant.handleDatagram, 16, .rtps);
}

test "application receive is enabled by default" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 182,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    try std.testing.expect(participant.config.app_thread_data_poll);
    try std.testing.expect(participant.application_poll.enabled());
    try std.testing.expectEqual(@as(u64, 0), participant.appPolledDatagrams());
}

test "application receive can be disabled for reactor-only reception" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 183,
        .interface_ip = .{ 127, 0, 0, 1 },
        .app_thread_data_poll = false,
    });
    defer participant.deinit();
    try std.testing.expect(!participant.application_poll.enabled());
    try std.testing.expect(!participant.pollUserData());
}

test "fuzz: random RTPS datagrams do not panic in the receive path" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 185,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/fuzz", "Raw", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer participant.destroyReader(reader);
    const writer = try participant.createWriter("ddsz/fuzz", "Raw", .{});
    defer participant.destroyWriter(writer);
    const dest = transport.Address.v4(.{ 127, 0, 0, 1 }, 7400 + 185 * 250 + 11);
    var prng = std.Random.DefaultPrng.init(0x5eed_c0de);
    const random = prng.random();
    var buf: [2048]u8 = undefined;
    for (0..3000) |_| {
        const len = random.intRangeAtMost(usize, 20, buf.len);
        @memcpy(buf[0..4], "RTPS");
        buf[4] = 2;
        buf[5] = 3;
        buf[6] = types.VENDOR_ID[0];
        buf[7] = types.VENDOR_ID[1];
        random.bytes(buf[8..len]);
        participant.handleDatagram(buf[0..len], dest);
    }
    // Truncated and oversized-but-valid prefixes must also be safe.
    for (20..buf.len) |len| {
        @memcpy(buf[0..4], "RTPS");
        buf[4] = 2;
        buf[5] = 3;
        buf[6] = types.VENDOR_ID[0];
        buf[7] = types.VENDOR_ID[1];
        random.bytes(buf[8..len]);
        participant.handleDatagram(buf[0..len], dest);
    }
    // Structured messages reach the dispatch and delivery paths that random
    // bytes rarely satisfy the parser for.
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(std.testing.allocator);
    const builtin_ids = [_]types.EntityId{
        types.EntityId.spdp_writer,
        types.EntityId.sedp_publications_writer,
        types.EntityId.sedp_subscriptions_writer,
        types.EntityId.participant_message_writer,
        types.EntityId.userWriter(1, false),
        types.EntityId.userReader(1, false),
        types.EntityId.unknown,
    };
    for (0..1500) |_| {
        packet.clearRetainingCapacity();
        var prefix: types.GuidPrefix = undefined;
        random.bytes(&prefix.bytes);
        var builder = wire.Builder.init(std.testing.allocator, &packet, prefix, if (random.boolean()) .little else .big) catch continue;
        if (random.boolean()) builder.addInfoDst(if (random.boolean()) participant.guid_prefix else prefix) catch {};
        const actions = random.intRangeAtMost(u32, 1, 4);
        for (0..actions) |_| {
            const reader_id = builtin_ids[random.uintLessThan(usize, builtin_ids.len)];
            const writer_id = builtin_ids[random.uintLessThan(usize, builtin_ids.len)];
            const raw_sn = random.intRangeAtMost(i64, 0, 4);
            const sn = types.SequenceNumber.fromI64(raw_sn);
            switch (random.uintLessThan(u8, 6)) {
                0 => {
                    var payload: [64]u8 = undefined;
                    random.bytes(&payload);
                    builder.addData(reader_id, writer_id, sn, null, payload[0..random.intRangeAtMost(usize, 0, payload.len)], false) catch {};
                },
                1 => builder.addHeartbeat(reader_id, writer_id, sn, types.SequenceNumber.fromI64(raw_sn + random.intRangeAtMost(i64, 0, 8)), random.intRangeAtMost(i32, 0, 5), random.boolean(), false) catch {},
                2 => {
                    var set = types.SequenceNumberSet.init(sn);
                    var bits: u32 = 0;
                    while (bits < 8) : (bits += 1) {
                        if (random.boolean()) set.add(types.SequenceNumber.fromI64(raw_sn + bits));
                    }
                    builder.addAckNack(reader_id, writer_id, &set, random.intRangeAtMost(i32, 0, 5), random.boolean()) catch {};
                },
                3 => {
                    var set = types.SequenceNumberSet.init(sn);
                    set.add(types.SequenceNumber.fromI64(raw_sn + 2));
                    builder.addGap(reader_id, writer_id, sn, &set) catch {};
                },
                4 => {
                    var payload: [64]u8 = undefined;
                    random.bytes(&payload);
                    builder.addDataFrag(reader_id, writer_id, sn, random.intRangeAtMost(u32, 0, 2), 1, 32, 96, null, payload[0..32]) catch {};
                },
                else => builder.addHeartbeatFrag(reader_id, writer_id, sn, random.intRangeAtMost(u32, 0, 3), random.intRangeAtMost(i32, 0, 5)) catch {},
            }
        }
        participant.handleDatagram(packet.items, dest);
    }
    // Announce one reliable writer so DATA and HEARTBEAT reach the receive
    // window, ACK scheduling and delivery instead of failing endpoint lookup.
    const peer_prefix: types.GuidPrefix = .{ .bytes = [_]u8{0x6b} ** 12 };
    const peer_writer = types.Guid.init(peer_prefix, types.EntityId.userWriter(1, false));
    var announcement: std.ArrayList(u8) = .empty;
    defer announcement.deinit(std.testing.allocator);
    try @import("../discovery/sedp.zig").writeEndpointData(std.testing.allocator, &announcement, .{
        .guid = peer_writer,
        .participant_guid = types.Guid.init(peer_prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = "ddsz/fuzz",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = .reliable } },
        .unicast_locator = types.Locator.udpV4(dest.ip, dest.port),
    });
    participant.handleSedpData(wire.DataView{
        .flags = wire.Flag.endian | wire.Flag.data,
        .endian = .little,
        .reader_id = types.EntityId.sedp_publications_reader,
        .writer_id = types.EntityId.sedp_publications_writer,
        .sn = types.SequenceNumber.fromI64(1),
        .inline_qos = null,
        .payload = announcement.items,
    }, dest, peer_prefix);
    const extreme_sns = [_]i64{ 0, -1, 1, 2, 3, 255, 256, 65535, std.math.maxInt(i32), std.math.minInt(i32) };
    for (0..1500) |_| {
        packet.clearRetainingCapacity();
        var builder = try wire.Builder.init(std.testing.allocator, &packet, peer_prefix, .little);
        try builder.addInfoDst(participant.guid_prefix);
        const raw_sn = if (random.boolean())
            extreme_sns[random.uintLessThan(usize, extreme_sns.len)]
        else
            random.intRangeAtMost(i64, 0, 4096);
        const sn = types.SequenceNumber.fromI64(raw_sn);
        switch (random.uintLessThan(u8, 3)) {
            0 => {
                var payload: [96]u8 = undefined;
                random.bytes(&payload);
                builder.addData(reader.guid.entity, peer_writer.entity, sn, null, payload[0..random.intRangeAtMost(usize, 0, payload.len)], false) catch {};
            },
            1 => builder.addHeartbeat(reader.guid.entity, peer_writer.entity, sn, types.SequenceNumber.fromI64(raw_sn + random.intRangeAtMost(i64, -2, 300)), random.intRangeAtMost(i32, 0, 5), random.boolean(), false) catch {},
            else => builder.addHeartbeatFrag(reader.guid.entity, peer_writer.entity, sn, random.intRangeAtMost(u32, 0, 4), random.intRangeAtMost(i32, 0, 5)) catch {},
        }
        participant.handleDatagram(packet.items, dest);
    }
}

test "receive path per-sample cost (diagnostic)" {
    if (@import("builtin").mode == .Debug) return error.SkipZigTest;
    // Measurement tool, not a correctness gate: Debug builds skip it at
    // comptime, ReleaseFast test runs print the attribution below.
    try measureReceiveCost(32, 256, true);
    try measureReceiveCost(1, 256, true);
    try measureReceiveCost(32, 16, true);
    try measureReceiveCost(32, 16, false);
}

fn measureReceiveCost(comptime per_message: u32, comptime payload_len: usize, comptime matched: bool) !void {
    const types_local = @import("../rtps/types.zig");
    const wire_local = @import("../rtps/wire.zig");
    const transport_local = @import("../transport/socket.zig");
    const sedp_local = @import("../discovery/sedp.zig");
    var socket = try transport_local.Socket.open(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{});
    defer socket.close();
    var bound: std.os.linux.sockaddr.in = undefined;
    var blen: std.os.linux.socklen_t = @sizeOf(@TypeOf(bound));
    _ = std.os.linux.getsockname(socket.fd, @ptrCast(&bound), &blen);
    const dest = transport_local.Address.v4(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, bound.port));
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 184,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const reader = try participant.createReader("ddsz/perf-cost", "Raw", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_all },
            .resource_limits = .{ .max_samples = 32768, .max_samples_per_instance = 32768, .max_instances = 1 },
        },
    });
    const prefix: types_local.GuidPrefix = .{ .bytes = [_]u8{0x7a} ** 12 };
    const writer = types_local.Guid.init(prefix, types_local.EntityId.userWriter(1, false));
    var announcement: std.ArrayList(u8) = .empty;
    defer announcement.deinit(std.testing.allocator);
    try sedp_local.writeEndpointData(std.testing.allocator, &announcement, .{
        .guid = writer,
        .participant_guid = types_local.Guid.init(prefix, types_local.EntityId.participant),
        .kind = .writer,
        .topic_name = if (matched) "ddsz/perf-cost" else "ddsz/perf-cost-other",
        .type_name = "Raw",
        .qos = .{ .reliability = .{ .kind = .best_effort } },
        .unicast_locator = types_local.Locator.udpV4(dest.ip, dest.port),
    });
    participant.handleSedpData(wire_local.DataView{
        .flags = wire_local.Flag.endian | wire_local.Flag.data,
        .endian = .little,
        .reader_id = types_local.EntityId.sedp_publications_reader,
        .writer_id = types_local.EntityId.sedp_publications_writer,
        .sn = types_local.SequenceNumber.fromI64(1),
        .inline_qos = null,
        .payload = announcement.items,
    }, dest, prefix);
    const total: u32 = 20000;
    try reader.arena.ensureTotalCapacity(std.testing.allocator, total * payload_len + 4096);
    try reader.queue.ensureTotalCapacity(std.testing.allocator, total);
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(std.testing.allocator);
    const payload = [_]u8{0x11} ** payload_len;
    var sn: u32 = 1;
    var enqueue_ns: u64 = 0;
    var datagrams: u32 = 0;
    while (sn <= total) : (sn += per_message) {
        packet.clearRetainingCapacity();
        var b = try wire_local.Builder.init(std.testing.allocator, &packet, prefix, .little);
        try b.addInfoDst(participant.guid_prefix);
        var i: u32 = 0;
        while (i < per_message and sn + i <= total) : (i += 1) {
            try b.addData(reader.guid.entity, writer.entity, types_local.SequenceNumber.fromI64(sn + i), null, &payload, false);
        }
        const t0 = types_local.monotonicNanos();
        participant.handleDatagram(packet.items, dest);
        enqueue_ns += @intCast(types_local.monotonicNanos() - t0);
        datagrams += 1;
    }
    var buffer: [512]u8 = undefined;
    const t1 = types_local.monotonicNanos();
    var taken: u32 = 0;
    while (reader.takeInto(&buffer)) |_| taken += 1;
    const take_ns: u64 = @intCast(types_local.monotonicNanos() - t1);
    if (matched) try std.testing.expectEqual(total, taken) else try std.testing.expectEqual(@as(u32, 0), taken);
    std.debug.print("COST per_msg={d} payload={d} matched={} enqueue_ns_per_sample={d} per_datagram_ns={d} take_ns_per_sample={d}\n", .{
        per_message,
        payload_len,
        matched,
        enqueue_ns / total,
        enqueue_ns / datagrams,
        if (taken == 0) 0 else take_ns / taken,
    });
}

test "application polling nonblocking take receives without the event thread" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .take);
}
test "application polling nonblocking takeInto receives without the event thread" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .into);
}
test "application polling short take buffer preserves the received sample" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .small_buffer);
}
test "application polling disabled mode retains event-loop reception" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .disabled);
}
test "application polling concurrent receivers preserve datagram buffers" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .concurrent);
}
test "application polling batches stay bounded and reset after idle" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .adaptive);
}
test "application polling nonblocking take receives IPv6 user datagrams" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .ipv6);
}
test "application polling newly armed control deadline wakes the reactor" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .control_deadline);
}
test "application polling idle lease resumes reactor reception before a long poll timeout" {
    try @import("reader/application_poll_tests.zig").verify(Participant, Participant.handleSedpData, .reactor_resume);
}

test "heartbeat emission initial volatile-reader baseline precedes live sequence range" {
    try @import("writer/initial_heartbeat_tests.zig").verify(Participant, Participant.addMatchedReaderLocked, Participant.sendUserHeartbeat, Participant.handleUserAckNack, 1, false);
}
test "heartbeat emission late volatile reader baseline starts at its join sequence" {
    try @import("writer/initial_heartbeat_tests.zig").verify(Participant, Participant.addMatchedReaderLocked, Participant.sendUserHeartbeat, Participant.handleUserAckNack, 17, false);
}
test "heartbeat emission durable reader retains ordinary history advertisement" {
    try @import("writer/initial_heartbeat_tests.zig").verify(Participant, Participant.addMatchedReaderLocked, Participant.sendUserHeartbeat, Participant.handleUserAckNack, 1, true);
}

pub const Participant = struct {
    gpa: std.mem.Allocator,
    config: Config,
    /// Runtime-owned participant user data and properties (setParticipantQos).
    owned_user_data: []u8 = &.{},
    owned_properties: property.Owned = .{},
    /// Config properties plus the Discovery Server client properties. Owned.
    discovery_properties: ?[]property.Property = null,
    /// Default Topic QoS used by `createTopicDefault`.
    default_topic_qos: TopicQos = .{},
    default_topic_data_owned: []u8 = &.{},
    /// Default Publisher/Subscriber QoS used by `createPublisherDefault` and
    /// `createSubscriberDefault`.
    default_publisher_qos: PublisherQos = .{},
    default_publisher_partition_owned: []u8 = &.{},
    default_publisher_group_data_owned: []u8 = &.{},
    default_subscriber_qos: SubscriberQos = .{},
    default_subscriber_partition_owned: []u8 = &.{},
    default_subscriber_group_data_owned: []u8 = &.{},
    guid_prefix: types.GuidPrefix,
    participant_id: u16,
    ports: transport.PortSet,
    local_ip: [4]u8,

    meta_mc: transport.Socket,
    meta_uc: transport.Socket,
    user_mc: transport.Socket,
    user_uc: transport.Socket,
    /// Optional IPv6 user-unicast socket, enabled by `interface_ip_v6`.
    user_uc6: transport.Socket,
    /// Optional IPv6 metatraffic-unicast socket, enabled by
    /// `interface_ip_v6` for dual-stack metatraffic.
    meta_uc6: transport.Socket,
    /// Optional IPv6 multicast sockets, enabled when `interface_ip_v6`
    /// names a multicast-capable interface.
    meta_mc6: transport.Socket,
    user_mc6: transport.Socket,
    ipv6_interface_index: u32 = 0,
    /// Set when a reader's matched-writer set changes; the delivery cache is
    /// rebuilt before the next received sample.
    delivery_cache_dirty: bool = true,
    /// Advances when reader match, QoS, filter or listener state changes so
    /// the single-threaded fast-path predicate cache is invalidated.
    reader_bypass_epoch: std.atomic.Value(u64) = .init(0),
    /// Optional RTPS-over-TCP transport, enabled by `tcp_port`.
    tcp: ?tcp_transport.Transport = null,
    /// Reliable TCP writers matched by a reader. The event thread opens the
    /// stream connection proactively so a FastDDS writer that treats the
    /// higher-port side as the dialer can start sending without waiting for a
    /// heartbeat. Guarded by `mutex`.
    pending_tcp_connects: std.ArrayListUnmanaged(transport.Address) = .empty,
    tcp_connect_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Discovery Server relay state, present when `discovery_server_mode` is
    /// enabled.
    ds_server: ?*discovery_server_mod.Server = null,
    /// Reused poll descriptor list (UDP sockets plus TCP listener and
    /// connections); cleared at the start of every event-loop iteration.
    poll_buf: std.ArrayListUnmanaged(posix.pollfd) = .empty,
    local_ip6: [16]u8,
    ipv6_enabled: bool,

    participants: std.AutoHashMapUnmanaged(types.GuidPrefix, DiscoveredParticipant),
    /// Local Topic entities, keyed by the topic name.
    topics: std.StringHashMapUnmanaged(*Topic) = .empty,
    /// Local ContentFilteredTopic descriptions, keyed by their own name.
    content_filtered_topics: std.StringHashMapUnmanaged(*ContentFilteredTopic) = .empty,
    /// Local MultiTopic descriptions, keyed by their own name.
    multi_topics: std.StringHashMapUnmanaged(*MultiTopic) = .empty,
    /// Monotonic counter for synthetic instance handles of entities that do
    /// not have RTPS GUIDs (topics, publishers, subscribers).
    next_local_handle: u64 = 0,
    publishers: std.ArrayListUnmanaged(*Publisher) = .empty,
    subscribers: std.ArrayListUnmanaged(*Subscriber) = .empty,
    /// PropertyQosPolicy announced by each remote participant in SPDP.
    participant_properties: std.AutoHashMapUnmanaged(types.GuidPrefix, property.Owned) = .empty,
    remote_endpoints: std.AutoHashMapUnmanaged(types.Guid, EndpointRecord),
    /// Direct-mapped cache for the remote writers of the current burst. A
    /// single entry thrashes when several writers interleave on one reader,
    /// turning every DATA submessage into a hash lookup. Endpoint map
    /// mutations clear the whole cache so pointers can never dangle.
    endpoint_cache: [endpoint_cache_slots]?*EndpointRecord = [_]?*EndpointRecord{null} ** endpoint_cache_slots,
    /// Local entities removed by destroyWriter/destroyReader. They are
    /// freed at the end of a step, after every pointer snapshot taken during
    /// the step has been consumed.
    pending_writer_frees: std.ArrayListUnmanaged(*LocalWriter) = .empty,
    pending_reader_frees: std.ArrayListUnmanaged(*LocalReader) = .empty,
    pending_free_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Remote entities explicitly ignored through the DDS ignore_* API.
    /// Discovery and user data from these are dropped.
    ignored_prefixes: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    ignored_endpoints: std.AutoHashMapUnmanaged(types.Guid, void) = .empty,
    /// Participants whose SPDP data was rejected because of a domain tag
    /// mismatch or an unrecognized incompatible parameter. Their SEDP
    /// endpoints are never added; a later compatible SPDP clears the entry.
    incompatible_prefixes: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    /// Topic names ignored through `ignoreTopic`. Keys are owned.
    ignored_topics: std.StringHashMapUnmanaged(void) = .empty,
    /// Remote endpoint counts per topic. The DCPSTopic builtin reader emits
    /// an alive sample on 0 -> 1 and a dispose on 1 -> 0.
    topic_endpoint_counts: std.StringHashMapUnmanaged(TopicEndpointCount) = .empty,
    /// Local endpoints grouped by topic for targeted SEDP matching.
    local_topic_endpoints: std.StringHashMapUnmanaged(LocalTopicEndpoints) = .empty,
    /// Remote endpoints grouped by topic; keys own the topic name.
    remote_topic_endpoints: std.StringHashMapUnmanaged(RemoteTopicEndpoints) = .empty,
    /// Minimal TypeObjects served through the XTypes TypeLookup service,
    /// keyed by their 14-byte equivalence hash.
    type_objects: std.AutoHashMapUnmanaged(TypeObjectKey, []u8) = .empty,
    /// Last TypeLookup reply, kept for retransmission on ACKNACK.
    tl_last_reply: []u8 = &.{},
    tl_last_reply_sn: i64 = 0,
    tl_reply_sn: i64 = 1,
    tl_reply_heartbeat_count: i32 = 0,
    tl_reply_ack_count: i32 = 0,
    /// Highest TypeLookup request sequence number processed for the current
    /// remote request writer.
    tl_request_sn: i64 = 0,
    tl_request_prefix: types.GuidPrefix = .{},
    /// Client side: next sequence number of our TypeLookup request writer.
    tl_client_sn: i64 = 1,
    tl_request_heartbeat_count: i32 = 0,
    tl_request_ack_count: i32 = 0,
    /// Types we have requested and when (to avoid duplicate requests).
    tl_requested: std.AutoHashMapUnmanaged(TypeObjectKey, i64) = .empty,
    tl_conversion: type_lookup_client.Client = .{},
    /// Outstanding request payloads kept for ACKNACK retransmission.
    tl_requests: [4]TlRequestRecord = undefined,
    tl_request_next: usize = 0,
    /// Number of peer type objects resolved through TypeLookup.
    tl_resolved_count: u64 = 0,
    /// Highest TypeLookup reply sequence number received from peers.
    tl_reply_reader_sn: i64 = 0,
    writers: std.ArrayListUnmanaged(*LocalWriter),
    /// Same-host shared-memory fast path, when `Config.local_ipc` is set.
    local_bus: ?*local_bus_mod.Bus = null,
    ipc_pool: std.ArrayListUnmanaged(*acceptance_mod.Holder) = .empty,
    ipc_free: std.ArrayListUnmanaged(*acceptance_mod.Holder) = .empty,
    ipc_pool_mutex: SpinLock = .{},
    ipc_announcement_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Dedicated thread that turns local-bus futex notifications into
    /// participant wakeups while the reactor is blocked in `ppoll`.
    local_wake_thread: ?std.Thread = null,
    local_wake_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// True when a local writer keeps history for late joiners. Lets the
    /// discovery path skip the history replay scan for volatile-only
    /// participants, which is the common case and otherwise costs one pass
    /// over every writer per received endpoint announcement.
    has_durable_writers: bool = false,
    readers: std.ArrayListUnmanaged(*LocalReader),
    builtin_readers: std.ArrayListUnmanaged(*builtin.Reader),
    status_events: std.ArrayListUnmanaged(StatusEvent),
    topic_status_events: std.ArrayListUnmanaged(TopicStatusEvent),
    sedp_pub: SedpWriterState,
    sedp_sub: SedpWriterState,
    /// Protected discovery writers used when the topic is discovery
    /// protected (DDS-Security `discovery_protection_kind`).
    sedp_pub_secure: SedpWriterState,
    sedp_sub_secure: SedpWriterState,
    sedp_readers: std.AutoHashMapUnmanaged(types.Guid, SedpReaderState),
    /// Reliable receive state for the Discovery Server's SPDP writer. A
    /// FastDDS server only relays a client's SEDP data to another client once
    /// that client has acknowledged the server's PDP changes, so the SPDP
    /// reader has to send ACKNACKs just like the SEDP readers do.
    spdp_readers: std.AutoHashMapUnmanaged(types.Guid, SedpReaderState),
    fragments: std.AutoHashMapUnmanaged(FragKey, FragmentAssembly),
    /// Auxiliary writer repair requests, allocated only after NACK_FRAG.
    repair_queue: recovery_mod.Queue = .{},
    repair_due_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Datagrams processed by the reactor. The idle-spin policy compares this
    /// around a blocking step so a handoff is not followed by another spin.
    reactor_rx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Reusable data/bitmap buffers for fragment reassembly. Large samples
    /// would otherwise allocate and free their full size for every sample on
    /// the receive path.
    frag_pool: std.ArrayListUnmanaged(FragmentAssembly) = .empty,
    pmd_sn: types.SequenceNumber = types.SequenceNumber.fromI64(1),
    pmd_last_send_ns: i64 = 0,
    pmd_tx_count: u64 = 0,
    pmd_rx_count: u64 = 0,
    next_entity_key: u24,
    spdp_sn: types.SequenceNumber,
    /// Participant-wide group sequence number used by publisher coherent
    /// sets (PID_GROUP_COHERENT_SET / PID_GROUP_SEQ_NUM). Keeping one
    /// counter per participant makes group set ids unique across publishers.
    group_next_sn: i64 = 1,

    recv_bufs: []transport.Socket.RecvBuffer,
    application_poll: application_poll_mod.State = .{},
    tx_buf: std.ArrayList(u8),
    payload_buf: std.ArrayList(u8),
    qos_buf: std.ArrayList(u8),

    last_announce_ns: i64,
    announce_interval_ns: i64,
    lease_ns: i64,
    ack_interval_ns: i64 = std.time.ns_per_ms,
    /// Monotonic time of the last user data write on this participant, used
    /// as a cheap gate before scanning for a piggyback ACK target.
    last_user_write_ns: i64 = 0,
    /// REALTIME - MONOTONIC offset for DDS source timestamps. Reading both
    /// clocks per publish costs two syscalls on hosts without a fast vDSO;
    /// source timestamps tolerate the 100 ms refresh period, so the offset
    /// is cached and applied to the monotonic time the write path already
    /// reads. Guarded by the participant mutex.
    wallclock_offset_ns: i64 = 0,
    wallclock_offset_at_ns: i64 = 0,

    /// Test-only loss-injection state. A modulo counter aliases with the
    /// periodic heartbeat/retransmit cadence and can drop every retransmit,
    /// so the hook advances a small LCG instead.
    drop_state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0x2545f491),
    wake_fd: i32 = -1,
    running: std.atomic.Value(bool),
    thread: ?std.Thread,
    mutex: SpinLock,
    send_lock: SpinLock = .{},
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    security: ?security_participant.Context = null,
    /// Parsed DDS-Security governance (default ENCRYPT policy when no
    /// document is configured).
    governance: security_governance.Governance = .{ .domains = &.{} },
    /// Parsed local permissions document (optional).
    permissions: ?security_permissions.Permissions = null,
    /// Sequence number for the builtin ParticipantVolatileMessageSecure
    /// writer that carries endpoint crypto tokens.
    volatile_sn: i64 = 0,
    /// Next key id handed to a writer's DDS-Security key material.
    next_security_key_id: u32 = 1,
    /// Last time endpoint crypto tokens were announced.
    last_security_tokens_ns: i64 = 0,
    /// Remote writer key material installed from crypto tokens, keyed by the
    /// remote writer GUID (secure SEDP writers).
    remote_writer_keys: std.AutoHashMapUnmanaged(types.Guid, RemoteWriterKeys) = .empty,
    /// Remote reader key material installed from datareader crypto tokens,
    /// keyed by the remote reader GUID. Used to verify protected ACKNACKs.
    remote_reader_keys: std.AutoHashMapUnmanaged(types.Guid, security_endpoint.KeyMaterial) = .empty,
    /// PMD (liveliness) secure endpoint key material.
    pmd_writer: ?security_endpoint.WriterState = null,
    pmd_reader: ?security_endpoint.ReaderState = null,
    /// Builtin secure SPDP endpoints (DCPSParticipantsSecure), created when
    /// the domain's discovery protection kind is not NONE.
    spdp_secure_writer: ?security_endpoint.WriterState = null,
    spdp_secure_reader: ?security_endpoint.ReaderState = null,
    spdp_secure_sn: types.SequenceNumber = types.SequenceNumber.fromI64(1),
    spdp_secure_heartbeat_count: i32 = 0,
    spdp_server_heartbeat_count: i32 = 0,
    spdp_secure_ack_count: i32 = 0,
    spdp_secure_last_ns: i64 = 0,
    spdp_secure_tx_count: u64 = 0,
    spdp_secure_rx_count: u64 = 0,
    /// Per-peer receiver-specific keys for origin-authenticated discovery.
    secure_sedp_origin_keys: [2]std.AutoHashMapUnmanaged(types.GuidPrefix, OriginKey) = .{ .empty, .empty },
    spdp_secure_origin_keys: std.AutoHashMapUnmanaged(types.GuidPrefix, OriginKey) = .empty,
    sedp_secure_tx_count: u64 = 0,
    sedp_secure_rx_count: u64 = 0,
    /// Participant key material for RTPS-level protection.
    rtps_key: ?security_endpoint.KeyMaterial = null,
    rtps_kind: ?sec_crypto.TransformKind = null,
    /// Remote participant key material installed from
    /// dds.sec.participant_crypto_tokens, keyed by GUID prefix.
    remote_participant_keys: std.AutoHashMapUnmanaged(types.GuidPrefix, security_endpoint.KeyMaterial) = .empty,
    /// Key material for our builtin secure SEDP readers (publications,
    /// subscriptions), sent to peers so they approve their secure writers.
    secure_reader_keys: [2]?security_endpoint.ReaderState = .{ null, null },
    /// Key material for our builtin secure SEDP writers, exchanged with
    /// peers that receive protected discovery.
    secure_writer_keys: [2]?security_endpoint.WriterState = .{ null, null },
    /// Counts consecutive non-blocking steps served by the user-data fast
    /// path; forces a full poll/timer pass at least every 64 steps.
    fast_steps: u32 = 0,
    /// Number of remote writers with a deferred ACKNACK. The data send path
    /// checks this before taking the mutex to look for one to piggyback.
    deferred_acks: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Merge the capability and Discovery Server properties into the
    /// application's propagated property list. Returns null when no extra
    /// property is needed.
    fn buildDiscoveryProperties(gpa: std.mem.Allocator, config: Config) !?[]property.Property {
        const user_props = config.properties.properties;
        const ds = config.discovery_servers.len != 0 or config.discovery_server_mode;
        var has_capability = false;
        var has_capability_v2 = false;
        var has_capability_v3 = false;
        var has_capability_v4 = false;
        var has_capability_v5 = false;
        for (user_props) |entry| {
            if (std.mem.eql(u8, entry.name, coercion.capability_property)) has_capability = true;
            if (std.mem.eql(u8, entry.name, coercion.capability_v2_property)) has_capability_v2 = true;
            if (std.mem.eql(u8, entry.name, coercion.capability_v3_property)) has_capability_v3 = true;
            if (std.mem.eql(u8, entry.name, coercion.capability_v4_property)) has_capability_v4 = true;
            if (std.mem.eql(u8, entry.name, coercion.capability_v5_property)) has_capability_v5 = true;
        }
        const add_capability = config.allow_primitive_widening and !has_capability;
        const add_capability_v2 = config.allow_primitive_widening and !has_capability_v2;
        const add_capability_v3 = config.allow_primitive_widening and !has_capability_v3;
        const add_capability_v4 = config.allow_primitive_widening and !has_capability_v4;
        const add_capability_v5 = config.allow_primitive_widening and !has_capability_v5;
        const extra: usize = (if (ds) @as(usize, 2) else 0) +
            (if (add_capability) @as(usize, 1) else 0) +
            (if (add_capability_v2) @as(usize, 1) else 0) +
            (if (add_capability_v3) @as(usize, 1) else 0) +
            (if (add_capability_v4) @as(usize, 1) else 0) +
            (if (add_capability_v5) @as(usize, 1) else 0);
        if (extra == 0) return null;
        const merged = try gpa.alloc(property.Property, user_props.len + extra);
        @memcpy(merged[0..user_props.len], user_props);
        var count = user_props.len;
        if (add_capability) {
            merged[count] = .{ .name = coercion.capability_property, .value = coercion.capability_value };
            count += 1;
        }
        if (add_capability_v2) {
            merged[count] = .{ .name = coercion.capability_v2_property, .value = coercion.capability_v2_value };
            count += 1;
        }
        if (add_capability_v3) {
            merged[count] = .{ .name = coercion.capability_v3_property, .value = coercion.capability_v3_value };
            count += 1;
        }
        if (add_capability_v4) {
            merged[count] = .{ .name = coercion.capability_v4_property, .value = coercion.capability_v4_value };
            count += 1;
        }
        if (add_capability_v5) {
            merged[count] = .{ .name = coercion.capability_v5_property, .value = coercion.capability_v5_value };
            count += 1;
        }
        if (ds) {
            const participant_type: []const u8 = if (config.discovery_server_mode)
                "SERVER"
            else if (config.discovery_server_super_client)
                "SUPER_CLIENT"
            else
                "CLIENT";
            merged[count] = .{ .name = "PARTICIPANT_TYPE", .value = participant_type };
            merged[count + 1] = .{ .name = "DS_VERSION", .value = "2.0" };
        }
        return merged;
    }

    pub fn init(gpa: std.mem.Allocator, config: Config) Error!Participant {
        // Port mapping: 7400 + 250*domain + 11 + 2*119 must fit in u16.
        if (config.domain_id > 231) return error.InvalidDomain;
        if (config.sedp_history_limit == 0) return error.InvalidConfig;
        if (config.tcp_only and config.tcp_port == null) return error.InvalidConfig;
        if (config.tcp_tls != null and config.tcp_port == null) return error.InvalidConfig;
        if (config.discovery_server_mode and config.security != null) return error.InvalidConfig;
        if (config.discovery_server_super_client and config.discovery_servers.len == 0) return error.InvalidConfig;
        if (config.discovery_server_super_client and config.discovery_server_mode) return error.InvalidConfig;
        const ack_interval_ns = @import("reader/ack_interval.zig").nanoseconds(config.ack_interval_us);
        var self = Participant{
            .gpa = gpa,
            .config = config,
            .guid_prefix = if (config.discovery_server_mode)
                (config.guid_prefix orelse default_discovery_server_prefix)
            else
                (config.guid_prefix orelse types.GuidPrefix.random()),
            .ack_interval_ns = ack_interval_ns,
            .participant_id = 0,
            .ports = .{ .multicast_metatraffic = 0, .multicast_user = 0, .unicast_metatraffic = 0, .unicast_user = 0 },
            .local_ip = .{ 0, 0, 0, 0 },
            .meta_mc = .{ .fd = -1 },
            .meta_uc = .{ .fd = -1 },
            .user_mc = .{ .fd = -1 },
            .user_uc = .{ .fd = -1 },
            .user_uc6 = .{ .fd = -1 },
            .meta_uc6 = .{ .fd = -1 },
            .meta_mc6 = .{ .fd = -1 },
            .user_mc6 = .{ .fd = -1 },
            .local_ip6 = [_]u8{0} ** 16,
            .ipv6_enabled = false,
            .participants = .empty,
            .remote_endpoints = .empty,
            .writers = .empty,
            .readers = .empty,
            .builtin_readers = .empty,
            .status_events = .empty,
            .topic_status_events = .empty,
            .sedp_pub = .{ .entity_id = types.EntityId.sedp_publications_writer },
            .sedp_sub = .{ .entity_id = types.EntityId.sedp_subscriptions_writer },
            .sedp_pub_secure = .{ .entity_id = types.EntityId.sedp_publications_secure_writer },
            .sedp_sub_secure = .{ .entity_id = types.EntityId.sedp_subscriptions_secure_writer },
            .sedp_readers = .empty,
            .spdp_readers = .empty,
            .fragments = .empty,
            .next_entity_key = 1,
            .spdp_sn = types.SequenceNumber.fromI64(1),
            .recv_bufs = &.{},
            .tx_buf = .empty,
            .payload_buf = .empty,
            .qos_buf = .empty,
            .last_announce_ns = 0,
            .announce_interval_ns = @intCast(config.announce_interval_ms * std.time.ns_per_ms),
            .lease_ns = @intCast(config.lease_duration_ms * std.time.ns_per_ms),
            .running = std.atomic.Value(bool).init(false),
            .thread = null,
            .mutex = .{},
        };
        errdefer self.deinit();

        // Advertise the flat-primitive coercion capability and the Discovery
        // Server role through the participant property list. Clients are
        // relayed by a server, servers relay for clients.
        self.discovery_properties = try Participant.buildDiscoveryProperties(gpa, config);
        if (config.discovery_server_mode) {
            // A discovery server never multicasts; clients contact it.
            self.config.multicast = false;
            self.config.multicast_v6 = false;
        }

        // With security enabled the participant GUID prefix is derived from
        // the identity certificate (DDS-Security adjusted GUID), matching
        // CycloneDDS/FastDDS.
        if (config.security) |security_config| {
            self.guid_prefix = security_participant.adjustedPrefix(
                gpa,
                security_config.certificate_der,
                self.guid_prefix,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SecurityInitFailed,
            };
        }

        const name_len = @min(config.name.len, self.name_buf.len);
        @memcpy(self.name_buf[0..name_len], config.name[0..name_len]);
        self.name_len = name_len;

        if (config.security) |security_config| {
            self.security = security_participant.Context.init(gpa, self.guid_prefix, security_config) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SecurityInitFailed,
            };
            const permissions_ca_der = if (security_config.permissions_ca_der.len != 0)
                security_config.permissions_ca_der
            else
                security_config.trusted_ca_der;
            if (security_config.governance_xml.len != 0) {
                const document = verifyLocalDocument(gpa, security_config.governance_xml, permissions_ca_der) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.SecurityInitFailed,
                };
                defer gpa.free(document);
                self.governance = security_governance.parse(gpa, document) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.SecurityInitFailed,
                };
            } else {
                self.governance = security_governance.defaultGovernance(gpa) catch
                    return error.OutOfMemory;
            }
            if (security_config.permissions.len != 0) {
                const document = verifyLocalDocument(gpa, security_config.permissions, permissions_ca_der) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.SecurityInitFailed,
                };
                defer gpa.free(document);
                self.permissions = security_permissions.parse(gpa, document) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.SecurityInitFailed,
                };
                if (!self.permissions.?.validAt(wallClockSeconds()))
                    return error.SecurityInitFailed;
            }
            if (self.governance.domainRule(config.domain_id)) |domain| {
                if (domain.discovery_protection.protected()) {
                    // Builtin secure discovery endpoints. The protection
                    // kind is the domain's discovery_protection_kind.
                    var prng = osRandom();
                    self.spdp_secure_writer = security_endpoint.WriterState.init(
                        prng.random(),
                        self.next_security_key_id,
                        transformFor(domain.discovery_protection),
                        null,
                    );
                    self.next_security_key_id +%= 2;
                    self.spdp_secure_reader = security_endpoint.ReaderState.init(
                        prng.random(),
                        self.next_security_key_id,
                        true,
                    );
                    self.next_security_key_id +%= 1;
                    if (self.next_security_key_id == 0) self.next_security_key_id = 1;
                }
                if (domain.liveliness_protection.protected()) {
                    var prng = osRandom();
                    self.pmd_writer = security_endpoint.WriterState.init(
                        prng.random(),
                        self.next_security_key_id,
                        transformFor(domain.liveliness_protection),
                        null,
                    );
                    self.next_security_key_id +%= 2;
                    self.pmd_reader = security_endpoint.ReaderState.init(
                        prng.random(),
                        self.next_security_key_id,
                        true,
                    );
                    self.next_security_key_id +%= 1;
                    if (self.next_security_key_id == 0) self.next_security_key_id = 1;
                }
                if (domain.rtps_protection.protected()) {
                    self.rtps_kind = transformFor(domain.rtps_protection);
                    if (self.rtps_kind != null) {
                        var prng = osRandom();
                        self.rtps_key = security_endpoint.KeyMaterial.generate(
                            prng.random(),
                            self.next_security_key_id,
                        );
                        self.next_security_key_id +%= 1;
                        if (self.next_security_key_id == 0) self.next_security_key_id = 1;
                    }
                }
            }
        }

        self.recv_bufs = try gpa.alloc(transport.Socket.RecvBuffer, 32);
        for (self.recv_bufs) |*buf| {
            buf.* = .{ .data = try gpa.alloc(u8, 65536) };
        }
        if (config.app_thread_data_poll) {
            // Secured participants decrypt on whichever thread receives; key
            // lookups already take the participant mutex, so the application
            // thread can own reception exactly like an unsecured one.
            self.application_poll = try application_poll_mod.State.init(gpa);
        }

        const local_ip = if (config.interface_ip[0] == 0 and config.interface_ip[1] == 0 and
            config.interface_ip[2] == 0 and config.interface_ip[3] == 0)
            transport.localIpv4(transport.DEFAULT_MULTICAST_GROUP)
        else
            config.interface_ip;
        self.local_ip = local_ip;
        if (config.persistence_dir) |dir| {
            persistence_mod.ensureDir(dir) catch return error.PersistenceFailed;
        }

        // Find a participant id whose unicast ports are free. Ports are
        // exclusive for unicast; multicast sockets are shared.
        if (config.tcp_only) {
            // TCP-only participants do not bind UDP ports at all. The
            // participant id is only used by the UDP port mapping.
            self.participant_id = config.participant_id orelse 0;
            self.ports = (transport.Ports{
                .domain_id = config.domain_id,
                .participant_id = self.participant_id,
            }).resolve() catch return error.InvalidConfig;
        } else if (config.discovery_server_mode) {
            // A discovery server listens on a fixed port (11811 by default)
            // so clients can be configured once. The user port is only used
            // for the advertised default locator.
            const meta_port = config.metatraffic_port orelse 11811;
            self.meta_uc = transport.Socket.open(
                .{ .ip = .{ 0, 0, 0, 0 }, .port = meta_port },
                .{ .reuse = false, .receive_buffer_bytes = config.receive_buffer_bytes },
            ) catch return error.NoFreeParticipantPort;
            // Port zero asks the kernel for an ephemeral port; read it back so
            // the advertised metatraffic locator matches the listening socket.
            var actual_meta_port = meta_port;
            if (meta_port == 0) {
                var bound: std.os.linux.sockaddr.in = undefined;
                var bound_len: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr.in);
                if (std.os.linux.errno(std.os.linux.getsockname(
                    self.meta_uc.fd,
                    @ptrCast(&bound),
                    &bound_len,
                )) == .SUCCESS) {
                    actual_meta_port = std.mem.bigToNative(u16, bound.port);
                }
            }
            var seed: [2]u8 = undefined;
            _ = std.os.linux.getrandom(&seed, seed.len, 0);
            const start_id: u16 = config.participant_id orelse (@as(u16, seed[0]) % 120);
            var attempt: u16 = 0;
            var opened = false;
            while (attempt < 120) : (attempt += 1) {
                const id: u16 = @intCast((@as(u32, start_id) + attempt) % 120);
                const ports = (transport.Ports{ .domain_id = config.domain_id, .participant_id = id }).resolve() catch continue;
                if (ports.unicast_user == actual_meta_port or ports.unicast_metatraffic == actual_meta_port) continue;
                const user_uc = transport.Socket.open(
                    .{ .ip = .{ 0, 0, 0, 0 }, .port = ports.unicast_user },
                    .{ .reuse = false, .receive_buffer_bytes = config.receive_buffer_bytes },
                ) catch |err| switch (err) {
                    error.AddressInUse => continue,
                    else => return err,
                };
                self.user_uc = user_uc;
                self.participant_id = id;
                self.ports = .{
                    .multicast_metatraffic = ports.multicast_metatraffic,
                    .multicast_user = ports.multicast_user,
                    .unicast_metatraffic = actual_meta_port,
                    .unicast_user = ports.unicast_user,
                };
                opened = true;
                break;
            }
            if (!opened) {
                self.meta_uc.close();
                self.meta_uc = .{ .fd = -1 };
                return error.NoFreeParticipantPort;
            }
            if (config.interface_ip_v6) |ip6| try self.openIpv6Unicast(ip6);
        } else {
            var seed: [2]u8 = undefined;
            _ = std.os.linux.getrandom(&seed, seed.len, 0);
            const start_id: u16 = config.participant_id orelse (@as(u16, seed[0]) % 120);
            var attempt: u16 = 0;
            var opened = false;
            while (attempt < 120) : (attempt += 1) {
                const id: u16 = @intCast((@as(u32, start_id) + attempt) % 120);
                const ports = (transport.Ports{ .domain_id = config.domain_id, .participant_id = id }).resolve() catch continue;
                var meta_uc = transport.Socket.open(
                    .{ .ip = .{ 0, 0, 0, 0 }, .port = ports.unicast_metatraffic },
                    .{ .reuse = false, .receive_buffer_bytes = config.receive_buffer_bytes },
                ) catch |err| switch (err) {
                    error.AddressInUse => continue,
                    else => return err,
                };
                const user_uc = transport.Socket.open(
                    .{ .ip = .{ 0, 0, 0, 0 }, .port = ports.unicast_user },
                    .{ .reuse = false, .receive_buffer_bytes = config.receive_buffer_bytes },
                ) catch |err| {
                    meta_uc.close();
                    switch (err) {
                        error.AddressInUse => continue,
                        else => return err,
                    }
                };
                self.meta_uc = meta_uc;
                self.user_uc = user_uc;
                self.participant_id = id;
                self.ports = ports;
                opened = true;
                break;
            }
            if (!opened) return error.NoFreeParticipantPort;

            var extra_ips_buf: [spdp.max_extra_locators][4]u8 = undefined;
            const extra_ips = self.extraInterfaceIps(&extra_ips_buf);
            if (config.multicast) {
                self.meta_mc = try transport.Socket.open(
                    .{ .ip = .{ 0, 0, 0, 0 }, .port = self.ports.multicast_metatraffic },
                    .{
                        .reuse = true,
                        .multicast_group = transport.DEFAULT_MULTICAST_GROUP,
                        .interface = local_ip,
                        .multicast_interfaces = extra_ips,
                        .receive_buffer_bytes = config.receive_buffer_bytes,
                    },
                );
                self.user_mc = try transport.Socket.open(
                    .{ .ip = .{ 0, 0, 0, 0 }, .port = self.ports.multicast_user },
                    .{
                        .reuse = true,
                        .multicast_group = transport.DEFAULT_MULTICAST_GROUP,
                        .interface = local_ip,
                        .multicast_interfaces = extra_ips,
                        .receive_buffer_bytes = config.receive_buffer_bytes,
                    },
                );
                // SPDP announcements are sent from the unicast socket to the
                // multicast group; pin the egress interface to the primary.
                self.meta_uc.setMulticastInterface(local_ip);
            }
            if (config.interface_ip_v6) |ip6| {
                try self.openIpv6Unicast(ip6);
                const if_index = transport.interfaceIndexForIp6(ip6);
                if (if_index) |ifindex| {
                    if (config.multicast_v6) {
                        self.meta_mc6 = transport.Socket.open(
                            .{ .family = .v6, .ip6 = [_]u8{0} ** 16, .port = self.ports.multicast_metatraffic },
                            .{
                                .family = .v6,
                                .reuse = true,
                                .multicast_group_v6 = transport.DEFAULT_MULTICAST_GROUP_V6,
                                .interface_index = ifindex,
                                .receive_buffer_bytes = config.receive_buffer_bytes,
                            },
                        ) catch transport.Socket{ .fd = -1 };
                        self.user_mc6 = transport.Socket.open(
                            .{ .family = .v6, .ip6 = [_]u8{0} ** 16, .port = self.ports.multicast_user },
                            .{
                                .family = .v6,
                                .reuse = true,
                                .multicast_group_v6 = transport.DEFAULT_MULTICAST_GROUP_V6,
                                .interface_index = ifindex,
                                .receive_buffer_bytes = config.receive_buffer_bytes,
                            },
                        ) catch transport.Socket{ .fd = -1 };
                    }
                }
            }
        }

        if (config.tcp_port) |port| {
            const bind_ip: [4]u8 = if (config.interface_ip[0] == 0 and config.interface_ip[1] == 0 and
                config.interface_ip[2] == 0 and config.interface_ip[3] == 0)
                .{ 0, 0, 0, 0 }
            else
                local_ip;
            const max_frame = @max(config.max_sample_size + 64 * 1024, @as(usize, 64 * 1024));
            var open_ports_buf: [3]u16 = undefined;
            var open_port_count: usize = 0;
            if (config.tcp_dialect == .fastdds) {
                open_ports_buf[0] = self.ports.unicast_metatraffic;
                open_ports_buf[1] = self.ports.unicast_user;
                open_port_count = 2;
                // FastDDS clients reach a TCP discovery server on its TCP
                // listening port, encoded as both the physical and logical
                // port of the server locator.
                if (config.discovery_server_mode) {
                    open_ports_buf[open_port_count] = port;
                    open_port_count += 1;
                }
            }
            self.tcp = try tcp_transport.Transport.init(gpa, .{
                .listen_addr = .{ .ip = bind_ip, .port = port },
                .max_frame_bytes = max_frame,
                .dialect = config.tcp_dialect,
                .local_ip = local_ip,
                .open_ports = open_ports_buf[0..open_port_count],
                .tls = if (config.tcp_tls) |tls| .{
                    .certificate_chain = tls.certificate_chain,
                    .private_key_der = tls.private_key_der,
                    .trusted_ca_der = tls.trusted_ca_der,
                    .server_name = tls.server_name,
                    .require_client_certificate = tls.require_client_certificate,
                } else null,
                .debug = config.debug_packets,
            });
        }

        const wake_fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(wake_fd) == .SUCCESS) self.wake_fd = @intCast(wake_fd);

        if (config.discovery_server_mode) {
            const server = try discovery_server_mod.Server.init(gpa, .{
                .prefix = self.guid_prefix,
                .lease = types.Duration.fromNanos(self.lease_ns),
                .domain_id = config.domain_id,
                .domain_tag = config.domain_tag,
                .name = config.name,
                .backup_path = config.discovery_server_backup_path,
                .peer_servers = config.discovery_server_peers,
                .peer_server_prefixes = config.discovery_server_peer_prefixes,
                .debug = config.debug_packets,
            });
            errdefer server.deinit();
            self.ds_server = server;
            // The send context is bound on the first `step`/`start`, once the
            // participant has its final address.
            // The server's own DATA(p) is relayed like any other participant.
            // It carries the listening locator so clients can match its
            // builtin endpoints.
            self.payload_buf.clearRetainingCapacity();
            try spdp.writeParticipantData(gpa, &self.payload_buf, self.participantInfo());
            try server.setSelfPayload(self.payload_buf.items);
        }

        if (config.local_ipc) {
            self.local_bus = local_bus_mod.Bus.create(
                gpa,
                config.domain_id,
                config.local_ipc_registry_dir,
                config.local_ipc_max_payload,
                config.local_ipc_block_budget,
                config.local_ipc_total_budget,
                config.local_ipc_zero_copy_threshold,
                config.local_ipc_lean,
                config.local_ipc_grow,
            ) catch null;
        }

        // Announce immediately; the first step also refreshes this.
        try self.announce();
        return self;
    }

    /// Bind the IPv6 unicast metatraffic and user sockets on `ip6`. The
    /// metatraffic port is already resolved for this participant, so a
    /// discovery server uses its fixed listening port here as well.
    fn openIpv6Unicast(self: *Participant, ip6: [16]u8) Error!void {
        self.local_ip6 = ip6;
        self.ipv6_enabled = true;
        const if_index = transport.interfaceIndexForIp6(ip6);
        if (if_index) |index| self.ipv6_interface_index = index;
        const bind_scope: u32 = if ((ip6[0] == 0xfe) and ((ip6[1] & 0xc0) == 0x80))
            (if_index orelse 0)
        else
            0;
        self.user_uc6 = try transport.Socket.open(
            .{ .family = .v6, .ip6 = ip6, .port = self.ports.unicast_user, .scope_id = bind_scope },
            .{ .family = .v6, .reuse = false, .receive_buffer_bytes = self.config.receive_buffer_bytes },
        );
        self.meta_uc6 = try transport.Socket.open(
            .{ .family = .v6, .ip6 = ip6, .port = self.ports.unicast_metatraffic, .scope_id = bind_scope },
            .{ .family = .v6, .reuse = false, .receive_buffer_bytes = self.config.receive_buffer_bytes },
        );
    }

    pub fn deinit(self: *Participant) void {
        self.stop();
        self.reapPendingEntities();
        self.announceDispose() catch {};
        if (self.ds_server) |server| {
            server.deinit();
            self.ds_server = null;
        }
        if (self.security) |*security| security.deinit();
        if (self.pmd_writer) |*state| state.deinit();
        if (self.spdp_secure_writer) |*state| state.deinit();
        self.governance.deinit(self.gpa);
        if (self.permissions) |*permissions| permissions.deinit(self.gpa);
        // MultiTopic readers own source readers that announce their SEDP
        // dispose, so release them while the discovery maps are still valid.
        var mt_entity_it = self.multi_topics.valueIterator();
        while (mt_entity_it.next()) |mt| {
            while (mt.*.readers.items.len > 0) {
                mt.*.readers.items[mt.*.readers.items.len - 1].deinit();
            }
            mt.*.deinit(self.gpa);
        }
        self.multi_topics.deinit(self.gpa);
        self.reapPendingEntities();
        self.participants.deinit(self.gpa);
        var cft_entity_it = self.content_filtered_topics.valueIterator();
        while (cft_entity_it.next()) |cft| cft.*.deinit(self.gpa);
        self.content_filtered_topics.deinit(self.gpa);
        var topic_entity_it = self.topics.valueIterator();
        while (topic_entity_it.next()) |topic| topic.*.deinit(self.gpa);
        self.topics.deinit(self.gpa);
        var props_it = self.participant_properties.valueIterator();
        while (props_it.next()) |props| props.deinit(self.gpa);
        self.participant_properties.deinit(self.gpa);
        var ep_it = self.remote_endpoints.valueIterator();
        while (ep_it.next()) |endpoint| endpoint.deinit(self.gpa);
        self.remote_endpoints.deinit(self.gpa);
        self.repair_queue.deinit(self.gpa);
        self.ignored_prefixes.deinit(self.gpa);
        self.ignored_endpoints.deinit(self.gpa);
        self.incompatible_prefixes.deinit(self.gpa);
        var ignored_topic_it = self.ignored_topics.iterator();
        while (ignored_topic_it.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.ignored_topics.deinit(self.gpa);
        var topic_it = self.topic_endpoint_counts.iterator();
        while (topic_it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.type_name);
        }
        self.topic_endpoint_counts.deinit(self.gpa);
        var local_topic_it = self.local_topic_endpoints.iterator();
        while (local_topic_it.next()) |entry| {
            entry.value_ptr.writers.deinit(self.gpa);
            entry.value_ptr.readers.deinit(self.gpa);
            self.gpa.free(entry.key_ptr.*);
        }
        self.local_topic_endpoints.deinit(self.gpa);
        var remote_topic_it = self.remote_topic_endpoints.iterator();
        while (remote_topic_it.next()) |entry| {
            entry.value_ptr.writers.deinit(self.gpa);
            entry.value_ptr.readers.deinit(self.gpa);
            self.gpa.free(entry.key_ptr.*);
        }
        self.remote_topic_endpoints.deinit(self.gpa);
        for (self.writers.items) |writer| writer.deinit(self.gpa);
        self.writers.deinit(self.gpa);
        for (self.readers.items) |reader| reader.deinit(self.gpa);
        self.readers.deinit(self.gpa);
        for (self.ipc_pool.items) |holder| {
            std.debug.assert(holder.references.load(.acquire) == 0);
            self.gpa.destroy(holder);
        }
        self.ipc_pool.deinit(self.gpa);
        self.ipc_free.deinit(self.gpa);
        if (self.local_bus) |bus| {
            bus.deinit();
            self.local_bus = null;
        }
        for (self.publishers.items) |publisher| publisher.deinit(self.gpa);
        self.publishers.deinit(self.gpa);
        for (self.subscribers.items) |subscriber| subscriber.deinit(self.gpa);
        self.subscribers.deinit(self.gpa);
        for (self.builtin_readers.items) |reader| reader.deinit(self.gpa);
        self.builtin_readers.deinit(self.gpa);
        self.status_events.deinit(self.gpa);
        self.topic_status_events.deinit(self.gpa);
        self.pending_writer_frees.deinit(self.gpa);
        self.pending_reader_frees.deinit(self.gpa);
        if (self.owned_user_data.len != 0) self.gpa.free(self.owned_user_data);
        if (self.default_topic_data_owned.len != 0) self.gpa.free(self.default_topic_data_owned);
        if (self.default_publisher_partition_owned.len != 0) self.gpa.free(self.default_publisher_partition_owned);
        if (self.default_publisher_group_data_owned.len != 0) self.gpa.free(self.default_publisher_group_data_owned);
        if (self.default_subscriber_partition_owned.len != 0) self.gpa.free(self.default_subscriber_partition_owned);
        if (self.default_subscriber_group_data_owned.len != 0) self.gpa.free(self.default_subscriber_group_data_owned);
        self.owned_properties.deinit(self.gpa);
        if (self.discovery_properties) |props| self.gpa.free(props);
        self.discovery_properties = null;
        self.sedp_pub.deinit(self.gpa);
        self.sedp_sub.deinit(self.gpa);
        self.sedp_pub_secure.deinit(self.gpa);
        self.sedp_sub_secure.deinit(self.gpa);
        for (&self.secure_writer_keys) |*state| {
            if (state.*) |*writer_state| writer_state.deinit();
        }
        self.sedp_readers.deinit(self.gpa);
        self.spdp_readers.deinit(self.gpa);
        self.remote_writer_keys.deinit(self.gpa);
        self.remote_reader_keys.deinit(self.gpa);
        for (&self.secure_sedp_origin_keys) |*map| map.deinit(self.gpa);
        self.spdp_secure_origin_keys.deinit(self.gpa);
        self.remote_participant_keys.deinit(self.gpa);
        var type_it = self.type_objects.valueIterator();
        while (type_it.next()) |object| self.gpa.free(object.*);
        self.type_objects.deinit(self.gpa);
        if (self.tl_last_reply.len != 0) self.gpa.free(self.tl_last_reply);
        self.tl_requested.deinit(self.gpa);
        self.tl_conversion.deinit(self.gpa);
        for (&self.tl_requests) |*record| {
            if (record.payload.len != 0) self.gpa.free(record.payload);
        }
        var frag_it = self.fragments.valueIterator();
        while (frag_it.next()) |assembly| assembly.deinit(self.gpa);
        self.fragments.deinit(self.gpa);
        for (self.frag_pool.items) |*assembly| assembly.deinit(self.gpa);
        self.frag_pool.deinit(self.gpa);
        self.tx_buf.deinit(self.gpa);
        self.payload_buf.deinit(self.gpa);
        self.qos_buf.deinit(self.gpa);
        if (self.recv_bufs.len != 0) {
            for (self.recv_bufs) |buf| self.gpa.free(buf.data);
            self.gpa.free(self.recv_bufs);
        }
        self.recv_bufs = &.{};
        self.application_poll.deinit(self.gpa);
        self.meta_mc.close();
        self.meta_uc.close();
        self.user_mc.close();
        self.user_uc.close();
        self.user_uc6.close();
        self.meta_uc6.close();
        self.meta_mc6.close();
        self.user_mc6.close();
        if (self.tcp) |*tcp| tcp.deinit();
        self.tcp = null;
        self.pending_tcp_connects.deinit(self.gpa);
        self.poll_buf.deinit(self.gpa);
        if (self.wake_fd >= 0) _ = std.os.linux.close(self.wake_fd);
        self.wake_fd = -1;
    }

    pub fn start(self: *Participant) Error!void {
        if (self.thread != null) return;
        self.bindDiscoveryServerTransport();
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, runThread, .{self}) catch return error.ThreadSpawnFailed;
        if (self.local_bus) |bus| {
            if (bus.hasWakeTopic()) {
                self.local_wake_stop.store(false, .release);
                self.local_wake_thread = std.Thread.spawn(.{}, localWakeThread, .{ self, bus }) catch null;
            }
        }
    }

    /// Block on the local bus wake futex and drain shared-memory samples as
    /// soon as they arrive. `Bus.poll` otherwise only runs from `step`, so an
    /// idle reactor would deliver them only when its `ppoll` timeout expires.
    /// Draining here also coalesces a burst into one reactor wakeup.
    fn localWakeThread(self: *Participant, bus: *local_bus_mod.Bus) void {
        while (!self.local_wake_stop.load(.acquire)) {
            const observed = bus.wakeSequence();
            if (local_background.poll(self, bus, null)) self.wake();
            if (bus.waitWake(observed, @intCast(local_background.wakeDelay(self, null)))) self.wake();
        }
    }

    /// True when a background event thread owns the reactor. Application
    /// threads that drive `step` themselves skip the reactor lease
    /// bookkeeping: there is no reactor to yield the user sockets to.
    pub fn reactorRunning(self: *const Participant) bool {
        return self.running.load(.acquire);
    }

    /// The Discovery Server is created inside `init`, before the participant
    /// has its final address, so its transport callback is bound on first use.
    fn bindDiscoveryServerTransport(self: *Participant) void {
        const server = self.ds_server orelse return;
        if (server.hasSendContext()) return;
        server.setSendContext(self, sendServerBytes);
    }

    /// Open stream connections requested by newly matched reliable TCP
    /// readers. Runs on the event thread so matching never blocks on connect.
    fn connectPendingTcpPeers(self: *Participant) void {
        self.tcp_connect_pending.store(false, .release);
        self.mutex.lock();
        var pending = self.pending_tcp_connects;
        self.pending_tcp_connects = .empty;
        self.mutex.unlock();
        defer pending.deinit(self.gpa);
        const tcp = if (self.tcp) |*t| t else return;
        for (pending.items) |addr| tcp.ensureConnection(addr);
    }

    pub fn stop(self: *Participant) void {
        self.local_wake_stop.store(true, .release);
        if (self.local_bus) |bus| bus.notifyWakeWaiters();
        if (self.local_wake_thread) |thread| {
            thread.join();
            self.local_wake_thread = null;
        }
        self.running.store(false, .release);
        if (self.thread) |thread| {
            self.wake();
            thread.join();
            self.thread = null;
        }
        self.flushAllPending();
    }

    const ReactorOps = struct {
        pub fn now(_: *Participant) i64 {
            return types.monotonicNanos();
        }
        pub const drain = Participant.drainAll;
        pub fn spin(_: *Participant) void {
            std.atomic.spinLoopHint();
        }
        pub fn activity(self: *Participant) u64 {
            return self.reactor_rx.load(.monotonic);
        }
        pub const applicationActive = Participant.appPollingActive;
        pub const step = Participant.step;
    };

    fn runThread(self: *Participant) void {
        reactor_loop_mod.run(self, ReactorOps);
    }

    pub fn remoteEndpointCount(self: *Participant) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.remote_endpoints.count();
    }

    /// The participant mutex must be held. A burst usually carries many
    /// samples from one writer, so this avoids a hash lookup per sample.
    fn endpointForWriterLocked(self: *Participant, guid: types.Guid) ?*EndpointRecord {
        const slot = endpointCacheSlot(guid);
        if (self.endpoint_cache[slot]) |endpoint| {
            if (endpoint.guid.eql(guid)) return endpoint;
        }
        const endpoint = self.remote_endpoints.getPtr(guid) orelse blk: {
            if (guid.prefix.eql(self.guid_prefix)) {
                for (self.writers.items) |writer| {
                    if (writer.guid.eql(guid)) break :blk writer.loopback_endpoint orelse return null;
                }
            }
            return null;
        };
        self.endpoint_cache[slot] = endpoint;
        return endpoint;
    }

    const endpoint_cache_slots = 16;

    fn endpointCacheSlot(guid: types.Guid) usize {
        var bytes: [16]u8 = undefined;
        @memcpy(bytes[0..12], &guid.prefix.bytes);
        @memcpy(bytes[12..15], &guid.entity.key);
        bytes[15] = guid.entity.kind;
        const low = std.mem.readInt(u64, bytes[0..8], .little);
        const high = std.mem.readInt(u64, bytes[8..16], .little);
        return @intCast((low ^ (high *% 0x9e3779b97f4a7c15)) & (endpoint_cache_slots - 1));
    }

    fn clearEndpointCache(self: *Participant) void {
        self.endpoint_cache = [_]?*EndpointRecord{null} ** endpoint_cache_slots;
    }

    /// DDS `get_builtin_subscriber`. Creates the four discovery readers on
    /// first use so applications that never inspect builtin topics do not
    /// queue discovery samples.
    pub fn getBuiltinSubscriber(self: *Participant) BuiltinSubscriber {
        const kinds = [_]builtin.Kind{ .participant, .topic, .publication, .subscription };
        for (kinds) |kind| {
            self.mutex.lock();
            var exists = false;
            for (self.builtin_readers.items) |reader| {
                if (reader.kind == kind) {
                    exists = true;
                    break;
                }
            }
            self.mutex.unlock();
            if (!exists) _ = self.createBuiltinReader(kind) catch {};
        }
        return .{ .participant = self };
    }

    pub fn getName(self: *const Participant) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn domainId(self: *const Participant) u32 {
        return self.config.domain_id;
    }

    pub fn guidPrefix(self: *const Participant) types.GuidPrefix {
        return self.guid_prefix;
    }

    /// Current participant UserData and PropertyQosPolicy. The returned
    /// slices borrow participant storage.
    pub fn getQos(self: *const Participant) ParticipantQos {
        const mutex: *SpinLock = @constCast(&self.mutex);
        mutex.lock();
        defer mutex.unlock();
        return .{
            .user_data = self.config.user_data,
            .properties = self.config.properties,
        };
    }

    pub fn getListener(self: *const Participant) ?ParticipantListener {
        const mutex: *SpinLock = @constCast(&self.mutex);
        mutex.lock();
        defer mutex.unlock();
        return self.config.listener;
    }

    /// DDS `set_listener` at the participant level.
    pub fn setListener(self: *Participant, listener: ?ParticipantListener) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.config.listener = listener;
    }

    pub fn participantCount(self: *Participant) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.participants.count();
    }

    /// Ignore a remote participant. Its discovered endpoints are removed and
    /// future SPDP/SEDP/user traffic from it is dropped.
    pub fn ignoreParticipant(self: *Participant, prefix: types.GuidPrefix) !void {
        if (prefix.eql(self.guid_prefix)) return;
        self.mutex.lock();
        self.ignored_prefixes.put(self.gpa, prefix, {}) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        var discovery_info: ?ParticipantDiscoveryInfo = null;
        if (self.participants.getPtr(prefix)) |peer| {
            discovery_info = discoveryInfo(peer, false);
            self.notifyBuiltinParticipantLocked(peer, false);
        }
        self.removeEndpointsForParticipantLocked(prefix);
        self.dropParticipantPropertiesLocked(prefix);
        _ = self.participants.remove(prefix);
        self.mutex.unlock();
        if (discovery_info) |info| self.notifyParticipantDiscovery(info);
    }

    /// Ignore a remote writer or reader. The endpoint is removed from the
    /// match sets and future SEDP/user traffic from it is dropped.
    pub fn ignoreWriter(self: *Participant, guid: types.Guid) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.ignored_endpoints.put(self.gpa, guid, {});
        _ = self.removeRemoteEndpointLocked(guid);
    }

    pub fn ignoreReader(self: *Participant, guid: types.Guid) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.ignored_endpoints.put(self.gpa, guid, {});
        _ = self.removeRemoteEndpointLocked(guid);
    }

    /// DDS `ignore_topic`: remote endpoints on the topic are removed and
    /// future SEDP announcements for it are dropped. Local endpoints are not
    /// affected; samples from the ignored topic are no longer delivered.
    pub fn ignoreTopic(self: *Participant, topic_name: []const u8) !void {
        if (topic_name.len == 0) return error.InvalidConfig;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.ignored_topics.contains(topic_name)) return;
        const owned = try self.gpa.dupe(u8, topic_name);
        errdefer self.gpa.free(owned);
        try self.ignored_topics.put(self.gpa, owned, {});

        var guids: std.ArrayListUnmanaged(types.Guid) = .empty;
        defer guids.deinit(self.gpa);
        var it = self.remote_endpoints.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.topic_name, topic_name)) {
                guids.append(self.gpa, entry.key_ptr.*) catch break;
            }
        }
        for (guids.items) |guid| _ = self.removeRemoteEndpointLocked(guid);
    }

    /// Replace the cached SPDP PropertyQosPolicy for a remote participant.
    /// The participant mutex must be held.
    fn updateParticipantPropertiesLocked(self: *Participant, prefix: types.GuidPrefix, raw: []const u8, endian: types.Endian) void {
        if (raw.len == 0) {
            self.dropParticipantPropertiesLocked(prefix);
            return;
        }
        var owned = property.decode(self.gpa, raw, endian) catch return;
        const gop = self.participant_properties.getOrPut(self.gpa, prefix) catch {
            owned.deinit(self.gpa);
            return;
        };
        if (gop.found_existing) gop.value_ptr.deinit(self.gpa);
        gop.value_ptr.* = owned;
    }

    /// The participant mutex must be held.
    fn dropParticipantPropertiesLocked(self: *Participant, prefix: types.GuidPrefix) void {
        if (self.participant_properties.fetchRemove(prefix)) |old| {
            var value = old.value;
            value.deinit(self.gpa);
        }
    }

    /// Copy the PropertyQosPolicy announced by a remote participant. Returns
    /// null when the participant or its properties are unknown.
    pub fn copyParticipantProperties(self: *Participant, gpa: std.mem.Allocator, prefix: types.GuidPrefix) !?property.Owned {
        self.mutex.lock();
        defer self.mutex.unlock();
        const props = self.participant_properties.get(prefix) orelse return null;
        return try property.Owned.init(gpa, props.view());
    }

    /// DDS `lookup_datawriter`: find a local writer by topic and type.
    pub fn lookupWriter(self: *Participant, topic_name: []const u8, type_name: []const u8) ?*LocalWriter {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.writers.items) |writer| {
            if (std.mem.eql(u8, writer.topic_name, topic_name) and
                std.mem.eql(u8, writer.type_name, type_name))
            {
                return writer;
            }
        }
        return null;
    }

    /// DDS `lookup_datareader`: find a local reader by topic and type.
    pub fn lookupReader(self: *Participant, topic_name: []const u8, type_name: []const u8) ?*LocalReader {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.readers.items) |reader| {
            if (std.mem.eql(u8, reader.topic_name, topic_name) and
                std.mem.eql(u8, reader.type_name, type_name))
            {
                return reader;
            }
        }
        return null;
    }

    /// DDS `get_current_time`.
    pub fn getCurrentTime(self: *Participant) types.Timestamp {
        _ = self;
        return types.Timestamp.now();
    }

    pub fn findParticipant(self: *Participant, prefix: types.GuidPrefix) ?DiscoveredParticipant {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.participants.get(prefix);
    }

    /// Copy the current discovery database into an owned slice.
    /// Copy one discovered participant's SPDP data, or null when the prefix
    /// is unknown.
    pub fn discoveredParticipantData(self: *Participant, prefix: types.GuidPrefix) ?DiscoveredParticipant {
        self.mutex.lock();
        defer self.mutex.unlock();
        const peer = self.participants.get(prefix) orelse return null;
        return peer;
    }

    pub fn snapshotParticipants(self: *Participant, gpa: std.mem.Allocator) ![]DiscoveredParticipant {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out = try gpa.alloc(DiscoveredParticipant, self.participants.count());
        var i: usize = 0;
        var it = self.participants.valueIterator();
        while (it.next()) |value| : (i += 1) out[i] = value.*;
        return out;
    }

    /// A topic/type pair discovered through SEDP, with the number of remote
    /// writers and readers currently using it.
    pub const DiscoveredTopic = struct {
        name: []u8,
        type_name: []u8,
        writer_count: usize = 0,
        reader_count: usize = 0,
        /// Topic-level QoS copied from the first discovered endpoint.
        reliability: qos.ReliabilityKind = .best_effort,
        durability: qos.DurabilityKind = .volatile_,
        deadline: types.Duration = types.Duration.infinite,
        latency_budget: types.Duration = .{},
        lifespan: types.Duration = types.Duration.infinite,
        ownership: qos.OwnershipKind = .shared,
        ownership_strength: i32 = 0,
        destination_order: qos.DestinationOrderKind = .reception,
        presentation: qos.Presentation = .{},
        history_depth: i32 = 0,
        transport_priority: i32 = 0,
        data_representation: u16 = 0,
        topic_data: []u8 = &.{},
    };

    /// DDS `get_discovered_topics`: unique topic/type pairs advertised by the
    /// remote endpoints in the discovery database.
    pub fn discoveredTopics(self: *Participant, gpa: std.mem.Allocator) ![]DiscoveredTopic {
        self.mutex.lock();
        defer self.mutex.unlock();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const tmp = arena.allocator();
        var index = std.StringHashMap(usize).init(tmp);
        var list: std.ArrayListUnmanaged(DiscoveredTopic) = .empty;
        errdefer {
            for (list.items) |topic| {
                gpa.free(topic.name);
                gpa.free(topic.type_name);
                if (topic.topic_data.len != 0) gpa.free(topic.topic_data);
            }
            list.deinit(gpa);
        }
        var it = self.remote_endpoints.valueIterator();
        while (it.next()) |endpoint| {
            const key = try std.fmt.allocPrint(tmp, "{s}\x00{s}", .{ endpoint.topic_name, endpoint.type_name });
            if (index.get(key)) |position| {
                switch (endpoint.kind) {
                    .writer => list.items[position].writer_count += 1,
                    .reader => list.items[position].reader_count += 1,
                }
                continue;
            }
            const name = try gpa.dupe(u8, endpoint.topic_name);
            errdefer gpa.free(name);
            const type_name = try gpa.dupe(u8, endpoint.type_name);
            errdefer gpa.free(type_name);
            const topic_data = try gpa.dupe(u8, endpoint.topic_data);
            errdefer if (topic_data.len != 0) gpa.free(topic_data);
            try list.append(gpa, .{
                .name = name,
                .type_name = type_name,
                .writer_count = if (endpoint.kind == .writer) 1 else 0,
                .reader_count = if (endpoint.kind == .reader) 1 else 0,
                .reliability = endpoint.reliability,
                .durability = endpoint.durability,
                .deadline = endpoint.deadline,
                .latency_budget = endpoint.latency_budget,
                .lifespan = endpoint.lifespan,
                .ownership = endpoint.ownership,
                .ownership_strength = endpoint.ownership_strength,
                .destination_order = endpoint.destination_order,
                .presentation = endpoint.presentation,
                .history_depth = endpoint.history_depth,
                .transport_priority = endpoint.transport_priority,
                .data_representation = if (endpoint.data_representation_count > 0) endpoint.data_representations[0] else 0,
                .topic_data = topic_data,
            });
            try index.put(key, list.items.len - 1);
        }
        return list.toOwnedSlice(gpa);
    }

    /// Release a slice returned by `discoveredTopics`.
    pub fn freeDiscoveredTopics(gpa: std.mem.Allocator, topics: []DiscoveredTopic) void {
        for (topics) |topic| {
            gpa.free(topic.name);
            gpa.free(topic.type_name);
            if (topic.topic_data.len != 0) gpa.free(topic.topic_data);
        }
        gpa.free(topics);
    }

    /// DDS `find_topic`: the discovered topic/type pair with this name.
    pub fn findTopic(self: *Participant, gpa: std.mem.Allocator, name: []const u8) !?DiscoveredTopic {
        const topics = try self.discoveredTopics(gpa);
        var found: ?DiscoveredTopic = null;
        for (topics) |topic| {
            if (found == null and std.mem.eql(u8, topic.name, name)) {
                found = topic;
                continue;
            }
            gpa.free(topic.name);
            gpa.free(topic.type_name);
            if (topic.topic_data.len != 0) gpa.free(topic.topic_data);
        }
        gpa.free(topics);
        return found;
    }

    /// DDS `find_topic` with a timeout: drives the event loop until the topic
    /// is discovered or the timeout expires. Returns an owned snapshot.
    pub fn findTopicWait(
        self: *Participant,
        gpa: std.mem.Allocator,
        name: []const u8,
        timeout_ms: u32,
    ) !?DiscoveredTopic {
        const deadline = types.monotonicNanos() +
            @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
        while (true) {
            if (try self.findTopic(gpa, name)) |topic| return topic;
            if (types.monotonicNanos() >= deadline) return null;
            if (self.thread == null) {
                try self.step(5);
            } else {
                transport.sleepMs(5);
            }
        }
    }

    /// DDS `find_topic` returning a local Topic entity. The discovered QoS is
    /// copied into the new Topic.
    pub fn findTopicEntity(
        self: *Participant,
        name: []const u8,
        timeout_ms: u32,
    ) Error!?*Topic {
        const discovered = (try self.findTopicWait(self.gpa, name, timeout_ms)) orelse return null;
        defer {
            self.gpa.free(discovered.name);
            self.gpa.free(discovered.type_name);
            if (discovered.topic_data.len != 0) self.gpa.free(discovered.topic_data);
        }
        var topic_qos = TopicQos{};
        topic_qos.reliability.kind = discovered.reliability;
        topic_qos.durability.kind = discovered.durability;
        topic_qos.deadline = discovered.deadline;
        topic_qos.latency_budget = discovered.latency_budget;
        topic_qos.lifespan = discovered.lifespan;
        topic_qos.ownership = discovered.ownership;
        topic_qos.destination_order = discovered.destination_order;
        topic_qos.history.depth = discovered.history_depth;
        topic_qos.transport_priority = discovered.transport_priority;
        topic_qos.topic_data = discovered.topic_data;
        return try self.createTopic(name, discovered.type_name, topic_qos);
    }

    /// Copy the remote endpoint database into an owned snapshot.
    pub fn snapshotEndpoints(self: *Participant, gpa: std.mem.Allocator) ![]RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        const out = try gpa.alloc(RemoteEndpointInfo, self.remote_endpoints.count());
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |info| freeEndpointInfo(gpa, info);
            gpa.free(out);
        }
        var it = self.remote_endpoints.valueIterator();
        while (it.next()) |endpoint| {
            out[filled] = try copyEndpointInfo(gpa, endpoint);
            filled += 1;
        }
        return out;
    }

    /// Copy one discovered remote endpoint. Returns null when the GUID is not
    /// in the discovery database.
    pub fn endpointInfo(self: *Participant, gpa: std.mem.Allocator, guid: types.Guid) !?RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        const endpoint = self.remote_endpoints.getPtr(guid) orelse return null;
        return try copyEndpointInfo(gpa, endpoint);
    }

    /// Copy the discovered data of every remote reader matched to `writer`.
    /// Release the result with `freeEndpointSnapshot`.
    pub fn matchedSubscriptionInfos(
        self: *Participant,
        writer: *LocalWriter,
        gpa: std.mem.Allocator,
    ) ![]RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        const out = try gpa.alloc(RemoteEndpointInfo, writer.matched.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |info| freeEndpointInfo(gpa, info);
            gpa.free(out);
        }
        for (writer.matched.items) |matched| {
            const endpoint = self.remote_endpoints.getPtr(matched.guid) orelse continue;
            out[filled] = try copyEndpointInfo(gpa, endpoint);
            filled += 1;
        }
        return try gpa.realloc(out, filled);
    }

    /// Copy the discovered data of every remote writer matched to `reader`.
    /// Release the result with `freeEndpointSnapshot`.
    pub fn matchedPublicationInfos(
        self: *Participant,
        reader: *LocalReader,
        gpa: std.mem.Allocator,
    ) ![]RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        const out = try gpa.alloc(RemoteEndpointInfo, reader.matched.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |info| freeEndpointInfo(gpa, info);
            gpa.free(out);
        }
        for (reader.matched.items) |matched| {
            const endpoint = self.remote_endpoints.getPtr(matched.guid) orelse continue;
            out[filled] = try copyEndpointInfo(gpa, endpoint);
            filled += 1;
        }
        return try gpa.realloc(out, filled);
    }

    /// DDS `get_matched_subscription_data`: the discovered data for a remote
    /// reader that is in `writer`'s match set, or null when it is not matched.
    pub fn matchedSubscriptionInfo(
        self: *Participant,
        writer: *LocalWriter,
        gpa: std.mem.Allocator,
        guid: types.Guid,
    ) !?RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        var matched = false;
        for (writer.matched.items) |entry| {
            if (entry.guid.eql(guid)) {
                matched = true;
                break;
            }
        }
        if (!matched) return null;
        const endpoint = self.remote_endpoints.getPtr(guid) orelse return null;
        return try copyEndpointInfo(gpa, endpoint);
    }

    /// DDS `get_matched_publication_data`: the discovered data for a remote
    /// writer that is in `reader`'s match set, or null when it is not matched.
    pub fn matchedPublicationInfo(
        self: *Participant,
        reader: *LocalReader,
        gpa: std.mem.Allocator,
        guid: types.Guid,
    ) !?RemoteEndpointInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        var matched = false;
        for (reader.matched.items) |entry| {
            if (entry.guid.eql(guid)) {
                matched = true;
                break;
            }
        }
        if (!matched) return null;
        const endpoint = self.remote_endpoints.getPtr(guid) orelse return null;
        return try copyEndpointInfo(gpa, endpoint);
    }

    fn copyEndpointInfo(gpa: std.mem.Allocator, endpoint: *const EndpointRecord) !RemoteEndpointInfo {
        const topic_name = try gpa.dupe(u8, endpoint.topic_name);
        errdefer gpa.free(topic_name);
        const type_name = try gpa.dupe(u8, endpoint.type_name);
        errdefer gpa.free(type_name);
        const partition = try gpa.dupe(u8, endpoint.partition);
        errdefer gpa.free(partition);
        const user_data = try gpa.dupe(u8, endpoint.user_data);
        errdefer if (user_data.len != 0) gpa.free(user_data);
        const topic_data = try gpa.dupe(u8, endpoint.topic_data);
        errdefer if (topic_data.len != 0) gpa.free(topic_data);
        const group_data = try gpa.dupe(u8, endpoint.group_data);
        errdefer if (group_data.len != 0) gpa.free(group_data);
        const type_information = try gpa.dupe(u8, endpoint.type_information);
        errdefer gpa.free(type_information);
        const properties = try property.Owned.init(gpa, endpoint.properties.view());
        var content_filter_copy = try content_filter.Owned.init(gpa, endpoint.content_filter.view());
        errdefer content_filter_copy.deinit(gpa);
        var data_tags_copy = try data_tags.Owned.init(gpa, endpoint.data_tags.slice());
        errdefer data_tags_copy.deinit(gpa);
        var info = RemoteEndpointInfo{
            .guid = endpoint.guid,
            .kind = endpoint.kind,
            .topic_name = topic_name,
            .type_name = type_name,
            .partition = partition,
            .user_data = user_data,
            .topic_data = topic_data,
            .group_data = group_data,
            .type_information = type_information,
            .type_hash = endpoint.type_hash,
            .type_scc_length = endpoint.type_scc_length,
            .type_scc_index = endpoint.type_scc_index,
            .reliability = endpoint.reliability,
            .durability = endpoint.durability,
            .history_depth = endpoint.history_depth,
            .deadline = endpoint.deadline,
            .latency_budget = endpoint.latency_budget,
            .lifespan = endpoint.lifespan,
            .liveliness = endpoint.liveliness,
            .ownership = endpoint.ownership,
            .ownership_strength = endpoint.ownership_strength,
            .transport_priority = endpoint.transport_priority,
            .destination_order = endpoint.destination_order,
            .presentation = endpoint.presentation,
            .durability_service = endpoint.durability_service,
            .type_consistency = endpoint.type_consistency,
            .disable_positive_acks = endpoint.disable_positive_acks,
            .properties = properties,
            .content_filter = content_filter_copy,
            .data_tags = data_tags_copy,
            .type_max_size = endpoint.type_max_size,
            .unicast = endpoint.unicast,
            .unicast_v6 = endpoint.unicast_v6,
            .unicast_tcp = endpoint.unicast_tcp,
            .multicast = endpoint.multicast,
        };
        @memcpy(info.data_representations[0..endpoint.data_representation_count], endpoint.data_representations[0..endpoint.data_representation_count]);
        info.data_representation_count = endpoint.data_representation_count;
        return info;
    }

    /// Release an endpoint info returned by `endpointInfo` or an entry of a
    /// snapshot returned by `snapshotEndpoints`.
    pub fn freeEndpointInfo(gpa: std.mem.Allocator, info: RemoteEndpointInfo) void {
        gpa.free(info.topic_name);
        gpa.free(info.type_name);
        gpa.free(info.partition);
        if (info.user_data.len != 0) gpa.free(info.user_data);
        if (info.topic_data.len != 0) gpa.free(info.topic_data);
        if (info.group_data.len != 0) gpa.free(info.group_data);
        gpa.free(info.type_information);
        var properties = info.properties;
        properties.deinit(gpa);
        var filter = info.content_filter;
        filter.deinit(gpa);
        var tags = info.data_tags;
        tags.deinit(gpa);
    }

    /// Release a snapshot returned by `snapshotEndpoints`.
    pub fn freeEndpointSnapshot(gpa: std.mem.Allocator, infos: []RemoteEndpointInfo) void {
        for (infos) |info| freeEndpointInfo(gpa, info);
        gpa.free(infos);
    }

    pub fn wake(self: *Participant) void {
        if (self.wake_fd < 0) return;
        const one: u64 = 1;
        _ = std.os.linux.write(self.wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    /// Consume the wake counter. Returns true when at least one wake was
    /// pending.
    fn drainWake(self: *Participant) bool {
        if (self.wake_fd < 0) return false;
        // Only the coalescing write path (which requires a running event
        // loop) signals this eventfd. Single-threaded polling never does, so
        // skip the read syscall there.
        if (!self.running.load(.acquire)) return false;
        var woken = false;
        var counter: u64 = 0;
        while (true) {
            const n = std.posix.read(self.wake_fd, std.mem.asBytes(&counter)) catch return woken;
            if (n != @sizeOf(u64)) return woken;
            woken = true;
        }
    }

    pub fn flushWriter(self: *Participant, writer: *LocalWriter) void {
        writer.flush_lock.lock();
        defer writer.flush_lock.unlock();
        self.flushWriterLocked(writer);
    }

    /// Flush a writer's coalesced queue. The caller must hold
    /// `writer.flush_lock`.
    pub fn flushWriterLocked(self: *Participant, writer: *LocalWriter) void {
        writer.pending_lock.lock();
        // Swap with the spare so the writer keeps a buffer with capacity and
        // the flush side can process the full one without per-flush
        // reallocations.
        std.mem.swap(std.ArrayListUnmanaged(u8), &writer.staging, &writer.staging_spare);
        const count = writer.pending_count.load(.monotonic);
        writer.pending_count.store(0, .release);
        const timestamp = writer.staging_timestamp;
        writer.last_flush_ns.store(types.monotonicNanos(), .release);
        writer.pending_lock.unlock();

        const staging = &writer.staging_spare;
        defer staging.clearRetainingCapacity();
        if (count == 0) return;

        var stack: [64][]const u8 = undefined;
        var heap: ?[][]const u8 = null;
        defer if (heap) |buf| self.gpa.free(buf);
        const payloads: [][]const u8 = if (count <= stack.len)
            stack[0..count]
        else blk: {
            const buf = self.gpa.alloc([]const u8, count) catch return;
            heap = buf;
            break :blk buf;
        };
        var offset: usize = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (offset + 4 > staging.items.len) return;
            const len = std.mem.readInt(u32, staging.items[offset..][0..4], .little);
            offset += 4;
            if (offset + len > staging.items.len) return;
            payloads[i] = staging.items[offset .. offset + len];
            offset += len;
        }
        // Stamp the batch with the timestamp captured by the first queued
        // sample instead of the (later) flush time.
        self.writeUserBatchAt(writer, payloads, timestamp, false) catch {};
    }

    /// Snapshot matched readers for sending. The participant mutex must be
    /// held. Small sets use `stack`; larger ones allocate into `heap`, which
    /// the caller frees when set.
    fn snapshotMatchedReaders(
        self: *Participant,
        writer: *LocalWriter,
        stack: *[32]MatchedReader,
        heap: *?[]MatchedReader,
    ) []MatchedReader {
        const total = writer.matched.items.len;
        if (total <= stack.len) {
            @memcpy(stack[0..total], writer.matched.items);
            return stack[0..total];
        }
        const buf = self.gpa.alloc(MatchedReader, total) catch {
            @memcpy(stack[0..], writer.matched.items[0..stack.len]);
            return stack[0..];
        };
        heap.* = buf;
        @memcpy(buf, writer.matched.items);
        return buf;
    }

    fn flushAllPending(self: *Participant) void {
        var stack: [64]*LocalWriter = undefined;
        var heap: ?[]*LocalWriter = null;
        defer if (heap) |buf| self.gpa.free(buf);
        self.mutex.lock();
        const total = self.writers.items.len;
        const writers: []*LocalWriter = if (total <= stack.len)
            stack[0..total]
        else blk: {
            const buf = self.gpa.alloc(*LocalWriter, total) catch {
                self.mutex.unlock();
                return;
            };
            heap = buf;
            break :blk buf;
        };
        @memcpy(writers, self.writers.items);
        self.mutex.unlock();
        for (writers) |writer| {
            if (writer.publisher_ref) |publisher| {
                if (publisher.suspend_depth.load(.acquire) != 0) continue;
            }
            self.flushWriter(writer);
        }
    }

    fn flushIpcAnnouncements(self: *Participant) void {
        if (!self.ipc_announcement_pending.load(.acquire)) return;
        if (!self.ipc_announcement_pending.swap(false, .acq_rel)) return;
        var readers: [32]*LocalReader = undefined;
        var writers: [32]*LocalWriter = undefined;
        var reader_count: usize = 0;
        var writer_count: usize = 0;
        self.mutex.lock();
        for (self.readers.items) |reader| {
            if (reader_count == readers.len) {
                self.ipc_announcement_pending.store(true, .release);
                break;
            }
            if (reader.ipc_announcement_pending.swap(false, .acq_rel)) {
                self.refreshReaderIpcRoutesLocked(reader);
                readers[reader_count] = reader;
                reader_count += 1;
            }
        }
        for (self.writers.items) |writer| {
            if (writer_count == writers.len) {
                self.ipc_announcement_pending.store(true, .release);
                break;
            }
            if (writer.ipc_announcement_pending.swap(false, .acq_rel)) {
                self.refreshWriterIpcRoutesLocked(writer);
                writers[writer_count] = writer;
                writer_count += 1;
            }
        }
        self.mutex.unlock();
        for (readers[0..reader_count]) |reader| self.reannounceReader(reader);
        for (writers[0..writer_count]) |writer| self.reannounceWriter(writer);
    }

    /// Process pending datagrams and timers. `timeout_ms` is the maximum time
    /// to block when no work is pending.
    pub fn step(self: *Participant, timeout_ms: i32) Error!void {
        self.bindDiscoveryServerTransport();
        if (self.local_bus) |bus| {
            _ = local_background.poll(self, bus, null);
            bus.tick();
            self.flushIpcAnnouncements();
        }
        if (self.tcp_connect_pending.load(.acquire)) self.connectPendingTcpPeers();
        defer if (self.pending_free_count.load(.acquire) != 0) self.reapPendingEntities();
        // Latency fast path: a non-blocking caller polls the user sockets
        // directly and skips the full poll set for a bounded number of idle
        // steps. Timers, discovery, TCP and listener dispatch still run on
        // every full pass and at least every 64 fast steps.
        const fragment_due = self.repair_due_ns.load(.acquire);
        if (timeout_ms == 0 and self.last_announce_ns != 0 and
            (fragment_due == 0 or fragment_due > types.monotonicNanos()))
        {
            if (self.drainUserData()) {
                self.fast_steps = 64;
                return;
            }
            if (self.fast_steps > 0) {
                self.fast_steps -= 1;
                return;
            }
            self.fast_steps = 64;
        } else {
            self.fast_steps = 64;
        }
        // Nanosecond-resolution deadline: `ppoll` lets sub-millisecond ACK
        // deadlines (Config.ack_interval_us) fire on time instead of being
        // rounded up to the next millisecond.
        var wait_ns: i64 = if (timeout_ms < 0) -1 else @as(i64, timeout_ms) * std.time.ns_per_ms;
        const now = types.monotonicNanos();
        if (self.last_announce_ns == 0) {
            wait_ns = 0;
        } else {
            const until_announce = self.announce_interval_ns - (now - self.last_announce_ns);
            if (until_announce <= 0) {
                wait_ns = 0;
            } else if (wait_ns < 0 or until_announce < wait_ns) {
                wait_ns = until_announce;
            }
        }
        const ack_due = self.nextControlDueNs();
        if (ack_due != 0) {
            const until_ack = ack_due - now;
            if (until_ack <= 0) {
                wait_ns = 0;
            } else if (wait_ns < 0 or until_ack < wait_ns) {
                wait_ns = until_ack;
            }
        }
        if (self.config.app_thread_data_poll) {
            if (self.application_poll.remainingLeaseNs(now)) |remaining| {
                if (wait_ns < 0 or remaining < wait_ns) wait_ns = remaining;
            }
        }
        var wait_ts: std.posix.timespec = undefined;
        const wait_ts_ptr: ?*const std.posix.timespec = if (wait_ns < 0)
            null
        else blk: {
            wait_ts = .{
                .sec = @intCast(@divTrunc(wait_ns, std.time.ns_per_s)),
                .nsec = @intCast(@mod(wait_ns, std.time.ns_per_s)),
            };
            break :blk &wait_ts;
        };

        self.poll_buf.clearRetainingCapacity();
        const app_polling = self.appPollingActive(now);
        for ([_]transport.Socket{
            self.meta_mc,
            self.meta_uc,
            self.user_mc,
            self.user_uc,
            self.user_uc6,
            self.meta_uc6,
            self.meta_mc6,
            self.user_mc6,
        }) |socket| {
            if (socket.fd < 0) continue;
            if (app_polling and
                (socket.fd == self.user_uc.fd or
                    (self.user_uc6.fd >= 0 and socket.fd == self.user_uc6.fd))) continue;
            self.poll_buf.append(self.gpa, .{ .fd = socket.fd, .events = posix.POLL.IN, .revents = 0 }) catch
                return error.OutOfMemory;
        }
        if (self.wake_fd >= 0) {
            self.poll_buf.append(self.gpa, .{ .fd = self.wake_fd, .events = posix.POLL.IN, .revents = 0 }) catch
                return error.OutOfMemory;
        }
        if (self.tcp) |*tcp| {
            tcp.appendPollFds(&self.poll_buf) catch return error.OutOfMemory;
        }
        _ = std.posix.ppoll(self.poll_buf.items, wait_ts_ptr, null) catch return error.SocketFailed;
        for (self.poll_buf.items) |fd| {
            if (fd.fd == self.wake_fd) {
                if ((fd.revents & posix.POLL.IN) != 0) {
                    _ = self.drainWake();
                    self.flushAllPending();
                }
                continue;
            }
            if ((fd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) == 0) continue;
            if (self.tcp) |*tcp| {
                if (fd.fd == tcp.listenerFd()) {
                    tcp.acceptAll();
                    continue;
                }
                if (tcp.connForFd(fd.fd)) |conn| {
                    tcp.readAvailable(conn, self, onTcpMessage);
                    continue;
                }
            }
            if (self.socketForFd(fd.fd) != null) self.drainSocket(fd.fd);
        }
        if (self.tcp) |*tcp| tcp.reapClosed();

        const after = types.monotonicNanos();
        if (self.last_announce_ns == 0 or after - self.last_announce_ns >= self.announce_interval_ns) {
            self.announce() catch {};
            self.last_announce_ns = after;
        }
        self.expireLeases(after);
        self.reapRetiredWriters(after);
        self.releaseExpiredCoherent(after);
        self.releaseExpiredOrdered(after);
        self.sendDueAcks(after);
        @import("reader/fragment_feedback.zig").retryDue(self, after, FragmentFeedbackOps);
        recovery_mod.pump(self, after, retryRequestedData);
        self.sendPeriodicHeartbeats(after);
        if (self.ds_server) |server| server.tick(&self.meta_uc, after);
        self.flushSecurityTokens();
        self.flushSecurityOutbox();
        const manual_interval = self.manualLivelinessIntervalNs();
        const pmd_interval = manual_interval orelse std.time.ns_per_s;
        if (self.config.pmd_enabled and (self.pmd_last_send_ns == 0 or after - self.pmd_last_send_ns >= pmd_interval)) {
            self.pmd_last_send_ns = after;
            self.sendPmdToAll(if (manual_interval != null) .manual_liveliness else .automatic_liveliness);
        }
        self.dispatchStatusEvents();
        if (self.application_poll.callbacks_pending.swap(false, .acq_rel)) self.dispatchPendingReaderCallbacks();
    }

    /// Dispatch queued status events to listener callbacks outside the
    /// participant mutex.
    fn dispatchStatusEvents(self: *Participant) void {
        var events: [64]StatusEvent = undefined;
        var topic_events: [32]TopicStatusEvent = undefined;
        var count: usize = 0;
        var topic_count: usize = 0;
        self.mutex.lock();
        count = @min(self.status_events.items.len, events.len);
        @memcpy(events[0..count], self.status_events.items[0..count]);
        const remaining = self.status_events.items.len - count;
        std.mem.copyForwards(StatusEvent, self.status_events.items[0..remaining], self.status_events.items[count..]);
        self.status_events.items.len = remaining;
        topic_count = @min(self.topic_status_events.items.len, topic_events.len);
        @memcpy(topic_events[0..topic_count], self.topic_status_events.items[0..topic_count]);
        const topic_remaining = self.topic_status_events.items.len - topic_count;
        std.mem.copyForwards(TopicStatusEvent, self.topic_status_events.items[0..topic_remaining], self.topic_status_events.items[topic_count..]);
        self.topic_status_events.items.len = topic_remaining;
        self.mutex.unlock();
        for (events[0..count]) |event| self.dispatchStatusEvent(event);
        for (topic_events[0..topic_count]) |event| self.dispatchTopicStatusEvent(event);
    }

    /// Deliver an INCONSISTENT_TOPIC callback outside the participant mutex.
    /// The topic pointer is validated against the live topic map because the
    /// application may delete it before the queued event is dispatched.
    fn dispatchTopicStatusEvent(self: *Participant, event: TopicStatusEvent) void {
        self.mutex.lock();
        var alive = false;
        var it = self.topics.valueIterator();
        while (it.next()) |candidate| {
            if (candidate.* == event.topic) {
                alive = true;
                break;
            }
        }
        const listener = if (alive) event.topic.listener else null;
        var st = status.InconsistentTopicStatus{};
        if (alive) {
            st = .{
                .total_count = event.topic.inconsistent_count,
                .total_count_change = event.topic.inconsistent_count - event.topic.inconsistent_last_read,
            };
        }
        self.mutex.unlock();
        const l = listener orelse return;
        if ((event.mask & status.bit(.inconsistent_topic)) != 0) {
            if (l.on_inconsistent_topic) |cb| cb(l.context, event.topic, st);
        }
    }

    fn dispatchWriterCallbacks(
        comptime L: type,
        l: L,
        writer: *LocalWriter,
        mask: u32,
        st: status.WriterStatus,
    ) void {
        if ((mask & status.bit(.publication_matched)) != 0) {
            if (l.on_publication_matched) |cb| cb(l.context, writer, st.publication_matched);
        }
        if ((mask & status.bit(.offered_deadline_missed)) != 0) {
            if (l.on_offered_deadline_missed) |cb| cb(l.context, writer, st.offered_deadline_missed);
        }
        if ((mask & status.bit(.liveliness_lost)) != 0) {
            if (l.on_liveliness_lost) |cb| cb(l.context, writer, st.liveliness_lost);
        }
        if ((mask & status.bit(.offered_incompatible_qos)) != 0) {
            if (l.on_offered_incompatible_qos) |cb| cb(l.context, writer, st.offered_incompatible_qos);
        }
    }

    fn dispatchReaderCallbacks(
        comptime L: type,
        l: L,
        reader: *LocalReader,
        mask: u32,
        st: status.ReaderStatus,
    ) void {
        if ((mask & status.bit(.subscription_matched)) != 0) {
            if (l.on_subscription_matched) |cb| cb(l.context, reader, st.subscription_matched);
        }
        if ((mask & status.bit(.liveliness_changed)) != 0) {
            if (l.on_liveliness_changed) |cb| cb(l.context, reader, st.liveliness_changed);
        }
        if ((mask & status.bit(.requested_deadline_missed)) != 0) {
            if (l.on_requested_deadline_missed) |cb| cb(l.context, reader, st.requested_deadline_missed);
        }
        if ((mask & status.bit(.sample_rejected)) != 0) {
            if (l.on_sample_rejected) |cb| cb(l.context, reader, st.sample_rejected);
        }
        if ((mask & status.bit(.sample_lost)) != 0) {
            if (l.on_sample_lost) |cb| cb(l.context, reader, st.sample_lost);
        }
        if ((mask & status.bit(.requested_incompatible_qos)) != 0) {
            if (l.on_requested_incompatible_qos) |cb| cb(l.context, reader, st.requested_incompatible_qos);
        }
    }

    fn dispatchStatusEvent(self: *Participant, event: StatusEvent) void {
        switch (event) {
            .writer => |w| {
                self.mutex.lock();
                var exists = false;
                for (self.writers.items) |candidate| {
                    if (candidate == w.entity) {
                        exists = true;
                        break;
                    }
                }
                const listener = if (exists) w.entity.listener else null;
                var st: status.WriterStatus = .{};
                if (exists) st = w.entity.buildStatusLocked();
                self.mutex.unlock();
                if (listener) |l| {
                    dispatchWriterCallbacks(@TypeOf(l), l, w.entity, w.mask, st);
                } else if (exists) {
                    var dispatched = false;
                    if (w.entity.publisher_ref) |publisher| {
                        if (publisher.listener) |l| {
                            dispatchWriterCallbacks(@TypeOf(l), l, w.entity, w.mask, st);
                            dispatched = true;
                        }
                    }
                    if (!dispatched) {
                        if (self.config.listener) |l| {
                            dispatchWriterCallbacks(@TypeOf(l), l, w.entity, w.mask, st);
                        }
                    }
                }
            },
            .reader => |r| {
                self.mutex.lock();
                var exists = false;
                for (self.readers.items) |candidate| {
                    if (candidate == r.entity) {
                        exists = true;
                        break;
                    }
                }
                const listener = if (exists) r.entity.listener else null;
                var st: status.ReaderStatus = .{};
                if (exists) st = r.entity.buildStatusLocked();
                self.mutex.unlock();
                if (listener) |l| {
                    dispatchReaderCallbacks(@TypeOf(l), l, r.entity, r.mask, st);
                } else if (exists) {
                    var dispatched = false;
                    if (r.entity.subscriber_ref) |subscriber| {
                        if (subscriber.listener) |l| {
                            dispatchReaderCallbacks(@TypeOf(l), l, r.entity, r.mask, st);
                            dispatched = true;
                        }
                    }
                    if (!dispatched) {
                        if (self.config.listener) |l| {
                            dispatchReaderCallbacks(@TypeOf(l), l, r.entity, r.mask, st);
                        }
                    }
                }
            },
        }
    }

    fn drainSocket(self: *Participant, fd: i32) void {
        const socket = self.socketForFd(fd) orelse return;
        const user_socket = socket.fd == self.user_uc.fd or
            (self.user_uc6.fd >= 0 and socket.fd == self.user_uc6.fd);
        while (true) {
            // The application may have reclaimed reception after this poll set
            // was built. Yield per batch instead of draining the whole socket,
            // otherwise a single lease lapse hands the burst to two threads.
            if (user_socket and self.config.app_thread_data_poll and self.application_poll.enabled() and
                self.application_poll.active(types.monotonicNanos())) return;
            const n = socket.recvMany(self.recv_bufs) catch return;
            if (n == 0) return;
            for (self.recv_bufs[0..n]) |*buf| {
                self.handleDatagram(buf.data[0..buf.len], buf.src);
            }
            // A short batch means the socket is drained for now; datagrams
            // that arrive later are picked up by the next poll/drain pass.
            // Avoids an extra EAGAIN syscall on the one-sample latency path.
            if (n < self.recv_bufs.len) return;
        }
    }

    fn drainAll(self: *Participant) bool {
        // One non-blocking poll for every socket keeps an idle pass to a
        // single syscall and lets the event thread notice a reply on the
        // user socket immediately instead of after draining the discovery
        // sockets one recvmsg at a time. While the application polls the user
        // sockets itself, the event loop leaves them alone. A participant
        // driven only by application-thread `step` calls has no reactor to
        // yield to, so it skips the clock read entirely.
        const app_polling = self.reactorRunning() and self.appPollingActive(types.monotonicNanos());
        self.poll_buf.clearRetainingCapacity();
        for ([_]transport.Socket{
            self.user_uc,
            self.user_uc6,
            self.user_mc,
            self.user_mc6,
            self.meta_uc,
            self.meta_uc6,
            self.meta_mc,
            self.meta_mc6,
        }, 0..) |socket, index| {
            if (app_polling and index < 2) continue;
            if (socket.fd >= 0) {
                self.poll_buf.append(self.gpa, .{ .fd = socket.fd, .events = posix.POLL.IN, .revents = 0 }) catch return false;
            }
        }
        if (self.wake_fd >= 0) {
            self.poll_buf.append(self.gpa, .{ .fd = self.wake_fd, .events = posix.POLL.IN, .revents = 0 }) catch return false;
        }
        if (self.tcp) |*tcp| {
            tcp.appendPollFds(&self.poll_buf) catch return false;
        }
        const ready = posix.poll(self.poll_buf.items, 0) catch return false;
        if (ready <= 0) return false;
        var got = false;
        for (self.poll_buf.items) |fd| {
            if ((fd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) == 0) continue;
            if (fd.fd == self.wake_fd) {
                if ((fd.revents & posix.POLL.IN) != 0) {
                    _ = self.drainWake();
                    self.flushAllPending();
                }
                continue;
            }
            if (self.tcp) |*tcp| {
                if (fd.fd == tcp.listenerFd()) {
                    tcp.acceptAll();
                    continue;
                }
                if (tcp.connForFd(fd.fd)) |conn| {
                    tcp.readAvailable(conn, self, onTcpMessage);
                    got = true;
                    continue;
                }
            }
            if (self.socketForFd(fd.fd)) |socket| {
                got = self.drainSocketNonBlocking(socket) or got;
            }
        }
        if (self.application_poll.callbacks_pending.swap(false, .acq_rel)) self.dispatchPendingReaderCallbacks();
        return got;
    }

    /// Poll the latency-critical data path: user unicast sockets and the
    /// coalescing wake event.
    fn drainUserData(self: *Participant) bool {
        var got = self.drainSocketNonBlocking(self.user_uc);
        if (self.user_uc6.fd >= 0) got = self.drainSocketNonBlocking(self.user_uc6) or got;
        if (self.drainWake()) self.flushAllPending();
        return got;
    }

    /// True while an application thread is actively polling the user sockets.
    /// The event loop yields those sockets for 1 ms after the last poll.
    fn appPollingActive(self: *Participant, now: i64) bool {
        return self.config.app_thread_data_poll and self.application_poll.active(now);
    }

    /// Receive a bounded user-unicast batch on the calling thread. Exclusive
    /// buffers support concurrent callers and remain separate from the
    /// reactor's buffers. Enabled through `Config.app_thread_data_poll`.
    pub fn pollUserData(self: *Participant) bool {
        if (!self.config.app_thread_data_poll) return false;
        return self.application_poll.receive(self, Participant.handleDatagram);
    }

    /// Drain one local-bus reader subscription on the calling thread. This
    /// removes the cross-thread handoff through the bus wake thread from the
    /// receive path, matching `pollUserData` for UDP. Enabled through
    /// `Config.app_thread_data_poll`.
    pub fn pollLocalReader(self: *Participant, reader: *LocalReader) local_bus_mod.ReaderPoll {
        if (!self.config.app_thread_data_poll) return .no_subscription;
        const bus = self.local_bus orelse return .no_subscription;
        const result = bus.pollReader(reader);
        if (result != .no_subscription) self.application_poll.claimLocalReader(reader);
        return result;
    }

    /// Number of user datagrams handled by application-thread polling.
    pub fn appPolledDatagrams(self: *const Participant) u64 {
        return self.application_poll.received.load(.monotonic);
    }

    fn onTcpMessage(ctx: *anyopaque, data: []const u8, peer: transport.Address) void {
        const self: *Participant = @ptrCast(@alignCast(ctx));
        self.handleDatagram(data, peer);
    }

    /// Discovery Server reply path: route by destination transport so TCP
    /// clients and IPv6 peers receive the relay traffic on the right socket.
    fn sendServerBytes(ctx: *anyopaque, dest: transport.Address, bytes: []const u8) void {
        const self: *Participant = @ptrCast(@alignCast(ctx));
        self.sendMeta(dest, bytes) catch {};
    }

    fn drainSocketNonBlocking(self: *Participant, socket: transport.Socket) bool {
        var got = false;
        while (true) {
            if (self.reactorRunning() and self.config.app_thread_data_poll and self.application_poll.enabled() and
                (socket.fd == self.user_uc.fd or (self.user_uc6.fd >= 0 and socket.fd == self.user_uc6.fd)) and
                self.application_poll.active(types.monotonicNanos())) return got;
            const n = socket.recvMany(self.recv_bufs) catch return got;
            if (n == 0) return got;
            got = true;
            for (self.recv_bufs[0..n]) |*buf| {
                self.handleDatagram(buf.data[0..buf.len], buf.src);
            }
            // A short batch means the socket is drained for now; datagrams
            // that arrive later are picked up by the next drain pass. Avoids
            // an extra EAGAIN syscall on the one-sample latency path.
            if (n < self.recv_bufs.len) return got;
        }
    }

    /// Low-latency step: busy-poll the sockets for `spin_us` microseconds
    /// before falling back to blocking poll. Useful for real-time loops.
    pub fn stepSpin(self: *Participant, timeout_ms: i32, spin_us: u64) Error!void {
        const spin_end = types.monotonicNanos() + @as(i64, @intCast(spin_us)) * 1000;
        while (types.monotonicNanos() < spin_end) {
            if (self.drainAll()) break;
            std.atomic.spinLoopHint();
        }
        try self.step(timeout_ms);
    }

    fn socketForFd(self: *Participant, fd: i32) ?transport.Socket {
        if (fd == self.meta_mc.fd) return self.meta_mc;
        if (fd == self.meta_uc.fd) return self.meta_uc;
        if (fd == self.user_mc.fd) return self.user_mc;
        if (fd == self.user_uc.fd) return self.user_uc;
        if (fd == self.user_uc6.fd) return self.user_uc6;
        if (fd == self.meta_uc6.fd) return self.meta_uc6;
        if (fd == self.meta_mc6.fd) return self.meta_mc6;
        if (fd == self.user_mc6.fd) return self.user_mc6;
        return null;
    }

    /// Convert a UDPv4/UDPv6/TCP locator into a transport address.
    fn addressForLocator(self: *Participant, locator: types.Locator) ?transport.Address {
        const kind: transport.Address.Kind = if (locator.isTcp()) .tcp else .udp;
        const logical: u16 = if (locator.isTcp() and self.config.tcp_dialect == .fastdds)
            locator.logicalPort()
        else
            0;
        if (locator.ip4Any()) |ip| return .{
            .kind = kind,
            .ip = ip,
            .port = locator.portU16(),
            .logical_port = logical,
        };
        if (locator.ip6Any()) |ip| return .{
            .kind = kind,
            .family = .v6,
            .ip6 = ip,
            .port = locator.portU16(),
            .logical_port = logical,
            // Link-local destinations need a zone; the participant's
            // configured IPv6 interface is the only one it uses.
            .scope_id = if ((ip[0] == 0xfe) and ((ip[1] & 0xc0) == 0x80)) self.ipv6_interface_index else 0,
        };
        return null;
    }

    fn locatorFromAddress(self: *Participant, addr: transport.Address) types.Locator {
        if (addr.family == .v6) {
            if (addr.kind == .tcp and self.config.tcp_dialect == .fastdds)
                return types.Locator.tcpV6Ports(addr.ip6, addr.port, addr.logical_port);
            return if (addr.kind == .tcp)
                types.Locator.tcpV6(addr.ip6, addr.port)
            else
                types.Locator.udpV6(addr.ip6, addr.port);
        }
        if (addr.kind == .tcp and self.config.tcp_dialect == .fastdds)
            return types.Locator.tcpV4Ports(addr.ip, addr.port, addr.logical_port);
        return if (addr.kind == .tcp)
            types.Locator.tcpV4(addr.ip, addr.port)
        else
            types.Locator.udpV4(addr.ip, addr.port);
    }

    /// TCP locator advertised by this participant. FastDDS needs the logical
    /// port of the matching builtin/user endpoint in the port field.
    fn tcpLocator(self: *Participant, logical: u16) ?types.Locator {
        const tcp = if (self.tcp) |*t| t else return null;
        if (self.config.tcp_dialect == .fastdds)
            return types.Locator.tcpV4Ports(self.local_ip, tcp.listen_port, logical);
        return types.Locator.tcpV4(self.local_ip, tcp.listen_port);
    }

    /// Destination for a direct reply to `prefix`. A FastDDS message arrives
    /// on one of *our* logical ports, which is not the port the peer accepts
    /// replies on; resolve the peer's advertised locator instead.
    fn replyDest(
        self: *Participant,
        prefix: types.GuidPrefix,
        src: transport.Address,
        metatraffic: bool,
    ) transport.Address {
        if (src.kind != .tcp) return src;
        self.mutex.lock();
        const peer = self.participants.get(prefix);
        self.mutex.unlock();
        if (peer) |entry| {
            const locator = if (metatraffic)
                (entry.metatraffic_unicast_tcp orelse entry.metatraffic_unicast orelse entry.metatraffic_unicast_v6)
            else
                (entry.default_unicast_tcp orelse entry.default_unicast orelse entry.default_unicast_v6);
            if (locator) |l| {
                if (self.addressForLocator(l)) |addr| return addr;
            }
        }
        return src;
    }

    fn transformFor(kind: security_governance.ProtectionKind) ?sec_crypto.TransformKind {
        return switch (kind) {
            .none => null,
            .sign, .sign_with_origin_authentication => .aes256_gmac,
            .encrypt, .encrypt_with_origin_authentication => .aes256_gcm,
        };
    }

    /// Verify a local governance/permissions document when it is
    /// S/MIME-signed; plain operator-provided XML is accepted unchanged.
    fn verifyLocalDocument(
        gpa: std.mem.Allocator,
        input: []const u8,
        ca_der: []const u8,
    ) ![]u8 {
        const signed = std.mem.indexOf(u8, input, "multipart/signed") != null or
            std.mem.indexOf(u8, input, "BEGIN PKCS7") != null;
        if (!signed) return gpa.dupe(u8, input);
        return security_signed_document.verifySignedDocument(gpa, input, ca_der);
    }

    fn wallClockSeconds() i64 {
        var ts: std.posix.timespec = undefined;
        if (std.posix.system.clock_gettime(std.posix.CLOCK.REALTIME, &ts) != 0) return 0;
        return @intCast(ts.sec);
    }

    /// Seed a PRNG from the kernel entropy source.
    fn osRandom() std.Random.DefaultPrng {
        var seed: [8]u8 = undefined;
        _ = std.os.linux.getrandom(&seed, seed.len, 0);
        return std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
    }

    /// Pick the user-unicast socket for a destination address family.
    fn userSocketFor(self: *Participant, dest: transport.Address) *transport.Socket {
        if (dest.family == .v6 and self.user_uc6.fd >= 0) return &self.user_uc6;
        return &self.user_uc;
    }

    fn handleDatagram(self: *Participant, data: []const u8, src: transport.Address) void {
        _ = self.reactor_rx.fetchAdd(1, .monotonic);
        // `begin` initializes the batch fields; the large request array stays
        // undefined so a datagram does not pay a 2.7 KiB memset up front.
        var feedback_batch: datagram_feedback.Batch = undefined;
        const collect_feedback = datagram_feedback.required(data) and feedback_batch.begin(self);
        defer if (collect_feedback) {
            feedback_batch.end();
            for (feedback_batch.requests[0..feedback_batch.count]) |request| datagram_feedback.send(self, request, DatagramFeedbackOps);
        };
        if (self.config.debug_packets) {
            std.debug.print("rx {f} len={d}: ", .{ src, data.len });
            for (data) |b| std.debug.print("{x:0>2}", .{b});
            std.debug.print("\n", .{});
        }
        if (data.len > wire.HEADER_SIZE and data[wire.HEADER_SIZE] == sec_crypto.smid_srtps_prefix) {
            const srtps_prefix = types.GuidPrefix{ .bytes = data[8..20].* };
            self.mutex.lock();
            const key = self.remote_participant_keys.get(srtps_prefix);
            self.mutex.unlock();
            const material = key orelse return;
            const plain = security_endpoint.decodeRtpsMessage(self.gpa, &material, data) catch return;
            defer self.gpa.free(plain);
            self.handleDatagram(plain, src);
            return;
        }
        var msg = wire.Message.parse(data) catch return;
        const source_prefix = msg.header.guid_prefix;
        var dst: types.GuidPrefix = types.GuidPrefix.unknown;
        var source_timestamp: types.Timestamp = .{};
        const rx_now = types.monotonicNanos();
        var delivery_batch: DeliveryBatch = .{};
        defer delivery_batch.flush(self);
        while (msg.next() catch return) |sub| {
            // Handlers below take the participant mutex themselves, so a
            // pending batched run must be released before they run.
            if (delivery_batch.locked and sub.kind != .data and sub.kind != .info_ts and
                sub.kind != .info_dst and sub.kind != .info_src and sub.kind != .pad)
            {
                delivery_batch.flush(self);
            }
            switch (sub.kind) {
                .info_dst => {
                    const view = wire.InfoDstView.parse(sub) catch continue;
                    dst = view.guid_prefix;
                },
                .info_ts => {
                    const view = wire.InfoTimestampView.parse(sub) catch continue;
                    if (view.timestamp) |timestamp| source_timestamp = timestamp;
                },
                .info_src => {
                    const view = wire.InfoSrcView.parse(sub) catch continue;
                    if (!view.guid_prefix.eql(source_prefix)) return;
                },
                .sec_prefix => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    if (self.security == null) continue;
                    if (data.len < sub.offset + 4 + sec_crypto.crypto_header_size) continue;
                    const encoded = data[sub.offset..];
                    const header = sec_crypto.CryptoHeader.decode(encoded[4..][0..sec_crypto.crypto_header_size]) catch continue;
                    var plaintext: []u8 = undefined;
                    if (header.transform_id == 0) {
                        // Builtin secure endpoints use the participant
                        // key-exchange material.
                        const security_ctx = &self.security.?;
                        const kx = security_ctx.keyExchangeMaterial(source_prefix) orelse continue;
                        const decoded = security_endpoint.decodeVolatileSubmessage(self.gpa, &kx, encoded) catch continue;
                        plaintext = decoded.plaintext;
                    } else {
                        // User/secure-discovery writers are identified by the
                        // sender key id carried in their crypto tokens.
                        var material: ?security_endpoint.KeyMaterial = null;
                        self.mutex.lock();
                        var key_it = self.remote_writer_keys.iterator();
                        while (key_it.next()) |entry| {
                            if (!entry.key_ptr.prefix.eql(source_prefix)) continue;
                            const key = entry.value_ptr.message orelse continue;
                            if (key.sender_key_id != header.transform_id) continue;
                            material = key;
                            break;
                        }
                        if (material == null) {
                            // Control submessages (ACKNACK) are protected with
                            // the remote reader's key material.
                            var reader_it = self.remote_reader_keys.iterator();
                            while (reader_it.next()) |entry| {
                                if (!entry.key_ptr.prefix.eql(source_prefix)) continue;
                                if (entry.value_ptr.sender_key_id != header.transform_id) continue;
                                material = entry.value_ptr.*;
                                break;
                            }
                        }
                        self.mutex.unlock();
                        const km = material orelse continue;
                        var receiver: ?sec_crypto.ReceiverKey = null;
                        if (km.has_receiver_specific) {
                            const session_id = sec_crypto.ivSessionId(&header.iv);
                            receiver = .{
                                .key_id = km.receiver_specific_key_id,
                                .key = sec_crypto.deriveReceiverKey(
                                    &km.master_receiver_specific_key,
                                    &km.master_salt,
                                    session_id,
                                    header.transform_kind,
                                ),
                            };
                        }
                        const decoded = security_endpoint.decodeProtectedSubmessage(self.gpa, &km, encoded, receiver) catch continue;
                        plaintext = decoded.plaintext;
                    }
                    defer self.gpa.free(plaintext);
                    self.redispatchSubmessage(plaintext, src, source_prefix);
                },
                .data => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.DataView.parse(sub) catch continue;
                    // Unsecured user DATA stays inside the batch; every other
                    // handler locks the participant mutex itself.
                    if (!view.writer_id.isBuiltin() and self.security == null) {
                        self.handleUserDataBatched(view, src, source_prefix, source_timestamp, rx_now, &delivery_batch);
                        continue;
                    }
                    if (delivery_batch.locked) delivery_batch.flush(self);
                    if (view.writer_id.eql(TL_REQUEST_WRITER)) {
                        self.handleTypeLookupRequest(view, src, source_prefix);
                    } else if (view.writer_id.eql(TL_REPLY_WRITER)) {
                        self.handleTypeLookupReply(view, src, source_prefix);
                    } else if (view.writer_id.eql(types.EntityId.spdp_writer)) {
                        if (self.ds_server) |server| {
                            _ = server.onData(&self.meta_uc, view, src, source_prefix);
                        } else {
                            self.handleSpdp(view, src, source_prefix, false);
                        }
                    } else if (view.writer_id.eql(types.EntityId.spdp_secure_writer)) {
                        self.handleSpdp(view, src, source_prefix, true);
                    } else if (view.writer_id.eql(types.EntityId.sedp_publications_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_writer) or
                        view.writer_id.eql(types.EntityId.sedp_publications_secure_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
                    {
                        if (self.ds_server) |server| {
                            _ = server.onData(&self.meta_uc, view, src, source_prefix);
                        } else {
                            self.handleSedpData(view, src, source_prefix);
                        }
                    } else if (view.writer_id.eql(types.EntityId.participant_message_writer) or
                        view.writer_id.eql(types.EntityId.participant_message_secure_writer))
                    {
                        self.handleParticipantMessage(view);
                    } else if (view.writer_id.eql(types.EntityId.stateless_message_writer)) {
                        self.handleStatelessMessage(view, src, source_prefix);
                    } else if (view.writer_id.eql(types.EntityId.volatile_secure_writer)) {
                        self.handleVolatileSecureMessage(view, src, source_prefix);
                    } else {
                        self.handleUserData(view, src, source_prefix, source_timestamp, rx_now);
                    }
                },
                .data_frag => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.DataFragView.parse(sub) catch continue;
                    if (view.writer_id.eql(types.EntityId.stateless_message_writer)) {
                        self.handleStatelessFragment(view, src, source_prefix);
                    } else {
                        self.handleDataFrag(view, src, source_prefix);
                    }
                },
                .heartbeat_frag => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.HeartbeatFragView.parse(sub) catch continue;
                    if (view.writer_id.eql(types.EntityId.stateless_message_writer)) continue;
                    self.handleHeartbeatFrag(view, src, source_prefix);
                },
                .nack_frag => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.NackFragView.parse(sub) catch continue;
                    self.handleNackFrag(view, src, source_prefix);
                },
                .gap => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.GapView.parse(sub) catch continue;
                    if (self.ds_server) |server| {
                        if (server.onGap(&self.meta_uc, view, src, source_prefix)) continue;
                    }
                    if (view.writer_id.eql(types.EntityId.spdp_writer)) {
                        self.handleSpdpServerGap(view, src, source_prefix);
                    } else {
                        self.handleUserGap(view, src, source_prefix);
                    }
                },
                .heartbeat => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.HeartbeatView.parse(sub) catch continue;
                    if (view.writer_id.eql(TL_REQUEST_WRITER)) {
                        self.handleTypeLookupHeartbeat(view, src, source_prefix);
                    } else if (view.writer_id.eql(TL_REPLY_WRITER)) {
                        self.handleTypeLookupReplyHeartbeat(view, src, source_prefix);
                    } else if (view.writer_id.eql(types.EntityId.sedp_publications_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_writer) or
                        view.writer_id.eql(types.EntityId.sedp_publications_secure_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
                    {
                        if (self.ds_server) |server| {
                            _ = server.onHeartbeat(&self.meta_uc, view, src, source_prefix);
                        } else {
                            self.handleSedpHeartbeat(view, src, source_prefix);
                        }
                    } else if (view.writer_id.eql(types.EntityId.spdp_writer)) {
                        if (self.ds_server) |server| {
                            _ = server.onHeartbeat(&self.meta_uc, view, src, source_prefix);
                        } else {
                            self.handleSpdpServerHeartbeat(view, src, source_prefix);
                        }
                    } else if (view.writer_id.eql(types.EntityId.spdp_secure_writer)) {
                        self.handleSpdpHeartbeat(view, src, source_prefix);
                    } else {
                        self.handleUserHeartbeat(view, src, source_prefix);
                    }
                },
                .acknack => {
                    if (!dst.eql(types.GuidPrefix.unknown) and !dst.eql(self.guid_prefix)) continue;
                    const view = wire.AckNackView.parse(sub) catch continue;
                    if (self.ds_server) |server| {
                        if (server.onAckNack(&self.meta_uc, view, src, source_prefix)) continue;
                    }
                    if (view.writer_id.eql(TL_REPLY_WRITER)) {
                        self.handleTypeLookupAckNack(view, src, source_prefix);
                    } else if (view.writer_id.eql(TL_REQUEST_WRITER)) {
                        self.handleTypeLookupRequestAckNack(view, src, source_prefix);
                    } else if (view.writer_id.eql(types.EntityId.spdp_secure_writer)) {
                        // Secure SPDP keeps no history; periodic announcements
                        // provide retransmission.
                    } else if (view.writer_id.eql(types.EntityId.sedp_publications_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_writer) or
                        view.writer_id.eql(types.EntityId.sedp_publications_secure_writer) or
                        view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
                    {
                        self.handleAckNack(view, src, source_prefix);
                    } else {
                        self.handleUserAckNack(view, src, source_prefix);
                    }
                },
                else => {},
            }
        }
    }

    fn handleSpdp(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
        secure: bool,
    ) void {
        // A Discovery Server client receives PDP data over the server's
        // reliable SPDP writer. FastDDS only relays a participant's SEDP data
        // to a client after that client acknowledges the PDP changes, so the
        // SPDP reader must acknowledge everything it receives.
        if (!secure) self.ackSpdpServerData(source_prefix, view.sn);
        const dispose = spdp.parseDispose(view.inline_qos, view.endian) catch false;
        if (dispose) {
            var prefix: ?types.GuidPrefix = null;
            if (view.payload.len >= cdr.ENCAPSULATION_SIZE) {
                if (spdp.parseParticipantData(view.payload)) |parsed| {
                    if (parsed.has_participant_guid) prefix = parsed.guid_prefix;
                } else |_| {}
            }
            if (prefix == null) {
                // Key-only dispose: the participant GUID travels in the
                // inline key hash.
                if (endpointGuidFromInlineQos(view.inline_qos, view.endian)) |guid| prefix = guid.prefix;
            }
            if (prefix) |peer_prefix| {
                if (peer_prefix.eql(self.guid_prefix)) return;
                // After authentication, participant deletion is only
                // accepted over DCPSParticipantsSecure.
                if (secure) {
                    if (!peer_prefix.eql(source_prefix)) return;
                    if (!self.peerAuthenticated(peer_prefix)) return;
                } else if (self.peerAuthenticated(peer_prefix)) {
                    return;
                }
                var discovery_info: ?ParticipantDiscoveryInfo = null;
                self.mutex.lock();
                if (self.participants.getPtr(peer_prefix)) |peer| {
                    discovery_info = discoveryInfo(peer, false);
                    self.notifyBuiltinParticipantLocked(peer, false);
                }
                self.removeEndpointsForParticipantLocked(peer_prefix);
                self.dropParticipantPropertiesLocked(peer_prefix);
                _ = self.participants.remove(peer_prefix);
                self.mutex.unlock();
                if (discovery_info) |info| self.notifyParticipantDiscovery(info);
                if (self.security) |*security| security.dropPeer(peer_prefix);
            }
            return;
        }
        if (view.payload.len == 0) return;
        const parsed = spdp.parseParticipantData(view.payload) catch return;
        if (!parsed.has_participant_guid) return;
        if (parsed.guid_prefix.eql(self.guid_prefix)) return;

        // RTPS 2.5 §9.6.4.11: a payload with an unrecognized incompatible
        // PID cannot be used. Domain tags must match exactly; an absent
        // domain id means the sender is in the local domain.
        const tag_matches = std.mem.eql(u8, parsed.domain_tag, self.config.domain_tag);
        const domain_matches = !parsed.has_domain_id or parsed.domain_id == self.config.domain_id;
        if (parsed.has_incompatible_param or !tag_matches or !domain_matches) {
            self.mutex.lock();
            self.incompatible_prefixes.put(self.gpa, parsed.guid_prefix, {}) catch {};
            self.mutex.unlock();
            return;
        }

        if (secure) {
            // Secure participant data must come from the authenticated peer
            // whose prefix it claims.
            if (!parsed.guid_prefix.eql(source_prefix)) return;
            if (!self.peerAuthenticated(parsed.guid_prefix)) return;
        } else if (self.peerAuthenticated(parsed.guid_prefix)) {
            // Spec 7.4.1.6: after authentication, ParticipantBuiltinTopicData
            // changes from the plain DCPSParticipants topic are ignored; the
            // messages may still renew the remote participant lease.
            self.mutex.lock();
            if (self.participants.getPtr(parsed.guid_prefix)) |peer| {
                peer.last_seen_ns = types.monotonicNanos();
            }
            self.mutex.unlock();
            return;
        }

        var discovery_info: ?ParticipantDiscoveryInfo = null;
        self.mutex.lock();
        _ = self.incompatible_prefixes.remove(parsed.guid_prefix);
        if (self.ignored_prefixes.contains(parsed.guid_prefix)) {
            self.mutex.unlock();
            return;
        }
        const result = self.participants.getOrPut(self.gpa, parsed.guid_prefix) catch {
            self.mutex.unlock();
            return;
        };
        const is_new = !result.found_existing;
        if (is_new) {
            // AutoHashMap leaves the value uninitialized; apply the struct
            // defaults (security counters, buffers, leases) explicitly.
            result.value_ptr.* = .{
                .guid_prefix = parsed.guid_prefix,
                .lease_duration = parsed.lease_duration,
                .builtin_endpoints = parsed.builtin_endpoints,
            };
        }
        const now_ns = types.monotonicNanos();
        const should_reply = is_new or (now_ns - result.value_ptr.last_reply_ns >= std.time.ns_per_s);
        if (should_reply) result.value_ptr.last_reply_ns = now_ns;
        var entry = result.value_ptr;
        entry.guid_prefix = parsed.guid_prefix;
        entry.lease_duration = parsed.lease_duration;
        entry.builtin_endpoints = parsed.builtin_endpoints;
        entry.metatraffic_unicast = parsed.metatraffic_unicast;
        entry.metatraffic_unicast_v6 = parsed.metatraffic_unicast_v6;
        entry.metatraffic_unicast_tcp = parsed.metatraffic_unicast_tcp;
        entry.metatraffic_multicast = parsed.metatraffic_multicast;
        entry.metatraffic_multicast_v6 = parsed.metatraffic_multicast_v6;
        entry.default_unicast = parsed.default_unicast;
        entry.default_unicast_v6 = parsed.default_unicast_v6;
        entry.default_unicast_tcp = parsed.default_unicast_tcp;
        entry.default_multicast = parsed.default_multicast;
        entry.default_multicast_v6 = parsed.default_multicast_v6;
        entry.metatraffic_unicast_all = parsed.metatraffic_unicast_all;
        entry.metatraffic_unicast_all_count = parsed.metatraffic_unicast_all_count;
        entry.default_unicast_all = parsed.default_unicast_all;
        entry.default_unicast_all_count = parsed.default_unicast_all_count;
        if (entry.metatraffic_unicast == null and entry.metatraffic_unicast_v6 == null and
            entry.metatraffic_unicast_tcp == null and src.kind == .tcp and
            self.config.tcp_dialect == .cyclone)
        {
            // CycloneDDS TCP peers without a published listener (client-only)
            // are reachable on the connection the SPDP arrived on. FastDDS
            // peers always publish a physical/logical locator pair.
            entry.metatraffic_unicast_tcp = self.locatorFromAddress(src);
        }
        if (entry.default_unicast == null and entry.default_unicast_v6 == null and
            entry.default_unicast_tcp == null and src.kind == .tcp and
            self.config.tcp_dialect == .cyclone)
        {
            entry.default_unicast_tcp = self.locatorFromAddress(src);
        }
        entry.last_seen_ns = types.monotonicNanos();
        const copy_len = @min(parsed.name.len, entry.name_buf.len);
        @memcpy(entry.name_buf[0..copy_len], parsed.name[0..copy_len]);
        entry.name_len = copy_len;
        const user_len = @min(parsed.user_data.len, entry.user_data_buf.len);
        @memcpy(entry.user_data_buf[0..user_len], parsed.user_data[0..user_len]);
        entry.user_data_len = user_len;
        entry.security_info = parsed.security_info;
        entry.has_security_info = parsed.has_security_info;
        self.updateParticipantPropertiesLocked(parsed.guid_prefix, parsed.properties_raw, view.endian);
        if (secure) self.spdp_secure_rx_count +%= 1;
        if (is_new) {
            discovery_info = discoveryInfo(entry, true);
            self.notifyBuiltinParticipantLocked(entry, true);
            self.registerSedpPeerLocked(parsed.guid_prefix);
        }
        // Reply on the same address family the announcement arrived on so a
        // dual-stack peer does not fall back to IPv4 unicast after IPv6
        // multicast discovery.
        const peer_meta = if (src.family == .v6)
            (entry.metatraffic_unicast_v6 orelse entry.metatraffic_unicast orelse entry.metatraffic_unicast_tcp)
        else
            (self.preferredPeerLocator(
                entry.metatraffic_unicast_all[0..entry.metatraffic_unicast_all_count],
                src,
                entry.metatraffic_unicast orelse entry.metatraffic_unicast_tcp,
            ) orelse entry.metatraffic_unicast_v6);
        // A peer that advertised no usable locator is still reachable on the
        // address it announced from.
        const reply_meta = peer_meta orelse self.locatorFromAddress(src);
        self.mutex.unlock();
        if (discovery_info) |info| self.notifyParticipantDiscovery(info);
        if (is_new) self.announceRetiredWriters();

        if (self.security) |*security| {
            if (parsed.has_identity_token) {
                security.onParticipantDiscovered(parsed.guid_prefix, parsed.identity_token) catch {};
                while (security.popOutbound()) |out_const| {
                    var out = out_const;
                    defer out.deinit(self.gpa);
                    if (self.addressForLocator(reply_meta)) |dest| {
                        self.sendStatelessMessage(
                            dest,
                            out.destination,
                            out.sn,
                            out.payload,
                        ) catch {};
                    }
                }
            }
        }

        if (should_reply) {
            if (self.discoveryServerAddress(parsed.guid_prefix) != null) {
                // The Discovery Server itself: hand it our endpoint data so it
                // can relay it to the other clients. Periodic SPDP replies
                // only carry heartbeats; replaying the whole SEDP history once
                // per second floods large domains.
                self.sendSedpToPeer(reply_meta, parsed.guid_prefix, is_new);
                self.sendPmdToPeer(reply_meta, parsed.guid_prefix);
            } else if (self.config.discovery_servers.len == 0) {
                // Plain peer-to-peer discovery. In Discovery Server mode the
                // relayed peers ignore direct discovery traffic, and a direct
                // SPDP would lack the sample identity the server requires.
                self.announceToLocator(reply_meta) catch {};
                self.sendSedpToPeer(reply_meta, parsed.guid_prefix, is_new);
                self.sendPmdToPeer(reply_meta, parsed.guid_prefix);
            }
        }
    }

    fn peerAuthenticated(self: *Participant, prefix: types.GuidPrefix) bool {
        const security = if (self.security) |*context| context else return false;
        return security.isAuthenticated(prefix);
    }

    /// Acknowledge secure SPDP heartbeats so the remote reliable writer stops
    /// retransmitting. The ACKNACK is protected with our DCPSParticipantsSecure
    /// reader key material.
    fn handleSpdpHeartbeat(
        self: *Participant,
        view: wire.HeartbeatView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        if (!self.peerAuthenticated(prefix)) return;
        const reader = if (self.spdp_secure_reader) |*state| state else return;
        const last = view.last_sn.toI64();
        const first = view.first_sn.toI64();
        // Nothing is missing: base points just past the last available sample.
        const base = if (last >= first) last + 1 else first;
        var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(base));
        self.mutex.lock();
        self.spdp_secure_ack_count +%= 1;
        const count = self.spdp_secure_ack_count;
        self.mutex.unlock();

        var sub_buf: std.ArrayList(u8) = .empty;
        defer sub_buf.deinit(self.gpa);
        var sub = wire.Builder.initSubmessages(self.gpa, &sub_buf, .little) catch return;
        sub.addAckNack(
            types.EntityId.spdp_secure_reader,
            types.EntityId.spdp_secure_writer,
            &set,
            count,
            true,
        ) catch return;
        var prng = osRandom();
        const protected = security_endpoint.protectWithKeyMaterial(
            self.gpa,
            &reader.material,
            sub_buf.items,
            prng.random(),
        ) catch return;
        defer self.gpa.free(protected);

        var msg_buf: std.ArrayList(u8) = .empty;
        defer msg_buf.deinit(self.gpa);
        var builder = wire.Builder.init(self.gpa, &msg_buf, self.guid_prefix, .little) catch return;
        builder.addInfoDst(prefix) catch return;
        builder.addInfoTimestamp(types.Timestamp.now()) catch return;
        msg_buf.appendSlice(self.gpa, protected) catch return;
        const dest = self.replyDest(prefix, src, true);
        self.transmit(self.metaSocketFor(dest), dest, prefix, msg_buf.items, true) catch {};
    }

    // -----------------------------------------------------------------
    // Local endpoints
    // -----------------------------------------------------------------

    /// DDS `create_publisher`.
    pub fn createPublisher(self: *Participant, publisher_qos: PublisherQos) Error!*Publisher {
        return self.createPublisherWithListener(publisher_qos, null);
    }

    /// DDS `create_publisher` with a PublisherListener.
    pub fn createPublisherWithListener(
        self: *Participant,
        publisher_qos: PublisherQos,
        listener: ?PublisherListener,
    ) Error!*Publisher {
        const publisher = try self.gpa.create(Publisher);
        errdefer self.gpa.destroy(publisher);
        const partition = try self.gpa.dupe(u8, publisher_qos.partition);
        errdefer if (partition.len != 0) self.gpa.free(partition);
        const group_data = try self.gpa.dupe(u8, publisher_qos.group_data);
        errdefer if (group_data.len != 0) self.gpa.free(group_data);
        var qos_copy = publisher_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        publisher.* = .{
            .participant = self,
            .qos = qos_copy,
            .partition_owned = partition,
            .group_data_owned = group_data,
            .listener = listener,
        };
        self.mutex.lock();
        publisher.handle = self.nextEntityHandleLocked(3);
        self.publishers.append(self.gpa, publisher) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();
        return publisher;
    }

    /// DDS `delete_publisher`. Fails while it still contains writers.
    pub fn deletePublisher(self: *Participant, publisher: *Publisher) Error!void {
        self.mutex.lock();
        if (publisher.writers.items.len != 0) {
            self.mutex.unlock();
            return error.ContainsEntities;
        }
        for (self.publishers.items, 0..) |candidate, i| {
            if (candidate == publisher) {
                _ = self.publishers.swapRemove(i);
                break;
            }
        }
        self.mutex.unlock();
        publisher.deinit(self.gpa);
    }

    /// DDS `create_subscriber`.
    pub fn createSubscriber(self: *Participant, subscriber_qos: SubscriberQos) Error!*Subscriber {
        return self.createSubscriberWithListener(subscriber_qos, null);
    }

    /// DDS `create_subscriber` with a SubscriberListener.
    pub fn createSubscriberWithListener(
        self: *Participant,
        subscriber_qos: SubscriberQos,
        listener: ?SubscriberListener,
    ) Error!*Subscriber {
        const subscriber = try self.gpa.create(Subscriber);
        errdefer self.gpa.destroy(subscriber);
        const partition = try self.gpa.dupe(u8, subscriber_qos.partition);
        errdefer if (partition.len != 0) self.gpa.free(partition);
        const group_data = try self.gpa.dupe(u8, subscriber_qos.group_data);
        errdefer if (group_data.len != 0) self.gpa.free(group_data);
        var qos_copy = subscriber_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        subscriber.* = .{
            .participant = self,
            .qos = qos_copy,
            .partition_owned = partition,
            .group_data_owned = group_data,
            .listener = listener,
        };
        self.mutex.lock();
        subscriber.handle = self.nextEntityHandleLocked(4);
        self.subscribers.append(self.gpa, subscriber) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();
        return subscriber;
    }

    /// DDS `delete_subscriber`. Fails while it still contains readers.
    pub fn deleteSubscriber(self: *Participant, subscriber: *Subscriber) Error!void {
        self.mutex.lock();
        if (subscriber.readers.items.len != 0) {
            self.mutex.unlock();
            return error.ContainsEntities;
        }
        for (self.subscribers.items, 0..) |candidate, i| {
            if (candidate == subscriber) {
                _ = self.subscribers.swapRemove(i);
                break;
            }
        }
        self.mutex.unlock();
        subscriber.deinit(self.gpa);
    }

    /// Synthetic DDS instance handle for entities without RTPS GUIDs. The
    /// participant mutex must be held.
    fn nextEntityHandleLocked(self: *Participant, kind: u8) [16]u8 {
        self.next_local_handle +%= 1;
        var out = [_]u8{0} ** 16;
        @memcpy(out[0..12], &self.guid_prefix.bytes);
        out[12] = kind;
        std.mem.writeInt(u24, out[13..16], @truncate(self.next_local_handle), .little);
        return out;
    }

    /// DDS `contains_entity`: true when `handle` belongs to a live local
    /// entity (topic, content-filtered topic, publisher, subscriber, writer,
    /// reader or builtin reader).
    pub fn containsEntity(self: *Participant, handle: [16]u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        var topic_it = self.topics.valueIterator();
        while (topic_it.next()) |topic| {
            if (std.mem.eql(u8, &topic.*.handle, &handle)) return true;
        }
        var cft_it = self.content_filtered_topics.valueIterator();
        while (cft_it.next()) |cft| {
            if (std.mem.eql(u8, &cft.*.handle, &handle)) return true;
        }
        var mt_it = self.multi_topics.valueIterator();
        while (mt_it.next()) |mt| {
            if (std.mem.eql(u8, &mt.*.handle, &handle)) return true;
        }
        for (self.publishers.items) |publisher| {
            if (std.mem.eql(u8, &publisher.handle, &handle)) return true;
        }
        for (self.subscribers.items) |subscriber| {
            if (std.mem.eql(u8, &subscriber.handle, &handle)) return true;
        }
        for (self.writers.items) |writer| {
            if (writer.retired) continue;
            const writer_handle = writer.guid.toBytes();
            if (std.mem.eql(u8, &writer_handle, &handle)) return true;
        }
        for (self.readers.items) |reader| {
            const reader_handle = reader.guid.toBytes();
            if (std.mem.eql(u8, &reader_handle, &handle)) return true;
        }
        for (self.builtin_readers.items) |reader| {
            if (std.mem.eql(u8, &reader.handle, &handle)) return true;
        }
        return false;
    }

    /// DDS `get_default_topic_qos`.
    pub fn getDefaultTopicQos(self: *Participant) TopicQos {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.default_topic_qos;
    }

    /// DDS `set_default_topic_qos`; affects subsequent `createTopicDefault`
    /// calls.
    pub fn setDefaultTopicQos(self: *Participant, new_qos: TopicQos) Error!void {
        const data_copy = try self.gpa.dupe(u8, new_qos.topic_data);
        self.mutex.lock();
        if (self.default_topic_data_owned.len != 0) self.gpa.free(self.default_topic_data_owned);
        self.default_topic_data_owned = data_copy;
        var qos_copy = new_qos;
        qos_copy.topic_data = data_copy;
        self.default_topic_qos = qos_copy;
        self.mutex.unlock();
    }

    /// DDS `create_topic` with `TOPIC_QOS_DEFAULT`.
    pub fn createTopicDefault(self: *Participant, name: []const u8, type_name: []const u8) Error!*Topic {
        return self.createTopic(name, type_name, self.getDefaultTopicQos());
    }

    /// DDS `get_default_publisher_qos`.
    pub fn getDefaultPublisherQos(self: *Participant) PublisherQos {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.default_publisher_qos;
    }

    /// DDS `set_default_publisher_qos`; affects subsequent
    /// `createPublisherDefault` calls.
    pub fn setDefaultPublisherQos(self: *Participant, new_qos: PublisherQos) Error!void {
        const partition = try self.gpa.dupe(u8, new_qos.partition);
        errdefer if (partition.len != 0) self.gpa.free(partition);
        const group_data = try self.gpa.dupe(u8, new_qos.group_data);
        errdefer if (group_data.len != 0) self.gpa.free(group_data);
        self.mutex.lock();
        if (self.default_publisher_partition_owned.len != 0) self.gpa.free(self.default_publisher_partition_owned);
        if (self.default_publisher_group_data_owned.len != 0) self.gpa.free(self.default_publisher_group_data_owned);
        self.default_publisher_partition_owned = partition;
        self.default_publisher_group_data_owned = group_data;
        var qos_copy = new_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        self.default_publisher_qos = qos_copy;
        self.mutex.unlock();
    }

    /// DDS `create_publisher` with `PUBLISHER_QOS_DEFAULT`.
    pub fn createPublisherDefault(self: *Participant) Error!*Publisher {
        self.mutex.lock();
        const defaults = self.default_publisher_qos;
        const partition = self.gpa.dupe(u8, defaults.partition) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        const group_data = self.gpa.dupe(u8, defaults.group_data) catch {
            if (partition.len != 0) self.gpa.free(partition);
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();
        defer if (partition.len != 0) self.gpa.free(partition);
        defer if (group_data.len != 0) self.gpa.free(group_data);
        var qos_copy = defaults;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        return self.createPublisher(qos_copy);
    }

    /// DDS `get_default_subscriber_qos`.
    pub fn getDefaultSubscriberQos(self: *Participant) SubscriberQos {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.default_subscriber_qos;
    }

    /// DDS `set_default_subscriber_qos`; affects subsequent
    /// `createSubscriberDefault` calls.
    pub fn setDefaultSubscriberQos(self: *Participant, new_qos: SubscriberQos) Error!void {
        const partition = try self.gpa.dupe(u8, new_qos.partition);
        errdefer if (partition.len != 0) self.gpa.free(partition);
        const group_data = try self.gpa.dupe(u8, new_qos.group_data);
        errdefer if (group_data.len != 0) self.gpa.free(group_data);
        self.mutex.lock();
        if (self.default_subscriber_partition_owned.len != 0) self.gpa.free(self.default_subscriber_partition_owned);
        if (self.default_subscriber_group_data_owned.len != 0) self.gpa.free(self.default_subscriber_group_data_owned);
        self.default_subscriber_partition_owned = partition;
        self.default_subscriber_group_data_owned = group_data;
        var qos_copy = new_qos;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        self.default_subscriber_qos = qos_copy;
        self.mutex.unlock();
    }

    /// DDS `create_subscriber` with `SUBSCRIBER_QOS_DEFAULT`.
    pub fn createSubscriberDefault(self: *Participant) Error!*Subscriber {
        self.mutex.lock();
        const defaults = self.default_subscriber_qos;
        const partition = self.gpa.dupe(u8, defaults.partition) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        const group_data = self.gpa.dupe(u8, defaults.group_data) catch {
            if (partition.len != 0) self.gpa.free(partition);
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();
        defer if (partition.len != 0) self.gpa.free(partition);
        defer if (group_data.len != 0) self.gpa.free(group_data);
        var qos_copy = defaults;
        qos_copy.partition = partition;
        qos_copy.group_data = group_data;
        return self.createSubscriber(qos_copy);
    }

    /// DDS `create_topic`. Repeated calls for the same name/type increment a
    /// reference count and return the same entity.
    pub fn createTopic(self: *Participant, name: []const u8, type_name: []const u8, topic_qos: TopicQos) Error!*Topic {
        if (name.len == 0 or type_name.len == 0) return error.InvalidConfig;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.topics.get(name)) |existing| {
            if (!std.mem.eql(u8, existing.type_name, type_name)) return error.TopicTypeMismatch;
            existing.refs += 1;
            return existing;
        }
        if (self.content_filtered_topics.contains(name) or self.multi_topics.contains(name))
            return error.PreconditionNotMet;
        const topic = try self.gpa.create(Topic);
        errdefer self.gpa.destroy(topic);
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const type_copy = try self.gpa.dupe(u8, type_name);
        errdefer self.gpa.free(type_copy);
        const data_copy = try self.gpa.dupe(u8, topic_qos.topic_data);
        errdefer if (data_copy.len != 0) self.gpa.free(data_copy);
        var qos_copy = topic_qos;
        qos_copy.topic_data = data_copy;
        const fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        topic.* = .{
            .participant = self,
            .name = name_copy,
            .type_name = type_copy,
            .handle = self.nextEntityHandleLocked(1),
            .qos = qos_copy,
            .topic_data_owned = data_copy,
            .status_fd = if (std.os.linux.errno(fd) == .SUCCESS) @intCast(fd) else -1,
        };
        try self.topics.put(self.gpa, name_copy, topic);
        if (self.topic_endpoint_counts.get(name)) |entry| {
            if (!std.mem.eql(u8, entry.type_name, type_name)) {
                self.noteInconsistentTopicLocked(name);
            }
        }
        return topic;
    }

    /// DDS `delete_topic`. Fails while writers/readers still use the topic.
    pub fn deleteTopic(self: *Participant, topic: *Topic) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (topic.participant != self) return error.UnknownTopic;
        if (topic.users != 0 or topic.status_waiters != 0) return error.TopicInUse;
        if (topic.refs > 1) {
            topic.refs -= 1;
            return;
        }
        _ = self.topics.remove(topic.name);
        topic.deinit(self.gpa);
    }

    /// Look up a local Topic by name.
    pub fn lookupTopic(self: *Participant, name: []const u8) ?*Topic {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.topics.get(name);
    }

    /// DDS `lookup_topicdescription`: search Topics and ContentFilteredTopics.
    pub fn lookupTopicDescription(self: *Participant, name: []const u8) ?TopicDescription {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.topics.get(name)) |topic| return .{ .topic = topic };
        if (self.content_filtered_topics.get(name)) |cft| return .{ .content_filtered_topic = cft };
        if (self.multi_topics.get(name)) |mt| return .{ .multi_topic = mt };
        return null;
    }

    /// DDS `create_contentfilteredtopic`. The related Topic stays in use until
    /// the description is deleted.
    pub fn createContentFilteredTopic(
        self: *Participant,
        name: []const u8,
        related_topic: *Topic,
        expression: []const u8,
        parameters: []const []const u8,
    ) Error!*ContentFilteredTopic {
        if (related_topic.participant != self) return error.UnknownTopic;
        const cft = ContentFilteredTopic.init(self, name, related_topic, expression, parameters) catch |err| {
            return switch (err) {
                error.InvalidExpression => error.InvalidExpression,
                error.TooManyParameters => error.TooManyParameters,
                error.InvalidConfig => error.InvalidConfig,
                else => error.OutOfMemory,
            };
        };
        errdefer cft.deinit(self.gpa);

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.topics.contains(name) or
            self.content_filtered_topics.contains(name) or
            self.multi_topics.contains(name))
            return error.PreconditionNotMet;
        related_topic.users += 1;
        cft.handle = self.nextEntityHandleLocked(2);
        self.content_filtered_topics.put(self.gpa, cft.name, cft) catch |err| {
            if (related_topic.users > 0) related_topic.users -= 1;
            return err;
        };
        return cft;
    }

    /// DDS `delete_contentfilteredtopic`. Fails while readers still use it.
    pub fn deleteContentFilteredTopic(self: *Participant, cft: *ContentFilteredTopic) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (cft.participant != self) return error.UnknownTopic;
        if (cft.users != 0) return error.TopicInUse;
        _ = self.content_filtered_topics.remove(cft.name);
        if (cft.related_topic.users > 0) cft.related_topic.users -= 1;
        cft.deinit(self.gpa);
    }

    /// Look up a local ContentFilteredTopic by name.
    pub fn lookupContentFilteredTopic(self: *Participant, name: []const u8) ?*ContentFilteredTopic {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.content_filtered_topics.get(name);
    }

    /// DDS `create_multitopic`: join selected fields from two dynamic source
    /// topics. The result type must be a dynamic struct with one member per
    /// selected field.
    pub fn createMultiTopic(
        self: *Participant,
        name: []const u8,
        type_name: []const u8,
        expression: []const u8,
        parameters: []const []const u8,
        sources: []const multi_topic_mod.Source,
        result_type: *const dynamic_data_mod.DynamicType,
    ) Error!*MultiTopic {
        const mt = try MultiTopic.init(
            self,
            name,
            type_name,
            expression,
            parameters,
            sources,
            result_type,
        );
        errdefer mt.deinit(self.gpa);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.topics.contains(name) or
            self.content_filtered_topics.contains(name) or
            self.multi_topics.contains(name))
        {
            return error.PreconditionNotMet;
        }
        mt.handle = self.nextEntityHandleLocked(5);
        self.multi_topics.put(self.gpa, mt.name, mt) catch |err| {
            return err;
        };
        return mt;
    }

    /// DDS `delete_multitopic`. Fails while readers still use it.
    pub fn deleteMultiTopic(self: *Participant, mt: *MultiTopic) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (mt.participant != self) return error.UnknownTopic;
        if (mt.users != 0) return error.TopicInUse;
        _ = self.multi_topics.remove(mt.name);
        mt.deinit(self.gpa);
    }

    pub fn lookupMultiTopic(self: *Participant, name: []const u8) ?*MultiTopic {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.multi_topics.get(name);
    }

    /// Create a MultiTopic reader that joins its source topics.
    pub fn createReaderOnMultiTopic(
        self: *Participant,
        mt: *MultiTopic,
        options: ReaderOptions,
    ) Error!*multi_topic_mod.Reader {
        if (mt.participant != self) return error.UnknownTopic;
        return mt.createReader(options);
    }

    /// Create a reader on a ContentFilteredTopic. The reader advertises the
    /// description's filter through PID_CONTENT_FILTER_PROPERTY and keeps both
    /// the description and the related Topic in use.
    pub fn createReaderOnContentFilteredTopic(
        self: *Participant,
        cft: *ContentFilteredTopic,
        options: ReaderOptions,
    ) Error!*LocalReader {
        if (cft.participant != self) return error.UnknownTopic;
        const related = cft.related_topic;

        self.mutex.lock();
        related.users += 1;
        cft.users += 1;
        self.mutex.unlock();

        const reader = self.createReader(related.name, related.type_name, options) catch |err| {
            self.mutex.lock();
            if (cft.users > 0) cft.users -= 1;
            if (related.users > 0) related.users -= 1;
            self.mutex.unlock();
            return err;
        };

        self.mutex.lock();
        reader.topic_ref = related;
        reader.cft_ref = cft;
        cft.readers.append(self.gpa, reader) catch |err| {
            reader.cft_ref = null;
            reader.topic_ref = null;
            if (cft.users > 0) cft.users -= 1;
            if (related.users > 0) related.users -= 1;
            self.mutex.unlock();
            self.destroyReader(reader);
            return err;
        };
        self.mutex.unlock();

        reader.setContentFilteredTopic(cft) catch |err| {
            self.mutex.lock();
            for (cft.readers.items, 0..) |attached, index| {
                if (attached == reader) {
                    _ = cft.readers.swapRemove(index);
                    break;
                }
            }
            reader.cft_ref = null;
            if (cft.users > 0) cft.users -= 1;
            self.mutex.unlock();
            self.destroyReader(reader);
            return err;
        };
        return reader;
    }

    /// Create a reader bound to a TopicDescription. A ContentFilteredTopic
    /// reader advertises the description's filter and keeps the description
    /// alive until the reader is destroyed.
    pub fn createReaderOnTopicDescription(
        self: *Participant,
        description: TopicDescription,
        options: ReaderOptions,
    ) Error!*LocalReader {
        return switch (description) {
            .topic => |topic| self.createReaderOnTopic(topic, options),
            .content_filtered_topic => |cft| self.createReaderOnContentFilteredTopic(cft, options),
            .multi_topic => error.UnsupportedType,
        };
    }

    /// Create a writer bound to a Topic entity. The topic stays in use until
    /// the writer is destroyed.
    pub fn createWriterOnTopic(self: *Participant, topic: *Topic, options: WriterOptions) Error!*LocalWriter {
        self.mutex.lock();
        if (topic.participant != self) {
            self.mutex.unlock();
            return error.UnknownTopic;
        }
        topic.users += 1;
        self.mutex.unlock();
        const writer = self.createWriter(topic.name, topic.type_name, options) catch |err| {
            self.mutex.lock();
            if (topic.users > 0) topic.users -= 1;
            self.mutex.unlock();
            return err;
        };
        self.mutex.lock();
        writer.topic_ref = topic;
        self.mutex.unlock();
        return writer;
    }

    /// Create a reader bound to a Topic entity.
    pub fn createReaderOnTopic(self: *Participant, topic: *Topic, options: ReaderOptions) Error!*LocalReader {
        self.mutex.lock();
        if (topic.participant != self) {
            self.mutex.unlock();
            return error.UnknownTopic;
        }
        topic.users += 1;
        self.mutex.unlock();
        const reader = self.createReader(topic.name, topic.type_name, options) catch |err| {
            self.mutex.lock();
            if (topic.users > 0) topic.users -= 1;
            self.mutex.unlock();
            return err;
        };
        self.mutex.lock();
        reader.topic_ref = topic;
        self.mutex.unlock();
        return reader;
    }

    pub fn createWriter(
        self: *Participant,
        topic_name: []const u8,
        type_name: []const u8,
        options: WriterOptions,
    ) Error!*LocalWriter {
        if (self.permissions) |*permissions| {
            if (!permissions.allowsPartitionTags(
                self.config.domain_id,
                topic_name,
                options.qos.partition,
                options.qos.data_tags,
                .publish,
            )) {
                if (self.security) |*security| security.logAccessDenied(topic_name, .publish);
                return error.NotAllowedByPermissions;
            }
        }
        const writer = try self.gpa.create(LocalWriter);
        errdefer self.gpa.destroy(writer);
        const topic_copy = try self.gpa.dupe(u8, topic_name);
        errdefer self.gpa.free(topic_copy);
        const type_copy = try self.gpa.dupe(u8, type_name);
        errdefer self.gpa.free(type_copy);
        const partition_copy = try self.gpa.dupe(u8, options.qos.partition);
        errdefer if (partition_copy.len != 0) self.gpa.free(partition_copy);
        writer.* = .{
            .participant = self,
            .guid = .{},
            .topic_name = topic_copy,
            .type_name = type_copy,
            .partition = partition_copy,
            .qos = options.qos,
            .with_key = options.with_key,
            .enabled = std.atomic.Value(bool).init(options.enabled orelse self.config.autoenable_created_entities),
        };
        writer.qos.partition = partition_copy;
        writer.inflight_window_bytes = if (self.config.max_inflight_bytes != 0)
            self.config.max_inflight_bytes
        else
            self.config.receive_buffer_bytes;
        writer.owned_data_tags = try data_tags.Owned.init(self.gpa, options.qos.data_tags);
        errdefer writer.owned_data_tags.deinit(self.gpa);
        writer.qos.data_tags = writer.owned_data_tags.slice();
        writer.type_max_size = if (options.type_info) |info| info.type_max_size else 0;
        errdefer if (writer.type_information.len != 0) self.gpa.free(writer.type_information);
        if (options.type_info) |info| {
            writer.type_information = try self.gpa.dupe(u8, info.information);
            writer.type_hash = info.hash;
            writer.type_scc_length = info.scc_length;
            writer.type_scc_index = info.scc_index;
            if (info.objects.len != 0) {
                for (info.objects, info.hashes, info.scc_lengths, info.scc_indexes) |object, hash, scc_length, scc_index| {
                    try self.registerTypeObject(hash, scc_length, scc_index, object);
                }
            } else {
                try self.registerTypeObject(info.hash, info.scc_length, info.scc_index, info.object);
            }
        }
        writer.last_liveliness_assert_ns = types.monotonicNanos();

        const status_fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(status_fd) == .SUCCESS) writer.status_fd = @intCast(status_fd);
        const space_fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(space_fd) == .SUCCESS) writer.space_fd = @intCast(space_fd);

        self.mutex.lock();
        if (self.security != null) {
            var prng = osRandom();
            const rule = self.governance.topicRule(self.config.domain_id, topic_name);
            const message_kind = if (rule) |r| transformFor(r.metadata_protection) else null;
            const payload_kind = if (rule) |r| transformFor(r.data_protection) else null;
            writer.security = security_endpoint.WriterState.init(
                prng.random(),
                self.next_security_key_id,
                message_kind,
                payload_kind,
            );
            self.next_security_key_id +%= 2;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        writer.guid = types.Guid.init(
            self.guid_prefix,
            types.EntityId.userWriter(self.next_entity_key, options.with_key),
        );
        self.next_entity_key +%= 1;
        if (self.next_entity_key == 0) self.next_entity_key = 1;
        if (self.config.persistence_dir) |dir| {
            const durable = writer.qos.durability.kind == .transient or
                writer.qos.durability.kind == .persistent;
            if (durable) {
                const max_record = self.config.max_sample_size + 64 * 1024;
                const log = persistence_mod.Log.open(
                    self.gpa,
                    dir,
                    writer.guid,
                    max_record,
                    self.config.persistence_fsync,
                ) catch {
                    self.mutex.unlock();
                    return error.PersistenceFailed;
                };
                writer.persistence = log;
                var records: std.ArrayListUnmanaged(persistence_mod.OwnedRecord) = .empty;
                defer {
                    for (records.items) |*record| record.deinit(self.gpa);
                    records.deinit(self.gpa);
                }
                log.replay(self.gpa, &records) catch {
                    log.close(&.{});
                    self.gpa.destroy(log);
                    writer.persistence = null;
                    self.mutex.unlock();
                    return error.PersistenceFailed;
                };
                writer.replaying = true;
                const now_wall = types.Timestamp.now();
                const lifespan_ns = writer.qos.lifespan.toNanos();
                for (records.items) |*record| {
                    if (!writer.qos.lifespan.isInfinite() and lifespan_ns > 0 and
                        now_wall.elapsedNanosSince(record.timestamp) > lifespan_ns) continue;
                    self.appendHistoryLocked(writer, .{
                        .sn = types.SequenceNumber.fromI64(record.sn),
                        .payload = record.payload,
                        .inline_qos = if (record.inline_qos.len != 0) record.inline_qos else null,
                        .key = record.key,
                        .timestamp_ns = types.monotonicNanos(),
                        .timestamp = record.timestamp,
                    }) catch |err| {
                        writer.replaying = false;
                        log.close(writer.historySlice());
                        self.gpa.destroy(log);
                        writer.persistence = null;
                        self.mutex.unlock();
                        return err;
                    };
                    record.payload = &.{};
                    record.inline_qos = &.{};
                }
                writer.replaying = false;
                writer.next_sn = log.last_sn + 1;
            }
        }
        self.writers.append(self.gpa, writer) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.indexLocalWriterLocked(writer);
        if (writer.qos.durability.kind != .volatile_) self.has_durable_writers = true;
        if (writer.isEnabled()) self.matchLocalWriterLocked(writer);
        self.mutex.unlock();

        self.replayHistoryToNewReaders();
        if (self.local_bus) |bus| bus.registerWriter(writer);
        self.mutex.lock();
        self.refreshWriterIpcRoutesLocked(writer);
        self.mutex.unlock();
        if (writer.isEnabled()) {
            self.announceEndpoint(.writer, writer.guid, topic_name, type_name, options.qos, options.entity_name, writer.type_information, .{}, options.qos.disable_positive_acks, null, options.qos.data_tags, writer.type_max_size) catch {};
        }
        return writer;
    }

    pub fn createReader(
        self: *Participant,
        topic_name: []const u8,
        type_name: []const u8,
        options: ReaderOptions,
    ) Error!*LocalReader {
        if (self.permissions) |*permissions| {
            if (!permissions.allowsPartitionTags(
                self.config.domain_id,
                topic_name,
                options.qos.partition,
                options.qos.data_tags,
                .subscribe,
            )) {
                if (self.security) |*security| security.logAccessDenied(topic_name, .subscribe);
                return error.NotAllowedByPermissions;
            }
        }
        const reader = try self.gpa.create(LocalReader);
        errdefer self.gpa.destroy(reader);
        const topic_copy = try self.gpa.dupe(u8, topic_name);
        errdefer self.gpa.free(topic_copy);
        const type_copy = try self.gpa.dupe(u8, type_name);
        errdefer self.gpa.free(type_copy);
        const partition_copy = try self.gpa.dupe(u8, options.qos.partition);
        errdefer if (partition_copy.len != 0) self.gpa.free(partition_copy);
        reader.* = .{
            .collection_profile = options.collection_profile,
            .participant = self,
            .guid = .{},
            .topic_name = topic_copy,
            .type_name = type_copy,
            .partition = partition_copy,
            .qos = options.qos,
            .with_key = options.with_key,
            .enabled = std.atomic.Value(bool).init(options.enabled orelse self.config.autoenable_created_entities),
        };
        reader.qos.partition = partition_copy;
        reader.owned_data_tags = try data_tags.Owned.init(self.gpa, options.qos.data_tags);
        errdefer reader.owned_data_tags.deinit(self.gpa);
        reader.qos.data_tags = reader.owned_data_tags.slice();
        reader.type_max_size = if (options.type_info) |info| info.type_max_size else 0;
        errdefer if (reader.type_information.len != 0) self.gpa.free(reader.type_information);
        if (options.type_info) |info| {
            reader.type_information = try self.gpa.dupe(u8, info.information);
            reader.type_hash = info.hash;
            reader.type_scc_length = info.scc_length;
            reader.type_scc_index = info.scc_index;
            if (info.objects.len != 0) {
                for (info.objects, info.hashes, info.scc_lengths, info.scc_indexes) |object, hash, scc_length, scc_index| {
                    try self.registerTypeObject(hash, scc_length, scc_index, object);
                }
            } else {
                try self.registerTypeObject(info.hash, info.scc_length, info.scc_index, info.object);
            }
        }

        const event_fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(event_fd) == .SUCCESS) reader.data_fd = @intCast(event_fd);
        self.mutex.lock();
        if (self.security != null) {
            var prng = osRandom();
            const rule = self.governance.topicRule(self.config.domain_id, topic_name);
            const protected_reader = if (rule) |r| r.metadata_protection.protected() else false;
            reader.security = security_endpoint.ReaderState.init(
                prng.random(),
                self.next_security_key_id,
                protected_reader,
            );
            self.next_security_key_id +%= 2;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        reader.guid = types.Guid.init(
            self.guid_prefix,
            types.EntityId.userReader(self.next_entity_key, options.with_key),
        );
        self.next_entity_key +%= 1;
        if (self.next_entity_key == 0) self.next_entity_key = 1;
        self.readers.append(self.gpa, reader) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.indexLocalReaderLocked(reader);
        if (reader.isEnabled()) {
            self.matchLocalReaderLocked(reader);
            self.delivery_cache_dirty = true;
        }
        self.mutex.unlock();

        if (self.local_bus) |bus| bus.registerReader(reader);
        self.mutex.lock();
        self.refreshReaderIpcRoutesLocked(reader);
        self.mutex.unlock();
        if (reader.isEnabled()) {
            self.announceEndpoint(
                .reader,
                reader.guid,
                topic_name,
                type_name,
                readerQosToWriterQos(options.qos),
                options.entity_name,
                reader.type_information,
                options.qos.type_consistency,
                options.qos.disable_positive_acks,
                null,
                options.qos.data_tags,
                reader.type_max_size,
            ) catch {};
        }
        reader.ipc_announcement_pending.store(false, .release);
        return reader;
    }

    /// DDS `enable` for a writer created while
    /// `autoenable_created_entities` was false.
    pub fn enableWriter(self: *Participant, writer: *LocalWriter) Error!void {
        self.mutex.lock();
        if (writer.isEnabled()) {
            self.mutex.unlock();
            return;
        }
        writer.enabled.store(true, .release);
        self.matchLocalWriterLocked(writer);
        self.delivery_cache_dirty = true;
        self.mutex.unlock();
        self.announceEndpoint(
            .writer,
            writer.guid,
            writer.topic_name,
            writer.type_name,
            writer.qos,
            "",
            writer.type_information,
            .{},
            writer.qos.disable_positive_acks,
            null,
            writer.qos.data_tags,
            writer.type_max_size,
        ) catch {};
    }

    /// DDS `enable` for a reader created while
    /// `autoenable_created_entities` was false.
    pub fn enableReader(self: *Participant, reader: *LocalReader) Error!void {
        self.mutex.lock();
        if (reader.isEnabled()) {
            self.mutex.unlock();
            return;
        }
        reader.enabled.store(true, .release);
        self.matchLocalReaderLocked(reader);
        self.delivery_cache_dirty = true;
        self.mutex.unlock();
        self.announceEndpoint(
            .reader,
            reader.guid,
            reader.topic_name,
            reader.type_name,
            readerQosToWriterQos(reader.qos),
            "",
            reader.type_information,
            reader.qos.type_consistency,
            reader.qos.disable_positive_acks,
            readerContentFilter(reader),
            reader.qos.data_tags,
            reader.type_max_size,
        ) catch {};
        self.replayHistoryToNewReaders();
    }

    /// Create a builtin discovery reader fed by SPDP/SEDP events. The reader
    /// is owned by the participant and released in `deinit`.
    pub fn createBuiltinReader(self: *Participant, kind: builtin.Kind) Error!*builtin.Reader {
        const reader = try self.gpa.create(builtin.Reader);
        reader.* = .{ .participant = self, .kind = kind };
        const fd = std.os.linux.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        if (std.os.linux.errno(fd) == .SUCCESS) reader.fd = @intCast(fd);
        self.mutex.lock();
        reader.handle = self.nextEntityHandleLocked(0x10 + @as(u8, @intFromEnum(kind)));
        self.builtin_readers.append(self.gpa, reader) catch {
            self.mutex.unlock();
            reader.deinit(self.gpa);
            return error.OutOfMemory;
        };
        self.mutex.unlock();
        return reader;
    }

    /// The participant mutex must be held.
    fn discoveryInfo(peer: *const DiscoveredParticipant, alive: bool) ParticipantDiscoveryInfo {
        var info = ParticipantDiscoveryInfo{
            .guid_prefix = peer.guid_prefix,
            .lease_duration = peer.lease_duration,
            .builtin_endpoints = peer.builtin_endpoints,
            .metatraffic_unicast = peer.metatraffic_unicast,
            .default_unicast = peer.default_unicast,
            .alive = alive,
        };
        const name_len = @min(peer.name_len, info.name_buf.len);
        @memcpy(info.name_buf[0..name_len], peer.name_buf[0..name_len]);
        info.name_len = name_len;
        const user_len = @min(peer.user_data_len, info.user_data_buf.len);
        @memcpy(info.user_data_buf[0..user_len], peer.user_data_buf[0..user_len]);
        info.user_data_len = user_len;
        return info;
    }

    fn notifyParticipantDiscovery(self: *Participant, info: ParticipantDiscoveryInfo) void {
        if (self.config.listener) |listener| {
            if (listener.on_participant_discovery) |callback| callback(listener.context, self, info);
        }
    }

    fn notifyBuiltinParticipantLocked(self: *Participant, peer: *const DiscoveredParticipant, alive: bool) void {
        for (self.builtin_readers.items) |reader| {
            if (reader.kind != .participant) continue;
            const name = self.gpa.dupe(u8, peer.name()) catch continue;
            const user_data = self.gpa.dupe(u8, peer.userData()) catch {
                self.gpa.free(name);
                continue;
            };
            reader.enqueue(.{ .participant = .{
                .guid_prefix = peer.guid_prefix,
                .lease_duration = peer.lease_duration,
                .metatraffic_unicast = peer.metatraffic_unicast,
                .default_unicast = peer.default_unicast,
                .name = name,
                .user_data = user_data,
                .alive = alive,
            } });
        }
    }

    /// The participant mutex must be held.
    fn notifyBuiltinTopicLocked(self: *Participant, name: []const u8, type_name: []const u8, alive: bool) void {
        for (self.builtin_readers.items) |reader| {
            if (reader.kind != .topic) continue;
            const name_copy = self.gpa.dupe(u8, name) catch continue;
            const type_copy = self.gpa.dupe(u8, type_name) catch {
                self.gpa.free(name_copy);
                continue;
            };
            reader.enqueue(.{ .topic = .{
                .name = name_copy,
                .type_name = type_copy,
                .alive = alive,
            } });
        }
    }

    /// Account for a newly discovered remote endpoint's topic.
    /// The participant mutex must be held.
    fn noteInconsistentTopicLocked(self: *Participant, topic_name: []const u8) void {
        if (self.topics.get(topic_name)) |topic| {
            topic.inconsistent_count +%= 1;
            const changed = status.bit(.inconsistent_topic);
            if ((topic.status_mask & changed) != 0) {
                topic.status_pending |= changed;
                if (topic.status_fd >= 0 and topic.status_waiters > 0) {
                    const one: u64 = 1;
                    _ = std.os.linux.write(topic.status_fd, std.mem.asBytes(&one), @sizeOf(u64));
                }
                var queued = false;
                for (self.topic_status_events.items) |*event| {
                    if (event.topic == topic) {
                        event.mask |= changed;
                        queued = true;
                        break;
                    }
                }
                if (!queued) {
                    self.topic_status_events.append(self.gpa, .{ .topic = topic, .mask = changed }) catch {};
                }
            }
        }
    }

    /// The participant mutex must be held.
    fn localTopicEntryLocked(self: *Participant, topic_name: []const u8, create: bool) ?*LocalTopicEndpoints {
        if (self.local_topic_endpoints.getPtr(topic_name)) |entry| return entry;
        if (!create) return null;
        const name_copy = self.gpa.dupe(u8, topic_name) catch return null;
        self.local_topic_endpoints.put(self.gpa, name_copy, .{}) catch {
            self.gpa.free(name_copy);
            return null;
        };
        return self.local_topic_endpoints.getPtr(name_copy);
    }

    /// The participant mutex must be held.
    fn indexLocalWriterLocked(self: *Participant, writer: *LocalWriter) void {
        const entry = self.localTopicEntryLocked(writer.topic_name, true) orelse return;
        entry.writers.append(self.gpa, writer) catch {};
    }

    /// The participant mutex must be held.
    fn indexLocalReaderLocked(self: *Participant, reader: *LocalReader) void {
        const entry = self.localTopicEntryLocked(reader.topic_name, true) orelse return;
        entry.readers.append(self.gpa, reader) catch {};
    }

    /// The participant mutex must be held.
    fn unindexLocalWriterLocked(self: *Participant, writer: *LocalWriter) void {
        const entry = self.local_topic_endpoints.getPtr(writer.topic_name) orelse return;
        for (entry.writers.items, 0..) |item, i| {
            if (item == writer) {
                _ = entry.writers.swapRemove(i);
                break;
            }
        }
        self.dropLocalTopicIfEmptyLocked(writer.topic_name);
    }

    /// The participant mutex must be held.
    fn unindexLocalReaderLocked(self: *Participant, reader: *LocalReader) void {
        const entry = self.local_topic_endpoints.getPtr(reader.topic_name) orelse return;
        for (entry.readers.items, 0..) |item, i| {
            if (item == reader) {
                _ = entry.readers.swapRemove(i);
                break;
            }
        }
        self.dropLocalTopicIfEmptyLocked(reader.topic_name);
    }

    /// The participant mutex must be held.
    fn dropLocalTopicIfEmptyLocked(self: *Participant, topic_name: []const u8) void {
        const entry = self.local_topic_endpoints.getPtr(topic_name) orelse return;
        if (entry.writers.items.len != 0 or entry.readers.items.len != 0) return;
        const removed = self.local_topic_endpoints.fetchRemove(topic_name) orelse return;
        var value = removed.value;
        value.writers.deinit(self.gpa);
        value.readers.deinit(self.gpa);
        self.gpa.free(removed.key);
    }

    /// The participant mutex must be held.
    fn remoteTopicEntryLocked(self: *Participant, topic_name: []const u8, create: bool) ?*RemoteTopicEndpoints {
        if (self.remote_topic_endpoints.getPtr(topic_name)) |entry| return entry;
        if (!create) return null;
        const name_copy = self.gpa.dupe(u8, topic_name) catch return null;
        self.remote_topic_endpoints.put(self.gpa, name_copy, .{}) catch {
            self.gpa.free(name_copy);
            return null;
        };
        return self.remote_topic_endpoints.getPtr(name_copy);
    }

    /// The participant mutex must be held.
    fn indexRemoteEndpointLocked(
        self: *Participant,
        guid: types.Guid,
        kind: sedp.EndpointKind,
        topic_name: []const u8,
    ) void {
        const entry = self.remoteTopicEntryLocked(topic_name, true) orelse return;
        const list = if (kind == .writer) &entry.writers else &entry.readers;
        for (list.items) |existing| {
            if (existing.eql(guid)) return;
        }
        list.append(self.gpa, guid) catch {};
    }

    /// The participant mutex must be held.
    fn unindexRemoteEndpointLocked(
        self: *Participant,
        guid: types.Guid,
        kind: sedp.EndpointKind,
        topic_name: []const u8,
    ) void {
        const entry = self.remote_topic_endpoints.getPtr(topic_name) orelse return;
        const list = if (kind == .writer) &entry.writers else &entry.readers;
        for (list.items, 0..) |existing, i| {
            if (existing.eql(guid)) {
                _ = list.swapRemove(i);
                break;
            }
        }
        if (entry.writers.items.len == 0 and entry.readers.items.len == 0) {
            const removed = self.remote_topic_endpoints.fetchRemove(topic_name) orelse return;
            var value = removed.value;
            value.writers.deinit(self.gpa);
            value.readers.deinit(self.gpa);
            self.gpa.free(removed.key);
        }
    }

    fn addTopicEndpointLocked(self: *Participant, topic_name: []const u8, type_name: []const u8) void {
        if (self.topics.get(topic_name)) |topic| {
            if (!std.mem.eql(u8, topic.type_name, type_name)) {
                self.noteInconsistentTopicLocked(topic_name);
            }
        }
        if (self.topic_endpoint_counts.getPtr(topic_name)) |entry| {
            entry.count += 1;
            if (!std.mem.eql(u8, entry.type_name, type_name)) {
                self.noteInconsistentTopicLocked(topic_name);
            }
            return;
        }
        const name_copy = self.gpa.dupe(u8, topic_name) catch return;
        const type_copy = self.gpa.dupe(u8, type_name) catch {
            self.gpa.free(name_copy);
            return;
        };
        self.topic_endpoint_counts.put(self.gpa, name_copy, .{
            .count = 1,
            .type_name = type_copy,
        }) catch {
            self.gpa.free(name_copy);
            self.gpa.free(type_copy);
            return;
        };
        self.notifyBuiltinTopicLocked(topic_name, type_name, true);
    }

    /// Account for a removed remote endpoint's topic, disposing the builtin
    /// topic instance when the last endpoint is gone.
    /// The participant mutex must be held.
    fn removeTopicEndpointLocked(self: *Participant, topic_name: []const u8) void {
        const entry = self.topic_endpoint_counts.getPtr(topic_name) orelse return;
        if (entry.count > 1) {
            entry.count -= 1;
            return;
        }
        const type_name = entry.type_name;
        self.notifyBuiltinTopicLocked(topic_name, type_name, false);
        const removed = self.topic_endpoint_counts.fetchRemove(topic_name).?;
        self.gpa.free(removed.key);
        self.gpa.free(removed.value.type_name);
    }

    /// The participant mutex must be held.
    fn notifyBuiltinEndpointLocked(self: *Participant, endpoint: *const EndpointRecord, alive: bool) void {
        for (self.builtin_readers.items) |reader| {
            const matches = switch (endpoint.kind) {
                .writer => reader.kind == .publication,
                .reader => reader.kind == .subscription,
            };
            if (!matches) continue;
            const topic = self.gpa.dupe(u8, endpoint.topic_name) catch continue;
            const type_name = self.gpa.dupe(u8, endpoint.type_name) catch {
                self.gpa.free(topic);
                continue;
            };
            const partition = self.gpa.dupe(u8, endpoint.partition) catch {
                self.gpa.free(topic);
                self.gpa.free(type_name);
                continue;
            };
            const sample = builtin.EndpointSample{
                .guid = endpoint.guid,
                .participant_guid = endpoint.participant_guid,
                .kind = endpoint.kind,
                .topic_name = topic,
                .type_name = type_name,
                .partition = partition,
                .reliability = endpoint.reliability,
                .durability = endpoint.durability,
                .deadline = endpoint.deadline,
                .lifespan = endpoint.lifespan,
                .ownership = endpoint.ownership,
                .ownership_strength = endpoint.ownership_strength,
                .destination_order = endpoint.destination_order,
                .presentation = endpoint.presentation,
                .durability_service = endpoint.durability_service,
                .unicast = endpoint.unicast,
                .multicast = endpoint.multicast,
                .alive = alive,
            };
            if (endpoint.kind == .writer) {
                reader.enqueue(.{ .publication = sample });
            } else {
                reader.enqueue(.{ .subscription = sample });
            }
        }
    }

    /// Update a writer's QoS, re-announce it through SEDP and reconcile local
    /// matches. Mutable policies (partition, deadline, lifespan, data, ...)
    /// take effect immediately; immutable policies should not be changed.
    /// DDS `set_qos` for the mutable participant policies.
    pub fn setQos(self: *Participant, new_qos: ParticipantQos) Error!void {
        return self.setParticipantQos(new_qos.user_data, new_qos.properties);
    }

    /// Update the participant's UserData and PropertyQosPolicy and re-announce
    /// it through SPDP. Slices are copied, so the caller keeps ownership.
    pub fn setParticipantQos(self: *Participant, user_data: []const u8, properties: property.Set) Error!void {
        const gpa = self.gpa;
        const user_copy = gpa.dupe(u8, user_data) catch return error.OutOfMemory;
        errdefer if (user_copy.len != 0) gpa.free(user_copy);
        var owned_props = property.Owned.init(gpa, properties) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidConfig,
        };
        errdefer owned_props.deinit(gpa);

        var new_config = self.config;
        new_config.user_data = user_copy;
        new_config.properties = owned_props.view();
        const merged = try Participant.buildDiscoveryProperties(gpa, new_config);
        errdefer if (merged) |props| gpa.free(props);

        self.mutex.lock();
        const old_user = self.owned_user_data;
        var old_props = self.owned_properties;
        const old_discovery = self.discovery_properties;
        self.owned_user_data = user_copy;
        self.owned_properties = owned_props;
        self.config.user_data = user_copy;
        self.config.properties = self.owned_properties.view();
        self.discovery_properties = merged;
        self.mutex.unlock();

        if (old_user.len != 0) gpa.free(old_user);
        old_props.deinit(gpa);
        if (old_discovery) |props| gpa.free(props);
        self.announce() catch {};
    }

    pub fn setWriterQos(self: *Participant, writer: *LocalWriter, new_qos: qos.WriterQos) Error!void {
        const partition_copy = try self.gpa.dupe(u8, new_qos.partition);
        self.mutex.lock();
        if (writer.partition.len != 0) self.gpa.free(writer.partition);
        writer.partition = partition_copy;
        var updated = new_qos;
        updated.partition = partition_copy;
        updated.data_tags = writer.owned_data_tags.slice();
        writer.qos = updated;
        if (writer.loopback_endpoint) |endpoint| in_process_mod.syncWriter(endpoint, writer);
        self.matchLocalWriterLocked(writer);
        self.reconcileWriterMatchesLocked(writer);
        for (self.readers.items) |reader| self.reconcileReaderMatchesLocked(reader);
        self.delivery_cache_dirty = true;
        self.mutex.unlock();
        self.announceEndpoint(.writer, writer.guid, writer.topic_name, writer.type_name, writer.qos, "", writer.type_information, .{}, writer.qos.disable_positive_acks, null, writer.qos.data_tags, writer.type_max_size) catch {};
    }

    /// Update a reader's QoS, re-announce it through SEDP and reconcile local
    /// matches.
    pub fn setReaderQos(self: *Participant, reader: *LocalReader, new_qos: qos.ReaderQos) Error!void {
        const partition_copy = try self.gpa.dupe(u8, new_qos.partition);
        self.mutex.lock();
        if (reader.partition.len != 0) self.gpa.free(reader.partition);
        reader.partition = partition_copy;
        var updated = new_qos;
        updated.partition = partition_copy;
        updated.data_tags = reader.owned_data_tags.slice();
        reader.qos = updated;
        self.matchLocalReaderLocked(reader);
        self.reconcileReaderMatchesLocked(reader);
        for (self.writers.items) |writer| self.reconcileWriterMatchesLocked(writer);
        self.bumpReaderBypassEpoch();
        self.delivery_cache_dirty = true;
        self.mutex.unlock();
        self.announceEndpoint(
            .reader,
            reader.guid,
            reader.topic_name,
            reader.type_name,
            readerQosToWriterQos(reader.qos),
            "",
            reader.type_information,
            reader.qos.type_consistency,
            reader.qos.disable_positive_acks,
            readerContentFilter(reader),
            reader.qos.data_tags,
            reader.type_max_size,
        ) catch {};
    }

    /// Free local entities removed earlier. Called at the end of `step` so
    /// pointers copied under the participant mutex remain valid until the
    /// step finishes.
    fn reapPendingEntities(self: *Participant) void {
        self.mutex.lock();
        var writers = self.pending_writer_frees;
        var readers = self.pending_reader_frees;
        self.pending_writer_frees = .empty;
        self.pending_reader_frees = .empty;
        self.pending_free_count.store(0, .release);
        // Drop queued status events for the entities being freed; dispatching
        // them after the free would dereference stale pointers.
        var event_index: usize = 0;
        while (event_index < self.status_events.items.len) {
            const stale = switch (self.status_events.items[event_index]) {
                .writer => |w| std.mem.indexOfScalar(*LocalWriter, writers.items, w.entity) != null,
                .reader => |r| std.mem.indexOfScalar(*LocalReader, readers.items, r.entity) != null,
            };
            if (stale) {
                _ = self.status_events.swapRemove(event_index);
            } else {
                event_index += 1;
            }
        }
        self.mutex.unlock();
        for (writers.items) |writer| writer.deinit(self.gpa);
        writers.deinit(self.gpa);
        for (readers.items) |reader| reader.deinit(self.gpa);
        readers.deinit(self.gpa);
    }

    const DisposeTarget = struct {
        guid: types.Guid,
        topic: ?[]u8,
    };

    /// Free retired transient/persistent writers once their
    /// DurabilityService.cleanup_delay has elapsed and no reader is matched.
    fn reapRetiredWriters(self: *Participant, now: i64) void {
        var dispose_stack: [8]DisposeTarget = undefined;
        var dispose_count: usize = 0;
        self.mutex.lock();
        var index: usize = 0;
        while (index < self.writers.items.len and dispose_count < dispose_stack.len) {
            const writer = self.writers.items[index];
            if (!writer.retired or writer.matched.items.len != 0 or
                !writer.qos.durability_service.enabled)
            {
                index += 1;
                continue;
            }
            const cleanup_ns = writer.qos.durability_service.cleanup_delay.toNanos();
            if (cleanup_ns <= 0 or now - writer.retired_at_ns < cleanup_ns) {
                index += 1;
                continue;
            }
            self.pending_writer_frees.append(self.gpa, writer) catch {
                index += 1;
                continue;
            };
            _ = self.pending_free_count.fetchAdd(1, .monotonic);
            dispose_stack[dispose_count] = .{
                .guid = writer.guid,
                .topic = self.gpa.dupe(u8, writer.topic_name) catch null,
            };
            dispose_count += 1;
            self.repair_queue.cancelWriter(writer.guid);
            self.publishRepairDeadlineLocked();
            _ = self.writers.orderedRemove(index);
            self.unindexLocalWriterLocked(writer);
        }
        if (dispose_count > 0) self.refreshDurableWritersLocked();
        self.mutex.unlock();

        for (dispose_stack[0..dispose_count]) |target| {
            if (target.topic) |topic| {
                defer self.gpa.free(topic);
                self.announceEndpointDispose(.writer, target.guid, topic);
            }
        }
    }

    /// Re-announce retired transient/persistent writers so a newly discovered
    /// participant can match them and receive their retained history.
    fn announceRetiredWriters(self: *Participant) void {
        var stack: [32]*LocalWriter = undefined;
        var heap: ?[]*LocalWriter = null;
        defer if (heap) |buf| self.gpa.free(buf);
        self.mutex.lock();
        var count: usize = 0;
        for (self.writers.items) |writer| {
            if (writer.retired) count += 1;
        }
        if (count == 0) {
            self.mutex.unlock();
            return;
        }
        const writers: []*LocalWriter = if (count <= stack.len)
            stack[0..count]
        else blk: {
            const buf = self.gpa.alloc(*LocalWriter, count) catch {
                self.mutex.unlock();
                return;
            };
            heap = buf;
            break :blk buf;
        };
        var index: usize = 0;
        for (self.writers.items) |writer| {
            if (!writer.retired) continue;
            writers[index] = writer;
            index += 1;
        }
        self.mutex.unlock();
        for (writers) |writer| {
            self.announceEndpoint(
                .writer,
                writer.guid,
                writer.topic_name,
                writer.type_name,
                writer.qos,
                "",
                writer.type_information,
                .{},
                writer.qos.disable_positive_acks,
                null,
                writer.qos.data_tags,
                writer.type_max_size,
            ) catch {};
        }
    }

    /// Delete a local writer: remove it, announce the SEDP dispose and free
    /// its storage. The caller must not use the writer afterwards.
    pub fn destroyWriter(self: *Participant, writer: *LocalWriter) void {
        if (self.local_bus) |bus| bus.unregisterWriter(writer);
        var found = false;
        var retire = false;
        self.mutex.lock();
        for (self.writers.items, 0..) |candidate, i| {
            if (candidate != writer) continue;
            found = true;
            retire = writer.qos.durability.kind == .transient or
                writer.qos.durability.kind == .persistent;
            if (retire) {
                writer.retired = true;
                writer.retired_at_ns = types.monotonicNanos();
            } else {
                self.repair_queue.cancelWriter(writer.guid);
                self.publishRepairDeadlineLocked();
                _ = self.writers.orderedRemove(i);
                self.unindexLocalWriterLocked(writer);
                if (writer.qos.durability.kind != .volatile_) self.refreshDurableWritersLocked();
            }
            if (writer.topic_ref) |topic| {
                if (topic.users > 0) topic.users -= 1;
                writer.topic_ref = null;
            }
            if (writer.publisher_ref) |publisher| {
                for (publisher.writers.items, 0..) |published, published_index| {
                    if (published == writer) {
                        _ = publisher.writers.swapRemove(published_index);
                        break;
                    }
                }
                writer.publisher_ref = null;
            }
            break;
        }
        if (!found or retire) {
            self.mutex.unlock();
            return;
        }
        self.clearEndpointCache();
        for (self.readers.items) |reader| self.reconcileReaderMatchesLocked(reader);
        const guid = writer.guid;
        const topic_copy = self.gpa.dupe(u8, writer.topic_name) catch null;
        self.pending_writer_frees.append(self.gpa, writer) catch {
            self.mutex.unlock();
            self.announceEndpointDispose(.writer, guid, writer.topic_name);
            writer.deinit(self.gpa);
            if (topic_copy) |topic| self.gpa.free(topic);
            return;
        };
        _ = self.pending_free_count.fetchAdd(1, .monotonic);
        self.mutex.unlock();
        if (topic_copy) |topic| {
            defer self.gpa.free(topic);
            self.announceEndpointDispose(.writer, guid, topic);
        }
    }

    /// DDS `delete_contained_entities`: delete every local writer and reader
    /// created by this participant. Remote discovery state is kept.
    pub fn deleteContainedEntities(self: *Participant) void {
        while (true) {
            self.mutex.lock();
            var writer: ?*LocalWriter = null;
            var index = self.writers.items.len;
            while (index > 0) {
                index -= 1;
                if (!self.writers.items[index].retired) {
                    writer = self.writers.items[index];
                    break;
                }
            }
            self.mutex.unlock();
            const w = writer orelse break;
            self.destroyWriter(w);
        }
        while (true) {
            self.mutex.lock();
            const reader = if (self.readers.items.len > 0) self.readers.items[self.readers.items.len - 1] else null;
            self.mutex.unlock();
            const r = reader orelse break;
            self.destroyReader(r);
        }
        while (true) {
            self.mutex.lock();
            const publisher = if (self.publishers.items.len > 0)
                self.publishers.items[self.publishers.items.len - 1]
            else
                null;
            self.mutex.unlock();
            const p = publisher orelse break;
            self.deletePublisher(p) catch break;
        }
        while (true) {
            self.mutex.lock();
            const subscriber = if (self.subscribers.items.len > 0)
                self.subscribers.items[self.subscribers.items.len - 1]
            else
                null;
            self.mutex.unlock();
            const s = subscriber orelse break;
            self.deleteSubscriber(s) catch break;
        }
        while (true) {
            self.mutex.lock();
            var mt_reader: ?*multi_topic_mod.Reader = null;
            var mt_it = self.multi_topics.valueIterator();
            while (mt_it.next()) |mt| {
                if (mt.*.readers.items.len > 0) {
                    mt_reader = mt.*.readers.items[mt.*.readers.items.len - 1];
                    break;
                }
            }
            self.mutex.unlock();
            const r = mt_reader orelse break;
            r.deinit();
        }
        while (true) {
            self.mutex.lock();
            var mt: ?*MultiTopic = null;
            var mt_it = self.multi_topics.valueIterator();
            if (mt_it.next()) |value| mt = value.*;
            self.mutex.unlock();
            const m = mt orelse break;
            self.deleteMultiTopic(m) catch break;
        }
        while (true) {
            self.mutex.lock();
            var cft: ?*ContentFilteredTopic = null;
            var cft_it = self.content_filtered_topics.valueIterator();
            if (cft_it.next()) |value| cft = value.*;
            self.mutex.unlock();
            const c = cft orelse break;
            self.deleteContentFilteredTopic(c) catch break;
        }
        while (true) {
            self.mutex.lock();
            var topic: ?*Topic = null;
            var it = self.topics.valueIterator();
            if (it.next()) |value| topic = value.*;
            self.mutex.unlock();
            const t = topic orelse break;
            self.deleteTopic(t) catch break;
        }
    }

    /// Delete a local reader: remove it, announce the SEDP dispose and free
    /// its storage. The caller must not use the reader afterwards.
    pub fn destroyReader(self: *Participant, reader: *LocalReader) void {
        self.application_poll.releaseLocalReader(reader);
        if (self.local_bus) |bus| bus.unregisterReader(reader);
        var found = false;
        self.mutex.lock();
        for (self.readers.items, 0..) |candidate, i| {
            if (candidate == reader) {
                _ = self.readers.orderedRemove(i);
                self.unindexLocalReaderLocked(reader);
                found = true;
                break;
            }
        }
        if (found) {
            for (self.writers.items) |writer| {
                var matched_index: usize = 0;
                while (matched_index < writer.matched.items.len) {
                    if (writer.matched.items[matched_index].guid.eql(reader.guid)) {
                        self.removeMatchedReaderLocked(writer, matched_index);
                        notifyWriterStatus(writer, .publication_matched);
                    } else matched_index += 1;
                }
            }
            if (reader.cft_ref) |cft| {
                for (cft.readers.items, 0..) |attached, index| {
                    if (attached == reader) {
                        _ = cft.readers.swapRemove(index);
                        break;
                    }
                }
                if (cft.users > 0) cft.users -= 1;
                reader.cft_ref = null;
                reader.cft_refresh_fn = null;
                reader.cft_refresh_context = null;
            }
            if (reader.topic_ref) |topic| {
                if (topic.users > 0) topic.users -= 1;
                reader.topic_ref = null;
            }
            if (reader.subscriber_ref) |subscriber| {
                for (subscriber.readers.items, 0..) |candidate, i| {
                    if (candidate == reader) {
                        _ = subscriber.readers.swapRemove(i);
                        break;
                    }
                }
                reader.subscriber_ref = null;
            }
            self.delivery_cache_dirty = true;
        }
        if (!found) {
            self.mutex.unlock();
            return;
        }
        const guid = reader.guid;
        const topic_copy = self.gpa.dupe(u8, reader.topic_name) catch null;
        self.pending_reader_frees.append(self.gpa, reader) catch {
            self.mutex.unlock();
            self.announceEndpointDispose(.reader, guid, reader.topic_name);
            reader.deinit(self.gpa);
            if (topic_copy) |topic| self.gpa.free(topic);
            return;
        };
        _ = self.pending_free_count.fetchAdd(1, .monotonic);
        self.mutex.unlock();
        if (topic_copy) |topic| {
            defer self.gpa.free(topic);
            self.announceEndpointDispose(.reader, guid, topic);
        }
    }

    fn readerQosToWriterQos(r: qos.ReaderQos) qos.WriterQos {
        return .{
            .reliability = r.reliability,
            .durability = r.durability,
            .partition = r.partition,
            .history = r.history,
            .resource_limits = r.resource_limits,
            .ownership = r.ownership,
            .destination_order = r.destination_order,
            .liveliness = r.liveliness,
            .deadline = r.deadline,
            .latency_budget = r.latency_budget,
            .data_representation = r.data_representation,
            .disable_positive_acks = r.disable_positive_acks,
            .presentation = r.presentation,
            .user_data = r.user_data,
            .topic_data = r.topic_data,
            .group_data = r.group_data,
            .properties = r.properties,
        };
    }

    fn endpointSupportsRepresentation(endpoint: *const EndpointRecord, representation: u16) bool {
        if (endpoint.data_representation_count == 0) return representation == 0;
        for (endpoint.data_representations[0..endpoint.data_representation_count]) |value| {
            if (value == representation) return true;
        }
        return false;
    }

    fn containsGuid(items: []const types.Guid, guid: types.Guid) bool {
        for (items) |item| {
            if (item.eql(guid)) return true;
        }
        return false;
    }

    fn removeGuid(items: *std.ArrayListUnmanaged(types.Guid), guid: types.Guid) bool {
        for (items.items, 0..) |item, i| {
            if (item.eql(guid)) {
                _ = items.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    fn assignabilityOptions(consistency: qos.TypeConsistency) xtypes.AssignabilityOptions {
        const effective = consistency.effective();
        return .{
            .ignore_sequence_bounds = effective.ignore_sequence_bounds,
            .ignore_string_bounds = effective.ignore_string_bounds,
            .ignore_member_names = effective.ignore_member_names,
            .prevent_type_widening = effective.prevent_type_widening,
            .force_type_validation = effective.force_type_validation,
        };
    }

    /// Type-object lookup for recursive assignability. The participant mutex
    /// is held by the caller, so the map is stable.
    fn lookupTypeObject(ctx: *anyopaque, hash: [14]u8, scc_length: i32, scc_index: i32) ?[]const u8 {
        const self: *Participant = @ptrCast(@alignCast(ctx));
        return self.type_objects.get(.{ .hash = hash, .scc_length = scc_length, .scc_index = scc_index });
    }

    /// Coercion capability advertised by the peer. The participant mutex must
    /// be held. `.flat` is the v1 flat-primitive subset, `.collections` adds
    /// primitive collections, `.nested` adds nested final structs, `.strings`
    /// adds string8/string16 members and `.enums` adds identical enums.
    const CoercionLevel = enum { none, flat, collections, nested, strings, enums };

    fn remoteCoercionLevelLocked(self: *Participant, prefix: types.GuidPrefix) CoercionLevel {
        if (!self.config.allow_primitive_widening) return .none;
        if (prefix.eql(self.guid_prefix)) return .enums;
        const props = self.participant_properties.getPtr(prefix) orelse return .none;
        if (props.find(coercion.capability_v5_property)) |value| {
            if (std.mem.eql(u8, value, coercion.capability_v5_value)) return .enums;
        }
        if (props.find(coercion.capability_v4_property)) |value| {
            if (std.mem.eql(u8, value, coercion.capability_v4_value)) return .strings;
        }
        if (props.find(coercion.capability_v3_property)) |value| {
            if (std.mem.eql(u8, value, coercion.capability_v3_value)) return .nested;
        }
        if (props.find(coercion.capability_v2_property)) |value| {
            if (std.mem.eql(u8, value, coercion.capability_v2_value)) return .collections;
        }
        if (props.find(coercion.capability_property)) |value| {
            if (std.mem.eql(u8, value, coercion.capability_value)) return .flat;
        }
        return .none;
    }

    /// Type compatibility for endpoint matching. When both sides advertise a
    /// minimal type id the ids must match, or the reader type must be
    /// assignable from the writer type. If either side lacks type information
    /// the XTypes fallback compares type names.
    fn endpointTypeMatchesLocked(
        self: *Participant,
        local_name: []const u8,
        local_hash: ?[14]u8,
        local_scc_length: i32,
        local_scc_index: i32,
        endpoint: *const EndpointRecord,
        local_is_reader: bool,
        options: xtypes.AssignabilityOptions,
        require_exact: bool,
    ) bool {
        if (local_hash == null or endpoint.type_hash == null) {
            // force_type_validation requires both sides to advertise type
            // information; otherwise fall back to the type name.
            if (options.force_type_validation) return false;
            return std.mem.eql(u8, local_name, endpoint.type_name);
        }
        const local = local_hash.?;
        const remote = endpoint.type_hash.?;
        if (std.mem.eql(u8, &local, &remote) and local_scc_length == endpoint.type_scc_length and local_scc_index == endpoint.type_scc_index) return true;
        // DISALLOW_TYPE_COERCION requires the same minimal type id, not an
        // assignable one.
        if (require_exact) return false;
        // Peers that use a different TypeObject encoding (for example
        // FastDDS 2.6's XTypes 1.2 layout) cannot be parsed by the strict
        // parsers. Under the default policy, fall back to the type name the
        // way DDS implementations do when type information is unavailable.
        const name_fallback = !require_exact and !options.force_type_validation and
            std.mem.eql(u8, local_name, endpoint.type_name);
        const local_object = self.type_objects.get(.{ .hash = local, .scc_length = local_scc_length, .scc_index = local_scc_index }) orelse return name_fallback;
        const remote_object = self.type_objects.get(.{ .hash = remote, .scc_length = endpoint.type_scc_length, .scc_index = endpoint.type_scc_index }) orelse return name_fallback;
        const resolver = xtypes.TypeObjectResolver{ .ctx = self, .lookup = lookupTypeObject };
        if (xtypes.parseMinimalStruct(local_object)) |local_info| {
            const remote_info = xtypes.parseMinimalStruct(remote_object) orelse return name_fallback;
            var effective = options;
            const level = self.remoteCoercionLevelLocked(endpoint.participant_guid.prefix);
            if (!options.prevent_type_widening and level != .none) {
                const reader_info = if (local_is_reader) &local_info else &remote_info;
                const writer_info = if (local_is_reader) &remote_info else &local_info;
                effective.allow_primitive_widening = switch (level) {
                    .enums => xtypes.enumCoercibleCompatible(reader_info, writer_info, resolver, 0),
                    .strings => xtypes.stringCoercibleCompatible(reader_info, writer_info, resolver, 0),
                    .nested => xtypes.nestedCoercibleCompatible(reader_info, writer_info, resolver, 0),
                    .collections => xtypes.coercibleCompatible(reader_info, writer_info),
                    .flat => xtypes.flatPrimitiveCompatible(reader_info, writer_info),
                    .none => false,
                };
            }
            return if (local_is_reader)
                xtypes.assignableWithResolver(&local_info, &remote_info, effective, resolver)
            else
                xtypes.assignableWithResolver(&remote_info, &local_info, effective, resolver);
        }
        if (xtypes.parseMinimalBitset(local_object)) |local_info| {
            const remote_info = xtypes.parseMinimalBitset(remote_object) orelse return name_fallback;
            return if (local_is_reader)
                xtypes.bitsetAssignableWithOptions(&local_info, &remote_info, options)
            else
                xtypes.bitsetAssignableWithOptions(&remote_info, &local_info, options);
        }
        if (xtypes.parseMinimalUnion(local_object)) |local_info| {
            const remote_info = xtypes.parseMinimalUnion(remote_object) orelse return name_fallback;
            return if (local_is_reader)
                xtypes.unionAssignableWithResolver(&local_info, &remote_info, options, resolver, 0)
            else
                xtypes.unionAssignableWithResolver(&remote_info, &local_info, options, resolver, 0);
        }
        if (xtypes.parseMinimalEnum(local_object)) |local_info| {
            const remote_info = xtypes.parseMinimalEnum(remote_object) orelse return name_fallback;
            return if (local_is_reader)
                xtypes.enumAssignableWithOptions(&local_info, &remote_info, options)
            else
                xtypes.enumAssignableWithOptions(&remote_info, &local_info, options);
        }
        if (xtypes.parseMinimalBitmask(local_object)) |local_info| {
            const remote_info = xtypes.parseMinimalBitmask(remote_object) orelse return name_fallback;
            return if (local_is_reader)
                xtypes.bitmaskAssignableWithOptions(&local_info, &remote_info, options)
            else
                xtypes.bitmaskAssignableWithOptions(&remote_info, &local_info, options);
        }
        return name_fallback;
    }

    /// Access-control gate for a discovered remote endpoint: the peer's
    /// verified permissions document must allow the operation on this topic
    /// and domain. Unknown peers or peers without a permissions document are
    /// allowed for interoperability; a document that denies the operation
    /// blocks the match. The participant mutex must be held.
    fn remoteEndpointAllowedLocked(
        self: *Participant,
        endpoint: *const EndpointRecord,
        op: security_permissions.Operation,
    ) bool {
        const security = if (self.security) |*context| context else return true;
        const peer_prefix = endpoint.participant_guid.prefix;
        if (!security.isAuthenticated(peer_prefix)) {
            // Unauthenticated peers may only communicate on topics that are
            // not protected, and only when the governance allows it.
            const domain = self.governance.domainRule(self.config.domain_id) orelse return false;
            if (!domain.allow_unauthenticated) return false;
            if (self.governance.topicRule(self.config.domain_id, endpoint.topic_name)) |rule| {
                if (rule.metadata_protection.protected() or rule.data_protection.protected())
                    return false;
            }
            return true;
        }
        const verdict = security.remoteAllows(
            peer_prefix,
            self.config.domain_id,
            endpoint.topic_name,
            endpoint.partition,
            endpoint.data_tags.slice(),
            op,
        ) orelse return true;
        return verdict;
    }

    fn matchInProcessReaderLocked(self: *Participant, reader: *LocalReader) void {
        if (!reader.isEnabled()) return;
        const local = self.local_topic_endpoints.getPtr(reader.topic_name) orelse return;
        var reader_endpoint = in_process_mod.readerEndpoint(reader);
        for (local.writers.items) |writer| {
            if (!writer.isEnabled()) continue;
            if (!qos.writersMatch(writer.qos, reader.qos)) continue;
            const endpoint = writer.loopback_endpoint orelse blk: {
                const created = self.gpa.create(EndpointRecord) catch continue;
                created.* = in_process_mod.writerEndpoint(writer);
                writer.loopback_endpoint = created;
                break :blk created;
            };
            in_process_mod.syncWriter(endpoint, writer);
            if (!self.endpointTypeMatchesLocked(reader.type_name, reader.type_hash, reader.type_scc_length, reader.type_scc_index, endpoint, true, assignabilityOptions(reader.qos.type_consistency), reader.qos.type_consistency.effective().kind == .disallow_type_coercion)) continue;
            self.addMatchedWriterLocked(reader, endpoint);
            self.addMatchedReaderLocked(writer, &reader_endpoint);
            self.delivery_cache_dirty = true;
        }
    }

    fn matchLocalWriterLocked(self: *Participant, writer: *LocalWriter) void {
        if (!writer.isEnabled()) return;
        if (self.local_topic_endpoints.getPtr(writer.topic_name)) |local| {
            for (local.readers.items) |reader| self.matchInProcessReaderLocked(reader);
        }
        const topic_entry = self.remote_topic_endpoints.getPtr(writer.topic_name) orelse return;
        for (topic_entry.readers.items) |guid| {
            const endpoint = self.remote_endpoints.getPtr(guid) orelse continue;
            if (!self.endpointTypeMatchesLocked(
                writer.type_name,
                writer.type_hash,
                writer.type_scc_length,
                writer.type_scc_index,
                endpoint,
                false,
                assignabilityOptions(endpoint.type_consistency),
                endpoint.type_consistency.effective().kind == .disallow_type_coercion,
            )) continue;
            if (!endpointSupportsRepresentation(endpoint, writer.qos.data_representation)) {
                continue;
            }
            if (!self.remoteEndpointAllowedLocked(endpoint, .subscribe)) continue;
            const reader_qos = qos.ReaderQos{
                .reliability = .{ .kind = endpoint.reliability },
                .durability = .{ .kind = endpoint.durability },
                .partition = endpoint.partition,
                .deadline = endpoint.deadline,
                .latency_budget = endpoint.latency_budget,
                .liveliness = endpoint.liveliness,
                .ownership = endpoint.ownership,
                .destination_order = endpoint.destination_order,
                .presentation = endpoint.presentation,
                .disable_positive_acks = endpoint.disable_positive_acks,
            };
            if (qos.firstIncompatibility(writer.qos, reader_qos)) |policy| {
                if (self.config.debug_packets) std.debug.print(
                    "writer \"{s}\" incompatible with remote reader: policy {d}\n",
                    .{ writer.topic_name, policy },
                );
                if (!containsGuid(writer.incompatible.items, endpoint.guid)) {
                    writer.incompatible.append(self.gpa, endpoint.guid) catch continue;
                    writer.incompatible_count += 1;
                    writer.incompatible_policy = policy;
                    notifyWriterStatus(writer, .offered_incompatible_qos);
                }
                continue;
            }
            _ = removeGuid(&writer.incompatible, endpoint.guid);
            if (self.config.debug_packets) std.debug.print(
                "writer \"{s}\" matched remote reader\n",
                .{writer.topic_name},
            );
            addMatchedReaderLocked(self, writer, endpoint);
        }
    }

    fn matchLocalReaderLocked(self: *Participant, reader: *LocalReader) void {
        if (!reader.isEnabled()) return;
        self.matchInProcessReaderLocked(reader);
        const topic_entry = self.remote_topic_endpoints.getPtr(reader.topic_name) orelse return;
        for (topic_entry.writers.items) |guid| {
            const endpoint = self.remote_endpoints.getPtr(guid) orelse continue;
            if (!self.endpointTypeMatchesLocked(
                reader.type_name,
                reader.type_hash,
                reader.type_scc_length,
                reader.type_scc_index,
                endpoint,
                true,
                assignabilityOptions(reader.qos.type_consistency),
                reader.qos.type_consistency.effective().kind == .disallow_type_coercion,
            )) continue;
            if (!endpointSupportsRepresentation(endpoint, reader.qos.data_representation)) continue;
            if (!self.remoteEndpointAllowedLocked(endpoint, .publish)) continue;
            const writer_qos = qos.WriterQos{
                .reliability = .{ .kind = endpoint.reliability },
                .durability = .{ .kind = endpoint.durability },
                .partition = endpoint.partition,
                .deadline = endpoint.deadline,
                .latency_budget = endpoint.latency_budget,
                .liveliness = endpoint.liveliness,
                .ownership = endpoint.ownership,
                .destination_order = endpoint.destination_order,
                .presentation = endpoint.presentation,
                .disable_positive_acks = endpoint.disable_positive_acks,
            };
            if (qos.firstIncompatibility(writer_qos, reader.qos)) |policy| {
                if (!containsGuid(reader.incompatible.items, endpoint.guid)) {
                    reader.incompatible.append(self.gpa, endpoint.guid) catch continue;
                    reader.incompatible_count += 1;
                    reader.incompatible_policy = policy;
                    notifyReaderStatus(reader, .requested_incompatible_qos);
                }
                continue;
            }
            _ = removeGuid(&reader.incompatible, endpoint.guid);
            addMatchedWriterLocked(self, reader, endpoint);
        }
    }

    /// Recompute the per-remote-writer delivery match set. Called whenever a
    /// local reader or a remote endpoint appears, disappears, or changes QoS.
    /// The participant mutex must be held.
    fn rebuildDeliveryCacheLocked(self: *Participant) void {
        var complete = true;
        var it = self.remote_endpoints.valueIterator();
        while (it.next()) |endpoint| complete = self.rebuildEndpointDeliveryLocked(endpoint) and complete;
        for (self.writers.items) |writer| {
            if (writer.loopback_endpoint) |endpoint| complete = self.rebuildEndpointDeliveryLocked(endpoint) and complete;
        }
        self.delivery_cache_dirty = !complete;
    }

    fn rebuildEndpointDeliveryLocked(self: *Participant, endpoint: *EndpointRecord) bool {
        return @import("reader/delivery_cache.zig").rebuild(endpoint, self.readers.items, self.gpa);
    }

    fn notifyWriterFilter(
        writer: *LocalWriter,
        reader_guid: types.Guid,
        filter: ?content_filter.Property,
    ) void {
        if (writer.content_filter_callback) |callback| {
            callback(writer.content_filter_context, reader_guid, filter);
        }
    }

    fn removeMatchedReaderLocked(self: *Participant, writer: *LocalWriter, index: usize) void {
        self.repair_queue.cancelReader(writer.guid, writer.matched.items[index].guid);
        self.publishRepairDeadlineLocked();
        _ = writer.matched.orderedRemove(index);
        self.refreshWriterIpcRoutesLocked(writer);
    }

    fn addMatchedReaderLocked(self: *Participant, writer: *LocalWriter, endpoint: *const EndpointRecord) void {
        for (writer.matched.items) |existing| {
            if (existing.guid.eql(endpoint.guid)) return;
        }
        const locator = self.locatorForEndpointLocked(endpoint);
        writer.matched.append(self.gpa, .{
            .guid = endpoint.guid,
            .in_process = endpoint.in_process,
            .locator = locator,
            .reliable = endpoint.reliability == .reliable,
            .ipc_capability = parseEndpointIpcCapability(endpoint, ipc_capability_mod.property_name),
            .initial_heartbeat_sn = if (endpoint.reliability == .reliable and endpoint.durability == .volatile_) writer.next_sn else 0,
            .disable_positive_acks = endpoint.disable_positive_acks,
            .protected = endpoint.has_security_info and endpoint.security_info.hasProtection(),
        }) catch return;
        self.refreshWriterIpcRoutesLocked(writer);
        if (endpoint.content_filter.filter_expression.len != 0) {
            notifyWriterFilter(writer, endpoint.guid, endpoint.content_filter.view());
        }
        writer.matched_total += 1;
        writer.matched_last_handle = endpoint.guid.toBytes();
        notifyWriterStatus(writer, .publication_matched);
    }

    fn addMatchedWriterLocked(self: *Participant, reader: *LocalReader, endpoint: *const EndpointRecord) void {
        for (reader.matched.items) |existing| {
            if (existing.guid.eql(endpoint.guid)) return;
        }
        const locator = self.locatorForEndpointLocked(endpoint);
        // Allocate mixed SHM/RTPS duplicate tracking during discovery, so
        // direct borrowed takes never allocate on their steady-state path.
        if (self.local_bus != null) {
            if (self.endpointForWriterLocked(endpoint.guid)) |record| _ = record.ensureRx(self.gpa) catch {};
        }
        reader.matched.append(self.gpa, .{
            .guid = endpoint.guid,
            .in_process = endpoint.in_process,
            .first_sn = if (endpoint.in_process and reader.qos.durability.kind == .volatile_) endpoint.local_next_sn else 1,
            .locator = locator,
            .reliable = endpoint.reliability == .reliable,
            .ipc_capability = parseEndpointIpcCapability(endpoint, ipc_capability_mod.publisher_property_name),
            .durable = endpoint.durability != .volatile_,
            .last_liveliness_ns = types.monotonicNanos(),
            .protected = endpoint.has_security_info and endpoint.security_info.hasProtection(),
        }) catch return;
        self.bumpReaderBypassEpoch();
        self.refreshReaderIpcRoutesLocked(reader);
        if (endpoint.reliability == .reliable) _ = reader.reliable_matched.fetchAdd(1, .monotonic);
        // A reliable TCP writer may be waiting for this side to dial (FastDDS
        // treats the lower listening port as the passive side). Open the
        // stream now so data and heartbeats can flow without waiting for a
        // heartbeat that cannot arrive before the connection exists.
        if (endpoint.reliability == .reliable) {
            if (locator) |loc| {
                if (loc.isTcp()) {
                    if (self.addressForLocator(loc)) |addr| {
                        self.pending_tcp_connects.append(self.gpa, addr) catch {};
                        self.tcp_connect_pending.store(true, .release);
                    }
                }
            }
        }
        self.delivery_cache_dirty = true;
        reader.matched_total += 1;
        reader.matched_last_handle = endpoint.guid.toBytes();
        reader.liveliness_alive += 1;
        notifyReaderStatus(reader, .subscription_matched);
        notifyReaderStatus(reader, .liveliness_changed);
    }

    /// Drop matched entries whose remote endpoint disappeared or no longer
    /// satisfies the local QoS. The participant mutex must be held.
    fn reconcileWriterMatchesLocked(self: *Participant, writer: *LocalWriter) void {
        if (!writer.isEnabled()) return;
        defer self.refreshWriterIpcRoutesLocked(writer);
        var i: usize = 0;
        while (i < writer.matched.items.len) {
            const guid = writer.matched.items[i].guid;
            var keep = false;
            if (writer.matched.items[i].in_process) {
                for (self.readers.items) |reader| {
                    if (!reader.guid.eql(guid)) continue;
                    const local_endpoint = in_process_mod.readerEndpoint(reader);
                    keep = reader.isEnabled() and qos.writersMatch(writer.qos, reader.qos) and
                        self.endpointTypeMatchesLocked(writer.type_name, writer.type_hash, writer.type_scc_length, writer.type_scc_index, &local_endpoint, false, assignabilityOptions(reader.qos.type_consistency), reader.qos.type_consistency.effective().kind == .disallow_type_coercion);
                }
            }
            if (self.remote_endpoints.getPtr(guid)) |endpoint| {
                if (endpoint.kind == .reader and
                    std.mem.eql(u8, endpoint.topic_name, writer.topic_name) and
                    self.endpointTypeMatchesLocked(
                        writer.type_name,
                        writer.type_hash,
                        writer.type_scc_length,
                        writer.type_scc_index,
                        endpoint,
                        false,
                        assignabilityOptions(endpoint.type_consistency),
                        endpoint.type_consistency.effective().kind == .disallow_type_coercion,
                    ) and
                    endpointSupportsRepresentation(endpoint, writer.qos.data_representation))
                {
                    const reader_qos = qos.ReaderQos{
                        .reliability = .{ .kind = endpoint.reliability },
                        .durability = .{ .kind = endpoint.durability },
                        .partition = endpoint.partition,
                        .deadline = endpoint.deadline,
                        .latency_budget = endpoint.latency_budget,
                        .liveliness = endpoint.liveliness,
                        .ownership = endpoint.ownership,
                        .destination_order = endpoint.destination_order,
                        .presentation = endpoint.presentation,
                        .disable_positive_acks = endpoint.disable_positive_acks,
                    };
                    keep = qos.firstIncompatibility(writer.qos, reader_qos) == null and
                        self.remoteEndpointAllowedLocked(endpoint, .subscribe);
                }
            }
            if (keep) {
                if (self.remote_endpoints.getPtr(guid)) |endpoint| {
                    writer.matched.items[i].ipc_capability = parseEndpointIpcCapability(endpoint, ipc_capability_mod.property_name);
                }
                i += 1;
            } else {
                self.removeMatchedReaderLocked(writer, i);
                notifyWriterFilter(writer, guid, null);
                if (writer.retired and writer.matched.items.len == 0) {
                    writer.retired_at_ns = types.monotonicNanos();
                }
                notifyWriterStatus(writer, .publication_matched);
            }
        }
    }

    fn reconcileReaderMatchesLocked(self: *Participant, reader: *LocalReader) void {
        if (!reader.isEnabled()) return;
        defer {
            self.bumpReaderBypassEpoch();
            self.refreshReaderIpcRoutesLocked(reader);
        }
        var i: usize = 0;
        while (i < reader.matched.items.len) {
            const guid = reader.matched.items[i].guid;
            var keep = false;
            if (reader.matched.items[i].in_process) {
                for (self.writers.items) |writer| {
                    if (!writer.guid.eql(guid)) continue;
                    const local_endpoint = in_process_mod.writerEndpoint(writer);
                    keep = writer.isEnabled() and qos.writersMatch(writer.qos, reader.qos) and
                        self.endpointTypeMatchesLocked(reader.type_name, reader.type_hash, reader.type_scc_length, reader.type_scc_index, &local_endpoint, true, assignabilityOptions(reader.qos.type_consistency), reader.qos.type_consistency.effective().kind == .disallow_type_coercion);
                }
            }
            if (self.remote_endpoints.getPtr(guid)) |endpoint| {
                if (endpoint.kind == .writer and
                    std.mem.eql(u8, endpoint.topic_name, reader.topic_name) and
                    self.endpointTypeMatchesLocked(
                        reader.type_name,
                        reader.type_hash,
                        reader.type_scc_length,
                        reader.type_scc_index,
                        endpoint,
                        true,
                        assignabilityOptions(reader.qos.type_consistency),
                        reader.qos.type_consistency.effective().kind == .disallow_type_coercion,
                    ) and
                    endpointSupportsRepresentation(endpoint, reader.qos.data_representation))
                {
                    const writer_qos = qos.WriterQos{
                        .reliability = .{ .kind = endpoint.reliability },
                        .durability = .{ .kind = endpoint.durability },
                        .partition = endpoint.partition,
                        .deadline = endpoint.deadline,
                        .latency_budget = endpoint.latency_budget,
                        .liveliness = endpoint.liveliness,
                        .ownership = endpoint.ownership,
                        .destination_order = endpoint.destination_order,
                        .presentation = endpoint.presentation,
                        .disable_positive_acks = endpoint.disable_positive_acks,
                    };
                    keep = qos.firstIncompatibility(writer_qos, reader.qos) == null and
                        self.remoteEndpointAllowedLocked(endpoint, .publish);
                }
            }
            if (keep) {
                if (self.remote_endpoints.getPtr(guid)) |endpoint| {
                    reader.matched.items[i].ipc_capability = parseEndpointIpcCapability(endpoint, ipc_capability_mod.publisher_property_name);
                }
                i += 1;
            } else {
                const removed = reader.matched.items[i];
                if (removed.reliable) _ = reader.reliable_matched.fetchSub(1, .monotonic);
                _ = reader.matched.orderedRemove(i);
                self.bumpReaderBypassEpoch();
                self.delivery_cache_dirty = true;
                notifyReaderStatus(reader, .subscription_matched);
            }
        }
    }

    fn locatorForEndpointLocked(self: *Participant, endpoint: *const EndpointRecord) ?types.Locator {
        if (self.user_uc6.fd >= 0) {
            if (endpoint.unicast_v6) |locator| return locator;
            if (self.participants.get(endpoint.participant_guid.prefix)) |peer| {
                if (peer.default_unicast_v6) |locator| return locator;
            }
        }
        if (endpoint.unicast) |locator| return locator;
        if (endpoint.unicast_tcp) |locator| return locator;
        if (self.participants.get(endpoint.participant_guid.prefix)) |peer| {
            if (self.preferredPeerLocator(
                peer.default_unicast_all[0..peer.default_unicast_all_count],
                null,
                peer.default_unicast,
            )) |locator| return locator;
            if (peer.default_unicast_tcp) |locator| return locator;
        }
        return null;
    }

    /// Store a minimal TypeObject so the TypeLookup service can answer for
    /// this participant's endpoints.
    fn registerTypeObject(self: *Participant, hash: [14]u8, scc_length: i32, scc_index: i32, object: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key = TypeObjectKey{ .hash = hash, .scc_length = scc_length, .scc_index = scc_index };
        if (self.type_objects.contains(key)) return;
        const object_copy = try self.gpa.dupe(u8, object);
        errdefer self.gpa.free(object_copy);
        try self.type_objects.put(self.gpa, key, object_copy);
    }

    fn readerContentFilter(reader: *const LocalReader) ?content_filter.Property {
        if (reader.content_filter_owned.filter_expression.len == 0) return null;
        return reader.content_filter_owned.view();
    }

    /// Re-announce a writer after creation or a QoS change. Useful when a
    /// peer may have missed the original SEDP announcement.
    pub fn reannounceWriter(self: *Participant, writer: *LocalWriter) void {
        if (!writer.isEnabled()) return;
        self.announceEndpoint(
            .writer,
            writer.guid,
            writer.topic_name,
            writer.type_name,
            writer.qos,
            "",
            writer.type_information,
            .{},
            writer.qos.disable_positive_acks,
            null,
            writer.qos.data_tags,
            writer.type_max_size,
        ) catch {};
    }

    /// Re-announce a reader after its advertised content filter changed.
    pub fn reannounceReader(self: *Participant, reader: *LocalReader) void {
        if (!reader.isEnabled()) return;
        self.announceEndpoint(
            .reader,
            reader.guid,
            reader.topic_name,
            reader.type_name,
            readerQosToWriterQos(reader.qos),
            "",
            reader.type_information,
            reader.qos.type_consistency,
            reader.qos.disable_positive_acks,
            readerContentFilter(reader),
            reader.qos.data_tags,
            reader.type_max_size,
        ) catch {};
    }

    fn announceEndpoint(
        self: *Participant,
        kind: sedp.EndpointKind,
        guid: types.Guid,
        topic_name: []const u8,
        type_name: []const u8,
        endpoint_qos: qos.WriterQos,
        entity_name: []const u8,
        type_information: []const u8,
        type_consistency: qos.TypeConsistency,
        disable_positive_acks: bool,
        content_filter_prop: ?content_filter.Property,
        data_tags_prop: []const data_tags.Tag,
        type_max_size: u32,
    ) Error!void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        const udp_endpoint = !self.config.tcp_only and self.config.tcp_dialect != .fastdds;
        var extra_ips_buf: [spdp.max_extra_locators][4]u8 = undefined;
        const extra_ips = self.extraInterfaceIps(&extra_ips_buf);
        var endpoint_extra = [_]?types.Locator{null} ** 8;
        if (udp_endpoint) {
            for (extra_ips, 0..) |ip, i| {
                endpoint_extra[i] = types.Locator.udpV4(ip, self.ports.unicast_user);
            }
        }
        var effective_qos = endpoint_qos;
        var properties: std.ArrayList(property.Property) = .empty;
        defer properties.deinit(self.gpa);
        for (endpoint_qos.properties.properties) |prop| {
            if (std.mem.eql(u8, prop.name, ipc_capability_mod.property_name) or
                std.mem.eql(u8, prop.name, ipc_capability_mod.publisher_property_name)) continue;
            properties.append(self.gpa, prop) catch return error.OutOfMemory;
        }
        var capability_buffer: [96]u8 = undefined;
        if (self.security == null) {
            if (self.local_bus) |bus| {
                if (bus.endpointCapability(topic_name, guid, kind == .reader)) |capability| {
                    const value = capability.format(&capability_buffer) catch return error.InvalidConfig;
                    properties.append(self.gpa, .{
                        .name = if (kind == .reader) ipc_capability_mod.property_name else ipc_capability_mod.publisher_property_name,
                        .value = value,
                    }) catch return error.OutOfMemory;
                }
            }
        }
        effective_qos.properties.properties = properties.items;
        try sedp.writeEndpointData(self.gpa, &payload, .{
            .guid = guid,
            .participant_guid = types.Guid.init(self.guid_prefix, types.EntityId.participant),
            .kind = kind,
            .topic_name = topic_name,
            .type_name = type_name,
            .qos = effective_qos,
            .type_consistency = type_consistency,
            .disable_positive_acks = disable_positive_acks,
            .unicast_locator = if (!udp_endpoint)
                null
            else
                types.Locator.udpV4(self.local_ip, self.ports.unicast_user),
            .unicast_locator_extra = endpoint_extra,
            .unicast_locator_v6 = if (self.ipv6_enabled and self.config.tcp_dialect != .fastdds)
                types.Locator.udpV6(self.local_ip6, self.ports.unicast_user)
            else
                null,
            .unicast_locator_tcp = self.tcpLocator(self.ports.unicast_user),
            .entity_name = entity_name,
            .type_information = if (type_information.len != 0) type_information else null,
            .content_filter = content_filter_prop,
            .data_tags = data_tags_prop,
            .type_max_size = type_max_size,
            .security_info = if (self.security != null)
                self.governance.endpointSecurityInfo(self.config.domain_id, topic_name)
            else
                null,
            .vendor_id = self.advertisedVendorId(),
        });

        const secure = self.endpointDiscoveryProtected(topic_name);
        const state = if (kind == .writer)
            (if (secure) &self.sedp_pub_secure else &self.sedp_pub)
        else
            (if (secure) &self.sedp_sub_secure else &self.sedp_sub);
        self.mutex.lock();
        const sn = state.next_sn;
        state.next_sn += 1;
        const copy = self.gpa.dupe(u8, payload.items) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.appendSedpSampleLocked(state, .{ .sn = types.SequenceNumber.fromI64(sn), .payload = copy }) catch {
            self.gpa.free(copy);
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();

        try self.sendSedpToAll(state, sn, payload.items);
    }

    /// Append a SEDP sample and trim the retransmission history. The
    /// participant mutex must be held.
    fn appendSedpSampleLocked(self: *Participant, state: *SedpWriterState, sample: Sample) !void {
        try state.samples.append(self.gpa, sample);
        const limit = self.config.sedp_history_limit;
        if (state.samples.items.len <= limit) return;
        // Never evict a sample a known peer has not acknowledged: a burst of
        // endpoint creation would otherwise discard announcements before the
        // peer's first ACKNACK, permanently losing those endpoints.
        var watermark: i64 = state.acked_through;
        if (state.peer_acks.count() != 0) {
            watermark = std.math.maxInt(i64);
            var it = state.peer_acks.valueIterator();
            while (it.next()) |ack| watermark = @min(watermark, ack.*);
            if (watermark == std.math.maxInt(i64)) watermark = 0;
        }
        while (state.samples.items.len > limit and state.samples.items[0].sn.toI64() <= watermark) {
            const old = state.samples.orderedRemove(0);
            self.gpa.free(old.payload);
            if (old.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
        }
        // Safety valve for a peer that stays silent longer than its lease:
        // bound memory even when the watermark never advances.
        const hard_cap = limit * 4;
        while (state.samples.items.len > hard_cap) {
            const old = state.samples.orderedRemove(0);
            self.gpa.free(old.payload);
            if (old.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
        }
    }

    /// Announce that a local endpoint was deleted. The dispose is key-only:
    /// the endpoint GUID travels in the inline key hash.
    fn announceEndpointDispose(
        self: *Participant,
        kind: sedp.EndpointKind,
        guid: types.Guid,
        topic_name: []const u8,
    ) void {
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        qb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(3)) catch return;
        qb.addGuid(parameter.PID_KEY_HASH, guid) catch return;
        qb.addSentinel() catch return;

        // A key-only DATA still needs a serialized key payload: CycloneDDS
        // rejects a K-flagged submessage that ends at the inline QoS.
        var payload_buf: std.ArrayList(u8) = .empty;
        defer payload_buf.deinit(self.gpa);
        _ = cdr.beginEncapsulated(self.gpa, &payload_buf, .pl_cdr_le) catch return;
        var key_params = parameter.Builder.init(self.gpa, &payload_buf, .little);
        key_params.addGuid(parameter.PID_ENDPOINT_GUID, guid) catch return;
        key_params.addSentinel() catch return;

        const secure = self.endpointDiscoveryProtected(topic_name);
        const state = if (kind == .writer)
            (if (secure) &self.sedp_pub_secure else &self.sedp_pub)
        else
            (if (secure) &self.sedp_sub_secure else &self.sedp_sub);
        self.mutex.lock();
        const sn = state.next_sn;
        state.next_sn += 1;
        const qos_copy = self.gpa.dupe(u8, qos_buf.items) catch {
            self.mutex.unlock();
            return;
        };
        const payload_copy = self.gpa.dupe(u8, payload_buf.items) catch {
            self.gpa.free(qos_copy);
            self.mutex.unlock();
            return;
        };
        self.appendSedpSampleLocked(state, .{
            .sn = types.SequenceNumber.fromI64(sn),
            .payload = payload_copy,
            .inline_qos = qos_copy,
            .key = true,
        }) catch {
            self.gpa.free(payload_copy);
            self.gpa.free(qos_copy);
            self.mutex.unlock();
            return;
        };
        self.mutex.unlock();

        self.sendSedpFullToAll(state, sn, payload_buf.items, qos_buf.items, true) catch {};
    }

    const SedpDest = struct {
        prefix: types.GuidPrefix,
        addr: transport.Address,
    };

    /// Collect SEDP destinations into an allocated slice. The caller frees it.
    fn collectSedpDestinationsAlloc(self: *Participant) ![]SedpDest {
        // Discovery Server clients are spokes: they send endpoint discovery to
        // their servers only, and the server relays it to the clients that
        // need it. Sending SEDP directly to relayed peers would bypass the
        // server's relevance filtering (and its SUPER_CLIENT handling).
        if (self.config.discovery_servers.len != 0 and self.ds_server == null) {
            var direct: std.ArrayListUnmanaged(SedpDest) = .empty;
            errdefer direct.deinit(self.gpa);
            try direct.ensureTotalCapacity(self.gpa, self.config.discovery_servers.len);
            for (self.config.discovery_servers, 0..) |server, i| {
                direct.appendAssumeCapacity(.{
                    .prefix = self.discoveryServerPrefixAt(i),
                    .addr = server,
                });
            }
            return direct.toOwnedSlice(self.gpa);
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        var list: std.ArrayListUnmanaged(SedpDest) = .empty;
        errdefer list.deinit(self.gpa);
        var it = self.participants.valueIterator();
        while (it.next()) |peer| {
            if (self.meta_uc6.fd >= 0) {
                if (peer.metatraffic_unicast_v6) |locator| {
                    if (locator.ip6()) |ip| {
                        try list.append(self.gpa, .{
                            .prefix = peer.guid_prefix,
                            .addr = .{ .family = .v6, .ip6 = ip, .port = locator.portU16() },
                        });
                        continue;
                    }
                }
            }
            const locator = peer.metatraffic_unicast orelse peer.metatraffic_unicast_tcp orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            try list.append(self.gpa, .{
                .prefix = peer.guid_prefix,
                .addr = dest,
            });
        }
        return list.toOwnedSlice(self.gpa);
    }

    fn manualLivelinessIntervalNs(self: *Participant) ?i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var interval: ?i64 = null;
        for (self.writers.items) |writer| {
            if (writer.qos.liveliness.kind != .manual_by_participant) continue;
            const lease_ns = writer.qos.liveliness.lease_duration.toNanos();
            if (lease_ns <= 0 or writer.qos.liveliness.lease_duration.isInfinite()) continue;
            const candidate = @max(@divTrunc(lease_ns, 3), 10 * std.time.ns_per_ms);
            if (interval == null or candidate < interval.?) interval = candidate;
        }
        return interval;
    }

    fn sendPmdToAll(self: *Participant, kind: pmd.Kind) void {
        const dests = self.collectSedpDestinationsAlloc() catch return;
        defer self.gpa.free(dests);
        if (dests.len == 0) return;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        pmd.write(self.gpa, &payload, self.guid_prefix, kind, &.{0}) catch return;
        const sn = self.pmd_sn;
        self.pmd_sn = self.pmd_sn.add(1);
        for (dests) |dest| {
            self.sendPmdData(dest.addr, dest.prefix, sn, payload.items) catch {};
        }
        self.pmd_tx_count += 1;
    }

    fn sendPmdToPeer(self: *Participant, locator: types.Locator, prefix: types.GuidPrefix) void {
        const dest = self.addressForLocator(locator) orelse return;
        const kind: pmd.Kind = if (self.manualLivelinessIntervalNs() != null) .manual_liveliness else .automatic_liveliness;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        pmd.write(self.gpa, &payload, self.guid_prefix, kind, &.{0}) catch return;
        const sn = self.pmd_sn;
        self.pmd_sn = self.pmd_sn.add(1);
        self.sendPmdData(dest, prefix, sn, payload.items) catch {};
        self.pmd_tx_count += 1;
    }

    fn sendPmdData(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        sn: types.SequenceNumber,
        payload: []const u8,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        var secure = false;
        if (self.pmd_writer) |*state| {
            if (state.message_ctx) |*context| {
                secure = true;
                var sub_buf: std.ArrayList(u8) = .empty;
                defer sub_buf.deinit(self.gpa);
                var sub = try wire.Builder.initSubmessages(self.gpa, &sub_buf, .little);
                try sub.addData(
                    types.EntityId.participant_message_secure_reader,
                    types.EntityId.participant_message_secure_writer,
                    sn,
                    null,
                    payload,
                    false,
                );
                const encoded = try sec_crypto.encodeSubmessage(context, self.gpa, sub_buf.items, &.{});
                defer self.gpa.free(encoded);
                try builder.buf.appendSlice(self.gpa, encoded);
            }
        }
        if (!secure) {
            try builder.addData(
                types.EntityId.unknown,
                types.EntityId.participant_message_writer,
                sn,
                null,
                payload,
                false,
            );
        }
        try self.transmit(self.metaSocketFor(dest), dest, prefix, self.tx_buf.items, secure);
    }

    fn handleParticipantMessage(self: *Participant, view: wire.DataView) void {
        const message = pmd.parse(view.payload) catch return;
        if (message.prefix.eql(self.guid_prefix)) return;
        self.pmd_rx_count += 1;
        const now = types.monotonicNanos();
        self.mutex.lock();
        // Any ParticipantMessage asserts automatic participant liveliness.
        if (self.participants.getPtr(message.prefix)) |peer| {
            peer.last_seen_ns = now;
        }
        if (message.kind == .manual_liveliness) {
            for (self.readers.items) |reader| {
                if (reader.qos.liveliness.kind != .manual_by_participant) continue;
                for (reader.matched.items) |*matched| {
                    if (matched.guid.prefix.eql(message.prefix)) matched.last_liveliness_ns = now;
                }
            }
        }
        self.mutex.unlock();
    }

    fn sendStatelessMessage(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        sn: i64,
        payload: []const u8,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(
            types.EntityId.unknown,
            types.EntityId.stateless_message_writer,
            types.SequenceNumber.fromI64(sn),
            null,
            payload,
            false,
        );
        try self.sendMeta(dest, self.tx_buf.items);
    }

    fn ensureWriterSecurity(self: *Participant, writer: *LocalWriter) *security_endpoint.WriterState {
        if (writer.security == null) {
            var prng = osRandom();
            writer.security = security_endpoint.WriterState.init(
                prng.random(),
                self.next_security_key_id,
                .aes256_gcm,
                .aes256_gcm,
            );
            self.next_security_key_id +%= 2;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        return &writer.security.?;
    }

    /// Send a crypto exchange payload over the builtin
    /// ParticipantVolatileMessageSecure endpoint. The submessage is protected
    /// with the participant key-exchange material.
    fn sendVolatileSecurePayload(
        self: *Participant,
        peer_prefix: types.GuidPrefix,
        kx: *const security_keyexchange.KeyExchangeMaterial,
        sn: i64,
        payload: []const u8,
    ) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var sub_buf: std.ArrayList(u8) = .empty;
        defer sub_buf.deinit(self.gpa);
        const submessage = security_endpoint.buildVolatileDataSubmessage(
            self.gpa,
            &sub_buf,
            sn,
            payload,
        ) catch return false;
        var prng = osRandom();
        const protected = security_endpoint.protectVolatileSubmessage(
            arena,
            kx,
            submessage,
            prng.random(),
        ) catch return false;

        const dest = self.securityPeerAddressLocked(peer_prefix) orelse return false;
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little) catch return false;
        builder.addInfoDst(peer_prefix) catch return false;
        builder.addInfoTimestamp(types.Timestamp.now()) catch return false;
        self.tx_buf.appendSlice(self.gpa, protected) catch return false;
        self.sendMeta(dest, self.tx_buf.items) catch {};
        return true;
    }

    /// Announce a local writer's key material to a protected remote reader
    /// over the builtin ParticipantVolatileMessageSecure endpoint.
    fn sendWriterCryptoTokens(
        self: *Participant,
        writer: *LocalWriter,
        reader: *MatchedReader,
    ) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(reader.guid.prefix)) return;
        const kx = security.keyExchangeMaterial(reader.guid.prefix) orelse return;
        const state = self.ensureWriterSecurity(writer);
        if (!state.protected()) return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var receiver: ?security_endpoint.ReceiverMaterial = null;
        const rule = self.governance.topicRule(self.config.domain_id, writer.topic_name);
        if (rule) |topic_rule| {
            if (topic_rule.metadata_protection.originAuthenticated()) {
                writer.origin_mutex.lock();
                const entry = writer.origin_keys.getOrPut(self.gpa, reader.guid) catch {
                    writer.origin_mutex.unlock();
                    return;
                };
                if (!entry.found_existing) {
                    var prng = osRandom();
                    entry.value_ptr.* = .{
                        .key_id = self.next_security_key_id,
                        .master_key = undefined,
                    };
                    prng.random().bytes(&entry.value_ptr.master_key);
                    self.next_security_key_id +%= 1;
                    if (self.next_security_key_id == 0) self.next_security_key_id = 1;
                }
                receiver = .{
                    .key_id = entry.value_ptr.key_id,
                    .master_key = entry.value_ptr.master_key,
                };
                writer.origin_mutex.unlock();
            }
        }
        const tokens = security_endpoint.buildDatawriterTokensWithReceiver(arena, state, receiver) catch return;
        self.volatile_sn += 1;
        const payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            reader.guid.prefix,
            self.volatile_sn,
            writer.guid,
            reader.guid,
            security_endpoint.datawriter_tokens_class_id,
            tokens,
        ) catch return;
        if (!self.sendVolatileSecurePayload(reader.guid.prefix, &kx, self.volatile_sn, payload))
            return;
        reader.security_tokens_sent = true;
        reader.security_token_attempts +|= 1;
    }

    /// Announce a local reader's key material to a protected remote writer.
    fn sendReaderCryptoTokens(
        self: *Participant,
        reader: *LocalReader,
        writer: *MatchedWriter,
    ) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(writer.guid.prefix)) return;
        const kx = security.keyExchangeMaterial(writer.guid.prefix) orelse return;
        const state = if (reader.security) |*s| s else return;
        if (!state.protected) return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const tokens = security_endpoint.buildDatareaderTokens(arena, state) catch return;
        self.volatile_sn += 1;
        const payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            writer.guid.prefix,
            self.volatile_sn,
            reader.guid,
            writer.guid,
            security_endpoint.datareader_tokens_class_id,
            tokens,
        ) catch return;
        if (!self.sendVolatileSecurePayload(writer.guid.prefix, &kx, self.volatile_sn, payload))
            return;
        writer.security_token_attempts +|= 1;
    }

    fn secureReaderEntity(index: usize) types.EntityId {
        return if (index == 0)
            types.EntityId.sedp_publications_secure_reader
        else
            types.EntityId.sedp_subscriptions_secure_reader;
    }

    fn secureWriterEntity(index: usize) types.EntityId {
        return if (index == 0)
            types.EntityId.sedp_publications_secure_writer
        else
            types.EntityId.sedp_subscriptions_secure_writer;
    }

    /// Participant mutex must be held.
    fn ensureSecureReaderKeys(self: *Participant, index: usize) *security_endpoint.ReaderState {
        if (self.secure_reader_keys[index] == null) {
            var prng = osRandom();
            self.secure_reader_keys[index] = security_endpoint.ReaderState.init(
                prng.random(),
                self.next_security_key_id,
                true,
            );
            self.next_security_key_id +%= 2;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        return &self.secure_reader_keys[index].?;
    }

    /// Participant mutex must be held.
    fn ensureSecureWriterKeys(self: *Participant, index: usize) *security_endpoint.WriterState {
        if (self.secure_writer_keys[index] == null) {
            var prng = osRandom();
            const domain = self.governance.domainRule(self.config.domain_id);
            const kind = if (domain) |rule| transformFor(rule.discovery_protection) else null;
            self.secure_writer_keys[index] = security_endpoint.WriterState.init(
                prng.random(),
                self.next_security_key_id,
                kind,
                null,
            );
            self.next_security_key_id +%= 2;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        return &self.secure_writer_keys[index].?;
    }

    fn secureSedpIndex(writer_id: types.EntityId) ?usize {
        if (writer_id.eql(types.EntityId.sedp_publications_secure_writer)) return 0;
        if (writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer)) return 1;
        return null;
    }

    fn secureSedpReaderFor(writer_id: types.EntityId) ?types.EntityId {
        if (writer_id.eql(types.EntityId.sedp_publications_secure_writer))
            return types.EntityId.sedp_publications_secure_reader;
        if (writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
            return types.EntityId.sedp_subscriptions_secure_reader;
        return null;
    }

    fn secureWriterKeyFor(self: *Participant, writer_id: types.EntityId) ?security_endpoint.KeyMaterial {
        const index = secureSedpIndex(writer_id) orelse return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.ensureSecureWriterKeys(index).message;
    }

    /// Whether the domain's discovery protection kind enables the secure
    /// discovery endpoints.
    fn discoveryProtectionEnabled(self: *const Participant) bool {
        const domain = self.governance.domainRule(self.config.domain_id) orelse return false;
        return domain.discovery_protection.protected();
    }

    fn discoveryOriginAuthenticated(self: *const Participant) bool {
        const domain = self.governance.domainRule(self.config.domain_id) orelse return false;
        return domain.discovery_protection.originAuthenticated();
    }

    /// Get or create the receiver-specific key shared with one peer for a
    /// builtin secure discovery writer. The participant mutex must be held.
    fn ensureBuiltinOriginKey(
        self: *Participant,
        map: *std.AutoHashMapUnmanaged(types.GuidPrefix, OriginKey),
        peer_prefix: types.GuidPrefix,
    ) ?OriginKey {
        const entry = map.getOrPut(self.gpa, peer_prefix) catch return null;
        if (!entry.found_existing) {
            var prng = osRandom();
            entry.value_ptr.* = .{
                .key_id = self.next_security_key_id,
                .master_key = undefined,
            };
            prng.random().bytes(&entry.value_ptr.master_key);
            self.next_security_key_id +%= 1;
            if (self.next_security_key_id == 0) self.next_security_key_id = 1;
        }
        return entry.value_ptr.*;
    }

    /// Receiver-specific material for one peer and builtin secure writer.
    /// The participant mutex must be held.
    fn builtinReceiverMaterialLocked(
        map: *std.AutoHashMapUnmanaged(types.GuidPrefix, OriginKey),
        peer_prefix: types.GuidPrefix,
    ) ?security_endpoint.ReceiverMaterial {
        const origin = map.get(peer_prefix) orelse return null;
        return .{ .key_id = origin.key_id, .master_key = origin.master_key };
    }

    /// Whether an endpoint on `topic_name` must be announced over the secure
    /// SEDP writers.
    fn endpointDiscoveryProtected(self: *const Participant, topic_name: []const u8) bool {
        if (self.security == null) return false;
        if (!self.discoveryProtectionEnabled()) return false;
        const info = self.governance.endpointSecurityInfo(self.config.domain_id, topic_name);
        return (info.security_attributes & sedp.EndpointSecurityInfo.discovery_protected) != 0;
    }

    /// Copy the key material of the secure SEDP reader that consumes
    /// `writer_id`; used to protect ACKNACKs.
    fn secureReaderKeyFor(self: *Participant, writer_id: types.EntityId) ?security_endpoint.KeyMaterial {
        const index: usize = if (writer_id.eql(types.EntityId.sedp_publications_secure_writer))
            0
        else if (writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
            1
        else
            return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.ensureSecureReaderKeys(index).material;
    }

    /// Announce the PMD secure endpoint key material to an authenticated
    /// peer (writer tokens to its PMD secure reader, reader tokens to its
    /// PMD secure writer).
    fn sendPmdTokens(self: *Participant, peer_prefix: types.GuidPrefix) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(peer_prefix)) return;
        const kx = security.keyExchangeMaterial(peer_prefix) orelse return;
        const writer = if (self.pmd_writer) |*state| state else return;
        const reader = if (self.pmd_reader) |*state| state else return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const writer_tokens = security_endpoint.buildDatawriterTokens(arena, writer) catch return;
        self.volatile_sn += 1;
        const writer_payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            peer_prefix,
            self.volatile_sn,
            types.Guid.init(self.guid_prefix, types.EntityId.participant_message_secure_writer),
            types.Guid.init(peer_prefix, types.EntityId.participant_message_secure_reader),
            security_endpoint.datawriter_tokens_class_id,
            writer_tokens,
        ) catch return;
        _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, writer_payload);

        const reader_tokens = security_endpoint.buildDatareaderTokens(arena, reader) catch return;
        self.volatile_sn += 1;
        const reader_payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            peer_prefix,
            self.volatile_sn,
            types.Guid.init(self.guid_prefix, types.EntityId.participant_message_secure_reader),
            types.Guid.init(peer_prefix, types.EntityId.participant_message_secure_writer),
            security_endpoint.datareader_tokens_class_id,
            reader_tokens,
        ) catch return;
        _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, reader_payload);
    }

    /// Announce the builtin secure SPDP key material to an authenticated
    /// peer: writer tokens to its DCPSParticipantsSecure reader and reader
    /// tokens to its secure SPDP writer.
    fn sendSpdpSecureTokens(self: *Participant, peer_prefix: types.GuidPrefix) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(peer_prefix)) return;
        const kx = security.keyExchangeMaterial(peer_prefix) orelse return;
        const writer = if (self.spdp_secure_writer) |*state| state else return;
        const reader = if (self.spdp_secure_reader) |*state| state else return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var receiver: ?security_endpoint.ReceiverMaterial = null;
        if (self.discoveryOriginAuthenticated()) {
            const origin = self.ensureBuiltinOriginKey(&self.spdp_secure_origin_keys, peer_prefix) orelse return;
            receiver = .{ .key_id = origin.key_id, .master_key = origin.master_key };
        }
        const writer_tokens = security_endpoint.buildDatawriterTokensWithReceiver(arena, writer, receiver) catch return;
        self.volatile_sn += 1;
        const writer_payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            peer_prefix,
            self.volatile_sn,
            types.Guid.init(self.guid_prefix, types.EntityId.spdp_secure_writer),
            types.Guid.init(peer_prefix, types.EntityId.spdp_secure_reader),
            security_endpoint.datawriter_tokens_class_id,
            writer_tokens,
        ) catch return;
        _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, writer_payload);

        const reader_tokens = security_endpoint.buildDatareaderTokens(arena, reader) catch return;
        self.volatile_sn += 1;
        const reader_payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            peer_prefix,
            self.volatile_sn,
            types.Guid.init(self.guid_prefix, types.EntityId.spdp_secure_reader),
            types.Guid.init(peer_prefix, types.EntityId.spdp_secure_writer),
            security_endpoint.datareader_tokens_class_id,
            reader_tokens,
        ) catch return;
        _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, reader_payload);
    }

    /// Announce our participant RTPS key material to an authenticated peer.
    fn sendParticipantCryptoTokens(self: *Participant, peer_prefix: types.GuidPrefix) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(peer_prefix)) return;
        const key = self.rtps_key orelse return;
        const kx = security.keyExchangeMaterial(peer_prefix) orelse return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const tokens = arena.alloc(security_exchange.DataHolder, 1) catch return;
        tokens[0] = security_keyexchange.buildCryptoToken(arena, key.toToken()) catch return;
        self.volatile_sn += 1;
        const payload = security_endpoint.buildExchangePayload(
            arena,
            self.guid_prefix,
            peer_prefix,
            self.volatile_sn,
            types.Guid.unknown,
            types.Guid.unknown,
            security_endpoint.participant_tokens_class_id,
            tokens,
        ) catch return;
        _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, payload);
    }

    /// Announce our secure SEDP reader key material to a peer so it approves
    /// its protected discovery writers.
    fn sendSecureReaderTokens(self: *Participant, peer_prefix: types.GuidPrefix) void {
        const security = if (self.security) |*context| context else return;
        const kx = security.keyExchangeMaterial(peer_prefix) orelse return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var index: usize = 0;
        while (index < 2) : (index += 1) {
            const reader_state = self.ensureSecureReaderKeys(index);
            const tokens = security_endpoint.buildDatareaderTokens(arena, reader_state) catch return;
            self.volatile_sn += 1;
            const payload = security_endpoint.buildExchangePayload(
                arena,
                self.guid_prefix,
                peer_prefix,
                self.volatile_sn,
                types.Guid.init(self.guid_prefix, secureReaderEntity(index)),
                types.Guid.init(peer_prefix, secureWriterEntity(index)),
                security_endpoint.datareader_tokens_class_id,
                tokens,
            ) catch return;
            _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, payload);
        }
    }

    /// Announce the secure SEDP writer key material to an authenticated peer
    /// so it can verify protected discovery samples.
    fn sendSecureWriterTokens(self: *Participant, peer_prefix: types.GuidPrefix) void {
        const security = if (self.security) |*context| context else return;
        if (!security.isAuthenticated(peer_prefix)) return;
        if (!self.discoveryProtectionEnabled()) return;
        const kx = security.keyExchangeMaterial(peer_prefix) orelse return;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var index: usize = 0;
        while (index < 2) : (index += 1) {
            const writer_state = self.ensureSecureWriterKeys(index);
            if (writer_state.message_ctx == null) continue;
            var receiver: ?security_endpoint.ReceiverMaterial = null;
            if (self.discoveryOriginAuthenticated()) {
                const origin = self.ensureBuiltinOriginKey(
                    &self.secure_sedp_origin_keys[index],
                    peer_prefix,
                ) orelse return;
                receiver = .{ .key_id = origin.key_id, .master_key = origin.master_key };
            }
            const tokens = security_endpoint.buildDatawriterTokensWithReceiver(arena, writer_state, receiver) catch return;
            self.volatile_sn += 1;
            const payload = security_endpoint.buildExchangePayload(
                arena,
                self.guid_prefix,
                peer_prefix,
                self.volatile_sn,
                types.Guid.init(self.guid_prefix, secureWriterEntity(index)),
                types.Guid.init(peer_prefix, secureReaderEntity(index)),
                security_endpoint.datawriter_tokens_class_id,
                tokens,
            ) catch return;
            _ = self.sendVolatileSecurePayload(peer_prefix, &kx, self.volatile_sn, payload);
        }
    }

    fn securityPeerAddress(self: *Participant, prefix: types.GuidPrefix) ?transport.Address {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.securityPeerAddressLocked(prefix);
    }

    const RtpsProtection = struct {
        key: security_endpoint.KeyMaterial,
        kind: sec_crypto.TransformKind,
    };

    fn rtpsProtectionFor(self: *Participant, prefix: types.GuidPrefix) ?RtpsProtection {
        const key = self.rtps_key orelse return null;
        const kind = self.rtps_kind orelse return null;
        self.mutex.lock();
        const peer = self.participants.get(prefix);
        self.mutex.unlock();
        const info = peer orelse return null;
        if (!info.has_security_info or !info.security_info.rtpsProtected()) return null;
        return .{ .key = key, .kind = kind };
    }

    /// Send a datagram, applying RTPS-level (SRTPS) protection when the peer
    /// requires it and `protect` marks the entity as RTPS-protected.
    fn transmit(
        self: *Participant,
        socket: transport.Socket,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        data: []const u8,
        protect: bool,
    ) Error!void {
        if (protect and !prefix.eql(types.GuidPrefix.unknown)) {
            if (self.rtpsProtectionFor(prefix)) |protection| {
                var prng = osRandom();
                const encoded = security_endpoint.encodeRtpsMessage(
                    self.gpa,
                    &protection.key,
                    protection.kind,
                    data,
                    prng.random(),
                ) catch return error.SecurityFailed;
                defer self.gpa.free(encoded);
                if (dest.kind == .tcp) {
                    const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
                    return tcp.send(dest, encoded);
                }
                return socket.sendTo(dest, encoded);
            }
        }
        if (dest.kind == .tcp) {
            const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
            return tcp.send(dest, data);
        }
        return socket.sendTo(dest, data);
    }

    fn sendMeta(self: *Participant, dest: transport.Address, data: []const u8) Error!void {
        if (dest.kind == .tcp) {
            const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
            return tcp.send(dest, data);
        }
        return self.metaSocketFor(dest).sendTo(dest, data);
    }

    /// Retransmit pending authentication messages and send anything queued by
    /// the security context.
    fn flushSecurityOutbox(self: *Participant) void {
        const security = if (self.security) |*context| context else return;
        security.tick();
        while (security.popOutbound()) |out_const| {
            var out = out_const;
            if (self.securityPeerAddress(out.destination)) |dest| {
                self.sendStatelessMessage(dest, out.destination, out.sn, out.payload) catch {};
            }
            out.deinit(self.gpa);
        }
    }

    /// Participant mutex must be held.
    fn securityPeerAddressLocked(self: *Participant, prefix: types.GuidPrefix) ?transport.Address {
        const peer = self.participants.get(prefix) orelse return null;
        if (self.meta_uc6.fd >= 0) {
            if (peer.metatraffic_unicast_v6) |locator| {
                if (self.addressForLocator(locator)) |addr| return addr;
            }
        }
        const locator = peer.metatraffic_unicast orelse
            peer.metatraffic_unicast_tcp orelse
            return null;
        return self.addressForLocator(locator);
    }

    /// Send pending endpoint crypto tokens. CycloneDDS keeps an endpoint
    /// match pending until the remote key material arrives, so this runs
    /// periodically for the first few announcements.
    fn flushSecurityTokens(self: *Participant) void {
        if (self.security == null) return;
        const now = types.monotonicNanos();
        if (self.last_security_tokens_ns != 0 and
            now - self.last_security_tokens_ns < 200 * std.time.ns_per_ms) return;
        self.last_security_tokens_ns = now;

        const security = &self.security.?;
        var secure_peers: [32]types.GuidPrefix = undefined;
        var secure_peer_count: usize = 0;
        var send_secure_spdp = false;
        self.mutex.lock();
        for (self.writers.items) |writer| {
            for (writer.matched.items) |*reader| {
                if (!reader.protected) continue;
                if (reader.security_token_attempts >= 8) continue;
                self.sendWriterCryptoTokens(writer, reader);
            }
        }
        for (self.readers.items) |reader| {
            for (reader.matched.items) |*writer| {
                if (!writer.protected) continue;
                if (writer.security_token_attempts >= 8) continue;
                self.sendReaderCryptoTokens(reader, writer);
            }
        }
        var rematch = false;
        var it = self.participants.iterator();
        while (it.next()) |entry| {
            const peer_prefix = entry.key_ptr.*;
            if (!security.isAuthenticated(peer_prefix)) continue;
            if (!entry.value_ptr.security_authenticated) {
                entry.value_ptr.security_authenticated = true;
                rematch = true;
            }
            if (entry.value_ptr.security_secure_tokens_sent < 4) {
                entry.value_ptr.security_secure_tokens_sent += 1;
                self.sendSpdpSecureTokens(peer_prefix);
                self.sendSecureWriterTokens(peer_prefix);
            }
            if (entry.value_ptr.security_reader_tokens_sent < 4) {
                entry.value_ptr.security_reader_tokens_sent += 1;
                self.sendSecureReaderTokens(peer_prefix);
            }
            if (self.rtps_key != null and entry.value_ptr.security_participant_tokens_sent < 4) {
                entry.value_ptr.security_participant_tokens_sent += 1;
                self.sendParticipantCryptoTokens(peer_prefix);
            }
            if (self.pmd_writer != null and entry.value_ptr.security_pmd_tokens_sent < 4) {
                entry.value_ptr.security_pmd_tokens_sent += 1;
                self.sendPmdTokens(peer_prefix);
            }
            if (secure_peer_count < secure_peers.len) {
                secure_peers[secure_peer_count] = peer_prefix;
                secure_peer_count += 1;
            }
        }
        if (self.spdp_secure_writer != null and
            (rematch or now - self.spdp_secure_last_ns >= std.time.ns_per_s))
        {
            self.spdp_secure_last_ns = now;
            send_secure_spdp = true;
        }
        // Permissions become available when the handshake completes, which
        // can be after the endpoints were first discovered. Re-evaluate
        // matches so denied endpoints are dropped (and allowed ones added).
        if (rematch) {
            for (self.writers.items) |writer| {
                self.matchLocalWriterLocked(writer);
                self.reconcileWriterMatchesLocked(writer);
            }
            for (self.readers.items) |reader| {
                self.matchLocalReaderLocked(reader);
                self.reconcileReaderMatchesLocked(reader);
            }
        }
        self.mutex.unlock();

        // Secure SPDP uses its own key material and must not run under the
        // participant mutex: `transmit` inspects the peer's security info.
        if (send_secure_spdp) {
            for (secure_peers[0..secure_peer_count]) |peer_prefix| {
                self.sendSecureSpdp(peer_prefix);
            }
        }
        // Endpoints announced before authentication are replayed over the
        // secure SEDP writers once the handshake completes.
        if (rematch and self.discoveryProtectionEnabled()) {
            for (secure_peers[0..secure_peer_count]) |peer_prefix| {
                if (!self.peerAuthenticated(peer_prefix)) continue;
                self.sendSecureSedpHistoryToPeer(peer_prefix);
            }
        }
    }

    fn handleStatelessMessage(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) void {
        self.handleStatelessPayload(src, source_prefix, view.payload);
    }

    fn handleStatelessPayload(
        self: *Participant,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
        payload: []const u8,
    ) void {
        const security = if (self.security) |*context| context else return;
        security.onStatelessMessage(source_prefix, payload) catch return;
        while (security.popOutbound()) |out_const| {
            var out = out_const;
            defer out.deinit(self.gpa);
            self.sendStatelessMessage(src, out.destination, out.sn, out.payload) catch {};
        }
    }

    /// Reassemble a fragmented builtin stateless message (CycloneDDS splits
    /// handshake replies that exceed its fragment size).
    fn handleStatelessFragment(
        self: *Participant,
        view: wire.DataFragView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        // Key-only fragments are not produced by any supported stack; ignore
        // them instead of treating the key bytes as sample data.
        if (view.key) return;
        if (view.fragment_size == 0 or view.sample_size == 0 or view.sample_size > self.config.max_sample_size) return;
        const total: u32 = @intCast((view.sample_size + view.fragment_size - 1) / view.fragment_size);
        if (view.fragment_start == 0 or view.fragment_start > total) return;
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        const key = FragKey{ .writer = writer_guid, .sn = view.sn.toI64() };

        self.mutex.lock();
        const result = self.fragments.getOrPut(self.gpa, key) catch {
            self.mutex.unlock();
            return;
        };
        if (!result.found_existing) {
            const data = self.gpa.alloc(u8, view.sample_size) catch {
                _ = self.fragments.remove(key);
                self.mutex.unlock();
                return;
            };
            const bitmap = self.gpa.alloc(u8, (total + 7) / 8) catch {
                self.gpa.free(data);
                _ = self.fragments.remove(key);
                self.mutex.unlock();
                return;
            };
            @memset(bitmap, 0);
            result.value_ptr.* = .{
                .data = data,
                .bitmap = bitmap,
                .sample_size = view.sample_size,
                .fragment_size = view.fragment_size,
                .total_fragments = total,
                .received_count = 0,
                .last_seen_ns = types.monotonicNanos(),
            };
        } else if (result.value_ptr.sample_size != view.sample_size or
            result.value_ptr.fragment_size != view.fragment_size)
        {
            self.mutex.unlock();
            return;
        }

        const assembly = result.value_ptr;
        var frag_index: u32 = view.fragment_start - 1;
        var pos: usize = 0;
        var remaining: u16 = view.fragments_in_submessage;
        while (remaining > 0 and frag_index < total and pos < view.payload.len) {
            const offset: usize = @as(usize, frag_index) * view.fragment_size;
            const frag_len = @min(@as(usize, view.fragment_size), @as(usize, view.sample_size) - offset);
            const copy_len = @min(frag_len, view.payload.len - pos);
            @memcpy(assembly.data[offset .. offset + copy_len], view.payload[pos .. pos + copy_len]);
            if (assembly.mark(frag_index)) assembly.received_count += 1;
            pos += copy_len;
            frag_index += 1;
            remaining -= 1;
        }
        const complete = assembly.received_count == total;
        var completed: ?[]u8 = null;
        if (complete) {
            const removed = self.fragments.fetchRemove(key) orelse {
                self.mutex.unlock();
                return;
            };
            self.gpa.free(removed.value.bitmap);
            if (removed.value.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
            completed = removed.value.data;
        }
        self.mutex.unlock();

        if (completed) |data| {
            self.handleStatelessPayload(src, prefix, data);
            self.gpa.free(data);
        }
    }

    fn redispatchSubmessage(self: *Participant, plaintext: []const u8, src: transport.Address, prefix: types.GuidPrefix) void {
        const buf = self.gpa.alloc(u8, wire.HEADER_SIZE + plaintext.len) catch return;
        defer self.gpa.free(buf);
        @memcpy(buf[0..4], wire.MAGIC);
        buf[4] = types.PROTOCOL_VERSION[0];
        buf[5] = types.PROTOCOL_VERSION[1];
        buf[6] = types.VENDOR_ID[0];
        buf[7] = types.VENDOR_ID[1];
        @memcpy(buf[8..20], &prefix.bytes);
        @memcpy(buf[20..], plaintext);
        self.handleDatagram(buf, src);
    }

    /// Handle a ParticipantVolatileMessageSecure sample. Crypto token
    /// exchanges arrive here after submessage decryption.
    fn handleVolatileSecureMessage(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        _ = src;
        _ = prefix;
        if (self.security == null) return;
        if (view.payload.len < 4) return;
        const identifier = std.mem.readInt(u16, view.payload[0..2], .big);
        const endian: std.builtin.Endian = switch (identifier) {
            0x0000 => .big,
            0x0001 => .little,
            else => return,
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const message = security_exchange.decodeGenericMessage(arena, view.payload[4..], endian) catch return;
        if (std.mem.eql(u8, message.message_class_id, security_endpoint.participant_tokens_class_id)) {
            if (message.message_data.len == 0) return;
            const token = security_keyexchange.parseCryptoToken(message.message_data[0]) catch return;
            const material = security_endpoint.keyMaterialFromToken(token) catch return;
            const peer_prefix = types.GuidPrefix{ .bytes = message.message_identity.source_guid.prefix };
            self.mutex.lock();
            self.remote_participant_keys.put(self.gpa, peer_prefix, material) catch {};
            self.mutex.unlock();
            return;
        }
        if (std.mem.eql(u8, message.message_class_id, security_endpoint.datareader_tokens_class_id)) {
            if (message.message_data.len == 0) return;
            const reader_guid = types.Guid.init(
                .{ .bytes = message.source_endpoint_guid.prefix },
                types.EntityId.fromU32(message.source_endpoint_guid.entity_id),
            );
            const token = security_keyexchange.parseCryptoToken(message.message_data[0]) catch return;
            const material = security_endpoint.keyMaterialFromToken(token) catch return;
            self.mutex.lock();
            self.remote_reader_keys.put(self.gpa, reader_guid, material) catch {};
            self.mutex.unlock();
            return;
        }
        if (!std.mem.eql(u8, message.message_class_id, security_endpoint.datawriter_tokens_class_id))
            return;
        if (message.message_data.len == 0) return;

        const writer_guid = types.Guid.init(
            .{ .bytes = message.source_endpoint_guid.prefix },
            types.EntityId.fromU32(message.source_endpoint_guid.entity_id),
        );
        self.mutex.lock();
        const endpoint_info = if (self.remote_endpoints.get(writer_guid)) |endpoint|
            endpoint.security_info
        else
            sedp.EndpointSecurityInfo{};
        self.mutex.unlock();
        const has_submessage = (endpoint_info.security_attributes &
            sedp.EndpointSecurityInfo.submessage_protected) != 0;
        const has_payload = (endpoint_info.security_attributes &
            sedp.EndpointSecurityInfo.payload_protected) != 0;

        var keys = RemoteWriterKeys{};
        if (message.message_data.len >= 2) {
            const first = security_keyexchange.parseCryptoToken(message.message_data[0]) catch return;
            const second = security_keyexchange.parseCryptoToken(message.message_data[1]) catch return;
            keys.message = security_endpoint.keyMaterialFromToken(first) catch return;
            keys.payload = security_endpoint.keyMaterialFromToken(second) catch return;
        } else if (message.message_data.len == 1) {
            const first = security_keyexchange.parseCryptoToken(message.message_data[0]) catch return;
            const material = security_endpoint.keyMaterialFromToken(first) catch return;
            if (has_payload and !has_submessage)
                keys.payload = material
            else
                keys.message = material;
        } else {
            return;
        }
        self.mutex.lock();
        self.remote_writer_keys.put(self.gpa, writer_guid, keys) catch {};
        self.mutex.unlock();
    }

    /// True when the remote participant completed the security handshake.
    pub fn isAuthenticated(self: *Participant, prefix: types.GuidPrefix) bool {
        const security = if (self.security) |*context| context else return false;
        return security.isAuthenticated(prefix);
    }

    /// Shared secret negotiated with an authenticated participant.
    pub fn sharedSecret(self: *Participant, prefix: types.GuidPrefix) ?[32]u8 {
        const security = if (self.security) |*context| context else return null;
        return security.sharedSecret(prefix);
    }

    pub fn participantMessageCounts(self: *Participant) struct { tx: u64, rx: u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .tx = self.pmd_tx_count, .rx = self.pmd_rx_count };
    }

    /// Builtin secure SPDP (DCPSParticipantsSecure) traffic counters.
    pub fn spdpSecureCounts(self: *Participant) struct { tx: u64, rx: u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .tx = self.spdp_secure_tx_count, .rx = self.spdp_secure_rx_count };
    }

    /// Protected SEDP (secure discovery writers) traffic counters.
    pub fn sedpSecureCounts(self: *Participant) struct { tx: u64, rx: u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .tx = self.sedp_secure_tx_count, .rx = self.sedp_secure_rx_count };
    }

    /// True when the domain's discovery protection kind enabled the builtin
    /// secure SPDP endpoints.
    pub fn secureSpdpEnabled(self: *Participant) bool {
        return self.spdp_secure_writer != null;
    }

    /// Send one SEDP writer's retained history to a peer. Samples are copied
    /// before sending so the participant mutex is not held across network
    /// calls (secure writers look up their key material under the mutex).
    fn sendSedpStateHistory(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        state: *SedpWriterState,
    ) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var copies: std.ArrayList(Sample) = .empty;
        defer copies.deinit(self.gpa);
        self.mutex.lock();
        for (state.samples.items) |sample| {
            copies.append(self.gpa, .{
                .sn = sample.sn,
                .payload = arena.dupe(u8, sample.payload) catch continue,
                .inline_qos = if (sample.inline_qos) |qos_bytes|
                    arena.dupe(u8, qos_bytes) catch null
                else
                    null,
                .key = sample.key,
            }) catch continue;
        }
        self.mutex.unlock();
        if (secureSedpIndex(state.entity_id) != null) {
            for (copies.items) |sample| {
                self.sendSedpDataFull(
                    dest,
                    prefix,
                    state.entity_id,
                    sample.sn,
                    sample.payload,
                    types.EntityId.unknown,
                    sample.inline_qos,
                    sample.key,
                ) catch {};
            }
        } else {
            var items: std.ArrayList(SedpBatchItem) = .empty;
            defer items.deinit(self.gpa);
            items.ensureTotalCapacity(self.gpa, copies.items.len) catch {};
            for (copies.items) |sample| {
                items.append(self.gpa, .{
                    .writer_id = state.entity_id,
                    .sn = sample.sn,
                    .payload = sample.payload,
                    .inline_qos = sample.inline_qos,
                    .key = sample.key,
                }) catch break;
            }
            self.sendSedpBatch(dest, prefix, items.items);
        }
        self.sendSedpHeartbeat(dest, prefix, state) catch {};
    }

    fn sendSecureSedpHistoryToPeer(self: *Participant, prefix: types.GuidPrefix) void {
        const dest = self.securityPeerAddress(prefix) orelse return;
        self.sendSedpStateHistory(dest, prefix, &self.sedp_pub_secure);
        self.sendSedpStateHistory(dest, prefix, &self.sedp_sub_secure);
    }

    fn sendSedpToPeer(self: *Participant, locator: types.Locator, prefix: types.GuidPrefix, include_history: bool) void {
        const dest = self.addressForLocator(locator) orelse return;
        const SampleCopy = struct {
            writer_id: types.EntityId,
            sn: types.SequenceNumber,
            payload: []const u8,
            inline_qos: ?[]const u8,
            key: bool,
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var copies: std.ArrayList(SampleCopy) = .empty;
        defer copies.deinit(self.gpa);
        if (include_history) {
            self.mutex.lock();
            for ([_]*SedpWriterState{
                &self.sedp_pub,
                &self.sedp_sub,
                &self.sedp_pub_secure,
                &self.sedp_sub_secure,
            }) |state| {
                for (state.samples.items) |sample| {
                    copies.append(self.gpa, .{
                        .writer_id = state.entity_id,
                        .sn = sample.sn,
                        .payload = arena.dupe(u8, sample.payload) catch continue,
                        .inline_qos = if (sample.inline_qos) |qos_bytes|
                            arena.dupe(u8, qos_bytes) catch null
                        else
                            null,
                        .key = sample.key,
                    }) catch continue;
                }
            }
            self.mutex.unlock();
        }

        const authenticated = self.peerAuthenticated(prefix);
        var plain: std.ArrayList(SedpBatchItem) = .empty;
        defer plain.deinit(self.gpa);
        for (copies.items) |copy| {
            if (secureSedpIndex(copy.writer_id) != null) {
                if (!authenticated) continue;
                self.sendSedpDataFull(
                    dest,
                    prefix,
                    copy.writer_id,
                    copy.sn,
                    copy.payload,
                    types.EntityId.unknown,
                    copy.inline_qos,
                    copy.key,
                ) catch {};
                continue;
            }
            plain.append(self.gpa, .{
                .writer_id = copy.writer_id,
                .sn = copy.sn,
                .payload = copy.payload,
                .inline_qos = copy.inline_qos,
                .key = copy.key,
            }) catch break;
        }
        self.sendSedpBatch(dest, prefix, plain.items);
        if (authenticated) {
            self.sendSedpHeartbeat(dest, prefix, &self.sedp_pub_secure) catch {};
            self.sendSedpHeartbeat(dest, prefix, &self.sedp_sub_secure) catch {};
        }
        self.sendSedpHeartbeat(dest, prefix, &self.sedp_pub) catch {};
        self.sendSedpHeartbeat(dest, prefix, &self.sedp_sub) catch {};
    }

    fn sendSedpToAll(self: *Participant, state: *SedpWriterState, sn: i64, payload: []const u8) Error!void {
        const dests = self.collectSedpDestinationsAlloc() catch return;
        defer self.gpa.free(dests);
        const secure = secureSedpIndex(state.entity_id) != null;
        for (dests) |dest| {
            if (secure and !self.peerAuthenticated(dest.prefix)) continue;
            self.sendSedpData(
                dest.addr,
                dest.prefix,
                state.entity_id,
                types.SequenceNumber.fromI64(sn),
                payload,
                types.EntityId.unknown,
            ) catch {};
        }
        for (dests) |dest| {
            if (secure and !self.peerAuthenticated(dest.prefix)) continue;
            self.sendSedpHeartbeat(dest.addr, dest.prefix, state) catch {};
        }
    }

    fn sendSedpFullToAll(
        self: *Participant,
        state: *SedpWriterState,
        sn: i64,
        payload: []const u8,
        inline_qos: []const u8,
        key: bool,
    ) Error!void {
        const dests = self.collectSedpDestinationsAlloc() catch return;
        defer self.gpa.free(dests);
        const secure = secureSedpIndex(state.entity_id) != null;
        for (dests) |dest| {
            if (secure and !self.peerAuthenticated(dest.prefix)) continue;
            self.sendSedpDataFull(
                dest.addr,
                dest.prefix,
                state.entity_id,
                types.SequenceNumber.fromI64(sn),
                payload,
                types.EntityId.unknown,
                inline_qos,
                key,
            ) catch {};
        }
        for (dests) |dest| {
            if (secure and !self.peerAuthenticated(dest.prefix)) continue;
            self.sendSedpHeartbeat(dest.addr, dest.prefix, state) catch {};
        }
    }

    fn sendSedpData(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        payload: []const u8,
        reader_id: types.EntityId,
    ) Error!void {
        return self.sendSedpDataFull(dest, prefix, writer_id, sn, payload, reader_id, null, false);
    }

    fn sendSedpDataFull(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        payload: []const u8,
        reader_id: types.EntityId,
        inline_qos: ?[]const u8,
        key: bool,
    ) Error!void {
        if (secureSedpIndex(writer_id)) |secure_index| {
            const material = self.secureWriterKeyFor(writer_id) orelse return;
            const secure_reader = secureSedpReaderFor(writer_id).?;
            const effective_reader = if (reader_id.eql(types.EntityId.unknown)) secure_reader else reader_id;
            var receiver: ?security_endpoint.ReceiverMaterial = null;
            if (self.discoveryOriginAuthenticated()) {
                self.mutex.lock();
                receiver = builtinReceiverMaterialLocked(
                    &self.secure_sedp_origin_keys[secure_index],
                    prefix,
                );
                self.mutex.unlock();
            }

            var sub_buf: std.ArrayList(u8) = .empty;
            defer sub_buf.deinit(self.gpa);
            var sub = try wire.Builder.initSubmessages(self.gpa, &sub_buf, .little);
            try sub.addData(effective_reader, writer_id, sn, inline_qos, payload, key);
            var prng = osRandom();
            const protected = security_endpoint.protectWithKeyMaterialAndReceiver(
                self.gpa,
                &material,
                receiver,
                sub_buf.items,
                prng.random(),
            ) catch return error.SecurityFailed;
            defer self.gpa.free(protected);

            var msg_buf: std.ArrayList(u8) = .empty;
            defer msg_buf.deinit(self.gpa);
            var builder = try wire.Builder.init(self.gpa, &msg_buf, self.guid_prefix, .little);
            try builder.addInfoDst(prefix);
            try builder.addInfoTimestamp(types.Timestamp.now());
            try msg_buf.appendSlice(self.gpa, protected);
            // Secure discovery writers are subject to RTPS protection when
            // the peer requires it.
            try self.transmit(self.metaSocketFor(dest), dest, prefix, msg_buf.items, true);
            self.mutex.lock();
            self.sedp_secure_tx_count +%= 1;
            self.mutex.unlock();
            return;
        }

        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(reader_id, writer_id, sn, inline_qos, payload, key);
        if (key) {}
        try self.sendMeta(dest, self.tx_buf.items);
    }

    /// Send a run of plain SEDP samples in as few datagrams as the batch
    /// bound allows. History replay used to issue one datagram and one
    /// sendto per announcement, so a 10000-endpoint replay cost 10000
    /// syscalls; sharing the RTPS header and INFO_DST/INFO_TS prefix cuts
    /// that by an order of magnitude. Samples stay ordered within a writer,
    /// and the last datagram is sent even when it is below the bound.
    fn sendSedpBatch(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        items: []const SedpBatchItem,
    ) void {
        if (items.len == 0) return;
        const limit = @min(self.config.max_datagram_bytes, SEDP_BATCH_BYTES);
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little) catch return;
        builder.addInfoDst(prefix) catch return;
        builder.addInfoTimestamp(types.Timestamp.now()) catch return;
        var count: usize = 0;
        for (items) |item| {
            const before = self.tx_buf.items.len;
            builder.addData(types.EntityId.unknown, item.writer_id, item.sn, item.inline_qos, item.payload, item.key) catch {
                self.tx_buf.items.len = before;
                break;
            };
            if (self.tx_buf.items.len > limit and count > 0) {
                // The sample that crossed the bound starts the next datagram.
                self.tx_buf.items.len = before;
                self.sendMeta(dest, self.tx_buf.items) catch return;
                self.tx_buf.clearRetainingCapacity();
                builder = wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little) catch return;
                builder.addInfoDst(prefix) catch return;
                builder.addInfoTimestamp(types.Timestamp.now()) catch return;
                builder.addData(types.EntityId.unknown, item.writer_id, item.sn, item.inline_qos, item.payload, item.key) catch return;
            }
            count += 1;
        }
        if (count > 0) self.sendMeta(dest, self.tx_buf.items) catch {};
    }

    fn sendSedpHeartbeat(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        state: *SedpWriterState,
    ) Error!void {
        self.mutex.lock();
        const first = if (state.samples.items.len > 0)
            state.samples.items[0].sn
        else
            types.SequenceNumber.fromI64(1);
        const last = state.next_sn - 1;
        const count = @import("../rtps/count.zig").advance(&state.heartbeat_count);
        self.mutex.unlock();
        if (last < 1) return;

        if (secureSedpIndex(state.entity_id)) |secure_index| {
            const material = self.secureWriterKeyFor(state.entity_id) orelse return;
            const secure_reader = secureSedpReaderFor(state.entity_id).?;
            var receiver: ?security_endpoint.ReceiverMaterial = null;
            if (self.discoveryOriginAuthenticated()) {
                self.mutex.lock();
                receiver = builtinReceiverMaterialLocked(
                    &self.secure_sedp_origin_keys[secure_index],
                    prefix,
                );
                self.mutex.unlock();
            }
            var sub_buf: std.ArrayList(u8) = .empty;
            defer sub_buf.deinit(self.gpa);
            var sub = try wire.Builder.initSubmessages(self.gpa, &sub_buf, .little);
            try sub.addHeartbeat(
                secure_reader,
                state.entity_id,
                first,
                types.SequenceNumber.fromI64(last),
                count,
                false,
                false,
            );
            var prng = osRandom();
            const protected = security_endpoint.protectWithKeyMaterialAndReceiver(
                self.gpa,
                &material,
                receiver,
                sub_buf.items,
                prng.random(),
            ) catch return error.SecurityFailed;
            defer self.gpa.free(protected);

            var msg_buf: std.ArrayList(u8) = .empty;
            defer msg_buf.deinit(self.gpa);
            var builder = try wire.Builder.init(self.gpa, &msg_buf, self.guid_prefix, .little);
            try builder.addInfoDst(prefix);
            try builder.addInfoTimestamp(types.Timestamp.now());
            try msg_buf.appendSlice(self.gpa, protected);
            try self.transmit(self.metaSocketFor(dest), dest, prefix, msg_buf.items, true);
            return;
        }

        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(prefix);
        try builder.addHeartbeat(
            types.EntityId.unknown,
            state.entity_id,
            first,
            types.SequenceNumber.fromI64(last),
            count,
            false,
            false,
        );
        try self.sendMeta(dest, self.tx_buf.items);
    }

    fn sendAckNack(
        self: *Participant,
        socket: transport.Socket,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        set: *const types.SequenceNumberSet,
        count: i32,
        final: bool,
    ) Error!void {
        return self.sendAckNackWithKey(socket, dest, prefix, reader_id, writer_id, set, count, final, null, false);
    }

    /// Send an ACKNACK, optionally submessage-protected with reader key
    /// material. Protected readers must protect control submessages or the
    /// remote writer drops them (`validate_msg_decoding`).
    fn sendAckNackWithKey(
        self: *Participant,
        socket: transport.Socket,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        set: *const types.SequenceNumberSet,
        count: i32,
        final: bool,
        protect_key: ?security_endpoint.KeyMaterial,
        rtps_protect: bool,
    ) Error!void {
        if (!writer_id.isBuiltin() and datagram_feedback.queue(self, .{
            .writer = types.Guid.init(prefix, writer_id),
            .reader = reader_id,
            .destination = dest,
            .key = protect_key,
            .rtps_protect = rtps_protect,
        })) return;
        const feedback = @import("reader/fragment_feedback.zig").splitSampleNack(self, types.Guid.init(prefix, writer_id), reader_id, set, dest);
        if (feedback.repair) |repair| {
            try self.sendNackFragWithKey(dest, prefix, reader_id, writer_id, repair.sn, &repair.fragments, repair.count, protect_key);
        }
        const ack = &feedback.ack;
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(prefix);
        if (protect_key) |key| {
            var sub_buf: std.ArrayList(u8) = .empty;
            defer sub_buf.deinit(self.gpa);
            var sub = try wire.Builder.initSubmessages(self.gpa, &sub_buf, .little);
            try sub.addAckNack(reader_id, writer_id, ack, count, final);
            var prng = osRandom();
            const protected = try security_endpoint.protectWithKeyMaterial(
                self.gpa,
                &key,
                sub_buf.items,
                prng.random(),
            );
            defer self.gpa.free(protected);
            try builder.buf.appendSlice(self.gpa, protected);
        } else {
            try builder.addAckNack(reader_id, writer_id, ack, count, final);
        }
        try self.transmit(socket, dest, prefix, self.tx_buf.items, rtps_protect);
        if (self.config.debug_packets) {
            std.debug.print("tx acknack to {f} reader={x} writer={x} base={d} bits={d} bytes=", .{
                dest, reader_id.toU32(), writer_id.toU32(), ack.base.toI64(), ack.num_bits,
            });
            for (self.tx_buf.items) |byte| std.debug.print("{x:0>2}", .{byte});
            std.debug.print("\n", .{});
        }
    }

    const DatagramFeedbackOps = struct {
        pub const Reader = LocalReader;
        pub const destination = Participant.userDestForWriter;
        pub const socket = Participant.userSocketFor;
        pub const ack = Participant.sendAckNackWithKey;
    };

    fn metaSocketFor(self: *Participant, dest: transport.Address) transport.Socket {
        if (dest.family == .v6 and self.meta_uc6.fd >= 0) return self.meta_uc6;
        return self.meta_uc;
    }

    fn metatrafficDest(self: *Participant, prefix: types.GuidPrefix, fallback: transport.Address) transport.Address {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.participants.get(prefix)) |peer| {
            if (self.meta_uc6.fd >= 0) {
                if (peer.metatraffic_unicast_v6) |locator| {
                    if (locator.ip6()) |ip| {
                        return .{ .family = .v6, .ip6 = ip, .port = locator.portU16() };
                    }
                }
            }
            if (peer.metatraffic_unicast) |locator| {
                if (locator.ip4()) |ip| {
                    return .{ .ip = ip, .port = locator.portU16() };
                }
            }
            if (peer.metatraffic_unicast_tcp) |locator| {
                if (self.addressForLocator(locator)) |addr| return addr;
            }
        }
        return fallback;
    }

    /// Destination for data addressed to a remote endpoint (reader or
    /// writer). FastDDS messages arrive on our logical port, so a reply must
    /// resolve the peer's advertised endpoint locator instead of reusing the
    /// source address.
    fn destForRemoteEndpoint(self: *Participant, guid: types.Guid, fallback: transport.Address) transport.Address {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.remote_endpoints.get(guid)) |endpoint| {
            if (self.locatorForEndpointLocked(&endpoint)) |locator| {
                if (self.addressForLocator(locator)) |dest| return dest;
            }
        }
        return fallback;
    }

    fn userDestForWriter(self: *Participant, writer_guid: types.Guid, fallback: transport.Address) transport.Address {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.remote_endpoints.get(writer_guid)) |endpoint| {
            if (self.locatorForEndpointLocked(&endpoint)) |locator| {
                if (self.addressForLocator(locator)) |dest| return dest;
            }
        }
        return fallback;
    }

    fn handleSedpData(self: *Participant, view: wire.DataView, src: transport.Address, prefix: types.GuidPrefix) void {
        const secure = view.writer_id.eql(types.EntityId.sedp_publications_secure_writer) or
            view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer);
        if (secure) {
            self.mutex.lock();
            self.sedp_secure_rx_count +%= 1;
            self.mutex.unlock();
        }
        const kind: sedp.EndpointKind = if (view.writer_id.eql(types.EntityId.sedp_publications_writer) or
            view.writer_id.eql(types.EntityId.sedp_publications_secure_writer))
            .writer
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer) or
            view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
            .reader
        else
            return;

        const dispose = spdp.parseDispose(view.inline_qos, view.endian) catch false;
        if (dispose) {
            self.mutex.lock();
            var removed = false;
            if (view.payload.len > 0) {
                if (sedp.parseEndpointData(view.payload)) |parsed| {
                    if (parsed.has_guid) removed = self.removeRemoteEndpointLocked(parsed.guid);
                } else |_| {}
            }
            if (!removed) {
                // Key-only dispose: the endpoint GUID comes from the inline
                // key hash.
                if (endpointGuidFromInlineQos(view.inline_qos, view.endian)) |guid| {
                    _ = self.removeRemoteEndpointLocked(guid);
                }
            }
            self.mutex.unlock();
            return;
        }
        if (view.payload.len == 0) return;
        const parsed = sedp.parseEndpointData(view.payload) catch return;
        if (parsed.has_incompatible_param) {
            // RTPS 2.5 §9.6.4.11: do not match an endpoint that depends on
            // an unknown incompatible parameter. Its participant is treated
            // as incompatible for subsequent discovery traffic as well.
            self.mutex.lock();
            if (parsed.has_guid) {
                self.incompatible_prefixes.put(self.gpa, parsed.guid.prefix, {}) catch {};
            }
            self.mutex.unlock();
            return;
        }
        if (!parsed.has_guid or !parsed.has_topic or !parsed.has_type) return;
        if (parsed.data_tags_invalid) return;
        if (parsed.guid.prefix.eql(self.guid_prefix)) return;

        self.mutex.lock();
        if (self.ignored_endpoints.contains(parsed.guid) or self.ignored_prefixes.contains(parsed.guid.prefix) or
            self.incompatible_prefixes.contains(parsed.guid.prefix))
        {
            self.mutex.unlock();
            return;
        }
        if (self.ignored_topics.contains(parsed.topic_name)) {
            self.mutex.unlock();
            return;
        }
        const topic_copy = self.gpa.dupe(u8, parsed.topic_name) catch {
            self.mutex.unlock();
            return;
        };
        const type_copy = self.gpa.dupe(u8, parsed.type_name) catch {
            self.gpa.free(topic_copy);
            self.mutex.unlock();
            return;
        };
        const partition_copy = joinPartitions(self.gpa, parsed.partition_names[0..parsed.partition_count]) catch {
            self.gpa.free(topic_copy);
            self.gpa.free(type_copy);
            self.mutex.unlock();
            return;
        };
        var parsed_type_hash: ?[14]u8 = null;
        var parsed_complete_hash: ?[14]u8 = null;
        var parsed_type_scc_length: i32 = 0;
        var parsed_type_scc_index: i32 = 0;
        var parsed_complete_scc_length: i32 = 0;
        var parsed_complete_scc_index: i32 = 0;
        if (parsed.type_information.len != 0) {
            const ti_opt = xtypes.parseTypeInformation(parsed.type_information);
            if (ti_opt) |ti| {
                switch (ti.minimal) {
                    .hash => |h| {
                        if (h.kind == xtypes.EK_MINIMAL) parsed_type_hash = h.bytes;
                    },
                    .scc => |scc| {
                        if (scc.kind == xtypes.EK_MINIMAL) {
                            parsed_type_hash = scc.bytes;
                            parsed_type_scc_length = scc.length;
                            parsed_type_scc_index = scc.index;
                        }
                    },
                    else => {},
                }
                switch (ti.complete) {
                    .hash => |h| {
                        if (h.kind == xtypes.EK_COMPLETE) parsed_complete_hash = h.bytes;
                    },
                    .scc => |scc| {
                        if (scc.kind == xtypes.EK_COMPLETE) {
                            parsed_complete_hash = scc.bytes;
                            parsed_complete_scc_length = scc.length;
                            parsed_complete_scc_index = scc.index;
                        }
                    },
                    else => {},
                }
            } else if (self.config.debug_packets) {
                std.debug.print("typeinfo parse failed ({d}):", .{parsed.type_information.len});
                for (parsed.type_information) |byte| std.debug.print(" {x:0>2}", .{byte});
                std.debug.print("\n", .{});
            }
        }
        const type_info_copy: []u8 = if (parsed.type_information.len != 0)
            self.gpa.dupe(u8, parsed.type_information) catch {
                self.gpa.free(topic_copy);
                self.gpa.free(type_copy);
                self.gpa.free(partition_copy);
                self.mutex.unlock();
                return;
            }
        else
            @constCast(&[_]u8{});
        const user_data_copy = self.gpa.dupe(u8, parsed.user_data) catch {
            self.gpa.free(topic_copy);
            self.gpa.free(type_copy);
            self.gpa.free(partition_copy);
            if (type_info_copy.len != 0) self.gpa.free(type_info_copy);
            self.mutex.unlock();
            return;
        };
        const topic_data_copy = self.gpa.dupe(u8, parsed.topic_data) catch {
            self.gpa.free(topic_copy);
            self.gpa.free(type_copy);
            self.gpa.free(partition_copy);
            self.gpa.free(user_data_copy);
            if (type_info_copy.len != 0) self.gpa.free(type_info_copy);
            self.mutex.unlock();
            return;
        };
        const group_data_copy = self.gpa.dupe(u8, parsed.group_data) catch {
            self.gpa.free(topic_copy);
            self.gpa.free(type_copy);
            self.gpa.free(partition_copy);
            self.gpa.free(user_data_copy);
            self.gpa.free(topic_data_copy);
            if (type_info_copy.len != 0) self.gpa.free(type_info_copy);
            self.mutex.unlock();
            return;
        };
        // Allocate the replacement's owned fields before modifying the live
        // record or publishing a new hash-map entry. Failure preserves it.
        const result = self.remote_endpoints.getOrPut(self.gpa, parsed.guid) catch {
            self.gpa.free(topic_copy);
            self.gpa.free(type_copy);
            self.gpa.free(partition_copy);
            self.gpa.free(user_data_copy);
            self.gpa.free(topic_data_copy);
            self.gpa.free(group_data_copy);
            if (type_info_copy.len != 0) self.gpa.free(type_info_copy);
            self.mutex.unlock();
            return;
        };
        if (!result.found_existing) self.clearEndpointCache();
        // Periodic SEDP announcements re-publish the same endpoint. Preserve
        // the receive state (duplicate detection, ACK window) across the
        // refresh; resetting it makes already-delivered samples look new and
        // replays the writer history into the reader queue. The window is a
        // pointer, so the refresh neither copies nor frees it.
        const previous_rx = if (result.found_existing) result.value_ptr.rx else null;
        var previous_delivery_storage = if (result.found_existing) result.value_ptr.delivery_storage else std.ArrayListUnmanaged(*LocalReader).empty;
        if (result.found_existing) {
            if (previous_delivery_storage.capacity == 0 and result.value_ptr.delivery_readers.len != 0) {
                previous_delivery_storage = .{ .items = result.value_ptr.delivery_readers, .capacity = result.value_ptr.delivery_readers.len };
            }
            result.value_ptr.rx = null;
            result.value_ptr.delivery_storage = .empty;
            result.value_ptr.delivery_readers = &.{};
        }
        const previous_nack_frag_count = if (result.found_existing) result.value_ptr.nack_frag_count else 0;
        const previous_nack_frag_emitted = if (result.found_existing) result.value_ptr.nack_frag_emitted else null;
        const previous_whole_feedback = if (result.found_existing) result.value_ptr.whole_feedback else @import("reader/sample_feedback_retry.zig").State{};
        const previous_ack_ns = if (result.found_existing) result.value_ptr.last_ack_ns else 0;
        var reindex_remote = !result.found_existing;
        if (result.found_existing) {
            const same_topic = std.mem.eql(u8, result.value_ptr.topic_name, parsed.topic_name);
            const same_kind = result.value_ptr.kind == kind;
            reindex_remote = !same_topic or !same_kind;
            if (reindex_remote) {
                self.unindexRemoteEndpointLocked(parsed.guid, result.value_ptr.kind, result.value_ptr.topic_name);
            }
            result.value_ptr.deinit(self.gpa);
        }
        var record_content_filter = content_filter.Owned{};
        if (parsed.content_filter) |cf| {
            record_content_filter = content_filter.Owned.init(self.gpa, cf.property()) catch .{};
        }
        var record_data_tags = data_tags.Owned{};
        if (parsed.data_tags) |tags_view| {
            record_data_tags = data_tags.Owned.init(self.gpa, tags_view.slice()) catch .{};
        }
        result.value_ptr.* = .{
            .guid = parsed.guid,
            .delivery_storage = previous_delivery_storage,
            .participant_guid = types.Guid.init(parsed.guid.prefix, types.EntityId.participant),
            .kind = kind,
            .topic_name = topic_copy,
            .type_name = type_copy,
            .partition = partition_copy,
            .user_data = user_data_copy,
            .topic_data = topic_data_copy,
            .group_data = group_data_copy,
            .security_info = parsed.security_info,
            .has_security_info = parsed.has_security_info,
            .deadline = parsed.deadline,
            .latency_budget = parsed.latency_budget,
            .lifespan = parsed.lifespan,
            .presentation = parsed.presentation,
            .durability_service = parsed.durability_service,
            .data_representations = parsed.data_representations,
            .data_representation_count = parsed.data_representation_count,
            .ownership = parsed.ownership,
            .ownership_strength = parsed.ownership_strength,
            .transport_priority = parsed.transport_priority,
            .destination_order = parsed.destination_order,
            .liveliness = parsed.liveliness,
            .type_consistency = parsed.type_consistency,
            .disable_positive_acks = parsed.disable_positive_acks,
            .properties = property.decode(self.gpa, parsed.properties_raw, view.endian) catch .{},
            .content_filter = record_content_filter,
            .data_tags = record_data_tags,
            .type_max_size = parsed.type_max_size,
            .rx = blk: {
                if (previous_rx) |rx| rx.reliable = parsed.reliability == .reliable;
                break :blk previous_rx;
            },
            .nack_frag_count = previous_nack_frag_count,
            .nack_frag_emitted = previous_nack_frag_emitted,
            .whole_feedback = previous_whole_feedback,
            .type_information = type_info_copy,
            .type_hash = parsed_type_hash,
            .type_scc_length = parsed_type_scc_length,
            .type_scc_index = parsed_type_scc_index,
            .reliability = parsed.reliability,
            .durability = parsed.durability,
            .history_depth = parsed.history_depth,
            .unicast = self.preferredPeerLocator(
                parsed.unicast_locators[0..parsed.unicast_count],
                null,
                parsed.firstUnicastOfKind(types.Locator.kind_udp_v4),
            ),
            .unicast_v6 = parsed.firstUnicastOfKind(types.Locator.kind_udp_v6),
            .unicast_tcp = parsed.firstUnicastOfKind(types.Locator.kind_tcp_v4),
            .multicast = if (parsed.multicast_count > 0) parsed.multicast_locators[0] else null,
            .last_seen_ns = types.monotonicNanos(),
            .last_ack_ns = previous_ack_ns,
        };
        if (reindex_remote) self.indexRemoteEndpointLocked(parsed.guid, kind, parsed.topic_name);
        if (kind == .reader) {
            // A reader may re-announce an updated content filter; hand it to
            // typed writers that already matched this endpoint.
            for (self.writers.items) |writer| {
                if (!writer.isEnabled()) continue;
                var matched = false;
                for (writer.matched.items) |entry| {
                    if (entry.guid.eql(parsed.guid)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) continue;
                const filter: ?content_filter.Property = if (result.value_ptr.content_filter.filter_expression.len != 0)
                    result.value_ptr.content_filter.view()
                else
                    null;
                notifyWriterFilter(writer, parsed.guid, filter);
            }
        }
        if (self.config.debug_packets) std.debug.print(
            "sedp endpoint kind={s} topic=\"{s}\" type=\"{s}\" rel={s} dur={s} hash={}\n",
            .{ @tagName(kind), parsed.topic_name, parsed.type_name, @tagName(parsed.reliability), @tagName(parsed.durability), parsed_type_hash != null },
        );
        if (!result.found_existing) {
            self.addTopicEndpointLocked(parsed.topic_name, parsed.type_name);
            self.notifyBuiltinEndpointLocked(result.value_ptr, true);
        }
        // Only endpoints on the arriving topic can change match state. The
        // delivery cache is rebuilt lazily on the data path; rebuilding it
        // here made endpoint discovery O(endpoints^3) for many topics.
        if (self.local_topic_endpoints.getPtr(parsed.topic_name)) |local| {
            for (local.writers.items) |writer| {
                self.matchLocalWriterLocked(writer);
                self.reconcileWriterMatchesLocked(writer);
            }
            for (local.readers.items) |reader| {
                self.matchLocalReaderLocked(reader);
                self.reconcileReaderMatchesLocked(reader);
            }
        }
        self.delivery_cache_dirty = true;
        self.mutex.unlock();
        if (parsed_type_hash) |hash| {
            self.requestTypeLookupIfNeeded(hash, xtypes.EK_MINIMAL, parsed_type_scc_length, parsed_type_scc_index, parsed.guid.prefix);
        }
        if (parsed_complete_hash) |hash| {
            self.requestTypeLookupIfNeeded(hash, xtypes.EK_COMPLETE, parsed_complete_scc_length, parsed_complete_scc_index, parsed.guid.prefix);
        }
        if (kind == .reader) self.replayHistoryToNewReaders();

        const writer_guid = types.Guid.init(prefix, view.writer_id);
        const reader_id = if (kind == .writer)
            (if (secure) types.EntityId.sedp_publications_secure_reader else types.EntityId.sedp_publications_reader)
        else
            (if (secure) types.EntityId.sedp_subscriptions_secure_reader else types.EntityId.sedp_subscriptions_reader);

        self.mutex.lock();
        const state_result = self.sedp_readers.getOrPut(self.gpa, writer_guid) catch {
            self.mutex.unlock();
            return;
        };
        if (!state_result.found_existing) {
            state_result.value_ptr.* = .{ .reader_id = reader_id };
        }
        _ = state_result.value_ptr.rx.note(view.sn.toI64());
        state_result.value_ptr.last_addr = src;
        const ack_now = types.monotonicNanos();
        state_result.value_ptr.last_seen_ns = ack_now;
        var ack_set = state_result.value_ptr.rx.missingSet();
        // Contiguous samples need no immediate ACK: the writer learns the
        // range is complete from the coalesced positive ACK or the next
        // heartbeat. A gap is reported right away so repair starts early.
        if (ack_set.num_bits == 0 and ack_now - state_result.value_ptr.last_ack_ns < SEDP_ACK_INTERVAL_NS) {
            self.mutex.unlock();
            return;
        }
        state_result.value_ptr.last_ack_ns = ack_now;
        const ack_count = state_result.value_ptr.rx.nextCount();
        self.mutex.unlock();

        const ack_key = if (secure) self.secureReaderKeyFor(view.writer_id) else null;
        const ack_dest = self.metatrafficDest(prefix, src);
        self.sendAckNackWithKey(
            self.metaSocketFor(ack_dest),
            ack_dest,
            prefix,
            reader_id,
            view.writer_id,
            &ack_set,
            ack_count,
            ack_set.num_bits == 0,
            ack_key,
            secure,
        ) catch {};
    }

    /// Record a PDP sample received from the Discovery Server's reliable SPDP
    /// writer and acknowledge it. `prefix` is the RTPS header source prefix;
    /// for relayed participant data it is the server's prefix, which is what
    /// the ACKNACK must target.
    fn ackSpdpServerData(self: *Participant, prefix: types.GuidPrefix, sn: types.SequenceNumber) void {
        const dest = self.discoveryServerAddress(prefix) orelse return;
        const writer_guid = types.Guid.init(prefix, types.EntityId.spdp_writer);
        self.mutex.lock();
        const state_result = self.spdp_readers.getOrPut(self.gpa, writer_guid) catch {
            self.mutex.unlock();
            return;
        };
        if (!state_result.found_existing) {
            state_result.value_ptr.* = .{ .reader_id = types.EntityId.spdp_reader };
        }
        _ = state_result.value_ptr.rx.note(sn.toI64());
        state_result.value_ptr.last_seen_ns = types.monotonicNanos();
        var ack_set = state_result.value_ptr.rx.missingSet();
        const ack_count = state_result.value_ptr.rx.nextCount();
        self.mutex.unlock();
        self.sendAckNack(
            self.metaSocketFor(dest),
            dest,
            prefix,
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            &ack_set,
            ack_count,
            ack_set.num_bits == 0,
        ) catch {};
    }

    /// Acknowledge the Discovery Server's PDP writer. FastDDS keeps relayed
    /// participant changes in its PDP history until every client's SPDP reader
    /// has acknowledged them; without these ACKNACKs the server never marks
    /// this participant as synchronized and refuses to relay other clients'
    /// endpoint discovery data to it.
    fn handleSpdpServerHeartbeat(
        self: *Participant,
        view: wire.HeartbeatView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        const dest = self.discoveryServerAddress(prefix) orelse return;
        const writer_guid = types.Guid.init(prefix, types.EntityId.spdp_writer);
        self.mutex.lock();
        if (self.incompatible_prefixes.contains(prefix)) {
            self.mutex.unlock();
            return;
        }
        const state_result = self.spdp_readers.getOrPut(self.gpa, writer_guid) catch {
            self.mutex.unlock();
            return;
        };
        if (!state_result.found_existing) {
            state_result.value_ptr.* = .{ .reader_id = types.EntityId.spdp_reader };
        }
        const state = state_result.value_ptr;
        state.last_addr = src;
        state.last_seen_ns = types.monotonicNanos();
        state.rx.noteHeartbeat(view.first_sn.toI64(), view.last_sn.toI64());
        if (view.count == state.last_hb_count and state.rx.missingSet().isEmpty()) {
            self.mutex.unlock();
            return;
        }
        state.last_hb_count = view.count;
        var ack_set = state.rx.missingSet();
        const ack_count = state.rx.nextCount();
        self.mutex.unlock();
        self.sendAckNack(
            self.metaSocketFor(dest),
            dest,
            prefix,
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            &ack_set,
            ack_count,
            ack_set.num_bits == 0,
        ) catch {};
    }

    /// A Discovery Server marks the client's own PDP change as irrelevant with
    /// a GAP. Recording it lets the SPDP reader advance past a sequence number
    /// the server will never retransmit; otherwise every later PDP change
    /// stays behind the gap and is never acknowledged.
    fn handleSpdpServerGap(
        self: *Participant,
        view: wire.GapView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        const dest = self.discoveryServerAddress(prefix) orelse return;
        const writer_guid = types.Guid.init(prefix, types.EntityId.spdp_writer);
        self.mutex.lock();
        const state_result = self.spdp_readers.getOrPut(self.gpa, writer_guid) catch {
            self.mutex.unlock();
            return;
        };
        if (!state_result.found_existing) {
            state_result.value_ptr.* = .{ .reader_id = types.EntityId.spdp_reader };
        }
        const state = state_result.value_ptr;
        state.last_addr = src;
        state.last_seen_ns = types.monotonicNanos();
        var sn = view.gap_start.toI64();
        const gap_base = view.gap_list.base.toI64();
        while (sn < gap_base) : (sn += 1) {
            _ = state.rx.markGapSn(sn);
        }
        var i: u32 = 0;
        while (i < view.gap_list.num_bits) : (i += 1) {
            const candidate = gap_base + @as(i64, i);
            if (view.gap_list.contains(types.SequenceNumber.fromI64(candidate))) {
                _ = state.rx.markGapSn(candidate);
            }
        }
        var ack_set = state.rx.missingSet();
        const ack_count = state.rx.nextCount();
        self.mutex.unlock();
        self.sendAckNack(
            self.metaSocketFor(dest),
            dest,
            prefix,
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            &ack_set,
            ack_count,
            ack_set.num_bits == 0,
        ) catch {};
    }

    fn handleSedpHeartbeat(self: *Participant, view: wire.HeartbeatView, src: transport.Address, prefix: types.GuidPrefix) void {
        const reader_id = if (view.writer_id.eql(types.EntityId.sedp_publications_writer))
            types.EntityId.sedp_publications_reader
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer))
            types.EntityId.sedp_subscriptions_reader
        else if (view.writer_id.eql(types.EntityId.sedp_publications_secure_writer))
            types.EntityId.sedp_publications_secure_reader
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
            types.EntityId.sedp_subscriptions_secure_reader
        else
            return;

        const writer_guid = types.Guid.init(prefix, view.writer_id);
        self.mutex.lock();
        if (self.incompatible_prefixes.contains(prefix)) {
            self.mutex.unlock();
            return;
        }
        const state_result = self.sedp_readers.getOrPut(self.gpa, writer_guid) catch {
            self.mutex.unlock();
            return;
        };
        if (!state_result.found_existing) {
            state_result.value_ptr.* = .{ .reader_id = reader_id };
        }
        const state = state_result.value_ptr;
        state.last_addr = src;
        state.last_seen_ns = types.monotonicNanos();
        state.rx.noteHeartbeat(view.first_sn.toI64(), view.last_sn.toI64());
        if (view.count == state.last_hb_count and state.rx.missingSet().isEmpty()) {
            self.mutex.unlock();
            return;
        }
        state.last_hb_count = view.count;
        var ack_set = state.rx.missingSet();
        const ack_count = state.rx.nextCount();
        self.mutex.unlock();

        if (self.config.debug_packets) {
            std.debug.print("sedp heartbeat from {f} writer={x} first={d} last={d} base={d} bits={d}\n", .{
                prefix, view.writer_id.toU32(), view.first_sn.toI64(), view.last_sn.toI64(), ack_set.base.toI64(), ack_set.num_bits,
            });
        }
        const ack_key = if (reader_id.eql(types.EntityId.sedp_publications_secure_reader) or
            reader_id.eql(types.EntityId.sedp_subscriptions_secure_reader))
            self.secureReaderKeyFor(view.writer_id)
        else
            null;
        const ack_dest = self.metatrafficDest(prefix, src);
        self.sendAckNackWithKey(
            self.metaSocketFor(ack_dest),
            ack_dest,
            prefix,
            reader_id,
            view.writer_id,
            &ack_set,
            ack_count,
            ack_set.num_bits == 0,
            ack_key,
            reader_id.eql(types.EntityId.sedp_publications_secure_reader) or
                reader_id.eql(types.EntityId.sedp_subscriptions_secure_reader),
        ) catch {};
    }

    /// Locate a retained SEDP sample by sequence number. History is ordered,
    /// so a repair request costs O(log n) instead of a linear scan that made
    /// large-domain retransmission quadratic.
    fn findSedpSample(state: *const SedpWriterState, target: i64) ?Sample {
        var lo: usize = 0;
        var hi: usize = state.samples.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const sn = state.samples.items[mid].sn.toI64();
            if (sn == target) return state.samples.items[mid];
            if (sn < target) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    fn handleAckNack(self: *Participant, view: wire.AckNackView, src: transport.Address, prefix: types.GuidPrefix) void {
        const is_pub = view.writer_id.eql(types.EntityId.sedp_publications_writer) or
            view.writer_id.eql(types.EntityId.sedp_publications_secure_writer);
        const is_sub = view.writer_id.eql(types.EntityId.sedp_subscriptions_writer) or
            view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer);
        if (!is_pub and !is_sub) return;

        const state = if (is_pub)
            (if (view.writer_id.eql(types.EntityId.sedp_publications_secure_writer))
                &self.sedp_pub_secure
            else
                &self.sedp_pub)
        else
            (if (view.writer_id.eql(types.EntityId.sedp_subscriptions_secure_writer))
                &self.sedp_sub_secure
            else
                &self.sedp_sub);
        var samples: [32]Sample = undefined;
        var sample_count: usize = 0;

        self.mutex.lock();
        const acked_before = view.sn_set.base.toI64() - 1;
        if (acked_before > state.acked_through) state.acked_through = acked_before;
        if (acked_before > 0) {
            const peer = state.peer_acks.getOrPut(self.gpa, prefix) catch null;
            if (peer) |entry| {
                if (!entry.found_existing or acked_before > entry.value_ptr.*) entry.value_ptr.* = acked_before;
            }
        }
        var bit: u32 = 0;
        while (bit < view.sn_set.num_bits and sample_count < samples.len) : (bit += 1) {
            const requested = types.SequenceNumber.fromI64(view.sn_set.base.toI64() + @as(i64, bit));
            if (!view.sn_set.contains(requested)) continue;
            if (findSedpSample(state, requested.toI64())) |sample| {
                samples[sample_count] = sample;
                sample_count += 1;
            }
        }
        self.mutex.unlock();

        const dest = self.metatrafficDest(prefix, src);
        for (samples[0..sample_count]) |sample| {
            self.sendSedpDataFull(dest, prefix, state.entity_id, sample.sn, sample.payload, view.reader_id, sample.inline_qos, sample.key) catch {};
        }
        if (sample_count > 0) {
            const now = types.monotonicNanos();
            self.mutex.lock();
            const due = now - state.last_resend_hb_ns >= 10 * std.time.ns_per_ms;
            if (due) state.last_resend_hb_ns = now;
            self.mutex.unlock();
            if (due) self.sendSedpHeartbeat(dest, prefix, state) catch {};
        }
    }

    pub fn writeUserKeyed(self: *Participant, writer: *LocalWriter, payload: []const u8, key_hash: [16]u8) Error!void {
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        try qb.addRaw(parameter.PID_KEY_HASH, &key_hash);
        try qb.addSentinel();
        return self.writeUserInline(writer, payload, qos_buf.items, false, key_hash, null);
    }

    /// Write a sample with per-write parameters. Both PIDs for the related
    /// sample identity are emitted: 0x0083 is the DDS-RPC standard and 0x800f
    /// is what FastDDS/RTI have shipped on the wire.
    pub fn writeUserSampleWithParams(self: *Participant, writer: *LocalWriter, payload: []const u8, params: sample_mod.WriteParams) Error!void {
        if (params.related_sample_identity == null and params.source_timestamp == null) {
            return self.writeUserSample(writer, payload);
        }
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        if (params.related_sample_identity) |identity| try addRelatedIdentity(&qb, identity);
        try qb.addSentinel();
        return self.writeUserInline(writer, payload, qos_buf.items, false, null, params.source_timestamp);
    }

    /// Keyed variant of `writeUserSampleWithParams`.
    /// Write a sample with a pre-encoded PID_CONTENT_FILTER_INFO parameter.
    /// Used by typed writers that evaluated remote reader filters locally.
    pub fn writeUserSampleWithFilterInfo(
        self: *Participant,
        writer: *LocalWriter,
        payload: []const u8,
        info: []const u8,
        params: sample_mod.WriteParams,
    ) Error!void {
        return self.writeUserWithFilterInfo(writer, payload, null, false, info, params);
    }

    /// Write a sample with a pre-encoded PID_CONTENT_FILTER_INFO parameter.
    /// `include_key_hash` adds PID_KEY_HASH for keyed data; the DATA key flag
    /// stays clear because the payload is a full sample, not a key-only
    /// dispose/unregister.
    pub fn writeUserWithFilterInfo(
        self: *Participant,
        writer: *LocalWriter,
        payload: []const u8,
        key_hash: ?[16]u8,
        include_key_hash: bool,
        info: []const u8,
        params: sample_mod.WriteParams,
    ) Error!void {
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        if (include_key_hash) {
            if (key_hash) |hash| try qb.addRaw(parameter.PID_KEY_HASH, &hash);
        }
        if (params.related_sample_identity) |identity| try addRelatedIdentity(&qb, identity);
        try qb.addRaw(parameter.PID_CONTENT_FILTER_INFO, info);
        try qb.addSentinel();
        return self.writeUserInline(writer, payload, qos_buf.items, false, key_hash, params.source_timestamp);
    }

    pub fn writeUserKeyedWithParams(
        self: *Participant,
        writer: *LocalWriter,
        payload: []const u8,
        key_hash: [16]u8,
        params: sample_mod.WriteParams,
    ) Error!void {
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        try qb.addRaw(parameter.PID_KEY_HASH, &key_hash);
        if (params.related_sample_identity) |identity| try addRelatedIdentity(&qb, identity);
        try qb.addSentinel();
        return self.writeUserInline(writer, payload, qos_buf.items, false, key_hash, params.source_timestamp);
    }

    pub fn writeUserControl(
        self: *Participant,
        writer: *LocalWriter,
        key_payload: []const u8,
        key_hash: [16]u8,
        status_info: u32,
    ) Error!void {
        // Match FastDDS's control-sample encoding: the instance handle and
        // status travel in the inline QoS and the serialized payload is
        // empty. Sending the key as a K-flagged payload is also valid RTPS,
        // but FastDDS's reader drops it, which breaks cross-vendor
        // dispose/unregister.
        _ = key_payload;
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        try qb.addRaw(parameter.PID_KEY_HASH, &key_hash);
        try qb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(status_info));
        try qb.addSentinel();
        return self.writeUserInline(writer, &.{}, qos_buf.items, false, key_hash, null);
    }

    /// Whether this write should read the coarse monotonic clock. The
    /// explicit participant option wins; otherwise lean participants use the
    /// coarse clock only for best-effort volatile writers with no remote
    /// matched reader, so the timestamp never reaches a remote subscriber.
    /// The participant mutex must be held (or the participant must be
    /// single-threaded).
    fn useCoarseTimestampLocked(self: *Participant, writer: *LocalWriter) bool {
        if (self.config.coarse_source_timestamps) |forced| return forced;
        return self.config.local_ipc_lean and
            writer.remote_matched == 0 and
            !writer.qos.isReliable() and
            writer.qos.durability.kind == .volatile_;
    }

    /// Source timestamp for a write whose monotonic time is already known.
    /// The REALTIME clock is read only when the cached offset is older than
    /// 100 ms, so the hot publish path pays one clock read instead of two.
    /// The participant mutex must be held.
    fn sourceTimestampLocked(self: *Participant, now_mono: i64) types.Timestamp {
        if (self.wallclock_offset_at_ns == 0 or
            now_mono - self.wallclock_offset_at_ns >= 100 * std.time.ns_per_ms)
        {
            var rt: std.c.timespec = undefined;
            var mono: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.REALTIME, &rt);
            _ = std.c.clock_gettime(.MONOTONIC, &mono);
            const rt_ns = @as(i64, @intCast(rt.sec)) * std.time.ns_per_s + @as(i64, @intCast(rt.nsec));
            const mono_ns = @as(i64, @intCast(mono.sec)) * std.time.ns_per_s + @as(i64, @intCast(mono.nsec));
            self.wallclock_offset_ns = rt_ns - mono_ns;
            self.wallclock_offset_at_ns = now_mono;
        }
        const wall_ns = now_mono + self.wallclock_offset_ns;
        const sec = @divFloor(wall_ns, std.time.ns_per_s);
        const nsec = wall_ns - sec * std.time.ns_per_s;
        return .{
            .seconds = @intCast(sec),
            .fraction = @intCast((@as(u64, @intCast(nsec)) << 32) / std.time.ns_per_s),
        };
    }

    fn writeUserInline(
        self: *Participant,
        writer: *LocalWriter,
        payload: []const u8,
        inline_qos: []const u8,
        key: bool,
        key_hash: ?[16]u8,
        timestamp_override: ?types.Timestamp,
    ) Error!void {
        if (!writer.isEnabled()) return error.NotEnabled;
        try self.waitForHistorySpace(writer, 1, payload.len);
        var sn: types.SequenceNumber = undefined;
        var matched_stack: [32]MatchedReader = undefined;
        var matched_heap: ?[]MatchedReader = null;
        defer if (matched_heap) |buf| self.gpa.free(buf);
        var merged_qos: std.ArrayList(u8) = .empty;
        defer merged_qos.deinit(self.gpa);
        var coherent_buf: [coherent.TAGS_LEN]u8 = undefined;
        var effective_qos = inline_qos;

        self.mutex.lock();
        sn = types.SequenceNumber.fromI64(writer.next_sn);
        writer.next_sn += 1;
        const write_now = if (self.useCoarseTimestampLocked(writer)) types.monotonicCoarseNanos() else types.monotonicNanos();
        writer.last_write_ns = write_now;
        self.last_user_write_ns = write_now;
        writer.last_liveliness_assert_ns = write_now;
        if (key_hash) |hash| writer.instance_last_write_ns.put(self.gpa, hash, write_now) catch {};
        const timestamp = timestamp_override orelse writer.source_timestamp_override orelse self.sourceTimestampLocked(write_now);
        if (writer.coherent_depth > 0 and inline_qos.len >= 4) {
            // Replace the caller's sentinel with PID_COHERENT_SET + sentinel.
            merged_qos.appendSlice(self.gpa, inline_qos[0 .. inline_qos.len - 4]) catch {
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            merged_qos.appendSlice(self.gpa, coherent.encodeTags(&coherent_buf, self.coherentTagsLocked(writer))) catch {
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            effective_qos = merged_qos.items;
        }
        if (writer.qos.isReliable() or writer.qos.durability.kind != .volatile_) {
            const copy = self.historyPayloadCopy(writer, payload) catch {
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            const qos_copy = self.gpa.dupe(u8, effective_qos) catch {
                self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            self.appendHistoryLocked(writer, .{
                .sn = sn,
                .payload = copy.bytes,
                .inline_qos = qos_copy,
                .key = key,
                .timestamp_ns = write_now,
                .timestamp = timestamp,
                .history_chunk = copy.chunk,
            }) catch |err| {
                self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                self.gpa.free(qos_copy);
                self.mutex.unlock();
                return err;
            };
        }
        const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
        self.mutex.unlock();

        // Protected writers keep every sample on the encrypted RTPS path;
        // the shared-memory bus is plaintext.
        const local_published = if (self.local_bus) |bus| blk: {
            if (writer.security != null) break :blk false;
            break :blk bus.publish(writer, payload, sn, timestamp, effective_qos);
        } else false;

        self.deliverInProcessFallback(writer, payload, sn, timestamp, effective_qos, local_published);
        for (matched) |reader| {
            if (reader.in_process) continue;
            const locator = reader.locator orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            if (local_published and self.localReaderIpcReady(writer, reader)) continue;
            self.sendUserInlineData(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, sn, effective_qos, payload, key, timestamp, reader.protected) catch {};
            if (reader.reliable) {
                self.maybeSendUserHeartbeat(dest, reader.guid.prefix, writer, reader.guid.entity, reader.protected, write_now);
            }
        }
        if (matched.len == 0 and !writer.qos.isReliable() and !self.config.tcp_only and self.config.multicast) {
            const dest = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_user,
            };
            self.sendUserInlineData(writer, dest, types.GuidPrefix.unknown, types.EntityId.unknown, writer.guid.entity, sn, effective_qos, payload, key, timestamp, false) catch {};
        }
    }

    const ProtectedPayload = struct {
        bytes: []const u8,
        owned: ?[]u8 = null,
    };

    /// Encrypt a serialized payload for a protected remote reader. Returns
    /// the input unchanged when protection is not requested or the writer has
    /// no key material.
    fn protectedPayload(
        self: *Participant,
        writer: *LocalWriter,
        payload: []const u8,
        protect: bool,
    ) Error!ProtectedPayload {
        if (!protect) return .{ .bytes = payload };
        writer.payload_protection_lock.lock();
        defer writer.payload_protection_lock.unlock();
        const state = if (writer.security) |*s| s else return .{ .bytes = payload };
        const ctx = if (state.payload_ctx) |*c| c else return .{ .bytes = payload };
        const encoded = sec_crypto.encodePayload(ctx, self.gpa, payload) catch
            return error.SecurityFailed;
        return .{ .bytes = encoded, .owned = encoded };
    }

    fn protectedPayloadForReader(
        self: *Participant,
        writer: *LocalWriter,
        sn: types.SequenceNumber,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        payload: []const u8,
        protect: bool,
    ) Error!ProtectedPayload {
        if (!protect) return .{ .bytes = payload };
        if (try self.repair_queue.cloneCipher(self.gpa, writer.guid, types.Guid.init(prefix, reader_id), sn)) |bytes| {
            return .{ .bytes = bytes, .owned = bytes };
        }
        const encoded = try self.protectedPayload(writer, payload, protect);
        if (encoded.owned) |bytes| {
            const cached = self.repair_queue.reuseOrCacheCipher(self.gpa, writer.guid, types.Guid.init(prefix, reader_id), sn, bytes) catch {
                self.gpa.free(bytes);
                return error.OutOfMemory;
            };
            switch (cached) {
                .replacement => |copy| {
                    self.gpa.free(bytes);
                    return .{ .bytes = copy, .owned = copy };
                },
                .stored, .unavailable => {},
            }
        }
        return encoded;
    }

    fn receiverSlice(
        receiver: ?sec_crypto.ReceiverKey,
        storage: *[1]sec_crypto.ReceiverKey,
    ) []const sec_crypto.ReceiverKey {
        if (receiver) |key| {
            storage[0] = key;
            return storage[0..1];
        }
        return &.{};
    }

    /// Derive the receiver-specific MAC key for one matched remote reader.
    /// Returns null when the reader did not receive origin-authentication
    /// material.
    fn originReceiverKey(
        self: *Participant,
        writer: *LocalWriter,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
    ) ?sec_crypto.ReceiverKey {
        _ = self;
        if (prefix.eql(types.GuidPrefix.unknown)) return null;
        const state = if (writer.security) |*s| s else return null;
        const ctx = if (state.message_ctx) |*c| c else return null;
        const reader_guid = types.Guid.init(prefix, reader_id);
        writer.origin_mutex.lock();
        const origin = writer.origin_keys.get(reader_guid);
        writer.origin_mutex.unlock();
        const material = origin orelse return null;
        return .{
            .key_id = material.key_id,
            .key = sec_crypto.deriveReceiverKey(
                &material.master_key,
                &state.message.master_salt,
                ctx.session_id,
                ctx.kind,
            ),
        };
    }

    /// Append a DATA submessage, wrapping it in SEC_PREFIX/SEC_BODY/SEC_POSTFIX
    /// when the destination reader requires submessage protection.
    fn appendDataSubmessage(
        self: *Participant,
        builder: *wire.Builder,
        writer: *LocalWriter,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos_in: ?[]const u8,
        payload: []const u8,
        key: bool,
        protect: bool,
    ) Error!void {
        const inline_qos: ?[]const u8 = if (inline_qos_in) |value|
            (if (value.len == 0) null else value)
        else
            null;
        // Dispose/unregister control samples carry no payload and no D/K
        // flag; FastDDS drops a D-flagged DATA with a zero-length payload.
        const control = !key and payload.len == 0;
        if (!protect or writer.security == null) {
            if (control) return builder.addDataControl(reader_id, writer_id, sn, inline_qos);
            return builder.addData(reader_id, writer_id, sn, inline_qos, payload, key);
        }
        const state = &writer.security.?;
        const ctx = if (state.message_ctx) |*c| c else {
            if (control) return builder.addDataControl(reader_id, writer_id, sn, inline_qos);
            return builder.addData(reader_id, writer_id, sn, inline_qos, payload, key);
        };
        var receiver_storage: [1]sec_crypto.ReceiverKey = undefined;
        const receiver = self.originReceiverKey(writer, prefix, reader_id);
        var sub = try wire.Builder.initSubmessages(self.gpa, &writer.security_sub_buf, .little);
        if (control) {
            try sub.addDataControl(reader_id, writer_id, sn, inline_qos);
        } else {
            try sub.addData(reader_id, writer_id, sn, inline_qos, payload, key);
        }
        const encoded = try sec_crypto.encodeSubmessage(
            ctx,
            self.gpa,
            writer.security_sub_buf.items,
            receiverSlice(receiver, &receiver_storage),
        );
        defer self.gpa.free(encoded);
        try builder.buf.appendSlice(self.gpa, encoded);
    }

    fn appendHeartbeatSubmessage(
        self: *Participant,
        builder: *wire.Builder,
        writer: *LocalWriter,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        first: types.SequenceNumber,
        last: types.SequenceNumber,
        liveliness: bool,
        protect: bool,
    ) Error!void {
        // Every generated heartbeat gets a fresh serial, including repeats
        // covering the same history. The caller holds writer.send_lock.
        const count = @import("../rtps/count.zig").advance(&writer.heartbeat_count);
        if (!protect or writer.security == null) {
            return builder.addHeartbeat(reader_id, writer_id, first, last, count, false, liveliness);
        }
        const state = &writer.security.?;
        const ctx = if (state.message_ctx) |*c| c else return builder.addHeartbeat(reader_id, writer_id, first, last, count, false, liveliness);
        var receiver_storage: [1]sec_crypto.ReceiverKey = undefined;
        const receiver = self.originReceiverKey(writer, prefix, reader_id);
        var sub = try wire.Builder.initSubmessages(self.gpa, &writer.security_sub_buf, .little);
        try sub.addHeartbeat(reader_id, writer_id, first, last, count, false, liveliness);
        const encoded = try sec_crypto.encodeSubmessage(
            ctx,
            self.gpa,
            writer.security_sub_buf.items,
            receiverSlice(receiver, &receiver_storage),
        );
        defer self.gpa.free(encoded);
        try builder.buf.appendSlice(self.gpa, encoded);
    }

    fn appendDataFragSubmessage(
        self: *Participant,
        builder: *wire.Builder,
        writer: *LocalWriter,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        fragment_start: u32,
        fragments_in_submessage: u16,
        fragment_size: u16,
        sample_size: u32,
        inline_qos: ?[]const u8,
        payload: []const u8,
        protect: bool,
    ) Error!void {
        if (!protect or writer.security == null) {
            return builder.addDataFrag(
                reader_id,
                writer_id,
                sn,
                fragment_start,
                fragments_in_submessage,
                fragment_size,
                sample_size,
                inline_qos,
                payload,
            );
        }
        const state = &writer.security.?;
        const ctx = if (state.message_ctx) |*c| c else return builder.addDataFrag(
            reader_id,
            writer_id,
            sn,
            fragment_start,
            fragments_in_submessage,
            fragment_size,
            sample_size,
            inline_qos,
            payload,
        );
        var receiver_storage: [1]sec_crypto.ReceiverKey = undefined;
        const receiver = self.originReceiverKey(writer, prefix, reader_id);
        var sub = try wire.Builder.initSubmessages(self.gpa, &writer.security_sub_buf, .little);
        try sub.addDataFrag(
            reader_id,
            writer_id,
            sn,
            fragment_start,
            fragments_in_submessage,
            fragment_size,
            sample_size,
            inline_qos,
            payload,
        );
        const encoded = try sec_crypto.encodeSubmessage(
            ctx,
            self.gpa,
            writer.security_sub_buf.items,
            receiverSlice(receiver, &receiver_storage),
        );
        defer self.gpa.free(encoded);
        try builder.buf.appendSlice(self.gpa, encoded);
    }

    fn appendHeartbeatFragSubmessage(
        self: *Participant,
        builder: *wire.Builder,
        writer: *LocalWriter,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        last_fragment_num: u32,
        protect: bool,
    ) Error!void {
        const count = @import("../rtps/count.zig").advance(&writer.heartbeat_frag_count);
        if (!protect or writer.security == null) {
            return builder.addHeartbeatFrag(
                reader_id,
                writer_id,
                sn,
                last_fragment_num,
                count,
            );
        }
        const state = &writer.security.?;
        const ctx = if (state.message_ctx) |*c| c else return builder.addHeartbeatFrag(
            reader_id,
            writer_id,
            sn,
            last_fragment_num,
            count,
        );
        var receiver_storage: [1]sec_crypto.ReceiverKey = undefined;
        const receiver = self.originReceiverKey(writer, prefix, reader_id);
        var sub = try wire.Builder.initSubmessages(self.gpa, &writer.security_sub_buf, .little);
        try sub.addHeartbeatFrag(
            reader_id,
            writer_id,
            sn,
            last_fragment_num,
            count,
        );
        const encoded = try sec_crypto.encodeSubmessage(
            ctx,
            self.gpa,
            writer.security_sub_buf.items,
            receiverSlice(receiver, &receiver_storage),
        );
        defer self.gpa.free(encoded);
        try builder.buf.appendSlice(self.gpa, encoded);
    }

    fn sendUserInlineData(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos: []const u8,
        payload: []const u8,
        key: bool,
        timestamp: types.Timestamp,
        protect: bool,
    ) Error!void {
        const protected_payload = try self.protectedPayloadForReader(writer, sn, prefix, reader_id, payload, protect);
        defer if (protected_payload.owned) |owned| self.gpa.free(owned);
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        if (self.shouldDropUserPacket()) return;
        writer.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(timestamp);
        try self.appendDataSubmessage(
            &builder,
            writer,
            prefix,
            reader_id,
            writer_id,
            sn,
            inline_qos,
            protected_payload.bytes,
            key,
            protect,
        );
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    /// Retransmit history samples, packing DATA submessages into full
    /// datagrams. Repairing a gap one syscall per sample is the difference
    /// between a 3-datagram repair and a 256-datagram repair, which matters
    /// when the writer is backpressured waiting for those acknowledgments.
    /// Each sample carries its own source timestamp so destination-order
    /// checks stay correct.
    fn sendUserRetransmitBatch(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        samples: []const Sample,
        protect: bool,
    ) Error!void {
        try sample_repair_mod.emitBatch(self, writer, dest, prefix, reader_id, samples, protect, SampleRepairOps);
    }

    fn shouldDropUserPacket(self: *Participant) bool {
        if (self.config.drop_every_n == 0) return false;
        const state = self.drop_state.load(.monotonic) *% 1664525 +% 1013904223;
        self.drop_state.store(state, .monotonic);
        return (state % self.config.drop_every_n) == 0;
    }

    /// Append a sample to the writer history and enforce the keep-last depth
    /// without shifting the live entries on every write. The participant
    /// mutex must be held. On error the caller still owns the sample payload.
    /// Effective history bound: KEEP_ALL is limited by the resource limit
    /// rather than the keep-last depth. An enabled DurabilityService policy
    /// may retain more history for late joiners than the writer itself.
    fn historyDepth(writer: *const LocalWriter) usize {
        const ds = writer.qos.durability_service;
        if (ds.enabled) {
            if (ds.history.kind == .keep_all) return @intCast(@max(ds.max_samples, 1));
            const service_depth: usize = @intCast(@max(ds.history.depth, 1));
            if (writer.qos.history.kind == .keep_all) {
                return @max(service_depth, @as(usize, @intCast(@max(writer.qos.resource_limits.max_samples, 1))));
            }
            const writer_depth: usize = @intCast(@max(writer.qos.history.depth, 1));
            return @max(writer_depth, service_depth);
        }
        if (writer.qos.history.kind == .keep_all) {
            return @intCast(@max(writer.qos.resource_limits.max_samples, 1));
        }
        return @intCast(@max(writer.qos.history.depth, 1));
    }

    /// Copy a payload into history. Payloads are packed into per-writer
    /// chunks; a per-sample allocation takes the mmap path for large samples.
    fn historyPayloadCopy(self: *Participant, writer: *LocalWriter, payload: []const u8) Error!history_arena.Allocation {
        const allocation = writer.history_arena.alloc(self.gpa, payload.len) catch return error.OutOfMemory;
        @memcpy(allocation.bytes, payload);
        return allocation;
    }

    /// Release a history payload. Chunk-backed payloads return their slot to
    /// the writer arena; independently allocated payloads (persistence replay,
    /// control markers) are freed directly.
    fn releaseHistoryPayload(self: *Participant, writer: *LocalWriter, payload: []u8, chunk: u32) void {
        if (chunk == sample_mod.no_history_chunk) {
            if (payload.len != 0) self.gpa.free(payload);
            return;
        }
        writer.history_arena.free(self.gpa, chunk);
    }

    /// Release the payloads of history samples that every matched reliable
    /// reader has acknowledged. A VOLATILE writer never replays history to
    /// late joiners and repairs only serve unacknowledged samples, so those
    /// bytes are dead. The entries remain, preserving KEEP_ALL resource
    /// accounting and the writer cache status. The participant mutex must be
    /// held.
    fn releaseAcknowledgedHistoryLocked(self: *Participant, writer: *LocalWriter) void {
        if (!writer.qos.isReliable()) return;
        if (writer.qos.durability.kind != .volatile_) return;
        var through: i64 = writer.next_sn - 1;
        for (writer.matched.items) |reader| {
            if (!reader.reliable) continue;
            if (reader.acked_through < through) through = reader.acked_through;
        }
        if (through <= 0) return;
        var i = @max(writer.release_cursor, writer.history_head);
        while (i < writer.history.items.len) : (i += 1) {
            const sample = &writer.history.items[i];
            if (sample.sn.toI64() > through) break;
            if (sample.payload_released) continue;
            writer.inflight_bytes -|= sample.payload.len;
            self.releaseHistoryPayload(writer, sample.payload, sample.history_chunk);
            sample.payload = &.{};
            sample.history_chunk = sample_mod.no_history_chunk;
            sample.payload_released = true;
            if (sample.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
            sample.inline_qos = null;
        }
        writer.release_cursor = i;
    }

    fn appendHistoryLocked(self: *Participant, writer: *LocalWriter, sample: Sample) Error!void {
        // Persist before publishing into history: a log failure aborts the
        // write while the caller still owns the sample slices.
        if (writer.persistence) |log| {
            if (!writer.replaying) log.append(sample) catch return error.PersistenceFailed;
        }
        try writer.history.append(self.gpa, sample);
        writer.inflight_bytes +|= sample.payload.len;
        const live_now: u64 = @intCast(writer.history.items.len - writer.history_head);
        if (live_now > writer.history_peak) writer.history_peak = live_now;
        const depth = historyDepth(writer);
        while (writer.history.items.len - writer.history_head > depth) {
            const old = writer.history.items[writer.history_head];
            writer.inflight_bytes -|= old.payload.len;
            self.releaseHistoryPayload(writer, old.payload, old.history_chunk);
            if (old.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
            writer.history_head += 1;
        }
        if (writer.release_cursor < writer.history_head) writer.release_cursor = writer.history_head;
        // Compact when at least half of the backing array is stale. This is
        // amortized O(1) per sample instead of an O(depth) shift per write.
        if (writer.history_head > 1024 and writer.history_head * 2 >= writer.history.items.len) {
            const old_head = writer.history_head;
            const live = writer.history.items.len - old_head;
            std.mem.copyForwards(Sample, writer.history.items[0..live], writer.history.items[old_head..]);
            writer.history.items.len = live;
            writer.history_head = 0;
            writer.release_cursor = if (writer.release_cursor > old_head) writer.release_cursor - old_head else 0;
        }
    }

    const HistoryWaitOps = struct {
        pub const historyDepth = Participant.historyDepth;
        pub const heartbeat = Participant.sendWriterHeartbeat;
        pub const drain = Participant.drainSocketNonBlocking;
        pub const acks = Participant.sendDueAcks;
    };

    fn historyCanAccept(writer: *const LocalWriter, incoming: usize, incoming_bytes: usize) bool {
        return backpressure_mod.canAccept(writer, incoming, incoming_bytes, HistoryWaitOps);
    }

    pub fn waitForHistorySpace(self: *Participant, writer: *LocalWriter, incoming: usize, incoming_bytes: usize) Error!void {
        return backpressure_mod.wait(self, writer, incoming, incoming_bytes, HistoryWaitOps);
    }

    fn signalHistorySpace(writer: *LocalWriter) void {
        backpressure_mod.signal(writer);
    }

    /// Coherent-set identifiers for a sample about to be written. The
    /// participant mutex must be held. A publisher-owned writer inside an
    /// open publisher coherent set also allocates a publisher-wide group
    /// sequence number (PID_GROUP_COHERENT_SET / PID_GROUP_SEQ_NUM).
    fn coherentTagsLocked(self: *Participant, writer: *LocalWriter) coherent.SetTags {
        var tags = coherent.SetTags{ .set_first = writer.coherent_first_sn };
        if (writer.publisher_ref) |publisher| {
            if (publisher.coherent_depth > 0) {
                if (publisher.group_set_first == null) {
                    publisher.group_set_first = self.group_next_sn;
                }
                tags.group_set = publisher.group_set_first.?;
                tags.group_sn = self.group_next_sn;
                self.group_next_sn += 1;
            }
        }
        return tags;
    }

    /// Open a coherent set on `writer`. Samples written while the set is open
    /// carry PID_COHERENT_SET on the wire and are released atomically by
    /// coherent-access readers. Nested calls close on the outermost end.
    pub fn beginCoherentSet(self: *Participant, writer: *LocalWriter) Error!void {
        if (!writer.isEnabled()) return error.NotEnabled;
        if (!writer.qos.presentation.coherent_access) return error.CoherentAccessNotEnabled;
        // Flush coalesced samples first so the set starts on a clean boundary.
        writer.flushPending();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (writer.coherent_depth == 0) writer.coherent_first_sn = writer.next_sn;
        writer.coherent_depth += 1;
    }

    /// Close the innermost coherent set. The outermost call sends the
    /// end-of-coherent-set marker: a DATA submessage with no serialized
    /// payload that carries PID_COHERENT_SET = SEQUENCENUMBER_UNKNOWN and
    /// consumes the next writer sequence number (DDSI-RTPS 2.5 §8.7.6).
    pub fn endCoherentSet(self: *Participant, writer: *LocalWriter) Error!void {
        self.mutex.lock();
        if (writer.coherent_depth == 0) {
            self.mutex.unlock();
            return error.NoCoherentSet;
        }
        self.mutex.unlock();

        // Flush while the set is still open so staged samples join it.
        writer.flushPending();

        var ecs_sn: types.SequenceNumber = undefined;
        var have_marker = false;
        var ecs_tags = coherent.SetTags{ .set_first = coherent.SEQUENCENUMBER_UNKNOWN };
        var matched_stack: [32]MatchedReader = undefined;
        var matched_heap: ?[]MatchedReader = null;
        defer if (matched_heap) |buf| self.gpa.free(buf);
        var timestamp: types.Timestamp = .{};

        self.mutex.lock();
        writer.coherent_depth -= 1;
        if (writer.coherent_depth > 0) {
            self.mutex.unlock();
            return;
        }
        const first_sn = writer.coherent_first_sn;
        writer.coherent_first_sn = 0;
        if (writer.next_sn > first_sn) {
            ecs_sn = types.SequenceNumber.fromI64(writer.next_sn);
            writer.next_sn += 1;
            have_marker = true;
            if (writer.publisher_ref) |publisher| {
                if (publisher.group_set_first) |group_set| ecs_tags.group_set = group_set;
            }
            const write_now = if (self.useCoarseTimestampLocked(writer)) types.monotonicCoarseNanos() else types.monotonicNanos();
            timestamp = writer.source_timestamp_override orelse self.sourceTimestampLocked(write_now);
            writer.last_write_ns = write_now;
            self.last_user_write_ns = write_now;
            writer.last_liveliness_assert_ns = write_now;
            if (writer.qos.isReliable() or writer.qos.durability.kind != .volatile_) {
                var qos_buf: [coherent.TAGS_LEN]u8 = undefined;
                const qos_bytes = coherent.encodeTags(&qos_buf, ecs_tags);
                const qos_copy = self.gpa.dupe(u8, qos_bytes) catch {
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
                self.appendHistoryLocked(writer, .{
                    .sn = ecs_sn,
                    .payload = &.{},
                    .inline_qos = qos_copy,
                    .timestamp_ns = write_now,
                    .timestamp = timestamp,
                }) catch |err| {
                    self.gpa.free(qos_copy);
                    self.mutex.unlock();
                    return err;
                };
            }
        }
        const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
        self.mutex.unlock();

        if (!have_marker) return;
        var qos_buf: [coherent.TAGS_LEN]u8 = undefined;
        const qos_bytes = coherent.encodeTags(&qos_buf, ecs_tags);
        for (matched) |reader| {
            const locator = reader.locator orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            self.sendUserInlineData(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, ecs_sn, qos_bytes, &.{}, false, timestamp, reader.protected) catch {};
            if (reader.reliable) {
                self.maybeSendUserHeartbeat(dest, reader.guid.prefix, writer, reader.guid.entity, reader.protected, types.monotonicNanos());
            }
        }
        if (matched.len == 0 and !writer.qos.isReliable() and !self.config.tcp_only and self.config.multicast) {
            const dest = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_user,
            };
            self.sendUserInlineData(writer, dest, types.GuidPrefix.unknown, types.EntityId.unknown, writer.guid.entity, ecs_sn, qos_bytes, &.{}, false, timestamp, false) catch {};
        }
    }

    pub fn writeUserSample(self: *Participant, writer: *LocalWriter, payload: []const u8) Error!void {
        _ = try self.writeUserSampleInner(writer, payload, true, null);
    }

    /// Write one sample and return the RTPS identity the wire uses. A ROS 2
    /// service client needs it to match the reply's related sample identity;
    /// the write is synchronous because the sequence number is assigned only
    /// when the sample is serialized.
    pub fn writeUserSampleWithIdentity(self: *Participant, writer: *LocalWriter, payload: []const u8) Error!types.SampleIdentity {
        return self.writeUserSampleInner(writer, payload, true, null);
    }

    /// Write a sample whose key is known to the caller but is not attached
    /// as inline QoS (plain keyed write).
    pub fn writeUserSampleTracked(self: *Participant, writer: *LocalWriter, payload: []const u8, key_hash: [16]u8) Error!void {
        _ = try self.writeUserSampleInner(writer, payload, true, key_hash);
    }

    /// A write loan: the caller serializes directly into shared memory and
    /// publishes without an extra copy. Heap-backed loans keep the API usable
    /// when the local bus is unavailable or the payload does not fit a block.
    pub const WriterLoan = struct {
        participant: *Participant,
        writer: *LocalWriter,
        bus: ?local_bus_mod.Bus.Loan = null,
        heap: ?[]u8 = null,
        /// Inline QoS bytes (owned when `heap` is set, else inside the block).
        inline_qos: []u8 = &.{},
        /// Caller-writable payload area.
        payload: []u8 = &.{},
        done: bool = false,

        pub fn publish(self: *WriterLoan, payload_len: usize) Error!void {
            try self.participant.publishWriterLoan(self, payload_len);
        }

        pub fn discard(self: *WriterLoan) void {
            self.participant.cancelWriterLoan(self);
        }
    };

    /// Shared-memory-only loan; null when the local bus cannot serve it.
    /// Unlike `loanWriter` this never allocates a heap fallback, so typed
    /// writers can probe it on every publish without overhead.
    pub fn tryLoan(
        self: *Participant,
        writer: *LocalWriter,
        inline_qos: []const u8,
        max_payload: usize,
    ) ?WriterLoan {
        if (self.local_bus) |bus| {
            if (writer.security == null) {
                // A single-threaded participant can create the loan without
                // the bus lock. Stale or degraded mappings and growth stay on
                // the locked path; a failed unlocked loan is final for this
                // call, so recovery happens on the next attempt once the
                // cached mapping is observed stale.
                const bus_loan = if (!self.reactorRunning() and !bus.grow and bus.entryUsable(writer))
                    bus.beginLoanUnlocked(writer, inline_qos, max_payload)
                else
                    bus.beginLoan(writer, inline_qos, max_payload);
                if (bus_loan) |loan| {
                    var result = WriterLoan{ .participant = self, .writer = writer };
                    result.bus = loan;
                    result.inline_qos = loan.inline_qos;
                    result.payload = loan.payload;
                    return result;
                }
            }
        }
        return null;
    }

    /// Reserve a buffer for one sample. When `local_ipc` is active and the
    /// sample fits, the buffer is inside the shared block and publishing it
    /// is zero-copy; otherwise a heap buffer is returned and publishing takes
    /// the normal write path.
    pub fn loanWriter(
        self: *Participant,
        writer: *LocalWriter,
        inline_qos: []const u8,
        max_payload: usize,
    ) Error!WriterLoan {
        if (self.tryLoan(writer, inline_qos, max_payload)) |result| return result;
        var result = WriterLoan{ .participant = self, .writer = writer };
        const heap = self.gpa.alloc(u8, max_payload) catch return error.OutOfMemory;
        result.heap = heap;
        result.payload = heap;
        result.inline_qos = self.gpa.dupe(u8, inline_qos) catch {
            self.gpa.free(heap);
            return error.OutOfMemory;
        };
        return result;
    }

    /// Publish a loaned sample. The local block (when present) carries the
    /// serialized payload already; remote readers and reliable history still
    /// receive a copy.
    pub fn publishWriterLoan(self: *Participant, loan: *WriterLoan, payload_len: usize) Error!void {
        if (loan.done) return error.PreconditionNotMet;
        const writer = loan.writer;
        if (!writer.isEnabled()) return error.NotEnabled;
        if (payload_len > loan.payload.len) return error.ValueOutOfRange;
        if (loan.bus != null) {
            try self.waitForHistorySpace(writer, 1, payload_len);
            var matched_stack: [32]MatchedReader = undefined;
            var matched_heap: ?[]MatchedReader = null;
            defer if (matched_heap) |buf| self.gpa.free(buf);
            var sn: types.SequenceNumber = undefined;
            var timestamp: types.Timestamp = undefined;
            var write_now: i64 = 0;
            // A single-threaded best-effort writer with no remote reader and
            // no history needs no participant lock: the sequence number,
            // timestamp and liveliness fields are writer-local, and the
            // history/snapshot bookkeeping below is skipped by construction.
            const locked = self.reactorRunning() or
                writer.remote_matched != 0 or
                writer.qos.isReliable() or
                writer.qos.durability.kind != .volatile_;
            if (locked) self.mutex.lock();
            sn = types.SequenceNumber.fromI64(writer.next_sn);
            writer.next_sn += 1;
            write_now = if (self.useCoarseTimestampLocked(writer)) types.monotonicCoarseNanos() else types.monotonicNanos();
            writer.last_write_ns = write_now;
            self.last_user_write_ns = write_now;
            writer.last_liveliness_assert_ns = write_now;
            timestamp = writer.source_timestamp_override orelse self.sourceTimestampLocked(write_now);
            if (writer.qos.isReliable() or writer.qos.durability.kind != .volatile_) {
                const copy = self.historyPayloadCopy(writer, loan.payload[0..payload_len]) catch {
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
                var qos_copy: ?[]u8 = null;
                if (loan.inline_qos.len != 0) {
                    qos_copy = self.gpa.dupe(u8, loan.inline_qos) catch {
                        self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                        self.mutex.unlock();
                        return error.OutOfMemory;
                    };
                }
                self.appendHistoryLocked(writer, .{
                    .sn = sn,
                    .payload = copy.bytes,
                    .inline_qos = qos_copy,
                    .timestamp_ns = write_now,
                    .timestamp = timestamp,
                    .history_chunk = copy.chunk,
                }) catch |err| {
                    self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                    if (qos_copy) |qos_bytes| self.gpa.free(qos_bytes);
                    self.mutex.unlock();
                    return err;
                };
            }
            // Fused single-reader local loan publish: the only matched reader
            // is local and its capability matches the writer's cached
            // segment, so skip the snapshot, Delivery partition and UDP loop.
            // A failed publish falls through to the generic Delivery path.
            if (!locked and writer.security == null and writer.matched.items.len == 1) {
                if (self.local_bus) |bus| {
                    if (!bus.grow) {
                        const route = writer.matched.items[0];
                        const capability = route.ipc_capability;
                        if (!route.in_process and !route.protected and !route.reliable and
                            capability != null and
                            capability.?.segment_id == writer.ipc_segment_id and
                            capability.?.segment_generation == writer.ipc_segment_generation)
                        {
                            if (bus.publishLoanUnlocked(&loan.bus.?, writer, payload_len, sn, timestamp)) {
                                loan.done = true;
                                return;
                            }
                        }
                    }
                }
            }
            const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
            if (locked) self.mutex.unlock();

            const Delivery = struct {
                participant: *Participant,
                loan: *WriterLoan,
                sn: types.SequenceNumber,
                timestamp: types.Timestamp,
                now: i64,
                len: usize,

                pub fn ready(context: *@This(), reader: MatchedReader) bool {
                    return context.participant.localReaderIpcReady(context.loan.writer, reader);
                }
                pub fn local(context: *@This(), native_possible: bool) void {
                    const value = context.loan;
                    context.participant.deliverInProcessFallback(value.writer, value.payload[0..context.len], context.sn, context.timestamp, value.inline_qos, native_possible);
                }
                pub fn send(context: *@This(), reader: MatchedReader) Error!void {
                    if (reader.in_process) return;
                    const participant = context.participant;
                    const locator = reader.locator orelse return;
                    const dest = participant.addressForLocator(locator) orelse return;
                    const value = context.loan;
                    try participant.sendUserData(value.writer, dest, reader.guid.prefix, reader.guid.entity, value.writer.guid.entity, context.sn, value.inline_qos, value.payload[0..context.len], context.timestamp, reader.protected, context.now, true);
                    if (reader.reliable) participant.maybeSendUserHeartbeat(dest, reader.guid.prefix, value.writer, reader.guid.entity, reader.protected, context.now);
                }
                pub fn publish(context: *@This()) bool {
                    const value = context.loan;
                    const bus = context.participant.local_bus.?;
                    if (!context.participant.reactorRunning() and
                        bus.publishLoanUnlocked(&value.bus.?, value.writer, context.len, context.sn, context.timestamp))
                    {
                        return true;
                    }
                    return bus.publishLoan(&value.bus.?, value.writer, context.len, context.sn, context.timestamp);
                }
                pub fn close(context: *@This(), native: bool) void {
                    const value = context.loan;
                    if (!native) context.participant.local_bus.?.cancelLoan(&value.bus.?);
                    value.done = true;
                }
            };
            var delivery = Delivery{ .participant = self, .loan = loan, .sn = sn, .timestamp = timestamp, .now = write_now, .len = payload_len };
            try @import("writer/loan_delivery.zig").deliver(matched, &delivery, Delivery);
            return;
        }

        // Heap fallback: one copy into the normal write path.
        try self.writeUserInline(writer, loan.payload[0..payload_len], loan.inline_qos, false, null, null);
        if (loan.heap) |heap| self.gpa.free(heap);
        if (loan.inline_qos.len != 0) self.gpa.free(loan.inline_qos);
        loan.done = true;
    }

    pub fn cancelWriterLoan(self: *Participant, loan: *WriterLoan) void {
        if (loan.done) return;
        if (loan.bus) |*bus_loan| {
            if (self.local_bus) |bus| bus.cancelLoan(bus_loan);
        } else {
            if (loan.heap) |heap| self.gpa.free(heap);
            if (loan.inline_qos.len != 0) self.gpa.free(loan.inline_qos);
        }
        loan.done = true;
    }

    fn writeUserSampleInner(self: *Participant, writer: *LocalWriter, payload: []const u8, allow_wait: bool, key_hash: ?[16]u8) Error!types.SampleIdentity {
        if (!writer.isEnabled()) return error.NotEnabled;
        if (allow_wait) try self.waitForHistorySpace(writer, 1, payload.len);
        var sn: types.SequenceNumber = undefined;
        var matched_stack: [32]MatchedReader = undefined;
        var matched_heap: ?[]MatchedReader = null;
        defer if (matched_heap) |buf| self.gpa.free(buf);
        var coherent_buf: [coherent.TAGS_LEN]u8 = undefined;
        var inline_qos: ?[]const u8 = null;

        // A single-threaded best-effort volatile writer with no remote
        // matched reader needs no participant lock: the sequence number,
        // timestamp and liveliness fields are writer-local, and history and
        // the matched snapshot are either skipped or only read by this
        // thread.
        const locked = self.reactorRunning() or
            writer.remote_matched != 0 or
            writer.qos.isReliable() or
            writer.qos.durability.kind != .volatile_;
        if (locked) self.mutex.lock();
        sn = types.SequenceNumber.fromI64(writer.next_sn);
        writer.next_sn += 1;
        const write_now = if (self.useCoarseTimestampLocked(writer)) types.monotonicCoarseNanos() else types.monotonicNanos();
        writer.last_write_ns = write_now;
        self.last_user_write_ns = write_now;
        writer.last_liveliness_assert_ns = write_now;
        if (key_hash) |hash| writer.instance_last_write_ns.put(self.gpa, hash, write_now) catch {};
        const timestamp = writer.source_timestamp_override orelse self.sourceTimestampLocked(write_now);
        if (writer.coherent_depth > 0) {
            inline_qos = coherent.encodeTags(&coherent_buf, self.coherentTagsLocked(writer));
        }
        if (writer.qos.isReliable() or writer.qos.durability.kind != .volatile_) {
            const copy = self.historyPayloadCopy(writer, payload) catch {
                if (locked) self.mutex.unlock();
                return error.OutOfMemory;
            };
            var qos_copy: ?[]u8 = null;
            if (inline_qos) |qos_bytes| {
                qos_copy = self.gpa.dupe(u8, qos_bytes) catch {
                    self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                    if (locked) self.mutex.unlock();
                    return error.OutOfMemory;
                };
            }
            self.appendHistoryLocked(writer, .{
                .sn = sn,
                .payload = copy.bytes,
                .inline_qos = qos_copy,
                .timestamp_ns = write_now,
                .timestamp = timestamp,
                .history_chunk = copy.chunk,
            }) catch |err| {
                self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                if (qos_copy) |qos_bytes| self.gpa.free(qos_bytes);
                if (locked) self.mutex.unlock();
                return err;
            };
        }
        // Fused single-reader local publish: no matched snapshot, loopback
        // fan-out or UDP fallback is needed when the only matched reader is on
        // this host and its shared-memory subscription matches this writer's
        // segment. A failed publish falls through to the generic path.
        if (!locked and writer.security == null and writer.matched.items.len == 1) {
            if (self.local_bus) |bus| {
                // Growth replaces the generation under the publish; the
                // reader's announced capability would go stale, so keep the
                // generic path that also sends the RTPS fallback.
                if (!bus.grow) {
                    const route = writer.matched.items[0];
                    const capability = route.ipc_capability;
                    if (!route.in_process and !route.protected and !route.reliable and
                        capability != null and
                        capability.?.segment_id == writer.ipc_segment_id and
                        capability.?.segment_generation == writer.ipc_segment_generation)
                    {
                        const qos_bytes = if (inline_qos) |bytes| bytes else &.{};
                        if (bus.publishUnlocked(writer, payload, sn, timestamp, qos_bytes)) {
                            return .{ .writer_guid = writer.guid, .sequence_number = sn };
                        }
                    }
                }
            }
        }
        const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
        if (locked) self.mutex.unlock();

        // Protected writers keep every sample on the encrypted RTPS path;
        // the shared-memory bus is plaintext.
        const effective_qos = if (inline_qos) |qos_bytes| qos_bytes else &.{};
        const local_published = if (self.local_bus) |bus| blk: {
            if (writer.security != null) break :blk false;
            if (!locked and bus.publishUnlocked(writer, payload, sn, timestamp, effective_qos)) break :blk true;
            break :blk bus.publish(writer, payload, sn, timestamp, effective_qos);
        } else false;

        self.deliverInProcessFallback(writer, payload, sn, timestamp, inline_qos orelse &.{}, local_published);
        for (matched) |reader| {
            if (reader.in_process) continue;
            const locator = reader.locator orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            if (local_published and self.localReaderIpcReady(writer, reader)) continue;
            try self.sendUserData(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, sn, inline_qos, payload, timestamp, reader.protected, write_now, true);
            if (reader.reliable) {
                self.maybeSendUserHeartbeat(dest, reader.guid.prefix, writer, reader.guid.entity, reader.protected, write_now);
            }
        }

        if (matched.len == 0 and !writer.qos.isReliable() and !self.config.tcp_only and self.config.multicast) {
            const dest = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_user,
            };
            try self.sendUserData(writer, dest, types.GuidPrefix.unknown, types.EntityId.unknown, writer.guid.entity, sn, inline_qos, payload, timestamp, false, write_now, false);
        }
        return .{ .writer_guid = writer.guid, .sequence_number = sn };
    }

    pub fn writeUserBatch(self: *Participant, writer: *LocalWriter, payloads: []const []const u8) Error!void {
        return self.writeUserBatchAt(writer, payloads, null, true);
    }

    fn writeUserBatchAt(
        self: *Participant,
        writer: *LocalWriter,
        payloads: []const []const u8,
        timestamp_override: ?types.Timestamp,
        allow_wait: bool,
    ) Error!void {
        if (payloads.len == 0) return;
        if (!writer.isEnabled()) return error.NotEnabled;
        // A publisher coherent set assigns one group sequence number per
        // sample, which a single batched inline QoS cannot express.
        if (writer.coherent_depth > 0) {
            self.mutex.lock();
            const grouped = if (writer.publisher_ref) |publisher| publisher.coherent_depth > 0 else false;
            self.mutex.unlock();
            if (grouped) {
                for (payloads) |payload| _ = try self.writeUserSampleInner(writer, payload, allow_wait, null);
                return;
            }
        }
        var incoming_bytes: usize = 0;
        for (payloads) |payload| incoming_bytes +|= payload.len;
        if (allow_wait) try self.waitForHistorySpace(writer, payloads.len, incoming_bytes);
        var matched_stack: [32]MatchedReader = undefined;
        var matched_heap: ?[]MatchedReader = null;
        defer if (matched_heap) |buf| self.gpa.free(buf);
        var first_sn: i64 = 0;
        var coherent_buf: [coherent.INLINE_QOS_LEN]u8 = undefined;
        var inline_qos: ?[]const u8 = null;

        self.mutex.lock();
        first_sn = writer.next_sn;
        writer.next_sn += @intCast(payloads.len);
        const write_now_ns = if (self.useCoarseTimestampLocked(writer)) types.monotonicCoarseNanos() else types.monotonicNanos();
        writer.last_write_ns = write_now_ns;
        self.last_user_write_ns = write_now_ns;
        writer.last_liveliness_assert_ns = write_now_ns;
        const timestamp = timestamp_override orelse writer.source_timestamp_override orelse self.sourceTimestampLocked(write_now_ns);
        if (writer.coherent_depth > 0) {
            inline_qos = coherent.encodeInlineQos(&coherent_buf, writer.coherent_first_sn);
        }
        if (writer.qos.isReliable() or writer.qos.durability.kind != .volatile_) {
            const history_now = write_now_ns;
            for (payloads, 0..) |payload, i| {
                const copy = self.historyPayloadCopy(writer, payload) catch {
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
                var qos_copy: ?[]u8 = null;
                if (inline_qos) |qos_bytes| {
                    qos_copy = self.gpa.dupe(u8, qos_bytes) catch {
                        self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                        self.mutex.unlock();
                        return error.OutOfMemory;
                    };
                }
                self.appendHistoryLocked(writer, .{
                    .sn = types.SequenceNumber.fromI64(first_sn + @as(i64, @intCast(i))),
                    .payload = copy.bytes,
                    .inline_qos = qos_copy,
                    .timestamp_ns = history_now,
                    .timestamp = timestamp,
                    .history_chunk = copy.chunk,
                }) catch |err| {
                    self.releaseHistoryPayload(writer, copy.bytes, copy.chunk);
                    if (qos_copy) |qos_bytes| self.gpa.free(qos_bytes);
                    self.mutex.unlock();
                    return err;
                };
            }
        }
        const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
        self.mutex.unlock();

        // Same-host readers can take the whole batch from shared memory. Only
        // skip their UDP copy when every sample was accepted; a short batch
        // falls back to RTPS and the reliable ACKNACK path repairs any gap.
        const local_published = if (self.local_bus) |bus| blk: {
            if (writer.security != null) break :blk false;
            const published = bus.publishBatch(
                writer,
                payloads,
                types.SequenceNumber.fromI64(first_sn),
                timestamp,
                inline_qos orelse &.{},
            );
            break :blk published == payloads.len;
        } else false;

        for (payloads, 0..) |payload, index| self.deliverInProcessFallback(writer, payload, types.SequenceNumber.fromI64(first_sn + @as(i64, @intCast(index))), timestamp, inline_qos orelse &.{}, local_published);
        for (matched) |reader| {
            if (reader.in_process) continue;
            const locator = reader.locator orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            if (local_published and self.localReaderIpcReady(writer, reader)) continue;
            try self.sendUserBatchTo(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, first_sn, inline_qos, payloads, timestamp, reader.protected);
            if (reader.reliable) {
                self.maybeSendUserHeartbeat(dest, reader.guid.prefix, writer, reader.guid.entity, reader.protected, write_now_ns);
            }
        }
        if (matched.len == 0 and !writer.qos.isReliable() and !self.config.tcp_only and self.config.multicast) {
            const dest = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_user,
            };
            try self.sendUserBatchTo(writer, dest, types.GuidPrefix.unknown, types.EntityId.unknown, writer.guid.entity, first_sn, inline_qos, payloads, timestamp, false);
        }
    }

    fn sendUserBatchTo(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        first_sn: i64,
        inline_qos: ?[]const u8,
        payloads: []const []const u8,
        timestamp: types.Timestamp,
        protect: bool,
    ) Error!void {
        for (payloads) |payload| {
            const size = if (protect and writer.security != null) sec_crypto.payloadLen(payload.len, .aes256_gcm) else payload.len;
            if (size + 24 <= self.config.max_datagram_bytes) continue;
            // IPC batching is already complete. Fragment only this reader's
            // RTPS path while preserving the batch sequence/timestamp.
            const now = types.monotonicNanos();
            for (payloads, 0..) |single, index| {
                try self.sendUserData(writer, dest, prefix, reader_id, writer_id, types.SequenceNumber.fromI64(first_sn + @as(i64, @intCast(index))), inline_qos, single, timestamp, protect, now, true);
            }
            return;
        }
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(timestamp);
        var in_message: usize = 0;
        const qos_len = if (inline_qos) |qos_bytes| qos_bytes.len else 0;
        for (payloads, 0..) |payload, i| {
            const protected_len = if (protect and writer.security != null)
                sec_crypto.payloadLen(payload.len, .aes256_gcm)
            else
                payload.len;
            // 4-byte submessage header + 20-byte fixed DATA body, padded.
            const plain_sub_len = 4 + 20 + qos_len + std.mem.alignForward(usize, protected_len, 4);
            const needed = if (protect and writer.security != null)
                sec_crypto.submessageLen(plain_sub_len, .aes256_gcm, 0)
            else
                plain_sub_len;
            if (in_message > 0 and writer.tx_buf.items.len + needed > self.config.max_datagram_bytes) {
                if (!self.shouldDropUserPacket()) try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
                builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
                if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
                try builder.addInfoTimestamp(timestamp);
                in_message = 0;
            }
            {
                const protected_payload = try self.protectedPayloadForReader(writer, types.SequenceNumber.fromI64(first_sn + @as(i64, @intCast(i))), prefix, reader_id, payload, protect);
                defer if (protected_payload.owned) |owned| self.gpa.free(owned);
                try self.appendDataSubmessage(
                    &builder,
                    writer,
                    prefix,
                    reader_id,
                    writer_id,
                    types.SequenceNumber.fromI64(first_sn + @as(i64, @intCast(i))),
                    inline_qos,
                    protected_payload.bytes,
                    false,
                    protect,
                );
            }
            in_message += 1;
        }
        if (in_message > 0 and !self.shouldDropUserPacket()) try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    fn sendUserData(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos: ?[]const u8,
        payload: []const u8,
        timestamp: types.Timestamp,
        protect: bool,
        now: i64,
        allow_piggyback: bool,
    ) Error!void {
        const protected_len = if (protect and writer.security != null)
            sec_crypto.payloadLen(payload.len, .aes256_gcm)
        else
            payload.len;
        if (protected_len + 24 > self.config.max_datagram_bytes) {
            return self.sendUserFragments(writer, dest, prefix, reader_id, writer_id, sn, inline_qos, payload, timestamp, protect, now, allow_piggyback);
        }
        const protected_payload = try self.protectedPayloadForReader(writer, sn, prefix, reader_id, payload, protect);
        defer if (protected_payload.owned) |owned| self.gpa.free(owned);
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        if (self.shouldDropUserPacket()) return;
        writer.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(timestamp);
        try self.appendDataSubmessage(
            &builder,
            writer,
            prefix,
            reader_id,
            writer_id,
            sn,
            inline_qos,
            protected_payload.bytes,
            false,
            protect,
        );
        // Piggyback a deferred ACKNACK for a writer on the same peer: the
        // response traffic already goes there, so no extra packet is needed.
        // Skipped when the caller holds the participant mutex (history
        // replay) because the scan takes it.
        if (allow_piggyback and !prefix.eql(types.GuidPrefix.unknown) and
            self.deferred_acks.load(.acquire) > 0)
        {
            _ = self.appendPiggybackAckNack(&builder, prefix, now);
        }
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    /// True when a local writer with a reliable matched reader on `prefix`
    /// has sent data recently, so the next outgoing DATA message can carry a
    /// deferred ACKNACK. Idle writers do not defer: the ACK would otherwise
    /// wait for the peer's prompt heartbeat.
    fn hasLocalWriterToPrefixLocked(self: *Participant, prefix: types.GuidPrefix, now: i64) bool {
        for (self.writers.items) |writer| {
            if (writer.last_write_ns == 0 or now - writer.last_write_ns > ACK_PIGGYBACK_WINDOW_NS) continue;
            for (writer.matched.items) |reader| {
                if (!reader.reliable or reader.protected) continue;
                if (reader.guid.prefix.eql(prefix)) return true;
            }
        }
        return false;
    }

    const PiggybackAck = struct {
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        set: types.SequenceNumberSet,
        count: i32,
        final: bool,
    };

    /// Take the deferred ACKNACK for `peer`, consuming its deferred state.
    /// Returns null when no ACK applies. The participant mutex must not be
    /// held.
    fn takePiggybackAckNack(self: *Participant, peer: types.GuidPrefix, now: i64) ?PiggybackAck {
        var ack_set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(1));
        var reader_id: types.EntityId = undefined;
        var writer_id: types.EntityId = undefined;
        var count: i32 = 0;
        var final = true;
        var found = false;
        self.mutex.lock();
        outer: for (self.readers.items) |reader| {
            if (!reader.qos.isReliable()) continue;
            // Protected readers need a protected ACKNACK submessage; keep
            // those on the separate send path.
            if (reader.security != null) continue;
            for (reader.matched.items) |matched| {
                if (!matched.reliable or matched.protected) continue;
                if (!matched.guid.prefix.eql(peer)) continue;
                const endpoint = self.remote_endpoints.getPtr(matched.guid) orelse continue;
                if (!endpoint.ack_deferred) continue;
                const rx = endpoint.rx orelse continue;
                ack_set = rx.missingSet();
                count = rx.nextCount();
                final = ack_set.num_bits == 0;
                if (final and reader.qos.disable_positive_acks) {
                    // Drop the deferred positive ACK without sending it.
                    endpoint.ack_deferred = false;
                    endpoint.pending_ack_ns = 0;
                    endpoint.last_ack_ns = now;
                    endpoint.last_nack_base = 0;
                    _ = self.deferred_acks.fetchSub(1, .monotonic);
                    continue;
                }
                reader_id = reader.guid.entity;
                writer_id = matched.guid.entity;
                endpoint.ack_deferred = false;
                // Keep the pending fallback deadline: `sendDueAcks` compares
                // it with `last_ack_ns` and pushes it forward instead of
                // sending a duplicate ACK.
                endpoint.last_ack_ns = now;
                endpoint.last_nack_base = if (final) 0 else ack_set.base.toI64();
                _ = self.deferred_acks.fetchSub(1, .monotonic);
                found = true;
                break :outer;
            }
        }
        self.mutex.unlock();
        if (!found) return null;
        return .{
            .reader_id = reader_id,
            .writer_id = writer_id,
            .set = ack_set,
            .count = count,
            .final = final,
        };
    }

    /// Append a deferred ACKNACK to an outgoing user DATA message. Returns
    /// true when a submessage was added. The participant mutex must not be
    /// held.
    fn appendPiggybackAckNack(self: *Participant, builder: *wire.Builder, peer: types.GuidPrefix, now: i64) bool {
        if (datagram_feedback.active(self)) return false;
        const ack = self.takePiggybackAckNack(peer, now) orelse return false;
        builder.addAckNack(ack.reader_id, ack.writer_id, &ack.set, ack.count, ack.final) catch return false;
        return true;
    }

    /// Build a deferred ACKNACK into `buf` for a scatter/gather datagram whose
    /// payload is not copied into the header buffer. Returns true when the
    /// buffer holds a submessage.
    fn buildPiggybackAckNack(self: *Participant, buf: *std.ArrayList(u8), peer: types.GuidPrefix, now: i64) bool {
        if (datagram_feedback.active(self)) return false;
        const ack = self.takePiggybackAckNack(peer, now) orelse return false;
        buf.clearRetainingCapacity();
        var builder = wire.Builder.initSubmessages(self.gpa, buf, .little) catch return false;
        builder.addAckNack(ack.reader_id, ack.writer_id, &ack.set, ack.count, ack.final) catch return false;
        return true;
    }

    fn sendUserDataFrag(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        fragment_start: u32,
        fragment_size: u16,
        sample_size: u32,
        inline_qos: ?[]const u8,
        payload: []const u8,
        timestamp: types.Timestamp,
        protect: bool,
        heartbeat_frag: u32,
    ) Error!void {
        const range: ?HeartbeatRange = if (heartbeat_frag > 0) blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk HeartbeatRange.fromWriter(writer, types.Guid.init(prefix, reader_id));
        } else null;
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        if (self.shouldDropUserPacket()) return;
        writer.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(timestamp);
        try self.appendDataFragSubmessage(
            &builder,
            writer,
            prefix,
            reader_id,
            writer_id,
            sn,
            fragment_start,
            1,
            fragment_size,
            sample_size,
            inline_qos,
            payload,
            protect,
        );
        if (heartbeat_frag > 0) {
            const data_len = writer.tx_buf.items.len;
            try self.appendHeartbeatFragSubmessage(&builder, writer, prefix, reader_id, writer_id, sn, heartbeat_frag, protect);
            // Older partial samples need an ordinary HEARTBEAT to prompt
            // the next missing sample after this repair completes. Some
            // readers only react to HEARTBEAT_FRAG for the newest sequence.
            try range.?.append(self, &builder, writer, prefix, reader_id, false, protect, appendHeartbeatSubmessage);
            if (writer.tx_buf.items.len > self.config.max_datagram_bytes) {
                // Keep the configured datagram budget when protection or a
                // large fragment leaves no room for the repair heartbeat.
                writer.tx_buf.items.len = data_len;
                try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
                if (self.shouldDropUserPacket()) return;
                builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
                if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
                try self.appendHeartbeatFragSubmessage(&builder, writer, prefix, reader_id, writer_id, sn, heartbeat_frag, protect);
                try range.?.append(self, &builder, writer, prefix, reader_id, false, protect, appendHeartbeatSubmessage);
            }
        }
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    fn sendUserHeartbeatFrag(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        last_fragment_num: u32,
        protect: bool,
    ) Error!void {
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        if (self.shouldDropUserPacket()) return;
        writer.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try self.appendHeartbeatFragSubmessage(
            &builder,
            writer,
            prefix,
            reader_id,
            writer_id,
            sn,
            last_fragment_num,
            protect,
        );
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    fn sendUserFragments(
        self: *Participant,
        writer: *LocalWriter,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos: ?[]const u8,
        payload: []const u8,
        timestamp: types.Timestamp,
        protect: bool,
        now: i64,
        allow_piggyback: bool,
    ) Error!void {
        const fragment_size = self.config.fragment_size;
        if (fragment_size == 0 or payload.len > self.config.max_sample_size) return error.Overflow;
        // Payload protection applies to the whole serialized sample before
        // fragmentation; the receiver reassembles and then decrypts.
        const protected_payload = try self.protectedPayloadForReader(writer, sn, prefix, reader_id, payload, protect);
        defer if (protected_payload.owned) |owned| self.gpa.free(owned);
        const bytes = protected_payload.bytes;
        const total: u32 = @intCast((bytes.len + fragment_size - 1) / fragment_size);
        if (!protect or writer.security == null) {
            // Pack several fragments into each DATA_FRAG submessage and one
            // submessage per datagram. A 100 KiB sample at the default 1 KiB
            // fragment size used to cost 100 datagrams, 100 syscalls and 100
            // receiver mutex acquisitions; grouping them keeps the fragment
            // size (loss granularity) but sends four datagrams instead.
            const qos_len = if (inline_qos) |qos_bytes| qos_bytes.len else 0;
            // INFO_DST (16) + INFO_TS (12) + DATA_FRAG header/body (36) + QoS.
            const message_overhead = 16 + 12 + 36 + qos_len;
            const budget = if (self.config.max_datagram_bytes > message_overhead)
                self.config.max_datagram_bytes - message_overhead
            else
                fragment_size;
            const max_frags: u32 = @intCast(@max(@as(usize, 1), budget / fragment_size));
            // Unprotected UDP can send the fragment payload straight from the
            // caller's buffer. Secured participants and TCP keep the copied
            // path so whole-message protection and stream framing stay
            // unchanged.
            const can_scatter = !protect and dest.kind != .tcp and self.rtps_key == null;
            var i: u32 = 0;
            while (i < total) {
                const count: u32 = @min(max_frags, total - i);
                const offset: usize = @as(usize, i) * fragment_size;
                const len = @min(@as(usize, count) * fragment_size, bytes.len - offset);
                writer.send_lock.lock();
                defer writer.send_lock.unlock();
                if (self.shouldDropUserPacket()) {
                    i += count;
                    continue;
                }
                const fragment = bytes[offset .. offset + len];
                const last = i + count >= total;
                writer.tx_buf.clearRetainingCapacity();
                var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
                if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
                try builder.addInfoTimestamp(timestamp);
                if (can_scatter) {
                    const layout = try builder.addDataFragHeader(
                        reader_id,
                        writer_id,
                        sn,
                        i + 1,
                        @intCast(count),
                        fragment_size,
                        @intCast(bytes.len),
                        inline_qos,
                        fragment.len,
                    );
                    var iovecs: [4]std.posix.iovec_const = undefined;
                    iovecs[0] = .{ .base = writer.tx_buf.items.ptr, .len = writer.tx_buf.items.len };
                    iovecs[1] = .{ .base = fragment.ptr, .len = fragment.len };
                    var iov_count: usize = 2;
                    const padding = [_]u8{ 0, 0, 0 };
                    if (layout.padding != 0) {
                        iovecs[iov_count] = .{ .base = padding[0..].ptr, .len = layout.padding };
                        iov_count += 1;
                    }
                    // The ACK follows the payload, so it must be built into
                    // its own buffer rather than appended to the header.
                    if (allow_piggyback and last and
                        !prefix.eql(types.GuidPrefix.unknown) and
                        self.deferred_acks.load(.acquire) > 0 and
                        writer.tx_buf.items.len + fragment.len + layout.padding + 64 <= self.config.max_datagram_bytes and
                        self.buildPiggybackAckNack(&writer.piggyback_buf, prefix, now))
                    {
                        iovecs[iov_count] = .{ .base = writer.piggyback_buf.items.ptr, .len = writer.piggyback_buf.items.len };
                        iov_count += 1;
                    }
                    try self.userSocketFor(dest).*.sendToVec(dest, iovecs[0..iov_count]);
                } else {
                    try builder.addDataFrag(
                        reader_id,
                        writer_id,
                        sn,
                        i + 1,
                        @intCast(count),
                        fragment_size,
                        @intCast(bytes.len),
                        inline_qos,
                        fragment,
                    );
                    // Piggyback a deferred ACKNACK on the final fragment
                    // datagram, mirroring the unfragmented path. A KEEP_LAST
                    // writer with a one-sample history otherwise blocks until
                    // the 1 ms positive-ACK deadline on every round trip.
                    if (allow_piggyback and last and
                        !prefix.eql(types.GuidPrefix.unknown) and
                        self.deferred_acks.load(.acquire) > 0 and
                        builder.buf.items.len + 64 <= self.config.max_datagram_bytes)
                    {
                        _ = self.appendPiggybackAckNack(&builder, prefix, now);
                    }
                    try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
                }
                i += count;
            }
        } else {
            // Protected fragments carry their own SEC_BODY wrapper, so keep
            // the per-fragment send path.
            var i: u32 = 0;
            while (i < total) : (i += 1) {
                const offset: usize = @as(usize, i) * fragment_size;
                const len = @min(@as(usize, fragment_size), bytes.len - offset);
                try self.sendUserDataFrag(
                    writer,
                    dest,
                    prefix,
                    reader_id,
                    writer_id,
                    sn,
                    i + 1,
                    fragment_size,
                    @intCast(bytes.len),
                    inline_qos,
                    bytes[offset .. offset + len],
                    timestamp,
                    protect,
                    0,
                );
            }
        }
        // Best-effort samples cannot be repaired, so HEARTBEAT_FRAG would only
        // cost a datagram and a receiver fragment-map lookup per sample.
        if (writer.qos.isReliable()) {
            try self.sendUserHeartbeatFrag(writer, dest, prefix, reader_id, writer_id, sn, total, protect);
        }
    }

    pub fn assertWriterLiveliness(self: *Participant, writer: *LocalWriter) Error!void {
        if (!writer.isEnabled()) return error.NotEnabled;
        self.sendWriterHeartbeat(writer, true);
    }

    /// DDS `DomainParticipant.assert_liveliness`: assert the liveliness of
    /// the participant's automatic and manual-by-participant writers. Any
    /// participant traffic asserts automatic liveliness; the manual
    /// ParticipantMessage covers manual-by-participant writers.
    pub fn assertLiveliness(self: *Participant) Error!void {
        self.sendPmdToAll(.manual_liveliness);
    }

    fn writerAcksComplete(writer: *const LocalWriter, target: i64) bool {
        for (writer.matched.items) |reader| {
            if (!reader.reliable) continue;
            if (reader.disable_positive_acks) continue;
            if (reader.acked_through < target) return false;
        }
        return true;
    }

    pub fn waitForWriterAcks(self: *Participant, writer: *LocalWriter, timeout_ms: i32) Error!bool {
        self.mutex.lock();
        const target = writer.next_sn - 1;
        if (writerAcksComplete(writer, target)) {
            self.mutex.unlock();
            return true;
        }
        writer.ack_waiters += 1;
        self.mutex.unlock();
        defer {
            self.mutex.lock();
            if (writer.ack_waiters > 0) writer.ack_waiters -= 1;
            self.mutex.unlock();
        }

        const infinite = timeout_ms < 0;
        const deadline = if (infinite)
            std.math.maxInt(i64)
        else
            types.monotonicNanos() +| @as(i64, timeout_ms) * std.time.ns_per_ms;
        // Readers rate-limit positive ACKs and only evaluate them when DATA or
        // a heartbeat arrives. A writer that stops writing after the sample
        // being waited on would otherwise leave the final ACK to the 100 ms
        // periodic heartbeat; prompt the readers every configured positive-ACK
        // interval for a short window, then fall back to the periodic cadence.
        const prompt_until = types.monotonicNanos() +| 100 * std.time.ns_per_ms;
        var next_hb_ns = types.monotonicNanos();
        while (true) {
            self.mutex.lock();
            const done = writerAcksComplete(writer, target);
            self.mutex.unlock();
            if (done) return true;
            const now = types.monotonicNanos();
            if (!infinite and now >= deadline) return false;
            if (now >= next_hb_ns) {
                self.sendWriterHeartbeat(writer, false);
                next_hb_ns = now + (if (now < prompt_until) self.ack_interval_ns else 100 * std.time.ns_per_ms);
            }
            if (writer.space_fd < 0) {
                _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
                continue;
            }
            // Drain stale signals and re-check before blocking.
            var counter: u64 = 0;
            _ = std.posix.read(writer.space_fd, std.mem.asBytes(&counter)) catch {};
            self.mutex.lock();
            const done_now = writerAcksComplete(writer, target);
            self.mutex.unlock();
            if (done_now) return true;
            const until_hb_ms: i32 = @intCast(@max(1, @divTrunc(next_hb_ns - types.monotonicNanos(), std.time.ns_per_ms) + 1));
            const wait_ms: i32 = if (infinite)
                @min(1000, until_hb_ms)
            else blk: {
                const remaining = deadline - types.monotonicNanos();
                if (remaining <= 0) return false;
                break :blk @min(@as(i32, @intCast(@max(1, @divTrunc(remaining, std.time.ns_per_ms)))), until_hb_ms);
            };
            var fds = [_]posix.pollfd{.{ .fd = writer.space_fd, .events = posix.POLL.IN, .revents = 0 }};
            _ = posix.poll(&fds, wait_ms) catch return false;
        }
    }

    fn scheduleReaderAckLocked(self: *Participant, endpoint: *EndpointRecord, due: i64) void {
        const previous = endpoint.pending_ack_ns;
        endpoint.pending_ack_ns = due;
        self.application_poll.deadlineChanged(previous, due);
    }

    /// Earliest positive ACK or fragment retry deadline, or zero.
    fn nextControlDueNs(self: *Participant) i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var earliest: i64 = self.repair_queue.next_ns;
        var it = self.remote_endpoints.valueIterator();
        while (it.next()) |endpoint| {
            for ([_]i64{ endpoint.pending_ack_ns, endpoint.whole_feedback.due_ns }) |due| {
                if (due != 0 and (earliest == 0 or due < earliest)) earliest = due;
            }
        }
        var fragments = self.fragments.valueIterator();
        while (fragments.next()) |assembly| {
            const due = assembly.feedback.due_ns;
            if (due != 0 and (earliest == 0 or due < earliest)) earliest = due;
        }
        return earliest;
    }

    /// Send the positive ACKNACKs whose rate-limit deadline has passed.
    fn sendDueAcks(self: *Participant, now: i64) void {
        var stack: [8]types.Guid = undefined;
        var heap: ?[]types.Guid = null;
        defer if (heap) |buf| self.gpa.free(buf);
        var count: usize = 0;
        self.mutex.lock();
        var it = self.remote_endpoints.iterator();
        while (it.next()) |entry| {
            const endpoint = entry.value_ptr;
            const positive_due = endpoint.pending_ack_ns != 0 and endpoint.pending_ack_ns <= now;
            const negative_due = endpoint.whole_feedback.poll(now);
            if (!positive_due and !negative_due) continue;
            if (positive_due) {
                const next_ack = endpoint.last_ack_ns + self.ack_interval_ns;
                if (now < next_ack) {
                    // A piggybacked ACK covered this deadline. Keep the
                    // rate-limit clock instead of sending a duplicate.
                    endpoint.pending_ack_ns = next_ack;
                    if (!negative_due) continue;
                } else {
                    endpoint.pending_ack_ns = 0;
                }
            }
            if (endpoint.kind != .writer) continue;
            if (count < stack.len) {
                stack[count] = entry.key_ptr.*;
                count += 1;
            } else if (heap == null) {
                const buf = self.gpa.alloc(types.Guid, stack.len * 2) catch continue;
                @memcpy(buf[0..stack.len], stack[0..]);
                heap = buf;
                buf[stack.len] = entry.key_ptr.*;
                count += 1;
            } else if (count < heap.?.len) {
                heap.?[count] = entry.key_ptr.*;
                count += 1;
            } else {
                const grown = self.gpa.realloc(heap.?, heap.?.len * 2) catch continue;
                heap = grown;
                grown[count] = entry.key_ptr.*;
                count += 1;
            }
        }
        self.mutex.unlock();
        const guids: []const types.Guid = if (heap) |buf| buf[0..count] else stack[0..count];
        for (guids) |guid| self.sendPendingAck(guid);
    }

    fn sendPendingAck(self: *Participant, writer_guid: types.Guid) void {
        var readers_stack: [8]*LocalReader = undefined;
        var readers_heap: ?[]*LocalReader = null;
        defer if (readers_heap) |buf| self.gpa.free(buf);
        var reader_count: usize = 0;
        var ack_set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(1));
        var ack_count: i32 = 0;
        var ack_final = true;
        var writer_protected = false;
        var dest: transport.Address = undefined;
        var has_dest = false;
        self.mutex.lock();
        if (self.delivery_cache_dirty) self.rebuildDeliveryCacheLocked();
        const endpoint = self.remote_endpoints.getPtr(writer_guid) orelse {
            self.mutex.unlock();
            return;
        };
        if (endpoint.kind != .writer) {
            self.mutex.unlock();
            return;
        }
        const rx = endpoint.rx orelse {
            self.mutex.unlock();
            return;
        };
        ack_set = rx.missingSet();
        ack_count = rx.nextCount();
        ack_final = ack_set.num_bits == 0;
        if (ack_final) endpoint.whole_feedback.clear();
        writer_protected = endpoint.has_security_info and endpoint.security_info.hasProtection();
        if (self.locatorForEndpointLocked(endpoint)) |locator| {
            if (self.addressForLocator(locator)) |address| {
                dest = address;
                has_dest = true;
            }
        }
        if (has_dest) {
            for (endpoint.delivery_readers) |reader| {
                if (!reader.qos.isReliable()) continue;
                if (ack_final and reader.qos.disable_positive_acks) continue;
                if (writer_protected and reader.security == null) continue;
                if (reader_count < readers_stack.len) {
                    readers_stack[reader_count] = reader;
                    reader_count += 1;
                } else if (readers_heap == null) {
                    const buf = self.gpa.alloc(*LocalReader, readers_stack.len * 2) catch break;
                    @memcpy(buf[0..readers_stack.len], readers_stack[0..]);
                    readers_heap = buf;
                    buf[readers_stack.len] = reader;
                    reader_count += 1;
                } else if (reader_count < readers_heap.?.len) {
                    readers_heap.?[reader_count] = reader;
                    reader_count += 1;
                } else {
                    const grown = self.gpa.realloc(readers_heap.?, readers_heap.?.len * 2) catch break;
                    readers_heap = grown;
                    grown[reader_count] = reader;
                    reader_count += 1;
                }
            }
        }
        if (reader_count > 0) {
            endpoint.last_ack_ns = types.monotonicNanos();
            endpoint.last_nack_base = if (ack_final) 0 else ack_set.base.toI64();
            if (endpoint.ack_deferred) _ = self.deferred_acks.fetchSub(1, .monotonic);
            endpoint.ack_deferred = false;
        }
        self.mutex.unlock();
        if (reader_count == 0) return;
        const readers: []*LocalReader = if (readers_heap) |buf| buf[0..reader_count] else readers_stack[0..reader_count];
        for (readers) |reader| {
            const ack_key = if (writer_protected)
                (if (reader.security) |*state| state.material else null)
            else
                null;
            self.sendAckNackWithKey(
                self.userSocketFor(dest).*,
                dest,
                writer_guid.prefix,
                reader.guid.entity,
                writer_guid.entity,
                &ack_set,
                ack_count,
                ack_final,
                ack_key,
                true,
            ) catch {};
        }
    }

    /// Send a HEARTBEAT covering the writer's history to every matched reader.
    fn sendWriterHeartbeat(self: *Participant, writer: *LocalWriter, liveliness: bool) void {
        var matched_stack: [32]MatchedReader = undefined;
        var matched_heap: ?[]MatchedReader = null;
        defer if (matched_heap) |buf| self.gpa.free(buf);
        var range: HeartbeatRange = undefined;
        self.mutex.lock();
        if (liveliness) writer.last_liveliness_assert_ns = types.monotonicNanos();
        range = HeartbeatRange.fromWriter(writer, null);
        const matched = self.snapshotMatchedReaders(writer, &matched_stack, &matched_heap);
        self.mutex.unlock();

        for (matched) |reader| {
            const locator = reader.locator orelse continue;
            const dest = self.addressForLocator(locator) orelse continue;
            if (self.config.debug_packets) std.debug.print(
                "user hb writer={x:0>8} first={d} last={d} dest={f}\n",
                .{ writer.guid.entity.toU32(), range.first.toI64(), range.last.toI64(), dest },
            );
            self.sendUserHeartbeatRange(dest, reader.guid.prefix, writer, reader.guid.entity, range.first, range.last, reader.initial_heartbeat_sn, liveliness, reader.protected) catch {};
        }
    }

    /// Send a heartbeat at most once per WRITE_HEARTBEAT_INTERVAL_NS. Used by
    /// the data write paths so a batch of samples does not cost one heartbeat
    /// per datagram; retransmission and periodic heartbeats bypass this.
    fn maybeSendUserHeartbeat(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        writer: *LocalWriter,
        reader_id: types.EntityId,
        protect: bool,
        now: i64,
    ) void {
        self.mutex.lock();
        var min_acked: i64 = writer.next_sn - 1;
        for (writer.matched.items) |reader| {
            if (!reader.reliable) continue;
            if (reader.acked_through < min_acked) min_acked = reader.acked_through;
        }
        // Prompt only when ACK progress stalled for a full interval; steady
        // progress already proves the reader is keeping up.
        const progressed = min_acked > writer.last_heartbeat_acked;
        const due = !progressed and now - writer.last_heartbeat_ns >= WRITE_HEARTBEAT_INTERVAL_NS;
        if (due) writer.last_heartbeat_ns = now;
        writer.last_heartbeat_acked = min_acked;
        self.mutex.unlock();
        if (due) self.sendUserHeartbeat(dest, prefix, writer, reader_id, protect) catch {};
    }

    fn sendUserHeartbeat(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        writer: *LocalWriter,
        reader_id: types.EntityId,
        protect: bool,
    ) Error!void {
        self.mutex.lock();
        const range = HeartbeatRange.fromWriter(writer, types.Guid.init(prefix, reader_id));
        self.mutex.unlock();
        try self.sendUserHeartbeatRange(dest, prefix, writer, reader_id, range.first, range.last, range.initial_sn, false, protect);
    }

    /// Send a HEARTBEAT with an already computed sequence range. Used by
    /// callers that hold `self.mutex` (the lock is not reentrant).
    fn sendUserHeartbeatRange(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        writer: *LocalWriter,
        reader_id: types.EntityId,
        first: types.SequenceNumber,
        last: types.SequenceNumber,
        initial_sn: i64,
        liveliness: bool,
        protect: bool,
    ) Error!void {
        writer.send_lock.lock();
        defer writer.send_lock.unlock();
        if (self.shouldDropUserPacket()) return;
        writer.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &writer.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        const range: HeartbeatRange = .{ .first = first, .last = last, .initial_sn = initial_sn };
        try range.append(self, &builder, writer, prefix, reader_id, liveliness, protect, appendHeartbeatSubmessage);
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, writer.tx_buf.items, true);
    }

    /// Decrypt a payload from a remote writer when its payload key material
    /// is installed. Returns the original payload for unprotected writers, a
    /// newly allocated plaintext buffer when decryption succeeds (`owned`
    /// receives it), or null when the payload must be dropped.
    fn decryptUserPayload(
        self: *Participant,
        writer_guid: types.Guid,
        payload: []const u8,
        owned: *?[]u8,
    ) ?[]const u8 {
        // Fast path for the common unsecured participant: the key map is
        // only populated by the security plugin.
        if (self.security == null) return payload;
        self.mutex.lock();
        const keys = self.remote_writer_keys.get(writer_guid);
        const endpoint = self.remote_endpoints.get(writer_guid);
        // A writer that advertises payload encryption never sends plaintext.
        // Without the key material the bytes are ciphertext, so delivering
        // them as a sample would corrupt application data; drop instead and
        // let reliable repair deliver it once the tokens arrive.
        const encrypted = if (endpoint) |record|
            record.has_security_info and record.security_info.payloadEncrypted()
        else
            false;
        self.mutex.unlock();
        const key_set = keys orelse return if (encrypted) null else payload;
        const material = key_set.payload orelse return if (encrypted) null else payload;
        const plain = security_endpoint.decodePayloadWithKeyMaterial(self.gpa, &material, payload) catch
            return null;
        owned.* = plain;
        return plain;
    }

    fn handleUserData(self: *Participant, view: wire.DataView, src: transport.Address, prefix: types.GuidPrefix, timestamp: types.Timestamp, rx_now: i64) void {
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        var owned: ?[]u8 = null;
        defer if (owned) |buf| self.gpa.free(buf);
        const payload = self.decryptUserPayload(writer_guid, view.payload, &owned) orelse return;
        const parsed = parseInlineQos(view.inline_qos, view.endian);
        _ = self.deliverUserPayload(writer_guid, view.sn, payload, src, prefix, parsed.status_info, parsed.key_hash, view.hasKey(), timestamp, rx_now, parsed.coherent_set_first, parsed.coherent_group_set, parsed.coherent_group_sn, parsed.related_identity, parsed.content_filter_info, null);
    }

    /// Plain user DATA on an unsecured participant. The caller's batch holds
    /// the participant mutex across consecutive samples from one writer, so
    /// the receive path pays one lock handoff per datagram instead of one per
    /// sample.
    fn handleUserDataBatched(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        prefix: types.GuidPrefix,
        timestamp: types.Timestamp,
        rx_now: i64,
        batch: *DeliveryBatch,
    ) void {
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        if (batch.locked) {
            if (batch.writer_guid) |current| {
                if (!current.eql(writer_guid)) batch.flush(self);
            }
        }
        if (!batch.locked) {
            self.mutex.lock();
            batch.locked = true;
        }
        batch.writer_guid = writer_guid;
        const parsed = parseInlineQos(view.inline_qos, view.endian);
        const result = self.deliverUserPayloadLocked(writer_guid, view.sn, view.payload, src, prefix, parsed.status_info, parsed.key_hash, view.hasKey(), timestamp, rx_now, parsed.coherent_set_first, parsed.coherent_group_set, parsed.coherent_group_sn, parsed.related_identity, parsed.content_filter_info, null);
        batch.merge(result);
    }

    const DeliveryResult = struct {
        queued_count: usize = 0,
        endpoint: ?*EndpointRecord = null,
        matches: []*LocalReader = &.{},
        writer_guid: types.Guid = .{},
        prefix: types.GuidPrefix = types.GuidPrefix.unknown,
        src: ?transport.Address = null,
        should_ack: bool = false,
        ack_set: types.SequenceNumberSet = .{},
        ack_count: i32 = 0,
        ack_final: bool = true,
        consumed_owned: bool = false,
    };

    /// Batched delivery state for one datagram. A run of DATA submessages
    /// from the same writer holds the participant mutex once, then performs
    /// the reader notifications and ACK transmissions after unlocking.
    /// Per-sample lock/unlock ping-pong dominated the receive path at high
    /// sample rates.
    const DeliveryBatch = struct {
        locked: bool = false,
        writer_guid: ?types.Guid = null,
        result: DeliveryResult = .{},

        fn flush(self: *DeliveryBatch, participant: *Participant) void {
            if (!self.locked) return;
            participant.mutex.unlock();
            self.locked = false;
            if (self.result.endpoint != null) participant.finishDelivery(self.result);
            self.result = .{};
            self.writer_guid = null;
        }

        fn merge(self: *DeliveryBatch, result: DeliveryResult) void {
            if (result.endpoint == null) return;
            if (self.result.endpoint) |current| {
                std.debug.assert(current == result.endpoint.?);
                self.result.should_ack = self.result.should_ack or result.should_ack;
                self.result.ack_set = result.ack_set;
                self.result.ack_count = result.ack_count;
                self.result.ack_final = result.ack_final;
                self.result.matches = result.matches;
                self.result.consumed_owned = self.result.consumed_owned or result.consumed_owned;
                return;
            }
            self.result = result;
        }
    };

    fn deliverUserPayload(
        self: *Participant,
        writer_guid: types.Guid,
        sn: types.SequenceNumber,
        payload: []const u8,
        src: transport.Address,
        prefix: types.GuidPrefix,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        coherent_set_first: ?i64,
        coherent_group_set: ?i64,
        coherent_group_sn: ?i64,
        related_identity: ?types.SampleIdentity,
        content_filter_info: ?content_filter.FilterInfoView,
        owned_payload: ?[]u8,
    ) bool {
        self.mutex.lock();
        const result = self.deliverUserPayloadLocked(writer_guid, sn, payload, src, prefix, status_info, key_hash, has_key, timestamp, rx_now, coherent_set_first, coherent_group_set, coherent_group_sn, related_identity, content_filter_info, owned_payload);
        self.mutex.unlock();
        self.finishDelivery(result);
        return result.consumed_owned;
    }

    /// Deliver one sample with the participant mutex held. Returns the work
    /// that must run after unlocking: reader notifications and ACK packets.
    fn deliverUserPayloadLocked(
        self: *Participant,
        writer_guid: types.Guid,
        sn: types.SequenceNumber,
        payload: []const u8,
        src: transport.Address,
        prefix: types.GuidPrefix,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        coherent_set_first: ?i64,
        coherent_group_set: ?i64,
        coherent_group_sn: ?i64,
        related_identity: ?types.SampleIdentity,
        content_filter_info: ?content_filter.FilterInfoView,
        owned_payload: ?[]u8,
    ) DeliveryResult {
        return self.deliverUserPayloadOwnedLocked(writer_guid, sn, payload, src, prefix, status_info, key_hash, has_key, timestamp, rx_now, coherent_set_first, coherent_group_set, coherent_group_sn, related_identity, content_filter_info, owned_payload, null);
    }

    fn deliverUserPayloadOwnedLocked(
        self: *Participant,
        writer_guid: types.Guid,
        sn: types.SequenceNumber,
        payload: []const u8,
        src: transport.Address,
        prefix: types.GuidPrefix,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        coherent_set_first: ?i64,
        coherent_group_set: ?i64,
        coherent_group_sn: ?i64,
        related_identity: ?types.SampleIdentity,
        content_filter_info: ?content_filter.FilterInfoView,
        owned_payload: ?[]u8,
        shared_payload: ?*acceptance_mod.SharedPayload,
    ) DeliveryResult {
        if ((self.ignored_endpoints.count() != 0 and self.ignored_endpoints.contains(writer_guid)) or
            (self.ignored_prefixes.count() != 0 and self.ignored_prefixes.contains(prefix)))
        {
            return .{};
        }
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return .{};
        if (endpoint.kind != .writer) return .{};
        if (self.delivery_cache_dirty) self.rebuildDeliveryCacheLocked();
        // The match set is maintained on endpoint/reader topology changes;
        // scanning readers and comparing topic/type/QoS per sample dominated
        // the receive path.
        const matches: []*LocalReader = endpoint.delivery_readers;
        const reliable_count = endpoint.delivery_reliable;

        const sn_value = sn.toI64();
        // Best-effort peers cannot repair loss and UDP does not duplicate
        // loopback traffic, so the receive window is only needed for reliable
        // writers. Allocate it on the first sample instead of reserving
        // 8 KiB for every discovered endpoint.
        var is_duplicate = false;
        if (endpoint.reliability == .reliable) {
            const rx = endpoint.ensureRx(self.gpa) catch return .{};
            is_duplicate = !rx.note(sn_value);
        } else if (self.local_bus != null) {
            // Local-bus copies can overlap with a UDP fallback copy; a
            // monotonic best-effort check rejects the duplicate without the
            // reliable window's bitmap work.
            const rx = endpoint.ensureRx(self.gpa) catch return .{};
            is_duplicate = !rx.noteBestEffort(sn_value);
        }
        const is_ecs = coherent_set_first != null and coherent_set_first.? == coherent.SEQUENCENUMBER_UNKNOWN;
        const is_member = coherent_set_first != null and !is_ecs;
        var remaining_owned = owned_payload;
        var queued_count: usize = 0;
        if (!is_duplicate) {
            for (matches) |reader| {
                if (endpoint.in_process) {
                    var before_join = false;
                    for (reader.matched.items) |matched| {
                        if (matched.guid.eql(writer_guid) and sn_value < matched.first_sn) {
                            before_join = true;
                            break;
                        }
                    }
                    if (before_join) continue;
                }
                const queued_before = reader.enqueued_total;
                defer queued_count += @intCast(reader.enqueued_total -% queued_before);
                if (is_ecs) {
                    // End-of-coherent-set marker: release the set, queue nothing.
                    if (reader.qos.presentation.coherent_access) {
                        reader.coherent.endSet(writer_guid, sn_value, coherent_group_set);
                        if (coherent_group_set) |group_set| {
                            if (reader.subscriber_ref) |subscriber| {
                                if (subscriber.qos.presentation.access_scope != .instance) {
                                    const topic = if (subscriber.qos.presentation.access_scope == .topic) reader.topic_name else null;
                                    subscriber.noteGroupEndLocked(writer_guid.prefix, group_set, writer_guid, sn_value, topic, rx_now);
                                    subscriber.releaseReadyGroupsLocked(self, rx_now, false);
                                    continue;
                                }
                            }
                        }
                        self.releaseCoherentLocked(reader, writer_guid, rx_now, false);
                    }
                    continue;
                }
                if (is_member and reader.qos.presentation.coherent_access) {
                    self.holdCoherentLocked(reader, writer_guid, coherent_set_first.?, sn_value, payload, status_info, key_hash, has_key, timestamp, rx_now, coherent_group_set, coherent_group_sn, related_identity);
                    continue;
                }
                if (reader.qos.presentation.coherent_access) {
                    // Any sample outside a set terminates the writer's open
                    // set before the sample itself becomes available.
                    const previous_group = if (reader.coherent.openSet(writer_guid)) |open| open.group_set else null;
                    reader.coherent.endSet(writer_guid, sn_value, null);
                    var group_handled = false;
                    if (previous_group) |group_set| {
                        if (reader.subscriber_ref) |subscriber| {
                            if (subscriber.qos.presentation.access_scope != .instance) {
                                const topic = if (subscriber.qos.presentation.access_scope == .topic) reader.topic_name else null;
                                subscriber.noteGroupEndLocked(writer_guid.prefix, group_set, writer_guid, sn_value, topic, rx_now);
                                subscriber.releaseReadyGroupsLocked(self, rx_now, false);
                                group_handled = true;
                            }
                        }
                    }
                    if (!group_handled) self.releaseCoherentLocked(reader, writer_guid, rx_now, false);
                }
                const consumed = if (shared_payload != null and !reader.qos.presentation.ordered_access)
                    acceptance_mod.accept(self, reader, endpoint, .{
                        .writer_guid = writer_guid,
                        .sn = sn,
                        .payload = payload,
                        .status_info = status_info,
                        .key_hash = key_hash,
                        .has_key = has_key,
                        .timestamp = timestamp,
                        .rx_now = rx_now,
                        .related_identity = related_identity,
                        .content_filter_info = content_filter_info,
                        .owned_payload = remaining_owned,
                        .shared = shared_payload,
                    }, AcceptanceOps)
                else
                    self.acceptSampleLocked(reader, endpoint, writer_guid, sn, payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, content_filter_info, remaining_owned);
                if (consumed) remaining_owned = null;
            }
        }
        var ack_set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(1));
        var ack_count: i32 = 0;
        var ack_final = true;
        var should_ack = false;
        if (reliable_count > 0 and !endpoint.in_process) {
            // `advance()` leaves `base` on the first unreceived sequence
            // number, so an empty missing set is exactly `base > highest`.
            // Building the ACK bitmap for every received sample was a
            // dominant reliable receive cost; it is only needed when feedback
            // is emitted now.
            const rx = endpoint.rx;
            const nack_base: i64 = if (rx) |state| state.base else 1;
            ack_final = if (rx) |state| state.highest < state.base else true;
            // A final ACK is only useful to readers that did not disable
            // positive acknowledgments.
            var wants_positive_ack = false;
            if (ack_final) {
                for (matches) |reader| {
                    if (reader.qos.isReliable() and !reader.qos.disable_positive_acks) {
                        wants_positive_ack = true;
                        break;
                    }
                }
            }
            // The datagram arrival time is the same clock the caller already
            // captured; re-reading it per reliable sample was redundant.
            const ack_now = rx_now;
            const interval = if (ack_final) self.ack_interval_ns else NACK_INTERVAL_NS;
            should_ack = (wants_positive_ack or !ack_final) and
                ack_now - endpoint.last_ack_ns >= interval;
            // A new gap base is reported immediately: once a burst ends no
            // more DATA arrives to trigger the rate-limited NACK, so waiting
            // would leave recovery to the next heartbeat.
            if (!ack_final and nack_base != endpoint.last_nack_base) should_ack = true;
            if (should_ack) {
                endpoint.last_nack_base = if (ack_final) 0 else nack_base;
                // When this participant also writes to the peer, the next
                // outgoing DATA message can carry the ACKNACK instead of a
                // separate packet. The writer's prompt heartbeat provides the
                // fallback if no DATA follows; the pending deadline flushes it
                // from the event loop if neither happens.
                if (self.hasLocalWriterToPrefixLocked(writer_guid.prefix, ack_now) and !datagram_feedback.active(self)) {
                    if (!endpoint.ack_deferred) _ = self.deferred_acks.fetchAdd(1, .monotonic);
                    endpoint.ack_deferred = true;
                    self.scheduleReaderAckLocked(endpoint, ack_now + self.ack_interval_ns);
                    should_ack = false;
                } else {
                    endpoint.last_ack_ns = ack_now;
                    endpoint.pending_ack_ns = 0;
                    if (rx) |state| {
                        ack_set = state.missingSet();
                        ack_count = state.nextCount();
                    }
                }
            } else if (ack_final and wants_positive_ack and !endpoint.ack_deferred and
                self.last_user_write_ns != 0 and
                ack_now - self.last_user_write_ns <= ACK_PIGGYBACK_WINDOW_NS)
            {
                // The positive ACK is rate-limited, but this participant is
                // about to send response traffic to the same peer. Let the
                // next DATA carry it instead of waiting for the deadline: a
                // KEEP_LAST writer cannot write again until the previous
                // sample is acknowledged, so the rate limit would serialize
                // every round trip at one ACK per interval. The fallback
                // deadline is armed once and pushed forward by `sendDueAcks`;
                // re-arming it per sample would wake the reactor and cost
                // more than the ACK itself.
                endpoint.ack_deferred = true;
                _ = self.deferred_acks.fetchAdd(1, .monotonic);
                if (endpoint.pending_ack_ns == 0) {
                    self.scheduleReaderAckLocked(endpoint, endpoint.last_ack_ns + self.ack_interval_ns);
                }
            } else if (ack_final and wants_positive_ack and endpoint.pending_ack_ns == 0) {
                // Rate-limited positive ACK: wake the event loop when the
                // interval expires instead of waiting for the next DATA or
                // heartbeat from the writer.
                self.scheduleReaderAckLocked(endpoint, endpoint.last_ack_ns + self.ack_interval_ns);
            }
        }
        return .{
            .endpoint = endpoint,
            .matches = matches,
            .writer_guid = writer_guid,
            .prefix = prefix,
            .src = src,
            .should_ack = should_ack,
            .ack_set = ack_set,
            .ack_count = ack_count,
            .ack_final = ack_final,
            .consumed_owned = owned_payload != null and remaining_owned == null,
            .queued_count = queued_count,
        };
    }

    /// Run the deferred work of a delivery outside the participant mutex.
    fn finishDelivery(self: *Participant, result: DeliveryResult) void {
        self.notifyReaders(result.matches);
        if (result.writer_guid.prefix.eql(self.guid_prefix)) {
            for (result.matches) |reader| {
                if (reader.qos.isReliable()) self.ackLocalDelivery(reader, result.writer_guid);
            }
            return;
        }
        if (!result.should_ack) return;
        const fallback = result.src orelse return;
        const dest = self.userDestForWriter(result.writer_guid, fallback);
        const socket = self.userSocketFor(dest);
        for (result.matches) |reader| {
            if (!reader.qos.isReliable()) continue;
            if (result.ack_final and reader.qos.disable_positive_acks) continue;
            self.sendAckNack(
                socket.*,
                dest,
                result.prefix,
                reader.guid.entity,
                result.writer_guid.entity,
                &result.ack_set,
                result.ack_count,
                result.ack_final,
            ) catch {};
        }
    }

    /// Fast borrowed/loaned takes require the same match and payload layout.
    /// Caller holds the participant mutex, or owns a single-threaded participant.
    pub fn simpleLocalReaderLocked(self: *Participant, reader: *LocalReader) bool {
        if (reader.matched.items.len != 1) return false;
        if (self.delivery_cache_dirty) self.rebuildDeliveryCacheLocked();
        const matched = reader.matched.items[0];
        const endpoint = self.endpointForWriterLocked(matched.guid) orelse return false;
        return endpoint.delivery_readers.len == 1 and endpoint.delivery_readers[0] == reader and
            endpoint.lifespan.isInfinite() and !endpoint.presentation.coherent_access and
            std.mem.eql(u8, reader.type_name, endpoint.type_name) and
            std.meta.eql(reader.type_hash, endpoint.type_hash);
    }

    pub fn bumpReaderBypassEpoch(self: *Participant) void {
        _ = self.reader_bypass_epoch.fetchAdd(1, .monotonic);
    }

    pub fn noteDirectLocalLocked(self: *Participant, reader: *LocalReader, writer_guid: types.Guid, sn: types.SequenceNumber) bool {
        if (reader.matched.items.len != 1 or !reader.matched.items[0].guid.eql(writer_guid)) return false;
        if (sn.toI64() < reader.matched.items[0].first_sn) return false;
        if (self.ignored_endpoints.count() != 0 and self.ignored_endpoints.contains(writer_guid)) return false;
        if (self.ignored_prefixes.count() != 0 and self.ignored_prefixes.contains(writer_guid.prefix)) return false;
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return false;
        const rx = endpoint.ensureRx(self.gpa) catch return false;
        if (endpoint.reliability == .reliable) {
            if (!rx.note(sn.toI64())) return false;
        } else if (!rx.noteBestEffort(sn.toI64())) return false;
        // The direct fast paths require infinite deadline and liveliness
        // leases, so the clock and the status stamps are dead work there.
        if (!reader.qos.deadline.isInfinite() or !reader.qos.liveliness.lease_duration.isInfinite()) {
            const now = types.monotonicCoarseNanos();
            reader.last_receive_ns = now;
            reader.matched.items[0].last_liveliness_ns = now;
        }
        reader.enqueued_total +%= 1;
        return true;
    }

    fn deliverInProcessFallback(self: *Participant, writer: *LocalWriter, payload: []const u8, sn: types.SequenceNumber, timestamp: types.Timestamp, inline_qos: []const u8, local_published: bool) void {
        if (writer.loopback_endpoint == null) return;
        if (local_published) {
            if (self.local_bus) |bus| if (bus.hasInProcessReaders(writer)) return;
        }
        self.mutex.lock();
        const parsed = parseInlineQos(if (inline_qos.len == 0) null else inline_qos, .little);
        const result = self.deliverUserPayloadOwnedLocked(writer.guid, sn, payload, .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, writer.guid.prefix, parsed.status_info, parsed.key_hash, false, timestamp, types.monotonicNanos(), parsed.coherent_set_first, parsed.coherent_group_set, parsed.coherent_group_sn, parsed.related_identity, parsed.content_filter_info, null, null);
        self.mutex.unlock();
        self.finishDelivery(result);
    }

    /// Caller holds the bus lock; batches take the participant mutex once.
    pub fn deliverLocalSamples(self: *Participant, samples: []const @import("reader.zig").LocalSample) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var queued: usize = 0;
        for (samples) |sample| {
            queued += self.deliverLocalPayloadLocked(sample.payload, sample.writer_guid, sample.sn, sample.timestamp, sample.inline_qos, sample.has_key, sample.related_identity, null);
        }
        return queued;
    }

    pub fn acquireIpcSampleLocked(self: *Participant) ?*acceptance_mod.Holder {
        self.ipc_pool_mutex.lock();
        defer self.ipc_pool_mutex.unlock();
        if (self.ipc_free.pop()) |holder| {
            holder.references.store(1, .release);
            return holder;
        }
        self.ipc_free.ensureTotalCapacity(self.gpa, self.ipc_pool.items.len + 1) catch return null;
        const holder = self.gpa.create(acceptance_mod.Holder) catch return null;
        holder.* = .{};
        self.ipc_pool.append(self.gpa, holder) catch {
            self.gpa.destroy(holder);
            return null;
        };
        return holder;
    }

    pub fn releaseIpcSampleLocked(self: *Participant, holder: *acceptance_mod.Holder) void {
        const previous = holder.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        holder.sample.release();
        self.ipc_pool_mutex.lock();
        defer self.ipc_pool_mutex.unlock();
        self.ipc_free.appendAssumeCapacity(holder);
    }

    /// Every incoming native reference is owned by a participant-wide holder.
    /// All matching readers can share it, including single-reference topics.
    pub fn deliverLocalReceived(self: *Participant, samples: []const LocalReader.LocalReceived) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var queued: usize = 0;
        for (samples) |item| {
            var sample = item.sample;
            if (item.offset > sample.payload.len or item.len > sample.payload.len - item.offset) {
                sample.release();
                continue;
            }
            const holder = self.acquireIpcSampleLocked() orelse {
                sample.release();
                continue;
            };
            holder.sample = sample;
            var shared = acceptance_mod.SharedPayload{ .holder = holder, .offset = item.offset, .len = item.len };
            const payload = sample.payload[item.offset..][0..item.len];
            queued += self.deliverLocalPayloadLocked(payload, item.writer_guid, item.sn, item.timestamp, item.inline_qos, item.has_key, item.related_identity, &shared);
            self.releaseIpcSampleLocked(holder);
        }
        return queued;
    }

    pub fn deliverLocalBatchReceived(self: *Participant, sample_in: @import("ipc").shm.topic.Received, header: anytype, zero_copy_threshold: u32) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var sample = sample_in;
        const holder = self.acquireIpcSampleLocked() orelse {
            sample.release();
            return 0;
        };
        holder.sample = sample;
        defer self.releaseIpcSampleLocked(holder);
        const payload = sample.payload;
        const inline_end = 64 + @as(usize, header.inline_qos_len);
        if (inline_end > payload.len) return 0;
        const inline_qos = payload[64..inline_end];
        var offset = inline_end;
        var queued: usize = 0;
        var index: u32 = 0;
        while (index < header.count) : (index += 1) {
            if (offset > payload.len or payload.len - offset < 4) break;
            const len: usize = std.mem.readInt(u32, payload[offset..][0..4], .little);
            offset += 4;
            if (len > payload.len - offset) break;
            const sn = types.SequenceNumber.fromI64(std.math.add(i64, header.first_sn.toI64(), index) catch break);
            var shared = acceptance_mod.SharedPayload{ .holder = holder, .offset = offset, .len = len };
            queued += self.deliverLocalPayloadLocked(payload[offset..][0..len], header.writer_guid, sn, header.timestamp, inline_qos, false, null, if (len >= zero_copy_threshold) &shared else null);
            offset += len;
        }
        return queued;
    }

    fn deliverLocalPayloadLocked(self: *Participant, payload: []const u8, writer_guid: types.Guid, sn: types.SequenceNumber, timestamp: types.Timestamp, inline_qos: []const u8, has_key: bool, related: ?types.SampleIdentity, shared: ?*acceptance_mod.SharedPayload) usize {
        if (shared == null and !has_key and inline_qos.len == 0 and related == null and
            self.deliverLocalFastLocked(payload, writer_guid, sn, timestamp)) return 1;
        const parsed = parseInlineQos(if (inline_qos.len == 0) null else inline_qos, .little);
        const result = self.deliverUserPayloadOwnedLocked(writer_guid, sn, payload, .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, writer_guid.prefix, parsed.status_info, parsed.key_hash, has_key, timestamp, types.monotonicNanos(), parsed.coherent_set_first, parsed.coherent_group_set, parsed.coherent_group_sn, parsed.related_identity orelse related, parsed.content_filter_info, null, shared);
        return result.queued_count;
    }

    /// Queue one unkeyed best-effort local sample without the generic
    /// acceptance pipeline. The reader must already be the only matched
    /// reader of this writer, with no filters, listeners, ordering, deadline,
    /// lifespan or time-based-filter requirements. Returns false when the
    /// generic path must run (topology, QoS or storage limits).
    fn deliverLocalFastLocked(self: *Participant, payload: []const u8, writer_guid: types.Guid, sn: types.SequenceNumber, timestamp: types.Timestamp) bool {
        if (self.ignored_endpoints.count() != 0 and self.ignored_endpoints.contains(writer_guid)) return false;
        if (self.ignored_prefixes.count() != 0 and self.ignored_prefixes.contains(writer_guid.prefix)) return false;
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return false;
        if (endpoint.kind != .writer or endpoint.reliability != .best_effort) return false;
        if (self.delivery_cache_dirty) self.rebuildDeliveryCacheLocked();
        const matches = endpoint.delivery_readers;
        if (matches.len != 1) return false;
        const reader = matches[0];
        if (!reader.canBypassLocalAcceptance()) return false;
        // Grow/resource-limit decisions stay on the generic path.
        if (reader.queue.items.len >= reader.queue.capacity) return false;
        const rx = endpoint.ensureRx(self.gpa) catch return false;
        if (!rx.noteBestEffort(sn.toI64())) return true;
        const reject_reason = reader.rejectionReasonLocked(null);
        if (reject_reason != .not_rejected) {
            reader.sample_rejected += 1;
            reader.sample_rejected_last_reason = reject_reason;
            reader.sample_rejected_last_handle = [_]u8{0} ** 16;
            notifyReaderStatus(reader, .sample_rejected);
            return true;
        }
        const now = types.monotonicNanos();
        reader.maybePurgeExpiredLocked(now);
        const offset = reader.arena.items.len;
        reader.arena.appendSlice(self.gpa, payload) catch return false;
        reader.queue.append(self.gpa, .{
            .offset = offset,
            .len = payload.len,
            .sn = sn,
            .writer_guid = writer_guid,
            .valid = true,
            .instance_state = .alive,
            .key_hash = null,
            .timestamp = timestamp,
            .view_new = !reader.unkeyed_seen,
            .generation = 0,
            .disposed_generations = 0,
            .no_writers_generations = 0,
            .related_identity = null,
            .owned = null,
            .ipc = null,
        }) catch {
            reader.arena.items.len = offset;
            return false;
        };
        reader.unkeyed_seen = true;
        reader.enqueued_total +%= 1;
        reader.noteQueued(null);
        reader.publishQueueStateLocked();
        reader.last_receive_ns = now;
        for (reader.matched.items) |*matched| {
            if (matched.guid.eql(writer_guid)) matched.last_liveliness_ns = now;
        }
        if (reader.data_fd >= 0 and reader.waiters > 0 and
            reader.waiters > reader.spinning_waiters.load(.acquire)) reader.wake_pending = true;
        return true;
    }

    /// The bus uses the actual DDS match set for cumulative local ACKs.
    pub fn localDeliveryReadersLocked(self: *Participant, writer_guid: types.Guid) []*LocalReader {
        if (self.ignored_endpoints.contains(writer_guid) or self.ignored_prefixes.contains(writer_guid.prefix)) return &.{};
        if (self.delivery_cache_dirty) self.rebuildDeliveryCacheLocked();
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return &.{};
        return endpoint.delivery_readers;
    }

    /// Record a locally delivered sample in the writer's receive window.
    /// Returns false when the sample was already delivered. The participant
    /// mutex must be held. Best-effort writers have no window and always
    /// accept; the RTPS receive path applies the same rule.
    pub fn noteLocalSampleLocked(self: *Participant, writer_guid: types.Guid, sn: types.SequenceNumber) bool {
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return true;
        if (endpoint.kind != .writer or endpoint.reliability != .reliable) return true;
        const rx = endpoint.ensureRx(self.gpa) catch return true;
        return rx.note(sn.toI64());
    }

    /// Receive window for a reliable local writer, or null when the writer is
    /// best-effort/unknown. The participant mutex must be held. Batch
    /// enqueueing resolves this once per writer instead of once per sample.
    pub fn localReliableRxLocked(self: *Participant, writer_guid: types.Guid) ?*reliable_mod.ReliableRxState {
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return null;
        if (endpoint.kind != .writer or endpoint.reliability != .reliable) return null;
        return endpoint.ensureRx(self.gpa) catch null;
    }

    /// Send a cumulative ACKNACK for samples delivered through the local bus.
    /// Reliable writers keep history and heartbeat bookkeeping on the RTPS
    /// side; this ACK releases that history without duplicating the data path.
    pub fn ackLocalDelivery(self: *Participant, reader: *LocalReader, writer_guid: types.Guid) void {
        var dest: ?transport.Address = null;
        var ack_set: types.SequenceNumberSet = undefined;
        var ack_count: i32 = 0;
        var send = false;
        var protected = false;
        self.mutex.lock();
        if (writer_guid.prefix.eql(self.guid_prefix)) {
            const endpoint = self.endpointForWriterLocked(writer_guid);
            if (endpoint) |record| {
                if (record.rx) |rx| {
                    for (self.writers.items) |writer| {
                        if (!writer.guid.eql(writer_guid)) continue;
                        for (writer.matched.items) |*matched| {
                            if (matched.guid.eql(reader.guid)) matched.acked_through = @max(matched.acked_through, rx.base - 1);
                        }
                        self.releaseAcknowledgedHistoryLocked(writer);
                        if (writer.wait_incoming.load(.acquire) != 0) signalHistorySpace(writer);
                        break;
                    }
                }
            }
            self.mutex.unlock();
            return;
        }
        if (self.endpointForWriterLocked(writer_guid)) |endpoint| {
            if (endpoint.kind == .writer and endpoint.reliability == .reliable) {
                if (endpoint.rx) |rx| {
                    ack_set = rx.missingSet();
                    ack_count = rx.nextCount();
                    send = true;
                }
            }
        }
        if (send) {
            for (reader.matched.items) |matched| {
                if (!matched.guid.eql(writer_guid)) continue;
                if (matched.locator) |locator| dest = self.addressForLocator(locator);
                protected = matched.protected;
                break;
            }
        }
        self.mutex.unlock();
        const target = dest orelse return;
        if (!send or protected) return;
        const final = ack_set.num_bits == 0;
        if (final and reader.qos.disable_positive_acks) return;
        self.sendAckNack(
            self.userSocketFor(target).*,
            target,
            writer_guid.prefix,
            reader.guid.entity,
            writer_guid.entity,
            &ack_set,
            ack_count,
            final,
        ) catch {};
    }

    /// Deliver data-available notifications and wake blocked waiters. Runs
    /// outside the participant mutex; the flags were set while it was held.
    fn notifyReaders(self: *Participant, readers: []*LocalReader) void {
        var pending = false;
        for (readers) |reader| {
            if (reader.notify_pending) {
                pending = true;
                break;
            }
        }
        if (pending) {
            if (self.application_poll.inProgress()) {
                // Listener callbacks are documented to run on the event
                // thread; defer them and wake the loop.
                self.application_poll.callbacks_pending.store(true, .release);
                self.wake();
            } else {
                self.dispatchDataCallbacks(readers);
            }
        }
        // Wake blocking waiters only after the listener callbacks have run, so
        // a waiter that returns has observed the same data-available event.
        for (readers) |reader| {
            if (!reader.wake_pending) continue;
            reader.wake_pending = false;
            if (reader.data_fd >= 0) {
                const one: u64 = 1;
                _ = std.os.linux.write(reader.data_fd, std.mem.asBytes(&one), @sizeOf(u64));
            }
        }
    }

    /// Invoke data-available listener callbacks for `readers`. Runs on the
    /// event thread, or on the application thread when no background loop
    /// exists.
    fn dispatchDataCallbacks(self: *Participant, readers: []*LocalReader) void {
        var notified_subscribers: [8]*Subscriber = undefined;
        var notified_count: usize = 0;
        var participant_notified = false;
        for (readers) |reader| {
            if (!reader.notify_pending) continue;
            reader.notify_pending = false;
            if (reader.listener) |listener| {
                if (listener.on_data_available) |callback| {
                    callback(listener.context, reader);
                    continue;
                }
            }
            var dispatched = false;
            if (reader.subscriber_ref) |subscriber| {
                if (subscriber.listener) |listener| {
                    if (listener.on_data_on_readers) |callback| {
                        var seen = false;
                        for (notified_subscribers[0..notified_count]) |notified| {
                            if (notified == subscriber) {
                                seen = true;
                                break;
                            }
                        }
                        if (!seen) {
                            if (notified_count < notified_subscribers.len) {
                                notified_subscribers[notified_count] = subscriber;
                                notified_count += 1;
                            }
                            callback(listener.context, subscriber);
                        }
                        dispatched = true;
                    } else if (listener.on_data_available) |callback| {
                        callback(listener.context, reader);
                        dispatched = true;
                    }
                }
            }
            if (!dispatched) {
                if (self.config.listener) |listener| {
                    if (listener.on_data_on_readers) |callback| {
                        if (reader.subscriber_ref) |subscriber| {
                            if (!participant_notified) {
                                participant_notified = true;
                                callback(listener.context, subscriber);
                            }
                        } else if (listener.on_data_available) |on_data| {
                            on_data(listener.context, reader);
                        }
                    } else if (listener.on_data_available) |callback| {
                        callback(listener.context, reader);
                    }
                }
            }
        }
    }

    /// Dispatch data-available callbacks that an application-thread receive
    /// path deferred to the event loop.
    fn dispatchPendingReaderCallbacks(self: *Participant) void {
        var stack: [16]*LocalReader = undefined;
        var heap: ?[]*LocalReader = null;
        defer if (heap) |buf| self.gpa.free(buf);
        var count: usize = 0;
        self.mutex.lock();
        for (self.readers.items) |reader| {
            if (!reader.notify_pending) continue;
            if (count < stack.len) {
                stack[count] = reader;
                count += 1;
            } else if (heap == null) {
                const buf = self.gpa.alloc(*LocalReader, stack.len * 2) catch break;
                @memcpy(buf[0..stack.len], stack[0..]);
                heap = buf;
                buf[stack.len] = reader;
                count += 1;
            } else if (count < heap.?.len) {
                heap.?[count] = reader;
                count += 1;
            } else {
                const grown = self.gpa.realloc(heap.?, heap.?.len * 2) catch break;
                heap = grown;
                grown[count] = reader;
                count += 1;
            }
        }
        self.mutex.unlock();
        const list: []*LocalReader = if (heap) |buf| buf[0..count] else stack[0..count];
        self.dispatchDataCallbacks(list);
    }

    /// Release coherent sets whose writer stopped mid-set. Runs from the
    /// event loop; a set that timed out is delivered if it is complete and
    /// discarded otherwise.
    fn releaseExpiredCoherent(self: *Participant, now: i64) void {
        var pending: std.ArrayListUnmanaged(*LocalReader) = .empty;
        defer pending.deinit(self.gpa);
        self.mutex.lock();
        for (self.subscribers.items) |subscriber| {
            subscriber.expireGroupsLocked(self, now, COHERENT_SET_TIMEOUT_NS);
        }
        for (self.readers.items) |reader| {
            if (!reader.qos.presentation.coherent_access) continue;
            var released_any = false;
            var i: usize = 0;
            while (i < reader.coherent.open.items.len) {
                const set = reader.coherent.open.items[i];
                if (now - set.first_held_ns < COHERENT_SET_TIMEOUT_NS) {
                    i += 1;
                    continue;
                }
                self.releaseCoherentLocked(reader, set.writer, now, true);
                released_any = true;
                i = 0; // takeSet may have removed the entry under the cursor
            }
            if (released_any and (reader.notify_pending or reader.wake_pending)) {
                pending.append(self.gpa, reader) catch {
                    reader.notify_pending = false;
                    reader.wake_pending = false;
                };
            }
        }
        self.mutex.unlock();
        self.notifyReaders(pending.items);
    }

    /// Release samples held by ordered access when a reliable gap has been
    /// blocked for too long (writer stopped mid-stream). Missing sequence
    /// numbers are counted as lost; the held samples are delivered in order.
    fn releaseExpiredOrdered(self: *Participant, now: i64) void {
        var pending: std.ArrayListUnmanaged(*LocalReader) = .empty;
        defer pending.deinit(self.gpa);
        var expired: std.ArrayListUnmanaged(types.Guid) = .empty;
        defer expired.deinit(self.gpa);
        self.mutex.lock();
        for (self.readers.items) |reader| {
            if (!reader.qos.presentation.ordered_access) continue;
            expired.clearRetainingCapacity();
            reader.ordered.expiredWriters(self.gpa, now, ORDERED_GAP_TIMEOUT_NS, &expired);
            if (expired.items.len == 0) continue;
            for (expired.items) |writer| {
                var ready: std.ArrayListUnmanaged(ordered.Held) = .empty;
                defer ready.deinit(self.gpa);
                reader.ordered.forceRelease(self.gpa, writer, &ready);
                if (ready.items.len != 0) {
                    reader.sample_lost += 1;
                    notifyReaderStatus(reader, .sample_lost);
                    self.deliverHeldOrderedLocked(reader, writer, ready.items);
                }
            }
            if (reader.notify_pending or reader.wake_pending) {
                pending.append(self.gpa, reader) catch {
                    reader.notify_pending = false;
                    reader.wake_pending = false;
                };
            }
        }
        self.mutex.unlock();
        self.notifyReaders(pending.items);
    }

    /// Ordered-access gate: hold out-of-order samples until earlier ones
    /// arrive (reliable) or skip lost gaps (best-effort), then run the
    /// acceptance pipeline in sequence order. The participant mutex must be
    /// held.
    fn acceptSampleLocked(
        self: *Participant,
        reader: *LocalReader,
        endpoint: *const EndpointRecord,
        writer_guid: types.Guid,
        sn: types.SequenceNumber,
        payload: []const u8,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        related_identity: ?types.SampleIdentity,
        content_filter_info: ?content_filter.FilterInfoView,
        owned_payload: ?[]u8,
    ) bool {
        if (!reader.qos.presentation.ordered_access) {
            return self.acceptPipelineLocked(reader, endpoint, writer_guid, sn, payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, content_filter_info, owned_payload);
        }
        const sn_value = sn.toI64();
        const reliable = endpoint.reliability == .reliable;
        const observation = reader.ordered.observe(self.gpa, writer_guid, sn_value, reliable, rx_now);
        switch (observation.action) {
            .stale => return false,
            .hold => {
                reader.ordered.hold(self.gpa, .{
                    .writer = writer_guid,
                    .sn = sn_value,
                    .payload = payload,
                    .status_info = status_info,
                    .key_hash = key_hash,
                    .has_key = has_key,
                    .timestamp = timestamp,
                    .related_identity = related_identity,
                }, rx_now) catch {
                    reader.sample_rejected += 1;
                    reader.sample_rejected_last_reason = .rejected_by_samples_limit;
                    reader.sample_rejected_last_handle = key_hash orelse [_]u8{0} ** 16;
                    notifyReaderStatus(reader, .sample_rejected);
                };
            },
            .deliver_after_gap => {
                var ready: std.ArrayListUnmanaged(ordered.Held) = .empty;
                defer ready.deinit(self.gpa);
                reader.ordered.drainAndSkip(self.gpa, writer_guid, sn_value, &ready);
                self.deliverHeldOrderedLocked(reader, writer_guid, ready.items);
                _ = self.acceptPipelineLocked(reader, endpoint, writer_guid, sn, payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, null, null);
            },
            .deliver => {
                _ = self.acceptPipelineLocked(reader, endpoint, writer_guid, sn, payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, null, null);
                var ready: std.ArrayListUnmanaged(ordered.Held) = .empty;
                defer ready.deinit(self.gpa);
                reader.ordered.drainContiguous(self.gpa, writer_guid, &ready);
                self.deliverHeldOrderedLocked(reader, writer_guid, ready.items);
            },
        }
        return false;
    }

    /// Deliver samples released by the ordered hold through the acceptance
    /// pipeline and free their payloads. The participant mutex must be held.
    fn deliverHeldOrderedLocked(self: *Participant, reader: *LocalReader, writer_guid: types.Guid, entries: []ordered.Held) void {
        for (entries) |held| {
            const endpoint = self.endpointForWriterLocked(writer_guid) orelse break;
            _ = self.acceptPipelineLocked(
                reader,
                endpoint,
                writer_guid,
                types.SequenceNumber.fromI64(held.sn),
                held.payload,
                held.status_info,
                held.key_hash,
                held.has_key,
                held.timestamp,
                held.held_ns,
                held.related_identity,
                null,
                null,
            );
        }
        for (entries) |held| self.gpa.free(held.payload);
    }

    fn passesContentFilter(
        reader: *const LocalReader,
        payload: []const u8,
        info: ?content_filter.FilterInfoView,
    ) bool {
        if (reader.content_filter_signature) |filter_signature| {
            if (info) |writer_info| {
                if (writer_info.lookup(filter_signature)) |matches| return matches;
            }
        }
        const filter = reader.filter_fn orelse return true;
        return filter(reader.filter_context, payload);
    }

    /// Rewrite a writer-typed flat primitive payload into the reader layout.
    /// Returns null when the types are identical or the peer/layout is not
    /// eligible. An error drops the sample instead of decoding it with the
    /// wrong layout.
    fn coercePayloadLocked(
        self: *Participant,
        reader: *LocalReader,
        endpoint: *const EndpointRecord,
        payload: []const u8,
    ) coercion.Error!?[]u8 {
        const local_hash = reader.type_hash orelse return null;
        const remote_hash = endpoint.type_hash orelse return null;
        // Identical types are the common case; skip the capability lookup
        // and the TypeObject cache entirely.
        if (std.mem.eql(u8, &local_hash, &remote_hash) and
            reader.type_scc_length == endpoint.type_scc_length and
            reader.type_scc_index == endpoint.type_scc_index) return null;
        if (self.remoteCoercionLevelLocked(endpoint.participant_guid.prefix) == .none) return null;
        const local_ref = xtypes.TypeIdRef{
            .hash = local_hash,
            .scc_length = reader.type_scc_length,
            .scc_index = reader.type_scc_index,
        };
        const remote_ref = xtypes.TypeIdRef{
            .hash = remote_hash,
            .scc_length = endpoint.type_scc_length,
            .scc_index = endpoint.type_scc_index,
        };
        const local_object = self.type_objects.get(.{
            .hash = local_hash,
            .scc_length = reader.type_scc_length,
            .scc_index = reader.type_scc_index,
        }) orelse return null;
        const remote_object = self.type_objects.get(.{
            .hash = remote_hash,
            .scc_length = endpoint.type_scc_length,
            .scc_index = endpoint.type_scc_index,
        }) orelse return null;
        const resolver = xtypes.TypeObjectResolver{ .ctx = self, .lookup = lookupTypeObject };
        const entry = reader.coercion_cache.resolve(
            self.gpa,
            local_ref,
            local_object,
            remote_ref,
            remote_object,
            resolver,
        ) orelse return null;
        if (!entry.compatible) return null;
        return try coercion.transcode(
            self.gpa,
            &entry.plan,
            payload,
            reader.collection_profile,
        );
    }

    const AcceptanceOps = struct {
        pub const coerce = Participant.coercePayloadLocked;
        pub const filter = passesContentFilter;
        pub const notify = notifyReaderStatus;
    };

    fn acceptPipelineLocked(
        self: *Participant,
        reader: *LocalReader,
        endpoint: *const EndpointRecord,
        writer_guid: types.Guid,
        sn: types.SequenceNumber,
        payload: []const u8,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        related_identity: ?types.SampleIdentity,
        content_filter_info: ?content_filter.FilterInfoView,
        owned_payload: ?[]u8,
    ) bool {
        return acceptance_mod.accept(self, reader, endpoint, .{
            .writer_guid = writer_guid,
            .sn = sn,
            .payload = payload,
            .status_info = status_info,
            .key_hash = key_hash,
            .has_key = has_key,
            .timestamp = timestamp,
            .rx_now = rx_now,
            .related_identity = related_identity,
            .content_filter_info = content_filter_info,
            .owned_payload = owned_payload,
        }, AcceptanceOps);
    }

    /// Buffer a coherent-set member for a coherent-access reader. The
    /// participant mutex must be held.
    fn holdCoherentLocked(
        self: *Participant,
        reader: *LocalReader,
        writer_guid: types.Guid,
        set_first: i64,
        sn_value: i64,
        payload: []const u8,
        status_info: u32,
        key_hash: ?[16]u8,
        has_key: bool,
        timestamp: types.Timestamp,
        rx_now: i64,
        group_set: ?i64,
        group_sn: ?i64,
        related_identity: ?types.SampleIdentity,
    ) void {
        const is_control = (status_info & 0x3) != 0 or has_key;
        if (!is_control) {
            // Data arrived even though it is not visible yet; keep the
            // writer's liveliness lease and deadline accounting current.
            for (reader.matched.items) |*matched| {
                if (matched.guid.eql(writer_guid)) matched.last_liveliness_ns = rx_now;
            }
            reader.last_receive_ns = rx_now;
        }
        if (reader.coherent.findSet(writer_guid, set_first) == null) {
            const stale = reader.coherent.wasReleased(writer_guid, set_first) or blk: {
                const newest = reader.coherent.newestSetFirst(writer_guid) orelse break :blk false;
                break :blk set_first < newest;
            };
            if (stale) {
                // Late repair of a set that has already been released;
                // atomicity can no longer be preserved, deliver it now.
                if (self.endpointForWriterLocked(writer_guid)) |endpoint| {
                    _ = self.acceptSampleLocked(reader, endpoint, writer_guid, types.SequenceNumber.fromI64(sn_value), payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, null, null);
                }
                return;
            }
            // A member of a newer set terminates the writer's previous one.
            const previous_group = if (reader.coherent.openSet(writer_guid)) |open| open.group_set else null;
            reader.coherent.endSet(writer_guid, sn_value, null);
            var group_handled = false;
            if (previous_group) |previous_set| {
                if (reader.subscriber_ref) |subscriber| {
                    if (subscriber.qos.presentation.access_scope != .instance) {
                        const topic = if (subscriber.qos.presentation.access_scope == .topic) reader.topic_name else null;
                        subscriber.noteGroupEndLocked(writer_guid.prefix, previous_set, writer_guid, sn_value, topic, rx_now);
                        subscriber.releaseReadyGroupsLocked(self, rx_now, false);
                        group_handled = true;
                    }
                }
            }
            if (!group_handled) self.releaseCoherentLocked(reader, writer_guid, rx_now, false);
            reader.coherent.startSet(self.gpa, writer_guid, set_first, group_set, rx_now) catch {
                // No memory for the set record: deliver directly instead of
                // losing the sample.
                if (self.endpointForWriterLocked(writer_guid)) |endpoint| {
                    _ = self.acceptSampleLocked(reader, endpoint, writer_guid, types.SequenceNumber.fromI64(sn_value), payload, status_info, key_hash, has_key, timestamp, rx_now, related_identity, null, null);
                }
                return;
            };
        }
        const max_samples: usize = @intCast(@max(reader.qos.resource_limits.max_samples, 1));
        if (reader.coherent.samples.items.len >= max_samples) {
            // Bound reader memory: drop the set rather than the queue limit.
            var dropped: std.ArrayListUnmanaged(coherent.Held) = .empty;
            defer dropped.deinit(self.gpa);
            reader.coherent.takeSet(self.gpa, writer_guid, set_first, &dropped);
            const count = dropped.items.len;
            for (dropped.items) |held| self.gpa.free(held.payload);
            reader.sample_rejected += @intCast(count);
            notifyReaderStatus(reader, .sample_rejected);
            return;
        }
        reader.coherent.appendHeld(self.gpa, .{
            .writer = writer_guid,
            .set_first = set_first,
            .sn = sn_value,
            .payload = payload,
            .group_set = group_set,
            .group_sn = group_sn,
            .status_info = status_info,
            .key_hash = key_hash,
            .has_key = has_key,
            .timestamp = timestamp,
            .related_identity = related_identity,
        }, rx_now) catch return;
        if (group_set) |group_id| {
            if (reader.subscriber_ref) |subscriber| {
                if (subscriber.qos.presentation.access_scope != .instance) {
                    const topic = if (subscriber.qos.presentation.access_scope == .topic) reader.topic_name else null;
                    subscriber.noteGroupMemberLocked(writer_guid.prefix, group_id, writer_guid, topic, rx_now);
                    // A repair may complete a set whose end marker already
                    // arrived.
                    subscriber.releaseReadyGroupsLocked(self, rx_now, false);
                    return;
                }
            }
        }
        // A repair may complete a set whose end marker already arrived.
        self.releaseCoherentLocked(reader, writer_guid, rx_now, false);
    }

    /// Release every completed coherent set buffered for one writer. With
    /// `force`, sets that are still incomplete are released too (complete
    /// ones are delivered, incomplete reliable ones are discarded). The
    /// participant mutex must be held.
    fn releaseCoherentLocked(
        self: *Participant,
        reader: *LocalReader,
        writer_guid: types.Guid,
        rx_now: i64,
        force: bool,
    ) void {
        const endpoint = self.endpointForWriterLocked(writer_guid);
        const reliable = if (endpoint) |ep| ep.reliability == .reliable else false;
        var index: usize = 0;
        while (index < reader.coherent.open.items.len) {
            const set = reader.coherent.open.items[index];
            if (!set.writer.eql(writer_guid)) {
                index += 1;
                continue;
            }
            var complete = true;
            var release = false;
            if (force) {
                release = true;
                if (reliable and set.end_sn != 0 and endpoint != null) {
                    if (endpoint.?.rx) |rx| {
                        const first = @max(set.set_first, rx.base);
                        complete = rx.allReceivedInRange(first, set.end_sn - 1);
                    }
                }
            } else if (set.end_sn != 0) {
                release = true;
                if (reliable and endpoint != null) {
                    if (endpoint.?.rx) |rx| {
                        const first = @max(set.set_first, rx.base);
                        complete = rx.allReceivedInRange(first, set.end_sn - 1);
                    }
                    // Wait for retransmission instead of exposing a partial set.
                    release = complete;
                }
            }
            if (!release) {
                index += 1;
                continue;
            }
            var released: std.ArrayListUnmanaged(coherent.Held) = .empty;
            defer released.deinit(self.gpa);
            reader.coherent.takeSet(self.gpa, writer_guid, set.set_first, &released);
            if (released.items.len != 0) {
                coherent.Hold.sortBySn(released.items);
                if (complete) {
                    for (released.items) |held| {
                        const ep = self.endpointForWriterLocked(writer_guid) orelse break;
                        _ = self.acceptSampleLocked(reader, ep, writer_guid, types.SequenceNumber.fromI64(held.sn), held.payload, held.status_info, held.key_hash, held.has_key, held.timestamp, rx_now, held.related_identity, null, null);
                    }
                } else {
                    reader.sample_lost += released.items.len;
                    notifyReaderStatus(reader, .sample_lost);
                }
            }
            for (released.items) |held| self.gpa.free(held.payload);
            // takeSet removed the open record; `index` now names the next one.
        }
    }

    /// Whether a group-scoped reader can release one publisher coherent set:
    /// every contributing writer has closed and, for reliable writers, every
    /// sequence number up to the end marker has arrived. The participant
    /// mutex must be held.
    pub fn canReleaseGroupLocked(self: *Participant, reader: *LocalReader, set: *const pubsub_mod.GroupSet) bool {
        for (reader.coherent.open.items) |open| {
            if (open.group_set == null or open.group_set.? != set.set_id) continue;
            if (!open.writer.prefix.eql(set.prefix)) continue;
            if (!self.groupWriterCompleteLocked(open.writer, set, open.set_first, true)) return false;
        }
        return true;
    }

    fn groupWriterCompleteLocked(
        self: *Participant,
        writer_guid: types.Guid,
        set: *const pubsub_mod.GroupSet,
        set_first: i64,
        strict: bool,
    ) bool {
        const state = set.writerState(writer_guid) orelse return !strict;
        if (!state.closed) return !strict;
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse return true;
        if (endpoint.reliability != .reliable or state.end_sn == 0) return true;
        const rx = endpoint.rx orelse return true;
        const first = @max(set_first, rx.base);
        return rx.allReceivedInRange(first, state.end_sn - 1);
    }

    /// Move a reader's held members of one publisher group set into its queue
    /// in publisher write order. With `force`, incomplete reliable ranges are
    /// discarded and counted as lost. The participant mutex must be held.
    pub fn releaseGroupLocked(
        self: *Participant,
        reader: *LocalReader,
        set: *const pubsub_mod.GroupSet,
        rx_now: i64,
        force: bool,
    ) void {
        var released: std.ArrayListUnmanaged(coherent.Held) = .empty;
        defer released.deinit(self.gpa);
        reader.coherent.takeGroup(self.gpa, set.prefix, set.set_id, &released);
        if (released.items.len == 0) return;
        coherent.Hold.sortByGroupSn(released.items);
        for (released.items) |held| {
            if (!self.groupWriterCompleteLocked(held.writer, set, held.set_first, !force)) {
                reader.sample_lost += 1;
                notifyReaderStatus(reader, .sample_lost);
                continue;
            }
            const endpoint = self.endpointForWriterLocked(held.writer) orelse continue;
            _ = self.acceptSampleLocked(reader, endpoint, held.writer, types.SequenceNumber.fromI64(held.sn), held.payload, held.status_info, held.key_hash, held.has_key, held.timestamp, rx_now, held.related_identity, null, null);
        }
        for (released.items) |held| self.gpa.free(held.payload);
    }

    fn sendNackFrag(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        set: *const types.FragmentNumberSet,
        count: i32,
    ) Error!void {
        return self.sendNackFragWithKey(dest, prefix, reader_id, writer_id, sn, set, count, null);
    }

    fn sendNackFragWithKey(
        self: *Participant,
        dest: transport.Address,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        set: *const types.FragmentNumberSet,
        count: i32,
        protect_key: ?security_endpoint.KeyMaterial,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        var serial = count;
        if (!writer_id.isBuiltin()) {
            self.mutex.lock();
            const endpoint = self.remote_endpoints.getPtr(types.Guid.init(prefix, writer_id)) orelse {
                self.mutex.unlock();
                return;
            };
            if (endpoint.kind != .writer or endpoint.reliability != .reliable) {
                self.mutex.unlock();
                return;
            }
            serial = @import("../rtps/count.zig").emission(&endpoint.nack_frag_count, &endpoint.nack_frag_emitted, count);
            self.mutex.unlock();
        }
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        if (protect_key) |key| {
            var sub_buf: std.ArrayList(u8) = .empty;
            defer sub_buf.deinit(self.gpa);
            var sub = try wire.Builder.initSubmessages(self.gpa, &sub_buf, .little);
            try sub.addNackFrag(reader_id, writer_id, sn, set, serial);
            var prng = osRandom();
            const protected = try security_endpoint.protectWithKeyMaterial(
                self.gpa,
                &key,
                sub_buf.items,
                prng.random(),
            );
            defer self.gpa.free(protected);
            try builder.buf.appendSlice(self.gpa, protected);
        } else {
            try builder.addNackFrag(reader_id, writer_id, sn, set, serial);
        }
        try self.transmit(self.userSocketFor(dest).*, dest, prefix, self.tx_buf.items, true);
    }

    /// Maximum number of idle fragment reassembly buffers kept for reuse.
    /// Ownership transfer keeps completed buffers in the reader queue until
    /// the application drains them, so the pool must cover the in-flight
    /// backlog to avoid a 100 KiB allocation per sample.
    const max_pooled_frag_assemblies = 64;

    /// Take a reassembly buffer from the pool or allocate one. The participant
    /// mutex must be held.
    fn acquireFragmentAssemblyLocked(
        self: *Participant,
        sample_size: u32,
        fragment_size: u16,
        total: u32,
        now_ns: i64,
    ) ?FragmentAssembly {
        const bitmap_len = (total + 7) / 8;
        var i: usize = 0;
        while (i < self.frag_pool.items.len) : (i += 1) {
            const candidate = self.frag_pool.items[i];
            if (candidate.data.len < sample_size) continue;
            _ = self.frag_pool.swapRemove(i);
            var bitmap = candidate.bitmap;
            if (bitmap.len < bitmap_len) {
                // A bare buffer recycled from a reader queue has no bitmap,
                // and a smaller sample may have left a shorter one.
                if (bitmap.len != 0) self.gpa.free(bitmap);
                bitmap = self.gpa.alloc(u8, bitmap_len) catch {
                    self.gpa.free(candidate.data);
                    return null;
                };
            }
            @memset(bitmap[0..bitmap_len], 0);
            return .{
                .data = candidate.data,
                .bitmap = bitmap,
                .sample_size = sample_size,
                .fragment_size = fragment_size,
                .total_fragments = total,
                .received_count = 0,
                .last_seen_ns = now_ns,
            };
        }
        const data = self.gpa.alloc(u8, sample_size) catch return null;
        const bitmap = self.gpa.alloc(u8, bitmap_len) catch {
            self.gpa.free(data);
            return null;
        };
        @memset(bitmap, 0);
        return .{
            .data = data,
            .bitmap = bitmap,
            .sample_size = sample_size,
            .fragment_size = fragment_size,
            .total_fragments = total,
            .received_count = 0,
            .last_seen_ns = now_ns,
        };
    }

    /// Return a completed or abandoned reassembly buffer to the pool. The
    /// participant mutex must be held.
    fn releaseFragmentAssemblyLocked(self: *Participant, assembly: FragmentAssembly) void {
        var reusable = assembly;
        if (reusable.inline_qos) |qos_bytes| {
            self.gpa.free(qos_bytes);
            reusable.inline_qos = null;
        }
        if (self.frag_pool.items.len < max_pooled_frag_assemblies) {
            reusable.inline_endian = .little;
            reusable.received_count = 0;
            reusable.last_seen_ns = 0;
            self.frag_pool.append(self.gpa, reusable) catch reusable.deinit(self.gpa);
            return;
        }
        reusable.deinit(self.gpa);
    }

    /// Recycle a sample buffer owned by a reader queue entry. The participant
    /// mutex must be held.
    pub fn recycleSampleBufferLocked(self: *Participant, buf: []u8) void {
        if (buf.len == 0) return;
        if (self.frag_pool.items.len < max_pooled_frag_assemblies) {
            self.frag_pool.append(self.gpa, .{
                .data = buf,
                .bitmap = &.{},
                .sample_size = 0,
                .fragment_size = 0,
                .total_fragments = 0,
                .received_count = 0,
                .last_seen_ns = 0,
            }) catch self.gpa.free(buf);
            return;
        }
        self.gpa.free(buf);
    }

    fn handleDataFrag(self: *Participant, view: wire.DataFragView, src: transport.Address, prefix: types.GuidPrefix) void {
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        if (self.config.debug_packets and view.fragment_start <= 2) std.debug.print(
            "datafrag writer={x:0>8} sn={d} start={d} n={d} fsize={d} ssize={d} payload={d} first={x:0>2}{x:0>2}{x:0>2}{x:0>2}\n",
            .{
                view.writer_id.toU32(),
                view.sn.toI64(),
                view.fragment_start,
                view.fragments_in_submessage,
                view.fragment_size,
                view.sample_size,
                view.payload.len,
                if (view.payload.len > 0) view.payload[0] else 0,
                if (view.payload.len > 1) view.payload[1] else 0,
                if (view.payload.len > 2) view.payload[2] else 0,
                if (view.payload.len > 3) view.payload[3] else 0,
            },
        );
        // Key-only fragments are not produced by any supported stack; ignore
        // them instead of treating the key bytes as sample data.
        if (view.key) return;
        if (view.fragment_size == 0 or view.sample_size == 0 or view.sample_size > self.config.max_sample_size) return;
        const total: u32 = @intCast((view.sample_size + view.fragment_size - 1) / view.fragment_size);
        if (view.fragment_start == 0 or view.fragment_start > total) return;

        self.mutex.lock();
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse {
            self.mutex.unlock();
            return;
        };
        if (endpoint.kind != .writer) {
            self.mutex.unlock();
            return;
        }
        if (endpoint.rx) |rx| {
            if (view.sn.toI64() < rx.base) {
                self.mutex.unlock();
                return;
            }
        }

        const key = FragKey{ .writer = writer_guid, .sn = view.sn.toI64() };
        const now = types.monotonicNanos();
        if (self.fragments.count() >= MAX_INCOMPLETE_FRAGMENTS and !self.fragments.contains(key)) {
            self.pruneExpiredFragmentsLocked(now);
            if (self.fragments.count() >= MAX_INCOMPLETE_FRAGMENTS) {
                // Admit the new sample by evicting an incomplete one. Dropping
                // new fragments instead would stall every later sample while
                // the map is full.
                var evict_it = self.fragments.iterator();
                if (evict_it.next()) |entry| {
                    const evict_key = entry.key_ptr.*;
                    if (self.fragments.fetchRemove(evict_key)) |removed| {
                        self.releaseFragmentAssemblyLocked(removed.value);
                    }
                }
            }
        }
        const result = self.fragments.getOrPut(self.gpa, key) catch {
            self.mutex.unlock();
            return;
        };
        if (!result.found_existing) {
            const assembly = self.acquireFragmentAssemblyLocked(
                view.sample_size,
                view.fragment_size,
                total,
                now,
            ) orelse {
                _ = self.fragments.remove(key);
                self.mutex.unlock();
                return;
            };
            result.value_ptr.* = assembly;
        } else if (result.value_ptr.sample_size != view.sample_size or
            result.value_ptr.fragment_size != view.fragment_size)
        {
            self.mutex.unlock();
            return;
        }

        const assembly = result.value_ptr;
        assembly.last_seen_ns = now;
        if (assembly.inline_qos == null and view.inline_qos != null) {
            assembly.inline_qos = self.gpa.dupe(u8, view.inline_qos.?) catch null;
            assembly.inline_endian = view.endian;
        }
        // The fragments in one DATA_FRAG submessage are consecutive, so the
        // assembly copies the whole payload with one memcpy and then marks
        // the covered fragments (see `FragmentAssembly.applyFragments`).
        const added = assembly.applyFragments(view.fragment_start, view.fragments_in_submessage, view.fragment_size, view.payload);
        if (added > 0 and endpoint.reliability == .reliable)
            @import("reader/fragment_feedback.zig").observe(self, assembly, view, src, now);
        const complete = assembly.received_count == total;
        var completed: ?FragmentAssembly = null;
        if (complete) {
            const removed = self.fragments.fetchRemove(key) orelse {
                self.mutex.unlock();
                return;
            };
            completed = removed.value;
        }
        self.mutex.unlock();

        if (completed) |done| {
            var owned: ?[]u8 = null;
            defer if (owned) |buf| self.gpa.free(buf);
            const payload = self.decryptUserPayload(writer_guid, done.data[0..done.sample_size], &owned) orelse {
                self.mutex.lock();
                self.releaseFragmentAssemblyLocked(done);
                self.mutex.unlock();
                return;
            };
            const parsed = parseInlineQos(done.inline_qos, done.inline_endian);
            // Hand the reassembly buffer to the reader queue instead of
            // copying it into the arena. Only exact-size, unprotected
            // allocations can move: pooled buffers may be larger than the
            // sample, and freeing a sub-slice would corrupt the allocator.
            const transferable: ?[]u8 = if (owned == null and done.data.len == done.sample_size)
                done.data
            else
                null;
            const consumed = self.deliverUserPayload(writer_guid, view.sn, payload, src, prefix, parsed.status_info, parsed.key_hash, false, .{}, types.monotonicNanos(), parsed.coherent_set_first, parsed.coherent_group_set, parsed.coherent_group_sn, parsed.related_identity, parsed.content_filter_info, transferable);
            self.mutex.lock();
            if (consumed) {
                // The queue owns `done.data` now; recycle the rest.
                if (done.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
                self.gpa.free(done.bitmap);
            } else {
                self.releaseFragmentAssemblyLocked(done);
            }
            self.mutex.unlock();
        }
    }

    const FragmentFeedbackOps = struct {
        pub const destination = Participant.userDestForWriter;
        pub const socket = Participant.userSocketFor;
        pub const nack = Participant.sendNackFragWithKey;
        pub const ack = Participant.sendAckNackWithKey;
    };

    fn handleHeartbeatFrag(self: *Participant, view: wire.HeartbeatFragView, src: transport.Address, prefix: types.GuidPrefix) void {
        @import("reader/fragment_feedback.zig").handle(self, view, src, prefix, FragmentFeedbackOps);
    }

    const FragmentRepairOps = struct {
        pub const Writer = LocalWriter;
        pub const find_sample = Participant.findHistorySample;
        pub const destination = Participant.destForRemoteEndpoint;
        pub const protect_payload = Participant.protectedPayload;
        pub const send_fragment = Participant.sendUserDataFrag;
        pub const publish = Participant.publishRepairDeadlineLocked;
    };

    fn publishRepairDeadlineLocked(self: *Participant) void {
        const previous = self.repair_due_ns.load(.monotonic);
        self.repair_due_ns.store(self.repair_queue.next_ns, .release);
        self.application_poll.deadlineChanged(previous, self.repair_queue.next_ns);
    }

    fn handleNackFrag(self: *Participant, view: wire.NackFragView, src: transport.Address, prefix: types.GuidPrefix) void {
        fragment_repair_mod.handle(self, view, src, prefix, true, false, FragmentRepairOps);
    }

    fn retryRequestedData(self: *Participant, requests: []const recovery_mod.Request, reverse: bool) void {
        if (requests.len == 0) return;
        const request = requests[0];
        if (request.kind == .sample) {
            sample_repair_mod.retry(self, requests, reverse, SampleRepairOps);
        } else {
            fragment_repair_mod.handle(self, .{
                .reader_id = request.reader.entity,
                .writer_id = request.writer.entity,
                .sn = request.sn,
                .fragment_set = request.fragments,
                .count = 0,
            }, request.source, request.reader.prefix, false, reverse, FragmentRepairOps);
        }
    }

    fn handleUserGap(self: *Participant, view: wire.GapView, src: transport.Address, prefix: types.GuidPrefix) void {
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        var matching: [16]*LocalReader = undefined;
        var matching_count: usize = 0;

        self.mutex.lock();
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse {
            self.mutex.unlock();
            return;
        };
        if (endpoint.kind != .writer) {
            self.mutex.unlock();
            return;
        }
        var sn = view.gap_start.toI64();
        const gap_base = view.gap_list.base.toI64();
        var lost: u64 = 0;
        const rx = endpoint.ensureRx(self.gpa) catch {
            self.mutex.unlock();
            return;
        };
        while (sn < gap_base) : (sn += 1) {
            if (rx.markGapSn(sn)) lost += 1;
        }
        var i: u32 = 0;
        while (i < view.gap_list.num_bits) : (i += 1) {
            const candidate = gap_base + @as(i64, i);
            if (view.gap_list.contains(types.SequenceNumber.fromI64(candidate))) {
                if (rx.markGapSn(candidate)) lost += 1;
            }
        }
        const writer_qos = qos.WriterQos{
            .reliability = .{ .kind = endpoint.reliability },
            .durability = .{ .kind = endpoint.durability },
            .partition = endpoint.partition,
            .deadline = endpoint.deadline,
            .latency_budget = endpoint.latency_budget,
            .liveliness = endpoint.liveliness,
            .ownership = endpoint.ownership,
            .destination_order = endpoint.destination_order,
            .presentation = endpoint.presentation,
            .disable_positive_acks = endpoint.disable_positive_acks,
        };
        for (self.readers.items) |reader| {
            if (!reader.qos.isReliable()) continue;
            if (!std.mem.eql(u8, reader.topic_name, endpoint.topic_name)) continue;
            if (!std.mem.eql(u8, reader.type_name, endpoint.type_name)) continue;
            if (!qos.writersMatch(writer_qos, reader.qos)) continue;
            if (lost > 0) {
                reader.sample_lost += lost;
                notifyReaderStatus(reader, .sample_lost);
            }
            if (matching_count < matching.len) {
                matching[matching_count] = reader;
                matching_count += 1;
            }
        }
        var ack_set = rx.missingSet();
        const ack_count = rx.nextCount();
        self.mutex.unlock();

        for (matching[0..matching_count]) |reader| {
            if (ack_set.num_bits == 0 and reader.qos.disable_positive_acks) continue;
            self.sendAckNack(
                self.userSocketFor(self.userDestForWriter(writer_guid, src)).*,
                self.userDestForWriter(writer_guid, src),
                prefix,
                reader.guid.entity,
                view.writer_id,
                &ack_set,
                ack_count,
                ack_set.num_bits == 0,
            ) catch {};
        }
    }

    fn handleUserHeartbeat(self: *Participant, view: wire.HeartbeatView, src: transport.Address, prefix: types.GuidPrefix) void {
        const writer_guid = types.Guid.init(prefix, view.writer_id);
        var matching: [16]*LocalReader = undefined;
        var matching_count: usize = 0;

        self.mutex.lock();
        const endpoint = self.endpointForWriterLocked(writer_guid) orelse {
            self.mutex.unlock();
            return;
        };
        if (endpoint.kind != .writer) {
            self.mutex.unlock();
            return;
        }
        const writer_qos = qos.WriterQos{
            .reliability = .{ .kind = endpoint.reliability },
            .durability = .{ .kind = endpoint.durability },
            .partition = endpoint.partition,
            .deadline = endpoint.deadline,
            .latency_budget = endpoint.latency_budget,
            .liveliness = endpoint.liveliness,
            .ownership = endpoint.ownership,
            .destination_order = endpoint.destination_order,
            .presentation = endpoint.presentation,
            .disable_positive_acks = endpoint.disable_positive_acks,
        };
        for (self.readers.items) |reader| {
            if (!std.mem.eql(u8, reader.topic_name, endpoint.topic_name)) continue;
            if (!std.mem.eql(u8, reader.type_name, endpoint.type_name)) continue;
            if (!qos.writersMatch(writer_qos, reader.qos)) continue;
            if (view.liveliness and reader.qos.liveliness.kind == .manual_by_topic) {
                for (reader.matched.items) |*matched| {
                    if (matched.guid.eql(writer_guid)) matched.last_liveliness_ns = types.monotonicNanos();
                }
            }
            if (!reader.qos.isReliable()) continue;
            if (matching_count < matching.len) {
                matching[matching_count] = reader;
                matching_count += 1;
            }
        }
        const writer_protected = endpoint.has_security_info and endpoint.security_info.hasProtection();
        const rx = endpoint.ensureRx(self.gpa) catch {
            self.mutex.unlock();
            return;
        };
        rx.noteHeartbeat(view.first_sn.toI64(), view.last_sn.toI64());
        var ack_set = rx.missingSet();
        const ack_count = rx.nextCount();
        const ack_now = types.monotonicNanos();
        const ack_final = ack_set.num_bits == 0;
        var wants_positive_ack = false;
        if (ack_final) {
            for (matching[0..matching_count]) |reader| {
                if (!reader.qos.disable_positive_acks) {
                    wants_positive_ack = true;
                    break;
                }
            }
        }
        const should_ack = matching_count > 0 and
            (!ack_final or (wants_positive_ack and ack_now - endpoint.last_ack_ns >= self.ack_interval_ns));
        if (should_ack) {
            endpoint.last_ack_ns = ack_now;
            endpoint.last_nack_base = if (ack_set.num_bits == 0) 0 else ack_set.base.toI64();
            if (endpoint.ack_deferred) _ = self.deferred_acks.fetchSub(1, .monotonic);
            endpoint.ack_deferred = false;
            endpoint.pending_ack_ns = 0;
        } else if (ack_final and wants_positive_ack and !endpoint.ack_deferred and
            self.last_user_write_ns != 0 and
            ack_now - self.last_user_write_ns <= ACK_PIGGYBACK_WINDOW_NS)
        {
            // The ACK is rate-limited, but response traffic to the same peer
            // is imminent; let the next DATA carry it.
            endpoint.ack_deferred = true;
            _ = self.deferred_acks.fetchAdd(1, .monotonic);
            if (endpoint.pending_ack_ns == 0) {
                self.scheduleReaderAckLocked(endpoint, endpoint.last_ack_ns + self.ack_interval_ns);
            }
        } else if (ack_final and wants_positive_ack and endpoint.pending_ack_ns == 0) {
            // Rate-limited positive ACK: send it when the interval expires
            // instead of waiting for the next heartbeat.
            self.scheduleReaderAckLocked(endpoint, endpoint.last_ack_ns + self.ack_interval_ns);
        }
        self.mutex.unlock();

        if (should_ack) {
            for (matching[0..matching_count]) |reader| {
                if (ack_final and reader.qos.disable_positive_acks) continue;
                const ack_key = if (writer_protected)
                    (if (reader.security) |*state| state.material else null)
                else
                    null;
                self.sendAckNackWithKey(
                    self.userSocketFor(self.userDestForWriter(writer_guid, src)).*,
                    self.userDestForWriter(writer_guid, src),
                    prefix,
                    reader.guid.entity,
                    view.writer_id,
                    &ack_set,
                    ack_count,
                    ack_set.num_bits == 0,
                    ack_key,
                    true,
                ) catch {};
            }
        }
    }

    /// Binary search a writer's ordered history ring for a sequence number.
    fn findHistorySample(history: []const Sample, sn: i64) ?Sample {
        var lo: usize = 0;
        var hi: usize = history.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const mid_sn = history[mid].sn.toI64();
            if (mid_sn < sn) {
                lo = mid + 1;
            } else if (mid_sn > sn) {
                hi = mid;
            } else {
                return history[mid];
            }
        }
        return null;
    }

    const SampleRepairOps = struct {
        pub const Writer = LocalWriter;
        pub const find_sample = Participant.findHistorySample;
        pub const destination = Participant.destForRemoteEndpoint;
        pub const publish = Participant.publishRepairDeadlineLocked;
        pub const acknowledged = Participant.releaseAcknowledgedHistoryLocked;
        pub const can_accept = struct {
            fn run(writer: *LocalWriter, incoming: usize) bool {
                // The ACK path only needs to know whether any room opened up;
                // the blocked writer re-checks with its exact payload bytes.
                return Participant.historyCanAccept(writer, incoming, 0);
            }
        }.run;
        pub const signal = Participant.signalHistorySpace;
        pub const send_batch = Participant.sendUserRetransmitBatch;
        pub const protect_payload = Participant.protectedPayloadForReader;
        pub const append_data = Participant.appendDataSubmessage;
        pub const append_heartbeat = Participant.appendHeartbeatSubmessage;
        pub const send_data = Participant.sendUserData;
        pub const send_inline = Participant.sendUserInlineData;
        pub const user_socket = Participant.userSocketFor;
        pub const transmit = Participant.transmit;
        pub const should_drop = Participant.shouldDropUserPacket;
    };

    fn handleUserAckNack(self: *Participant, view: wire.AckNackView, src: transport.Address, prefix: types.GuidPrefix) void {
        sample_repair_mod.handleAck(self, view, src, prefix, SampleRepairOps);
    }

    fn typeLookupDest(self: *Participant, prefix: types.GuidPrefix, fallback: transport.Address) transport.Address {
        if (fallback.kind == .tcp) return self.replyDest(prefix, fallback, true);
        return self.metatrafficDest(prefix, fallback);
    }

    /// Each builtin reader advances its ACKNACK transmission count even
    /// when the acknowledged request/reply sequence is unchanged.
    fn nextTypeLookupAckCount(self: *Participant, reply: bool) i32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return @import("../rtps/count.zig").advance(if (reply) &self.tl_reply_ack_count else &self.tl_request_ack_count);
    }

    /// Serve a TypeLookup getTypes request: acknowledge it and publish the
    /// requested minimal TypeObjects through the builtin reply writer.
    fn handleTypeLookupRequest(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        const request = xtypes.parseTypeLookupRequest(view.payload) orelse return;
        const sn = view.sn.toI64();
        const dest = self.typeLookupDest(prefix, src);
        self.mutex.lock();
        if (!self.tl_request_prefix.eql(prefix)) {
            self.tl_request_prefix = prefix;
            self.tl_request_sn = sn;
        } else if (sn > self.tl_request_sn) {
            self.tl_request_sn = sn;
        }
        self.mutex.unlock();

        // Final ACK so the request writer can release its history.
        var ack = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(sn + 1));
        self.sendAckNack(self.metaSocketFor(dest), dest, prefix, TL_REQUEST_READER, TL_REQUEST_WRITER, &ack, self.nextTypeLookupAckCount(false), true) catch {};

        var pairs: [8]xtypes.TypeObjectPair = undefined;
        var count: usize = 0;
        self.mutex.lock();
        for (request.ids[0..request.id_count]) |id| {
            if (count == pairs.len) break;
            const key = TypeObjectKey{ .hash = id.hash, .scc_length = id.scc_length, .scc_index = id.scc_index };
            if (self.type_objects.get(key)) |object| {
                pairs[count] = .{
                    .hash = id.hash,
                    .scc_length = id.scc_length,
                    .scc_index = id.scc_index,
                    .object = object,
                };
                count += 1;
            }
        }
        // Include the remaining registered objects so nested type dependencies
        // are resolved in the same reply.
        var it = self.type_objects.iterator();
        while (it.next()) |entry| {
            if (count == pairs.len) break;
            var already = false;
            for (pairs[0..count]) |pair| {
                if (std.mem.eql(u8, &pair.hash, &entry.key_ptr.hash) and
                    pair.scc_length == entry.key_ptr.scc_length and
                    pair.scc_index == entry.key_ptr.scc_index)
                {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            pairs[count] = .{
                .hash = entry.key_ptr.hash,
                .scc_length = entry.key_ptr.scc_length,
                .scc_index = entry.key_ptr.scc_index,
                .object = entry.value_ptr.*,
            };
            count += 1;
        }
        self.mutex.unlock();
        if (count == 0) return;

        const reply = xtypes.buildTypeLookupReply(request, pairs[0..count]);
        self.sendTypeLookupReply(reply.slice(), dest);
    }

    fn handleTypeLookupHeartbeat(
        self: *Participant,
        view: wire.HeartbeatView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        const dest = self.typeLookupDest(prefix, src);
        self.mutex.lock();
        const processed = if (self.tl_request_prefix.eql(prefix)) self.tl_request_sn else 0;
        self.mutex.unlock();
        const last = view.last_sn.toI64();
        var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(processed + 1));
        const final = processed >= last;
        if (!final) {
            const missing = @min(last - processed, @as(i64, 256));
            var i: i64 = 0;
            while (i < missing) : (i += 1) {
                set.add(types.SequenceNumber.fromI64(processed + 1 + i));
            }
        }
        self.sendAckNack(self.metaSocketFor(dest), dest, prefix, TL_REQUEST_READER, TL_REQUEST_WRITER, &set, self.nextTypeLookupAckCount(false), final) catch {};
    }

    fn handleTypeLookupAckNack(
        self: *Participant,
        view: wire.AckNackView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        var retransmit = false;
        self.mutex.lock();
        if (self.tl_last_reply.len != 0 and self.tl_last_reply_sn > 0) {
            const target = types.SequenceNumber.fromI64(self.tl_last_reply_sn);
            if (view.sn_set.contains(target)) retransmit = true;
        }
        self.mutex.unlock();
        if (!retransmit) return;
        self.mutex.lock();
        const reply = self.gpa.dupe(u8, self.tl_last_reply) catch {
            self.mutex.unlock();
            return;
        };
        const sn = self.tl_last_reply_sn;
        self.mutex.unlock();
        defer self.gpa.free(reply);
        const dest = self.typeLookupDest(prefix, src);
        self.sendTypeLookupData(reply, sn, dest, prefix) catch {};
        self.sendTypeLookupHeartbeat(sn, sn, dest, prefix) catch {};
    }

    fn sendTypeLookupReply(self: *Participant, payload: []const u8, dest: transport.Address) void {
        self.mutex.lock();
        const sn = self.tl_reply_sn;
        self.tl_reply_sn += 1;
        const copy = self.gpa.dupe(u8, payload) catch {
            self.mutex.unlock();
            return;
        };
        if (self.tl_last_reply.len != 0) self.gpa.free(self.tl_last_reply);
        self.tl_last_reply = copy;
        self.tl_last_reply_sn = sn;
        self.mutex.unlock();

        self.sendTypeLookupData(payload, sn, dest, .unknown) catch {};
        self.sendTypeLookupHeartbeat(sn, sn, dest, .unknown) catch {};
    }

    fn sendTypeLookupData(
        self: *Participant,
        payload: []const u8,
        sn: i64,
        dest: transport.Address,
        prefix: types.GuidPrefix,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(TL_REPLY_READER, TL_REPLY_WRITER, types.SequenceNumber.fromI64(sn), null, payload, false);
        try self.transmit(self.metaSocketFor(dest), dest, prefix, self.tx_buf.items, false);
    }

    fn sendTypeLookupHeartbeat(
        self: *Participant,
        first: i64,
        last: i64,
        dest: transport.Address,
        prefix: types.GuidPrefix,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addHeartbeat(
            TL_REPLY_READER,
            TL_REPLY_WRITER,
            types.SequenceNumber.fromI64(first),
            types.SequenceNumber.fromI64(last),
            @import("../rtps/count.zig").advance(&self.tl_reply_heartbeat_count),
            false,
            false,
        );
        try self.transmit(self.metaSocketFor(dest), dest, prefix, self.tx_buf.items, false);
    }

    /// Number of type objects known locally (own and resolved from peers).
    pub fn knownTypeCount(self: *Participant) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.type_objects.count();
    }

    /// Number of peer type objects resolved through the TypeLookup service.
    pub fn resolvedTypeCount(self: *Participant) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.tl_resolved_count;
    }

    pub const TypeObjectInfo = struct {
        hash: [14]u8,
        scc_length: i32 = 0,
        scc_index: i32 = 0,
        /// Serialized TypeObject (with its DHEADER). Owned by the snapshot.
        object: []u8,
    };

    /// Snapshot every TypeObject known to the participant, local and resolved.
    /// Release with `freeTypeObjectSnapshot`.
    pub fn snapshotTypeObjects(self: *Participant, gpa: std.mem.Allocator) ![]TypeObjectInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        const infos = try gpa.alloc(TypeObjectInfo, self.type_objects.count());
        errdefer gpa.free(infos);
        var count: usize = 0;
        var it = self.type_objects.iterator();
        while (it.next()) |entry| {
            const copy = try gpa.dupe(u8, entry.value_ptr.*);
            infos[count] = .{
                .hash = entry.key_ptr.hash,
                .scc_length = entry.key_ptr.scc_length,
                .scc_index = entry.key_ptr.scc_index,
                .object = copy,
            };
            count += 1;
        }
        return infos[0..count];
    }

    pub fn freeTypeObjectSnapshot(gpa: std.mem.Allocator, infos: []TypeObjectInfo) void {
        for (infos) |info| gpa.free(info.object);
        gpa.free(infos);
    }

    /// Request a peer type object when it is not known yet. Requests are
    /// rate-limited per type id so repeated SEDP announcements do not flood
    /// the peer.
    fn requestTypeLookupIfNeeded(
        self: *Participant,
        hash: [14]u8,
        kind: u8,
        scc_length: i32,
        scc_index: i32,
        prefix: types.GuidPrefix,
    ) void {
        self.mutex.lock();
        const key = TypeObjectKey{ .hash = hash, .scc_length = scc_length, .scc_index = scc_index };
        if (self.type_objects.contains(key)) {
            self.mutex.unlock();
            return;
        }
        const now = types.monotonicNanos();
        if (self.tl_requested.get(key)) |last| {
            if (now - last < 2 * std.time.ns_per_s) {
                self.mutex.unlock();
                return;
            }
        }
        const peer = self.participants.get(prefix) orelse {
            self.mutex.unlock();
            return;
        };
        // TypeLookup is a builtin endpoint and uses metatraffic locators.
        const locator = peer.metatraffic_unicast orelse peer.metatraffic_unicast_tcp orelse
            peer.metatraffic_unicast_v6 orelse peer.default_unicast orelse peer.default_unicast_tcp orelse {
            self.mutex.unlock();
            return;
        };
        const dest = self.addressForLocator(locator) orelse {
            self.mutex.unlock();
            return;
        };
        self.tl_requested.put(self.gpa, key, now) catch {
            self.mutex.unlock();
            return;
        };
        const sn = self.tl_client_sn;
        self.tl_client_sn += 1;
        self.mutex.unlock();
        self.sendTypeLookupRequest(hash, kind, scc_length, scc_index, sn, dest, prefix);
    }

    fn sendTypeLookupRequest(
        self: *Participant,
        hash: [14]u8,
        kind: u8,
        scc_length: i32,
        scc_index: i32,
        sn: i64,
        dest: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        var request_id: [24]u8 = undefined;
        @memcpy(request_id[0..12], &self.guid_prefix.bytes);
        request_id[12] = 0x00;
        request_id[13] = 0x03;
        request_id[14] = 0x00;
        request_id[15] = 0xc3;
        std.mem.writeInt(i32, request_id[16..20], @intCast(sn >> 32), .little);
        std.mem.writeInt(u32, request_id[20..24], @truncate(@as(u64, @intCast(sn))), .little);
        var name_buf: [96]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "dds.builtin.TOS.{f}000001c1", .{prefix}) catch "dds.builtin.TOS";
        const request = xtypes.buildTypeLookupRequest(request_id, name, &.{.{
            .hash = hash,
            .kind = kind,
            .scc_length = scc_length,
            .scc_index = scc_index,
        }});

        self.mutex.lock();
        const slot = &self.tl_requests[self.tl_request_next];
        self.tl_request_next = (self.tl_request_next + 1) % self.tl_requests.len;
        const copy = self.gpa.dupe(u8, request.slice()) catch {
            self.mutex.unlock();
            return;
        };
        if (slot.payload.len != 0) self.gpa.free(slot.payload);
        slot.* = .{ .sn = sn, .payload = copy };
        self.mutex.unlock();

        self.sendTypeLookupRequestData(sn, request.slice(), dest, prefix) catch {};
        self.sendTypeLookupRequestHeartbeat(sn, dest, prefix) catch {};
    }

    fn sendTypeLookupRequestData(
        self: *Participant,
        sn: i64,
        payload: []const u8,
        dest: transport.Address,
        prefix: types.GuidPrefix,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(TL_REQUEST_READER, TL_REQUEST_WRITER, types.SequenceNumber.fromI64(sn), null, payload, false);
        try self.transmit(self.metaSocketFor(dest), dest, prefix, self.tx_buf.items, false);
    }

    fn sendTypeLookupRequestHeartbeat(
        self: *Participant,
        sn: i64,
        dest: transport.Address,
        prefix: types.GuidPrefix,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        if (!prefix.eql(types.GuidPrefix.unknown)) try builder.addInfoDst(prefix);
        try builder.addHeartbeat(
            TL_REQUEST_READER,
            TL_REQUEST_WRITER,
            types.SequenceNumber.fromI64(sn),
            types.SequenceNumber.fromI64(sn),
            @import("../rtps/count.zig").advance(&self.tl_request_heartbeat_count),
            false,
            false,
        );
        try self.transmit(self.metaSocketFor(dest), dest, prefix, self.tx_buf.items, false);
    }

    fn hasTypeLookupObject(raw: *anyopaque, id: xtypes.TypeIdRef) bool {
        const self: *Participant = @ptrCast(@alignCast(raw));
        return self.type_objects.contains(.{ .hash = id.hash, .scc_length = id.scc_length, .scc_index = id.scc_index });
    }

    fn storeTypeLookupObject(raw: *anyopaque, id: xtypes.TypeIdRef, bytes: []const u8) bool {
        const self: *Participant = @ptrCast(@alignCast(raw));
        const key = TypeObjectKey{ .hash = id.hash, .scc_length = id.scc_length, .scc_index = id.scc_index };
        if (self.type_objects.contains(key)) return false;
        const owned = self.gpa.dupe(u8, bytes) catch return false;
        self.type_objects.put(self.gpa, key, owned) catch {
            self.gpa.free(owned);
            return false;
        };
        return true;
    }

    fn storeTypeLookupComponent(raw: *anyopaque, ids: []const xtypes.TypeIdRef, objects: []const []const u8) usize {
        const self: *Participant = @ptrCast(@alignCast(raw));
        const maximum = @import("xtypes/scc.zig").max_members;
        if (ids.len != objects.len or ids.len > maximum) return 0;
        var copies: [maximum]?[]u8 = .{null} ** maximum;
        defer for (copies) |copy| if (copy) |bytes| self.gpa.free(bytes);
        self.type_objects.ensureUnusedCapacity(self.gpa, @intCast(ids.len)) catch return 0;
        for (ids, objects, 0..) |id, object, index| {
            if (hasTypeLookupObject(raw, id)) continue;
            copies[index] = self.gpa.dupe(u8, object) catch return 0;
        }
        var added: usize = 0;
        for (ids, 0..) |id, index| {
            if (copies[index]) |copy| {
                self.type_objects.putAssumeCapacity(.{ .hash = id.hash, .scc_length = id.scc_length, .scc_index = id.scc_index }, copy);
                copies[index] = null;
                added += 1;
            }
        }
        return added;
    }

    fn handleTypeLookupReply(
        self: *Participant,
        view: wire.DataView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        const reply = xtypes.parseTypeLookupReply(view.payload) orelse {
            if (self.config.debug_packets) {
                std.debug.print("type lookup reply parse failed ({d}):", .{view.payload.len});
                for (view.payload) |byte| std.debug.print(" {x:0>2}", .{byte});
                std.debug.print("\n", .{});
            }
            return;
        };
        self.mutex.lock();
        const sn = view.sn.toI64();
        if (sn > self.tl_reply_reader_sn) self.tl_reply_reader_sn = sn;
        const update = self.tl_conversion.ingest(self.gpa, &reply, .{
            .context = self,
            .contains = hasTypeLookupObject,
            .store = storeTypeLookupObject,
            .store_component = storeTypeLookupComponent,
        });
        self.tl_resolved_count += update.resolved;
        if (update.resolved > 0) {
            for (self.writers.items) |writer| {
                self.matchLocalWriterLocked(writer);
                self.reconcileWriterMatchesLocked(writer);
            }
            for (self.readers.items) |reader| {
                self.matchLocalReaderLocked(reader);
                self.reconcileReaderMatchesLocked(reader);
            }
        }
        self.mutex.unlock();
        for (update.missing[0..update.missing_count]) |id| {
            self.requestTypeLookupIfNeeded(id.hash, id.kind, id.scc_length, id.scc_index, prefix);
        }

        var ack = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(sn + 1));
        const dest = self.typeLookupDest(prefix, src);
        self.sendAckNack(self.metaSocketFor(dest), dest, prefix, TL_REPLY_READER, TL_REPLY_WRITER, &ack, self.nextTypeLookupAckCount(true), true) catch {};
    }

    fn handleTypeLookupReplyHeartbeat(
        self: *Participant,
        view: wire.HeartbeatView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        self.mutex.lock();
        const processed = self.tl_reply_reader_sn;
        self.mutex.unlock();
        const last = view.last_sn.toI64();
        var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(processed + 1));
        const final = processed >= last;
        if (!final) {
            const missing = @min(last - processed, @as(i64, 256));
            var i: i64 = 0;
            while (i < missing) : (i += 1) {
                set.add(types.SequenceNumber.fromI64(processed + 1 + i));
            }
        }
        const dest = self.typeLookupDest(prefix, src);
        self.sendAckNack(self.metaSocketFor(dest), dest, prefix, TL_REPLY_READER, TL_REPLY_WRITER, &set, self.nextTypeLookupAckCount(true), final) catch {};
    }

    fn handleTypeLookupRequestAckNack(
        self: *Participant,
        view: wire.AckNackView,
        src: transport.Address,
        prefix: types.GuidPrefix,
    ) void {
        self.mutex.lock();
        var payload: ?[]u8 = null;
        var sn: i64 = 0;
        for (&self.tl_requests) |*record| {
            if (record.payload.len == 0 or record.sn <= 0) continue;
            if (!view.sn_set.contains(types.SequenceNumber.fromI64(record.sn))) continue;
            payload = self.gpa.dupe(u8, record.payload) catch null;
            sn = record.sn;
            break;
        }
        self.mutex.unlock();
        const data = payload orelse return;
        defer self.gpa.free(data);
        const dest = self.typeLookupDest(prefix, src);
        self.sendTypeLookupRequestData(sn, data, dest, prefix) catch {};
        self.sendTypeLookupRequestHeartbeat(sn, dest, prefix) catch {};
    }

    /// Recompute the durable-writer gate after a durable writer is destroyed.
    /// Durable writers are rare, so this scan never runs for volatile-only
    /// participants.
    fn refreshDurableWritersLocked(self: *Participant) void {
        var any = false;
        for (self.writers.items) |writer| {
            if (!writer.isEnabled()) continue;
            if (writer.qos.durability.kind == .volatile_) continue;
            any = true;
            break;
        }
        self.has_durable_writers = any;
    }

    fn replayHistoryToNewReaders(self: *Participant) void {
        self.mutex.lock();
        if (!self.has_durable_writers) {
            self.mutex.unlock();
            return;
        }
        for (self.writers.items) |writer| {
            if (!writer.isEnabled()) continue;
            if (writer.qos.durability.kind == .volatile_) continue;
            const live_history = writer.historySlice();
            if (live_history.len == 0) continue;
            for (writer.matched.items) |*reader| {
                if (reader.history_sent) continue;
                const locator = reader.locator orelse continue;
                const dest = self.addressForLocator(locator) orelse continue;
                reader.history_sent = true;
                const now = types.monotonicNanos();
                const lifespan_ns = writer.qos.lifespan.toNanos();
                for (writer.historySlice()) |sample| {
                    if (!writer.qos.lifespan.isInfinite() and lifespan_ns > 0 and now - sample.timestamp_ns > lifespan_ns) continue;
                    if (sample.key or sample.inline_qos != null) {
                        const qos_bytes = sample.inline_qos orelse &.{};
                        self.sendUserInlineData(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, sample.sn, qos_bytes, sample.payload, sample.key, sample.timestamp, reader.protected) catch {};
                    } else {
                        self.sendUserData(writer, dest, reader.guid.prefix, reader.guid.entity, writer.guid.entity, sample.sn, sample.inline_qos, sample.payload, sample.timestamp, reader.protected, types.monotonicNanos(), false) catch {};
                    }
                }
                if (reader.reliable) {
                    // The mutex is already held here, so use the range variant.
                    const range = HeartbeatRange.fromWriter(writer, reader.guid);
                    self.sendUserHeartbeatRange(dest, reader.guid.prefix, writer, reader.guid.entity, range.first, range.last, range.initial_sn, false, reader.protected) catch {};
                }
            }
        }
        self.mutex.unlock();
    }

    fn checkLivelinessLocked(self: *Participant, now: i64) void {
        for (self.writers.items) |writer| {
            if (writer.qos.liveliness.kind == .automatic) continue;
            if (writer.qos.liveliness.lease_duration.isInfinite()) continue;
            const lease_ns = writer.qos.liveliness.lease_duration.toNanos();
            if (lease_ns <= 0) continue;
            if (now - writer.last_liveliness_assert_ns > lease_ns and now - writer.last_liveliness_lost_ns >= lease_ns) {
                writer.liveliness_lost += 1;
                writer.last_liveliness_lost_ns = now;
                notifyWriterStatus(writer, .liveliness_lost);
            }
        }
        for (self.readers.items) |reader| {
            if (reader.qos.liveliness.lease_duration.isInfinite()) continue;
            const lease_ns = reader.qos.liveliness.lease_duration.toNanos();
            if (lease_ns <= 0) continue;
            // Automatic liveliness is asserted by any RTPS traffic from the
            // writer's participant, so fall back to the participant lease.
            const automatic = reader.qos.liveliness.kind == .automatic;
            var i: usize = 0;
            while (i < reader.matched.items.len) {
                const matched = reader.matched.items[i];
                var alive_at = matched.last_liveliness_ns;
                if (automatic) {
                    if (self.participants.get(matched.guid.prefix)) |peer| {
                        alive_at = @max(alive_at, peer.last_seen_ns);
                    }
                }
                if (now - alive_at > lease_ns) {
                    _ = reader.matched.orderedRemove(i);
                    self.bumpReaderBypassEpoch();
                    reader.liveliness_changed += 1;
                    if (reader.liveliness_alive > 0) reader.liveliness_alive -= 1;
                    reader.liveliness_not_alive += 1;
                    notifyReaderStatus(reader, .liveliness_changed);
                } else {
                    i += 1;
                }
            }
        }
    }

    fn checkDeadlinesLocked(self: *Participant, now: i64) void {
        for (self.writers.items) |writer| {
            if (writer.qos.deadline.isInfinite()) continue;
            const deadline_ns = writer.qos.deadline.toNanos();
            if (deadline_ns <= 0) continue;
            // Keyed topics enforce DEADLINE per instance; keyless topics keep
            // the writer-wide last-write check.
            if (writer.with_key and writer.instance_last_write_ns.count() > 0) {
                var it = writer.instance_last_write_ns.iterator();
                while (it.next()) |entry| {
                    const hash = entry.key_ptr.*;
                    const last_event = writer.instance_deadline_event_ns.get(hash) orelse 0;
                    if (now - entry.value_ptr.* > deadline_ns and now - last_event >= deadline_ns) {
                        writer.deadline_missed += 1;
                        writer.last_deadline_handle = hash;
                        writer.instance_deadline_event_ns.put(self.gpa, hash, now) catch {};
                        notifyWriterStatus(writer, .offered_deadline_missed);
                    }
                }
                continue;
            }
            if (writer.last_write_ns == 0) continue;
            if (now - writer.last_write_ns > deadline_ns and now - writer.last_deadline_event_ns >= deadline_ns) {
                writer.deadline_missed += 1;
                writer.last_deadline_handle = [_]u8{0} ** 16;
                writer.last_deadline_event_ns = now;
                notifyWriterStatus(writer, .offered_deadline_missed);
            }
        }
        for (self.readers.items) |reader| {
            if (reader.qos.deadline.isInfinite()) continue;
            const deadline_ns = reader.qos.deadline.toNanos();
            if (deadline_ns <= 0) continue;
            if (reader.with_key and reader.instance_last_receive_ns.count() > 0) {
                var it = reader.instance_last_receive_ns.iterator();
                while (it.next()) |entry| {
                    const hash = entry.key_ptr.*;
                    const last_event = reader.instance_deadline_event_ns.get(hash) orelse 0;
                    if (now - entry.value_ptr.* > deadline_ns and now - last_event >= deadline_ns) {
                        reader.deadline_missed += 1;
                        reader.last_deadline_handle = hash;
                        reader.instance_deadline_event_ns.put(self.gpa, hash, now) catch {};
                        notifyReaderStatus(reader, .requested_deadline_missed);
                    }
                }
                continue;
            }
            if (reader.last_receive_ns == 0) continue;
            if (now - reader.last_receive_ns > deadline_ns and now - reader.last_deadline_event_ns >= deadline_ns) {
                reader.deadline_missed += 1;
                reader.last_deadline_handle = [_]u8{0} ** 16;
                reader.last_deadline_event_ns = now;
                notifyReaderStatus(reader, .requested_deadline_missed);
            }
        }
    }

    fn pruneExpiredLocked(self: *Participant, now: i64) void {
        for (self.writers.items) |writer| {
            if (writer.qos.lifespan.isInfinite()) continue;
            const lifespan_ns = writer.qos.lifespan.toNanos();
            if (lifespan_ns <= 0) continue;
            var i: usize = writer.history_head;
            while (i < writer.history.items.len) {
                const sample = writer.history.items[i];
                if (now - sample.timestamp_ns > lifespan_ns) {
                    const old = writer.history.orderedRemove(i);
                    if (i < writer.release_cursor) writer.release_cursor -= 1;
                    writer.inflight_bytes -|= old.payload.len;
                    self.releaseHistoryPayload(writer, old.payload, old.history_chunk);
                    if (old.inline_qos) |qos_bytes| self.gpa.free(qos_bytes);
                } else {
                    i += 1;
                }
            }
        }
        self.pruneExpiredFragmentsLocked(now);
    }

    /// Abandon fragment assemblies that stopped receiving fragments. Without
    /// this a lossy or stalled sender leaves one sample-sized buffer per
    /// partially received sample in the map forever.
    fn pruneExpiredFragmentsLocked(self: *Participant, now: i64) void {
        var expired: [64]FragKey = undefined;
        var count: usize = 0;
        var it = self.fragments.iterator();
        while (it.next()) |entry| {
            const reliable = if (self.remote_endpoints.get(entry.key_ptr.writer)) |endpoint|
                endpoint.reliability == .reliable
            else
                false;
            const window = if (reliable) FRAGMENT_EXPIRY_RELIABLE_NS else FRAGMENT_EXPIRY_NS;
            if (now - entry.value_ptr.last_seen_ns > window and count < expired.len) {
                expired[count] = entry.key_ptr.*;
                count += 1;
            }
        }
        for (expired[0..count]) |key| {
            if (self.fragments.fetchRemove(key)) |removed| {
                self.releaseFragmentAssemblyLocked(removed.value);
            }
        }
    }

    /// Track a newly discovered peer in every SEDP writer so its
    /// unacknowledged history is retained until the peer catches up.
    /// The participant mutex must be held.
    fn registerSedpPeerLocked(self: *Participant, prefix: types.GuidPrefix) void {
        const states = [_]*SedpWriterState{
            &self.sedp_pub,
            &self.sedp_sub,
            &self.sedp_pub_secure,
            &self.sedp_sub_secure,
        };
        for (states) |state| state.peer_acks.put(self.gpa, prefix, 0) catch {};
    }

    /// Forget a departed peer's SEDP acknowledgement watermark.
    /// The participant mutex must be held.
    fn forgetSedpPeerLocked(self: *Participant, prefix: types.GuidPrefix) void {
        const states = [_]*SedpWriterState{
            &self.sedp_pub,
            &self.sedp_sub,
            &self.sedp_pub_secure,
            &self.sedp_sub_secure,
        };
        for (states) |state| _ = state.peer_acks.remove(prefix);
    }

    /// Whether any known peer still needs samples this writer holds.
    /// The participant mutex must be held.
    fn sedpUnacked(state: *const SedpWriterState) bool {
        const last = state.next_sn - 1;
        if (state.peer_acks.count() == 0) return last > state.acked_through;
        var it = state.peer_acks.valueIterator();
        while (it.next()) |ack| {
            if (ack.* < last) return true;
        }
        return false;
    }

    fn sendPeriodicHeartbeats(self: *Participant, now: i64) void {
        var writer_stack: [16]*LocalWriter = undefined;
        var writer_heap: ?[]*LocalWriter = null;
        defer if (writer_heap) |buf| self.gpa.free(buf);
        var writer_count: usize = 0;
        self.mutex.lock();
        self.pruneExpiredLocked(now);
        self.checkDeadlinesLocked(now);
        self.checkLivelinessLocked(now);
        for (self.writers.items) |writer| {
            if (!writer.qos.isReliable() or writer.matched.items.len == 0) continue;
            var need = false;
            for (writer.matched.items) |reader| {
                if (reader.reliable and reader.acked_through < writer.next_sn - 1) {
                    need = true;
                    break;
                }
            }
            if (!need) continue;
            if (now - writer.last_heartbeat_ns < 100 * std.time.ns_per_ms) continue;
            writer.last_heartbeat_ns = now;
            if (writer_count < writer_stack.len) {
                writer_stack[writer_count] = writer;
                writer_count += 1;
            } else if (writer_heap == null) {
                const buf = self.gpa.alloc(*LocalWriter, writer_stack.len * 2) catch continue;
                @memcpy(buf[0..writer_stack.len], writer_stack[0..]);
                writer_heap = buf;
                buf[writer_stack.len] = writer;
                writer_count += 1;
            } else if (writer_count < writer_heap.?.len) {
                writer_heap.?[writer_count] = writer;
                writer_count += 1;
            } else {
                const grown = self.gpa.realloc(writer_heap.?, writer_heap.?.len * 2) catch continue;
                writer_heap = grown;
                grown[writer_count] = writer;
                writer_count += 1;
            }
        }
        self.mutex.unlock();
        const writers: []*LocalWriter = if (writer_heap) |buf| buf[0..writer_count] else writer_stack[0..writer_count];
        for (writers) |writer| {
            for (writer.matched.items) |reader| {
                if (!reader.reliable or reader.acked_through >= writer.next_sn - 1) continue;
                const locator = reader.locator orelse continue;
                const dest = self.addressForLocator(locator) orelse continue;
                self.sendUserHeartbeat(
                    dest,
                    reader.guid.prefix,
                    writer,
                    reader.guid.entity,
                    reader.protected,
                ) catch {};
            }
        }

        var sedp_heartbeats = [_]bool{false} ** 4;
        self.mutex.lock();
        const sedp_states = [_]*SedpWriterState{
            &self.sedp_pub,
            &self.sedp_sub,
            &self.sedp_pub_secure,
            &self.sedp_sub_secure,
        };
        for (sedp_states, 0..) |state, index| {
            if (state.samples.items.len == 0) continue;
            const unacked = sedpUnacked(state);
            const interval = if (unacked) SEDP_HEARTBEAT_INTERVAL_NS else SEDP_KEEPALIVE_INTERVAL_NS;
            if (now - state.last_heartbeat_ns < interval) continue;
            state.last_heartbeat_ns = now;
            sedp_heartbeats[index] = true;
        }
        self.mutex.unlock();
        if (sedp_heartbeats[0] or sedp_heartbeats[1] or sedp_heartbeats[2] or sedp_heartbeats[3]) {
            const dests = self.collectSedpDestinationsAlloc() catch return;
            defer self.gpa.free(dests);
            for (dests) |dest| {
                if (sedp_heartbeats[0]) self.sendSedpHeartbeat(dest.addr, dest.prefix, &self.sedp_pub) catch {};
                if (sedp_heartbeats[1]) self.sendSedpHeartbeat(dest.addr, dest.prefix, &self.sedp_sub) catch {};
                if (self.peerAuthenticated(dest.prefix)) {
                    if (sedp_heartbeats[2]) self.sendSedpHeartbeat(dest.addr, dest.prefix, &self.sedp_pub_secure) catch {};
                    if (sedp_heartbeats[3]) self.sendSedpHeartbeat(dest.addr, dest.prefix, &self.sedp_sub_secure) catch {};
                }
            }
        }
    }

    /// Remove one remote endpoint and every matched entry that refers to it.
    /// The participant mutex must be held.
    fn removeRemoteEndpointLocked(self: *Participant, guid: types.Guid) bool {
        const removed = self.remote_endpoints.fetchRemove(guid) orelse return false;
        var record = removed.value;
        self.unindexRemoteEndpointLocked(guid, record.kind, record.topic_name);
        self.clearEndpointCache();
        if (record.ack_deferred) _ = self.deferred_acks.fetchSub(1, .monotonic);
        for (self.readers.items) |reader| {
            reader.coherent.dropWriter(self.gpa, guid);
            reader.ordered.dropWriter(self.gpa, guid);
        }
        for (self.subscribers.items) |subscriber| {
            subscriber.dropGroupWriterLocked(guid);
        }
        for (self.writers.items) |writer| {
            var i: usize = 0;
            while (i < writer.matched.items.len) {
                if (writer.matched.items[i].guid.eql(guid)) {
                    self.removeMatchedReaderLocked(writer, i);
                    notifyWriterFilter(writer, guid, null);
                    if (writer.retired and writer.matched.items.len == 0) {
                        writer.retired_at_ns = types.monotonicNanos();
                    }
                    writer.matched_last_handle = guid.toBytes();
                    notifyWriterStatus(writer, .publication_matched);
                } else {
                    i += 1;
                }
            }
            _ = removeGuid(&writer.incompatible, guid);
        }
        for (self.readers.items) |reader| {
            var i: usize = 0;
            while (i < reader.matched.items.len) {
                if (reader.matched.items[i].guid.eql(guid)) {
                    _ = reader.matched.orderedRemove(i);
                    self.bumpReaderBypassEpoch();
                    reader.matched_last_handle = guid.toBytes();
                    reader.liveliness_changed += 1;
                    if (reader.liveliness_alive > 0) reader.liveliness_alive -= 1;
                    reader.liveliness_not_alive += 1;
                    notifyReaderStatus(reader, .subscription_matched);
                    notifyReaderStatus(reader, .liveliness_changed);
                } else {
                    i += 1;
                }
            }
            _ = removeGuid(&reader.incompatible, guid);
        }
        self.notifyBuiltinEndpointLocked(&record, false);
        self.removeTopicEndpointLocked(record.topic_name);
        record.deinit(self.gpa);
        return true;
    }

    fn removeEndpointsForParticipantLocked(self: *Participant, prefix: types.GuidPrefix) void {
        self.forgetSedpPeerLocked(prefix);
        var remove_guids: std.ArrayListUnmanaged(types.Guid) = .empty;
        defer remove_guids.deinit(self.gpa);
        var ep_it = self.remote_endpoints.iterator();
        while (ep_it.next()) |entry| {
            if (entry.key_ptr.prefix.eql(prefix)) {
                remove_guids.append(self.gpa, entry.key_ptr.*) catch break;
            }
        }
        for (remove_guids.items) |guid| {
            _ = self.removeRemoteEndpointLocked(guid);
        }
        for (self.writers.items) |writer| {
            var i: usize = 0;
            while (i < writer.matched.items.len) {
                if (writer.matched.items[i].guid.prefix.eql(prefix)) {
                    notifyWriterFilter(writer, writer.matched.items[i].guid, null);
                    self.removeMatchedReaderLocked(writer, i);
                    if (writer.retired and writer.matched.items.len == 0) {
                        writer.retired_at_ns = types.monotonicNanos();
                    }
                    notifyWriterStatus(writer, .publication_matched);
                } else {
                    i += 1;
                }
            }
            i = 0;
            while (i < writer.incompatible.items.len) {
                if (writer.incompatible.items[i].prefix.eql(prefix)) {
                    _ = writer.incompatible.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }
        for (self.readers.items) |reader| {
            var i: usize = 0;
            while (i < reader.matched.items.len) {
                if (reader.matched.items[i].guid.prefix.eql(prefix)) {
                    _ = reader.matched.orderedRemove(i);
                    self.bumpReaderBypassEpoch();
                    reader.liveliness_changed += 1;
                    if (reader.liveliness_alive > 0) reader.liveliness_alive -= 1;
                    reader.liveliness_not_alive += 1;
                    notifyReaderStatus(reader, .subscription_matched);
                    notifyReaderStatus(reader, .liveliness_changed);
                } else {
                    i += 1;
                }
            }
            i = 0;
            while (i < reader.incompatible.items.len) {
                if (reader.incompatible.items[i].prefix.eql(prefix)) {
                    _ = reader.incompatible.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }
        var sedp_it = self.sedp_readers.iterator();
        var sedp_remove: [64]types.Guid = undefined;
        var sedp_count: usize = 0;
        while (sedp_it.next()) |entry| {
            if (entry.key_ptr.prefix.eql(prefix) and sedp_count < sedp_remove.len) {
                sedp_remove[sedp_count] = entry.key_ptr.*;
                sedp_count += 1;
            }
        }
        for (sedp_remove[0..sedp_count]) |guid| _ = self.sedp_readers.remove(guid);

        var spdp_it = self.spdp_readers.iterator();
        var spdp_remove: [64]types.Guid = undefined;
        var spdp_count: usize = 0;
        while (spdp_it.next()) |entry| {
            if (entry.key_ptr.prefix.eql(prefix) and spdp_count < spdp_remove.len) {
                spdp_remove[spdp_count] = entry.key_ptr.*;
                spdp_count += 1;
            }
        }
        for (spdp_remove[0..spdp_count]) |guid| _ = self.spdp_readers.remove(guid);

        var frag_it = self.fragments.iterator();
        var frag_remove: [64]FragKey = undefined;
        var frag_count: usize = 0;
        while (frag_it.next()) |entry| {
            if (entry.key_ptr.writer.prefix.eql(prefix) and frag_count < frag_remove.len) {
                frag_remove[frag_count] = entry.key_ptr.*;
                frag_count += 1;
            }
        }
        for (frag_remove[0..frag_count]) |key| {
            if (self.fragments.fetchRemove(key)) |removed| {
                self.releaseFragmentAssemblyLocked(removed.value);
            }
        }
    }

    fn expireLeases(self: *Participant, now: i64) void {
        var expired: [MAX_EXPIRED_PER_PASS]types.GuidPrefix = undefined;
        var expired_count: usize = 0;

        self.mutex.lock();
        var it = self.participants.iterator();
        while (it.next()) |entry| {
            const lease_ns = entry.value_ptr.lease_duration.toNanos();
            const effective = if (lease_ns > 0) lease_ns else self.lease_ns;
            if (now - entry.value_ptr.last_seen_ns > effective) {
                if (expired_count < MAX_EXPIRED_PER_PASS) {
                    expired[expired_count] = entry.key_ptr.*;
                    expired_count += 1;
                }
            }
        }
        var expired_infos: [MAX_EXPIRED_PER_PASS]ParticipantDiscoveryInfo = undefined;
        var expired_info_count: usize = 0;
        var i: usize = 0;
        while (i < expired_count) : (i += 1) {
            if (self.participants.getPtr(expired[i])) |peer| {
                if (expired_info_count < expired_infos.len) {
                    expired_infos[expired_info_count] = discoveryInfo(peer, false);
                    expired_info_count += 1;
                }
                self.notifyBuiltinParticipantLocked(peer, false);
            }
            self.removeEndpointsForParticipantLocked(expired[i]);
            self.dropParticipantPropertiesLocked(expired[i]);
            _ = self.participants.remove(expired[i]);
            if (self.security) |*security| security.dropPeer(expired[i]);
        }
        self.mutex.unlock();
        for (expired_infos[0..expired_info_count]) |info| self.notifyParticipantDiscovery(info);
    }

    /// Deduplicated extra IPv4 interfaces from the configuration, excluding
    /// 0.0.0.0 and the primary `local_ip`. The result points into `out`.
    fn parseEndpointIpcCapability(endpoint: *const EndpointRecord, name: []const u8) ?ipc_capability_mod.Capability {
        const value = endpoint.properties.find(name) orelse return null;
        return ipc_capability_mod.Capability.parse(value);
    }

    fn localReaderIpcReady(self: *Participant, writer: *LocalWriter, reader: MatchedReader) bool {
        if (reader.in_process) return true;
        if (reader.protected) return false;
        const locator = reader.locator orelse return false;
        if (!self.isLocalLocator(locator)) return false;
        const capability = reader.ipc_capability orelse return false;
        const bus = self.local_bus orelse return false;
        if (!self.reactorRunning()) return bus.readerReadyUnlocked(writer, capability);
        return bus.readerReady(writer, capability);
    }

    fn refreshWriterIpcRoutesLocked(self: *Participant, writer: *LocalWriter) void {
        var rtps_count: u32 = 0;
        for (writer.matched.items) |reader| {
            if (!self.localReaderIpcReady(writer, reader)) rtps_count += 1;
        }
        writer.remote_matched = rtps_count;
    }

    fn refreshReaderIpcRoutesLocked(self: *Participant, reader: *LocalReader) void {
        var rtps_count: u32 = 0;
        for (reader.matched.items) |writer| {
            if (writer.in_process) continue;
            const bus = self.local_bus;
            const ready = if (bus != null and writer.ipc_capability != null and !writer.protected)
                bus.?.writerReady(reader, writer.ipc_capability.?)
            else
                false;
            if (!ready) rtps_count += 1;
        }
        reader.remote_matched.store(rtps_count, .release);
    }

    /// True when a matched reader's locator is on this host. Such readers
    /// receive user data through the local IPC fast path instead of UDP/TCP.
    fn isLocalLocator(self: *Participant, locator: types.Locator) bool {
        switch (locator.kind) {
            types.Locator.kind_udp_v4, types.Locator.kind_tcp_v4 => {
                const ip = [4]u8{
                    locator.address[12],
                    locator.address[13],
                    locator.address[14],
                    locator.address[15],
                };
                if (ip[0] == 127) return true;
                if (std.mem.eql(u8, &ip, &self.local_ip)) return true;
                var extra_buf: [spdp.max_extra_locators][4]u8 = undefined;
                for (self.extraInterfaceIps(&extra_buf)) |extra| {
                    if (std.mem.eql(u8, &ip, &extra)) return true;
                }
            },
            types.Locator.kind_udp_v6, types.Locator.kind_tcp_v6 => {
                if (std.mem.eql(u8, &locator.address, &self.local_ip6)) return true;
                var loopback = [_]u8{0} ** 16;
                loopback[15] = 1;
                if (std.mem.eql(u8, &locator.address, &loopback)) return true;
            },
            else => {},
        }
        return false;
    }

    fn extraInterfaceIps(self: *const Participant, out: *[spdp.max_extra_locators][4]u8) []const [4]u8 {
        var count: usize = 0;
        for (self.config.interface_ips) |ip| {
            if (ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0) continue;
            if (std.mem.eql(u8, &ip, &self.local_ip)) continue;
            var duplicate = false;
            for (out[0..count]) |seen| {
                if (std.mem.eql(u8, &ip, &seen)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            if (count == out.len) break;
            out[count] = ip;
            count += 1;
        }
        return out[0..count];
    }

    /// Choose the advertised IPv4 locator most likely reachable from this
    /// host: the packet source address, then the source /24, then a /24 that
    /// matches one of the local interfaces.
    fn preferredPeerLocator(
        self: *const Participant,
        locators: []const types.Locator,
        source: ?transport.Address,
        fallback: ?types.Locator,
    ) ?types.Locator {
        if (source) |src| {
            if (src.family == .v4 and src.kind == .udp) {
                for (locators) |locator| {
                    const ip = locator.ip4() orelse continue;
                    if (std.mem.eql(u8, &ip, &src.ip)) return locator;
                }
                for (locators) |locator| {
                    const ip = locator.ip4() orelse continue;
                    if (sameSubnet24(ip, src.ip)) return locator;
                }
            }
        }
        var extra_buf: [spdp.max_extra_locators][4]u8 = undefined;
        const extra_ips = self.extraInterfaceIps(&extra_buf);
        for (locators) |locator| {
            const ip = locator.ip4() orelse continue;
            if (sameSubnet24(ip, self.local_ip)) return locator;
            for (extra_ips) |local| {
                if (sameSubnet24(ip, local)) return locator;
            }
        }
        return fallback;
    }

    fn sameSubnet24(a: [4]u8, b: [4]u8) bool {
        if (a[0] == 0 and a[1] == 0 and a[2] == 0) return false;
        return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
    }

    /// GUID prefix of the Discovery Server at `index`. FastDDS derives it from
    /// the server's position in the server list: 44.53.<id>.5f.45.50.52.4f.
    /// 53.49.4d.41. An explicit per-server prefix, or the legacy single
    /// `discovery_server_guid_prefix` override, takes precedence.
    fn discoveryServerPrefixAt(self: *const Participant, index: usize) types.GuidPrefix {
        if (index < self.config.discovery_server_prefixes.len) {
            return self.config.discovery_server_prefixes[index];
        }
        if (self.config.discovery_server_guid_prefix) |prefix| return prefix;
        return discoveryServerPrefixForId(@truncate(index));
    }

    /// Configured server address for `prefix`, if `prefix` is the GUID prefix
    /// of one of the Discovery Servers this participant is a client of.
    /// Discovery traffic addressed to the server must go to its listening
    /// locator rather than the (ephemeral) source port it happened to send
    /// from.
    fn discoveryServerAddress(self: *const Participant, prefix: types.GuidPrefix) ?transport.Address {
        for (self.config.discovery_servers, 0..) |server, i| {
            if (prefix.eql(self.discoveryServerPrefixAt(i))) return server;
        }
        return null;
    }

    fn advertisedVendorId(self: *const Participant) [2]u8 {
        if (self.config.vendor_id) |id| return id;
        // The FastDDS Discovery Server protocol is an eProsima extension:
        // servers reject other vendors and clients expect the server's id.
        if (self.config.discovery_servers.len != 0 or self.config.discovery_server_mode) {
            return .{ 0x01, 0x0f };
        }
        return types.VENDOR_ID;
    }

    fn participantInfo(self: *Participant) spdp.ParticipantInfo {
        const fastdds = self.config.tcp_dialect == .fastdds;
        // A FastDDS discovery server reached over TCP uses its TCP listening
        // port as the logical port as well; that is how FastDDS encodes a
        // `TCPv4:[address]:port` server locator.
        const meta_tcp = if (self.ds_server != null and fastdds)
            (if (self.tcp) |*tcp|
                types.Locator.tcpV4Ports(self.local_ip, tcp.listen_port, tcp.listen_port)
            else
                null)
        else
            self.tcpLocator(self.ports.unicast_metatraffic);
        const user_tcp = self.tcpLocator(self.ports.unicast_user);
        const udp_enabled = !self.config.tcp_only;
        // FastDDS LARGE_DATA uses UDP only to bootstrap discovery; user data
        // and SEDP run over TCP. Advertising UDP unicast locators would let
        // the peer bypass the TCP path, so they are omitted in that mode.
        const udp_unicast_enabled = udp_enabled and !fastdds;
        const multicast_enabled = udp_enabled and self.config.multicast;
        var extra_ips_buf: [spdp.max_extra_locators][4]u8 = undefined;
        const extra_ips = self.extraInterfaceIps(&extra_ips_buf);
        var meta_extra = [_]?types.Locator{null} ** spdp.max_extra_locators;
        var user_extra = [_]?types.Locator{null} ** spdp.max_extra_locators;
        if (udp_unicast_enabled) {
            for (extra_ips, 0..) |ip, i| {
                meta_extra[i] = types.Locator.udpV4(ip, self.ports.unicast_metatraffic);
                user_extra[i] = types.Locator.udpV4(ip, self.ports.unicast_user);
            }
        }
        return .{
            .guid_prefix = self.guid_prefix,
            .lease_duration = types.Duration.fromNanos(self.lease_ns),
            .builtin_endpoints = parameter.DEFAULT_BUILTIN_ENDPOINTS |
                (if (self.security != null) parameter.SECURITY_BUILTIN_ENDPOINTS else 0),
            .metatraffic_unicast = if (udp_unicast_enabled)
                types.Locator.udpV4(self.local_ip, self.ports.unicast_metatraffic)
            else
                null,
            .metatraffic_unicast_extra = meta_extra,
            .metatraffic_unicast_v6 = if (self.ipv6_enabled and !fastdds)
                types.Locator.udpV6(self.local_ip6, self.ports.unicast_metatraffic)
            else
                null,
            .metatraffic_unicast_tcp = meta_tcp,
            .metatraffic_multicast = if (multicast_enabled)
                types.Locator.udpV4(transport.DEFAULT_MULTICAST_GROUP, self.ports.multicast_metatraffic)
            else
                null,
            .metatraffic_multicast_v6 = if (self.meta_mc6.fd >= 0)
                types.Locator.udpV6(transport.DEFAULT_MULTICAST_GROUP_V6, self.ports.multicast_metatraffic)
            else
                null,
            .default_unicast = if (udp_unicast_enabled)
                types.Locator.udpV4(self.local_ip, self.ports.unicast_user)
            else
                null,
            .default_unicast_extra = user_extra,
            .default_unicast_v6 = if (self.ipv6_enabled and !fastdds)
                types.Locator.udpV6(self.local_ip6, self.ports.unicast_user)
            else
                null,
            .default_unicast_tcp = user_tcp,
            .default_multicast = if (multicast_enabled and !fastdds)
                types.Locator.udpV4(transport.DEFAULT_MULTICAST_GROUP, self.ports.multicast_user)
            else
                null,
            .default_multicast_v6 = if (self.user_mc6.fd >= 0)
                types.Locator.udpV6(transport.DEFAULT_MULTICAST_GROUP_V6, self.ports.multicast_user)
            else
                null,
            .name = self.name_buf[0..self.name_len],
            .domain_id = self.config.domain_id,
            .domain_tag = self.config.domain_tag,
            .user_data = self.config.user_data,
            .vendor_id = self.advertisedVendorId(),
            .properties = if (self.discovery_properties) |props|
                property.Set{ .properties = props, .binary_properties = self.config.properties.binary_properties }
            else
                self.config.properties,
            .identity_token = if (self.security) |*security| security.identityToken() else "",
            .permissions_token = if (self.security) |*security| security.permissionsToken() else "",
            .security_info = if (self.security != null)
                self.governance.participantSecurityInfo(self.config.domain_id)
            else
                null,
        };
    }

    fn announce(self: *Participant) Error!void {
        if (self.ds_server != null) {
            // A discovery server does not announce on the domain; it replies
            // to clients that contact it. `Server.tick` refreshes its own
            // DATA(p) towards known clients.
            self.last_announce_ns = types.monotonicNanos();
            return;
        }
        self.payload_buf.clearRetainingCapacity();
        // The property and user-data slices are replaced and freed by
        // setParticipantQos, so encode the SPDP payload while holding the
        // mutex that protects them.
        self.mutex.lock();
        const encoded = spdp.writeParticipantData(self.gpa, &self.payload_buf, self.participantInfo());
        self.mutex.unlock();
        try encoded;
        if (self.config.discovery_servers.len != 0) {
            // Discovery Server client: unicast to every server with that
            // server's GUID prefix in INFO_DST; every server sees the same
            // sequence number so reliable readers do not observe gaps.
            for (self.config.discovery_servers, 0..) |server, i| {
                self.sendSpdpToServer(server, self.discoveryServerPrefixAt(i), self.spdp_sn) catch {};
            }
            self.spdp_sn = self.spdp_sn.add(1);
        } else if (!self.config.tcp_only and (self.config.multicast or self.config.multicast_v6)) {
            try self.sendSpdp(null);
        }
        for (self.config.initial_peers) |peer| {
            self.sendSpdp(peer) catch {};
        }
        // TCP peers that only have a stream locator do not see the multicast
        // announcement, so refresh them explicitly.
        var tcp_dests: [64]transport.Address = undefined;
        var tcp_count: usize = 0;
        self.mutex.lock();
        var it = self.participants.valueIterator();
        while (it.next()) |peer| {
            if (tcp_count == tcp_dests.len) break;
            if (peer.metatraffic_unicast != null or peer.metatraffic_unicast_v6 != null) continue;
            if (peer.metatraffic_unicast_tcp) |locator| {
                if (self.addressForLocator(locator)) |addr| {
                    tcp_dests[tcp_count] = addr;
                    tcp_count += 1;
                }
            }
        }
        self.mutex.unlock();
        for (tcp_dests[0..tcp_count]) |dest| {
            self.sendSpdp(dest) catch {};
        }
        self.last_announce_ns = types.monotonicNanos();
    }

    fn announceToLocator(self: *Participant, locator: types.Locator) Error!void {
        const dest = self.addressForLocator(locator) orelse return;
        try self.sendSpdp(dest);
    }

    fn sendSpdp(self: *Participant, dest: ?transport.Address) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(
            types.EntityId.unknown,
            types.EntityId.spdp_writer,
            self.spdp_sn,
            null,
            self.payload_buf.items,
            false,
        );
        self.spdp_sn = self.spdp_sn.add(1);
        if (dest) |target| {
            if (target.kind == .tcp) {
                const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
                try tcp.send(target, self.tx_buf.items);
            } else if (target.family == .v6) {
                const socket = if (self.meta_uc6.fd >= 0) self.meta_uc6 else self.meta_mc6;
                if (socket.fd < 0) return error.SocketFailed;
                try socket.sendTo(target, self.tx_buf.items);
            } else {
                try self.meta_uc.sendTo(target, self.tx_buf.items);
            }
            return;
        }
        // Multicast announcements are best-effort: a host may have IPv4,
        // IPv6, or both, and a failure on one family must not suppress the
        // other.
        if (self.config.multicast and self.meta_uc.fd >= 0) {
            const v4 = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_metatraffic,
            };
            var extra_ips_buf: [spdp.max_extra_locators][4]u8 = undefined;
            const extra_ips = self.extraInterfaceIps(&extra_ips_buf);
            self.meta_uc.setMulticastInterface(self.local_ip);
            self.meta_uc.sendTo(v4, self.tx_buf.items) catch {};
            // Announce on every configured interface so peers on secondary
            // subnets discover this participant without initial peers.
            for (extra_ips) |ip| {
                self.meta_uc.setMulticastInterface(ip);
                self.meta_uc.sendTo(v4, self.tx_buf.items) catch {};
            }
            if (extra_ips.len != 0) self.meta_uc.setMulticastInterface(self.local_ip);
        }
        if (self.meta_mc6.fd >= 0) {
            const v6 = transport.Address{
                .family = .v6,
                .ip6 = transport.DEFAULT_MULTICAST_GROUP_V6,
                .port = self.ports.multicast_metatraffic,
                .scope_id = self.ipv6_interface_index,
            };
            self.meta_mc6.sendTo(v6, self.tx_buf.items) catch {};
        }
    }

    /// Send the participant data to a FastDDS Discovery Server. The message
    /// carries the server prefix in INFO_DST and a heartbeat for the server's
    /// reliable SPDP reader.
    fn sendSpdpToServer(
        self: *Participant,
        server: transport.Address,
        server_prefix: types.GuidPrefix,
        sn: types.SequenceNumber,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(server_prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        // FastDDS tags SPDP with the writer's sample identity in inline QoS;
        // its server rejects changes without one.
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        try addRelatedIdentity(&qb, .{
            .writer_guid = types.Guid.init(self.guid_prefix, types.EntityId.spdp_writer),
            .sequence_number = sn,
        });
        try qb.addSentinel();
        try builder.addData(
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            sn,
            qos_buf.items,
            self.payload_buf.items,
            false,
        );
        try builder.addHeartbeat(
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            types.SequenceNumber.fromI64(1),
            sn,
            @import("../rtps/count.zig").advance(&self.spdp_server_heartbeat_count),
            true,
            false,
        );
        if (server.kind == .tcp) {
            const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
            try tcp.send(server, self.tx_buf.items);
        } else if (server.family == .v6) {
            const socket = if (self.meta_uc6.fd >= 0) self.meta_uc6 else self.meta_mc6;
            if (socket.fd < 0) return error.SocketFailed;
            try socket.sendTo(server, self.tx_buf.items);
        } else {
            try self.meta_uc.sendTo(server, self.tx_buf.items);
        }
    }

    /// Send a participant disposal to one FastDDS Discovery Server, addressed
    /// to that server's GUID prefix.
    fn sendSpdpDisposeToServer(
        self: *Participant,
        server: transport.Address,
        server_prefix: types.GuidPrefix,
    ) Error!void {
        self.send_lock.lock();
        defer self.send_lock.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
        try builder.addInfoDst(server_prefix);
        try builder.addInfoTimestamp(types.Timestamp.now());
        try builder.addData(
            types.EntityId.spdp_reader,
            types.EntityId.spdp_writer,
            self.spdp_sn,
            self.qos_buf.items,
            self.payload_buf.items,
            true,
        );
        if (server.kind == .tcp) {
            const tcp = if (self.tcp) |*t| t else return error.SocketFailed;
            try tcp.send(server, self.tx_buf.items);
        } else if (server.family == .v6) {
            const socket = if (self.meta_uc6.fd >= 0) self.meta_uc6 else self.meta_mc6;
            if (socket.fd < 0) return error.SocketFailed;
            try socket.sendTo(server, self.tx_buf.items);
        } else {
            try self.meta_uc.sendTo(server, self.tx_buf.items);
        }
    }

    /// Send the participant data on the builtin secure SPDP writer
    /// (DCPSParticipantsSecure). The submessage is protected with the
    /// discovery protection kind and unicast to an authenticated peer.
    fn sendSecureSpdp(self: *Participant, peer_prefix: types.GuidPrefix) void {
        if (self.spdp_secure_writer == null) return;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        spdp.writeParticipantData(self.gpa, &payload, self.participantInfo()) catch return;
        self.sendSecureSpdpSample(peer_prefix, null, payload.items, false);
    }

    fn sendSecureSpdpSample(
        self: *Participant,
        peer_prefix: types.GuidPrefix,
        inline_qos: ?[]const u8,
        payload: []const u8,
        key: bool,
    ) void {
        const state = if (self.spdp_secure_writer) |*writer_state| writer_state else return;
        if (state.message_ctx == null) return;

        var receiver: ?security_endpoint.ReceiverMaterial = null;
        if (self.discoveryOriginAuthenticated()) {
            self.mutex.lock();
            receiver = builtinReceiverMaterialLocked(&self.spdp_secure_origin_keys, peer_prefix);
            self.mutex.unlock();
        }

        self.mutex.lock();
        const sn = self.spdp_secure_sn;
        self.spdp_secure_sn = self.spdp_secure_sn.add(1);
        const heartbeat_count = @import("../rtps/count.zig").advance(&self.spdp_secure_heartbeat_count);
        self.mutex.unlock();

        var prng = osRandom();
        var sub_buf: std.ArrayList(u8) = .empty;
        defer sub_buf.deinit(self.gpa);
        var sub = wire.Builder.initSubmessages(self.gpa, &sub_buf, .little) catch return;
        sub.addData(
            types.EntityId.spdp_secure_reader,
            types.EntityId.spdp_secure_writer,
            sn,
            inline_qos,
            payload,
            key,
        ) catch return;
        const protected_data = security_endpoint.protectWithKeyMaterialAndReceiver(
            self.gpa,
            &state.message,
            receiver,
            sub_buf.items,
            prng.random(),
        ) catch return;
        defer self.gpa.free(protected_data);

        // Only the latest sample is retained, so the heartbeat advertises a
        // single available sequence number (first == last == sn).
        var heartbeat_buf: std.ArrayList(u8) = .empty;
        defer heartbeat_buf.deinit(self.gpa);
        var heartbeat = wire.Builder.initSubmessages(self.gpa, &heartbeat_buf, .little) catch return;
        heartbeat.addHeartbeat(
            types.EntityId.spdp_secure_reader,
            types.EntityId.spdp_secure_writer,
            sn,
            sn,
            heartbeat_count,
            false,
            false,
        ) catch return;
        const protected_heartbeat = security_endpoint.protectWithKeyMaterialAndReceiver(
            self.gpa,
            &state.message,
            receiver,
            heartbeat_buf.items,
            prng.random(),
        ) catch return;
        defer self.gpa.free(protected_heartbeat);

        const dest = self.securityPeerAddress(peer_prefix) orelse return;
        var msg_buf: std.ArrayList(u8) = .empty;
        defer msg_buf.deinit(self.gpa);
        var builder = wire.Builder.init(self.gpa, &msg_buf, self.guid_prefix, .little) catch return;
        builder.addInfoDst(peer_prefix) catch return;
        builder.addInfoTimestamp(types.Timestamp.now()) catch return;
        msg_buf.appendSlice(self.gpa, protected_data) catch return;
        msg_buf.appendSlice(self.gpa, protected_heartbeat) catch return;
        self.transmit(self.metaSocketFor(dest), dest, peer_prefix, msg_buf.items, true) catch return;
        self.mutex.lock();
        self.spdp_secure_tx_count +%= 1;
        self.mutex.unlock();
    }

    /// Announce participant deletion on the secure SPDP writer. The
    /// DDS-Security specification requires participant deletion to be sent
    /// over DCPSParticipantsSecure.
    fn sendSecureSpdpDispose(self: *Participant) void {
        if (self.spdp_secure_writer == null) return;

        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        var qb = parameter.Builder.init(self.gpa, &qos_buf, .little);
        qb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(3)) catch return;
        qb.addGuid(parameter.PID_KEY_HASH, types.Guid.init(self.guid_prefix, types.EntityId.participant)) catch return;
        qb.addSentinel() catch return;

        var payload_buf: std.ArrayList(u8) = .empty;
        defer payload_buf.deinit(self.gpa);
        _ = cdr.beginEncapsulated(self.gpa, &payload_buf, .pl_cdr_le) catch return;
        var key_params = parameter.Builder.init(self.gpa, &payload_buf, .little);
        key_params.addGuid(
            parameter.PID_PARTICIPANT_GUID,
            types.Guid.init(self.guid_prefix, types.EntityId.participant),
        ) catch return;
        key_params.addSentinel() catch return;

        var peers: [32]types.GuidPrefix = undefined;
        var count: usize = 0;
        self.mutex.lock();
        var it = self.participants.iterator();
        while (it.next()) |entry| {
            if (count >= peers.len) break;
            peers[count] = entry.key_ptr.*;
            count += 1;
        }
        self.mutex.unlock();

        for (peers[0..count]) |peer_prefix| {
            const security = if (self.security) |*context| context else return;
            if (!security.isAuthenticated(peer_prefix)) continue;
            self.sendSecureSpdpSample(peer_prefix, qos_buf.items, payload_buf.items, true);
        }
    }

    fn announceDispose(self: *Participant) Error!void {
        if (self.meta_uc.fd < 0) return;
        // Inline QoS with PID_STATUS_INFO disposed|unregistered.
        self.qos_buf.clearRetainingCapacity();
        var qb = parameter.Builder.init(self.gpa, &self.qos_buf, .little);
        try qb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(3));
        try qb.addGuid(parameter.PID_KEY_HASH, types.Guid.init(self.guid_prefix, types.EntityId.participant));
        try qb.addSentinel();

        // SPDP is a parameter-list type: its key payload is a PL_CDR
        // ParameterList containing PID_PARTICIPANT_GUID, not a plain CDR GUID.
        self.payload_buf.clearRetainingCapacity();
        _ = try cdr.beginEncapsulated(self.gpa, &self.payload_buf, .pl_cdr_le);
        var key_params = parameter.Builder.init(self.gpa, &self.payload_buf, .little);
        try key_params.addGuid(
            parameter.PID_PARTICIPANT_GUID,
            types.Guid.init(self.guid_prefix, types.EntityId.participant),
        );
        try key_params.addSentinel();

        if (self.config.discovery_servers.len != 0) {
            // Report the disposal to every discovery server so each removes
            // the participant from its clients immediately instead of waiting
            // for the lease to expire.
            for (self.config.discovery_servers, 0..) |server, i| {
                self.sendSpdpDisposeToServer(server, self.discoveryServerPrefixAt(i)) catch {};
            }
            self.sendSecureSpdpDispose();
            return;
        }

        if (!self.config.multicast or self.ports.multicast_metatraffic == 0) return;
        {
            self.send_lock.lock();
            defer self.send_lock.unlock();
            self.tx_buf.clearRetainingCapacity();
            var builder = try wire.Builder.init(self.gpa, &self.tx_buf, self.guid_prefix, .little);
            try builder.addData(
                types.EntityId.unknown,
                types.EntityId.spdp_writer,
                self.spdp_sn,
                self.qos_buf.items,
                self.payload_buf.items,
                true,
            );
            const target = transport.Address{
                .ip = transport.DEFAULT_MULTICAST_GROUP,
                .port = self.ports.multicast_metatraffic,
            };
            try self.meta_uc.sendTo(target, self.tx_buf.items);
        }
        self.sendSecureSpdpDispose();
    }
};

test "permissions document denies endpoint creation" {
    const deny_document =
        \\<dds><permissions><grant name="deny">
        \\<subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\<allow_rule><domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\<publish><topics><topic>other/*</topic></topics></publish>
        \\<subscribe><topics><topic>other/*</topic></topics></subscribe></allow_rule>
        \\<default>DENY</default></grant></permissions></dds>
    ;
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 203,
        .name = "permissions-deny",
        .security = .{
            .certificate_der = @embedFile("testdata/test_rsa_leaf.der"),
            .private_key_der = @embedFile("testdata/test_rsa_leaf.key.der"),
            .ca_der = @embedFile("testdata/test_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_ca.der"),
            .permissions = deny_document,
        },
    });
    defer participant.deinit();
    try std.testing.expectError(
        error.NotAllowedByPermissions,
        participant.createWriter("ddsz/interop", "TestSample", .{}),
    );
    try std.testing.expectError(
        error.NotAllowedByPermissions,
        participant.createReader("ddsz/interop", "TestSample", .{}),
    );
}

test "two participants discover each other over multicast" {
    var p1 = try Participant.init(std.testing.allocator, .{
        .domain_id = 77,
        .name = "p1",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try Participant.init(std.testing.allocator, .{
        .domain_id = 77,
        .name = "p2",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    try std.testing.expect(p1.participant_id != p2.participant_id);

    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(10);
        try p2.step(10);
        if (p1.participantCount() >= 1 and p2.participantCount() >= 1) break;
    }
    try std.testing.expectEqual(@as(usize, 1), p1.participantCount());
    try std.testing.expectEqual(@as(usize, 1), p2.participantCount());

    const peer1 = p1.findParticipant(p2.guid_prefix).?;
    const peer2 = p2.findParticipant(p1.guid_prefix).?;
    try std.testing.expectEqualStrings("p2", peer1.name());
    try std.testing.expectEqualStrings("p1", peer2.name());
    try std.testing.expect(peer1.metatraffic_unicast != null);
    try std.testing.expectEqual(p2.ports.unicast_metatraffic, peer1.metatraffic_unicast.?.portU16());
}

test "local ipc delivers a borrowed sample and a loan" {
    var dir_buf: [64]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/tmp/ddsz-test-lipc-{d}", .{std.os.linux.getpid()}) catch return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};

    const config = Config{
        .domain_id = 230,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 1024,
    };
    var p1 = try Participant.init(std.testing.allocator, config);
    defer p1.deinit();
    var p2 = try Participant.init(std.testing.allocator, config);
    defer p2.deinit();

    const writer = try p1.createWriter("lipc/test", "LipcType", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("lipc/test", "LipcType", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matchedCount() > 0);
    try std.testing.expect(reader.matchedCount() > 0);

    const payload = "local-ipc-borrow";
    try writer.write(payload);

    // The reader must not run its event loop here: `takeBorrowed` polls the
    // shared subscription directly and hands the block back to the caller.
    var borrowed: ?LocalReader.BorrowedSample = null;
    const take_deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
    while (types.monotonicNanos() < take_deadline) {
        if (reader.takeBorrowed()) |sample| {
            borrowed = sample;
            break;
        }
        std.atomic.spinLoopHint();
    }
    try std.testing.expect(borrowed != null);
    var sample = borrowed.?;
    try std.testing.expectEqualStrings(payload, sample.payload);
    try std.testing.expectEqual(@as(i64, 1), sample.sn.toI64());
    sample.release();

    // The regular loan path sees the next sample with full sample info.
    try writer.write(payload);
    var loan = try reader.takeLoan(std.testing.allocator, 1);
    try std.testing.expectEqual(@as(usize, 1), loan.samples.len);
    try std.testing.expectEqualStrings(payload, loan.samples[0].payload);
    try std.testing.expectEqual(@as(i64, 2), loan.samples[0].sn.toI64());
    // The single direct block must be released before the writer publishes
    // again, otherwise the writer spins and falls back to UDP.
    loan.deinit(std.testing.allocator);

    // Inline QoS forces the payload-area envelope even on a direct topic;
    // the sample must still arrive intact with the next sequence number.
    const qos_blob = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var out = try writer.loan(&qos_blob, payload.len);
    @memcpy(out.payload, payload);
    try out.publish(payload.len);
    var inline_loan = try reader.takeLoan(std.testing.allocator, 1);
    try std.testing.expectEqual(@as(usize, 1), inline_loan.samples.len);
    try std.testing.expectEqualStrings(payload, inline_loan.samples[0].payload);
    try std.testing.expectEqual(@as(i64, 3), inline_loan.samples[0].sn.toI64());
    inline_loan.deinit(std.testing.allocator);

    // Batches keep the payload-area envelope too; both records must arrive.
    try writer.writeBatch(&.{ "batch-one", "batch-two" });
    var batch_loan = try reader.takeLoan(std.testing.allocator, 8);
    defer batch_loan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), batch_loan.samples.len);
    try std.testing.expectEqualStrings("batch-one", batch_loan.samples[0].payload);
    try std.testing.expectEqualStrings("batch-two", batch_loan.samples[1].payload);
}

fn takeExpected(p: *Participant, reader: *LocalReader, want: []const u8, timeout_ns: i64) !void {
    const deadline = types.monotonicNanos() + timeout_ns;
    while (types.monotonicNanos() < deadline) {
        try p.step(1);
        var loan = try reader.takeLoan(std.testing.allocator, 1);
        if (loan.samples.len != 0) {
            defer loan.deinit(std.testing.allocator);
            try std.testing.expectEqual(want.len, loan.samples[0].payload.len);
            try std.testing.expectEqualSlices(u8, want, loan.samples[0].payload);
            return;
        }
        loan.deinit(std.testing.allocator);
    }
    return error.TestTimeout;
}

test "local ipc grows the segment for larger samples" {
    var dir_buf: [64]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/tmp/ddsz-test-grow-{d}", .{std.os.linux.getpid()}) catch return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};

    const config = Config{
        .domain_id = 228,
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_grow = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 1024,
    };
    var p1 = try Participant.init(std.testing.allocator, config);
    defer p1.deinit();
    var p2 = try Participant.init(std.testing.allocator, config);
    defer p2.deinit();

    const writer = try p1.createWriter("lipc/grow", "GrowType", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const reader = try p2.createReader("lipc/grow", "GrowType", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const match_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matchedCount() > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matchedCount() > 0);
    try std.testing.expect(reader.matchedCount() > 0);

    const small = "small-sample";
    try writer.write(small);
    try takeExpected(&p2, reader, small, 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 1), p1.local_bus.?.published);

    // A 64 KiB sample does not fit the 4 KiB block: the topic grows to a new
    // generation with a larger block and the reader migrates to it.
    const big = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    try writer.write(big);
    try takeExpected(&p2, reader, big, 5 * std.time.ns_per_s);
    // Both samples were published into shared memory (no RTPS fallback).
    try std.testing.expectEqual(@as(u64, 2), p1.local_bus.?.published);

    // The next sample uses the grown generation.
    try writer.write(small);
    try takeExpected(&p2, reader, small, 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 3), p1.local_bus.?.published);

    // A 1 MiB sample grows again; the block exceeds the direct cutoff, so
    // the new generation is a two-block ring.
    const huge = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(huge);
    for (huge, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
    try writer.write(huge);
    try takeExpected(&p2, reader, huge, 5 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 4), p1.local_bus.?.published);

    // The ring generation keeps delivering small samples too.
    try writer.write(small);
    try takeExpected(&p2, reader, small, 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 5), p1.local_bus.?.published);
}

test "participant advertises the coercion capabilities" {
    const props = (try Participant.buildDiscoveryProperties(std.testing.allocator, .{})).?;
    defer std.testing.allocator.free(props);
    try std.testing.expectEqual(@as(usize, 5), props.len);
    try std.testing.expectEqualStrings(coercion.capability_property, props[0].name);
    try std.testing.expectEqualStrings(coercion.capability_value, props[0].value);
    try std.testing.expectEqualStrings(coercion.capability_v2_property, props[1].name);
    try std.testing.expectEqualStrings(coercion.capability_v2_value, props[1].value);
    try std.testing.expectEqualStrings(coercion.capability_v3_property, props[2].name);
    try std.testing.expectEqualStrings(coercion.capability_v3_value, props[2].value);
    try std.testing.expectEqualStrings(coercion.capability_v4_property, props[3].name);
    try std.testing.expectEqualStrings(coercion.capability_v4_value, props[3].value);
    try std.testing.expectEqualStrings(coercion.capability_v5_property, props[4].name);
    try std.testing.expectEqualStrings(coercion.capability_v5_value, props[4].value);

    const disabled = try Participant.buildDiscoveryProperties(std.testing.allocator, .{
        .allow_primitive_widening = false,
    });
    try std.testing.expect(disabled == null);

    // A user-supplied v1 property is preserved; only the missing v2 property
    // is appended.
    const user = [_]property.Property{.{ .name = coercion.capability_property, .value = "custom" }};
    const custom = (try Participant.buildDiscoveryProperties(std.testing.allocator, .{
        .properties = .{ .properties = &user },
    })).?;
    defer std.testing.allocator.free(custom);
    try std.testing.expectEqual(@as(usize, 5), custom.len);
    try std.testing.expectEqualStrings("custom", custom[0].value);
    try std.testing.expectEqualStrings(coercion.capability_v2_property, custom[1].name);
    try std.testing.expectEqualStrings(coercion.capability_v3_property, custom[2].name);
    try std.testing.expectEqualStrings(coercion.capability_v4_property, custom[3].name);
    try std.testing.expectEqualStrings(coercion.capability_v5_property, custom[4].name);
}

test "participant rejects a zero SEDP history limit" {
    try std.testing.expectError(error.InvalidConfig, Participant.init(std.testing.allocator, .{
        .domain_id = 171,
        .sedp_history_limit = 0,
    }));
}

const test_signed_permissions = @embedFile("testdata/test_permissions.p7s");
const test_signed_ca = @embedFile("testdata/test_ca.der");
const test_signed_leaf = @embedFile("testdata/test_rsa_leaf.der");

test "security: local signed documents are verified" {
    const document = try Participant.verifyLocalDocument(
        std.testing.allocator,
        test_signed_permissions,
        test_signed_ca,
    );
    defer std.testing.allocator.free(document);
    try std.testing.expect(std.mem.indexOf(u8, document, "<permissions>") != null);
    try std.testing.expectError(
        error.SignatureMismatch,
        Participant.verifyLocalDocument(std.testing.allocator, test_signed_permissions, test_signed_leaf),
    );
}

test "security: expired local permissions are rejected" {
    const expired =
        \\<dds><permissions><grant name="expired">
        \\  <subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\  <validity>
        \\    <not_before>2000-01-01T00:00:00</not_before>
        \\    <not_after>2001-01-01T00:00:00</not_after>
        \\  </validity>
        \\  <default>ALLOW</default>
        \\</grant></permissions></dds>
    ;
    try std.testing.expectError(error.SecurityInitFailed, Participant.init(std.testing.allocator, .{
        .domain_id = 219,
        .name = "expired-permissions",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 3000,
        .security = .{
            .certificate_der = @embedFile("testdata/test_rsa_leaf.der"),
            .private_key_der = @embedFile("testdata/test_rsa_leaf.key.der"),
            .ca_der = @embedFile("testdata/test_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_ca.der"),
            .permissions = expired,
        },
    }));
}

test "permissions partition rules gate endpoint creation" {
    const document =
        \\<dds><permissions><grant name="partitioned">
        \\<subject_name>O=ddsz,CN=ddsz Test RSA</subject_name>
        \\<allow_rule><domains><id_range><min>0</min><max>230</max></id_range></domains>
        \\<publish><topics><topic>ddsz/*</topic></topics>
        \\<partitions><partition>alpha</partition></partitions></publish>
        \\<subscribe><topics><topic>ddsz/*</topic></topics>
        \\<partitions><partition>beta</partition></partitions></subscribe></allow_rule>
        \\<default>DENY</default></grant></permissions></dds>
    ;
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 204,
        .name = "permissions-partition",
        .security = .{
            .certificate_der = @embedFile("testdata/test_rsa_leaf.der"),
            .private_key_der = @embedFile("testdata/test_rsa_leaf.key.der"),
            .ca_der = @embedFile("testdata/test_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_ca.der"),
            .permissions = document,
        },
    });
    defer participant.deinit();

    const writer = try participant.createWriter("ddsz/interop", "TestSample", .{
        .qos = .{ .partition = "alpha" },
    });
    defer participant.destroyWriter(writer);
    try std.testing.expectError(
        error.NotAllowedByPermissions,
        participant.createWriter("ddsz/interop", "TestSample", .{
            .qos = .{ .partition = "beta" },
        }),
    );

    const reader = try participant.createReader("ddsz/interop", "TestSample", .{
        .qos = .{ .partition = "beta" },
    });
    defer participant.destroyReader(reader);
    try std.testing.expectError(
        error.NotAllowedByPermissions,
        participant.createReader("ddsz/interop", "TestSample", .{
            .qos = .{ .partition = "alpha" },
        }),
    );
}

test "rate-limited positive ACK is flushed by the reader event loop" {
    var p1 = try Participant.init(std.testing.allocator, .{
        .domain_id = 181,
        .name = "pending-ack-writer",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try Participant.init(std.testing.allocator, .{
        .domain_id = 181,
        .name = "pending-ack-reader",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p2.deinit();

    const writer = try p1.createWriter("ddsz/unit/pending-ack", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p1.destroyWriter(writer);
    const reader = try p2.createReader("ddsz/unit/pending-ack", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p2.destroyReader(reader);

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (writer.matched.items.len > 0 and reader.matchedCount() > 0) break;
    }
    try std.testing.expect(writer.matched.items.len > 0);

    const payload = [_]u8{ 0, 1, 0, 0, 1, 2, 3, 4 };
    try writer.write(&payload);
    const first_deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < first_deadline) {
        try p1.step(2);
        try p2.step(2);
        if (try p1.waitForWriterAcks(writer, 0)) break;
    }
    try std.testing.expect(try p1.waitForWriterAcks(writer, 0));

    // Write again immediately: the reader rate-limits the positive ACK and
    // must flush it from its own event loop, without new DATA or a heartbeat
    // from the writer.
    try writer.write(&payload);
    var pending_ns: i64 = 0;
    const pending_deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < pending_deadline) {
        try p2.step(1);
        p2.mutex.lock();
        pending_ns = if (p2.remote_endpoints.get(writer.guid)) |endpoint| endpoint.pending_ack_ns else 0;
        p2.mutex.unlock();
        if (pending_ns != 0) break;
    }
    try std.testing.expect(pending_ns != 0);

    const wait_ns = pending_ns - types.monotonicNanos();
    if (wait_ns > 0) _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = @intCast(wait_ns + std.time.ns_per_ms) }, null);
    try p2.step(1);
    p2.mutex.lock();
    const ack_state = p2.remote_endpoints.get(writer.guid).?;
    p2.mutex.unlock();
    try std.testing.expectEqual(@as(i64, 0), ack_state.pending_ack_ns);
    try std.testing.expect(ack_state.last_ack_ns >= pending_ns);

    const ack_deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < ack_deadline) {
        try p1.step(1);
        if (try p1.waitForWriterAcks(writer, 0)) break;
    }
    try std.testing.expect(try p1.waitForWriterAcks(writer, 0));
}

test "security: CRL rejects a revoked local identity at participant creation" {
    try std.testing.expectError(error.SecurityInitFailed, Participant.init(std.testing.allocator, .{
        .domain_id = 184,
        .name = "revoked-identity",
        .security = .{
            .certificate_der = @embedFile("testdata/test_crl_revoked.der"),
            .private_key_der = @embedFile("testdata/test_crl_revoked.key.der"),
            .ca_der = @embedFile("testdata/test_crl_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_crl_ca.der"),
            .crl_der = @embedFile("testdata/test_crl.der"),
        },
    }));
}

test "security: CRL allows a non-revoked local identity" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 184,
        .name = "crl-identity",
        .security = .{
            .certificate_der = @embedFile("testdata/test_crl_leaf.der"),
            .private_key_der = @embedFile("testdata/test_crl_leaf.key.der"),
            .ca_der = @embedFile("testdata/test_crl_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_crl_ca.der"),
            .crl_der = @embedFile("testdata/test_crl.der"),
        },
    });
    defer participant.deinit();
    try std.testing.expectEqual(@as(u32, 184), participant.domainId());
}

test "security logging: denied local endpoint is reported" {
    const Capture = struct {
        count: usize = 0,
        message: [128]u8 = [_]u8{0} ** 128,
        message_len: usize = 0,
        fn sink(context: ?*anyopaque, event: security_log.Event) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            const len = @min(event.message.len, self.message.len);
            @memcpy(self.message[0..len], event.message[0..len]);
            self.message_len = len;
        }
    };
    var capture = Capture{};
    const document =
        \\<dds><permissions><grant name="g"><allow_rule>
        \\<domains><id>0..230</id></domains>
        \\<publish><topics><topic>ddsz/*</topic></topics>
        \\<partitions><partition>alpha</partition></partitions></publish>
        \\<subscribe><topics><topic>ddsz/*</topic></topics>
        \\<partitions><partition>beta</partition></partitions></subscribe></allow_rule>
        \\<default>DENY</default></grant></permissions></dds>
    ;
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 186,
        .name = "logging-permissions",
        .security = .{
            .certificate_der = @embedFile("testdata/test_rsa_leaf.der"),
            .private_key_der = @embedFile("testdata/test_rsa_leaf.key.der"),
            .ca_der = @embedFile("testdata/test_ca.der"),
            .trusted_ca_der = @embedFile("testdata/test_ca.der"),
            .permissions = document,
            .logging = .{ .context = &capture, .sink = Capture.sink },
        },
    });
    defer participant.deinit();

    try std.testing.expectError(
        error.NotAllowedByPermissions,
        participant.createWriter("ddsz/interop", "TestSample", .{
            .qos = .{ .partition = "beta" },
        }),
    );
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expect(std.mem.indexOf(u8, capture.message[0..capture.message_len], "denied") != null);
}

test "SCC cache insertion is atomic when allocation fails" {
    for (0..4) |failure| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure });
        var p: Participant = undefined;
        p.gpa = failing.allocator();
        p.type_objects = .empty;
        defer {
            var it = p.type_objects.valueIterator();
            while (it.next()) |object| p.gpa.free(object.*);
            p.type_objects.deinit(p.gpa);
        }
        const ids = [_]xtypes.TypeIdRef{
            .{ .hash = .{1} ** 14, .scc_length = 2, .scc_index = 1 },
            .{ .hash = .{1} ** 14, .scc_length = 2, .scc_index = 2 },
        };
        const added = Participant.storeTypeLookupComponent(&p, &ids, &.{ "first", "second" });
        try std.testing.expect(added == 0 or added == 2);
        try std.testing.expectEqual(added, p.type_objects.count());
        if (added == 2) {
            try std.testing.expect(Participant.lookupTypeObject(&p, ids[0].hash, 2, 1) != null);
            try std.testing.expect(Participant.lookupTypeObject(&p, ids[0].hash, 2, 3) == null);
        }
    }
}

test "acknowledged volatile history releases payloads and keeps entries" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 184,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const writer = try participant.createWriter("history/release", "history::Sample", .{ .qos = .{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 64, .max_samples_per_instance = 64, .max_instances = 1 },
    } });
    const durable_writer = try participant.createWriter("history/durable", "history::Sample", .{ .qos = .{
        .reliability = .{ .kind = .reliable },
        .durability = .{ .kind = .transient_local },
        .history = .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 64, .max_samples_per_instance = 64, .max_instances = 1 },
    } });

    const payload = [_]u8{ 1, 2, 3, 4 };
    participant.mutex.lock();
    defer participant.mutex.unlock();
    for (0..3) |i| {
        const copy = try participant.historyPayloadCopy(writer, &payload);
        try participant.appendHistoryLocked(writer, .{
            .sn = types.SequenceNumber.fromI64(@intCast(i + 1)),
            .payload = copy.bytes,
            .history_chunk = copy.chunk,
            .timestamp_ns = types.monotonicNanos(),
        });
    }
    writer.next_sn = 4;
    const durable_copy = try participant.historyPayloadCopy(durable_writer, &payload);
    try participant.appendHistoryLocked(durable_writer, .{
        .sn = types.SequenceNumber.fromI64(1),
        .payload = durable_copy.bytes,
        .history_chunk = durable_copy.chunk,
        .timestamp_ns = types.monotonicNanos(),
    });
    durable_writer.next_sn = 2;

    const reader_guid = types.Guid.init(
        .{ .bytes = .{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 } },
        types.EntityId.userReader(1, false),
    );
    try writer.matched.append(participant.gpa, .{
        .guid = reader_guid,
        .locator = null,
        .reliable = true,
        .acked_through = 2,
    });
    // A best-effort reader cannot request repair and must not hold payloads.
    try writer.matched.append(participant.gpa, .{
        .guid = types.Guid.init(
            .{ .bytes = .{ 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8 } },
            types.EntityId.userReader(2, false),
        ),
        .locator = null,
        .reliable = false,
        .acked_through = 0,
    });
    participant.releaseAcknowledgedHistoryLocked(writer);
    try std.testing.expect(writer.history.items[0].payload_released);
    try std.testing.expect(writer.history.items[1].payload_released);
    try std.testing.expect(!writer.history.items[2].payload_released);
    try std.testing.expectEqual(@as(usize, 0), writer.history.items[0].payload.len);
    try std.testing.expectEqual(@as(usize, 4), writer.history.items[2].payload.len);
    // The entries stay for KEEP_ALL accounting and cache status.
    try std.testing.expectEqual(@as(usize, 3), writer.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), writer.history_arena.chunks.items.len);
    try std.testing.expectEqual(@as(u32, 1), writer.history_arena.chunks.items[0].live);

    // A second reliable reader gates release until it acknowledges too.
    try writer.matched.append(participant.gpa, .{
        .guid = types.Guid.init(
            .{ .bytes = .{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 } },
            types.EntityId.userReader(3, false),
        ),
        .locator = null,
        .reliable = true,
        .acked_through = 0,
    });
    writer.matched.items[0].acked_through = 3;
    participant.releaseAcknowledgedHistoryLocked(writer);
    try std.testing.expect(!writer.history.items[2].payload_released);
    writer.matched.items[2].acked_through = 3;
    participant.releaseAcknowledgedHistoryLocked(writer);
    try std.testing.expect(writer.history.items[2].payload_released);
    try std.testing.expectEqual(@as(usize, 1), writer.history_arena.free_chunks.items.len);

    // A recycled chunk backs the next payload without a new allocation.
    const next = try participant.historyPayloadCopy(writer, &payload);
    try std.testing.expectEqual(@as(u32, 0), next.chunk);
    try participant.appendHistoryLocked(writer, .{
        .sn = types.SequenceNumber.fromI64(4),
        .payload = next.bytes,
        .history_chunk = next.chunk,
        .timestamp_ns = types.monotonicNanos(),
    });
    try std.testing.expectEqual(@as(usize, 1), writer.history_arena.chunks.items.len);

    // TRANSIENT_LOCAL history must retain its payload for late joiners even
    // after every reader acknowledged it.
    try durable_writer.matched.append(participant.gpa, .{
        .guid = reader_guid,
        .locator = null,
        .reliable = true,
        .acked_through = 1,
    });
    participant.releaseAcknowledgedHistoryLocked(durable_writer);
    try std.testing.expect(!durable_writer.history.items[0].payload_released);
    try std.testing.expectEqual(@as(usize, 4), durable_writer.history.items[0].payload.len);
}

test "rate-limited positive ACK piggybacks on response traffic" {
    var p1 = try Participant.init(std.testing.allocator, .{
        .domain_id = 186,
        .name = "piggyback-ping",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
    });
    defer p1.deinit();
    var p2 = try Participant.init(std.testing.allocator, .{
        .domain_id = 186,
        .name = "piggyback-pong",
        .announce_interval_ms = 100,
        .lease_duration_ms = 3000,
        // A long interval keeps the second ACK rate-limited regardless of
        // test scheduling.
        .ack_interval_us = 100_000,
    });
    defer p2.deinit();

    const test_qos = qos.WriterQos{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 64, .max_samples_per_instance = 64, .max_instances = 1 },
    };
    const ping = try p1.createWriter("ddsz/unit/piggyback/ping", "TestSample", .{ .qos = test_qos });
    defer p1.destroyWriter(ping);
    const ping_reader = try p2.createReader("ddsz/unit/piggyback/ping", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p2.destroyReader(ping_reader);
    const pong = try p2.createWriter("ddsz/unit/piggyback/pong", "TestSample", .{ .qos = test_qos });
    defer p2.destroyWriter(pong);
    const pong_reader = try p1.createReader("ddsz/unit/piggyback/pong", "TestSample", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    defer p1.destroyReader(pong_reader);

    const match_deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (ping.matched.items.len > 0 and pong.matched.items.len > 0 and
            ping_reader.matchedCount() > 0 and pong_reader.matchedCount() > 0) break;
    }
    try std.testing.expect(ping.matched.items.len > 0);
    try std.testing.expect(pong.matched.items.len > 0);

    const payload = [_]u8{ 0, 1, 0, 0, 1, 2, 3, 4 };
    // Establish recent response traffic from p2 to p1, then send the first
    // ping sample. p2 defers the positive ACK; the pong DATA carries it.
    try pong.write(&payload);
    try ping.write(&payload);
    var deferred = false;
    var deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p2.step(1);
        p2.mutex.lock();
        if (p2.remote_endpoints.get(ping.guid)) |endpoint| deferred = endpoint.ack_deferred;
        p2.mutex.unlock();
        if (deferred) break;
    }
    try std.testing.expect(deferred);
    try pong.write(&payload);
    deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(2);
        if (try p1.waitForWriterAcks(ping, 0)) break;
    }
    try std.testing.expect(try p1.waitForWriterAcks(ping, 0));

    // A second sample arrives inside the 100 ms positive-ACK interval. p2 has
    // fresh response traffic to p1, so the ACK must defer to the next DATA
    // instead of waiting for the deadline.
    try pong.write(&payload);
    try ping.write(&payload);
    deferred = false;
    var pending_ns: i64 = 0;
    var last_ack_ns: i64 = 0;
    deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p2.step(1);
        p2.mutex.lock();
        if (p2.remote_endpoints.get(ping.guid)) |endpoint| {
            deferred = endpoint.ack_deferred;
            pending_ns = endpoint.pending_ack_ns;
            last_ack_ns = endpoint.last_ack_ns;
        }
        p2.mutex.unlock();
        if (deferred) break;
    }
    try std.testing.expect(deferred);
    try std.testing.expect(pending_ns != 0);

    // Sending the response consumes the deferred ACK: no deadline remains
    // armed and the peer sees the acknowledgment from the piggyback.
    try pong.write(&payload);
    p2.mutex.lock();
    const after = p2.remote_endpoints.get(ping.guid);
    const still_deferred = if (after) |endpoint| endpoint.ack_deferred else true;
    const acked_at = if (after) |endpoint| endpoint.last_ack_ns else 0;
    p2.mutex.unlock();
    try std.testing.expect(!still_deferred);
    try std.testing.expect(acked_at > last_ack_ns);

    deadline = types.monotonicNanos() + 200 * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        try p1.step(2);
        if (try p1.waitForWriterAcks(ping, 1)) break;
    }
    try std.testing.expect(try p1.waitForWriterAcks(ping, 1));
}

test "fuzz: history append, acknowledge, trim and lifespan keep the arena consistent" {
    var participant = try Participant.init(std.testing.allocator, .{
        .domain_id = 187,
        .interface_ip = .{ 127, 0, 0, 1 },
    });
    defer participant.deinit();
    const writer = try participant.createWriter("fuzz/history", "Raw", .{ .qos = .{
        .reliability = .{ .kind = .reliable },
        .history = .{ .kind = .keep_all },
        .resource_limits = .{ .max_samples = 64, .max_samples_per_instance = 64, .max_instances = 1 },
    } });
    const reader_guid = types.Guid.init(
        .{ .bytes = .{0x44} ** 12 },
        types.EntityId.userReader(1, false),
    );
    try writer.matched.append(participant.gpa, .{
        .guid = reader_guid,
        .locator = null,
        .reliable = true,
        .acked_through = 0,
    });
    writer.qos.lifespan = types.Duration.fromMillis(1);

    const Helpers = struct {
        fn len(sn: i64) usize {
            return @intCast(@mod(@as(u64, @intCast(sn)) *% 37 +% 11, 201));
        }
        fn byte(sn: i64, index: usize) u8 {
            return @truncate((@as(u64, @intCast(sn)) *% 131 +% index) & 0xff);
        }
        fn check(w: *LocalWriter) !void {
            var chunk_samples: usize = 0;
            for (w.history.items[w.history_head..]) |sample| {
                const sn = sample.sn.toI64();
                if (sample.payload_released) {
                    try std.testing.expectEqual(@as(usize, 0), sample.payload.len);
                    try std.testing.expect(sample.inline_qos == null);
                    try std.testing.expectEqual(sample_mod.no_history_chunk, sample.history_chunk);
                    continue;
                }
                try std.testing.expectEqual(len(sn), sample.payload.len);
                for (sample.payload, 0..) |actual, index| {
                    try std.testing.expectEqual(byte(sn, index), actual);
                }
                if (sample.history_chunk != sample_mod.no_history_chunk) {
                    chunk_samples += 1;
                    try std.testing.expect(sample.history_chunk < w.history_arena.chunks.items.len);
                }
            }
            var arena_live: usize = 0;
            for (w.history_arena.chunks.items) |chunk| {
                arena_live += chunk.live;
                try std.testing.expect(chunk.used <= chunk.data.len);
            }
            try std.testing.expectEqual(chunk_samples, arena_live);
            for (w.history_arena.free_chunks.items) |index| {
                try std.testing.expect(index < w.history_arena.chunks.items.len);
                try std.testing.expectEqual(@as(u32, 0), w.history_arena.chunks.items[index].live);
            }
        }
    };

    var prng = std.Random.DefaultPrng.init(0x51ab1e55);
    const random = prng.random();
    var next_sn: i64 = 1;
    var now: i64 = 1_000_000_000;
    for (0..2000) |step| {
        now += random.intRangeAtMost(i64, 0, 2 * std.time.ns_per_ms);
        participant.mutex.lock();
        defer participant.mutex.unlock();
        switch (random.intRangeAtMost(u8, 0, 9)) {
            0...6 => {
                const payload_len = Helpers.len(next_sn);
                var payload: [200]u8 = undefined;
                for (payload[0..payload_len], 0..) |*byte, index| byte.* = Helpers.byte(next_sn, index);
                const copy = try participant.historyPayloadCopy(writer, payload[0..payload_len]);
                try participant.appendHistoryLocked(writer, .{
                    .sn = types.SequenceNumber.fromI64(next_sn),
                    .payload = copy.bytes,
                    .history_chunk = copy.chunk,
                    .timestamp_ns = if (random.boolean()) now else now - 10 * std.time.ns_per_ms,
                    .timestamp = types.Timestamp.now(),
                });
                next_sn += 1;
            },
            7, 8 => {
                if (next_sn > 1) {
                    const through = random.intRangeAtMost(i64, 0, next_sn - 1);
                    writer.matched.items[0].acked_through = @max(writer.matched.items[0].acked_through, through);
                    participant.releaseAcknowledgedHistoryLocked(writer);
                }
            },
            else => {
                if (random.boolean()) {
                    writer.qos.history = .{
                        .kind = .keep_last,
                        .depth = random.intRangeAtMost(i32, 1, 8),
                    };
                } else {
                    participant.pruneExpiredLocked(now);
                }
            },
        }
        if (step % 16 == 0) try Helpers.check(writer);
    }
    participant.mutex.lock();
    defer participant.mutex.unlock();
    try Helpers.check(writer);
}
