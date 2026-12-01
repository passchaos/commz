//! Package discovery, dependency resolution and type-reference validation.
const std = @import("std");
const model = @import("model.zig");
const names = @import("names.zig");
const parser = @import("parser.zig");

pub const PackageLocation = struct {
    name: []const u8,
    /// Directory containing `msg/`, `srv/` and/or `action/`.
    dir: []const u8,
    /// Directory this package was discovered in.
    search_dir: []const u8,
};

pub const TypeRef = struct {
    package: []const u8,
    namespace: model.Namespace,
    name: []const u8,
};

pub const Error = error{
    OutOfMemory,
    ParseFailed,
    PackageNotFound,
    InvalidPackageName,
    InvalidTypeReference,
};

/// Registry of ROS 2 interface packages.
///
/// The registry owns an arena; every model string, map key and diagnostic is
/// allocated from it and released by `deinit`.
pub const Registry = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: *std.heap.ArenaAllocator,
    search_dirs: std.ArrayListUnmanaged([]const u8) = .empty,
    locations: std.StringHashMapUnmanaged(PackageLocation) = .empty,
    packages: std.StringHashMapUnmanaged(*model.Package) = .empty,
    roots: std.ArrayListUnmanaged([]const u8) = .empty,
    warnings: std.ArrayListUnmanaged([]const u8) = .empty,
    diagnostics: parser.Diagnostics,
    /// Downgrade unresolved type references to warnings (`check` corpus
    /// scans, where some types are defined in `.idl` files only).
    allow_unresolved: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !Registry {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(gpa);
        var registry = Registry{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .diagnostics = undefined,
        };
        registry.diagnostics = parser.Diagnostics.init(arena.allocator());
        return registry;
    }

    pub fn deinit(self: *Registry) void {
        self.diagnostics.deinit();
        self.arena.deinit();
        self.gpa.destroy(self.arena);
        self.* = undefined;
    }

    fn alloc(self: *Registry) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Add a directory that may be a package itself or contain packages.
    pub fn addSearchDir(self: *Registry, path: []const u8) !void {
        const allocator = self.alloc();
        const dir_path = try allocator.dupe(u8, path);
        try self.search_dirs.append(allocator, dir_path);

        if (try isPackageDir(self.io, dir_path)) {
            const package_name = try allocator.dupe(u8, std.fs.path.basename(dir_path));
            try self.insertLocation(package_name, dir_path, dir_path);
            return;
        }

        var dir = openIterableDir(self.io, dir_path) catch return error.PackageNotFound;
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (!names.isValidPackageName(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            if (!(try isPackageDir(self.io, child))) continue;
            const package_name = try allocator.dupe(u8, entry.name);
            try self.insertLocation(package_name, child, dir_path);
        }
    }

    /// Add an interface directory and mark every package inside it as a root.
    pub fn addInterfaceDir(self: *Registry, path: []const u8) !void {
        try self.addSearchDir(path);
        var iterator = self.locations.valueIterator();
        while (iterator.next()) |location| {
            if (std.mem.eql(u8, location.search_dir, path) or std.mem.eql(u8, location.dir, path)) {
                try self.addRoot(location.name);
            }
        }
    }

    /// Restrict generation roots to the named packages.
    pub fn setRoots(self: *Registry, package_names: []const []const u8) !void {
        self.roots.clearRetainingCapacity();
        for (package_names) |name| {
            if (!self.locations.contains(name)) return error.PackageNotFound;
            try self.addRoot(name);
        }
    }

    fn addRoot(self: *Registry, name: []const u8) !void {
        for (self.roots.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try self.roots.append(self.alloc(), name);
        std.mem.sort([]const u8, self.roots.items, {}, lessThanString);
    }

    fn insertLocation(self: *Registry, package_name: []const u8, dir: []const u8, search_dir: []const u8) !void {
        if (!names.isValidPackageName(package_name)) return;
        if (self.locations.get(package_name)) |existing| {
            if (!std.mem.eql(u8, existing.dir, dir)) {
                const warning = try std.fmt.allocPrint(
                    self.alloc(),
                    "package `{s}` found in both `{s}` and `{s}`; using the first one",
                    .{ package_name, existing.dir, dir },
                );
                try self.warnings.append(self.alloc(), warning);
            }
            return;
        }
        try self.locations.put(self.alloc(), package_name, .{
            .name = package_name,
            .dir = dir,
            .search_dir = search_dir,
        });
    }

    pub fn rootPackages(self: *const Registry) []const []const u8 {
        return self.roots.items;
    }

    pub fn packageWarnings(self: *const Registry) []const []const u8 {
        return self.warnings.items;
    }

    pub fn packageLocations(self: *const Registry) *const std.StringHashMapUnmanaged(PackageLocation) {
        return &self.locations;
    }

    pub fn loadedPackages(self: *const Registry) *const std.StringHashMapUnmanaged(*model.Package) {
        return &self.packages;
    }

    pub fn getPackage(self: *Registry, name: []const u8) ?*model.Package {
        return self.packages.get(name);
    }

    /// Install a package constructed programmatically (tests or custom
    /// interface sources).
    pub fn addPackage(self: *Registry, package: *model.Package) !void {
        try self.packages.put(self.alloc(), package.name, package);
    }

    /// Load and parse a package by name.
    pub fn loadPackage(self: *Registry, name: []const u8) !*model.Package {
        if (self.packages.get(name)) |package| return package;
        const location = self.locations.get(name) orelse {
            try self.addDiagnostic("", 0, try std.fmt.allocPrint(
                self.alloc(),
                "package `{s}` was not found in the configured search directories",
                .{name},
            ));
            return error.PackageNotFound;
        };

        const allocator = self.alloc();
        const package = try allocator.create(model.Package);
        package.* = .{ .name = location.name };

        try self.parseMessageDir(package, location.dir);
        try self.parseServiceDir(package, location.dir);
        try self.parseActionDir(package, location.dir);

        try self.packages.put(allocator, package.name, package);
        return package;
    }

    fn parseMessageDir(self: *Registry, package: *model.Package, base_dir: []const u8) !void {
        const allocator = self.alloc();
        const dir_path = try std.fs.path.join(allocator, &.{ base_dir, "msg" });
        var files = try listFilesWithExtension(self.io, allocator, dir_path, ".msg");
        defer files.deinit(allocator);
        for (files.items) |file_name| {
            const stem = file_name[0 .. file_name.len - 4];
            if (!names.isValidMessageName(stem)) {
                try self.addDiagnostic(file_name, 0, try std.fmt.allocPrint(
                    allocator,
                    "`{s}` is not a valid message name",
                    .{stem},
                ));
                return error.InvalidPackageName;
            }
            const file_path = try std.fs.path.join(allocator, &.{ dir_path, file_name });
            const source = try readFileAlloc(self.io, allocator, file_path);
            const spec = parser.parseMessage(
                allocator,
                package.name,
                try allocator.dupe(u8, stem),
                source,
                file_path,
                &self.diagnostics,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseFailed => return error.ParseFailed,
            };
            try package.messages.put(allocator, spec.name, spec);
        }
    }

    fn parseServiceDir(self: *Registry, package: *model.Package, base_dir: []const u8) !void {
        const allocator = self.alloc();
        const dir_path = try std.fs.path.join(allocator, &.{ base_dir, "srv" });
        var files = try listFilesWithExtension(self.io, allocator, dir_path, ".srv");
        defer files.deinit(allocator);
        for (files.items) |file_name| {
            const stem = file_name[0 .. file_name.len - 4];
            if (!names.isValidMessageName(stem)) {
                try self.addDiagnostic(file_name, 0, try std.fmt.allocPrint(
                    allocator,
                    "`{s}` is not a valid service name",
                    .{stem},
                ));
                return error.InvalidPackageName;
            }
            const file_path = try std.fs.path.join(allocator, &.{ dir_path, file_name });
            const source = try readFileAlloc(self.io, allocator, file_path);
            const spec = parser.parseService(
                allocator,
                package.name,
                try allocator.dupe(u8, stem),
                source,
                file_path,
                &self.diagnostics,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseFailed => return error.ParseFailed,
            };
            try package.messages.put(allocator, spec.request.name, spec.request);
            try package.messages.put(allocator, spec.response.name, spec.response);
            try package.services.put(allocator, spec.name, spec);
        }
    }

    fn parseActionDir(self: *Registry, package: *model.Package, base_dir: []const u8) !void {
        const allocator = self.alloc();
        const dir_path = try std.fs.path.join(allocator, &.{ base_dir, "action" });
        var files = try listFilesWithExtension(self.io, allocator, dir_path, ".action");
        defer files.deinit(allocator);
        for (files.items) |file_name| {
            const stem = file_name[0 .. file_name.len - 7];
            if (!names.isValidMessageName(stem)) {
                try self.addDiagnostic(file_name, 0, try std.fmt.allocPrint(
                    allocator,
                    "`{s}` is not a valid action name",
                    .{stem},
                ));
                return error.InvalidPackageName;
            }
            const file_path = try std.fs.path.join(allocator, &.{ dir_path, file_name });
            const source = try readFileAlloc(self.io, allocator, file_path);
            const spec = parser.parseAction(
                allocator,
                package.name,
                try allocator.dupe(u8, stem),
                source,
                file_path,
                &self.diagnostics,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseFailed => return error.ParseFailed,
            };
            for (spec.expanded) |message| {
                try package.messages.put(allocator, message.name, message);
            }
            try package.actions.put(allocator, spec.name, spec);
        }
    }

    /// Load roots and all transitive dependencies.
    pub fn resolve(self: *Registry) !void {
        const allocator = self.alloc();
        var queue: std.ArrayListUnmanaged([]const u8) = .empty;
        defer queue.deinit(allocator);
        for (self.roots.items) |root| try queue.append(allocator, root);

        var visited: std.StringHashMapUnmanaged(void) = .empty;
        defer visited.deinit(allocator);

        var index: usize = 0;
        while (index < queue.items.len) : (index += 1) {
            const name = queue.items[index];
            if (visited.contains(name)) continue;
            try visited.put(allocator, name, {});
            const package = self.loadPackage(name) catch |err| switch (err) {
                error.PackageNotFound => if (self.allow_unresolved) {
                    try self.warnings.append(self.alloc(), try std.fmt.allocPrint(
                        self.alloc(),
                        "package `{s}` was not found; unresolved references are ignored",
                        .{name},
                    ));
                    continue;
                } else return err,
                else => return err,
            };
            var iterator = package.messages.valueIterator();
            while (iterator.next()) |message| {
                for (message.fields) |field| {
                    const dependency = switch (field.ty.base) {
                        .named => |named| named.package,
                        .builtin => continue,
                    };
                    if (!visited.contains(dependency) and
                        !containsName(queue.items[index + 1 ..], dependency))
                    {
                        try queue.append(allocator, dependency);
                    }
                }
            }
        }
    }

    /// Validate that every named field reference resolves to a loaded type.
    pub fn validate(self: *Registry) !void {
        var package_iterator = self.packages.valueIterator();
        while (package_iterator.next()) |package_ptr| {
            const package = package_ptr.*;
            var message_iterator = package.messages.valueIterator();
            while (message_iterator.next()) |message| {
                for (message.fields) |field| {
                    const named = switch (field.ty.base) {
                        .named => |value| value,
                        .builtin => continue,
                    };
                    const target = self.packages.get(named.package) orelse {
                        const text = try std.fmt.allocPrint(
                            self.alloc(),
                            "{s}/{s}/{s}: field `{s}` references package `{s}`, which is not loaded",
                            .{ message.package, message.namespace.asString(), message.name, field.name, named.package },
                        );
                        if (self.allow_unresolved) {
                            try self.warnings.append(self.alloc(), text);
                            continue;
                        }
                        try self.addDiagnostic(message.source orelse "", 0, text);
                        return error.InvalidTypeReference;
                    };
                    if (!target.containsType(named.namespace, named.name)) {
                        const text = try std.fmt.allocPrint(
                            self.alloc(),
                            "{s}/{s}/{s}: field `{s}` references unknown type `{s}/{s}/{s}`",
                            .{
                                message.package,
                                message.namespace.asString(),
                                message.name,
                                field.name,
                                named.package,
                                named.namespace.asString(),
                                named.name,
                            },
                        );
                        if (self.allow_unresolved) {
                            try self.warnings.append(self.alloc(), text);
                            continue;
                        }
                        try self.addDiagnostic(message.source orelse "", 0, text);
                        return error.InvalidTypeReference;
                    }
                }
            }
        }
    }

    pub fn resolveAndValidate(self: *Registry) !void {
        try self.resolve();
        try self.validate();
    }

    /// All loaded types, sorted by package/namespace/name.
    pub fn listTypes(self: *Registry, allocator: std.mem.Allocator) ![]TypeRef {
        var list: std.ArrayListUnmanaged(TypeRef) = .empty;
        errdefer list.deinit(allocator);
        var package_iterator = self.packages.valueIterator();
        while (package_iterator.next()) |package_ptr| {
            var message_iterator = package_ptr.*.messages.valueIterator();
            while (message_iterator.next()) |message| {
                try list.append(allocator, .{
                    .package = message.package,
                    .namespace = message.namespace,
                    .name = message.name,
                });
            }
        }
        std.mem.sort(TypeRef, list.items, {}, lessThanTypeRef);
        return list.toOwnedSlice(allocator);
    }

    fn addDiagnostic(self: *Registry, file: []const u8, line: usize, message: []const u8) !void {
        try self.diagnostics.add(file, line, 0, message);
    }
};

fn containsName(items: []const []const u8, name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessThanTypeRef(_: void, a: TypeRef, b: TypeRef) bool {
    if (!std.mem.eql(u8, a.package, b.package)) return std.mem.lessThan(u8, a.package, b.package);
    if (a.namespace != b.namespace) return @intFromEnum(a.namespace) < @intFromEnum(b.namespace);
    return std.mem.lessThan(u8, a.name, b.name);
}

fn openIterableDir(io: std.Io, path: []const u8) !std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    }
    return std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

fn isPackageDir(io: std.Io, path: []const u8) !bool {
    var dir = openIterableDir(io, path) catch return false;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "msg") or
            std.mem.eql(u8, entry.name, "srv") or
            std.mem.eql(u8, entry.name, "action"))
        {
            return true;
        }
    }
    return false;
}

fn listFilesWithExtension(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    extension: []const u8,
) !std.ArrayListUnmanaged([]const u8) {
    var result: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer result.deinit(allocator);
    var dir = openIterableDir(io, dir_path) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, extension)) continue;
        try result.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, result.items, {}, lessThanString);
    return result;
}

fn readFileAlloc(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        const directory = std.fs.path.dirname(path) orelse "/";
        const basename = std.fs.path.basename(path);
        var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, basename, allocator, .unlimited);
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
}
