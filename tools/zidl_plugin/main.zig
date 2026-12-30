//! `zidl-gen-zzdds` — subprocess plugin for `zidl` (`--plugin zzdds`).
//!
//! Reads a `protocol_version: 1` `PluginRequest` JSON document from stdin,
//! dispatches to the requested language emitter, and writes `PluginResponse`
//! JSON to stdout.

const std = @import("std");
pub const ir = @import("ir.zig");
pub const c = @import("c.zig");
pub const cpp = @import("cpp.zig");
pub const python = @import("python.zig");
pub const java = @import("java.zig");
pub const rust = @import("rust.zig");
pub const zig = @import("zig.zig");

pub fn dispatch(
    alloc: std.mem.Allocator,
    req: *const ir.Request,
    out_files: *std.ArrayListUnmanaged(ir.GeneratedFile),
) !?[]const u8 {
    if (std.mem.eql(u8, req.language, "c")) {
        try c.generate(alloc, req, out_files);
        return null;
    }
    if (std.mem.eql(u8, req.language, "cpp")) {
        try cpp.generate(alloc, req, out_files);
        return null;
    }
    if (std.mem.eql(u8, req.language, "python")) {
        try python.generate(alloc, req, out_files);
        return null;
    }
    if (std.mem.eql(u8, req.language, "java")) {
        try java.generate(alloc, req, out_files);
        return null;
    }
    if (std.mem.eql(u8, req.language, "rust")) {
        try rust.generate(alloc, req, out_files);
        return null;
    }
    if (std.mem.eql(u8, req.language, "zig")) {
        try zig.generate(alloc, req, out_files);
        return null;
    }
    return try std.fmt.allocPrint(alloc, "zidl-gen-zzdds does not yet support language '{s}'", .{req.language});
}

pub fn processRequest(alloc: std.mem.Allocator, req_bytes: []const u8) ![]u8 {
    var parsed = ir.parseRequest(alloc, req_bytes) catch |err| {
        const msg = try std.fmt.allocPrint(alloc, "invalid PluginRequest: {s}", .{@errorName(err)});
        return ir.serializeResponse(alloc, .{ .error_message = msg });
    };
    defer parsed.deinit();

    var files: std.ArrayListUnmanaged(ir.GeneratedFile) = .empty;
    const err_msg = try dispatch(alloc, &parsed.request, &files);
    return ir.serializeResponse(alloc, .{
        .error_message = err_msg,
        .files = files.items,
    });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var in_buf: [4096]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const req_bytes = try stdin_r.interface.allocRemaining(alloc, .unlimited);

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const stdout = &stdout_w.interface;

    const resp = try processRequest(alloc, req_bytes);
    try stdout.writeAll(resp);
    try stdout.flush();
}

test "processRequest handles java, unsupported language, and invalid requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Valid Java request.
    const java_req =
        \\{"protocol_version":1,"zidl_version":"0.5.6","language":"java","input_stem":"demo","input_path":"demo.idl","options":{},"plugin_options":{},"core_files":[],"spec":{"items":[{"kind":"struct","name":"Msg","qualified_name":"Msg","has_key":false,"annotations":{"extensibility":"final","is_topic":true,"is_nested":false},"members":[]}],"type_table":{}}}
    ;
    const java_resp = try processRequest(alloc, java_req);
    try std.testing.expect(std.mem.indexOf(u8, java_resp, "MsgTypeSupport.java") != null);
    try std.testing.expect(std.mem.indexOf(u8, java_resp, "MsgDataWriter.java") != null);
    try std.testing.expect(std.mem.indexOf(u8, java_resp, "MsgDataReader.java") != null);

    // Valid Zig request.
    const zig_req =
        \\{"protocol_version":1,"zidl_version":"0.5.6","language":"zig","input_stem":"demo","input_path":"demo.idl","options":{},"plugin_options":{},"core_files":[],"spec":{"items":[{"kind":"struct","name":"Msg","qualified_name":"Msg","has_key":false,"annotations":{"extensibility":"final","is_topic":true,"is_nested":false},"members":[]}],"type_table":{}}}
    ;
    const zig_resp = try processRequest(alloc, zig_req);
    try std.testing.expect(std.mem.indexOf(u8, zig_resp, "demo_zzdds.zig") != null);

    // Valid C request.
    const c_req =
        \\{"protocol_version":1,"zidl_version":"0.5.6","language":"c","input_stem":"demo","input_path":"demo.idl","options":{},"plugin_options":{},"core_files":[],"spec":{"items":[{"kind":"struct","name":"Msg","qualified_name":"Msg","has_key":false,"annotations":{"extensibility":"final","is_topic":true,"is_nested":false},"members":[]}],"type_table":{}}}
    ;
    const c_resp = try processRequest(alloc, c_req);
    try std.testing.expect(std.mem.indexOf(u8, c_resp, "demo_zzdds.h") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_resp, "demo_zzdds.c") != null);

    const cpp_req = try std.mem.replaceOwned(u8, alloc, c_req, "\"c\"", "\"cpp\"");
    const cpp_resp = try processRequest(alloc, cpp_req);
    try std.testing.expect(std.mem.indexOf(u8, cpp_resp, "demo_zzdds.hpp") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp_resp, "demo_zzdds.cpp") != null);

    const py_req = try std.mem.replaceOwned(u8, alloc, c_req, "\"c\"", "\"python\"");
    const py_resp = try processRequest(alloc, py_req);
    try std.testing.expect(std.mem.indexOf(u8, py_resp, "demo_zzdds.py") != null);

    const rs_req = try std.mem.replaceOwned(u8, alloc, c_req, "\"c\"", "\"rust\"");
    const rs_resp = try processRequest(alloc, rs_req);
    try std.testing.expect(std.mem.indexOf(u8, rs_resp, "demo_zzdds.rs") != null);

    // Unsupported language returns error JSON.
    const bad_lang_req =
        \\{"protocol_version":1,"zidl_version":"0.5.6","language":"cobol","input_stem":"demo","input_path":"demo.idl","options":{},"plugin_options":{},"core_files":[],"spec":{"items":[],"type_table":{}}}
    ;
    const bad_lang_resp = try processRequest(alloc, bad_lang_req);
    try std.testing.expect(std.mem.indexOf(u8, bad_lang_resp, "does not yet support language 'cobol'") != null);

    // Invalid JSON returns error JSON.
    const bad_json_resp = try processRequest(alloc, "{not json");
    try std.testing.expect(std.mem.indexOf(u8, bad_json_resp, "invalid PluginRequest: InvalidJson") != null);
}

