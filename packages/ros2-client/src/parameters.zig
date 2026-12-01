//! ROS 2 parameters: value model, owned store, `/parameter_events`
//! publisher and the six standard parameter services.
//!
//! Parameters are key/value pairs declared on a node. A node with parameter
//! services enabled answers `get_parameters`, `get_parameter_types`,
//! `set_parameters`, `set_parameters_atomically`, `list_parameters` and
//! `describe_parameters` under `/<node>/...`, so `ros2 param` and `rqt` can
//! inspect and change them. `Node.spinOnce` (or repeated
//! `Node.pollParameterServices`) is required to serve requests.
const std = @import("std");
const ddsz = @import("ddsz");
const graph = @import("graph.zig");
const msg = @import("msg.zig");
const names = @import("names.zig");
const pubsub = @import("pubsub.zig");
const qos = @import("qos.zig");
const service = @import("service.zig");
const time = @import("time.zig");

const rcl = msg.rcl_interfaces.msg;
const Raw = rcl.ParameterValue;
const RawParameter = rcl.Parameter;
const ParameterType = rcl.ParameterType;

/// A named parameter value supplied to `NodeOptions.declared_parameters`.
pub const Parameter = struct {
    name: []const u8,
    value: Value,
};

/// A borrowed parameter value. Slices reference caller or store memory and
/// are only valid while that owner lives.
pub const Value = union(enum) {
    not_set,
    boolean: bool,
    integer: i64,
    double: f64,
    string: []const u8,
    byte_array: []const u8,
    bool_array: []const bool,
    integer_array: []const i64,
    double_array: []const f64,
    string_array: []const ddsz.cdr.Str,

    pub fn typeCode(self: Value) u8 {
        return switch (self) {
            .not_set => ParameterType.not_set,
            .boolean => ParameterType.bool_,
            .integer => ParameterType.integer,
            .double => ParameterType.double,
            .string => ParameterType.string,
            .byte_array => ParameterType.byte_array,
            .bool_array => ParameterType.bool_array,
            .integer_array => ParameterType.integer_array,
            .double_array => ParameterType.double_array,
            .string_array => ParameterType.string_array,
        };
    }

    /// Borrow a decoded wire value.
    pub fn fromRaw(raw: Raw) Value {
        return switch (raw.type) {
            ParameterType.bool_ => .{ .boolean = raw.bool_value },
            ParameterType.integer => .{ .integer = raw.integer_value },
            ParameterType.double => .{ .double = raw.double_value },
            ParameterType.string => .{ .string = raw.string_value.value },
            ParameterType.byte_array => .{ .byte_array = raw.byte_array_value },
            ParameterType.bool_array => .{ .bool_array = raw.bool_array_value },
            ParameterType.integer_array => .{ .integer_array = raw.integer_array_value },
            ParameterType.double_array => .{ .double_array = raw.double_array_value },
            ParameterType.string_array => .{ .string_array = raw.string_array_value },
            else => .not_set,
        };
    }

    /// Clone into an owned wire value. Release with
    /// `ddsz.cdr.freeDecoded(Raw, &raw, allocator)`.
    pub fn toRaw(self: Value, allocator: std.mem.Allocator) !Raw {
        var raw = Raw{};
        switch (self) {
            .not_set => {},
            .boolean => |value| {
                raw.type = ParameterType.bool_;
                raw.bool_value = value;
            },
            .integer => |value| {
                raw.type = ParameterType.integer;
                raw.integer_value = value;
            },
            .double => |value| {
                raw.type = ParameterType.double;
                raw.double_value = value;
            },
            .string => |value| {
                raw.type = ParameterType.string;
                raw.string_value = .{ .value = try allocator.dupe(u8, value) };
            },
            .byte_array => |value| {
                raw.type = ParameterType.byte_array;
                raw.byte_array_value = try allocator.dupe(u8, value);
            },
            .bool_array => |value| {
                raw.type = ParameterType.bool_array;
                raw.bool_array_value = try allocator.dupe(bool, value);
            },
            .integer_array => |value| {
                raw.type = ParameterType.integer_array;
                raw.integer_array_value = try allocator.dupe(i64, value);
            },
            .double_array => |value| {
                raw.type = ParameterType.double_array;
                raw.double_array_value = try allocator.dupe(f64, value);
            },
            .string_array => |value| {
                raw.type = ParameterType.string_array;
                raw.string_array_value = try duplicateStrings(allocator, value);
            },
        }
        return raw;
    }
};

