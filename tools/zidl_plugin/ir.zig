//! Typed parser for `zidl` subprocess plugin protocol v1 (`PluginRequest` JSON)
//! and serializer for `PluginResponse` JSON, plus shared IR helpers reused by
//! all six `zidl-gen-zzdds` backend emitters.

const std = @import("std");

pub const protocol_version: u32 = 1;

pub const Extensibility = enum { final, appendable, mutable };

pub const TypeRef = union(enum) {
    base: []const u8,
    named: struct {
        decl_kind: []const u8,
        qualified_name: []const u8,
    },
    sequence: struct {
        element: *const TypeRef,
        bound: ?u64,
    },
    string: ?u64,
    wstring: ?u64,
    fixed: struct {
        digits: u8,
        scale: u8,
    },
    map: struct {
        key: *const TypeRef,
        value: *const TypeRef,
        bound: ?u64,
    },
};

pub const MemberAnnotations = struct {
    is_key: bool = false,
    is_optional: bool = false,
    member_id: u32 = 0,
    must_understand: bool = false,
};

pub const StructMember = struct {
    name: []const u8,
    type_ref: TypeRef,
    resolved_type: TypeRef,
    dimensions: []const u64,
    annotations: MemberAnnotations,
};

pub const TypeAnnotations = struct {
    extensibility: Extensibility = .final,
    is_topic: bool = false,
    is_nested: bool = false,
};

pub const StructDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    base: ?[]const u8 = null,
    has_field_mask: bool = false,
    has_key: bool = false,
    /// zidl generated TypeObject/TypeInformation constants for this struct, so
    /// the wrapper's register call also registers them with the participant.
    has_type_metadata: bool = false,
    annotations: TypeAnnotations = .{},
    members: []const StructMember = &.{},
};

pub const EnumDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    bit_bound: ?u16 = null,
};

pub const BitmaskDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    bit_bound: ?u16 = null,
};

pub const UnionDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    case_types: []const TypeRef = &.{},
};

pub const TypedefDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    target: TypeRef,
    dimensions: []const u64 = &.{},
};

pub const TypeEntry = union(enum) {
    struct_: StructDecl,
    enum_: EnumDecl,
    bitmask: BitmaskDecl,
    union_: UnionDecl,
    typedef: TypedefDecl,
    other: void,
};

pub const OtherItem = struct {
    kind: []const u8 = "",
    name: []const u8 = "",
};

pub const ModuleItem = union(enum) {
    module: ModuleDecl,
    struct_: StructDecl,
    other: OtherItem,
};

pub const ModuleDecl = struct {
    name: []const u8,
    qualified_name: []const u8,
    is_imported: bool = false,
    items: []const ModuleItem = &.{},
};

pub const Options = struct {
    profile: []const u8 = "full",
    default_extensibility: []const u8 = "final",
    split_files: bool = false,
    no_typesupport: bool = false,
    no_typeobject_support: bool = false,
    generate_interfaces: bool = false,
    generate_views: bool = false,
    type_prefix: []const u8 = "",
    export_macro: []const u8 = "",
    header_guard_prefix: []const u8 = "",
    pragma_once: bool = false,
    extern_c: bool = false,
    cpp_namespace: []const u8 = "",
    cpp_pmr_containers: bool = false,
    java_package: []const u8 = "",
    java_import_packages: []const []const u8 = &.{},
    python_package: []const u8 = "",
    python_import_packages: []const []const u8 = &.{},
    rust_module: []const u8 = "",
    rust_import_modules: []const []const u8 = &.{},
    zig_idiomatic_enums: bool = false,
};

pub const Request = struct {
    protocol_version: u32,
    zidl_version: []const u8,
    language: []const u8,
    input_stem: []const u8,
    input_path: []const u8,
    options: Options,
    plugin_options: std.StringHashMapUnmanaged([]const u8),
    core_files: []const []const u8,
    items: []const ModuleItem,
    type_table: std.StringHashMapUnmanaged(TypeEntry),
};

pub const ParsedRequest = struct {
    arena: std.heap.ArenaAllocator,
    request: Request,

    pub fn deinit(self: *ParsedRequest) void {
        self.arena.deinit();
    }
};

pub const GeneratedFile = struct {
    path: []const u8,
    content: []const u8,
};

pub const Diagnostic = struct {
    severity: []const u8 = "warning",
    message: []const u8,
};

pub const Response = struct {
    error_message: ?[]const u8 = null,
    diagnostics: []const Diagnostic = &.{},
    files: []const GeneratedFile = &.{},
};

pub const ParseError = error{
    InvalidJson,
    UnsupportedProtocolVersion,
    InvalidRequestSchema,
};

// ── Shared helpers ────────────────────────────────────────────────────────────

/// Convert `"A::B::Foo"` to `"A_B_Foo"`, matching `zidl`'s `cNameFromQualified`.
pub fn cNameFromQualified(alloc: std.mem.Allocator, qname: []const u8) ![]u8 {
    return prefixedCNameFromQualified(alloc, qname, "");
}

