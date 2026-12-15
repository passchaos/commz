//! DDS participant and profile configuration.

const std = @import("std");
const types = @import("../rtps/types.zig");
const transport = @import("../transport/socket.zig");
const tcp_transport = @import("../transport/tcp.zig");
const property = @import("property.zig");
const qos_profiles = @import("qos_profiles.zig");
const security_participant = @import("security_participant.zig");
const Error = @import("participant.zig").Error;
const TcpTlsConfig = @import("participant.zig").TcpTlsConfig;
const ParticipantQos = @import("participant.zig").ParticipantQos;
const ParticipantListener = @import("participant.zig").ParticipantListener;

pub const Config = struct {
    domain_id: u32 = 0,
    /// Enable same-host shared-memory delivery for user data. Both peers must
    /// enable this; local readers then receive samples through `packages/ipc`
    /// instead of UDP/TCP.
    local_ipc: bool = false,
    /// Count local IPC and fallback routing decisions for submitted batches.
    track_batch_routes: bool = false,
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
    /// Bind IPv4 unicast sockets to the resolved primary interface.
    bind_ipv4_interface: bool = false,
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
