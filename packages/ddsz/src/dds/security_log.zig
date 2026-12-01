//! DDS-Security builtin logging plugin (DDS-Security 1.1 §9.5.5).
//!
//! The plugin is a local audit sink: the authentication plugin reports
//! handshake outcomes and the access-control plugin reports denied local
//! endpoints. Applications install a sink through
//! `security_participant.Config.logging`; the default sink writes one line per
//! event to stderr. The logging plugin never touches the wire protocol.

const std = @import("std");
const types = @import("../rtps/types.zig");

pub const Severity = enum(u8) {
    emergency,
    alert,
    critical,
    err,
    warning,
    notice,
    informational,
    debug,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .emergency => "emergency",
            .alert => "alert",
            .critical => "critical",
            .err => "error",
            .warning => "warning",
            .notice => "notice",
            .informational => "info",
            .debug => "debug",
        };
    }
};

pub const Category = enum {
    authentication,
    access_control,
    cryptographic,

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .authentication => "auth",
            .access_control => "access",
            .cryptographic => "crypto",
        };
    }
};

pub const Event = struct {
    category: Category,
    severity: Severity,
    /// Participant the event refers to; zero when the event is local.
    participant: types.GuidPrefix = .{},
    /// Wall-clock time when the event was emitted.
    timestamp: types.Timestamp = .{},
    /// Borrowed, valid for the duration of the sink call.
    message: []const u8,
};

pub const Sink = *const fn (context: ?*anyopaque, event: Event) void;

/// Builtin logging plugin instance. A copy of this value is stored in the
/// security configuration, so `context` must outlive the participant.
pub const Plugin = struct {
    context: ?*anyopaque = null,
    sink: Sink = stderrSink,
    /// Least severe event that is reported; `debug` reports everything.
    min_severity: Severity = .informational,

    pub fn log(
        self: *const Plugin,
        category: Category,
        severity: Severity,
        participant: types.GuidPrefix,
        message: []const u8,
    ) void {
        if (@intFromEnum(severity) > @intFromEnum(self.min_severity)) return;
        self.sink(self.context, .{
            .category = category,
            .severity = severity,
            .participant = participant,
            .timestamp = types.Timestamp.now(),
            .message = message,
        });
    }
};

/// Default sink: `dds-security [category] severity prefix: message` on stderr.
pub fn stderrSink(_: ?*anyopaque, event: Event) void {
    const p = event.participant.bytes;
    std.debug.print("dds-security [{s}] {s} {x:0>2}{x:0>2}{x:0>2}{x:0>2}: {s}\n", .{
        event.category.label(),
        event.severity.label(),
        p[0],
        p[1],
        p[2],
        p[3],
        event.message,
    });
}

test "security logging: severity filter and sink capture" {
    const Capture = struct {
        count: usize = 0,
        last: Event = undefined,
        fn sink(context: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            self.last = event;
        }
    };
    var capture = Capture{};
    const plugin = Plugin{
        .context = &capture,
        .sink = Capture.sink,
        .min_severity = .notice,
    };
    plugin.log(.authentication, .informational, .{}, "filtered out");
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    plugin.log(.authentication, .warning, .{}, "handshake failed");
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(Category.authentication, capture.last.category);
    try std.testing.expectEqual(Severity.warning, capture.last.severity);
    try std.testing.expectEqualStrings("handshake failed", capture.last.message);
    try std.testing.expect(capture.last.timestamp.seconds > 0);
}