/// Convert `"A::B::Foo"` with `type_prefix` to `"<prefix>A_B_Foo"`, matching
/// `zidl`'s `prefixedCNameFromQualified`.
pub fn prefixedCNameFromQualified(alloc: std.mem.Allocator, qname: []const u8, type_prefix: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(alloc, type_prefix);
    var i: usize = 0;
    while (i < qname.len) {
        if (i + 1 < qname.len and qname[i] == ':' and qname[i + 1] == ':') {
            try out.append(alloc, '_');
            i += 2;
        } else {
            try out.append(alloc, qname[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Canonical topic-struct eligibility for zzdds wrappers: non-nested structs
/// of any extensibility (keyed or keyless).
pub fn isTopicStruct(s: *const StructDecl) bool {
    return !s.annotations.is_nested;
}

/// The DDS-XTypes 1.3 built-in types (§7.6.5, Annex E), whose typed
/// writers get the extra operations Annex E gives them.
pub const Builtin = enum {
    string,
    keyed_string,
    bytes,
    keyed_bytes,

    pub fn keyed(self: Builtin) bool {
        return self == .keyed_string or self == .keyed_bytes;
    }
    /// Whether the payload, `value`, is a sequence of octets.
    pub fn bytes_payload(self: Builtin) bool {
        return self == .bytes or self == .keyed_bytes;
    }
};

/// Which built-in type `s` is: its name and its members, `key` (an
/// unbounded string, the key) where keyed and `value` (an unbounded string
/// or sequence of octets), are those of Annex E.
pub fn builtinKind(s: *const StructDecl) ?Builtin {
    const kinds = [_]struct { []const u8, Builtin }{
        .{ "DDS::String", .string },
        .{ "DDS::KeyedString", .keyed_string },
        .{ "DDS::Bytes", .bytes },
        .{ "DDS::KeyedBytes", .keyed_bytes },
    };
    const kind = for (kinds) |k| {
        if (std.mem.eql(u8, s.qualified_name, k[0])) break k[1];
    } else return null;
    if (s.base != null or s.has_key != kind.keyed()) return null;
    const members = s.members;
    if (members.len != @as(usize, if (kind.keyed()) 2 else 1)) return null;
    for (members) |m| if (m.dimensions.len != 0) return null;
    if (kind.keyed()) {
        const key = members[0];
        if (!std.mem.eql(u8, key.name, "key") or !key.annotations.is_key or !isUnboundedString(key.resolved_type)) return null;
    }
    const value = members[members.len - 1];
    if (!std.mem.eql(u8, value.name, "value") or value.annotations.is_key or value.annotations.is_optional) return null;
    const ok = if (kind.bytes_payload()) isUnboundedOctets(value.resolved_type) else isUnboundedString(value.resolved_type);
    return if (ok) kind else null;
}

fn isUnboundedString(t: TypeRef) bool {
    return t == .string and t.string == null;
}

fn isUnboundedOctets(t: TypeRef) bool {
    if (t != .sequence or t.sequence.bound != null) return false;
    const e = t.sequence.element.*;
    return e == .base and std.mem.eql(u8, e.base, "octet");
}

/// Whether zidl's C, C++ and Java codecs give the struct the selected-field
/// family (`field_index`, `deserialize_selected`, `KEY_FIELD_MASK`): any
/// non-nested struct but a mutable one, as zidl's `supportsSelection`.
/// Wrappers decode a whole mutable sample instead.
pub fn supportsSelection(s: *const StructDecl) bool {
    return !s.annotations.is_nested and s.annotations.extensibility != .mutable;
}

/// Collect all non-imported topic structs from `items` in declaration order.
pub fn collectTopicStructs(
    alloc: std.mem.Allocator,
    items: []const ModuleItem,
    out: *std.ArrayListUnmanaged(*const StructDecl),
) !void {
    for (items) |*item| {
        switch (item.*) {
            .module => |*m| {
                if (m.is_imported) continue;
                try collectTopicStructs(alloc, m.items, out);
            },
            .struct_ => |*s| {
                if (isTopicStruct(s)) try out.append(alloc, s);
            },
            .other => {},
        }
    }
}

pub const FilterKind = enum {
    skip,
    string,
    i64,
    u64,
    f32,
    f64,
    f128,
};

// Field indices include collections and other members we cannot expose.
// Exclude them even if a short-circuited branch mentions one by name.
pub fn filterableMask(req: *const Request, s: *const StructDecl) u64 {
    if (!s.has_field_mask) return 0;
    var bits: u64 = 0;
    for (s.members, 0..) |m, i| {
        if (m.dimensions.len != 0 or classifyFilterKind(m.resolved_type, &req.type_table) == .skip) continue;
        bits |= @as(u64, 1) << @intCast(i);
    }
    return bits;
}

/// Classify a struct member's `resolved_type` for `zzdds` content-filter
/// field extraction (`kind` 0..5).
pub fn classifyFilterKind(tr: TypeRef, type_table: *const std.StringHashMapUnmanaged(TypeEntry)) FilterKind {
    return switch (tr) {
        .string, .wstring => .string,
        .base => |name| blk: {
            if (std.mem.eql(u8, name, "boolean") or
                std.mem.eql(u8, name, "int8") or
                std.mem.eql(u8, name, "int16") or
                std.mem.eql(u8, name, "int32") or
                std.mem.eql(u8, name, "int64"))
                break :blk .i64;
            if (std.mem.eql(u8, name, "octet") or
                std.mem.eql(u8, name, "char") or
                std.mem.eql(u8, name, "wchar") or
                std.mem.eql(u8, name, "uint8") or
                std.mem.eql(u8, name, "uint16") or
                std.mem.eql(u8, name, "uint32") or
                std.mem.eql(u8, name, "uint64"))
                break :blk .u64;
            if (std.mem.eql(u8, name, "float")) break :blk .f32;
            if (std.mem.eql(u8, name, "double")) break :blk .f64;
            if (std.mem.eql(u8, name, "long_double")) break :blk .f128;
            break :blk .skip;
        },
        .named => |n| blk: {
            if (std.mem.eql(u8, n.decl_kind, "enum")) break :blk .i64;
            if (std.mem.eql(u8, n.decl_kind, "bitmask")) {
                if (type_table.get(n.qualified_name)) |entry| {
                    if (entry == .bitmask) {
                        const bb = entry.bitmask.bit_bound orelse 32;
                        if (bb > 32) break :blk .u64;
                    }
                }
                break :blk .u64;
            }
            break :blk .skip;
        },
        .sequence, .fixed, .map => .skip,
    };
}

/// Canonical C/C++ encapsulation-kind macro for a struct's extensibility.
pub fn encapKindC(ext: Extensibility) []const u8 {
    return switch (ext) {
        .final => "ZIDL_EXT_FINAL",
        .appendable => "ZIDL_EXT_APPENDABLE",
        .mutable => "ZIDL_EXT_MUTABLE",
    };
}

/// True if `s` (or its base or any nested struct/union/typedef member) owns
/// heap memory in the C backend (matching `zidl`'s `structHasSequenceFields`).
pub fn structHasHeapFields(type_table: *const std.StringHashMapUnmanaged(TypeEntry), s: *const StructDecl) bool {
    return structHasHeapFieldsDepth(type_table, s, 0);
}

fn structHasHeapFieldsDepth(type_table: *const std.StringHashMapUnmanaged(TypeEntry), s: *const StructDecl, depth: usize) bool {
    if (depth > 32) return false;
    if (s.base) |base_qn| {
        if (type_table.get(base_qn)) |entry| {
            if (entry == .struct_ and structHasHeapFieldsDepth(type_table, &entry.struct_, depth + 1)) return true;
        }
    }
    for (s.members) |m| {
        if (typeRefHasHeapDepth(type_table, m.resolved_type, depth + 1)) return true;
    }
    return false;
}

fn typeRefHasHeapDepth(type_table: *const std.StringHashMapUnmanaged(TypeEntry), tr: TypeRef, depth: usize) bool {
    if (depth > 32) return false;
    return switch (tr) {
        .string => |b| b == null,
        .wstring => |b| b == null,
        .sequence, .map => true,
        .named => |n| {
            if (type_table.get(n.qualified_name)) |entry| {
                return switch (entry) {
                    .struct_ => |*st| structHasHeapFieldsDepth(type_table, st, depth + 1),
                    .union_ => |*u| blk: {
                        for (u.case_types) |ct| {
                            if (typeRefHasHeapDepth(type_table, ct, depth + 1)) break :blk true;
                        }
                        break :blk false;
                    },
                    .typedef => |*td| typeRefHasHeapDepth(type_table, td.target, depth + 1),
                    else => false,
                };
            }
            return false;
        },
        else => false,
    };
}

// ── JSON request parsing ──────────────────────────────────────────────────────

pub fn parseRequest(backing_alloc: std.mem.Allocator, json_bytes: []const u8) !ParsedRequest {
    var arena = std.heap.ArenaAllocator.init(backing_alloc);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, json_bytes, .{}) catch
        return ParseError.InvalidJson;
    if (parsed != .object) return ParseError.InvalidRequestSchema;
    const root = parsed.object;

    const pv_val = root.get("protocol_version") orelse return ParseError.InvalidRequestSchema;
    if (pv_val != .integer or pv_val.integer != protocol_version) {
        return ParseError.UnsupportedProtocolVersion;
    }

    const zidl_version = reqStr(root, "zidl_version") catch return ParseError.InvalidRequestSchema;
    const language = reqStr(root, "language") catch return ParseError.InvalidRequestSchema;
    const input_stem = reqStr(root, "input_stem") catch return ParseError.InvalidRequestSchema;
    const input_path = optStr(root, "input_path", "");

    const opts = if (root.get("options")) |ov|
        if (ov == .object) try parseOptions(alloc, ov.object) else Options{}
    else
        Options{};

    var popts: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (root.get("plugin_options")) |pv| {
        if (pv == .object) {
            var it = pv.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .string) {
                    try popts.put(alloc, kv.key_ptr.*, kv.value_ptr.*.string);
                }
            }
        }
    }

    const core_files = try parseStrArray(alloc, root.get("core_files"));

    const spec_val = root.get("spec") orelse return ParseError.InvalidRequestSchema;
    if (spec_val != .object) return ParseError.InvalidRequestSchema;
    const spec_obj = spec_val.object;

    const items = try parseModuleItems(alloc, spec_obj.get("items"));
    var type_table: std.StringHashMapUnmanaged(TypeEntry) = .empty;
    if (spec_obj.get("type_table")) |ttv| {
        if (ttv == .object) {
            var it = ttv.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .object) {
                    try type_table.put(alloc, kv.key_ptr.*, try parseTypeEntry(alloc, kv.value_ptr.*.object));
                }
            }
        }
    }

    return .{
        .arena = arena,
        .request = .{
            .protocol_version = protocol_version,
            .zidl_version = zidl_version,
            .language = language,
            .input_stem = input_stem,
            .input_path = input_path,
            .options = opts,
            .plugin_options = popts,
            .core_files = core_files,
            .items = items,
            .type_table = type_table,
        },
    };
}