fn duplicateStrings(allocator: std.mem.Allocator, values: []const ddsz.cdr.Str) ![]ddsz.cdr.Str {
    const out = try allocator.alloc(ddsz.cdr.Str, values.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |value| allocator.free(value.value);
        allocator.free(out);
    }
    for (values, 0..) |value, i| {
        out[i] = .{ .value = try allocator.dupe(u8, value.value) };
        filled += 1;
    }
    return out;
}

pub const Error = error{
    AlreadyDeclared,
    UndeclaredParameter,
    TypeChange,
    InvalidParameterType,
    OutOfMemory,
};

fn reasonText(err: anyerror) []const u8 {
    return switch (err) {
        error.AlreadyDeclared => "Parameter is already declared.",
        error.UndeclaredParameter => "Setting an undeclared parameter is not allowed.",
        error.TypeChange => "Cannot change the type of an existing parameter.",
        error.InvalidParameterType => "Invalid parameter type.",
        else => "Parameter update failed.",
    };
}

/// Per-node parameter state. Heap-allocated by `Node` so service objects can
/// hold a stable pointer even when the `Node` value moves.
pub const State = struct {
    allocator: std.mem.Allocator,
    node_name: []u8,
    allow_undeclared: bool,
    use_sim_time: bool = false,
    values: std.StringHashMapUnmanaged(Raw) = .empty,
    /// Parameter-event publisher. `null` in tests that only exercise the
    /// value table.
    events: ?pubsub.Publisher(rcl.ParameterEvent, rcl.ParameterEventTypeName) = null,

    pub fn init(
        allocator: std.mem.Allocator,
        participant: *ddsz.Participant,
        node_name: []const u8,
        allow_undeclared: bool,
        registry: *graph.LocalRegistry,
    ) !State {
        const name_copy = try allocator.dupe(u8, node_name);
        const events = pubsub.Publisher(rcl.ParameterEvent, rcl.ParameterEventTypeName).initRegistered(
            participant,
            "rt/parameter_events",
            qos.parameter_events,
            registry,
        ) catch |err| {
            allocator.free(name_copy);
            return err;
        };

        var state = State{
            .allocator = allocator,
            .node_name = name_copy,
            .allow_undeclared = allow_undeclared,
            .events = events,
        };
        errdefer state.deinit();
        // `use_sim_time` is always declared; inserting directly avoids an
        // initial parameter event before the node is fully constructed.
        const key = try allocator.dupe(u8, "use_sim_time");
        errdefer allocator.free(key);
        try state.values.put(allocator, key, .{ .type = ParameterType.bool_, .bool_value = false });
        return state;
    }

    pub fn deinit(self: *State) void {
        var it = self.values.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var raw = entry.value_ptr.*;
            ddsz.cdr.freeDecoded(Raw, &raw, self.allocator);
        }
        self.values.deinit(self.allocator);
        if (self.events) |*events| events.deinit();
        self.allocator.free(self.node_name);
        self.* = undefined;
    }

    pub fn get(self: *State, name: []const u8) ?*const Raw {
        return self.values.getPtr(name);
    }

    pub fn contains(self: *State, name: []const u8) bool {
        return self.values.contains(name);
    }

    fn validateValue(name: []const u8, value_type: u8) Error!void {
        if (std.mem.eql(u8, name, "use_sim_time") and value_type != ParameterType.bool_) {
            return error.InvalidParameterType;
        }
    }

    fn validateSet(self: *State, name: []const u8, value_type: u8, declared: bool) Error!void {
        try validateValue(name, value_type);
        if (!declared and !self.allow_undeclared) return error.UndeclaredParameter;
        if (declared and !self.allow_undeclared and value_type != ParameterType.not_set) {
            const existing = self.values.get(name) orelse return;
            if (existing.type != value_type) return error.TypeChange;
        }
    }

    fn publishEvent(
        self: *State,
        new_parameters: []const RawParameter,
        changed_parameters: []const RawParameter,
        deleted_parameters: []const RawParameter,
    ) void {
        const events = if (self.events) |*value| value else return;
        const stamp = time.now();
        events.publish(.{
            .stamp = .{ .sec = stamp.sec, .nanosec = stamp.nanosec },
            .node = .{ .value = self.node_name },
            .new_parameters = new_parameters,
            .changed_parameters = changed_parameters,
            .deleted_parameters = deleted_parameters,
        }) catch {};
    }

    fn putOwned(self: *State, name: []const u8, raw: Raw) !void {
        if (self.values.getPtr(name)) |slot| {
            ddsz.cdr.freeDecoded(Raw, slot, self.allocator);
            slot.* = raw;
            return;
        }
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.values.put(self.allocator, key, raw);
    }

    fn remove(self: *State, name: []const u8) ?Raw {
        const entry = self.values.fetchRemove(name) orelse return null;
        self.allocator.free(entry.key);
        return entry.value;
    }

    /// Declare a new parameter. Declaring an existing name is an error.
    pub fn declare(self: *State, name: []const u8, value: Value) Error!void {
        if (self.values.contains(name)) return error.AlreadyDeclared;
        try validateValue(name, value.typeCode());
        const raw = try value.toRaw(self.allocator);
        errdefer {
            var copy = raw;
            ddsz.cdr.freeDecoded(Raw, &copy, self.allocator);
        }
        try self.putOwned(name, raw);
        if (std.mem.eql(u8, name, "use_sim_time")) self.use_sim_time = value.boolean;
        const event_param = RawParameter{ .name = .{ .value = name }, .value = raw };
        self.publishEvent(&.{event_param}, &.{}, &.{});
    }

    /// Set an existing (or, when allowed, undeclared) parameter. Setting a
    /// parameter to `.not_set` deletes it.
    pub fn set(self: *State, name: []const u8, value: Value) Error!void {
        const declared = self.values.contains(name);
        try self.validateSet(name, value.typeCode(), declared);
        if (value.typeCode() == ParameterType.not_set) {
            if (self.remove(name)) |raw| {
                var event_raw = raw;
                const event_param = RawParameter{ .name = .{ .value = name }, .value = event_raw };
                self.publishEvent(&.{}, &.{}, &.{event_param});
                ddsz.cdr.freeDecoded(Raw, &event_raw, self.allocator);
            }
            return;
        }
        const raw = try value.toRaw(self.allocator);
        errdefer {
            var copy = raw;
            ddsz.cdr.freeDecoded(Raw, &copy, self.allocator);
        }
        try self.putOwned(name, raw);
        if (std.mem.eql(u8, name, "use_sim_time")) self.use_sim_time = value.boolean;
        const event_param = RawParameter{ .name = .{ .value = name }, .value = raw };
        if (declared) {
            self.publishEvent(&.{}, &.{event_param}, &.{});
        } else {
            self.publishEvent(&.{event_param}, &.{}, &.{});
        }
    }

    /// Validate every update before applying any of them.
    pub fn setAtomically(self: *State, parameters: []const RawParameter) Error!void {
        for (parameters) |parameter| {
            const value = Value.fromRaw(parameter.value);
            try self.validateSet(parameter.name.value, value.typeCode(), self.values.contains(parameter.name.value));
        }
        for (parameters) |parameter| {
            const value = Value.fromRaw(parameter.value);
            try self.set(parameter.name.value, value);
        }
    }

    pub fn undeclare(self: *State, name: []const u8) void {
        if (self.remove(name)) |raw| {
            var event_raw = raw;
            const event_param = RawParameter{ .name = .{ .value = name }, .value = event_raw };
            self.publishEvent(&.{}, &.{}, &.{event_param});
            ddsz.cdr.freeDecoded(Raw, &event_raw, self.allocator);
        }
    }

    /// Names matching any prefix (`prefixes.len == 0` matches everything).
    /// The returned strings are copies owned by the caller.
    pub fn list(self: *State, allocator: std.mem.Allocator, prefixes: []const []const u8) ![][]u8 {
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |name| allocator.free(name);
            out.deinit(allocator);
        }
        var it = self.values.keyIterator();
        while (it.next()) |name| {
            if (!matchesPrefixes(name.*, prefixes)) continue;
            try out.append(allocator, try allocator.dupe(u8, name.*));
        }
        return out.toOwnedSlice(allocator);
    }
};