test {
    std.testing.refAllDecls(@This());
}

test "field mask capability and declaration order in generated filter callbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "python", "rust", "c", "cpp" }) |lang| {
        for ([_][]const u8{ "", "\"has_field_mask\":false,", "\"has_field_mask\":true," }, 0..) |flag, i| {
            const fixture = try std.mem.concat(alloc, u8, &.{
                "{\"protocol_version\":1,\"zidl_version\":\"dev\",\"language\":\"", lang,
                \\", "input_stem":"demo","input_path":"demo.idl","options":{},"plugin_options":{},"core_files":[],
                \\ "spec":{"items":[{"kind":"struct","name":"Msg","qualified_name":"Msg","has_key":true,
                ,
                flag,
                \\ "members":[{"name":"data","type":{"kind":"sequence","element":{"kind":"base","name":"octet"}}},
                \\ {"name":"id","type":{"kind":"base","name":"uint32"},"annotations":{"is_key":true}},
                \\ {"name":"label","type":{"kind":"string"},"annotations":{"is_optional":true}}]}],"type_table":{}}}
                ,
            });
            const response = try processRequest(alloc, fixture);
            const selected = i == 2;
            try std.testing.expect(std.mem.indexOf(u8, response, "MsgTypeSupport") != null);
            if (std.mem.eql(u8, lang, "c") or std.mem.eql(u8, lang, "cpp")) {
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "zzdds_register_type_support_checked_batch") != null);
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "Msg_get_fields_from_cdr") != null);
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "_want &= UINT64_C(0x6)") != null);
                try std.testing.expectEqual(@as(usize, @intFromBool(selected)), std.mem.count(u8, response, "Msg_deserialize_selected(&_reader, _want, &_v)"));
                continue;
            }
            try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "deserialize_selected") != null);
            try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "<< 1") != null);
            const is_python = std.mem.eql(u8, lang, "python");
            if (is_python) {
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "def get_fields_from_cdr") != null);
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "mask &= 0x6") != null);
                try std.testing.expectEqual(@as(usize, @intFromBool(selected)), std.mem.count(u8, response, "deserialize_selected(zidl_cdr.CdrReader.from_bytes(payload), mask)"));
            } else {
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "const GET_FIELDS_FROM_CDR") != null);
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "sample.label.take().map(") != null);
                try std.testing.expectEqual(selected, std.mem.indexOf(u8, response, "mask &= 0x6u64") != null);
                try std.testing.expectEqual(@as(usize, @intFromBool(selected)), std.mem.count(u8, response, "Self::deserialize_selected(&mut reader, mask)"));
            }
            try std.testing.expectEqual(@as(usize, @intFromBool(selected)), std.mem.count(u8, response, "KEY_FIELD_MASK"));
            try std.testing.expectEqual(!selected, std.mem.indexOf(u8, response, if (is_python) "DATA_TYPE.from_cdr(payload)" else "Self::from_cdr(payload)") != null);
        }
    }
}