fn parseOptions(alloc: std.mem.Allocator, obj: std.json.ObjectMap) !Options {
    return .{
        .profile = optStr(obj, "profile", "full"),
        .default_extensibility = optStr(obj, "default_extensibility", "final"),
        .split_files = optBool(obj, "split_files", false),
        .no_typesupport = optBool(obj, "no_typesupport", false),
        .no_typeobject_support = optBool(obj, "no_typeobject_support", false),
        .generate_interfaces = optBool(obj, "generate_interfaces", false),
        .generate_views = optBool(obj, "generate_views", false),
        .type_prefix = optStr(obj, "type_prefix", ""),
        .export_macro = optStr(obj, "export_macro", ""),
        .header_guard_prefix = optStr(obj, "header_guard_prefix", ""),
        .pragma_once = optBool(obj, "pragma_once", false),
        .extern_c = optBool(obj, "extern_c", false),
        .cpp_namespace = optStr(obj, "cpp_namespace", ""),
        .cpp_pmr_containers = optBool(obj, "cpp_pmr_containers", false),
        .java_package = optStr(obj, "java_package", ""),
        .java_import_packages = try parseStrArray(alloc, obj.get("java_import_packages")),
        .python_package = optStr(obj, "python_package", ""),
        .python_import_packages = try parseStrArray(alloc, obj.get("python_import_packages")),
        .rust_module = optStr(obj, "rust_module", ""),
        .rust_import_modules = try parseStrArray(alloc, obj.get("rust_import_modules")),
        .zig_idiomatic_enums = optBool(obj, "zig_idiomatic_enums", false),
    };
}

