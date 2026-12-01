//! `/rosout` logging helpers.
const msg = @import("msg.zig");
const node_mod = @import("node.zig");

pub const LogLevel = msg.LogLevel;

/// A logger bound to one node and minimum level.
pub const Logger = struct {
    node: *node_mod.Node,
    level: LogLevel,

    pub fn log(self: Logger, level: LogLevel, message: []const u8) !void {
        if (@intFromEnum(level) < @intFromEnum(self.level)) return;
        try self.node.log(level, message);
    }

    pub fn debug(self: Logger, message: []const u8) !void {
        return self.log(.debug, message);
    }

    pub fn info(self: Logger, message: []const u8) !void {
        return self.log(.info, message);
    }

    pub fn warn(self: Logger, message: []const u8) !void {
        return self.log(.warn, message);
    }

    pub fn err(self: Logger, message: []const u8) !void {
        return self.log(.err, message);
    }

    pub fn fatal(self: Logger, message: []const u8) !void {
        return self.log(.fatal, message);
    }
};

pub fn logger(node: *node_mod.Node, level: LogLevel) Logger {
    return .{ .node = node, .level = level };
}
