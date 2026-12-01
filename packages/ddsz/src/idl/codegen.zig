//! Zig source generation for the ddsz IDL compiler.
//!
//! Generated types use the ddsz comptime typed API: plain Zig structs/enums/
//! unions, `ddsz.cdr.Str` for strings, slices for sequences, `ddsz.Map` for
//! maps, `ddsz.Alias` for typedefs and the `AppendableNamed`/`MutableNamed`/
//! `AppendableEnum` wrappers for XTypes extensibility.
//!
//! Type references in generated field types go through file-scope aliases
//! (`__t_demo_Point = demo.Point`). This keeps nested modules ergonomic while
//! remaining correct when an IDL declaration shadows a module name.

const std = @import("std");
const ast = @import("ast.zig");
const sema = @import("sema.zig");

pub const Diagnostic = ast.Diagnostic;
pub const Error = error{ InvalidIdl, OutOfMemory };

const member_ids = @import("member_ids.zig");

pub const Options = struct {
    /// File name recorded in the generated header.
    source_name: []const u8 = "<input>",
    /// Emit ROS 2 DDS type names (`pkg::msg::dds_::Type_`) instead of the
    /// plain IDL names, so generated endpoints match real ROS 2 nodes.
    ros2_type_names: bool = false,
};

pub const Generator = struct {
    gpa: std.mem.Allocator,
    program: *sema.Program,
    diagnostics: *std.ArrayList(Diagnostic),
    options: Options,
    out: std.ArrayList(u8) = .empty,
    lib: []const u8 = "ddsz",
    /// All simple declaration names, used to pick collision-free helper names.
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// Fully qualified IDL name -> file-scope Zig alias.
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn generate(
        gpa: std.mem.Allocator,
        program: *sema.Program,
        options: Options,
    ) Error![]u8 {
        const generator = try gpa.create(Generator);
        generator.* = .{
            .gpa = gpa,
            .program = program,
            .diagnostics = program.diagnostics,
            .options = options,
        };
        try generator.collectNames(program.root);
        generator.lib = generator.chooseLib();
        try generator.assignAliases(program.root);
        try generator.emitHeader();
        try generator.emitModule(program.root, 0);
        try generator.emitAliases(program.root);
        return generator.out.toOwnedSlice(gpa);
    }

    fn fmt(self: *Generator, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.gpa, format, args);
    }

    /// DDS type name for a declaration. With `--ros2`, `<pkg>::msg::Name`
    /// becomes `<pkg>::msg::dds_::Name_` (and likewise for `srv`/`action`),
    /// which is the name real ROS 2 nodes advertise.
    fn typeName(self: *Generator, fq_name: []const u8) ![]const u8 {
        if (!self.options.ros2_type_names) return fq_name;
        const markers = [_][]const u8{ "::msg::", "::srv::", "::action::" };
        var split: ?usize = null;
        var split_len: usize = 0;
        for (markers) |marker| {
            if (std.mem.lastIndexOf(u8, fq_name, marker)) |index| {
                if (split == null or index > split.?) {
                    split = index;
                    split_len = marker.len;
                }
            }
        }
        const start = split orelse return fq_name;
        const type_start = start + split_len;
        if (type_start >= fq_name.len) return fq_name;
        return self.fmt("{s}dds_::{s}_", .{ fq_name[0..type_start], fq_name[type_start..] });
    }

    fn collectNames(self: *Generator, module: *sema.ModuleNode) Error!void {
        for (module.items.items) |item| {
            switch (item) {
                .module => |child| {
                    try self.names.put(self.gpa, child.name, {});
                    try self.collectNames(child);
                },
                .symbol => |symbol| {
                    const simple = simpleName(symbol.fq_name);
                    try self.names.put(self.gpa, simple, {});
                },
            }
        }
    }

    fn chooseLib(self: *Generator) []const u8 {
        const candidates = [_][]const u8{ "ddsz", "ddsz_lib", "_ddsz", "__ddsz" };
        for (candidates) |candidate| {
            if (!self.names.contains(candidate)) return candidate;
        }
        return "__ddsz";
    }

    fn assignAliases(self: *Generator, module: *sema.ModuleNode) Error!void {
        for (module.items.items) |item| {
            switch (item) {
                .module => |child| try self.assignAliases(child),
                .symbol => |symbol| {
                    if (symbol.kind == .const_) continue;
                    const flattened = try flattenName(self.gpa, symbol.fq_name);
                    var candidate = try self.fmt("__t_{s}", .{flattened});
                    var counter: usize = 2;
                    while (self.names.contains(candidate)) {
                        candidate = try self.fmt("__t_{s}_{d}", .{ flattened, counter });
                        counter += 1;
                    }
                    try self.names.put(self.gpa, candidate, {});
                    try self.aliases.put(self.gpa, symbol.fq_name, candidate);
                },
            }
        }
    }

    fn emitHeader(self: *Generator) !void {
        try self.out.print(self.gpa,
            \\//! Generated by ddsz-idlc from {s}. Do not edit.
            \\//!
            \\//! Types use the ddsz comptime typed API; pass the `<Name>TypeName`
            \\//! constants to `createWriter`/`createReader`, and `<Name>Keys` to
            \\//! `ddsz.KeyedWriter`/`ddsz.KeyedReader` for keyed topics.
            \\const {s} = @import("ddsz");
            \\
            \\
        , .{ self.options.source_name, self.lib });
    }

    fn emitModule(self: *Generator, module: *sema.ModuleNode, level: usize) !void {
        _ = try member_ids.annotation(self.program, .{}, module.annotations);
        if (module.name.len != 0) {
            try self.indent(level);
            try self.out.print(self.gpa, "pub const {s} = struct {{\n", .{try sema.zigIdent(self.gpa, module.name)});
        }
        const child_level = if (module.name.len != 0) level + 1 else level;
        for (module.items.items, 0..) |item, index| {
            switch (item) {
                .module => |child| try self.emitModule(child, child_level),
                .symbol => |symbol| try self.emitSymbol(symbol, child_level),
            }
            if (index + 1 != module.items.items.len) {
                try self.out.append(self.gpa, '\n');
            }
        }
        if (module.name.len != 0) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "};\n");
        }
    }

    fn emitAliases(self: *Generator, module: *sema.ModuleNode) !void {
        for (module.items.items) |item| {
            switch (item) {
                .module => |child| try self.emitAliases(child),
                .symbol => |symbol| {
                    if (symbol.kind == .const_) continue;
                    const alias = self.aliases.get(symbol.fq_name) orelse continue;
                    try self.out.print(self.gpa, "const {s} = {s};\n", .{ alias, symbol.zig_path });
                },
            }
        }
    }

    fn indent(self: *Generator, level: usize) !void {
        try self.out.appendNTimes(self.gpa, ' ', level * 4);
    }

    fn rejectAnnotations(
        self: *Generator,
        loc: ast.Loc,
        annotations: []const ast.Annotation,
        comptime names: []const []const u8,
    ) Error!void {
        for (annotations) |annotation| {
            inline for (names) |name| {
                if (std.mem.eql(u8, annotation.name, name)) {
                    return self.program.failAt(loc, "@{s} is not supported", .{name});
                }
            }
        }
    }

    fn emitSymbol(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        switch (symbol.kind) {
            .struct_ => try self.emitStruct(symbol, level),
            .enum_ => try self.emitEnum(symbol, level),
            .union_ => try self.emitUnion(symbol, level),
            .bitmask => try self.emitBitmask(symbol, level),
            .bitset => try self.emitBitset(symbol, level),
            .typedef => try self.emitTypedef(symbol, level),
            .const_ => try self.emitConst(symbol, level),
        }
    }

    fn emitStruct(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.struct_;
        const extensibility = try self.program.extensibility(definition.loc, definition.annotations);
        try self.rejectAnnotations(definition.loc, definition.annotations, &.{"non_serialized"});
        const name = try sema.zigIdent(self.gpa, definition.name);
        const type_name = try self.typeName(symbol.fq_name);

        if (extensibility == .final) {
            try self.indent(level);
            try self.out.print(self.gpa, "pub const {s} = struct {{\n", .{name});
            try self.emitStructFields(symbol, definition, level + 1);
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "};\n");
        } else {
            const inner = try self.uniqueName(try self.fmt("__inner_{s}", .{definition.name}));
            try self.indent(level);
            try self.out.print(self.gpa, "pub const {s} = struct {{\n", .{inner});
            try self.emitStructFields(symbol, definition, level + 1);
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "};\n");
            try self.indent(level);
            const wrapper = if (extensibility == .appendable)
                try self.fmt("{s}.AppendableNamed({s}, \"{s}\")", .{ self.lib, inner, type_name })
            else
                try self.fmt("{s}.MutableNamed({s}, \"{s}\")", .{ self.lib, inner, type_name });
            try self.out.print(self.gpa, "pub const {s} = {s};\n", .{ name, wrapper });
        }

        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = \"{s}\";\n", .{
            try companionName(self.gpa, definition.name, "TypeName"),
            type_name,
        });
        if (hasKeys(definition.members)) {
            try self.indent(level);
            try self.out.print(self.gpa, "pub const {s} = &[_][]const u8{{", .{
                try companionName(self.gpa, definition.name, "Keys"),
            });
            var first = true;
            for (definition.members) |member| {
                if (sema.Program.findAnnotation(member.annotations, "key") == null) continue;
                for (member.declarators) |declarator| {
                    if (!first) try self.out.appendSlice(self.gpa, ", ");
                    first = false;
                    try self.out.print(self.gpa, "\"{s}\"", .{declarator.name});
                }
            }
            try self.out.appendSlice(self.gpa, "};\n");
        }
    }

    fn emitMemberIds(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        if (try member_ids.effective(self.program, symbol) == .hash) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_autoid_hash = true;\n");
        }
        // IDL `@id`/`@hashid` and `@autoid(HASH)` drive the CDR mutable
        // member ids and the TypeObjects. The ids are emitted only when they
        // differ from the implicit sequential order.
        if (try member_ids.resolve(self.program, symbol)) |ids| {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_member_ids = [_]u32{ ");
            for (ids, 0..) |value, index| {
                if (index != 0) try self.out.appendSlice(self.gpa, ", ");
                try self.out.print(self.gpa, "{d}", .{value});
            }
            try self.out.appendSlice(self.gpa, " };\n");
        }
        const hash_annotations = try member_ids.hashAnnotations(self.program, symbol);
        if (hash_annotations.len != 0) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_hash_ids = .{\n");
            for (hash_annotations) |ann| {
                try self.indent(level + 1);
                try self.out.print(self.gpa, ".{{ .name = {s}, .value = {s} }},\n", .{
                    try zigStringLiteral(self.gpa, ann.name), try zigStringLiteral(self.gpa, ann.value),
                });
            }
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "};\n");
        }
    }

    fn emitStructFields(self: *Generator, symbol: *sema.Symbol, definition: *const ast.StructDef, level: usize) Error!void {
        try self.indent(level);
        try self.out.print(self.gpa, "pub const xtypes_type_name = \"{s}\";\n", .{try self.typeName(symbol.fq_name)});
        try self.emitMemberIds(symbol, level);

        var has_keys = false;
        for (definition.members) |member| {
            if (sema.Program.findAnnotation(member.annotations, "key") != null) has_keys = true;
        }
        if (has_keys) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_key_fields = &[_][]const u8{ ");
            var first = true;
            for (definition.members) |member| {
                if (sema.Program.findAnnotation(member.annotations, "key") == null) continue;
                for (member.declarators) |declarator| {
                    if (!first) try self.out.appendSlice(self.gpa, ", ");
                    first = false;
                    try self.out.print(self.gpa, "\"{s}\"", .{declarator.name});
                }
            }
            try self.out.appendSlice(self.gpa, " };\n");
        }

        var has_must_understand = false;
        for (definition.members) |member| {
            if (sema.Program.findAnnotation(member.annotations, "must_understand") != null) has_must_understand = true;
        }
        if (has_must_understand) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_must_understand = &[_][]const u8{ ");
            var first = true;
            for (definition.members) |member| {
                if (sema.Program.findAnnotation(member.annotations, "must_understand") == null) continue;
                for (member.declarators) |declarator| {
                    if (!first) try self.out.appendSlice(self.gpa, ", ");
                    first = false;
                    try self.out.print(self.gpa, "\"{s}\"", .{declarator.name});
                }
            }
            try self.out.appendSlice(self.gpa, " };\n");
        }

        var has_non_serialized = false;
        for (definition.members) |member| {
            if (sema.Program.findAnnotation(member.annotations, "non_serialized") != null) has_non_serialized = true;
        }
        if (has_non_serialized) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_non_serialized = &[_][]const u8{ ");
            var first = true;
            for (definition.members) |member| {
                if (sema.Program.findAnnotation(member.annotations, "non_serialized") == null) continue;
                for (member.declarators) |declarator| {
                    if (!first) try self.out.appendSlice(self.gpa, ", ");
                    first = false;
                    try self.out.print(self.gpa, "\"{s}\"", .{declarator.name});
                }
            }
            try self.out.appendSlice(self.gpa, " };\n");
        }

        const FieldDefault = struct {
            name: []const u8,
            type_expr: []const u8,
            /// Rendered IDL `@default` value, empty when the field has none.
            expr: []const u8 = "",
        };
        var all_fields: std.ArrayList(FieldDefault) = .empty;
        defer all_fields.deinit(self.gpa);
        var defaulted: std.ArrayList(FieldDefault) = .empty;
        defer defaulted.deinit(self.gpa);

        for (definition.members) |member| {
            // @external only changes the language mapping (pointers); the
            // wire format is identical, so it is accepted as a no-op.
            const is_key = sema.Program.findAnnotation(member.annotations, "key") != null;
            const is_optional = sema.Program.findAnnotation(member.annotations, "optional") != null;
            const is_non_serialized = sema.Program.findAnnotation(member.annotations, "non_serialized") != null;
            if (is_key and is_optional) {
                return self.program.failAt(member.loc, "@key cannot be combined with @optional", .{});
            }
            if (is_key and is_non_serialized) {
                return self.program.failAt(member.loc, "@key cannot be combined with @non_serialized", .{});
            }
            if (is_key) {
                if (try self.typeIsNonKeyedStruct(symbol.scope, member.type_spec, 0)) {
                    return self.program.failAt(member.loc, "key member '{s}' has a struct type without key fields", .{member.declarators[0].name});
                }
            }
            for (member.declarators) |declarator| {
                var type_expr = try self.typeExpr(symbol.scope, member.loc, member.type_spec);
                type_expr = try self.withDims(type_expr, declarator.dims, symbol.scope, declarator.loc);
                if (is_optional) type_expr = try self.fmt("?{s}", .{type_expr});
                const name = try sema.zigIdent(self.gpa, declarator.name);
                const default_expr = try self.memberDefaultExpr(
                    symbol.scope,
                    member.loc,
                    member.annotations,
                    member.type_spec,
                    declarator.dims,
                );
                try self.indent(level);
                if (default_expr) |expr| {
                    try self.out.print(self.gpa, "{s}: {s} = {s},\n", .{ name, type_expr, expr });
                    try defaulted.append(self.gpa, .{ .name = name, .type_expr = type_expr, .expr = expr });
                } else {
                    try self.out.print(self.gpa, "{s}: {s},\n", .{ name, type_expr });
                }
                try all_fields.append(self.gpa, .{
                    .name = name,
                    .type_expr = type_expr,
                    .expr = default_expr orelse "",
                });
            }
        }

        // IDL `@default` values initialize the member when it is absent from
        // the serialized data (mutable members and appendable type evolution).
        // `xtypesDefaultValue` covers every field so the CDR decoder can start
        // from the declared defaults instead of zeroes.
        if (defaulted.items.len != 0) {
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub fn xtypesDefaultValue() @This() {\n");
            try self.indent(level + 1);
            try self.out.appendSlice(self.gpa, "return .{\n");
            for (all_fields.items) |field| {
                try self.indent(level + 2);
                if (field.expr.len != 0) {
                    try self.out.print(self.gpa, ".{s} = {s},\n", .{ field.name, field.expr });
                } else {
                    try self.out.print(self.gpa, ".{s} = {s}.cdr.defaultValue({s}),\n", .{
                        field.name,
                        self.lib,
                        field.type_expr,
                    });
                }
            }
            try self.indent(level + 1);
            try self.out.appendSlice(self.gpa, "};\n");
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "}\n");

            try self.indent(level);
            try self.out.appendSlice(self.gpa, "pub const xtypes_member_defaults = .{\n");
            for (defaulted.items) |field| {
                try self.indent(level + 1);
                try self.out.print(self.gpa, ".{s} = @as({s}, {s}),\n", .{
                    field.name,
                    field.type_expr,
                    field.expr,
                });
            }
            try self.indent(level);
            try self.out.appendSlice(self.gpa, "};\n");
        }
    }

    /// Render the member's IDL `@default` annotation as a Zig expression.
    /// Composite defaults (arrays, sequences, maps, structs and unions) are
    /// accepted but not materialized: rosidl encodes them as strings and the
    /// DDS wire format never carries default values.
    fn memberDefaultExpr(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        annotations: []const ast.Annotation,
        type_spec: *const ast.TypeSpec,
        dims: []const *ast.Expr,
    ) Error!?[]const u8 {
        const annotation = sema.Program.findAnnotation(annotations, "default") orelse return null;
        if (annotation.args.len != 1) {
            return self.program.failAt(loc, "@default expects one value", .{});
        }
        const arg = annotation.args[0];
        if (arg.name) |name| {
            if (!std.mem.eql(u8, name, "value")) {
                return self.program.failAt(loc, "@default expects the 'value' argument", .{});
            }
        }
        const value = try self.program.constValue(scope, loc, arg.value);
        // Arrays and sequences carry rosidl's composite defaults as a string
        // tuple, e.g. @default(value="(0, 1, 255)").
        if (try self.compositeDefaultExpr(scope, loc, type_spec, dims, value)) |expr| return expr;
        if (dims.len != 0) return null;
        return self.defaultValueExpr(scope, loc, type_spec, value, 0);
    }

    const CompositeDefault = struct {
        scope: []const []const u8,
        element: ElementInfo,
        array_len: ?usize = null,
        sequence_bound: ?u32 = null,
        is_sequence: bool = false,
        /// Number of `ddsz.Alias` wrappers around the array/sequence.
        alias_wrap: usize = 0,
        /// Full Zig type expression of the array or sequence.
        type_expr: []const u8,
    };

    const ElementInfo = struct {
        /// Scope where the declared element type resolves.
        scope: []const []const u8,
        /// Element type as written (may be a named typedef).
        declared: *const ast.TypeSpec,
        /// Underlying primitive/string spec or enum symbol.
        kind: union(enum) {
            primitive: *const ast.TypeSpec,
            enum_: *sema.Symbol,
        },
        /// Number of `ddsz.Alias` wrappers on the element type.
        alias_wrap: usize = 0,
    };

    const TupleValue = union(enum) {
        boolean: bool,
        int: i128,
        float: f64,
        string: []const u8,
        identifier: []const u8,
    };

    /// Resolve an array/sequence element to a primitive, string or enum,
    /// following typedefs and counting the `ddsz.Alias` wrappers.
    fn elementInfo(
        self: *Generator,
        scope: []const []const u8,
        type_spec: *const ast.TypeSpec,
        depth: usize,
    ) ?ElementInfo {
        if (depth > 8) return null;
        switch (type_spec.*) {
            .primitive, .string => return .{
                .scope = scope,
                .declared = type_spec,
                .kind = .{ .primitive = type_spec },
            },
            .named => |name| {
                const symbol = self.program.resolve(scope, name) orelse return null;
                switch (symbol.kind) {
                    .enum_ => return .{
                        .scope = scope,
                        .declared = type_spec,
                        .kind = .{ .enum_ = symbol },
                    },
                    .typedef => {
                        const typedef = symbol.definition.typedef;
                        if (typedef.dims.len != 0) return null;
                        var inner = self.elementInfo(symbol.scope, typedef.type_spec, depth + 1) orelse return null;
                        inner.scope = scope;
                        inner.declared = type_spec;
                        inner.alias_wrap += 1;
                        return inner;
                    },
                    else => return null,
                }
            },
            else => return null,
        }
    }

    /// Resolve a member type to an array or sequence of primitive, string or
    /// enum elements. Returns null for anything else, keeping the historical
    /// accept-but-do-not-materialize behavior for unsupported composites.
    fn compositeDefaultType(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        type_spec: *const ast.TypeSpec,
        dims: []const *ast.Expr,
        depth: usize,
    ) Error!?CompositeDefault {
        if (depth > 8) return null;
        if (dims.len != 0) {
            if (dims.len != 1) return null;
            const element = self.elementInfo(scope, type_spec, 0) orelse return null;
            const len = try self.program.constInt(scope, loc, dims[0]);
            if (len <= 0 or len > 1 << 20) return null;
            const element_expr = try self.typeExpr(element.scope, loc, element.declared);
            return .{
                .scope = element.scope,
                .element = element,
                .array_len = @intCast(len),
                .type_expr = try self.fmt("[{d}]{s}", .{ len, element_expr }),
            };
        }
        switch (type_spec.*) {
            .sequence => |sequence| {
                const element = self.elementInfo(scope, sequence.element, 0) orelse return null;
                const element_expr = try self.typeExpr(element.scope, loc, element.declared);
                if (sequence.bound) |bound_expr| {
                    const bound = try self.program.constInt(scope, loc, bound_expr);
                    if (bound <= 0 or bound > std.math.maxInt(u32)) return null;
                    return .{
                        .scope = element.scope,
                        .element = element,
                        .sequence_bound = @intCast(bound),
                        .is_sequence = true,
                        .type_expr = try self.fmt("{s}.Sequence({s}, {d})", .{ self.lib, element_expr, bound }),
                    };
                }
                return .{
                    .scope = element.scope,
                    .element = element,
                    .is_sequence = true,
                    .type_expr = try self.fmt("[]const {s}", .{element_expr}),
                };
            },
            .named => |name| {
                const symbol = self.program.resolve(scope, name) orelse return null;
                if (symbol.kind != .typedef) return null;
                const typedef = symbol.definition.typedef;
                if (typedef.dims.len != 0) {
                    if (dims.len != 0 or typedef.dims.len != 1) return null;
                    const element = self.elementInfo(symbol.scope, typedef.type_spec, 0) orelse return null;
                    const len = try self.program.constInt(symbol.scope, loc, typedef.dims[0]);
                    if (len <= 0 or len > 1 << 20) return null;
                    const element_expr = try self.typeExpr(element.scope, loc, element.declared);
                    return .{
                        .scope = element.scope,
                        .element = element,
                        .array_len = @intCast(len),
                        .alias_wrap = 1,
                        .type_expr = try self.fmt("[{d}]{s}", .{ len, element_expr }),
                    };
                }
                var inner = (try self.compositeDefaultType(symbol.scope, loc, typedef.type_spec, typedef.dims, depth + 1)) orelse return null;
                inner.alias_wrap += 1;
                return inner;
            },
            else => return null,
        }
    }

    fn parseDefaultTuple(
        self: *Generator,
        text: []const u8,
        out: *std.ArrayListUnmanaged(TupleValue),
        owned: *std.ArrayListUnmanaged([]u8),
    ) Error!bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len < 2) return false;
        const close: u8 = switch (trimmed[0]) {
            '(' => ')',
            '[' => ']',
            else => return false,
        };
        if (trimmed[trimmed.len - 1] != close) return false;
        const body = trimmed[1 .. trimmed.len - 1];
        var i: usize = 0;
        while (true) {
            while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\r' or body[i] == '\n' or body[i] == ',')) i += 1;
            if (i >= body.len) break;
            if (body[i] == '\'' or body[i] == '"') {
                const quote = body[i];
                i += 1;
                var buffer: std.ArrayListUnmanaged(u8) = .empty;
                errdefer buffer.deinit(self.gpa);
                while (i < body.len and body[i] != quote) {
                    if (body[i] == '\\' and i + 1 < body.len) {
                        i += 1;
                        const escaped: u8 = switch (body[i]) {
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            '0' => 0,
                            '\\' => '\\',
                            '\'' => '\'',
                            '"' => '"',
                            else => body[i],
                        };
                        try buffer.append(self.gpa, escaped);
                        i += 1;
                    } else {
                        try buffer.append(self.gpa, body[i]);
                        i += 1;
                    }
                }
                if (i >= body.len) return false;
                i += 1;
                const string = try buffer.toOwnedSlice(self.gpa);
                try owned.append(self.gpa, string);
                try out.append(self.gpa, .{ .string = string });
                continue;
            }
            const start = i;
            while (i < body.len and body[i] != ',') i += 1;
            const token = std.mem.trim(u8, body[start..i], " \t\r\n");
            if (token.len == 0) return false;
            if (std.mem.eql(u8, token, "True") or std.mem.eql(u8, token, "true") or std.mem.eql(u8, token, "TRUE")) {
                try out.append(self.gpa, .{ .boolean = true });
            } else if (std.mem.eql(u8, token, "False") or std.mem.eql(u8, token, "false") or std.mem.eql(u8, token, "FALSE")) {
                try out.append(self.gpa, .{ .boolean = false });
            } else if (std.fmt.parseInt(i128, token, 0)) |integer| {
                try out.append(self.gpa, .{ .int = integer });
            } else |_| {
                if (std.fmt.parseFloat(f64, token)) |float| {
                    try out.append(self.gpa, .{ .float = float });
                } else |_| {
                    // Enum literals (possibly scoped) are resolved per element.
                    try out.append(self.gpa, .{ .identifier = token });
                }
            }
            if (i < body.len and body[i] == ',') i += 1;
        }
        return true;
    }

    fn tupleElementExpr(
        self: *Generator,
        loc: ast.Loc,
        element: ElementInfo,
        value: TupleValue,
    ) Error!?[]const u8 {
        const expr: ?[]const u8 = switch (element.kind) {
            .primitive => |spec| switch (spec.*) {
                .primitive => |primitive| blk: {
                    const const_value: sema.ConstValue = switch (value) {
                        .boolean => |v| .{ .boolean = v },
                        .int => |v| .{ .int = v },
                        .float => |v| .{ .float = v },
                        .string, .identifier => return null,
                    };
                    break :blk try self.primitiveDefaultExpr(loc, primitive, const_value);
                },
                .string => blk: {
                    const text = switch (value) {
                        .string => |v| v,
                        else => return null,
                    };
                    break :blk try self.defaultValueExpr(element.scope, loc, spec, .{ .string = text }, 0);
                },
                else => null,
            },
            .enum_ => |symbol| blk: {
                const name = switch (value) {
                    .identifier => |v| v,
                    else => return null,
                };
                const literal = self.program.resolveLiteral(element.scope, name) orelse return null;
                if (literal.enum_symbol != symbol) return null;
                const alias = self.aliases.get(symbol.fq_name) orelse symbol.zig_path;
                break :blk try self.fmt("{s}.dds.xtypes.enumValue({s}, {d})", .{ self.lib, alias, literal.value });
            },
        };
        const inner = expr orelse return null;
        return try self.wrapAliases(element.alias_wrap, inner);
    }

    fn compositeDefaultExpr(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        type_spec: *const ast.TypeSpec,
        dims: []const *ast.Expr,
        value: sema.ConstValue,
    ) Error!?[]const u8 {
        const text = switch (value) {
            .string => |v| v,
            else => return null,
        };
        const composite = (try self.compositeDefaultType(scope, loc, type_spec, dims, 0)) orelse return null;
        var values: std.ArrayListUnmanaged(TupleValue) = .empty;
        defer values.deinit(self.gpa);
        var owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (owned.items) |item| self.gpa.free(item);
            owned.deinit(self.gpa);
        }
        if (!try self.parseDefaultTuple(text, &values, &owned)) return null;
        if (composite.array_len) |len| {
            if (values.items.len != len) return null;
        }
        if (composite.sequence_bound) |bound| {
            if (values.items.len > bound) return null;
        }
        var elements: std.ArrayListUnmanaged([]const u8) = .empty;
        defer elements.deinit(self.gpa);
        for (values.items) |item| {
            const expr = (try self.tupleElementExpr(loc, composite.element, item)) orelse return null;
            try elements.append(self.gpa, expr);
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        if (composite.is_sequence) {
            try out.appendSlice(self.gpa, "&[_]");
            try out.appendSlice(self.gpa, try self.typeExpr(composite.element.scope, loc, composite.element.declared));
            try out.appendSlice(self.gpa, "{ ");
            for (elements.items, 0..) |expr, i| {
                if (i != 0) try out.appendSlice(self.gpa, ", ");
                try out.appendSlice(self.gpa, expr);
            }
            try out.appendSlice(self.gpa, " }");
            if (composite.sequence_bound != null) {
                const inner = try out.toOwnedSlice(self.gpa);
                return try self.wrapAliases(composite.alias_wrap, try self.fmt(".{{ .items = @constCast({s}) }}", .{inner}));
            }
            const result = try out.toOwnedSlice(self.gpa);
            return try self.wrapAliases(composite.alias_wrap, result);
        }
        try out.appendSlice(self.gpa, composite.type_expr);
        try out.appendSlice(self.gpa, "{ ");
        for (elements.items, 0..) |expr, i| {
            if (i != 0) try out.appendSlice(self.gpa, ", ");
            try out.appendSlice(self.gpa, expr);
        }
        try out.appendSlice(self.gpa, " }");
        const result = try out.toOwnedSlice(self.gpa);
        return try self.wrapAliases(composite.alias_wrap, result);
    }

    fn wrapAliases(self: *Generator, count: usize, expr: []const u8) Error![]const u8 {
        var current = expr;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            current = try self.fmt(".{{ .value = {s} }}", .{current});
        }
        return current;
    }

    fn defaultValueExpr(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        type_spec: *const ast.TypeSpec,
        value: sema.ConstValue,
        depth: usize,
    ) Error!?[]const u8 {
        if (depth > 16) return null;
        // Enum members default to a literal name, which `constValue` has
        // already resolved to its numeric value.
        if (self.enumSymbolFor(scope, type_spec, 0)) |enum_symbol| {
            const integer = switch (value) {
                .int => |v| v,
                .character => |v| @as(i128, v),
                .boolean => |v| @as(i128, @intFromBool(v)),
                else => return self.program.failAt(loc, "enum default must be a literal name", .{}),
            };
            const alias = self.aliases.get(enum_symbol.fq_name) orelse enum_symbol.zig_path;
            return try self.fmt("{s}.dds.xtypes.enumValue({s}, {d})", .{ self.lib, alias, integer });
        }
        return switch (type_spec.*) {
            .primitive => |primitive| try self.primitiveDefaultExpr(loc, primitive, value),
            .string => |string| blk: {
                const text = switch (value) {
                    .string => |v| v,
                    else => return self.program.failAt(loc, "string default must be a string literal", .{}),
                };
                if (string.bound) |bound_expr| {
                    const bound = try self.program.constInt(scope, loc, bound_expr);
                    const length: i128 = std.unicode.utf8CountCodepoints(text) catch
                        return self.program.failAt(loc, "string default is not valid UTF-8", .{});
                    if (length > bound) {
                        return self.program.failAt(loc, "string default exceeds the declared bound", .{});
                    }
                }
                if (string.wide) break :blk try self.wideStringDefaultExpr(loc, text);
                break :blk try self.fmt(".{{ .value = {s} }}", .{try zigStringLiteral(self.gpa, text)});
            },
            .sequence, .map => null,
            .named => |name| blk: {
                const symbol = self.program.resolve(scope, name) orelse {
                    return self.program.failAt(loc, "unknown type '{s}'", .{name});
                };
                switch (symbol.kind) {
                    .typedef => {
                        if (symbol.definition.typedef.dims.len != 0) break :blk null;
                        const inner = (try self.defaultValueExpr(
                            symbol.scope,
                            loc,
                            symbol.definition.typedef.type_spec,
                            value,
                            depth + 1,
                        )) orelse break :blk null;
                        break :blk try self.fmt(".{{ .value = {s} }}", .{inner});
                    },
                    .const_ => return self.program.failAt(loc, "'{s}' is a constant, not a type", .{name}),
                    else => break :blk null,
                }
            },
        };
    }

    fn primitiveDefaultExpr(
        self: *Generator,
        loc: ast.Loc,
        primitive: ast.Primitive,
        value: sema.ConstValue,
    ) Error![]const u8 {
        switch (primitive) {
            .boolean => return switch (value) {
                .boolean => |v| if (v) "true" else "false",
                .int => |v| if (v == 0) "false" else if (v == 1) "true" else self.program.failAt(loc, "boolean default must be TRUE or FALSE", .{}),
                else => self.program.failAt(loc, "boolean default must be TRUE or FALSE", .{}),
            },
            .char => {
                const integer = try self.defaultInt(loc, value);
                if (integer < 0 or integer > 255) {
                    return self.program.failAt(loc, "char default out of range", .{});
                }
                // IDL char maps to i8; keep 128-255 bit-exact.
                if (integer > 127) {
                    return self.fmt("@as(i8, @bitCast(@as(u8, {d})))", .{integer});
                }
                return self.fmt("{d}", .{integer});
            },
            .wchar => {
                const integer = try self.defaultInt(loc, value);
                if (integer < 0 or integer > 0xFFFF) {
                    return self.program.failAt(loc, "wchar default out of range", .{});
                }
                return self.fmt(".{{ .value = {d} }}", .{integer});
            },
            .octet, .uint8, .uint16, .uint32, .uint64 => {
                const integer = try self.defaultInt(loc, value);
                if (integer < 0 or integer > maxUnsigned(primitive)) {
                    return self.program.failAt(loc, "unsigned default out of range", .{});
                }
                return self.fmt("{d}", .{integer});
            },
            .int8, .int16, .int32, .int64 => {
                const integer = try self.defaultInt(loc, value);
                const limits = signedLimits(primitive);
                if (integer < limits[0] or integer > limits[1]) {
                    return self.program.failAt(loc, "signed default out of range", .{});
                }
                return self.fmt("{d}", .{integer});
            },
            .float32, .float64, .float128 => {
                const float: f64 = switch (value) {
                    .float => |v| v,
                    .int => |v| @floatFromInt(v),
                    else => return self.program.failAt(loc, "floating-point default must be numeric", .{}),
                };
                return self.floatLiteral(float);
            },
        }
    }

    fn defaultInt(self: *Generator, loc: ast.Loc, value: sema.ConstValue) Error!i128 {
        return switch (value) {
            .int => |v| v,
            .character => |v| @as(i128, v),
            .boolean => |v| @as(i128, @intFromBool(v)),
            else => self.program.failAt(loc, "default must be an integer literal", .{}),
        };
    }

    fn wideStringDefaultExpr(self: *Generator, loc: ast.Loc, text: []const u8) Error![]const u8 {
        var units: std.ArrayList(u16) = .empty;
        defer units.deinit(self.gpa);
        var view = std.unicode.Utf8View.init(text) catch
            return self.program.failAt(loc, "wstring default is not valid UTF-8", .{});
        var iterator = view.iterator();
        while (iterator.nextCodepoint()) |codepoint| {
            if (codepoint <= 0xFFFF) {
                try units.append(self.gpa, @intCast(codepoint));
            } else {
                const adjusted = codepoint - 0x10000;
                try units.append(self.gpa, @intCast(0xD800 + (adjusted >> 10)));
                try units.append(self.gpa, @intCast(0xDC00 + (adjusted & 0x3FF)));
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.gpa, ".{ .value = &[_]u16{");
        for (units.items) |unit| {
            try out.print(self.gpa, " 0x{x},", .{unit});
        }
        try out.appendSlice(self.gpa, " } }");
        return out.toOwnedSlice(self.gpa);
    }

    fn emitEnum(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.enum_;
        const extensibility = try self.program.extensibility(definition.loc, definition.annotations);
        try self.rejectAnnotations(definition.loc, definition.annotations, &.{"autoid"});
        if (extensibility == .mutable) {
            return self.program.failAt(definition.loc, "@mutable enums are not supported", .{});
        }
        const bit_bound = try self.program.annotationInt(symbol.scope, definition.loc, definition.annotations, "bit_bound") orelse 32;
        if (!validBitBound(bit_bound)) {
            return self.program.failAt(definition.loc, "enum @bit_bound must be 8, 16, 32 or 64", .{});
        }
        if (definition.literals.len == 0) {
            return self.program.failAt(definition.loc, "enum '{s}' has no literals", .{definition.name});
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);
        for (definition.literals) |literal| {
            if (seen.contains(literal.name)) {
                return self.program.failAt(literal.loc, "duplicate enum literal '{s}'", .{literal.name});
            }
            try seen.put(self.gpa, literal.name, {});
        }

        const name = try sema.zigIdent(self.gpa, definition.name);
        const tag = try self.fmt("u{d}", .{bit_bound});
        if (extensibility == .appendable) {
            const inner = try self.uniqueName(try self.fmt("__inner_{s}", .{definition.name}));
            try self.emitEnumBody(symbol.scope, level, inner, tag, bit_bound, definition);
            try self.indent(level);
            try self.out.print(self.gpa, "pub const {s} = {s}.AppendableEnum({s}, \"{s}\");\n", .{
                name,
                self.lib,
                inner,
                try self.typeName(symbol.fq_name),
            });
        } else {
            try self.emitEnumBody(symbol.scope, level, name, tag, bit_bound, definition);
        }
    }

    fn emitEnumBody(
        self: *Generator,
        scope: []const []const u8,
        level: usize,
        name: []const u8,
        tag: []const u8,
        bit_bound: i128,
        definition: *const ast.EnumDef,
    ) Error!void {
        const max_value: i128 = (@as(i128, 1) << @intCast(bit_bound)) - 1;
        var values: std.ArrayList(i64) = .empty;
        defer values.deinit(self.gpa);
        var seen_values: std.AutoHashMapUnmanaged(i64, void) = .empty;
        defer seen_values.deinit(self.gpa);
        var default_literal: ?[]const u8 = null;
        var next_value: i128 = 0;
        for (definition.literals) |literal| {
            var value = next_value;
            if (try self.program.annotationInt(scope, literal.loc, literal.annotations, "value")) |explicit| {
                value = explicit;
            }
            if (value < 0 or value > max_value) {
                return self.program.failAt(literal.loc, "enum literal value out of range", .{});
            }
            const int_value: i64 = @intCast(value);
            if (seen_values.contains(int_value)) {
                return self.program.failAt(literal.loc, "duplicate enum literal value {d}", .{int_value});
            }
            try seen_values.put(self.gpa, int_value, {});
            try values.append(self.gpa, int_value);
            next_value = value + 1;
            if (sema.Program.findAnnotation(literal.annotations, "default_literal") != null) {
                if (default_literal != null) {
                    return self.program.failAt(literal.loc, "enum '{s}' has more than one @default_literal", .{definition.name});
                }
                default_literal = literal.name;
            }
        }
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = enum({s}) {{\n", .{ name, tag });
        try self.indent(level + 1);
        try self.out.print(self.gpa, "pub const xtypes_type_name = \"{s}\";\n", .{try self.typeName(self.program.resolve(scope, definition.name).?.fq_name)});
        for (definition.literals, values.items) |literal, value| {
            try self.indent(level + 1);
            try self.out.print(self.gpa, "{s} = {d},\n", .{
                try sema.zigIdent(self.gpa, literal.name),
                value,
            });
        }
        if (default_literal) |literal_name| {
            try self.indent(level + 1);
            try self.out.print(self.gpa, "pub const xtypes_default_literal = \"{s}\";\n", .{literal_name});
        }
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");
    }

    fn emitUnion(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.union_;
        const extensibility = try self.program.extensibility(definition.loc, definition.annotations);
        if (definition.cases.len == 0) {
            return self.program.failAt(definition.loc, "union '{s}' has no members", .{definition.name});
        }
        // Tagged Zig unions cannot express appendable/mutable extensibility.
        if (extensibility == .final and try self.canUseTaggedUnion(symbol.scope, definition)) {
            return self.emitTaggedUnion(symbol, level);
        }
        return self.emitCustomUnion(symbol, level);
    }

    /// The ergonomic Zig tagged-union mapping is only possible when the
    /// discriminator is an enum, every member has exactly one enum-literal
    /// label with the same name, there is no default, and every enum literal
    /// has a member.
    fn canUseTaggedUnion(self: *Generator, scope: []const []const u8, definition: *const ast.UnionDef) Error!bool {
        if (std.meta.activeTag(definition.discriminator.*) != .named) return false;
        const symbol = self.program.resolve(scope, definition.discriminator.named) orelse return false;
        if (symbol.kind != .enum_) return false;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);
        for (definition.cases) |case| {
            if (case.is_default or case.labels.len != 1) return false;
            const label = case.labels[0];
            if (std.meta.activeTag(label.*) != .name) return false;
            const literal = self.program.resolveLiteral(scope, label.name) orelse return false;
            if (literal.enum_symbol != symbol) return false;
            const literal_name = simpleName(label.name);
            if (!std.mem.eql(u8, literal_name, case.declarator.name)) return false;
            if (seen.contains(case.declarator.name)) return false;
            try seen.put(self.gpa, case.declarator.name, {});
        }
        for (symbol.definition.enum_.literals) |literal| {
            if (!seen.contains(literal.name)) return false;
        }
        return true;
    }

    fn emitTaggedUnion(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.union_;
        const extensibility = try self.program.extensibility(definition.loc, definition.annotations);
        if (extensibility != .final) {
            return self.program.failAt(definition.loc, "unions are always final in ddsz", .{});
        }
        if (definition.cases.len == 0) {
            return self.program.failAt(definition.loc, "union '{s}' has no members", .{definition.name});
        }
        const discriminator_symbol = try self.enumDiscriminator(symbol.scope, definition);
        const tag_alias = self.aliases.get(discriminator_symbol.fq_name) orelse discriminator_symbol.zig_path;

        const name = try sema.zigIdent(self.gpa, definition.name);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = union({s}) {{\n", .{ name, tag_alias });
        try self.indent(level + 1);
        try self.out.print(self.gpa, "pub const xtypes_type_name = \"{s}\";\n", .{try self.typeName(symbol.fq_name)});
        for (definition.cases) |case| {
            if (sema.Program.findAnnotation(case.annotations, "optional") != null) {
                return self.program.failAt(case.loc, "union members cannot be @optional", .{});
            }
            if (case.is_default) {
                return self.program.failAt(case.loc, "union default members are not supported", .{});
            }
            if (case.labels.len != 1) {
                return self.program.failAt(case.loc, "multiple case labels per union member are not supported", .{});
            }
            const label = case.labels[0];
            if (std.meta.activeTag(label.*) != .name) {
                return self.program.failAt(case.loc, "union case labels must be enum literals", .{});
            }
            const literal = self.program.resolveLiteral(symbol.scope, label.name) orelse {
                return self.program.failAt(case.loc, "unknown union case label '{s}'", .{label.name});
            };
            if (literal.enum_symbol != discriminator_symbol) {
                return self.program.failAt(case.loc, "union case label '{s}' does not belong to the discriminator enum", .{label.name});
            }
            const literal_name = simpleName(label.name);
            if (!std.mem.eql(u8, literal_name, case.declarator.name)) {
                return self.program.failAt(case.loc, "union member '{s}' must be named '{s}' to match its case label", .{
                    case.declarator.name,
                    literal_name,
                });
            }
            if (seen.contains(case.declarator.name)) {
                return self.program.failAt(case.loc, "duplicate union member '{s}'", .{case.declarator.name});
            }
            try seen.put(self.gpa, case.declarator.name, {});
            var type_expr = try self.typeExpr(symbol.scope, case.loc, case.type_spec);
            type_expr = try self.withDims(type_expr, case.declarator.dims, symbol.scope, case.declarator.loc);
            try self.indent(level + 1);
            try self.out.print(self.gpa, "{s}: {s},\n", .{
                try sema.zigIdent(self.gpa, case.declarator.name),
                type_expr,
            });
        }
        try self.emitMemberIds(symbol, level + 1);
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");
        // A Zig tagged union must handle every tag value, so the IDL union has
        // to cover every discriminator literal (IDL default members are not
        // representable in ddsz's tagged-union mapping).
        for (discriminator_symbol.definition.enum_.literals) |literal| {
            if (!seen.contains(literal.name)) {
                return self.program.failAt(definition.loc, "union must define a member for discriminator literal '{s}'", .{literal.name});
            }
        }
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = \"{s}\";\n", .{
            try companionName(self.gpa, definition.name, "TypeName"),
            try self.typeName(symbol.fq_name),
        });
    }

    fn emitCustomUnion(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.union_;
        const extensibility = try self.program.extensibility(definition.loc, definition.annotations);
        const discriminator_type = try self.discriminatorTypeExpr(symbol.scope, definition);
        const name = try sema.zigIdent(self.gpa, definition.name);
        const payload_name = try self.uniqueName(try self.fmt("__payload_{s}", .{definition.name}));

        var member_names: std.StringHashMapUnmanaged(void) = .empty;
        defer member_names.deinit(self.gpa);
        var labels: std.AutoHashMapUnmanaged(i64, void) = .empty;
        defer labels.deinit(self.gpa);
        var default_count: usize = 0;
        var field_index: usize = 0;
        for (definition.cases) |case| {
            try self.rejectAnnotations(case.loc, case.annotations, &.{ "optional", "key" });
            const id = try self.program.annotationInt(symbol.scope, case.loc, case.annotations, "id");
            if (id) |value| {
                if (value != @as(i128, @intCast(field_index))) {
                    return self.program.failAt(case.loc, "explicit union member ids that differ from declaration order are not supported", .{});
                }
            }
            field_index += 1;
            if (member_names.contains(case.declarator.name)) {
                return self.program.failAt(case.loc, "duplicate union member '{s}'", .{case.declarator.name});
            }
            try member_names.put(self.gpa, case.declarator.name, {});
            if (case.is_default) {
                default_count += 1;
                if (default_count > 1) {
                    return self.program.failAt(case.loc, "union '{s}' has more than one default member", .{definition.name});
                }
            } else {
                if (case.labels.len == 0) {
                    return self.program.failAt(case.loc, "union member '{s}' has no case label", .{case.declarator.name});
                }
                for (case.labels) |label| {
                    const value = try self.labelValue(symbol.scope, case.loc, label);
                    if (labels.contains(value)) {
                        return self.program.failAt(case.loc, "duplicate union case label {d}", .{value});
                    }
                    try labels.put(self.gpa, value, {});
                }
            }
        }

        // Payload union with one variant per IDL member.
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = union(enum) {{\n", .{payload_name});
        for (definition.cases) |case| {
            var type_expr = try self.typeExpr(symbol.scope, case.loc, case.type_spec);
            type_expr = try self.withDims(type_expr, case.declarator.dims, symbol.scope, case.declarator.loc);
            try self.indent(level + 1);
            try self.out.print(self.gpa, "{s}: {s},\n", .{
                try sema.zigIdent(self.gpa, case.declarator.name),
                type_expr,
            });
        }
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");

        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = struct {{\n", .{name});
        try self.emitMemberIds(symbol, level + 1);
        try self.indent(level + 1);
        try self.out.print(self.gpa, "pub const xtypes_union = {s}.UnionInfo{{\n", .{self.lib});
        try self.indent(level + 2);
        try self.out.print(self.gpa, ".discriminator = {s},\n", .{discriminator_type});
        try self.indent(level + 2);
        try self.out.print(self.gpa, ".name = \"{s}\",\n", .{try self.typeName(symbol.fq_name)});
        if (extensibility != .final) {
            try self.indent(level + 2);
            try self.out.print(self.gpa, ".extensibility = .{s},\n", .{@tagName(extensibility)});
        }
        try self.indent(level + 2);
        try self.out.appendSlice(self.gpa, ".cases = &.{\n");
        for (definition.cases) |case| {
            try self.indent(level + 3);
            try self.out.print(self.gpa, ".{{ .field = \"{s}\"", .{case.declarator.name});
            if (case.is_default) {
                try self.out.appendSlice(self.gpa, ", .is_default = true");
            } else {
                try self.out.appendSlice(self.gpa, ", .labels = &.{ ");
                for (case.labels, 0..) |label, index| {
                    if (index != 0) try self.out.appendSlice(self.gpa, ", ");
                    const value = try self.labelValue(symbol.scope, case.loc, label);
                    try self.out.print(self.gpa, "{d}", .{value});
                }
                try self.out.appendSlice(self.gpa, " }");
            }
            try self.out.appendSlice(self.gpa, " },\n");
        }
        try self.indent(level + 2);
        try self.out.appendSlice(self.gpa, "},\n");
        try self.indent(level + 1);
        try self.out.appendSlice(self.gpa, "};\n");
        try self.indent(level + 1);
        try self.out.print(self.gpa, "discriminator: {s},\n", .{discriminator_type});
        try self.indent(level + 1);
        try self.out.print(self.gpa, "payload: {s},\n", .{payload_name});
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = \"{s}\";\n", .{
            try companionName(self.gpa, definition.name, "TypeName"),
            try self.typeName(symbol.fq_name),
        });
    }

    fn discriminatorTypeExpr(self: *Generator, scope: []const []const u8, definition: *const ast.UnionDef) Error![]const u8 {
        const type_spec = definition.discriminator;
        if (std.meta.activeTag(type_spec.*) == .primitive) {
            return self.primitiveExpr(type_spec.primitive);
        }
        if (std.meta.activeTag(type_spec.*) != .named) {
            return self.program.failAt(definition.loc, "union discriminators must be integer or enum types", .{});
        }
        if (self.enumSymbolFor(scope, type_spec, 0)) |enum_symbol| {
            return self.aliases.get(enum_symbol.fq_name) orelse enum_symbol.zig_path;
        }
        return self.program.failAt(definition.loc, "union discriminators must be integer or enum types", .{});
    }

    fn labelValue(self: *Generator, scope: []const []const u8, loc: ast.Loc, expression: *const ast.Expr) Error!i64 {
        if (std.meta.activeTag(expression.*) == .name) {
            if (self.program.resolveLiteral(scope, expression.name)) |literal| {
                return literal.value;
            }
        }
        const value = try self.program.constInt(scope, loc, expression);
        if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
            return self.program.failAt(loc, "union case label out of range", .{});
        }
        return @intCast(value);
    }

    fn enumDiscriminator(self: *Generator, scope: []const []const u8, definition: *const ast.UnionDef) Error!*sema.Symbol {
        const type_spec = definition.discriminator;
        if (std.meta.activeTag(type_spec.*) != .named) {
            return self.program.failAt(definition.loc, "union discriminators must be named enum types", .{});
        }
        const symbol = self.program.resolve(scope, type_spec.named) orelse {
            return self.program.failAt(definition.loc, "unknown discriminator type '{s}'", .{type_spec.named});
        };
        if (symbol.kind != .enum_) {
            return self.program.failAt(definition.loc, "union discriminators must be enum types; '{s}' is not", .{type_spec.named});
        }
        return symbol;
    }

    fn emitBitmask(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.bitmask;
        const bit_bound = try self.program.annotationInt(symbol.scope, definition.loc, definition.annotations, "bit_bound") orelse 32;
        if (!validBitBound(bit_bound)) {
            return self.program.failAt(definition.loc, "bitmask @bit_bound must be 8, 16, 32 or 64", .{});
        }
        if (definition.flags.len == 0) {
            return self.program.failAt(definition.loc, "bitmask '{s}' has no flags", .{definition.name});
        }
        if (definition.flags.len > bit_bound) {
            return self.program.failAt(definition.loc, "bitmask has more flags than its bit bound", .{});
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const name = try sema.zigIdent(self.gpa, definition.name);
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = packed struct(u{d}) {{\n", .{ name, bit_bound });
        try self.indent(level + 1);
        try self.out.print(self.gpa, "pub const xtypes_type_name = \"{s}\";\n", .{try self.typeName(symbol.fq_name)});
        for (definition.flags) |flag| {
            if (seen.contains(flag)) {
                return self.program.failAt(definition.loc, "duplicate bitmask flag '{s}'", .{flag});
            }
            try seen.put(self.gpa, flag, {});
            try self.indent(level + 1);
            try self.out.print(self.gpa, "{s}: bool,\n", .{try sema.zigIdent(self.gpa, flag)});
        }
        const reserved = bit_bound - definition.flags.len;
        if (reserved != 0) {
            try self.indent(level + 1);
            try self.out.print(self.gpa, "_reserved: u{d},\n", .{reserved});
        }
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = \"{s}\";\n", .{
            try companionName(self.gpa, definition.name, "TypeName"),
            try self.typeName(symbol.fq_name),
        });
    }

    fn emitBitset(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.bitset;
        const name = try sema.zigIdent(self.gpa, definition.name);
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = struct {{\n", .{name});
        try self.indent(level + 1);
        try self.out.print(self.gpa, "pub const xtypes_type_name = \"{s}\";\n", .{try self.typeName(symbol.fq_name)});

        var spec: std.ArrayList(u8) = .empty;
        errdefer spec.deinit(self.gpa);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (definition.fields) |field| {
            const bits = try self.program.constInt(symbol.scope, field.loc, field.bits);
            if (bits < 1 or bits > 64) {
                return self.program.failAt(field.loc, "bitfield width must be in 1..64", .{});
            }
            const holder = try self.holderType(symbol.scope, field.loc, field.holder, bits);
            for (field.names) |field_name| {
                if (seen.contains(field_name)) {
                    return self.program.failAt(field.loc, "duplicate bitset field '{s}'", .{field_name});
                }
                try seen.put(self.gpa, field_name, {});
                try self.indent(level + 1);
                try self.out.print(self.gpa, "{s}: {s},\n", .{
                    try sema.zigIdent(self.gpa, field_name),
                    holder,
                });
                try spec.appendNTimes(self.gpa, ' ', (level + 2) * 4);
                try spec.print(self.gpa, ".{{ .name = \"{s}\", .bits = {d} }},\n", .{ field_name, bits });
            }
            if (field.names.len == 0) {
                try spec.appendNTimes(self.gpa, ' ', (level + 2) * 4);
                try spec.print(self.gpa, ".{{ .name = \"\", .bits = {d} }},\n", .{bits});
            }
        }
        try self.indent(level + 1);
        try self.out.appendSlice(self.gpa, "pub const xtypes_bitset_fields = .{\n");
        try self.out.appendSlice(self.gpa, spec.items);
        try self.indent(level + 1);
        try self.out.appendSlice(self.gpa, "};\n");
        try self.indent(level);
        try self.out.appendSlice(self.gpa, "};\n");
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = \"{s}\";\n", .{
            try companionName(self.gpa, definition.name, "TypeName"),
            try self.typeName(symbol.fq_name),
        });
    }

    fn holderType(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        holder: ?*ast.TypeSpec,
        bits: i128,
    ) Error![]const u8 {
        if (holder) |type_spec| {
            if (std.meta.activeTag(type_spec.*) != .primitive) {
                return self.program.failAt(loc, "bitfield holder types must be primitive", .{});
            }
            const holder_expr: []const u8 = switch (type_spec.primitive) {
                .boolean => "bool",
                .char, .int8 => "i8",
                .octet, .uint8 => "u8",
                .int16 => "i16",
                .uint16 => "u16",
                .int32 => "i32",
                .uint32 => "u32",
                .int64 => "i64",
                .uint64 => "u64",
                else => return self.program.failAt(loc, "unsupported bitfield holder type", .{}),
            };
            const width: i128 = if (std.mem.eql(u8, holder_expr, "bool"))
                1
            else if (std.mem.eql(u8, holder_expr, "i8") or std.mem.eql(u8, holder_expr, "u8"))
                8
            else if (std.mem.eql(u8, holder_expr, "i16") or std.mem.eql(u8, holder_expr, "u16"))
                16
            else if (std.mem.eql(u8, holder_expr, "i32") or std.mem.eql(u8, holder_expr, "u32"))
                32
            else
                64;
            if (bits > width) return self.program.failAt(loc, "bitfield width exceeds its holder type", .{});
            _ = scope;
            return holder_expr;
        }
        if (bits == 1) return "bool";
        if (bits <= 8) return "i8";
        if (bits <= 16) return "u16";
        if (bits <= 32) return "u32";
        if (bits <= 64) return "u64";
        return self.program.failAt(loc, "bitfield width must be in 1..64", .{});
    }

    fn emitTypedef(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.typedef;
        var type_expr = try self.typeExpr(symbol.scope, definition.loc, definition.type_spec);
        type_expr = try self.withDims(type_expr, definition.dims, symbol.scope, definition.loc);
        try self.indent(level);
        try self.out.print(self.gpa, "pub const {s} = {s}.Alias({s}, \"{s}\");\n", .{
            try sema.zigIdent(self.gpa, definition.name),
            self.lib,
            type_expr,
            try self.typeName(symbol.fq_name),
        });
    }

    fn emitConst(self: *Generator, symbol: *sema.Symbol, level: usize) Error!void {
        const definition = &symbol.definition.const_;
        const value = try self.program.evalSymbol(symbol);
        try self.indent(level);
        const rendered = try self.constExpr(symbol.scope, definition.type_spec, value);
        try self.out.print(self.gpa, "pub const {s} = {s};\n", .{
            try sema.zigIdent(self.gpa, definition.name),
            rendered,
        });
    }

    fn constExpr(
        self: *Generator,
        scope: []const []const u8,
        type_spec: *const ast.TypeSpec,
        value: sema.ConstValue,
    ) Error![]const u8 {
        // Enum-typed constants are emitted with the enum type so they can be
        // used directly as discriminator values.
        if (self.enumSymbolFor(scope, type_spec, 0)) |enum_symbol| {
            if (std.meta.activeTag(value) == .int) {
                const alias = self.aliases.get(enum_symbol.fq_name) orelse enum_symbol.zig_path;
                return self.fmt("@as({s}, @enumFromInt({d}))", .{ alias, value.int });
            }
        }
        return switch (value) {
            .int => |integer| self.fmt("{d}", .{integer}),
            .float => |float| self.floatLiteral(float),
            .string => |string| zigStringLiteral(self.gpa, string),
            .character => |character| self.fmt("@as(u8, {d})", .{character}),
            .boolean => |boolean| if (boolean) "true" else "false",
        };
    }

    fn enumSymbolFor(
        self: *Generator,
        scope: []const []const u8,
        type_spec: *const ast.TypeSpec,
        depth: usize,
    ) ?*sema.Symbol {
        if (depth > 16) return null;
        if (std.meta.activeTag(type_spec.*) != .named) return null;
        const symbol = self.program.resolve(scope, type_spec.named) orelse return null;
        return switch (symbol.kind) {
            .enum_ => symbol,
            .typedef => self.enumSymbolFor(symbol.scope, symbol.definition.typedef.type_spec, depth + 1),
            else => null,
        };
    }

    fn floatLiteral(self: *Generator, value: f64) ![]const u8 {
        var buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch return error.OutOfMemory;
        if (std.mem.indexOfAny(u8, text, ".eE") == null) {
            return self.fmt("{s}.0", .{text});
        }
        return self.gpa.dupe(u8, text);
    }

    fn typeExpr(
        self: *Generator,
        scope: []const []const u8,
        loc: ast.Loc,
        type_spec: *const ast.TypeSpec,
    ) Error![]const u8 {
        return switch (type_spec.*) {
            .primitive => |primitive| self.primitiveExpr(primitive),
            .string => |string| blk: {
                if (string.bound) |bound_expr| {
                    const bound = try self.program.constInt(scope, loc, bound_expr);
                    if (bound <= 0 or bound > std.math.maxInt(u32)) {
                        return self.program.failAt(loc, "string bound out of range", .{});
                    }
                    break :blk if (string.wide)
                        try self.fmt("{s}.cdr.BoundedWStr({d})", .{ self.lib, bound })
                    else
                        try self.fmt("{s}.cdr.BoundedStr({d})", .{ self.lib, bound });
                }
                break :blk if (string.wide)
                    try self.fmt("{s}.cdr.WStr", .{self.lib})
                else
                    try self.fmt("{s}.cdr.Str", .{self.lib});
            },
            .sequence => |sequence| blk: {
                const element = try self.typeExpr(scope, loc, sequence.element);
                if (sequence.bound) |bound_expr| {
                    const bound = try self.program.constInt(scope, loc, bound_expr);
                    if (bound <= 0 or bound > std.math.maxInt(u32)) {
                        return self.program.failAt(loc, "sequence bound out of range", .{});
                    }
                    break :blk try self.fmt("{s}.Sequence({s}, {d})", .{ self.lib, element, bound });
                }
                break :blk try self.fmt("[]const {s}", .{element});
            },
            .map => |map| blk: {
                const key = try self.typeExpr(scope, loc, map.key);
                const value = try self.typeExpr(scope, loc, map.value);
                const bound: i128 = if (map.bound) |bound_expr|
                    try self.program.constInt(scope, loc, bound_expr)
                else
                    0;
                if (bound < 0 or bound > std.math.maxInt(u32)) {
                    return self.program.failAt(loc, "map bound out of range", .{});
                }
                break :blk try self.fmt("{s}.Map({s}, {s}, {d})", .{ self.lib, key, value, bound });
            },
            .named => |name| blk: {
                const symbol = self.program.resolve(scope, name) orelse {
                    return self.program.failAt(loc, "unknown type '{s}'", .{name});
                };
                if (symbol.kind == .const_) {
                    return self.program.failAt(loc, "'{s}' is a constant, not a type", .{name});
                }
                break :blk self.aliases.get(symbol.fq_name) orelse symbol.zig_path;
            },
        };
    }

    fn primitiveExpr(self: *Generator, primitive: ast.Primitive) Error![]const u8 {
        return switch (primitive) {
            .boolean => "bool",
            .char => "i8",
            .wchar => try self.fmt("{s}.cdr.WChar", .{self.lib}),
            .octet => "u8",
            .int8 => "i8",
            .uint8 => "u8",
            .int16 => "i16",
            .uint16 => "u16",
            .int32 => "i32",
            .uint32 => "u32",
            .int64 => "i64",
            .uint64 => "u64",
            .float32 => "f32",
            .float64 => "f64",
            .float128 => "f128",
        };
    }

    fn withDims(
        self: *Generator,
        base: []const u8,
        dims: []const *ast.Expr,
        scope: []const []const u8,
        loc: ast.Loc,
    ) Error![]const u8 {
        if (dims.len == 0) return base;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        for (dims) |dim| {
            const value = try self.program.constInt(scope, loc, dim);
            if (value <= 0 or value > 1 << 20) {
                return self.program.failAt(loc, "array bound out of range", .{});
            }
            try out.print(self.gpa, "[{d}]", .{value});
        }
        try out.appendSlice(self.gpa, base);
        return out.toOwnedSlice(self.gpa);
    }

    fn typeIsNonKeyedStruct(
        self: *Generator,
        scope: []const []const u8,
        type_spec: *const ast.TypeSpec,
        depth: usize,
    ) Error!bool {
        if (depth > 16) return false;
        if (std.meta.activeTag(type_spec.*) != .named) return false;
        const symbol = self.program.resolve(scope, type_spec.named) orelse return false;
        return switch (symbol.kind) {
            .struct_ => !hasKeys(symbol.definition.struct_.members),
            .typedef => try self.typeIsNonKeyedStruct(symbol.scope, symbol.definition.typedef.type_spec, depth + 1),
            else => false,
        };
    }

    fn uniqueName(self: *Generator, base: []const u8) ![]const u8 {
        var candidate: []const u8 = try self.gpa.dupe(u8, base);
        var counter: usize = 2;
        while (self.names.contains(candidate)) {
            candidate = try self.fmt("{s}_{d}", .{ base, counter });
            counter += 1;
        }
        try self.names.put(self.gpa, candidate, {});
        return candidate;
    }
};

fn simpleName(fq_name: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, fq_name, "::")) |index| {
        return fq_name[index + 2 ..];
    }
    return fq_name;
}

fn flattenName(gpa: std.mem.Allocator, fq_name: []const u8) ![]const u8 {
    const out = try gpa.dupe(u8, fq_name);
    var len = out.len;
    var index: usize = 0;
    while (index + 1 < len) : (index += 1) {
        if (out[index] == ':' and out[index + 1] == ':') {
            out[index] = '_';
            std.mem.copyForwards(u8, out[index + 1 .. len - 1], out[index + 2 .. len]);
            len -= 1;
        }
    }
    return out[0..len];
}

fn validBitBound(bound: i128) bool {
    return bound == 8 or bound == 16 or bound == 32 or bound == 64;
}

fn maxUnsigned(primitive: ast.Primitive) i128 {
    return switch (primitive) {
        .octet, .uint8 => 0xFF,
        .uint16 => 0xFFFF,
        .uint32 => 0xFFFF_FFFF,
        .uint64 => std.math.maxInt(u64),
        else => unreachable,
    };
}

fn signedLimits(primitive: ast.Primitive) [2]i128 {
    return switch (primitive) {
        .int8 => .{ std.math.minInt(i8), std.math.maxInt(i8) },
        .int16 => .{ std.math.minInt(i16), std.math.maxInt(i16) },
        .int32 => .{ std.math.minInt(i32), std.math.maxInt(i32) },
        .int64 => .{ std.math.minInt(i64), std.math.maxInt(i64) },
        else => unreachable,
    };
}

fn hasKeys(members: []const ast.Member) bool {
    for (members) |member| {
        if (sema.Program.findAnnotation(member.annotations, "key") != null) return true;
    }
    return false;
}

fn companionName(gpa: std.mem.Allocator, name: []const u8, suffix: []const u8) ![]const u8 {
    const combined = try std.fmt.allocPrint(gpa, "{s}{s}", .{ name, suffix });
    return sema.zigIdent(gpa, combined);
}

fn zigStringLiteral(gpa: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0...8, 0x0b...0x0c, 0x0e...0x1f => try out.print(gpa, "\\x{x:0>2}", .{byte}),
            else => try out.append(gpa, byte),
        }
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

/// Compile a parsed IDL file to Zig source.
pub fn generate(
    gpa: std.mem.Allocator,
    program: *sema.Program,
    options: Options,
) Error![]u8 {
    return Generator.generate(gpa, program, options);
}

test "codegen maps IDL types to the ddsz typed API" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\module demo {
        \\  const long MAX_POINTS = 8;
        \\  enum Color { RED, GREEN, BLUE };
        \\  @appendable
        \\  struct Point {
        \\    @key long x;
        \\    @key long y;
        \\    string<16> label;
        \\    sequence<long, MAX_POINTS> values;
        \\    map<string, long, 4> attrs;
        \\  };
        \\  union Value switch (Color) {
        \\    case RED: long RED;
        \\    case GREEN: string GREEN;
        \\    case BLUE: long BLUE;
        \\  };
        \\  @bit_bound(16)
        \\  bitmask Flags { read, write, exec };
        \\  bitset Bits {
        \\    bitfield<3> a;
        \\    bitfield<10> c;
        \\  };
        \\  typedef sequence<Point, 4> PointSeq;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{ .source_name = "demo.idl" });
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const demo = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const Point = ddsz.AppendableNamed(__inner_Point, \"demo::Point\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const PointKeys = &[_][]const u8{\"x\", \"y\"};") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "label: ddsz.cdr.BoundedStr(16),") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "values: ddsz.Sequence(i32, 8),") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "attrs: ddsz.Map(ddsz.cdr.Str, i32, 4),") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const Value = union(__t_demo_Color) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const Flags = packed struct(u16) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const Bits = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".{ .name = \"a\", .bits = 3 },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const PointSeq = ddsz.Alias(ddsz.Sequence(__t_demo_Point, 4), \"demo::PointSeq\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "const __t_demo_Point = demo.Point;") != null);
}

test "codegen emits non-serialized member declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\@final
        \\struct Cached {
        \\  @non_serialized long cached;
        \\  long value;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_non_serialized = &[_][]const u8{ \"cached\" };") != null);
}

