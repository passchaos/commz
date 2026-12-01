//! Builtin ROS 2 message types needed by the client library.
//!
//! Field layouts and DDS type names match the `ddsz-idlc --ros2` output and
//! the ROS 2 IDL definitions, so these types interoperate with real ROS 2
//! nodes and with ddsz's generated messages.
const ddsz = @import("ddsz");
const time = @import("time.zig");

pub const builtin_interfaces = struct {
    pub const msg = struct {
        pub const Time = struct {
            sec: i32 = 0,
            nanosec: u32 = 0,
        };
        pub const TimeTypeName = "builtin_interfaces::msg::dds_::Time_";

        pub const Duration = struct {
            sec: i32 = 0,
            nanosec: u32 = 0,
        };
        pub const DurationTypeName = "builtin_interfaces::msg::dds_::Duration_";
    };
};

pub const std_msgs = struct {
    pub const msg = struct {
        pub const Header = struct {
            stamp: builtin_interfaces.msg.Time = .{},
            frame_id: ddsz.cdr.Str = .{ .value = "" },
        };
        pub const HeaderTypeName = "std_msgs::msg::dds_::Header_";

        pub const String = struct {
            data: ddsz.cdr.Str = .{ .value = "" },
        };
        pub const StringTypeName = "std_msgs::msg::dds_::String_";
    };
};

pub const rcl_interfaces = struct {
    pub const msg = struct {
        /// Log level values used by `rcl_interfaces/msg/Log`.
        pub const Log = struct {
            stamp: builtin_interfaces.msg.Time = .{},
            level: u8 = 0,
            name: ddsz.cdr.Str = .{ .value = "" },
            msg: ddsz.cdr.Str = .{ .value = "" },
            file: ddsz.cdr.Str = .{ .value = "" },
            function: ddsz.cdr.Str = .{ .value = "" },
            line: u32 = 0,
        };
        pub const LogTypeName = "rcl_interfaces::msg::dds_::Log_";
    };
};

/// ROS 2 log severities (`rcl_interfaces/msg/Log.level`).
pub const LogLevel = enum(u8) {
    debug = 10,
    info = 20,
    warn = 30,
    err = 40,
    fatal = 50,
};

test "builtin message type names" {
    const std_test = @import("std");
    try std_test.testing.expectEqualStrings(
        "std_msgs::msg::dds_::String_",
        std_msgs.msg.StringTypeName,
    );
    try std_test.testing.expectEqualStrings(
        "rcl_interfaces::msg::dds_::Log_",
        rcl_interfaces.msg.LogTypeName,
    );
    try std_test.testing.expectEqual(@as(u8, 20), @intFromEnum(LogLevel.info));
}
