//! Shared C and C++ batch lookup for the zzdds C ABI.
const std = @import("std");
const ir = @import("ir.zig");

// Field indices include collections and other members we cannot expose.
// Exclude them even if a short-circuited branch mentions one by name.
pub fn mask(req: *const ir.Request, s: *const ir.StructDecl) u64 {
    if (!s.has_field_mask) return 0;
    var bits: u64 = 0;
    for (s.members, 0..) |m, i| {
        if (m.dimensions.len != 0 or ir.classifyFilterKind(m.resolved_type, &req.type_table) == .skip) continue;
        bits |= @as(u64, 1) << @intCast(i);
    }
    return bits;
}

pub fn emit(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), name: []const u8, cpp_type: ?[]const u8, allowed: u64) !void {
    if (allowed == 0) return;
    try out.print(alloc,
        \\bool {s}_get_fields_from_cdr(void *_ctx, const uint8_t *_payload, size_t _len, zzdds_filter_field *_fields, size_t _count) {{
        \\    (void)_ctx;
        \\
    , .{name});
    if (cpp_type != null) try out.appendSlice(alloc,
        \\#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)
        \\    try {
        \\#endif
        \\
    );
    try out.print(alloc,
        \\    uint64_t _want = 0;
        \\    for (size_t _i = 0; _i < _count; ++_i) {{
        \\        uint32_t _fi;
        \\        if ({[c]s}_field_index(_fields[_i].name, _fields[_i].name_len, &_fi))
        \\            _want |= UINT64_C(1) << _fi;
        \\    }}
        \\    _want &= UINT64_C(0x{[bits]x});
        \\    ZidlCdrReader _reader;
        \\    if (zidl_cdr_reader_init(&_reader, _payload, _len)) return false;
        \\    {[type]s} _v{[init]s};
        \\    int _rc = {[c]s}_deserialize_selected(&_reader, _want, &_v);
        \\    if (!_rc) {{
        \\        for (size_t _i = 0; _i < _count; ++_i) {{
        \\            zzdds_filter_field *_f = &_fields[_i];
        \\            if (!{[c]s}_zzdds_extract_field({[ref]s}_v, _f->name, _f->name_len, &_f->value, _f->scratch, _f->scratch_len))
        \\                _f->value.kind = ZZDDS_FILTER_KIND_MISSING;
        \\        }}
        \\    }}
        \\
    , .{ .c = name, .bits = allowed, .type = cpp_type orelse name, .init = if (cpp_type != null) "{}" else "; memset(&_v, 0, sizeof(_v))", .ref = if (cpp_type != null) "" else "&" });
    if (cpp_type == null) try out.print(alloc, "    {s}_deinit_selected(&_v, _want);\n", .{name});
    try out.appendSlice(alloc, "    return _rc == 0;\n");
    if (cpp_type != null) try out.appendSlice(alloc,
        \\#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)
        \\    } catch (...) { return false; }
        \\#endif
        \\
    );
    try out.appendSlice(alloc, "}\n\n");
}
