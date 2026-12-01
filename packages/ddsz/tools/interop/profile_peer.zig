//! Participant-profile interop fixture.
//!
//! Creates a participant from a FastDDS XML `<participant>` profile via
//! `dds.qos_profiles` + `applyParticipantProfile`, then publishes or
//! subscribes raw samples. The FastDDS peer loads the same document with
//! `DomainParticipantFactory::load_XML_profiles_file` and
//! `create_participant_with_profile`, so the script proves that both stacks
//! interpret the profile the same way.
//!
//! Usage: ddsz-profile-peer <pub|sub> <domain> <seconds> <xml> <profile>

const std = @import("std");
const ddsz = @import("ddsz");

const topic_name = "ddsz/profile/interop";
const type_name = "ProfileSample";
const payload_len = 20;

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = std.os.linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &buf);
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    var args = init.args.iterate();
    _ = args.next();
    const mode = args.next() orelse return error.InvalidArguments;
    const domain = try std.fmt.parseInt(u32, args.next() orelse "0", 10);
    const seconds = try std.fmt.parseInt(u64, args.next() orelse "5", 10);
    const xml_path = args.next() orelse return error.InvalidArguments;
    const profile_name = args.next() orelse "ddsz_profile_interop";

    const xml = try readFile(allocator, xml_path);
    var profiles = try ddsz.dds.qos_profiles.Profiles.init(allocator, xml);
    defer profiles.deinit();

    var config = ddsz.ParticipantConfig{};
    const applied = try ddsz.applyParticipantProfile(&config, &profiles, profile_name);
    // The script controls the domain so both peers agree; the profile supplies
    // the transport and participant attributes.
    config.domain_id = domain;
    if (applied.tls != null) {
        std.debug.print("profile requests TLS, which this fixture does not load\n", .{});
        return error.UnsupportedConfiguration;
    }

    var participant = try ddsz.Participant.init(allocator, config);
    defer participant.deinit();
    std.debug.print("PROFILE participant domain={d} name=\"{s}\" prefix={f}\n", .{
        config.domain_id,
        config.name,
        participant.guid_prefix,
    });

    if (std.mem.eql(u8, mode, "pub")) {
        const writer = try participant.createWriter(topic_name, type_name, .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer participant.destroyWriter(writer);
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < match_deadline and writer.matchedCount() == 0) {
            try participant.step(10);
        }
        var payload: [payload_len]u8 = undefined;
        payload[0] = 0;
        payload[1] = 1; // CDR_LE
        payload[2] = 0;
        payload[3] = 0;
        var seq: u32 = 0;
        const end = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < end) {
            std.mem.writeInt(u32, payload[4..8], seq, .little);
            std.mem.writeInt(u32, payload[8..12], 0x1234, .little);
            @memset(payload[12..20], @truncate(seq));
            try writer.write(&payload);
            seq += 1;
            try participant.step(1);
        }
        std.debug.print("PROFILE_PUB written={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }
    if (std.mem.eql(u8, mode, "sub")) {
        const reader = try participant.createReader(topic_name, type_name, .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .history = .{ .kind = .keep_last, .depth = 1024 },
                .resource_limits = .{ .max_samples = 4096, .max_instances = 1, .max_samples_per_instance = 4096 },
            },
        });
        defer participant.destroyReader(reader);
        var received: u64 = 0;
        var wrong: u64 = 0;
        var expected: u32 = 0;
        var first = true;
        var last: u32 = 0;
        const end = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < end) {
            try participant.step(5);
            while (reader.take(allocator)) |sample| {
                defer allocator.free(sample.payload);
                received += 1;
                if (sample.payload.len != payload_len) {
                    wrong += 1;
                    continue;
                }
                const seq = std.mem.readInt(u32, sample.payload[4..8], .little);
                const key = std.mem.readInt(u32, sample.payload[8..12], .little);
                if (key != 0x1234) wrong += 1;
                if (first) {
                    expected = seq;
                    first = false;
                }
                if (seq != expected) wrong += 1;
                expected = seq +% 1;
                last = seq;
            }
        }
        std.debug.print("PROFILE_SUB received={d} wrong={d} last_seq={d} matched_writers={d}\n", .{
            received,
            wrong,
            last,
            reader.matchedCount(),
        });
        return;
    }
    return error.InvalidArguments;
}