fn parseModuleItems(alloc: std.mem.Allocator, val_opt: ?std.json.Value) anyerror![]const ModuleItem {
    const val = val_opt orelse return &.{};
    if (val != .array) return &.{};
    var out = try alloc.alloc(ModuleItem, val.array.items.len);
    for (val.array.items, 0..) |entry, i| {
        if (entry != .object) {
            out[i] = .{ .other = .{} };
            continue;
        }
        const kind = optStr(entry.object, "kind", "");
        if (std.mem.eql(u8, kind, "module")) {
            out[i] = .{ .module = .{
                .name = optStr(entry.object, "name", ""),
                .qualified_name = optStr(entry.object, "qualified_name", ""),
                .is_imported = optBool(entry.object, "is_imported", false),
                .items = try parseModuleItems(alloc, entry.object.get("items")),
            } };
        } else if (std.mem.eql(u8, kind, "struct")) {
            out[i] = .{ .struct_ = try parseStruct(alloc, entry.object) };
        } else {
            out[i] = .{ .other = .{
                .kind = kind,
                .name = optStr(entry.object, "name", ""),
            } };
        }
    }
    return out;
}

fn parseTypeEntry(alloc: std.mem.Allocator, obj: std.json.ObjectMap) anyerror!TypeEntry {
    const kind = optStr(obj, "kind", "");
    if (std.mem.eql(u8, kind, "struct")) {
        return .{ .struct_ = try parseStruct(alloc, obj) };
    }
    if (std.mem.eql(u8, kind, "enum")) {
        var bb: ?u16 = null;
        if (obj.get("annotations")) |av| {
            if (av == .object) bb = optU16(av.object, "bit_bound");
        }
        return .{ .enum_ = .{
            .name = optStr(obj, "name", ""),
            .qualified_name = optStr(obj, "qualified_name", ""),
            .bit_bound = bb,
        } };
    }
    if (std.mem.eql(u8, kind, "bitmask")) {
        var bb: ?u16 = null;
        if (obj.get("annotations")) |av| {
            if (av == .object) bb = optU16(av.object, "bit_bound");
        }
        return .{ .bitmask = .{
            .name = optStr(obj, "name", ""),
            .qualified_name = optStr(obj, "qualified_name", ""),
            .bit_bound = bb,
        } };
    }
    if (std.mem.eql(u8, kind, "union")) {
        var cases: std.ArrayListUnmanaged(TypeRef) = .empty;
        if (obj.get("cases")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |cval| {
                    if (cval != .object) continue;
                    const tv = cval.object.get("resolved_type") orelse cval.object.get("type") orelse continue;
                    try cases.append(alloc, try parseTypeRef(alloc, tv));
                }
            }
        }
        return .{ .union_ = .{
            .name = optStr(obj, "name", ""),
            .qualified_name = optStr(obj, "qualified_name", ""),
            .case_types = try cases.toOwnedSlice(alloc),
        } };
    }
    if (std.mem.eql(u8, kind, "typedef")) {
        const tv = obj.get("resolved_type") orelse obj.get("type") orelse return .other;
        return .{ .typedef = .{
            .name = optStr(obj, "name", ""),
            .qualified_name = optStr(obj, "qualified_name", ""),
            .target = try parseTypeRef(alloc, tv),
            .dimensions = try parseU64Array(alloc, obj.get("dimensions")),
        } };
    }
    return .other;
}

fn parseStruct(alloc: std.mem.Allocator, obj: std.json.ObjectMap) anyerror!StructDecl {
    var ann: TypeAnnotations = .{};
    if (obj.get("annotations")) |av| {
        if (av == .object) {
            const ext_s = optStr(av.object, "extensibility", "final");
            ann.extensibility = if (std.mem.eql(u8, ext_s, "appendable"))
                .appendable
            else if (std.mem.eql(u8, ext_s, "mutable"))
                .mutable
            else
                .final;
            ann.is_topic = optBool(av.object, "is_topic", false);
            ann.is_nested = optBool(av.object, "is_nested", false);
        }
    }

    var base: ?[]const u8 = null;
    if (obj.get("base")) |bv| {
        if (bv == .string) base = bv.string;
    }

    var members: []StructMember = &.{};
    if (obj.get("members")) |mv| {
        if (mv == .array) {
            members = try alloc.alloc(StructMember, mv.array.items.len);
            for (mv.array.items, 0..) |mval, i| {
                if (mval != .object) return ParseError.InvalidRequestSchema;
                const mo = mval.object;
                var mann: MemberAnnotations = .{};
                if (mo.get("annotations")) |mav| {
                    if (mav == .object) {
                        mann.is_key = optBool(mav.object, "is_key", false);
                        mann.is_optional = optBool(mav.object, "is_optional", false);
                        mann.must_understand = optBool(mav.object, "must_understand", false);
                        if (mav.object.get("member_id")) |idv| {
                            if (idv == .integer and idv.integer >= 0 and idv.integer <= std.math.maxInt(u32)) {
                                mann.member_id = @intCast(idv.integer);
                            }
                        }
                    }
                }
                const tr = try parseTypeRef(alloc, mo.get("type") orelse return ParseError.InvalidRequestSchema);
                const rtr = if (mo.get("resolved_type")) |rv| try parseTypeRef(alloc, rv) else tr;
                members[i] = .{
                    .name = optStr(mo, "name", ""),
                    .type_ref = tr,
                    .resolved_type = rtr,
                    .dimensions = try parseU64Array(alloc, mo.get("dimensions")),
                    .annotations = mann,
                };
            }
        }
    }

    return .{
        .name = optStr(obj, "name", ""),
        .qualified_name = optStr(obj, "qualified_name", ""),
        .base = base,
        // Older generators omit the capability. Never project inherited fields.
        .has_field_mask = optBool(obj, "has_field_mask", false) and base == null and members.len > 0 and members.len <= 64,
        .has_key = optBool(obj, "has_key", false),
        .has_type_metadata = optBool(obj, "has_type_metadata", false),
        .annotations = ann,
        .members = members,
    };
}