test "codegen accepts @external as a value-semantics no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\@final
        \\struct ExternalSample {
        \\  @external long value;
        \\  @external string label;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "value: i32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "label: ddsz.cdr.Str,") != null);
}

test "codegen emits must-understand member declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\@mutable
        \\struct Critical {
        \\  @must_understand long critical;
        \\  long other;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_must_understand = &[_][]const u8{ \"critical\" };") != null);
}

test "codegen emits extensible custom unions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\@mutable
        \\union MutableValue switch (long) {
        \\  case 1: long a;
        \\  default: double b;
        \\};
        \\@appendable
        \\union AppendableValue switch (long) {
        \\  case 1: long a;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, ".extensibility = .mutable,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".extensibility = .appendable,") != null);
}

test "codegen emits explicit enum values and default literals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\enum Color {
        \\  @value(1) RED,
        \\  @value(5) GREEN,
        \\  @default_literal BLUE
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "RED = 1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "GREEN = 5,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "BLUE = 6,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_default_literal = \"BLUE\";") != null);
}

test "codegen emits explicit member ids for mutable structs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\@mutable
        \\struct IdSample {
        \\  @id(5) long first;
        \\  @id(2) string second;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_member_ids = [_]u32{ 5, 2 };") != null);
}

test "codegen uses a custom union when member names differ from case labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\enum Color { RED, GREEN };
        \\union Value switch (Color) {
        \\  case RED: long red;
        \\  case GREEN: long green;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_union = ddsz.UnionInfo{") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".{ .field = \"red\", .labels = &.{ 0 } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const __payload_Value = union(enum) {") != null);
}

