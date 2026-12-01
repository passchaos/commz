//! Data model for ROS 2 `.msg` / `.srv` / `.action` interface definitions.
//!
//! All strings and slices in this model are owned by the `Registry` arena.
const std = @import("std");

pub const Namespace = enum {
    msg,
    srv,
    action,

    pub fn asString(self: Namespace) []const u8 {
        return @tagName(self);
    }
};

/// Primitive ROS 2 field types. `char` is normalized to `uint8` by rosidl and
/// by this parser; `byte` is kept distinct for documentation purposes but maps
/// to `u8` on the wire.
pub const BuiltinType = enum {
    bool_,
    byte,
    float32,
    float64,
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    int64,
    uint64,
    string,
    wstring,

    pub fn fromPrimitive(name: []const u8) ?BuiltinType {
        if (std.mem.eql(u8, name, "bool")) return .bool_;
        if (std.mem.eql(u8, name, "byte")) return .byte;
        // `char` is deprecated in ROS 2 and normalized to uint8.
        if (std.mem.eql(u8, name, "char")) return .uint8;
        if (std.mem.eql(u8, name, "float32")) return .float32;
        if (std.mem.eql(u8, name, "float64")) return .float64;
        if (std.mem.eql(u8, name, "int8")) return .int8;
        if (std.mem.eql(u8, name, "uint8")) return .uint8;
        if (std.mem.eql(u8, name, "int16")) return .int16;
        if (std.mem.eql(u8, name, "uint16")) return .uint16;
        if (std.mem.eql(u8, name, "int32")) return .int32;
        if (std.mem.eql(u8, name, "uint32")) return .uint32;
        if (std.mem.eql(u8, name, "int64")) return .int64;
        if (std.mem.eql(u8, name, "uint64")) return .uint64;
        if (std.mem.eql(u8, name, "string")) return .string;
        if (std.mem.eql(u8, name, "wstring")) return .wstring;
        return null;
    }

    pub fn asString(self: BuiltinType) []const u8 {
        return switch (self) {
            .bool_ => "bool",
            .byte => "byte",
            .float32 => "float32",
            .float64 => "float64",
            .int8 => "int8",
            .uint8 => "uint8",
            .int16 => "int16",
            .uint16 => "uint16",
            .int32 => "int32",
            .uint32 => "uint32",
            .int64 => "int64",
            .uint64 => "uint64",
            .string => "string",
            .wstring => "wstring",
        };
    }

    pub fn isInteger(self: BuiltinType) bool {
        return switch (self) {
            .byte, .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64 => true,
            else => false,
        };
    }

    pub fn isFloat(self: BuiltinType) bool {
        return self == .float32 or self == .float64;
    }

    pub fn isString(self: BuiltinType) bool {
        return self == .string or self == .wstring;
    }

    pub fn integerRange(self: BuiltinType) ?struct { min: i128, max: i128 } {
        return switch (self) {
            .byte, .uint8 => .{ .min = 0, .max = std.math.maxInt(u8) },
            .int8 => .{ .min = std.math.minInt(i8), .max = std.math.maxInt(i8) },
            .int16 => .{ .min = std.math.minInt(i16), .max = std.math.maxInt(i16) },
            .uint16 => .{ .min = 0, .max = std.math.maxInt(u16) },
            .int32 => .{ .min = std.math.minInt(i32), .max = std.math.maxInt(i32) },
            .uint32 => .{ .min = 0, .max = std.math.maxInt(u32) },
            .int64 => .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) },
            .uint64 => .{ .min = 0, .max = std.math.maxInt(u64) },
            else => null,
        };
    }
};

pub const TypeName = struct {
    package: []const u8,
    namespace: Namespace,
    name: []const u8,

    pub fn eql(a: TypeName, b: TypeName) bool {
        return a.namespace == b.namespace and
            std.mem.eql(u8, a.package, b.package) and
            std.mem.eql(u8, a.name, b.name);
    }
};

pub const ArrayKind = union(enum) {
    scalar,
    fixed: usize,
    bounded: usize,
    unbounded,

    pub fn isArray(self: ArrayKind) bool {
        return self != .scalar;
    }
};

pub const BaseType = union(enum) {
    builtin: BuiltinType,
    named: TypeName,
};

pub const FieldType = struct {
    base: BaseType,
    array: ArrayKind = .scalar,
    /// Upper bound for `string<=N` / `wstring<=N`.
    string_bound: ?usize = null,

    pub fn named(self: FieldType) ?TypeName {
        return switch (self.base) {
            .named => |name| name,
            else => null,
        };
    }

    pub fn builtin(self: FieldType) ?BuiltinType {
        return switch (self.base) {
            .builtin => |value| value,
            else => null,
        };
    }
};

pub const Value = union(enum) {
    boolean: bool,
    int: i128,
    float: f64,
    string: []const u8,
    array: []const Value,
};

pub const Field = struct {
    name: []const u8,
    ty: FieldType,
    default: ?Value = null,
    docs: []const []const u8 = &.{},
    unit: ?[]const u8 = null,
    synthetic: bool = false,
};

pub const Constant = struct {
    name: []const u8,
    ty: BuiltinType,
    value: Value,
    docs: []const []const u8 = &.{},
    unit: ?[]const u8 = null,
};

pub const MessageSpec = struct {
    package: []const u8,
    name: []const u8,
    namespace: Namespace,
    docs: []const []const u8 = &.{},
    fields: []const Field,
    constants: []const Constant = &.{},
    synthetic: bool = false,
    source: ?[]const u8 = null,

    pub fn fullName(self: MessageSpec) TypeName {
        return .{ .package = self.package, .namespace = self.namespace, .name = self.name };
    }

    pub fn field(self: MessageSpec, name: []const u8) ?*const Field {
        for (self.fields) |*value| {
            if (std.mem.eql(u8, value.name, name)) return value;
        }
        return null;
    }

    pub fn constant(self: MessageSpec, name: []const u8) ?*const Constant {
        for (self.constants) |*value| {
            if (std.mem.eql(u8, value.name, name)) return value;
        }
        return null;
    }
};

pub const ServiceSpec = struct {
    package: []const u8,
    name: []const u8,
    docs: []const []const u8 = &.{},
    request: MessageSpec,
    response: MessageSpec,
    source: ?[]const u8 = null,
};

pub const ActionSpec = struct {
    package: []const u8,
    name: []const u8,
    docs: []const []const u8 = &.{},
    goal: MessageSpec,
    result: MessageSpec,
    feedback: MessageSpec,
    /// All eight message types generated by rosidl for an action.
    expanded: []const MessageSpec,
    source: ?[]const u8 = null,
};

pub const Package = struct {
    name: []const u8,
    /// Every message-like type, including service request/response and action
    /// expanded types, keyed by type name.
    messages: std.StringHashMapUnmanaged(MessageSpec) = .empty,
    services: std.StringHashMapUnmanaged(ServiceSpec) = .empty,
    actions: std.StringHashMapUnmanaged(ActionSpec) = .empty,

    pub fn containsType(self: *const Package, namespace: Namespace, name: []const u8) bool {
        const message = self.messages.get(name) orelse return false;
        return message.namespace == namespace;
    }

    pub fn deinitMaps(self: *Package, allocator: std.mem.Allocator) void {
        self.messages.deinit(allocator);
        self.services.deinit(allocator);
        self.actions.deinit(allocator);
    }
};
