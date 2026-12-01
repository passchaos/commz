//! IDL-to-Zig compiler driver.
//!
//! Parses an IDL file, expands `#include` directives through a caller-provided
//! loader, resolves types and constants, and emits Zig source for the ddsz
//! comptime typed API.

const std = @import("std");
const ast = @import("idl/ast.zig");
const parser = @import("idl/parser.zig");
const sema = @import("idl/sema.zig");
const codegen = @import("idl/codegen.zig");

pub const Diagnostic = ast.Diagnostic;

pub const Loader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, system: bool) anyerror!?[]const u8,
};

pub const Options = struct {
    /// File name recorded in the generated header.
    source_name: []const u8 = "<input>",
    /// Directory used to resolve quoted includes.
    source_dir: []const u8 = ".",
    /// Additional include search directories (for `<...>` includes).
    include_dirs: []const []const u8 = &.{},
    loader: ?Loader = null,
    /// Emit ROS 2 DDS type names (`pkg::msg::dds_::Type_`).
    ros2_type_names: bool = false,
};

pub const Compiler = struct {
    arena: std.heap.ArenaAllocator,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    options: Options,
    seen_includes: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(gpa: std.mem.Allocator, options: Options) Compiler {
        return .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .options = options,
        };
    }

    pub fn deinit(self: *Compiler) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Compiler) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Compile one IDL source buffer. Returns generated Zig source; on error,
    /// `diagnostics` holds positioned messages.
    pub fn compileSource(self: *Compiler, source: []const u8) ![]const u8 {
        const gpa = self.arena.allocator();
        self.seen_includes.clearRetainingCapacity();
        const file = try parser.parse(gpa, source, &self.diagnostics);
        const definitions = try self.expand(gpa, file.definitions, self.options.source_dir, 0);
        const program = try sema.Program.build(gpa, .{ .definitions = definitions }, &self.diagnostics);
        return codegen.generate(gpa, program, .{
            .source_name = self.options.source_name,
            .ros2_type_names = self.options.ros2_type_names,
        });
    }

    fn expand(
        self: *Compiler,
        gpa: std.mem.Allocator,
        definitions: []const ast.Definition,
        directory: []const u8,
        depth: usize,
    ) ![]const ast.Definition {
        if (depth > 32) {
            try self.diagnostics.append(gpa, .{
                .line = 0,
                .column = 0,
                .message = "include nesting is too deep",
            });
            return error.InvalidIdl;
        }
        var out: std.ArrayList(ast.Definition) = .empty;
        for (definitions) |definition| {
            switch (definition) {
                .include => |include| {
                    const path = try self.resolveInclude(gpa, directory, include) orelse {
                        try self.diagnostics.append(gpa, .{
                            .line = include.loc.line,
                            .column = include.loc.column,
                            .message = try std.fmt.allocPrint(gpa, "include file not found: {s}", .{include.path}),
                        });
                        return error.InvalidIdl;
                    };
                    if (self.seen_includes.contains(path)) continue;
                    try self.seen_includes.put(gpa, path, {});
                    const bytes = try self.load(gpa, path, include.system) orelse {
                        try self.diagnostics.append(gpa, .{
                            .line = include.loc.line,
                            .column = include.loc.column,
                            .message = try std.fmt.allocPrint(gpa, "unable to read include file: {s}", .{path}),
                        });
                        return error.InvalidIdl;
                    };
                    const included = try parser.parse(gpa, bytes, &self.diagnostics);
                    const nested = try self.expand(gpa, included.definitions, dirName(path), depth + 1);
                    try out.appendSlice(gpa, nested);
                },
                else => try out.append(gpa, definition),
            }
        }
        return out.toOwnedSlice(gpa);
    }

    fn load(self: *Compiler, gpa: std.mem.Allocator, path: []const u8, system: bool) !?[]const u8 {
        const loader = self.options.loader orelse return null;
        return loader.load(loader.ctx, gpa, path, system);
    }

    fn resolveInclude(
        self: *Compiler,
        gpa: std.mem.Allocator,
        directory: []const u8,
        include: ast.IncludeDef,
    ) !?[]const u8 {
        if (self.options.loader == null) return null;
        if (!include.system and directory.len != 0) {
            const candidate = try joinPath(gpa, directory, include.path);
            if (try self.load(gpa, candidate, false) != null) return candidate;
        }
        for (self.options.include_dirs) |include_dir| {
            const candidate = try joinPath(gpa, include_dir, include.path);
            if (try self.load(gpa, candidate, include.system) != null) return candidate;
        }
        if (include.system or directory.len == 0) {
            if (try self.load(gpa, include.path, include.system) != null) {
                return try gpa.dupe(u8, include.path);
            }
        }
        return null;
    }
};

fn joinPath(gpa: std.mem.Allocator, directory: []const u8, path: []const u8) ![]const u8 {
    if (directory.len == 0) return gpa.dupe(u8, path);
    if (directory[directory.len - 1] == '/') {
        return std.fmt.allocPrint(gpa, "{s}{s}", .{ directory, path });
    }
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ directory, path });
}

pub fn dirName(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| {
        if (index == 0) return "/";
        return path[0..index];
    }
    return ".";
}

test "compiler expands includes through the loader" {
    const TestLoader = struct {
        fn load(ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, system: bool) anyerror!?[]const u8 {
            _ = system;
            const files: *const std.StringHashMapUnmanaged([]const u8) = @ptrCast(@alignCast(ctx.?));
            const source = files.get(path) orelse return null;
            const copy: []const u8 = try gpa.dupe(u8, source);
            return copy;
        }
    };

    var files: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer files.deinit(std.testing.allocator);
    try files.put(std.testing.allocator, "./common.idl", "module common { struct Header { long id; }; };");
    try files.put(std.testing.allocator, "./types.idl", "#include \"common.idl\"\nmodule demo { struct Sample { common::Header header; }; };");

    var compiler = Compiler.init(std.testing.allocator, .{
        .source_name = "types.idl",
        .loader = .{ .ctx = &files, .load = TestLoader.load },
    });
    defer compiler.deinit();
    const source =
        \\#include "common.idl"
        \\#include "types.idl"
        \\module app {
        \\  struct Envelope { demo::Sample sample; common::Header header; };
        \\};
    ;
    const generated = try compiler.compileSource(source);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const common = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const demo = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const app = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "header: __t_common_Header,") != null);
}

test "compiler reports missing includes" {
    var compiler = Compiler.init(std.testing.allocator, .{
        .loader = .{ .ctx = null, .load = struct {
            fn load(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: bool) anyerror!?[]const u8 {
                return null;
            }
        }.load },
    });
    defer compiler.deinit();
    try std.testing.expectError(error.InvalidIdl, compiler.compileSource("#include \"missing.idl\"\n"));
    try std.testing.expectEqual(@as(usize, 1), compiler.diagnostics.items.len);
}
