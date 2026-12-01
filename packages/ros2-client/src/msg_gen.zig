//! ROS 2 `.msg` / `.srv` / `.action` to Zig type generation.
//!
//! The parser and registry are independent of ddsz; generated code imports
//! `ddsz` for CDR-compatible field types. See `tools/ros2_msg_gen.zig` for the
//! command-line driver.
pub const model = @import("msg_gen/model.zig");
pub const names = @import("msg_gen/names.zig");
pub const value = @import("msg_gen/value.zig");
pub const parser = @import("msg_gen/parser.zig");
pub const registry = @import("msg_gen/registry.zig");
pub const codegen = @import("msg_gen/codegen.zig");

pub const Registry = registry.Registry;
pub const Diagnostic = parser.Diagnostic;
pub const Diagnostics = parser.Diagnostics;
pub const MessageSpec = model.MessageSpec;
pub const ServiceSpec = model.ServiceSpec;
pub const ActionSpec = model.ActionSpec;

test {
    @import("std").testing.refAllDecls(@This());
}