test "codegen emits custom unions for integer discriminators, multiple labels and default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\union Value switch (long) {
        \\  case 1: long a;
        \\  case 2, 3: string b;
        \\  default: double c;
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{});
    try std.testing.expect(std.mem.indexOf(u8, generated, "discriminator: i32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".{ .field = \"a\", .labels = &.{ 1 } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".{ .field = \"b\", .labels = &.{ 2, 3 } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".{ .field = \"c\", .is_default = true },") != null);
}

test "codegen materializes array and sequence defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(arena.allocator());
    const parser = @import("parser.zig");
    const source =
        \\module demo {
        \\  typedef octet octet__3[3];
        \\  typedef long MyLong;
        \\  typedef sequence<boolean, 3> BoolSeq;
        \\  typedef octet MyOctet;
        \\  enum Color { RED, GREEN, BLUE };
        \\  typedef Color ColorAlias;
        \\  @mutable
        \\  struct Defaults {
        \\    @default(value="(0, 1, 255)") octet__3 bytes;
        \\    @default(value="(False, True, False)") sequence<boolean, 3> flags;
        \\    @default(value="('', 'max value')") sequence<string> labels;
        \\    @default(value="(1.125, 0.0, -1.125)") float values[3];
        \\    @default(9) MyLong count;
        \\    @default(value="(True, False, True)") BoolSeq seq;
        \\    @default(value="(RED, BLUE)") Color colors[2];
        \\    @default(value="(GREEN, RED)") sequence<Color, 3> palette;
        \\    @default(value="(BLUE, RED)") ColorAlias aliased[2];
        \\    @default(value="(1, 2)") MyOctet elems[2];
        \\  };
        \\};
    ;
    const file = try parser.parse(arena.allocator(), source, &diagnostics);
    const program = try sema.Program.build(arena.allocator(), file, &diagnostics);
    const generated = try generate(arena.allocator(), program, .{ .source_name = "defaults.idl" });
    try std.testing.expect(std.mem.indexOf(u8, generated, "= .{ .value = [3]u8{ 0, 1, 255 } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "flags: ddsz.Sequence(bool, 3) = .{ .items = @constCast(&[_]bool{ false, true, false }) },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "labels: []const ddsz.cdr.Str = &[_]ddsz.cdr.Str{ .{ .value = \"\" }, .{ .value = \"max value\" } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "values: [3]f32 = [3]f32{ 1.125, 0.0, -1.125 },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "count: __t_demo_MyLong = .{ .value = 9 },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "seq: __t_demo_BoolSeq = .{ .value = .{ .items = @constCast(&[_]bool{ true, false, true }) } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "colors: [2]__t_demo_Color = [2]__t_demo_Color{ ddsz.dds.xtypes.enumValue(__t_demo_Color, 0), ddsz.dds.xtypes.enumValue(__t_demo_Color, 2) },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "palette: ddsz.Sequence(__t_demo_Color, 3) = .{ .items = @constCast(&[_]__t_demo_Color{ ddsz.dds.xtypes.enumValue(__t_demo_Color, 1), ddsz.dds.xtypes.enumValue(__t_demo_Color, 0) }) },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "aliased: [2]__t_demo_ColorAlias = [2]__t_demo_ColorAlias{ .{ .value = ddsz.dds.xtypes.enumValue(__t_demo_Color, 2) }, .{ .value = ddsz.dds.xtypes.enumValue(__t_demo_Color, 0) } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "elems: [2]__t_demo_MyOctet = [2]__t_demo_MyOctet{ .{ .value = 1 }, .{ .value = 2 } },") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub const xtypes_member_defaults = .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".bytes = .{ .value = [3]u8{ 0, 1, 255 } },") != null);
    // The generated source must at least be syntactically valid Zig.
    const sentinel = try arena.allocator().dupeZ(u8, generated);
    var tree = try std.zig.Ast.parse(arena.allocator(), sentinel, .zig);
    defer tree.deinit(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
}
