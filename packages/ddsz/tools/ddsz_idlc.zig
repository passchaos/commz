//! `ddsz-idlc` — compile an OMG IDL file into Zig types for the ddsz typed API.
//!
//! usage: ddsz-idlc [options] <input.idl>
//!   -o, --output <path>   write generated Zig to <path> (default: stdout)
//!   -I, --include <dir>   add an include search directory (repeatable)
//!   --ros2                emit ROS 2 DDS type names (pkg::msg::dds_::Type_)
//!   -h, --help            show this help

const std = @import("std");
const ddsz = @import("ddsz");

fn usage() void {
    std.debug.print(
        \\usage: ddsz-idlc [options] <input.idl>
        \\  -o, --output <path>   write generated Zig to <path> (default: stdout)
        \\  -I, --include <dir>   add an include search directory (repeatable)
        \\  --ros2                emit ROS 2 DDS type names (pkg::msg::dds_::Type_)
        \\  -h, --help            show this help
        \\
    , .{});
}

const LoaderState = struct {
    io: std.Io,
};

fn loadFile(ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, system: bool) anyerror!?[]const u8 {
    _ = system;
    const state: *LoaderState = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(state.io, path, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next(); // argv[0]

    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var ros2_type_names = false;
    var include_dirs: std.ArrayList([]const u8) = .empty;
    defer include_dirs.deinit(init.gpa);

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            output = args.next() orelse {
                usage();
                return error.InvalidArguments;
            };
        } else if (std.mem.eql(u8, arg, "-I") or std.mem.eql(u8, arg, "--include")) {
            const directory = args.next() orelse {
                usage();
                return error.InvalidArguments;
            };
            try include_dirs.append(init.gpa, directory);
        } else if (std.mem.eql(u8, arg, "--ros2")) {
            ros2_type_names = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage();
            return;
        } else if (arg.len != 0 and arg[0] == '-') {
            std.debug.print("ddsz-idlc: unknown option '{s}'\n", .{arg});
            usage();
            return error.InvalidArguments;
        } else if (input == null) {
            input = arg;
        } else {
            std.debug.print("ddsz-idlc: unexpected argument '{s}'\n", .{arg});
            usage();
            return error.InvalidArguments;
        }
    }

    const input_path = input orelse {
        usage();
        return error.InvalidArguments;
    };
    const source = std.Io.Dir.cwd().readFileAlloc(init.io, input_path, init.gpa, .unlimited) catch |err| {
        std.debug.print("ddsz-idlc: cannot read {s}: {t}\n", .{ input_path, err });
        return err;
    };

    var loader_state = LoaderState{ .io = init.io };
    var compiler = ddsz.idl.Compiler.init(init.gpa, .{
        .source_name = input_path,
        .source_dir = ddsz.idl.dirName(input_path),
        .include_dirs = include_dirs.items,
        .loader = .{ .ctx = &loader_state, .load = loadFile },
        .ros2_type_names = ros2_type_names,
    });
    defer compiler.deinit();

    const generated = compiler.compileSource(source) catch |err| {
        for (compiler.diagnostics.items) |diagnostic| {
            std.debug.print("{s}:{d}:{d}: {s}\n", .{
                input_path,
                diagnostic.line,
                diagnostic.column,
                diagnostic.message,
            });
        }
        return err;
    };

    if (output) |path| {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = generated });
    } else {
        try std.Io.File.stdout().writeStreamingAll(init.io, generated);
    }
}
