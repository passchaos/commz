//! `ros2-msg-gen` — compile ROS 2 `.msg` / `.srv` / `.action` definitions
//! into Zig types.
//!
//! usage:
//!   ros2-msg-gen check   --interface-dir DIR [--dependency-dir DIR] [--packages a,b]
//!   ros2-msg-gen list    --interface-dir DIR [--dependency-dir DIR] [--packages a,b]
//!   ros2-msg-gen generate --interface-dir DIR [--dependency-dir DIR] [--packages a,b]
//!                        --out FILE [--no-docs]
const std = @import("std");
const msg_gen = @import("msg_gen");

fn usage() void {
    std.debug.print(
        \\usage: ros2-msg-gen <check|list|generate> [options]
        \\  --interface-dir DIR   interface package root (repeatable, required)
        \\  --dependency-dir DIR  extra package search root (repeatable), e.g. /opt/ros/humble/share
        \\  --packages a,b        restrict roots to these packages
        \\  --out FILE            output Zig file (generate only)
        \\  --no-docs             omit documentation comments
        \\  --allow-unresolved    warn (instead of failing) on missing type references
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next(); // argv[0]
    const command = args.next() orelse {
        usage();
        return error.InvalidArguments;
    };
    if (std.mem.eql(u8, command, "-h") or std.mem.eql(u8, command, "--help")) {
        usage();
        return;
    }

    var interface_dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer interface_dirs.deinit(init.gpa);
    var dependency_dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dependency_dirs.deinit(init.gpa);
    var package_filters: std.ArrayListUnmanaged([]const u8) = .empty;
    defer package_filters.deinit(init.gpa);
    var output: ?[]const u8 = null;
    var docs = true;
    var allow_unresolved = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--interface-dir")) {
            try interface_dirs.append(init.gpa, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.eql(u8, arg, "--dependency-dir")) {
            try dependency_dirs.append(init.gpa, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.eql(u8, arg, "--packages")) {
            const value = args.next() orelse return error.InvalidArguments;
            var iterator = std.mem.splitScalar(u8, value, ',');
            while (iterator.next()) |name| {
                if (name.len != 0) try package_filters.append(init.gpa, name);
            }
        } else if (std.mem.eql(u8, arg, "--out")) {
            output = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--no-docs")) {
            docs = false;
        } else if (std.mem.eql(u8, arg, "--allow-unresolved")) {
            allow_unresolved = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage();
            return;
        } else {
            std.debug.print("ros2-msg-gen: unknown option '{s}'\n", .{arg});
            usage();
            return error.InvalidArguments;
        }
    }

    if (interface_dirs.items.len == 0) {
        std.debug.print("ros2-msg-gen: at least one --interface-dir is required\n", .{});
        usage();
        return error.InvalidArguments;
    }
    const generate = std.mem.eql(u8, command, "generate");
    if (!generate and !std.mem.eql(u8, command, "check") and !std.mem.eql(u8, command, "list")) {
        std.debug.print("ros2-msg-gen: unknown command '{s}'\n", .{command});
        usage();
        return error.InvalidArguments;
    }
    if (generate and output == null) {
        std.debug.print("ros2-msg-gen: --out is required for generate\n", .{});
        usage();
        return error.InvalidArguments;
    }

    var registry = try msg_gen.Registry.init(init.gpa, init.io);
    defer registry.deinit();
    registry.allow_unresolved = allow_unresolved;

    for (interface_dirs.items) |dir| try registry.addInterfaceDir(dir);
    for (dependency_dirs.items) |dir| try registry.addSearchDir(dir);
    if (package_filters.items.len != 0) try registry.setRoots(package_filters.items);

    registry.resolveAndValidate() catch |err| {
        printDiagnostics(&registry);
        printWarnings(&registry);
        std.debug.print("ros2-msg-gen: {s}\n", .{@errorName(err)});
        return err;
    };
    printWarnings(&registry);

    if (std.mem.eql(u8, command, "check")) {
        printSummary(&registry);
        std.debug.print("ok\n", .{});
        return;
    }

    if (std.mem.eql(u8, command, "list")) {
        const types = try registry.listTypes(init.gpa);
        defer init.gpa.free(types);
        for (types) |type_ref| {
            std.debug.print("{s}/{s}/{s}\n", .{
                type_ref.package,
                type_ref.namespace.asString(),
                type_ref.name,
            });
        }
        std.debug.print("{d} types\n", .{types.len});
        return;
    }

    const generated = try msg_gen.codegen.generate(init.gpa, &registry, .{ .docs = docs });
    defer init.gpa.free(generated);
    try writeFile(init.io, output.?, generated);
    std.debug.print("wrote {s}\n", .{output.?});
}

fn printDiagnostics(registry: *msg_gen.Registry) void {
    for (registry.diagnostics.items.items) |diagnostic| {
        if (diagnostic.file.len == 0) {
            std.debug.print("error: {s}\n", .{diagnostic.message});
        } else if (diagnostic.line == 0) {
            std.debug.print("{s}: {s}\n", .{ diagnostic.file, diagnostic.message });
        } else {
            std.debug.print("{s}:{d}:{d}: {s}\n", .{
                diagnostic.file,
                diagnostic.line,
                diagnostic.column,
                diagnostic.message,
            });
        }
    }
}

fn printWarnings(registry: *msg_gen.Registry) void {
    for (registry.packageWarnings()) |warning| {
        std.debug.print("warning: {s}\n", .{warning});
    }
}

fn printSummary(registry: *msg_gen.Registry) void {
    var root_messages: usize = 0;
    var root_services: usize = 0;
    var root_actions: usize = 0;
    for (registry.rootPackages()) |root| {
        const package = registry.getPackage(root) orelse continue;
        var message_count: usize = 0;
        var iterator = package.messages.valueIterator();
        while (iterator.next()) |message| {
            if (message.namespace == .msg) message_count += 1;
        }
        root_messages += message_count;
        root_services += package.services.count();
        root_actions += package.actions.count();
    }
    var generated_messages: usize = 0;
    var package_iterator = registry.loadedPackages().valueIterator();
    while (package_iterator.next()) |package_ptr| {
        generated_messages += package_ptr.*.messages.count();
    }
    std.debug.print(
        "{d} root packages, {d} packages loaded, {d} messages, {d} services, {d} actions, {d} generated message types\n",
        .{
            registry.rootPackages().len,
            registry.loadedPackages().count(),
            root_messages,
            root_services,
            root_actions,
            generated_messages,
        },
    );
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        const directory = std.fs.path.dirname(path) orelse "/";
        const basename = std.fs.path.basename(path);
        var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
        defer dir.close(io);
        return dir.writeFile(io, .{ .sub_path = basename, .data = data });
    }
    return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}
