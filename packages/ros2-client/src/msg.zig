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

        /// `rcl_interfaces/msg/ParameterType` values.
        pub const ParameterType = struct {
            pub const not_set: u8 = 0;
            pub const bool_: u8 = 1;
            pub const integer: u8 = 2;
            pub const double: u8 = 3;
            pub const string: u8 = 4;
            pub const byte_array: u8 = 5;
            pub const bool_array: u8 = 6;
            pub const integer_array: u8 = 7;
            pub const double_array: u8 = 8;
            pub const string_array: u8 = 9;
        };

        /// All value fields are present on the wire; `type` selects the one
        /// that is meaningful, matching the ROS 2 IDL struct layout.
        pub const ParameterValue = struct {
            type: u8 = ParameterType.not_set,
            bool_value: bool = false,
            integer_value: i64 = 0,
            double_value: f64 = 0,
            string_value: ddsz.cdr.Str = .{ .value = "" },
            byte_array_value: []const u8 = &.{},
            bool_array_value: []const bool = &.{},
            integer_array_value: []const i64 = &.{},
            double_array_value: []const f64 = &.{},
            string_array_value: []const ddsz.cdr.Str = &.{},
        };
        pub const ParameterValueTypeName = "rcl_interfaces::msg::dds_::ParameterValue_";

        pub const Parameter = struct {
            name: ddsz.cdr.Str = .{ .value = "" },
            value: ParameterValue = .{},
        };
        pub const ParameterTypeName = "rcl_interfaces::msg::dds_::Parameter_";

        pub const SetParametersResult = struct {
            successful: bool = true,
            reason: ddsz.cdr.Str = .{ .value = "" },
        };
        pub const SetParametersResultTypeName = "rcl_interfaces::msg::dds_::SetParametersResult_";

        pub const IntegerRange = struct {
            from_value: i64 = 0,
            to_value: i64 = 0,
            step: u64 = 0,
        };

        pub const FloatingPointRange = struct {
            from_value: f64 = 0,
            to_value: f64 = 0,
            step: f64 = 0,
        };

        pub const ParameterDescriptor = struct {
            name: ddsz.cdr.Str = .{ .value = "" },
            type: u8 = ParameterType.not_set,
            description: ddsz.cdr.Str = .{ .value = "" },
            additional_constraints: ddsz.cdr.Str = .{ .value = "" },
            read_only: bool = false,
            dynamic_typing: bool = false,
            floating_point_range: []const FloatingPointRange = &.{},
            integer_range: []const IntegerRange = &.{},
        };
        pub const ParameterDescriptorTypeName = "rcl_interfaces::msg::dds_::ParameterDescriptor_";

        pub const ParameterEvent = struct {
            stamp: builtin_interfaces.msg.Time = .{},
            node: ddsz.cdr.Str = .{ .value = "" },
            new_parameters: []const Parameter = &.{},
            changed_parameters: []const Parameter = &.{},
            deleted_parameters: []const Parameter = &.{},
        };
        pub const ParameterEventTypeName = "rcl_interfaces::msg::dds_::ParameterEvent_";

        pub const ListParametersResult = struct {
            names: []const ddsz.cdr.Str = &.{},
            prefixes: []const ddsz.cdr.Str = &.{},
        };
    };

    pub const srv = struct {
        pub const GetParameters = struct {
            pub const Request = struct {
                names: []const ddsz.cdr.Str = &.{},
            };
            pub const Response = struct {
                values: []const msg.ParameterValue = &.{},
            };
        };

        pub const GetParameterTypes = struct {
            pub const Request = struct {
                names: []const ddsz.cdr.Str = &.{},
            };
            pub const Response = struct {
                types: []const u8 = &.{},
            };
        };

        pub const SetParameters = struct {
            pub const Request = struct {
                parameters: []const msg.Parameter = &.{},
            };
            pub const Response = struct {
                results: []const msg.SetParametersResult = &.{},
            };
        };

        pub const SetParametersAtomically = struct {
            pub const Request = struct {
                parameters: []const msg.Parameter = &.{},
            };
            pub const Response = struct {
                result: msg.SetParametersResult = .{},
            };
        };

        pub const ListParameters = struct {
            pub const Request = struct {
                prefixes: []const ddsz.cdr.Str = &.{},
                depth: u64 = 0,
            };
            pub const Response = struct {
                result: msg.ListParametersResult = .{},
            };
        };

        pub const DescribeParameters = struct {
            pub const Request = struct {
                names: []const ddsz.cdr.Str = &.{},
            };
            pub const Response = struct {
                descriptors: []const msg.ParameterDescriptor = &.{},
            };
        };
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