fn parseTypeRef(alloc: std.mem.Allocator, val: std.json.Value) anyerror!TypeRef {
    if (val != .object) return ParseError.InvalidRequestSchema;
    const obj = val.object;
    const kind = optStr(obj, "kind", "");
    if (std.mem.eql(u8, kind, "base")) {
        return .{ .base = optStr(obj, "name", "") };
    }
    if (std.mem.eql(u8, kind, "named")) {
        return .{ .named = .{
            .decl_kind = optStr(obj, "decl_kind", ""),
            .qualified_name = optStr(obj, "qualified_name", ""),
        } };
    }
    if (std.mem.eql(u8, kind, "string")) {
        return .{ .string = optU64(obj, "bound") };
    }
    if (std.mem.eql(u8, kind, "wstring")) {
        return .{ .wstring = optU64(obj, "bound") };
    }
    if (std.mem.eql(u8, kind, "sequence")) {
        const elem = try alloc.create(TypeRef);
        elem.* = try parseTypeRef(alloc, obj.get("element") orelse return ParseError.InvalidRequestSchema);
        return .{ .sequence = .{ .element = elem, .bound = optU64(obj, "bound") } };
    }
    if (std.mem.eql(u8, kind, "fixed")) {
        const digits = optU64(obj, "digits") orelse 0;
        const scale = optU64(obj, "scale") orelse 0;
        if (digits > std.math.maxInt(u8) or scale > std.math.maxInt(u8)) return ParseError.InvalidRequestSchema;
        return .{ .fixed = .{
            .digits = @intCast(digits),
            .scale = @intCast(scale),
        } };
    }
    if (std.mem.eql(u8, kind, "map")) {
        const k = try alloc.create(TypeRef);
        const v = try alloc.create(TypeRef);
        k.* = try parseTypeRef(alloc, obj.get("key") orelse return ParseError.InvalidRequestSchema);
        v.* = try parseTypeRef(alloc, obj.get("value") orelse return ParseError.InvalidRequestSchema);
        return .{ .map = .{ .key = k, .value = v, .bound = optU64(obj, "bound") } };
    }
    return ParseError.InvalidRequestSchema;
}

// ── JSON response serialization ───────────────────────────────────────────────

pub fn serializeResponse(alloc: std.mem.Allocator, resp: Response) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("protocol_version");
    try jw.write(protocol_version);
    try jw.objectField("error");
    if (resp.error_message) |msg| try jw.write(msg) else try jw.write(null);
    try jw.objectField("diagnostics");
    try jw.beginArray();
    for (resp.diagnostics) |d| {
        try jw.beginObject();
        try jw.objectField("severity");
        try jw.write(d.severity);
        try jw.objectField("message");
        try jw.write(d.message);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("files");
    try jw.beginArray();
    for (resp.files) |f| {
        try jw.beginObject();
        try jw.objectField("path");
        try jw.write(f.path);
        try jw.objectField("content");
        try jw.write(f.content);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

// ── Small JSON extraction helpers ─────────────────────────────────────────────

fn reqStr(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = obj.get(key) orelse return error.Missing;
    if (v != .string) return error.BadType;
    return v.string;
}

fn optStr(obj: std.json.ObjectMap, key: []const u8, default: []const u8) []const u8 {
    const v = obj.get(key) orelse return default;
    return if (v == .string) v.string else default;
}

fn optBool(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = obj.get(key) orelse return default;
    return if (v == .bool) v.bool else default;
}

fn optU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}

fn optU16(obj: std.json.ObjectMap, key: []const u8) ?u16 {
    const v = obj.get(key) orelse return null;
    if (v == .integer and v.integer >= 0 and v.integer <= std.math.maxInt(u16)) return @intCast(v.integer);
    return null;
}

fn parseStrArray(alloc: std.mem.Allocator, val_opt: ?std.json.Value) ![]const []const u8 {
    const val = val_opt orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (val.array.items) |it| {
        if (it == .string) try out.append(alloc, it.string);
    }
    return out.toOwnedSlice(alloc);
}

fn parseU64Array(alloc: std.mem.Allocator, val_opt: ?std.json.Value) ![]const u64 {
    const val = val_opt orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayListUnmanaged(u64) = .empty;
    for (val.array.items) |it| {
        if (it == .integer and it.integer >= 0) try out.append(alloc, @intCast(it.integer));
    }
    return out.toOwnedSlice(alloc);
}

test "parseRequest and serializeResponse round-trip cleanly" {
    const req_json =
        \\{
        \\  "protocol_version": 1,
        \\  "zidl_version": "0.5.6-dev",
        \\  "language": "java",
        \\  "input_stem": "smoke",
        \\  "input_path": "smoke.idl",
        \\  "options": { "java_import_packages": ["DDS=io.zzdds.dcps"] },
        \\  "plugin_options": { "tag": "ok" },
        \\  "core_files": ["Smoke.java"],
        \\  "spec": {
        \\    "items": [{
        \\      "kind": "struct",
        \\      "name": "Msg",
        \\      "qualified_name": "Msg",
        \\      "has_key": true,
        \\      "annotations": { "extensibility": "final", "is_topic": true, "is_nested": false },
        \\      "members": [{
        \\        "name": "id",
        \\        "type": { "kind": "base", "name": "int32" },
        \\        "resolved_type": { "kind": "base", "name": "int32" },
        \\        "dimensions": [],
        \\        "annotations": { "is_key": true, "is_optional": false, "member_id": 0 }
        \\      }]
        \\    }],
        \\    "type_table": {}
        \\  }
        \\}
    ;
    var parsed = try parseRequest(std.testing.allocator, req_json);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("java", parsed.request.language);
    try std.testing.expectEqualStrings("smoke", parsed.request.input_stem);
    try std.testing.expectEqual(@as(usize, 1), parsed.request.items.len);
    try std.testing.expectEqual(FilterKind.i64, classifyFilterKind(parsed.request.items[0].struct_.members[0].resolved_type, &parsed.request.type_table));

    const resp_bytes = try serializeResponse(std.testing.allocator, .{
        .files = &.{.{ .path = "MsgTypeSupport.java", .content = "// ok\n" }},
        .diagnostics = &.{.{ .severity = "warning", .message = "note" }},
    });
    defer std.testing.allocator.free(resp_bytes);
    try std.testing.expect(std.mem.indexOf(u8, resp_bytes, "MsgTypeSupport.java") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_bytes, "\"severity\":\"warning\"") != null);
}