fn matchesPrefixes(name: []const u8, prefixes: []const []const u8) bool {
    if (prefixes.len == 0) return true;
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// The six standard parameter services for one node.
pub const Services = struct {
    state: *State,
    get_parameters: service.Server(msg.rcl_interfaces.srv.GetParameters.Request, msg.rcl_interfaces.srv.GetParameters.Response),
    get_parameter_types: service.Server(msg.rcl_interfaces.srv.GetParameterTypes.Request, msg.rcl_interfaces.srv.GetParameterTypes.Response),
    set_parameters: service.Server(msg.rcl_interfaces.srv.SetParameters.Request, msg.rcl_interfaces.srv.SetParameters.Response),
    set_parameters_atomically: service.Server(msg.rcl_interfaces.srv.SetParametersAtomically.Request, msg.rcl_interfaces.srv.SetParametersAtomically.Response),
    list_parameters: service.Server(msg.rcl_interfaces.srv.ListParameters.Request, msg.rcl_interfaces.srv.ListParameters.Response),
    describe_parameters: service.Server(msg.rcl_interfaces.srv.DescribeParameters.Request, msg.rcl_interfaces.srv.DescribeParameters.Response),

    pub fn init(participant: *ddsz.Participant, state: *State) !Services {
        const options = service.ServerOptions{ .mapping = .auto };
        var get_parameters = try createServer(participant, state.node_name, "get_parameters", "GetParameters", msg.rcl_interfaces.srv.GetParameters.Request, msg.rcl_interfaces.srv.GetParameters.Response, options);
        errdefer get_parameters.deinit();
        var get_parameter_types = try createServer(participant, state.node_name, "get_parameter_types", "GetParameterTypes", msg.rcl_interfaces.srv.GetParameterTypes.Request, msg.rcl_interfaces.srv.GetParameterTypes.Response, options);
        errdefer get_parameter_types.deinit();
        var set_parameters = try createServer(participant, state.node_name, "set_parameters", "SetParameters", msg.rcl_interfaces.srv.SetParameters.Request, msg.rcl_interfaces.srv.SetParameters.Response, options);
        errdefer set_parameters.deinit();
        var set_parameters_atomically = try createServer(participant, state.node_name, "set_parameters_atomically", "SetParametersAtomically", msg.rcl_interfaces.srv.SetParametersAtomically.Request, msg.rcl_interfaces.srv.SetParametersAtomically.Response, options);
        errdefer set_parameters_atomically.deinit();
        var list_parameters = try createServer(participant, state.node_name, "list_parameters", "ListParameters", msg.rcl_interfaces.srv.ListParameters.Request, msg.rcl_interfaces.srv.ListParameters.Response, options);
        errdefer list_parameters.deinit();
        var describe_parameters = try createServer(participant, state.node_name, "describe_parameters", "DescribeParameters", msg.rcl_interfaces.srv.DescribeParameters.Request, msg.rcl_interfaces.srv.DescribeParameters.Response, options);
        errdefer describe_parameters.deinit();
        return .{
            .state = state,
            .get_parameters = get_parameters,
            .get_parameter_types = get_parameter_types,
            .set_parameters = set_parameters,
            .set_parameters_atomically = set_parameters_atomically,
            .list_parameters = list_parameters,
            .describe_parameters = describe_parameters,
        };
    }

    pub fn deinit(self: *Services) void {
        self.get_parameters.deinit();
        self.get_parameter_types.deinit();
        self.set_parameters.deinit();
        self.set_parameters_atomically.deinit();
        self.list_parameters.deinit();
        self.describe_parameters.deinit();
        self.* = undefined;
    }

    /// Serve at most one queued request across the six services.
    pub fn poll(self: *Services) !bool {
        if (try self.serveGetParameters()) return true;
        if (try self.serveGetParameterTypes()) return true;
        if (try self.serveSetParameters()) return true;
        if (try self.serveSetParametersAtomically()) return true;
        if (try self.serveListParameters()) return true;
        if (try self.serveDescribeParameters()) return true;
        return false;
    }

    fn serveGetParameters(self: *Services) !bool {
        var request = (try self.get_parameters.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        const allocator = self.state.allocator;
        const values = try allocator.alloc(Raw, request.value.names.len);
        defer allocator.free(values);
        for (request.value.names, 0..) |name, i| {
            values[i] = if (self.state.get(name.value)) |raw| raw.* else Raw{};
        }
        try self.get_parameters.sendResponse(request.request_id, .{ .values = values });
        return true;
    }

    fn serveGetParameterTypes(self: *Services) !bool {
        var request = (try self.get_parameter_types.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        const allocator = self.state.allocator;
        const types = try allocator.alloc(u8, request.value.names.len);
        defer allocator.free(types);
        for (request.value.names, 0..) |name, i| {
            types[i] = if (self.state.get(name.value)) |raw| raw.type else ParameterType.not_set;
        }
        try self.get_parameter_types.sendResponse(request.request_id, .{ .types = types });
        return true;
    }

    fn serveSetParameters(self: *Services) !bool {
        var request = (try self.set_parameters.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        const allocator = self.state.allocator;
        const results = try allocator.alloc(rcl.SetParametersResult, request.value.parameters.len);
        defer allocator.free(results);
        for (request.value.parameters, 0..) |parameter, i| {
            const value = Value.fromRaw(parameter.value);
            self.state.set(parameter.name.value, value) catch |err| {
                results[i] = .{ .successful = false, .reason = .{ .value = reasonText(err) } };
                continue;
            };
            results[i] = .{};
        }
        try self.set_parameters.sendResponse(request.request_id, .{ .results = results });
        return true;
    }

    fn serveSetParametersAtomically(self: *Services) !bool {
        var request = (try self.set_parameters_atomically.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        self.state.setAtomically(request.value.parameters) catch |err| {
            try self.set_parameters_atomically.sendResponse(request.request_id, .{
                .result = .{ .successful = false, .reason = .{ .value = reasonText(err) } },
            });
            return true;
        };
        try self.set_parameters_atomically.sendResponse(request.request_id, .{ .result = .{} });
        return true;
    }

    fn serveListParameters(self: *Services) !bool {
        var request = (try self.list_parameters.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        const allocator = self.state.allocator;
        const prefixes = try allocator.alloc([]const u8, request.value.prefixes.len);
        defer allocator.free(prefixes);
        for (request.value.prefixes, 0..) |prefix, i| prefixes[i] = prefix.value;

        const listed = try self.state.list(allocator, prefixes);
        defer {
            for (listed) |name| allocator.free(name);
            allocator.free(listed);
        }
        const names_out = try allocator.alloc(ddsz.cdr.Str, listed.len);
        defer allocator.free(names_out);
        for (listed, 0..) |name, i| names_out[i] = .{ .value = name };

        var prefix_set: std.StringHashMapUnmanaged(void) = .empty;
        defer prefix_set.deinit(allocator);
        for (listed) |name| {
            var end = name.len;
            while (std.mem.lastIndexOfScalar(u8, name[0..end], '.')) |dot| {
                const prefix = name[0..dot];
                if (!prefix_set.contains(prefix)) {
                    try prefix_set.put(allocator, prefix, {});
                }
                end = dot;
            }
        }
        const prefixes_out = try allocator.alloc(ddsz.cdr.Str, prefix_set.count());
        defer allocator.free(prefixes_out);
        var index: usize = 0;
        var it = prefix_set.keyIterator();
        while (it.next()) |prefix| : (index += 1) {
            prefixes_out[index] = .{ .value = prefix.* };
        }
        try self.list_parameters.sendResponse(request.request_id, .{
            .result = .{ .names = names_out, .prefixes = prefixes_out },
        });
        return true;
    }

    fn serveDescribeParameters(self: *Services) !bool {
        var request = (try self.describe_parameters.receiveRequest()) orelse return false;
        defer request.deinit(self.state.allocator);
        const allocator = self.state.allocator;
        const descriptors = try allocator.alloc(rcl.ParameterDescriptor, request.value.names.len);
        defer allocator.free(descriptors);
        for (request.value.names, 0..) |name, i| {
            if (self.state.get(name.value)) |raw| {
                descriptors[i] = .{
                    .name = name,
                    .type = raw.type,
                    .description = .{ .value = "(description missing, not implemented)" },
                    .read_only = false,
                };
            } else {
                descriptors[i] = .{
                    .name = name,
                    .type = ParameterType.not_set,
                    .description = .{ .value = "unknown parameter" },
                    .read_only = true,
                };
            }
        }
        try self.describe_parameters.sendResponse(request.request_id, .{ .descriptors = descriptors });
        return true;
    }
};

fn createServer(
    participant: *ddsz.Participant,
    node_name: []const u8,
    suffix: []const u8,
    type_stem: []const u8,
    comptime Req: type,
    comptime Resp: type,
    options: service.ServerOptions,
) !service.Server(Req, Resp) {
    const allocator = participant.gpa;
    const request_topic = try std.fmt.allocPrint(allocator, "rq/{s}/{s}Request", .{ node_name[1..], suffix });
    defer allocator.free(request_topic);
    const reply_topic = try std.fmt.allocPrint(allocator, "rr/{s}/{s}Reply", .{ node_name[1..], suffix });
    defer allocator.free(reply_topic);
    const request_type = try names.serviceRequestTypeName(allocator, "rcl_interfaces", type_stem);
    defer allocator.free(request_type);
    const reply_type = try names.serviceResponseTypeName(allocator, "rcl_interfaces", type_stem);
    defer allocator.free(reply_type);
    return service.Server(Req, Resp).init(participant, request_topic, reply_topic, request_type, reply_type, options);
}

test "parameter values convert to and from the wire type" {
    const allocator = std.testing.allocator;
    const cases = [_]Value{
        .{ .boolean = true },
        .{ .integer = -42 },
        .{ .double = 1.5 },
        .{ .string = "hello" },
        .{ .byte_array = &.{ 1, 2, 3 } },
        .{ .bool_array = &.{ true, false } },
        .{ .integer_array = &.{ 4, 5 } },
        .{ .double_array = &.{ 2.5, 3.5 } },
        .{ .string_array = &.{ .{ .value = "a" }, .{ .value = "b" } } },
    };
    for (cases) |value| {
        var raw = try value.toRaw(allocator);
        defer ddsz.cdr.freeDecoded(Raw, &raw, allocator);
        try std.testing.expectEqual(value.typeCode(), raw.type);
        const borrowed = Value.fromRaw(raw);
        try std.testing.expectEqual(value.typeCode(), borrowed.typeCode());
    }
}

test "parameter state declares, updates, lists and deletes" {
    const allocator = std.testing.allocator;
    const StateForTest = struct {
        fn make(allocator_: std.mem.Allocator) !State {
            // State needs a live participant for the event publisher; this
            // test only exercises the value table, so construct the minimum
            // state without touching the network.
            var state = State{
                .allocator = allocator_,
                .node_name = try allocator_.dupe(u8, "/test"),
                .allow_undeclared = false,
            };
            const raw = Raw{ .type = ParameterType.bool_, .bool_value = false };
            try state.values.put(allocator_, try allocator_.dupe(u8, "use_sim_time"), raw);
            return state;
        }
    };
    var state = try StateForTest.make(allocator);
    defer state.deinit();

    try std.testing.expect(state.contains("use_sim_time"));
    try std.testing.expectError(error.AlreadyDeclared, state.declare("use_sim_time", .{ .boolean = true }));
    try state.declare("gain", .{ .double = 0.5 });
    try std.testing.expectEqual(@as(f64, 0.5), Value.fromRaw(state.get("gain").?.*).double);
    try std.testing.expectError(error.TypeChange, state.set("gain", .{ .integer = 1 }));

    const names_list = try state.list(allocator, &.{});
    defer {
        for (names_list) |name| allocator.free(name);
        allocator.free(names_list);
    }
    try std.testing.expectEqual(@as(usize, 2), names_list.len);

    state.undeclare("gain");
    try std.testing.expect(!state.contains("gain"));
}

test "parameter service request payloads tolerate trailing CDR padding" {
    const rpc = ddsz.dds.rpc;
    const allocator = std.testing.allocator;
    const Request = msg.rcl_interfaces.srv.GetParameterTypes.Request;
    const payload = try rpc.encodePlain(allocator, Request{
        .names = &.{.{ .value = "label" }},
    });
    defer allocator.free(payload);
    const decoded = try rpc.decodePlainExact(allocator, Request, payload);
    defer ddsz.cdr.freeDecoded(Request, &decoded, allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded.names.len);
    try std.testing.expectEqualStrings("label", decoded.names[0].value);
}

test "set parameters request and response round trip" {
    const rpc = ddsz.dds.rpc;
    const allocator = std.testing.allocator;
    const Request = msg.rcl_interfaces.srv.SetParameters.Request;
    const Response = msg.rcl_interfaces.srv.SetParameters.Response;

    const request_payload = try rpc.encodePlain(allocator, Request{
        .parameters = &.{.{
            .name = .{ .value = "gain" },
            .value = .{ .type = ParameterType.double, .double_value = 2.5 },
        }},
    });
    defer allocator.free(request_payload);
    const decoded_request = try rpc.decodePlainExact(allocator, Request, request_payload);
    defer ddsz.cdr.freeDecoded(Request, &decoded_request, allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded_request.parameters.len);
    try std.testing.expectEqualStrings("gain", decoded_request.parameters[0].name.value);
    try std.testing.expectEqual(@as(f64, 2.5), decoded_request.parameters[0].value.double_value);

    const response_payload = try rpc.encodePlain(allocator, Response{
        .results = &.{.{ .successful = true }},
    });
    defer allocator.free(response_payload);
    const decoded_response = try rpc.decodePlainExact(allocator, Response, response_payload);
    defer ddsz.cdr.freeDecoded(Response, &decoded_response, allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded_response.results.len);
    try std.testing.expect(decoded_response.results[0].successful);
}

test "list and describe parameter responses round trip" {
    const rpc = ddsz.dds.rpc;
    const allocator = std.testing.allocator;

    const ListResponse = msg.rcl_interfaces.srv.ListParameters.Response;
    const list_payload = try rpc.encodePlain(allocator, ListResponse{
        .result = .{
            .names = &.{ .{ .value = "gain" }, .{ .value = "use_sim_time" } },
            .prefixes = &.{.{ .value = "a.b" }},
        },
    });
    defer allocator.free(list_payload);
    const list_response = try rpc.decodePlainExact(allocator, ListResponse, list_payload);
    defer ddsz.cdr.freeDecoded(ListResponse, &list_response, allocator);
    try std.testing.expectEqual(@as(usize, 2), list_response.result.names.len);
    try std.testing.expectEqualStrings("gain", list_response.result.names[0].value);

    const DescribeResponse = msg.rcl_interfaces.srv.DescribeParameters.Response;
    const describe_payload = try rpc.encodePlain(allocator, DescribeResponse{
        .descriptors = &.{.{
            .name = .{ .value = "label" },
            .type = ParameterType.string,
            .description = .{ .value = "a label" },
        }},
    });
    defer allocator.free(describe_payload);
    const describe_response = try rpc.decodePlainExact(allocator, DescribeResponse, describe_payload);
    defer ddsz.cdr.freeDecoded(DescribeResponse, &describe_response, allocator);
    try std.testing.expectEqual(@as(usize, 1), describe_response.descriptors.len);
    try std.testing.expectEqualStrings("label", describe_response.descriptors[0].name.value);
    try std.testing.expectEqual(ParameterType.string, describe_response.descriptors[0].type);
}