test "parseRequest errors, type kinds, and classifyFilterKind" {
    try std.testing.expectError(ParseError.InvalidJson, parseRequest(std.testing.allocator, "{bad"));
    try std.testing.expectError(ParseError.InvalidRequestSchema, parseRequest(std.testing.allocator, "[]"));
    try std.testing.expectError(ParseError.UnsupportedProtocolVersion, parseRequest(std.testing.allocator, "{\"protocol_version\":99}"));
    try std.testing.expectError(
        ParseError.InvalidRequestSchema,
        parseRequest(std.testing.allocator, "{\"protocol_version\":1,\"zidl_version\":\"0.5.6\",\"language\":\"java\",\"input_stem\":\"x\",\"spec\":{\"items\":[{\"kind\":\"struct\",\"name\":\"S\",\"qualified_name\":\"S\",\"members\":[1]}]}}"),
    );
    try std.testing.expectError(
        ParseError.InvalidRequestSchema,
        parseRequest(std.testing.allocator, "{\"protocol_version\":1,\"zidl_version\":\"0.5.6\",\"language\":\"java\",\"input_stem\":\"x\",\"spec\":{\"items\":[{\"kind\":\"struct\",\"name\":\"S\",\"qualified_name\":\"S\",\"members\":[{\"name\":\"f\",\"type\":{\"kind\":\"fixed\",\"digits\":300,\"scale\":0}}]}]}}"),
    );

    const req_json =
        \\{
        \\  "protocol_version": 1,
        \\  "zidl_version": "0.5.6",
        \\  "language": "java",
        \\  "input_stem": "kinds",
        \\  "input_path": "kinds.idl",
        \\  "options": {},
        \\  "plugin_options": {},
        \\  "core_files": [],
        \\  "spec": {
        \\    "items": [{
        \\      "kind": "struct",
        \\      "name": "S",
        \\      "qualified_name": "S",
        \\      "has_key": false,
        \\      "annotations": { "extensibility": "mutable", "is_topic": true, "is_nested": false },
        \\      "members": [
        \\        { "name": "s", "type": { "kind": "string", "bound": 16 }, "resolved_type": { "kind": "string", "bound": 16 }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "ws", "type": { "kind": "wstring", "bound": null }, "resolved_type": { "kind": "wstring", "bound": null }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "u64", "type": { "kind": "base", "name": "uint64" }, "resolved_type": { "kind": "base", "name": "uint64" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "f32", "type": { "kind": "base", "name": "float" }, "resolved_type": { "kind": "base", "name": "float" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "f64", "type": { "kind": "base", "name": "double" }, "resolved_type": { "kind": "base", "name": "double" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "f128", "type": { "kind": "base", "name": "long_double" }, "resolved_type": { "kind": "base", "name": "long_double" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "seq", "type": { "kind": "sequence", "element": { "kind": "base", "name": "octet" }, "bound": 8 }, "resolved_type": { "kind": "sequence", "element": { "kind": "base", "name": "octet" }, "bound": 8 }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "fx", "type": { "kind": "fixed", "digits": 10, "scale": 2 }, "resolved_type": { "kind": "fixed", "digits": 10, "scale": 2 }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "mp", "type": { "kind": "map", "key": { "kind": "string", "bound": null }, "value": { "kind": "base", "name": "int32" }, "bound": null }, "resolved_type": { "kind": "map", "key": { "kind": "string", "bound": null }, "value": { "kind": "base", "name": "int32" }, "bound": null }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "en", "type": { "kind": "named", "name": "E", "qualified_name": "E", "decl_kind": "enum" }, "resolved_type": { "kind": "named", "name": "E", "qualified_name": "E", "decl_kind": "enum" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } },
        \\        { "name": "bm", "type": { "kind": "named", "name": "B", "qualified_name": "B", "decl_kind": "bitmask" }, "resolved_type": { "kind": "named", "name": "B", "qualified_name": "B", "decl_kind": "bitmask" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } }
        \\      ]
        \\    }],
        \\    "type_table": {
        \\      "E": { "kind": "enum", "name": "E", "qualified_name": "E", "annotations": { "bit_bound": 32 }, "enumerators": [] },
        \\      "B": { "kind": "bitmask", "name": "B", "qualified_name": "B", "annotations": { "bit_bound": 64 }, "flags": [] },
        \\      "Td": { "kind": "typedef", "name": "Td", "qualified_name": "Td", "target": { "kind": "base", "name": "int32" }, "dimensions": [2] },
        \\      "Un": { "kind": "union", "name": "Un", "qualified_name": "Un" }
        \\    }
        \\  }
        \\}
    ;
    var parsed = try parseRequest(std.testing.allocator, req_json);
    defer parsed.deinit();
    const ms = parsed.request.items[0].struct_.members;
    const tt = &parsed.request.type_table;
    try std.testing.expectEqual(FilterKind.string, classifyFilterKind(ms[0].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.string, classifyFilterKind(ms[1].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.u64, classifyFilterKind(ms[2].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.f32, classifyFilterKind(ms[3].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.f64, classifyFilterKind(ms[4].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.f128, classifyFilterKind(ms[5].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.skip, classifyFilterKind(ms[6].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.skip, classifyFilterKind(ms[7].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.skip, classifyFilterKind(ms[8].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.i64, classifyFilterKind(ms[9].resolved_type, tt));
    try std.testing.expectEqual(FilterKind.u64, classifyFilterKind(ms[10].resolved_type, tt));
    try std.testing.expect(isTopicStruct(&parsed.request.items[0].struct_));
}

test "structHasHeapFields covers nested structs, unions, and zidl typedef schema" {
    const req_json =
        \\{
        \\  "protocol_version": 1,
        \\  "zidl_version": "0.6.0",
        \\  "language": "c",
        \\  "input_stem": "meta",
        \\  "input_path": "meta.idl",
        \\  "options": {},
        \\  "plugin_options": {},
        \\  "core_files": [],
        \\  "spec": {
        \\    "items": [
        \\      {
        \\        "kind": "struct",
        \\        "name": "WithUnion",
        \\        "qualified_name": "WithUnion",
        \\        "has_key": true,
        \\        "annotations": { "extensibility": "final", "is_topic": true, "is_nested": false },
        \\        "members": [
        \\          { "name": "a", "type": { "kind": "base", "name": "uint8" }, "resolved_type": { "kind": "base", "name": "uint8" }, "dimensions": [], "annotations": { "is_key": true, "is_optional": false } },
        \\          { "name": "u", "type": { "kind": "named", "name": "HeapUnion", "qualified_name": "HeapUnion", "decl_kind": "union" }, "resolved_type": { "kind": "named", "name": "HeapUnion", "qualified_name": "HeapUnion", "decl_kind": "union" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } }
        \\        ]
        \\      },
        \\      {
        \\        "kind": "struct",
        \\        "name": "BoundedOnly",
        \\        "qualified_name": "BoundedOnly",
        \\        "has_key": true,
        \\        "annotations": { "extensibility": "appendable", "is_topic": true, "is_nested": false },
        \\        "members": [
        \\          { "name": "s", "type": { "kind": "string", "bound": 32 }, "resolved_type": { "kind": "string", "bound": 32 }, "dimensions": [], "annotations": { "is_key": true, "is_optional": false } }
        \\        ]
        \\      },
        \\      {
        \\        "kind": "struct",
        \\        "name": "TdHeap",
        \\        "qualified_name": "TdHeap",
        \\        "has_key": true,
        \\        "annotations": { "extensibility": "final", "is_topic": true, "is_nested": false },
        \\        "members": [
        \\          { "name": "k", "type": { "kind": "named", "name": "SmallArr", "qualified_name": "SmallArr", "decl_kind": "typedef" }, "resolved_type": { "kind": "named", "name": "SmallArr", "qualified_name": "SmallArr", "decl_kind": "typedef" }, "dimensions": [], "annotations": { "is_key": true, "is_optional": false } },
        \\          { "name": "v", "type": { "kind": "named", "name": "StrArr", "qualified_name": "StrArr", "decl_kind": "typedef" }, "resolved_type": { "kind": "named", "name": "StrArr", "qualified_name": "StrArr", "decl_kind": "typedef" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } }
        \\        ]
        \\      },
        \\      {
        \\        "kind": "struct",
        \\        "name": "TdScalarOnly",
        \\        "qualified_name": "TdScalarOnly",
        \\        "has_key": false,
        \\        "annotations": { "extensibility": "final", "is_topic": true, "is_nested": false },
        \\        "members": [
        \\          { "name": "k", "type": { "kind": "named", "name": "SmallArr", "qualified_name": "SmallArr", "decl_kind": "typedef" }, "resolved_type": { "kind": "named", "name": "SmallArr", "qualified_name": "SmallArr", "decl_kind": "typedef" }, "dimensions": [], "annotations": { "is_key": false, "is_optional": false } }
        \\        ]
        \\      }
        \\    ],
        \\    "type_table": {
        \\      "HeapUnion": { "kind": "union", "name": "HeapUnion", "qualified_name": "HeapUnion", "cases": [{ "resolved_type": { "kind": "string", "bound": null } }] },
        \\      "SmallArr": { "kind": "typedef", "name": "SmallArr", "qualified_name": "SmallArr", "type": { "kind": "base", "name": "int32" }, "dimensions": [2] },
        \\      "StrArr": { "kind": "typedef", "name": "StrArr", "qualified_name": "StrArr", "type": { "kind": "string", "bound": null }, "resolved_type": { "kind": "string", "bound": null }, "dimensions": [2] }
        \\    }
        \\  }
        \\}
    ;
    var parsed = try parseRequest(std.testing.allocator, req_json);
    defer parsed.deinit();
    const tt = &parsed.request.type_table;
    try std.testing.expect(structHasHeapFields(tt, &parsed.request.items[0].struct_));
    try std.testing.expect(!structHasHeapFields(tt, &parsed.request.items[1].struct_));
    try std.testing.expect(structHasHeapFields(tt, &parsed.request.items[2].struct_));
    try std.testing.expect(!structHasHeapFields(tt, &parsed.request.items[3].struct_));
    try std.testing.expectEqualStrings("ZIDL_EXT_FINAL", encapKindC(.final));
    try std.testing.expectEqualStrings("ZIDL_EXT_APPENDABLE", encapKindC(.appendable));
    try std.testing.expectEqualStrings("ZIDL_EXT_MUTABLE", encapKindC(.mutable));
}

/// A request for DDS-XTypes 1.3 Annex E's four built-in types, for the
/// emitters' tests.
pub fn annexETestRequest(comptime language: []const u8, comptime core_file: []const u8) []const u8 {
    return "{\"protocol_version\":1,\"zidl_version\":\"0.6.10\",\"language\":\"" ++ language ++
        "\",\"input_stem\":\"builtin_types\",\"input_path\":\"builtin_types.idl\",\"options\":{},\"plugin_options\":{}," ++
        "\"core_files\":[\"" ++ core_file ++ "\"]," ++ annex_e_test_spec;
}

/// Checks that the writers of Annex E's String, KeyedString, Bytes and
/// KeyedBytes, in that order, have exactly their type's operations.
pub fn expectAnnexEWriters(writers: [4][]const u8) !void {
    const ops = [_][]const u8{
        "register_instance_w_key(", "register_instance_w_key_w_timestamp(", "unregister_instance_w_key(", "unregister_instance_w_key_w_timestamp(",
        "dispose_w_key(",           "dispose_w_key_w_timestamp(",           "get_key_value_w_key(",       "lookup_instance_w_key(",
        "write_string_w_key(",      "write_string_w_key_w_timestamp(",      "write_bytes_w_key(",         "write_bytes_w_key_w_timestamp(",
        "write_w_bytes(",           "write_w_bytes_w_timestamp(",
    };
    // Bit i: has ops[i]. The keyed types have the first eight.
    const has = [4]u16{ 0, 0x03ff, 0x3000, 0x0cff };
    for (writers, has) |text, mask| for (ops, 0..) |op, i| {
        const want = mask & (@as(u16, 1) << @intCast(i)) != 0;
        if ((std.mem.indexOf(u8, text, op) != null) != want) {
            std.debug.print("{s} {s}\n", .{ op, if (want) "missing" else "unexpected" });
            return error.TestUnexpectedResult;
        }
    };
}

/// The four texts that start at `markers`, each ending where the next starts.
pub fn annexESections(text: []const u8, markers: [4][]const u8) ![4][]const u8 {
    var starts: [5]usize = undefined;
    for (markers, 0..) |m, i| starts[i] = std.mem.indexOf(u8, text, m) orelse return error.TestUnexpectedResult;
    starts[4] = text.len;
    var out: [4][]const u8 = undefined;
    for (0..4) |i| {
        if (starts[i + 1] < starts[i]) return error.TestUnexpectedResult;
        out[i] = text[starts[i]..starts[i + 1]];
    }
    return out;
}

const annex_e_test_spec =
    \\"spec":{"items":[
    \\ {"kind":"module","name":"DDS","qualified_name":"DDS","is_imported":false,"items":[
    \\ {"kind":"struct","name":"String","qualified_name":"DDS::String","has_key":false,"annotations":{"extensibility":"appendable"},"members":[
    \\  {"name":"value","type":{"kind":"string"}}]},
    \\ {"kind":"struct","name":"KeyedString","qualified_name":"DDS::KeyedString","has_key":true,"annotations":{"extensibility":"appendable"},"members":[
    \\  {"name":"key","type":{"kind":"string"},"annotations":{"is_key":true}},{"name":"value","type":{"kind":"string"}}]},
    \\ {"kind":"struct","name":"Bytes","qualified_name":"DDS::Bytes","has_key":false,"annotations":{"extensibility":"appendable"},"members":[
    \\  {"name":"value","type":{"kind":"sequence","element":{"kind":"base","name":"octet"}}}]},
    \\ {"kind":"struct","name":"KeyedBytes","qualified_name":"DDS::KeyedBytes","has_key":true,"annotations":{"extensibility":"appendable"},"members":[
    \\  {"name":"key","type":{"kind":"string"},"annotations":{"is_key":true}},{"name":"value","type":{"kind":"sequence","element":{"kind":"base","name":"octet"}}}]}]}],
    \\ "type_table":{}}}
;

test "builtinKind recognizes the Annex E types by name and members only" {
    const req_json =
        \\{"protocol_version":1,"zidl_version":"0.6.10","language":"zig","input_stem":"b","input_path":"b.idl",
        \\ "options":{},"plugin_options":{},"core_files":["b.zig"],"spec":{"items":[
        \\ {"kind":"module","name":"DDS","items":[
        \\ {"kind":"struct","name":"String","qualified_name":"DDS::String","has_key":false,"annotations":{"extensibility":"appendable"},"members":[
        \\  {"name":"value","type":{"kind":"string"}}]},
        \\ {"kind":"struct","name":"KeyedString","qualified_name":"DDS::KeyedString","has_key":true,"annotations":{"extensibility":"appendable"},"members":[
        \\  {"name":"key","type":{"kind":"string"},"annotations":{"is_key":true}},{"name":"value","type":{"kind":"string"}}]},
        \\ {"kind":"struct","name":"Bytes","qualified_name":"DDS::Bytes","has_key":false,"annotations":{"extensibility":"appendable"},"members":[
        \\  {"name":"value","type":{"kind":"sequence","element":{"kind":"base","name":"octet"}}}]},
        \\ {"kind":"struct","name":"KeyedBytes","qualified_name":"DDS::KeyedBytes","has_key":true,"annotations":{"extensibility":"appendable"},"members":[
        \\  {"name":"key","type":{"kind":"string","bound":8},"annotations":{"is_key":true}},{"name":"value","type":{"kind":"sequence","element":{"kind":"base","name":"octet"}}}]}]},
        \\ {"kind":"struct","name":"KeyedString","qualified_name":"KeyedString","has_key":true,"annotations":{"extensibility":"appendable"},"members":[
        \\  {"name":"key","type":{"kind":"string"},"annotations":{"is_key":true}},{"name":"value","type":{"kind":"string"}}]}],
        \\ "type_table":{}}}
    ;
    var parsed = try parseRequest(std.testing.allocator, req_json);
    defer parsed.deinit();
    const items = parsed.request.items;
    const dds = items[0].module.items;
    try std.testing.expectEqual(Builtin.string, builtinKind(&dds[0].struct_).?);
    try std.testing.expectEqual(Builtin.keyed_string, builtinKind(&dds[1].struct_).?);
    try std.testing.expectEqual(Builtin.bytes, builtinKind(&dds[2].struct_).?);
    // A bounded key is not Annex E's KeyedBytes, nor is a KeyedString outside DDS.
    try std.testing.expectEqual(@as(?Builtin, null), builtinKind(&dds[3].struct_));
    try std.testing.expectEqual(@as(?Builtin, null), builtinKind(&items[1].struct_));
}
