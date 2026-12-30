//! C++ topic wrappers for zidl-gen-zzdds.
const std = @import("std");
const ir = @import("ir.zig");
const batch = @import("c_filter.zig");

pub fn generate(
    alloc: std.mem.Allocator,
    req: *const ir.Request,
    out_files: *std.ArrayListUnmanaged(ir.GeneratedFile),
) !void {
    if (req.options.no_typesupport) return;

    var topics: std.ArrayListUnmanaged(*const ir.StructDecl) = .empty;
    try ir.collectTopicStructs(alloc, req.items, &topics);
    if (topics.items.len == 0) return;

    var h = Generator{ .alloc = alloc, .req = req };
    var src = Generator{ .alloc = alloc, .req = req };
    const opts = req.options;
    const guard = try std.fmt.allocPrint(alloc, "{s}{s}_ZZDDS_HPP", .{ opts.header_guard_prefix, req.input_stem });
    for (guard) |*ch| ch.* = if (std.ascii.isAlphanumeric(ch.*)) std.ascii.toUpper(ch.*) else '_';
    if (opts.pragma_once) try h.write("#pragma once\n") else try h.print("#ifndef {s}\n#define {s}\n", .{ guard, guard });
    try h.print("#include \"{s}{s}.hpp\"\n", .{ req.input_stem, if (opts.split_files) "_all" else "" });
    try h.write("#include \"zzdds_c.h\"\n#include \"dcps.hpp\"\n#include <memory>\n#include <type_traits>\n#include <unordered_map>\n#include <utility>\n\n");
    try src.print("#include \"{s}_zzdds.hpp\"\n", .{req.input_stem});
    try src.write("#include \"dcps_impl.hpp\"\n#include <cstring>\n#define ZZDDS_KEY_VALUE_BUF_SIZE 4096\n\n");
    const ns = opts.cpp_namespace;
    if (ns.len != 0) {
        try h.print("namespace {s} {{\n", .{ns});
        try src.print("namespace {s} {{\n", .{ns});
    }
    for (topics.items) |s| {
        const name = try ir.prefixedCNameFromQualified(alloc, s.qualified_name, opts.type_prefix);
        const qname = try std.fmt.allocPrint(alloc, "::{s}{s}{s}", .{ ns, if (ns.len == 0) "" else "::", s.qualified_name });
        try h.print("extern \"C\" {s}{s}bool {s}_get_field_from_cdr(const uint8_t *, size_t, const char *, size_t, zzdds_filter_value *, uint8_t *, size_t);\n", .{ opts.export_macro, if (opts.export_macro.len == 0) "" else " ", name });
        if (ir.filterableMask(req, s) != 0) try h.print("extern \"C\" {s}{s}bool {s}_get_fields_from_cdr(void *, const uint8_t *, size_t, zzdds_filter_field *, size_t);\n", .{ opts.export_macro, if (opts.export_macro.len == 0) "" else " ", name });
        try h.emitStructZzddsWrapperDecls(s, qname);
        if (!s.has_key) try src.emitKeyless(s, name, qname);
        try src.emitStructZzddsWrappers(s, name, qname);
    }
    if (ns.len != 0) {
        try h.write("}\n");
        try src.write("}\n");
    }
    if (!opts.pragma_once) try h.write("#endif\n");
    try out_files.append(alloc, .{ .path = try std.fmt.allocPrint(alloc, "{s}_zzdds.hpp", .{req.input_stem}), .content = h.out.items });
    try out_files.append(alloc, .{ .path = try std.fmt.allocPrint(alloc, "{s}_zzdds.cpp", .{req.input_stem}), .content = src.out.items });
}

const Generator = struct {
    alloc: std.mem.Allocator,
    req: *const ir.Request,
    out: std.ArrayListUnmanaged(u8) = .empty,
    indent_depth: usize = 1,

    fn write(self: *Generator, bytes: []const u8) !void {
        try self.out.appendSlice(self.alloc, bytes);
    }

    fn print(self: *Generator, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(self.alloc, fmt, args);
    }

    fn indent(self: *Generator) !void {
        for (0..self.indent_depth) |_| try self.write("    ");
    }

    fn writeI(self: *Generator, bytes: []const u8) !void {
        try self.indent();
        try self.write(bytes);
    }

    fn printI(self: *Generator, comptime fmt: []const u8, args: anytype) !void {
        try self.indent();
        try self.print(fmt, args);
    }

    fn baseStruct(self: *Generator, s: *const ir.StructDecl) ?*const ir.StructDecl {
        const entry = self.req.type_table.getPtr(s.base orelse return null) orelse return null;
        return if (entry.* == .struct_) &entry.struct_ else null;
    }

    /// A sample decode into `value`: the selected-field family where zidl has
    /// it (`ir.supportsSelection`), else (mutable structs) the plain deserialize.
    fn sampleDecode(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, reader: []const u8, mask: []const u8, value: []const u8) ![]const u8 {
        if (ir.supportsSelection(s)) return std.fmt.allocPrint(self.alloc, "{s}_deserialize_selected({s}, {s}, {s})", .{ c_name, reader, mask, value });
        return std.fmt.allocPrint(self.alloc, "{s}_deserialize({s}, {s})", .{ c_name, reader, value });
    }

    /// The key fields of a whole sample in `_r`, decoded into `_tmp`.
    fn keyDecode(self: *Generator, s: *const ir.StructDecl, c_name: []const u8) ![]const u8 {
        return self.sampleDecode(s, c_name, "&_r", try std.fmt.allocPrint(self.alloc, "{s}_KEY_FIELD_MASK", .{c_name}), "&_tmp");
    }

    fn emitKeyless(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, cpp_qname: []const u8) !void {
        // An empty key-only body: nothing for final, a zero DHEADER for
        // appendable XCDR2, and an empty mutable frame (a zero DHEADER, or
        // PID_LIST_END in XCDR1) for mutable.
        const ext = s.annotations.extensibility;
        try self.print("static int {s}_serialize_key(ZidlCdrWriter *_w, const {s} *_v) {{\n", .{ c_name, cpp_qname });
        try self.writeI("(void)_v;\n");
        switch (ext) {
            .appendable => {
                try self.writeI("size_t _dh;\n");
                try self.writeI("int _rc = zidl_cdr_reserve_dheader_maybe(_w, &_dh);\n");
                try self.writeI("if (_rc) return _rc;\n");
                try self.writeI("if (_dh != (size_t)-1) { _rc = zidl_cdr_patch_dheader_checked(_w, _dh); if (_rc) return _rc; }\n");
            },
            .mutable => {
                try self.writeI("size_t _frame = 0;\n");
                try self.writeI("int _rc = zidl_cdr_begin_mutable_write(_w, &_frame);\n");
                try self.writeI("if (_rc) return _rc;\n");
                try self.writeI("_rc = zidl_cdr_end_mutable_write(_w, _frame);\n");
                try self.writeI("if (_rc) return _rc;\n");
            },
            .final => try self.writeI("(void)_w;\n"),
        }
        try self.writeI("return ZIDL_CDR_OK;\n}\n");
        try self.print("static int {s}_deserialize_key(ZidlCdrReader *_r, {s} *) {{\n", .{ c_name, cpp_qname });
        switch (ext) {
            .appendable => try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n        size_t end;\n        return zidl_cdr_read_mutable_dheader(_r, &end);\n    }\n"),
            .mutable => try self.writeI("return zidl_cdr_skip_mutable(_r);\n"),
            .final => try self.writeI("(void)_r;\n"),
        }
        try self.writeI("return ZIDL_CDR_OK;\n}\n");
        try self.print("static int {s}_compute_key_hash(const {s} *_v, uint8_t _hash[16]) {{\n", .{ c_name, cpp_qname });
        try self.writeI("(void)_v;\n");
        try self.writeI("memset(_hash, 0, 16);\n");
        try self.writeI("return ZIDL_CDR_OK;\n");
        try self.write("}\n\n");
    }

    fn moduleNsOf(qname: []const u8, name: []const u8) []const u8 {
        if (qname.len == name.len) return "";
        return qname[0 .. qname.len - name.len - 2];
    }

    fn emitAllocationTry(self: *Generator) !void {
        try self.write("#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)\n");
        try self.writeI("try {\n");
        try self.write("#endif\n");
        self.indent_depth += 1;
    }

    /// The operations DDS-XTypes 1.3 Annex E adds to a built-in type's
    /// writer, inline in its class. A `handle` other than DDS_HANDLE_NIL must
    /// be the instance of `key`: BAD_PARAMETER otherwise.
    fn emitBuiltinWriterOps(self: *Generator, kind: ir.Builtin, cpp_qname: []const u8) !void {
        if (kind == .string) return;
        try self.write("    /* DDS-XTypes 1.3 Annex E. */\n");
        if (kind.bytes_payload()) {
            try self.write("    static bool byte_window_(const uint8_t *bytes, int32_t offset, int32_t length) { return offset >= 0 && length >= 0 && (bytes || length == 0); }\n");
            try self.print("    static void set_bytes_({s}& s, const uint8_t *bytes, int32_t offset, int32_t length) {{ if (length > 0) s.value.assign(bytes + offset, bytes + offset + length); }}\n", .{cpp_qname});
        }
        if (kind.keyed()) {
            try self.print("    static {s} key_holder_(const std::string& key) {{ {s} s; s.key = key; return s; }}\n", .{ cpp_qname, cpp_qname });
            try self.print("    bool handle_ok_(const {s}& s, DDS_InstanceHandle_t handle) {{ return handle == DDS_HANDLE_NIL || lookup_instance(s) == handle; }}\n", .{cpp_qname});
            try self.write("    DDS_InstanceHandle_t register_instance_w_key(const std::string& key) { return register_instance(key_holder_(key)); }\n");
            try self.write("    DDS_InstanceHandle_t register_instance_w_key_w_timestamp(const std::string& key, DDS_Time_t timestamp) { return register_instance_w_timestamp(key_holder_(key), timestamp); }\n");
            try self.write("    int unregister_instance_w_key(const std::string& key) { return unregister_instance(key_holder_(key)); }\n");
            try self.write("    int unregister_instance_w_key_w_timestamp(const std::string& key, DDS_Time_t timestamp) { return unregister_instance_w_timestamp(key_holder_(key), timestamp); }\n");
            try self.write("    int dispose_w_key(const std::string& key) { return dispose(key_holder_(key)); }\n");
            try self.write("    int dispose_w_key_w_timestamp(const std::string& key, DDS_Time_t timestamp) { return dispose_w_timestamp(key_holder_(key), timestamp); }\n");
            try self.print("    DDS_ReturnCode_t get_key_value_w_key(std::string& key, DDS_InstanceHandle_t handle) {{ {s} s; const DDS_ReturnCode_t rc = get_key_value(s, handle); if (rc == DDS_RETCODE_OK) key = std::move(s.key); return rc; }}\n", .{cpp_qname});
            try self.write("    DDS_InstanceHandle_t lookup_instance_w_key(const std::string& key) { return lookup_instance(key_holder_(key)); }\n");
        }
        switch (kind) {
            .string => {},
            .keyed_string => {
                try self.write("    int write_string_w_key(const std::string& key, const std::string& str, DDS_InstanceHandle_t handle) { auto s = key_holder_(key); s.value = str; return handle_ok_(s, handle) ? write(s) : DDS_RETCODE_BAD_PARAMETER; }\n");
                try self.write("    int write_string_w_key_w_timestamp(const std::string& key, const std::string& str, DDS_InstanceHandle_t handle, DDS_Time_t timestamp) { auto s = key_holder_(key); s.value = str; return handle_ok_(s, handle) ? write_w_timestamp(s, timestamp) : DDS_RETCODE_BAD_PARAMETER; }\n");
            },
            .keyed_bytes => {
                try self.write("    int write_bytes_w_key(const std::string& key, const uint8_t *bytes, int32_t offset, int32_t length, DDS_InstanceHandle_t handle) { if (!byte_window_(bytes, offset, length)) return DDS_RETCODE_BAD_PARAMETER; auto s = key_holder_(key); set_bytes_(s, bytes, offset, length); return handle_ok_(s, handle) ? write(s) : DDS_RETCODE_BAD_PARAMETER; }\n");
                try self.write("    int write_bytes_w_key_w_timestamp(const std::string& key, const uint8_t *bytes, int32_t offset, int32_t length, DDS_InstanceHandle_t handle, DDS_Time_t timestamp) { if (!byte_window_(bytes, offset, length)) return DDS_RETCODE_BAD_PARAMETER; auto s = key_holder_(key); set_bytes_(s, bytes, offset, length); return handle_ok_(s, handle) ? write_w_timestamp(s, timestamp) : DDS_RETCODE_BAD_PARAMETER; }\n");
            },
            .bytes => {
                // Keyless: the one instance's handle, or none.
                try self.print("    int write_w_bytes(const uint8_t *bytes, int32_t offset, int32_t length, DDS_InstanceHandle_t handle) {{ if (!byte_window_(bytes, offset, length)) return DDS_RETCODE_BAD_PARAMETER; {s} s; set_bytes_(s, bytes, offset, length); return handle == DDS_HANDLE_NIL || lookup_instance(s) == handle ? write(s) : DDS_RETCODE_BAD_PARAMETER; }}\n", .{cpp_qname});
                try self.print("    int write_w_bytes_w_timestamp(const uint8_t *bytes, int32_t offset, int32_t length, DDS_InstanceHandle_t handle, DDS_Time_t timestamp) {{ if (!byte_window_(bytes, offset, length)) return DDS_RETCODE_BAD_PARAMETER; {s} s; set_bytes_(s, bytes, offset, length); return handle == DDS_HANDLE_NIL || lookup_instance(s) == handle ? write_w_timestamp(s, timestamp) : DDS_RETCODE_BAD_PARAMETER; }}\n", .{cpp_qname});
            },
        }
    }

    fn emitStructZzddsWrapperDecls(self: *Generator, s: *const ir.StructDecl, cpp_qname: []const u8) !void {
        const class_name = s.name;
        const api = self.req.options.export_macro;
        const ns = moduleNsOf(s.qualified_name, s.name);

        // open namespace if the struct lives inside an IDL module
        if (ns.len > 0) {
            var it = std.mem.splitSequence(u8, ns, "::");
            while (it.next()) |seg| try self.print("namespace {s} {{\n", .{seg});
            try self.write("\n");
        }

        try self.print("class {s}{s}{s}TypeSupport {{\n", .{ api, if (api.len == 0) "" else " ", class_name });
        try self.write("public:\n");
        // default type_name uses the IDL-scoped name (e.g. "ovidds::Frame")
        try self.print("    static int register_type(DDS_DomainParticipant participant, const char *type_name = \"{s}\");\n", .{s.qualified_name});
        try self.print("    static int register_type(const std::shared_ptr<::DDS::DomainParticipant>& participant, const char *type_name = \"{s}\");\n", .{s.qualified_name});
        try self.write("};\n\n");

        try self.print("class {s}{s}{s}DataWriter {{\n", .{ api, if (api.len == 0) "" else " ", class_name });
        try self.write("public:\n");
        // Each writes what its writer offers, fixed at the writer's creation.
        try self.print("    {s}DataWriter(DDS_DataWriter writer) : writer_(writer), xcdr_version_(offerOf(writerHandle())) {{}}\n", .{class_name});
        try self.print("    explicit {s}DataWriter(std::shared_ptr<::DDS::DataWriter> writer) : writer_object_(std::move(writer)), xcdr_version_(offerOf(writerHandle())) {{}}\n", .{class_name});
        try self.write("    /* The XCDR version it writes: ZIDL_XCDR2 if its writer offers XCDR2, else ZIDL_XCDR1. */\n");
        try self.write("    int xcdr_version() const noexcept { return xcdr_version_; }\n");
        try self.print("    DDS_InstanceHandle_t register_instance(const {s}& key);\n", .{cpp_qname});
        try self.print("    DDS_InstanceHandle_t register_instance_w_timestamp(const {s}& key, DDS_Time_t timestamp);\n", .{cpp_qname});
        try self.print("    int write(const {s}& value);\n", .{cpp_qname});
        try self.print("    int write_w_timestamp(const {s}& value, DDS_Time_t timestamp);\n", .{cpp_qname});
        try self.print("    int dispose(const {s}& key);\n", .{cpp_qname});
        try self.print("    int dispose_w_timestamp(const {s}& key, DDS_Time_t timestamp);\n", .{cpp_qname});
        try self.print("    int unregister_instance(const {s}& key);\n", .{cpp_qname});
        try self.print("    int unregister_instance_w_timestamp(const {s}& key, DDS_Time_t timestamp);\n", .{cpp_qname});
        try self.print("    DDS_ReturnCode_t get_key_value({s}& key_holder, DDS_InstanceHandle_t handle);\n", .{cpp_qname});
        try self.print("    DDS_InstanceHandle_t lookup_instance(const {s}& key);\n", .{cpp_qname});
        try self.print("    int write_w_handle(const {s}& value, DDS_InstanceHandle_t handle);\n", .{cpp_qname});
        try self.print("    int dispose_w_handle(const {s}& key, DDS_InstanceHandle_t handle);\n", .{cpp_qname});
        try self.print("    int unregister_instance_w_handle(const {s}& key, DDS_InstanceHandle_t handle);\n", .{cpp_qname});
        if (ir.builtinKind(s)) |kind| try self.emitBuiltinWriterOps(kind, cpp_qname);
        if (self.req.options.generate_views) {
            // A builder and the write loan it is serialized into: the
            // reservations point into the loan while it is active, which
            // publish_builder or cancel_builder ends, and destruction or
            // reset() cancels.
            try self.print("    class {s}{s}BuilderLoan {{\n", .{ api, if (api.len == 0) "" else " " });
            try self.write("    public:\n");
            try self.write("        BuilderLoan() = default;\n");
            try self.write("        BuilderLoan(const BuilderLoan&) = delete;\n");
            try self.write("        BuilderLoan& operator=(const BuilderLoan&) = delete;\n");
            try self.print("        BuilderLoan(BuilderLoan&& other) noexcept(std::is_nothrow_move_constructible<{s}Builder>::value) : writer_(other.writer_), writer_object_(other.writer_object_), builder_(std::move(other.builder_)), payload_(other.payload_), w_(other.w_), hash_(other.hash_), active_(other.active_) {{ other.active_ = false; }}\n", .{cpp_qname});
            try self.print("        BuilderLoan& operator=(BuilderLoan&& other) noexcept(std::is_nothrow_move_assignable<{s}Builder>::value) {{ if (this != &other) {{ reset(); writer_ = other.writer_; builder_ = std::move(other.builder_); writer_object_ = other.writer_object_; payload_ = other.payload_; w_ = other.w_; hash_ = other.hash_; active_ = other.active_; other.active_ = false; }} return *this; }}\n", .{cpp_qname});
            try self.write("        ~BuilderLoan() { reset(); }\n");
            try self.write("        /* The builder: fill its reservations while active(). */\n");
            try self.print("        {s}Builder& builder() {{ return builder_; }}\n", .{cpp_qname});
            try self.print("        const {s}Builder& builder() const {{ return builder_; }}\n", .{cpp_qname});
            try self.write("        bool active() const { return active_; }\n");
            try self.write("        /* Cancels an active loan: returns it unpublished. */\n");
            try self.write("        void reset() noexcept;\n");
            try self.write("    private:\n");
            try self.print("        friend class {s}DataWriter;\n", .{class_name});
            try self.write("        DDS_DataWriter writer_{};\n");
            try self.write("        std::weak_ptr<::DDS::DataWriter> writer_object_;\n");
            try self.print("        {s}Builder builder_{{}};\n", .{cpp_qname});
            try self.write("        DDS_OctetSeq payload_{};\n");
            try self.write("        ZidlCdrWriter w_{};\n");
            try self.write("        std::array<uint8_t, 16> hash_{};\n");
            try self.write("        bool active_ = false;\n");
            try self.write("    };\n");
            try self.write("    /* Takes a write loan of the builder's size and serializes the builder into\n");
            try self.write("       it, in out (reset first): fill its reservations through out.builder(),\n");
            try self.write("       then publish_builder. The key hash is taken from the builder now. A bound\n");
            try self.write("       exceeded is BAD_PARAMETER; on any failure out is inactive. */\n");
            try self.print("    DDS_ReturnCode_t loan_builder({s}Builder builder, BuilderLoan& out);\n", .{cpp_qname});
            try self.write("    /* Commits the reservations and publishes the sample (ALIVE). Ends the loan\n");
            try self.write("       whatever it returns; PRECONDITION_NOT_MET if this writer has no such loan. */\n");
            try self.write("    DDS_ReturnCode_t publish_builder(BuilderLoan& loan);\n");
            try self.write("    /* publish_builder, with the sample's source timestamp. */\n");
            try self.write("    DDS_ReturnCode_t publish_builder_w_timestamp(BuilderLoan& loan, DDS_Time_t timestamp);\n");
            try self.write("    /* Ends the loan unpublished. */\n");
            try self.write("    DDS_ReturnCode_t cancel_builder(BuilderLoan& loan);\n");
        }
        try self.write("private:\n");
        try self.write("    DDS_DataWriter writerHandle() const noexcept { return writer_object_ ? writer_object_->_zidl_handle_DDS_DataWriter() : writer_; }\n");
        try self.write("    /* 2 is XCDR2_DATA_REPRESENTATION. */\n");
        try self.write("    static int offerOf(DDS_DataWriter writer) noexcept { return DDS_DataWriter_get_data_representation(writer) == 2 ? ZIDL_XCDR2 : ZIDL_XCDR1; }\n");
        try self.write("    DDS_DataWriter writer_ = nullptr;\n");
        try self.write("    std::shared_ptr<::DDS::DataWriter> writer_object_;\n");
        try self.write("    int xcdr_version_;\n");
        try self.write("    std::unordered_map<DDS_InstanceHandle_t, std::array<uint8_t, 16>> instance_handles_;\n");
        try self.write("};\n\n");

        try self.print("class {s}{s}{s}DataReader {{\n", .{ api, if (api.len == 0) "" else " ", class_name });
        try self.write("public:\n");
        try self.print("    struct Sample {{ {s} value; DDS_SampleInfo info; }};\n", .{cpp_qname});
        try self.print("    class {s}{s}Loan {{\n", .{ api, if (api.len == 0) "" else " " });
        try self.write("    public:\n");
        try self.write("        Loan() = default;\n");
        // Loan owns the two raw sequences until reset or destruction.
        try self.print("        Loan({s}DataReader *reader, DDS_OctetSeqSeq loan_payloads, DDS_SampleInfoSeq loan_infos, Sample sample) : Loan(reader ? reader->readerHandle() : nullptr, sample, loan_payloads, loan_infos) {{}}\n", .{class_name});
        try self.write("        Loan(const Loan&) = delete;\n");
        try self.write("        Loan& operator=(const Loan&) = delete;\n");
        try self.write("        Loan(Loan&& other) noexcept(std::is_nothrow_move_constructible<Sample>::value) : reader_(other.reader_), loan_payloads_(other.loan_payloads_), loan_infos_(other.loan_infos_), sample_(std::move(other.sample_)), active_(other.active_) { other.active_ = false; }\n");
        try self.write("        Loan& operator=(Loan&& other) noexcept(std::is_nothrow_move_assignable<Sample>::value) { if (this != &other) { reset(); sample_ = std::move(other.sample_); reader_ = other.reader_; loan_payloads_ = other.loan_payloads_; loan_infos_ = other.loan_infos_; active_ = other.active_; other.active_ = false; } return *this; }\n");
        try self.write("        ~Loan() { reset(); }\n");
        try self.write("        const Sample& sample() const { return sample_; }\n");
        try self.write("        void reset();\n");
        try self.write("    private:\n");
        try self.print("        friend class {s}DataReader;\n", .{class_name});
        try self.write("        Loan(DDS_DataReader reader, const Sample& sample, DDS_OctetSeqSeq payloads, DDS_SampleInfoSeq infos) : reader_(reader), loan_payloads_(payloads), loan_infos_(infos), sample_(sample), active_(true) {}\n");
        try self.write("        DDS_DataReader reader_ = nullptr;\n");
        try self.write("        DDS_OctetSeqSeq loan_payloads_{};\n");
        try self.write("        DDS_SampleInfoSeq loan_infos_{};\n");
        try self.write("        Sample sample_{};\n");
        try self.write("        bool active_ = false;\n");
        try self.write("    };\n");
        try self.print("    explicit {s}DataReader(DDS_DataReader reader) : reader_(reader) {{}}\n", .{class_name});
        try self.print("    explicit {s}DataReader(std::shared_ptr<::DDS::DataReader> reader) : reader_object_(std::move(reader)) {{}}\n", .{class_name});
        try self.write("    DDS_ReturnCode_t take(Sample& out, uint8_t *buf, size_t buf_size, size_t *cdr_len_out);\n");
        try self.write("    DDS_ReturnCode_t read(Sample& out, uint8_t *buf, size_t buf_size, size_t *cdr_len_out);\n");
        try self.write("    DDS_ReturnCode_t take_next_instance(Sample& out, DDS_InstanceHandle_t prev, uint8_t *buf, size_t buf_size, size_t *cdr_len_out);\n");
        try self.write("    DDS_ReturnCode_t read_next_instance(Sample& out, DDS_InstanceHandle_t prev, uint8_t *buf, size_t buf_size, size_t *cdr_len_out);\n");
        try self.print("    DDS_ReturnCode_t get_key_value({s}& key_holder, DDS_InstanceHandle_t handle);\n", .{cpp_qname});
        try self.print("    DDS_InstanceHandle_t lookup_instance(const {s}& key);\n", .{cpp_qname});
        try self.print("    int take_n({s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is);\n", .{cpp_qname});
        try self.print("    int read_n({s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is);\n", .{cpp_qname});
        try self.print("    int take_instance(DDS_InstanceHandle_t instance_handle, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is);\n", .{cpp_qname});
        try self.print("    int read_instance(DDS_InstanceHandle_t instance_handle, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is);\n", .{cpp_qname});
        try self.print("    int take_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, {s} *values, DDS_SampleInfo *infos, int max);\n", .{cpp_qname});
        try self.print("    int read_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, {s} *values, DDS_SampleInfo *infos, int max);\n", .{cpp_qname});
        try self.print("    int take_next_instance_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, DDS_InstanceHandle_t prev, {s} *values, DDS_SampleInfo *infos, int max);\n", .{cpp_qname});
        try self.print("    int read_next_instance_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, DDS_InstanceHandle_t prev, {s} *values, DDS_SampleInfo *infos, int max);\n", .{cpp_qname});
        try self.write("    DDS_ReturnCode_t take_loaned(Loan& out);\n");
        if (self.req.options.generate_views) {
            // A sample taken on loan with a view of it: the view is valid
            // while the ViewLoan holds the loan, which reset() or destruction
            // returns. The view is held in a std::optional so that dropping
            // it only destroys it: a fresh view may allocate (an owned
            // member's @default string), and reset() runs in the destructor.
            try self.print("    class {s}{s}ViewLoan {{\n", .{ api, if (api.len == 0) "" else " " });
            try self.write("    public:\n");
            try self.write("        ViewLoan() = default;\n");
            try self.write("        ViewLoan(const ViewLoan&) = delete;\n");
            try self.write("        ViewLoan& operator=(const ViewLoan&) = delete;\n");
            try self.print("        ViewLoan(ViewLoan&& other) noexcept(std::is_nothrow_move_constructible<{s}View>::value) : reader_(other.reader_), loan_payloads_(other.loan_payloads_), loan_infos_(other.loan_infos_), view_(std::move(other.view_)), info_(other.info_), active_(other.active_) {{ other.active_ = false; other.view_.reset(); }}\n", .{cpp_qname});
            try self.print("        ViewLoan& operator=(ViewLoan&& other) noexcept(std::is_nothrow_move_constructible<{s}View>::value && std::is_nothrow_move_assignable<{s}View>::value) {{ if (this != &other) {{ reset(); reader_ = other.reader_; loan_payloads_ = other.loan_payloads_; loan_infos_ = other.loan_infos_; view_ = std::move(other.view_); info_ = other.info_; active_ = other.active_; other.active_ = false; other.view_.reset(); }} return *this; }}\n", .{ cpp_qname, cpp_qname });
            try self.write("        ~ViewLoan() { reset(); }\n");
            try self.write("        /* The view, while active(). */\n");
            try self.print("        const {s}View& view() const {{ return *view_; }}\n", .{cpp_qname});
            try self.write("        const DDS_SampleInfo& info() const { return info_; }\n");
            try self.write("        bool active() const { return active_; }\n");
            try self.write("        /* Drops the view and returns the loan; never allocates. */\n");
            try self.write("        void reset() noexcept;\n");
            try self.write("    private:\n");
            try self.print("        friend class {s}DataReader;\n", .{class_name});
            try self.write("        DDS_DataReader reader_ = nullptr;\n");
            try self.write("        DDS_OctetSeqSeq loan_payloads_{};\n");
            try self.write("        DDS_SampleInfoSeq loan_infos_{};\n");
            try self.print("        std::optional<{s}View> view_{{}};\n", .{cpp_qname});
            try self.write("        DDS_SampleInfo info_{};\n");
            try self.write("        bool active_ = false;\n");
            try self.write("    };\n");
            try self.write("    /* Takes one sample on loan into out (reset first) with a view of it. A\n");
            try self.write("       sample without valid data has an empty view (its key: get_key_value);\n");
            try self.write("       one whose view does not decode is returned failed. OUT_OF_RESOURCES\n");
            try self.write("       if an empty view cannot be allocated. */\n");
            try self.write("    DDS_ReturnCode_t take_view(ViewLoan& out);\n");
        }
        try self.write("private:\n");
        try self.write("    DDS_DataReader readerHandle() const noexcept { return reader_object_ ? reader_object_->_zidl_handle_DDS_DataReader() : reader_; }\n");
        try self.write("    DDS_DataReader reader_ = nullptr;\n");
        try self.write("    std::shared_ptr<::DDS::DataReader> reader_object_;\n");
        try self.write("};\n\n");

        // close namespace opened above
        if (ns.len > 0) {
            var segs: std.ArrayListUnmanaged([]const u8) = .empty;
            defer segs.deinit(self.alloc);
            var it2 = std.mem.splitSequence(u8, ns, "::");
            while (it2.next()) |seg| try segs.append(self.alloc, seg);
            var i = segs.items.len;
            while (i > 0) {
                i -= 1;
                try self.print("}} // namespace {s}\n", .{segs.items[i]});
            }
            try self.write("\n");
        }
    }

    fn emitGetFieldFromCdr(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, cpp_qname: []const u8) !void {
        try self.print("static bool {s}_zzdds_extract_field(const {s} &_v, const char *_field, size_t _field_len, zzdds_filter_value *_out, uint8_t *_scratch, size_t _scratch_len) {{\n", .{ c_name, cpp_qname });
        try self.writeI("(void)_v; (void)_field; (void)_field_len; (void)_out; (void)_scratch; (void)_scratch_len;\n");
        try self.writeI("bool _matched = false;\n");
        var first = true;
        try self.emitFilterBranches(s, &first);
        if (!first) try self.writeI("}\n");
        try self.writeI("return _matched;\n}\n\n");
        try batch.emit(self.alloc, &self.out, c_name, cpp_qname, ir.filterableMask(self.req, s));

        try self.print("bool {s}_get_field_from_cdr(const uint8_t *_payload, size_t _payload_len, const char *_field, size_t _field_len, zzdds_filter_value *_out, uint8_t *_scratch, size_t _scratch_len) {{\n", .{c_name});
        try self.writeI("bool _matched = false;\n");
        // zzdds calls this from C: no exception may escape it.
        try self.emitAllocationTry();
        try self.writeI("ZidlCdrReader _r_data;\n");
        try self.writeI("int _rc = zidl_cdr_reader_init(&_r_data, _payload, _payload_len);\n");
        try self.writeI("if (_rc) return false;\n");
        try self.writeI("ZidlCdrReader *_r = &_r_data;\n");
        if (ir.supportsSelection(s)) {
            try self.writeI("uint32_t _fi = 0;\n");
            try self.printI("const uint64_t _want = {s}_field_index(_field, _field_len, &_fi) ? (static_cast<uint64_t>(1) << _fi) : 0;\n", .{c_name});
        }
        try self.printI("{s} _v{{}};\n", .{cpp_qname});
        try self.printI("_rc = {s};\n", .{try self.sampleDecode(s, c_name, "_r", "_want", "&_v")});
        try self.writeI("if (_rc) return false;\n");
        try self.printI("_matched = {s}_zzdds_extract_field(_v, _field, _field_len, _out, _scratch, _scratch_len);\n", .{c_name});
        try self.emitRetcodeCatch("_matched = false;", "_matched = false;");
        try self.writeI("return _matched;\n");
        try self.write("}\n\n");
    }

    fn emitFilterBranches(self: *Generator, s: *const ir.StructDecl, first: *bool) !void {
        if (self.baseStruct(s)) |base| try self.emitFilterBranches(base, first);
        for (s.members) |m| {
            if (m.dimensions.len > 0) continue; // array member: not a simple filterable field
            const kind = ir.classifyFilterKind(m.resolved_type, &self.req.type_table);
            if (kind == .skip) continue;
            try self.printI("{s} (_field_len == sizeof(\"{s}\") - 1 && memcmp(_field, \"{s}\", _field_len) == 0) {{\n", .{ if (first.*) "if" else "} else if", m.name, m.name });
            first.* = false;
            self.indent_depth += 1;
            const access = if (m.annotations.is_optional) try std.fmt.allocPrint(self.alloc, "{s}.value()", .{m.name}) else try self.alloc.dupe(u8, m.name);
            defer self.alloc.free(access);
            if (m.annotations.is_optional) try self.printI("if (!_v.{s}.has_value()) return false;\n", .{m.name});
            switch (kind) {
                .skip => unreachable,
                .i64 => {
                    try self.writeI("_out->kind = ZZDDS_FILTER_KIND_I64;\n");
                    try self.printI("_out->i = static_cast<int64_t>(_v.{s});\n", .{access});
                    try self.writeI("_matched = true;\n");
                },
                .u64 => {
                    const resolved_u = m.resolved_type;
                    const is_char = resolved_u == .base and std.mem.eql(u8, resolved_u.base, "char");
                    try self.writeI("_out->kind = ZZDDS_FILTER_KIND_U64;\n");
                    if (is_char) {
                        try self.printI("_out->u = static_cast<uint64_t>(static_cast<unsigned char>(_v.{s}));\n", .{access});
                    } else {
                        try self.printI("_out->u = static_cast<uint64_t>(_v.{s});\n", .{access});
                    }
                    try self.writeI("_matched = true;\n");
                },
                .f32, .f64 => {
                    const value_kind = if (kind == .f32) "ZZDDS_FILTER_KIND_F32" else "ZZDDS_FILTER_KIND_F64";
                    try self.printI("_out->kind = {s};\n", .{value_kind});
                    try self.printI("_out->f = static_cast<double>(_v.{s});\n", .{access});
                    try self.writeI("_matched = true;\n");
                },
                .f128 => {
                    try self.writeI("_out->kind = ZZDDS_FILTER_KIND_F128;\n");
                    try self.printI("memcpy(_out->f128_bytes, _v.{s}.bytes, 16);\n", .{access});
                    try self.writeI("_matched = true;\n");
                },
                .string => if (m.resolved_type != .wstring) {
                    try self.printI("size_t _s_len = _v.{s}.size();\n", .{access});
                    try self.writeI("if (_s_len <= _scratch_len) {\n");
                    self.indent_depth += 1;
                    try self.printI("if (_s_len > 0) memcpy(_scratch, _v.{s}.data(), _s_len);\n", .{access});
                    try self.writeI("_out->kind = ZZDDS_FILTER_KIND_STRING;\n");
                    try self.writeI("_out->s_ptr = _scratch;\n");
                    try self.writeI("_out->s_len = _s_len;\n");
                    try self.writeI("_matched = true;\n");
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else {
                    try self.writeI("size_t _s_len = 0;\n");
                    try self.printI("if (zidl_cdr_wchar_to_utf8(_v.{s}.data(), _v.{s}.size(), _scratch, _scratch_len, &_s_len) == ZIDL_CDR_OK) {{\n", .{ access, access });
                    self.indent_depth += 1;
                    try self.writeI("_out->kind = ZZDDS_FILTER_KIND_STRING;\n");
                    try self.writeI("_out->s_ptr = _scratch;\n");
                    try self.writeI("_out->s_len = _s_len;\n");
                    try self.writeI("_matched = true;\n");
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                },
            }
            self.indent_depth -= 1;
        }
    }

    /// The @key members of `s` and its base types, move-assigned from
    /// `_tmp` into `key_holder`. Assignment, not a swap: `key_holder`'s
    /// containers keep their own allocator, which a swap with `_tmp`'s would
    /// not when they differ (`--cpp-pmr-containers`), and they free their
    /// old key values through it.
    fn emitAssignKeyMembers(self: *Generator, s: *const ir.StructDecl, c_name: []const u8) !void {
        if (self.baseStruct(s)) |base| try self.emitAssignKeyMembers(base, c_name);
        for (s.members) |m| {
            if (!m.annotations.is_key) continue;
            try self.printI("        {s}_assign_key_member(key_holder.{s}, _tmp.{s});\n", .{ c_name, m.name, m.name });
        }
    }

    /// `{T}_assign_key_member(dst, src)`: `dst = std::move(src)`, element by
    /// element for raw arrays, which cannot be assigned whole.
    fn emitAssignKeyMemberHelper(self: *Generator, c_name: []const u8) !void {
        try self.print("template <class T> static void {s}_assign_key_member(T& _dst, T& _src) {{ _dst = std::move(_src); }}\n", .{c_name});
        try self.print("template <class T, std::size_t N> static void {s}_assign_key_member(T (&_dst)[N], T (&_src)[N]) {{\n", .{c_name});
        try self.print("    for (std::size_t _i = 0; _i < N; ++_i) {s}_assign_key_member(_dst[_i], _src[_i]);\n", .{c_name});
        try self.write("}\n\n");
    }

    /// Releases a single-sample typed read's or take's loan. A sample that
    /// failed to decode (`_rc` nonzero) is named to
    /// DDS_DataReader_return_loan_raw_failed, whose reader drops or keeps it
    /// (zzdds's two-step take); otherwise DDS_DataReader_return_loan_raw.
    fn emitReturnLoanOne(self: *Generator, reader: []const u8, payloads: []const u8, hashes: []const u8, infos: []const u8) !void {
        try self.writeI("_guard.reader = nullptr;\n");
        try self.writeI("if (_rc) {\n");
        self.indent_depth += 1;
        try self.writeI("uint8_t _flag = 1;\n");
        try self.writeI("DDS_OctetSeq _failed = { 1, 1, &_flag, false };\n");
        try self.printI("DDS_DataReader_return_loan_raw_failed({s}, {s}, {s}, {s}, &_failed);\n", .{ reader, payloads, hashes, infos });
        self.indent_depth -= 1;
        try self.writeI("} else {\n");
        self.indent_depth += 1;
        try self.printI("DDS_DataReader_return_loan_raw({s}, {s}, {s}, {s});\n", .{ reader, payloads, hashes, infos });
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// Decode either key-only CDR or a complete sample into a temporary.
    /// Move only key members into the caller’s object.
    fn emitGetKeyValueBody(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, cpp_qname: []const u8, get_fn: []const u8, entity: []const u8) !void {
        if (!s.has_key) try self.writeI("(void)key_holder;\n");
        try self.writeI("uint8_t _stack[ZZDDS_KEY_VALUE_BUF_SIZE];\n");
        try self.writeI("uint8_t *_buf = _stack;\n");
        try self.writeI("size_t _cap = sizeof(_stack);\n");
        try self.writeI("size_t _len = 0;\n");
        try self.writeI("int _key_only = 0;\n");
        try self.printI("DDS_ReturnCode_t _rc = {s}({s}, handle, _buf, _cap, &_len, &_key_only);\n", .{ get_fn, entity });
        try self.writeI("while (_rc == DDS_RETCODE_PRECONDITION_NOT_MET) {\n");
        // zzdds reports a size larger than the buffer it refused; anything
        // else would loop for ever.
        try self.writeI("    if (_len <= _cap) { _rc = DDS_RETCODE_ERROR; break; }\n");
        try self.writeI("    if (_buf != _stack) zidl_cdr_free(_buf, _cap);\n");
        try self.writeI("    _cap = _len;\n");
        try self.writeI("    _buf = (uint8_t *)zidl_cdr_alloc(_cap);\n");
        try self.writeI("    if (!_buf) return DDS_RETCODE_OUT_OF_RESOURCES;\n");
        try self.printI("    _rc = {s}({s}, handle, _buf, _cap, &_len, &_key_only);\n", .{ get_fn, entity });
        try self.writeI("}\n");
        try self.writeI("if (_rc == DDS_RETCODE_OK) {\n");
        self.indent_depth += 1;
        try self.emitAllocationTry();
        try self.printI("{s} _tmp{{}};\n", .{cpp_qname});
        try self.writeI("ZidlCdrReader _r;\n");
        try self.printI("if (zidl_cdr_reader_init(&_r, _buf, _len) != 0 || (_key_only ? {s}_deserialize_key(&_r, &_tmp) : {s}) != 0) {{\n", .{ c_name, try self.keyDecode(s, c_name) });
        try self.writeI("    _rc = DDS_RETCODE_ERROR;\n");
        try self.writeI("} else {\n");
        self.indent_depth -= 1;
        try self.emitAssignKeyMembers(s, c_name);
        self.indent_depth += 1;
        try self.writeI("}\n");
        try self.emitRetcodeCatch("_rc = DDS_RETCODE_OUT_OF_RESOURCES;", "_rc = DDS_RETCODE_ERROR;");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("if (_buf != _stack) zidl_cdr_free(_buf, _cap);\n");
        try self.writeI("return _rc;\n");
    }

    /// Closes `emitAllocationTry` for code returning a DDS return code:
    /// `on_alloc` for an allocation failure, `on_other` for any other
    /// exception, which must not escape into zzdds's C frames.
    fn emitRetcodeCatch(self: *Generator, on_alloc: []const u8, on_other: []const u8) !void {
        self.indent_depth -= 1;
        try self.write("#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)\n");
        for ([_][]const u8{ "const std::bad_alloc&", "const std::length_error&", "..." }, [_][]const u8{ on_alloc, on_alloc, on_other }) |caught, action| {
            try self.printI("}} catch ({s}) {{\n", .{caught});
            self.indent_depth += 1;
            try self.printI("{s}\n", .{action});
            self.indent_depth -= 1;
        }
        try self.writeI("}\n");
        try self.write("#endif\n");
    }

    /// `loan_builder`, `publish_builder` and `cancel_builder`
    /// (zzdds's docs/design/loaned-builders.md): count the builder, loan
    /// exactly that, write it into the loan, and publish or return the loan.
    fn emitBuilderLoanOwnerCheck(self: *Generator) !void {
        try self.writeI("if (!loan.active_) return DDS_RETCODE_PRECONDITION_NOT_MET;\n");
        try self.writeI("if (!_writer) {\n");
        self.indent_depth += 1;
        try self.writeI("if (!writer_object_ || loan.writer_object_.lock() != writer_object_) return DDS_RETCODE_PRECONDITION_NOT_MET;\n");
        // The outstanding loan pins its original handle even after retirement.
        try self.writeI("loan.reset();\n");
        try self.writeI("return DDS_RETCODE_ALREADY_DELETED;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("if (loan.writer_ != _writer) return DDS_RETCODE_PRECONDITION_NOT_MET;\n");
    }

    fn emitBuilderWrappers(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, cpp_qname: []const u8) !void {
        const class_name = s.name;
        // The key hash from the builder's key members, streamed as
        // _compute_key_hash streams the struct's.
        try self.print("static int {s}_builder_key_hash(const {s}Builder& _b, uint8_t *_hash) {{\n", .{ class_name, cpp_qname });
        if (s.has_key) {
            try self.writeI("ZidlCdrKeyHash _h;\n");
            try self.writeI("zidl_cdr_key_hash_init(&_h);\n");
            try self.printI("int _rc = {s}Builder_serialize_key_holder(&_h.writer, &_b);\n", .{c_name});
            try self.printI("if (!_rc) zidl_cdr_key_hash_finish(&_h, {s}_KEY_HASH_FORCE_MD5 != 0, _hash);\n", .{c_name});
            try self.writeI("return _rc;\n");
        } else {
            try self.writeI("(void)_b;\n");
            try self.writeI("for (int _i = 0; _i < 16; ++_i) _hash[_i] = 0;\n");
            try self.writeI("return ZIDL_CDR_OK;\n");
        }
        try self.write("}\n\n");

        try self.print("static int {s}_builder_payload(ZidlCdrWriter *_w, {s}Builder *_b) {{\n", .{ class_name, cpp_qname });
        try self.printI("int _rc = zidl_cdr_write_encap_kind(_w, {s});\n", .{ir.encapKindC(s.annotations.extensibility)});
        try self.printI("if (!_rc) _rc = {s}_serialize_builder(_w, _b);\n", .{c_name});
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataWriter::loan_builder({s}Builder builder, BuilderLoan& out) {{\n", .{ class_name, cpp_qname });
        try self.writeI("out.reset();\n");
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("BuilderLoan _loan;\n");
        try self.writeI("_loan.builder_ = std::move(builder);\n");
        try self.printI("int _rc = {s}_builder_key_hash(_loan.builder_, _loan.hash_.data());\n", .{class_name});
        try self.writeI("ZidlCdrWriter _cw;\n");
        try self.writeI("zidl_cdr_writer_init_counting(&_cw, xcdr_version_);\n");
        try self.printI("if (!_rc) _rc = {s}_builder_payload(&_cw, &_loan.builder_);\n", .{class_name});
        // Nothing is loaned yet: a count or string over its bound, or an
        // invalid key, is the caller's to fix.
        try self.writeI("if (_rc) return _rc == ZIDL_CDR_INVALID ? (DDS_ReturnCode_t)DDS_RETCODE_BAD_PARAMETER : (DDS_ReturnCode_t)_rc;\n");
        try self.writeI("if ((uint64_t)_cw.len > UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n");
        try self.writeI("_rc = DDS_DataWriter_loan_raw(_writer, (uint32_t)_cw.len, &_loan.payload_);\n");
        try self.writeI("if (_rc) return _rc;\n");
        // From here _loan's destructor returns the loan on any failure.
        try self.writeI("_loan.writer_ = _writer;\n");
        try self.writeI("_loan.writer_object_ = writer_object_;\n");
        try self.writeI("_loan.active_ = true;\n");
        try self.writeI("zidl_cdr_writer_init_fixed(&_loan.w_, _loan.payload_._buffer, _loan.payload_._maximum, xcdr_version_);\n");
        try self.printI("_rc = {s}_builder_payload(&_loan.w_, &_loan.builder_);\n", .{class_name});
        // A builder changed between the passes is an error, not a torn write.
        try self.writeI("if (!_rc && _loan.w_.len != _cw.len) _rc = ZIDL_CDR_INVALID;\n");
        try self.writeI("if (_rc) return _rc;\n");
        try self.writeI("_loan.payload_._length = (uint32_t)_cw.len;\n");
        try self.writeI("out = std::move(_loan);\n");
        try self.writeI("return DDS_RETCODE_OK;\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataWriter::publish_builder(BuilderLoan& loan) {{\n", .{class_name});
        try self.writeI("return publish_builder_w_timestamp(loan, DDS_Time_t{ DDS_TIME_INVALID_SEC, DDS_TIME_INVALID_NSEC });\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataWriter::publish_builder_w_timestamp(BuilderLoan& loan, DDS_Time_t timestamp) {{\n", .{class_name});
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.emitBuilderLoanOwnerCheck();
        try self.writeI("loan.active_ = false;\n");
        try self.printI("int _rc = {s}_commit_builder(&loan.w_, &loan.builder_);\n", .{c_name});
        try self.writeI("if (_rc) {\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataWriter_return_loan_raw(_writer, &loan.payload_);\n");
        try self.writeI("return _rc;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("DDS_OctetSeq _c_hash = { 16, 16, loan.hash_.data(), false };\n");
        try self.writeI("return DDS_DataWriter_publish_loan_raw(_writer, &loan.payload_, &_c_hash, DDS_HANDLE_NIL, DDS_WriteKind_ALIVE_WRITE_KIND, &timestamp);\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataWriter::cancel_builder(BuilderLoan& loan) {{\n", .{class_name});
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.emitBuilderLoanOwnerCheck();
        try self.writeI("loan.active_ = false;\n");
        try self.writeI("return DDS_DataWriter_return_loan_raw(_writer, &loan.payload_);\n");
        try self.write("}\n\n");

        try self.print("void {s}DataWriter::BuilderLoan::reset() noexcept {{\n", .{class_name});
        try self.writeI("if (active_) {\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataWriter_return_loan_raw(writer_, &payload_);\n");
        try self.writeI("active_ = false;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.write("}\n\n");
    }

    fn emitStructZzddsWrappers(self: *Generator, s: *const ir.StructDecl, c_name: []const u8, cpp_qname: []const u8) !void {
        try self.emitGetFieldFromCdr(s, c_name, cpp_qname);

        const class_name = s.name;
        const ns = moduleNsOf(s.qualified_name, s.name);

        // open namespace so TypeSupport/DataWriter/DataReader live in the IDL module scope
        if (ns.len > 0) {
            var it = std.mem.splitSequence(u8, ns, "::");
            while (it.next()) |seg| try self.print("namespace {s} {{\n", .{seg});
            try self.write("\n");
        }

        // A whole payload, header included, for counting then writing.
        try self.print("struct {s}_Payload {{ const {s} *value; bool key_only; }};\n", .{ class_name, cpp_qname });
        try self.print("static int {s}_payload(ZidlCdrWriter *_w, const void *_ctx) {{\n", .{class_name});
        try self.printI("const {s}_Payload *_p = static_cast<const {s}_Payload *>(_ctx);\n", .{ class_name, class_name });
        try self.printI("int _rc = zidl_cdr_write_encap_kind(_w, {s});\n", .{ir.encapKindC(s.annotations.extensibility)});
        try self.printI("if (!_rc) _rc = _p->key_only ? {s}_serialize_key(_w, _p->value) : {s}_serialize(_w, _p->value);\n", .{ c_name, c_name });
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");
        // Owned with zidl-cdr's allocator: zidl_cdr_free(*out, *out_len).
        try self.print("static int {s}_key_cdr(const {s}& key, int xcdr_version, uint8_t **out, size_t *out_len) {{\n", .{ class_name, cpp_qname });
        try self.printI("const {s}_Payload _p{{ &key, true }};\n", .{class_name});
        try self.printI("return zidl_cdr_serialize_alloc(xcdr_version, ZIDL_CDR_LE, {s}_payload, &_p, out, out_len);\n", .{class_name});
        try self.write("}\n\n");
        try self.emitAssignKeyMemberHelper(c_name);
        try self.print("static DDS_ReturnCode_t {s}_project_key_from_cdr(void *ctx, const uint8_t *sample, size_t sample_len, uint8_t *out, size_t out_size, size_t *out_len) {{\n", .{class_name});
        try self.writeI("(void)ctx;\n");
        try self.writeI("DDS_ReturnCode_t _rc = DDS_RETCODE_ERROR;\n");
        // zzdds calls this from C: no exception may escape it.
        try self.emitAllocationTry();
        if (s.has_key) {
            try self.printI("{s} _tmp{{}};\n", .{cpp_qname});
            try self.writeI("ZidlCdrReader _r;\n");
            try self.printI("if (zidl_cdr_reader_init(&_r, sample, sample_len) == 0 && {s} == 0) {{\n", .{try self.keyDecode(s, c_name)});
            // Counted, then written straight into `out` when it fits.
            try self.writeI("    const int _version = _r.xcdr_version == ZIDL_XCDR2 ? ZIDL_XCDR2 : ZIDL_XCDR1;\n");
            try self.printI("    const {s}_Payload _p{{ &_tmp, true }};\n", .{class_name});
        } else {
            try self.writeI("ZidlCdrReader _r;\n");
            try self.writeI("if (zidl_cdr_reader_init(&_r, sample, sample_len) == 0) {\n");
            // Counted, then written straight into `out` when it fits.
            try self.writeI("    const int _version = _r.xcdr_version == ZIDL_XCDR2 ? ZIDL_XCDR2 : ZIDL_XCDR1;\n");
            try self.printI("    const {s}_Payload _p{{ nullptr, true }};\n", .{class_name});
        }
        try self.writeI("    ZidlCdrWriter _w;\n");
        try self.writeI("    zidl_cdr_writer_init_counting(&_w, _version);\n");
        try self.printI("    if ({s}_payload(&_w, &_p) == 0) {{\n", .{class_name});
        try self.writeI("        const size_t _len = _w.len;\n");
        try self.writeI("        *out_len = _len;\n");
        try self.writeI("        if (_len > out_size) {\n");
        try self.writeI("            _rc = DDS_RETCODE_PRECONDITION_NOT_MET;\n");
        try self.writeI("        } else {\n");
        try self.writeI("            zidl_cdr_writer_init_fixed(&_w, out, _len, _version);\n");
        try self.printI("            if ({s}_payload(&_w, &_p) == 0 && _w.len == _len) _rc = DDS_RETCODE_OK;\n", .{class_name});
        try self.writeI("        }\n");
        try self.writeI("    }\n");
        try self.writeI("}\n");
        try self.emitRetcodeCatch("_rc = DDS_RETCODE_ERROR;", "_rc = DDS_RETCODE_ERROR;");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("int {s}TypeSupport::register_type(DDS_DomainParticipant participant, const char *type_name) {{\n", .{class_name});
        // fallback type_name uses IDL-scoped name (e.g. "ovidds::Frame")
        try self.printI("const char *_name = type_name ? type_name : \"{s}\";\n", .{s.qualified_name});
        if (ir.filterableMask(self.req, s) != 0)
            try self.printI("int _rc = zzdds_register_type_support_checked_batch(participant, _name, {0s}_process_sample_from_cdr, {1d}, {0s}_get_field_from_cdr, {0s}_get_fields_from_cdr);\n", .{ c_name, @intFromBool(s.has_key) })
        else
            try self.printI("int _rc = zzdds_register_type_support_checked(participant, _name, {0s}_process_sample_from_cdr, {1d}, {0s}_get_field_from_cdr);\n", .{ c_name, @intFromBool(s.has_key) });
        // See c.zig: without a projection, instances keep their first sample.
        try self.printI("if (_rc == 0) (void)zzdds_set_key_projection(participant, _name, {s}_project_key_from_cdr, nullptr, nullptr);\n", .{class_name});
        // zidl's C++ codec gives the struct `_xtypes::type_information` and
        // `_xtypes::type_objects` exactly when the request sets `has_type_metadata`.
        if (s.has_type_metadata)
            try self.printI("if (_rc == 0) (void)zzdds_register_type_metadata(participant, _name, {0s}::_xtypes::type_information, sizeof {0s}::_xtypes::type_information, {0s}::_xtypes::type_objects, sizeof {0s}::_xtypes::type_objects);\n", .{cpp_qname});
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("int {s}TypeSupport::register_type(const std::shared_ptr<::DDS::DomainParticipant>& participant, const char *type_name) {{\n", .{class_name});
        try self.writeI("if (!participant) return DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("const auto handle = participant->_zidl_handle_DDS_DomainParticipant();\n");
        try self.writeI("if (!handle) return DDS_RETCODE_ALREADY_DELETED;\n");
        try self.writeI("return register_type(handle, type_name);\n");
        try self.write("}\n\n");

        // Every write is counted, then serialized straight into a write loan
        // of exactly that size, which the writer's history keeps as the
        // sample's payload: no other buffer, and no copy. The timestamp is
        // the sample's source timestamp; DDS_TIME_INVALID is now.
        try self.print("static int {s}_write_loaned(DDS_DataWriter writer, int xcdr_version, DDS_WriteKind kind, const {s}& value, bool key_only, const uint8_t *hash, DDS_InstanceHandle_t handle, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.printI("const {s}_Payload _p{{ &value, key_only }};\n", .{class_name});
        try self.writeI("ZidlCdrWriter _cw;\n");
        try self.writeI("zidl_cdr_writer_init_counting(&_cw, xcdr_version);\n");
        try self.printI("int _rc = {s}_payload(&_cw, &_p);\n", .{class_name});
        try self.writeI("if (_rc) return _rc;\n");
        try self.writeI("if ((uint64_t)_cw.len > UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n");
        try self.writeI("DDS_OctetSeq _c_payload = {};\n");
        try self.writeI("_rc = DDS_DataWriter_loan_raw(writer, (uint32_t)_cw.len, &_c_payload);\n");
        try self.writeI("if (_rc) return _rc;\n");
        try self.writeI("ZidlCdrWriter _w;\n");
        try self.writeI("zidl_cdr_writer_init_fixed(&_w, _c_payload._buffer, _c_payload._maximum, xcdr_version);\n");
        try self.printI("_rc = {s}_payload(&_w, &_p);\n", .{class_name});
        // A sample changed between the passes is an error, not a torn write.
        try self.writeI("if (!_rc && _w.len != _cw.len) _rc = ZIDL_CDR_INVALID;\n");
        try self.writeI("if (_rc) {\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataWriter_return_loan_raw(writer, &_c_payload);\n");
        try self.writeI("return _rc;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("DDS_OctetSeq _c_hash = { 16, 16, const_cast<uint8_t*>(hash), false };\n");
        try self.writeI("return DDS_DataWriter_publish_loan_raw(writer, &_c_payload, &_c_hash, handle, kind, &timestamp);\n");
        try self.write("}\n\n");

        try self.print("static int {s}_write_kind_w_timestamp(DDS_DataWriter writer, int xcdr_version, DDS_WriteKind kind, const {s}& value, bool key_only, DDS_InstanceHandle_t handle, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.writeI("uint8_t _hash[16];\n");
        try self.printI("int _rc = {s}_compute_key_hash(&value, _hash);\n", .{c_name});
        try self.writeI("if (_rc) return _rc;\n");
        try self.printI("return {s}_write_loaned(writer, xcdr_version, kind, value, key_only, _hash, handle, timestamp);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("static int {s}_write_kind(DDS_DataWriter writer, int xcdr_version, DDS_WriteKind kind, const {s}& value, bool key_only, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.printI("return {s}_write_kind_w_timestamp(writer, xcdr_version, kind, value, key_only, handle, DDS_Time_t{{ DDS_TIME_INVALID_SEC, DDS_TIME_INVALID_NSEC }});\n", .{class_name});
        try self.write("}\n\n");

        try self.print("DDS_InstanceHandle_t {s}DataWriter::register_instance(const {s}& key) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return DDS_HANDLE_NIL;\n");
        try self.writeI("uint8_t _hash[16];\n");
        try self.printI("if ({s}_compute_key_hash(&key, _hash)) return DDS_HANDLE_NIL;\n", .{c_name});
        // The key-only CDR is the instance's key for get_key_value; if it
        // cannot be encoded, the instance is registered without one.
        try self.writeI("uint8_t *_buf = nullptr;\n");
        try self.writeI("size_t _len = 0;\n");
        try self.writeI("DDS_InstanceHandle_t _ih;\n");
        try self.printI("if ({s}_key_cdr(key, xcdr_version_, &_buf, &_len) == 0) {{\n", .{class_name});
        try self.writeI("    _ih = zzdds_register_instance_raw(_writer, _hash, _buf, _len);\n");
        try self.writeI("    zidl_cdr_free(_buf, _len);\n");
        try self.writeI("} else {\n");
        try self.writeI("    _ih = zzdds_register_instance_raw(_writer, _hash, nullptr, 0);\n");
        try self.writeI("}\n");
        try self.writeI("if (_ih != DDS_HANDLE_NIL) {\n");
        try self.writeI("    std::array<uint8_t, 16> _arr;\n");
        try self.writeI("    std::memcpy(_arr.data(), _hash, 16);\n");
        try self.writeI("    instance_handles_[_ih] = _arr;\n");
        try self.writeI("}\n");
        try self.writeI("return _ih;\n");
        try self.write("}\n\n");

        // Unlike write/dispose/unregister_w_timestamp below (which thread
        // `timestamp` through to DDS_DataWriter_publish_loan_raw), zzdds's own
        // instance registration (zzdds_register_instance_raw) takes no source
        // timestamp -- `timestamp` is accepted here only for spec-shape
        // compliance and is genuinely unused; delegates straight to
        // register_instance() so the instance_handles_ bookkeeping stays in
        // one place.
        try self.print("DDS_InstanceHandle_t {s}DataWriter::register_instance_w_timestamp(const {s}& key, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.writeI("(void)timestamp;\n");
        try self.writeI("return register_instance(key);\n");
        try self.write("}\n\n");

        // write_kind_w_hash: the write_w_handle/dispose_w_handle/
        // unregister_instance_w_handle path, whose key hash the instance
        // handle's cache entry already holds.
        try self.print("static int {s}_write_kind_w_hash(DDS_DataWriter writer, int xcdr_version, DDS_WriteKind kind, const {s}& value, bool key_only, const uint8_t *hash, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.printI("return {s}_write_loaned(writer, xcdr_version, kind, value, key_only, hash, handle, DDS_Time_t{{ DDS_TIME_INVALID_SEC, DDS_TIME_INVALID_NSEC }});\n", .{class_name});
        try self.write("}\n\n");

        try self.print("int {s}DataWriter::write(const {s}& value) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind(_writer, xcdr_version_, DDS_WriteKind_ALIVE_WRITE_KIND, value, false, DDS_HANDLE_NIL);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::write_w_timestamp(const {s}& value, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind_w_timestamp(_writer, xcdr_version_, DDS_WriteKind_ALIVE_WRITE_KIND, value, false, DDS_HANDLE_NIL, timestamp);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::dispose(const {s}& key) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind(_writer, xcdr_version_, DDS_WriteKind_DISPOSE_WRITE_KIND, key, true, DDS_HANDLE_NIL);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::dispose_w_timestamp(const {s}& key, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind_w_timestamp(_writer, xcdr_version_, DDS_WriteKind_DISPOSE_WRITE_KIND, key, true, DDS_HANDLE_NIL, timestamp);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::unregister_instance(const {s}& key) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind(_writer, xcdr_version_, DDS_WriteKind_UNREGISTER_WRITE_KIND, key, true, DDS_HANDLE_NIL);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::unregister_instance_w_timestamp(const {s}& key, DDS_Time_t timestamp) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind_w_timestamp(_writer, xcdr_version_, DDS_WriteKind_UNREGISTER_WRITE_KIND, key, true, DDS_HANDLE_NIL, timestamp);\n", .{class_name});
        try self.write("}\n\n");
        // DDS 1.4 §2.2.2.4.2.9: fills only the key fields of key_holder.
        try self.print("DDS_ReturnCode_t {s}DataWriter::get_key_value({s}& key_holder, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.emitGetKeyValueBody(s, c_name, cpp_qname, "zzdds_get_key_value_writer", "_writer");
        try self.write("}\n\n");
        try self.print("DDS_InstanceHandle_t {s}DataWriter::lookup_instance(const {s}& key) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return DDS_HANDLE_NIL;\n");
        try self.writeI("uint8_t _hash[16];\n");
        try self.printI("if ({s}_compute_key_hash(&key, _hash)) return DDS_HANDLE_NIL;\n", .{c_name});
        try self.writeI("DDS_InstanceHandle_t _ih = zzdds_lookup_instance_writer(_writer, _hash);\n");
        try self.writeI("if (_ih != DDS_HANDLE_NIL) {\n");
        try self.writeI("    std::array<uint8_t, 16> _arr;\n");
        try self.writeI("    std::memcpy(_arr.data(), _hash, 16);\n");
        try self.writeI("    instance_handles_[_ih] = _arr;\n");
        try self.writeI("}\n");
        try self.writeI("return _ih;\n");
        try self.write("}\n\n");

        try self.print("int {s}DataWriter::write_w_handle(const {s}& value, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("auto it = instance_handles_.find(handle);\n");
        try self.writeI("if (it == instance_handles_.end()) return DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind_w_hash(_writer, xcdr_version_, DDS_WriteKind_ALIVE_WRITE_KIND, value, false, it->second.data(), handle);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::dispose_w_handle(const {s}& key, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("auto it = instance_handles_.find(handle);\n");
        try self.writeI("if (it == instance_handles_.end()) return DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("return {s}_write_kind_w_hash(_writer, xcdr_version_, DDS_WriteKind_DISPOSE_WRITE_KIND, key, true, it->second.data(), handle);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataWriter::unregister_instance_w_handle(const {s}& key, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _writer = writerHandle();\n");
        try self.writeI("if (!_writer) return writer_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("auto it = instance_handles_.find(handle);\n");
        try self.writeI("if (it == instance_handles_.end()) return DDS_RETCODE_BAD_PARAMETER;\n");
        try self.printI("int _rc = {s}_write_kind_w_hash(_writer, xcdr_version_, DDS_WriteKind_UNREGISTER_WRITE_KIND, key, true, it->second.data(), handle);\n", .{class_name});
        try self.writeI("if (!_rc) instance_handles_.erase(it);\n");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        // Single-sample take/read/take_next_instance/read_next_instance below:
        // `buf`/`buf_size` are no longer used (the new raw ops always allocate
        // their own storage, copy mode or loan mode) -- kept as unused params
        // so this is a signature-compatible drop-in for existing callers, same
        // as the C backend's equivalent rewrite. Each op is called in loan
        // mode (_maximum = 0) and decodes from the reader's own buffers: a
        // sample that does not decode is named to return_loan_raw_failed,
        // whose reader drops or keeps it (zzdds's two-step take), and one
        // that does is released by return_loan_raw.
        //
        // {class}_LoanGuard returns a typed read's or take's loan on any
        // early exit, such as an exception from decoding, as all decoded:
        // the loan is never left outstanding. Released normally, its
        // `reader` is cleared first. It also frees a batch's failure flags.
        try self.print("struct {s}_LoanGuard {{\n", .{class_name});
        try self.writeI("DDS_DataReader reader;\n");
        try self.writeI("DDS_OctetSeqSeq *payloads;\n");
        try self.writeI("DDS_OctetSeq *hashes;\n");
        try self.writeI("DDS_SampleInfoSeq *infos;\n");
        try self.writeI("uint8_t *failed = nullptr;\n");
        try self.writeI("uint32_t len = 0;\n");
        try self.print("    ~{s}_LoanGuard() {{\n", .{class_name});
        self.indent_depth += 1;
        try self.writeI("if (reader) DDS_DataReader_return_loan_raw(reader, payloads, hashes, infos);\n");
        try self.writeI("if (failed) zidl_cdr_free(failed, len);\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.write("};\n\n");

        try self.print("DDS_ReturnCode_t {s}DataReader::take(Sample& out, uint8_t *buf, size_t buf_size, size_t *cdr_len_out) {{\n", .{class_name});
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("(void)buf; (void)buf_size;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_take_raw(_reader, &_c_payloads, &_c_hashes, &_c_infos, DDS_HANDLE_NIL, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
        try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
        try self.writeI("if (_c_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
        try self.print("{s}_LoanGuard _guard{{_reader, &_c_payloads, &_c_hashes, &_c_infos}};\n", .{class_name});
        try self.writeI("if (cdr_len_out) *cdr_len_out = _c_payloads._buffer[0]._length;\n");
        try self.writeI("out.info = _c_infos._buffer[0];\n");
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = out.info.valid_data || _c_payloads._buffer[0]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _c_payloads._buffer[0]._buffer, _c_payloads._buffer[0]._length) : 0;\n");
        try self.printI("if (!_rc && _decode) _rc = out.info.valid_data ? {s}_deserialize(&_r, &out.value) : {s}_deserialize_key(&_r, &out.value);\n", .{ c_name, c_name });
        try self.emitReturnLoanOne("_reader", "&_c_payloads", "&_c_hashes", "&_c_infos");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataReader::read(Sample& out, uint8_t *buf, size_t buf_size, size_t *cdr_len_out) {{\n", .{class_name});
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("(void)buf; (void)buf_size;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_read_raw(_reader, &_c_payloads, &_c_hashes, &_c_infos, DDS_HANDLE_NIL, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
        try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
        try self.writeI("if (_c_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
        try self.print("{s}_LoanGuard _guard{{_reader, &_c_payloads, &_c_hashes, &_c_infos}};\n", .{class_name});
        try self.writeI("if (cdr_len_out) *cdr_len_out = _c_payloads._buffer[0]._length;\n");
        try self.writeI("out.info = _c_infos._buffer[0];\n");
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = out.info.valid_data || _c_payloads._buffer[0]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _c_payloads._buffer[0]._buffer, _c_payloads._buffer[0]._length) : 0;\n");
        try self.printI("if (!_rc && _decode) _rc = out.info.valid_data ? {s}_deserialize(&_r, &out.value) : {s}_deserialize_key(&_r, &out.value);\n", .{ c_name, c_name });
        try self.emitReturnLoanOne("_reader", "&_c_payloads", "&_c_hashes", "&_c_infos");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataReader::take_next_instance(Sample& out, DDS_InstanceHandle_t prev, uint8_t *buf, size_t buf_size, size_t *cdr_len_out) {{\n", .{class_name});
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("(void)buf; (void)buf_size;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_take_next_instance_raw(_reader, &_c_payloads, &_c_hashes, &_c_infos, prev, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
        try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
        try self.writeI("if (_c_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
        try self.print("{s}_LoanGuard _guard{{_reader, &_c_payloads, &_c_hashes, &_c_infos}};\n", .{class_name});
        try self.writeI("if (cdr_len_out) *cdr_len_out = _c_payloads._buffer[0]._length;\n");
        try self.writeI("out.info = _c_infos._buffer[0];\n");
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = out.info.valid_data || _c_payloads._buffer[0]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _c_payloads._buffer[0]._buffer, _c_payloads._buffer[0]._length) : 0;\n");
        try self.printI("if (!_rc && _decode) _rc = out.info.valid_data ? {s}_deserialize(&_r, &out.value) : {s}_deserialize_key(&_r, &out.value);\n", .{ c_name, c_name });
        try self.emitReturnLoanOne("_reader", "&_c_payloads", "&_c_hashes", "&_c_infos");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.print("DDS_ReturnCode_t {s}DataReader::read_next_instance(Sample& out, DDS_InstanceHandle_t prev, uint8_t *buf, size_t buf_size, size_t *cdr_len_out) {{\n", .{class_name});
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("(void)buf; (void)buf_size;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_read_next_instance_raw(_reader, &_c_payloads, &_c_hashes, &_c_infos, prev, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
        try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
        try self.writeI("if (_c_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
        try self.print("{s}_LoanGuard _guard{{_reader, &_c_payloads, &_c_hashes, &_c_infos}};\n", .{class_name});
        try self.writeI("if (cdr_len_out) *cdr_len_out = _c_payloads._buffer[0]._length;\n");
        try self.writeI("out.info = _c_infos._buffer[0];\n");
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = out.info.valid_data || _c_payloads._buffer[0]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _c_payloads._buffer[0]._buffer, _c_payloads._buffer[0]._length) : 0;\n");
        try self.printI("if (!_rc && _decode) _rc = out.info.valid_data ? {s}_deserialize(&_r, &out.value) : {s}_deserialize_key(&_r, &out.value);\n", .{ c_name, c_name });
        try self.emitReturnLoanOne("_reader", "&_c_payloads", "&_c_hashes", "&_c_infos");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        // §2.2.2.5.3.29, as the DataWriter's.
        try self.print("DDS_ReturnCode_t {s}DataReader::get_key_value({s}& key_holder, DDS_InstanceHandle_t handle) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.emitGetKeyValueBody(s, c_name, cpp_qname, "zzdds_get_key_value_reader", "_reader");
        try self.write("}\n\n");

        try self.print("DDS_InstanceHandle_t {s}DataReader::lookup_instance(const {s}& key) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return DDS_HANDLE_NIL;\n");
        try self.writeI("uint8_t _hash[16];\n");
        try self.printI("if ({s}_compute_key_hash(&key, _hash)) return DDS_HANDLE_NIL;\n", .{c_name});
        try self.writeI("return zzdds_lookup_instance_reader(_reader, _hash);\n");
        try self.write("}\n\n");

        // Decodes a loan-mode take_raw/read_raw-family batch result
        // (_payloads/_infos, already populated by the caller's own raw-op
        // call) into values/infos, then releases the batch -- the shared
        // tail of every batch reader op below (take_n/read_n,
        // take_instance/read_instance, take_w_condition/read_w_condition,
        // take_next_instance_w_condition/read_next_instance_w_condition),
        // which otherwise only differ in which raw op produces the batch.
        // The samples that decode are returned, in order; those that do not
        // are named to DDS_DataReader_return_loan_raw_failed, whose reader
        // drops or keeps them (zzdds's two-step take). -1 when none decoded.
        // `values[_n] = {}` on a decode error relies on values' own
        // assignment operator to release any partially-decoded state.
        try self.print("static int {s}_reader_decode_batch(DDS_DataReader reader, DDS_OctetSeqSeq *_payloads, DDS_OctetSeq *_hashes, DDS_SampleInfoSeq *_infos, {s} *values, DDS_SampleInfo *infos) {{\n", .{ class_name, cpp_qname });
        try self.writeI("const uint32_t _len = _payloads->_length;\n");
        try self.print("{s}_LoanGuard _guard{{reader, _payloads, _hashes, _infos}};\n", .{class_name});
        try self.writeI("int _n = 0;\n");
        try self.writeI("for (uint32_t _i = 0; _i < _len; _i++) {\n");
        self.indent_depth += 1;
        try self.writeI("const DDS_SampleInfo &_info = _infos->_buffer[_i];\n");
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = _info.valid_data || _payloads->_buffer[_i]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _payloads->_buffer[_i]._buffer, _payloads->_buffer[_i]._length) : 0;\n");
        // An element with nothing to decode gets its default value, as in
        // the C backend's batch decode.
        try self.writeI("if (!_decode) values[_n] = {};\n");
        try self.writeI("if (!_rc && _decode) _rc = _info.valid_data ?\n");
        self.indent_depth += 1;
        try self.printI("{s}_deserialize(&_r, &values[_n]) :\n", .{c_name});
        try self.printI("{s}_deserialize_key(&_r, &values[_n]);\n", .{c_name});
        self.indent_depth -= 1;
        try self.writeI("if (_rc) {\n");
        self.indent_depth += 1;
        try self.writeI("values[_n] = {};\n");
        // Out of memory for the flags, the failures go unnamed: the reader
        // then treats them as decoded and releases them.
        try self.writeI("if (!_guard.failed) { _guard.failed = (uint8_t *)zidl_cdr_alloc(_len); if (_guard.failed) { memset(_guard.failed, 0, _len); _guard.len = _len; } }\n");
        try self.writeI("if (_guard.failed) _guard.failed[_i] = 1;\n");
        try self.writeI("continue;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("infos[_n] = _info;\n");
        try self.writeI("_n++;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("_guard.reader = nullptr;\n");
        try self.writeI("if (_guard.failed) {\n");
        self.indent_depth += 1;
        try self.writeI("DDS_OctetSeq _f = { _len, _len, _guard.failed, false };\n");
        try self.writeI("DDS_DataReader_return_loan_raw_failed(reader, _payloads, _hashes, _infos, &_f);\n");
        self.indent_depth -= 1;
        try self.writeI("} else {\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataReader_return_loan_raw(reader, _payloads, _hashes, _infos);\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("return (_n == 0 && _len != 0) ? -1 : _n;\n");
        try self.write("}\n\n");

        try self.print("static int {s}_reader_n_impl(DDS_DataReader reader, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is, bool destructive) {{\n", .{ class_name, cpp_qname });
        try self.writeI("if (!reader) return -1;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _rc0 = destructive ?\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataReader_take_raw(reader, &_c_payloads, &_c_hashes, &_c_infos, DDS_HANDLE_NIL, nullptr, ss, vs, is, max) :\n");
        try self.writeI("DDS_DataReader_read_raw(reader, &_c_payloads, &_c_hashes, &_c_infos, DDS_HANDLE_NIL, nullptr, ss, vs, is, max);\n");
        self.indent_depth -= 1;
        try self.writeI("if (_rc0 != DDS_RETCODE_OK) return -1;\n");
        try self.printI("return {s}_reader_decode_batch(reader, &_c_payloads, &_c_hashes, &_c_infos, values, infos);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("int {s}DataReader::take_n({s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_n_impl(readerHandle(), values, infos, max, ss, vs, is, true);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataReader::read_n({s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_n_impl(readerHandle(), values, infos, max, ss, vs, is, false);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("static int {s}_reader_n_instance_impl(DDS_DataReader reader, DDS_InstanceHandle_t instance_handle, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is, bool destructive) {{\n", .{ class_name, cpp_qname });
        try self.writeI("if (!reader) return -1;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _rc0 = destructive ?\n");
        self.indent_depth += 1;
        try self.writeI("DDS_DataReader_take_raw(reader, &_c_payloads, &_c_hashes, &_c_infos, instance_handle, nullptr, ss, vs, is, max) :\n");
        try self.writeI("DDS_DataReader_read_raw(reader, &_c_payloads, &_c_hashes, &_c_infos, instance_handle, nullptr, ss, vs, is, max);\n");
        self.indent_depth -= 1;
        try self.writeI("if (_rc0 != DDS_RETCODE_OK) return -1;\n");
        try self.printI("return {s}_reader_decode_batch(reader, &_c_payloads, &_c_hashes, &_c_infos, values, infos);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("int {s}DataReader::take_instance(DDS_InstanceHandle_t instance_handle, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_n_instance_impl(readerHandle(), instance_handle, values, infos, max, ss, vs, is, true);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataReader::read_instance(DDS_InstanceHandle_t instance_handle, {s} *values, DDS_SampleInfo *infos, int max, uint32_t ss, uint32_t vs, uint32_t is) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_n_instance_impl(readerHandle(), instance_handle, values, infos, max, ss, vs, is, false);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("static int {s}_reader_w_condition_impl(DDS_DataReader reader, std::shared_ptr<::DDS::ReadCondition> condition, {s} *values, DDS_SampleInfo *infos, int max, bool destructive) {{\n", .{ class_name, cpp_qname });
        // Reuse the entity bridge's complete ReadCondition/QueryCondition
        // adaptation. Never rewrap the condition or bypass its identity cache.
        try self.writeI("auto _entity = ::DDS::DataReaderImpl::_getOrCreate(reader);\n");
        try self.writeI("if (!_entity) return -1;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _rc0 = destructive ?\n");
        self.indent_depth += 1;
        try self.writeI("_entity->take_raw(_c_payloads, _c_hashes, _c_infos, DDS_HANDLE_NIL, condition, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, max) :\n");
        try self.writeI("_entity->read_raw(_c_payloads, _c_hashes, _c_infos, DDS_HANDLE_NIL, condition, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, max);\n");
        self.indent_depth -= 1;
        try self.writeI("if (_rc0 != DDS_RETCODE_OK) return -1;\n");
        try self.printI("return {s}_reader_decode_batch(reader, &_c_payloads, &_c_hashes, &_c_infos, values, infos);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("int {s}DataReader::take_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, {s} *values, DDS_SampleInfo *infos, int max) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_w_condition_impl(readerHandle(), condition, values, infos, max, true);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataReader::read_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, {s} *values, DDS_SampleInfo *infos, int max) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_w_condition_impl(readerHandle(), condition, values, infos, max, false);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("static int {s}_reader_next_instance_w_condition_impl(DDS_DataReader reader, std::shared_ptr<::DDS::ReadCondition> condition, DDS_InstanceHandle_t prev, {s} *values, DDS_SampleInfo *infos, int max, bool destructive) {{\n", .{ class_name, cpp_qname });
        // Reuse the entity bridge's complete ReadCondition/QueryCondition
        // adaptation. Never rewrap the condition or bypass its identity cache.
        try self.writeI("auto _entity = ::DDS::DataReaderImpl::_getOrCreate(reader);\n");
        try self.writeI("if (!_entity) return -1;\n");
        try self.writeI("DDS_OctetSeqSeq _c_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("DDS_SampleInfoSeq _c_infos = {};\n");
        try self.writeI("DDS_ReturnCode_t _rc0 = destructive ?\n");
        self.indent_depth += 1;
        try self.writeI("_entity->take_next_instance_raw(_c_payloads, _c_hashes, _c_infos, prev, condition, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, max) :\n");
        try self.writeI("_entity->read_next_instance_raw(_c_payloads, _c_hashes, _c_infos, prev, condition, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, max);\n");
        self.indent_depth -= 1;
        try self.writeI("if (_rc0 != DDS_RETCODE_OK) return -1;\n");
        try self.printI("return {s}_reader_decode_batch(reader, &_c_payloads, &_c_hashes, &_c_infos, values, infos);\n", .{class_name});
        try self.write("}\n\n");

        try self.print("int {s}DataReader::take_next_instance_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, DDS_InstanceHandle_t prev, {s} *values, DDS_SampleInfo *infos, int max) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_next_instance_w_condition_impl(readerHandle(), condition, prev, values, infos, max, true);\n", .{class_name});
        try self.write("}\n\n");
        try self.print("int {s}DataReader::read_next_instance_w_condition(std::shared_ptr<::DDS::ReadCondition> condition, DDS_InstanceHandle_t prev, {s} *values, DDS_SampleInfo *infos, int max) {{\n", .{ class_name, cpp_qname });
        try self.writeI("return ");
        try self.print("{s}_reader_next_instance_w_condition_impl(readerHandle(), condition, prev, values, infos, max, false);\n", .{class_name});
        try self.write("}\n\n");

        // take_loaned/return_loan's signature deliberately changed -- see the
        // matching class-decl comment above. loan_payloads_/loan_infos_ start
        // zero-initialized (Loan's member declarations), matching every other
        // caller-owned inout sequence's convention in this API.
        try self.print("DDS_ReturnCode_t {s}DataReader::take_loaned(Loan& out) {{\n", .{class_name});
        try self.writeI("const auto _reader = readerHandle();\n");
        try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
        try self.writeI("DDS_OctetSeqSeq _loan_payloads = { 0, 0, NULL, false };\n");
        try self.writeI("DDS_SampleInfoSeq _loan_infos = {};\n");
        try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
        try self.writeI("Sample _sample{};\n");
        try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_take_raw(_reader, &_loan_payloads, &_c_hashes, &_loan_infos, DDS_HANDLE_NIL, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
        // key_hashes is always a plain copy, independent of _loan_payloads'
        // loan lifetime (see take_raw's own doc comment) -- released right
        // away here rather than held for the Loan's lifetime. return_loan_raw
        // is still the only correct way to release it (a generic free can't
        // recover this reader's own allocator); passing zeroed payloads/infos
        // locals limits this call to releasing only _c_hashes, leaving
        // _loan_payloads/_loan_infos untouched.
        try self.writeI("{ DDS_OctetSeqSeq _c_empty_payloads = {}; DDS_SampleInfoSeq _c_empty_infos = {}; DDS_DataReader_return_loan_raw(_reader, &_c_empty_payloads, &_c_hashes, &_c_empty_infos); }\n");
        try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
        try self.writeI("if (_loan_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
        try self.writeI("_sample.info = _loan_infos._buffer[0];\n");
        try self.writeI("DDS_OctetSeq _c_no_hashes = {};\n");
        try self.print("{s}_LoanGuard _guard{{_reader, &_loan_payloads, &_c_no_hashes, &_loan_infos}};\n", .{class_name});
        try self.writeI("ZidlCdrReader _r;\n");
        // Without valid data, only a key hash may come, with no serialized key
        // (DDSI-RTPS 2.5 §9.6.4.3): such a sample decodes nothing.
        try self.writeI("const bool _decode = _sample.info.valid_data || _loan_payloads._buffer[0]._length != 0;\n");
        try self.writeI("int _rc = _decode ? zidl_cdr_reader_init(&_r, _loan_payloads._buffer[0]._buffer, _loan_payloads._buffer[0]._length) : 0;\n");
        try self.printI("if (!_rc && _decode) _rc = _sample.info.valid_data ? {s}_deserialize(&_r, &_sample.value) : {s}_deserialize_key(&_r, &_sample.value);\n", .{ c_name, c_name });
        try self.writeI("if (_rc) { _guard.reader = nullptr; uint8_t _flag = 1; DDS_OctetSeq _failed = { 1, 1, &_flag, false }; DDS_DataReader_return_loan_raw_failed(_reader, &_loan_payloads, &_c_no_hashes, &_loan_infos, &_failed); return _rc; }\n");
        // The native loan pins this handle. The guard owns it until the
        // sample has been copied successfully into the returned loan.
        try self.writeI("Loan _loan(_reader, _sample, _loan_payloads, _loan_infos);\n");
        try self.writeI("_guard.reader = nullptr;\n");
        try self.writeI("out = std::move(_loan);\n");
        try self.writeI("return DDS_RETCODE_OK;\n");
        try self.write("}\n\n");

        try self.print("void {s}DataReader::Loan::reset() {{\n", .{class_name});
        try self.writeI("if (active_ && reader_) {\n");
        self.indent_depth += 1;
        // See take_loaned's matching comment -- key_hashes was already
        // released there, so this always passes an empty one.
        try self.writeI("DDS_OctetSeq _c_no_hashes = {};\n");
        try self.writeI("DDS_DataReader_return_loan_raw(reader_, &loan_payloads_, &_c_no_hashes, &loan_infos_);\n");
        try self.writeI("active_ = false;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.write("}\n\n");

        if (self.req.options.generate_views) {
            try self.print("DDS_ReturnCode_t {s}DataReader::take_view(ViewLoan& out) {{\n", .{class_name});
            try self.writeI("out.reset();\n");
            try self.writeI("const auto _reader = readerHandle();\n");
            try self.writeI("if (!_reader) return reader_object_ ? DDS_RETCODE_ALREADY_DELETED : DDS_RETCODE_BAD_PARAMETER;\n");
            try self.writeI("DDS_OctetSeqSeq _loan_payloads = { 0, 0, NULL, false };\n");
            try self.writeI("DDS_SampleInfoSeq _loan_infos = {};\n");
            try self.writeI("DDS_OctetSeq _c_hashes = {};\n");
            try self.writeI("DDS_ReturnCode_t _n = DDS_DataReader_take_raw(_reader, &_loan_payloads, &_c_hashes, &_loan_infos, DDS_HANDLE_NIL, nullptr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE, 1);\n");
            // As take_loaned: the key hashes are a copy, released at once.
            try self.writeI("{ DDS_OctetSeqSeq _c_empty_payloads = {}; DDS_SampleInfoSeq _c_empty_infos = {}; DDS_DataReader_return_loan_raw(_reader, &_c_empty_payloads, &_c_hashes, &_c_empty_infos); }\n");
            try self.writeI("if (_n != DDS_RETCODE_OK) return _n;\n");
            try self.writeI("if (_loan_payloads._length == 0) return DDS_RETCODE_NO_DATA;\n");
            try self.writeI("ViewLoan _loan;\n");
            try self.writeI("_loan.reader_ = _reader;\n");
            try self.writeI("_loan.loan_payloads_ = _loan_payloads;\n");
            try self.writeI("_loan.loan_infos_ = _loan_infos;\n");
            try self.writeI("_loan.info_ = _loan_infos._buffer[0];\n");
            try self.writeI("_loan.active_ = true;\n");
            // Its destructor returns the loan if creating the view throws.
            try self.write("#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)\n");
            try self.writeI("try { _loan.view_.emplace(); } catch (const std::bad_alloc&) { return DDS_RETCODE_OUT_OF_RESOURCES; } catch (const std::length_error&) { return DDS_RETCODE_OUT_OF_RESOURCES; }\n");
            try self.write("#else\n");
            try self.writeI("_loan.view_.emplace();\n");
            try self.write("#endif\n");
            try self.writeI("if (_loan.info_.valid_data) {\n");
            self.indent_depth += 1;
            try self.writeI("ZidlCdrReader _r;\n");
            try self.writeI("int _rc = zidl_cdr_reader_init(&_r, _loan_payloads._buffer[0]._buffer, _loan_payloads._buffer[0]._length);\n");
            try self.printI("if (!_rc) _rc = {s}_deserialize_view(&_r, &*_loan.view_);\n", .{c_name});
            try self.writeI("if (_rc) {\n");
            self.indent_depth += 1;
            try self.writeI("_loan.active_ = false;\n");
            try self.writeI("uint8_t _flag = 1;\n");
            try self.writeI("DDS_OctetSeq _failed = { 1, 1, &_flag, false };\n");
            try self.writeI("DDS_OctetSeq _c_no_hashes = {};\n");
            try self.writeI("DDS_DataReader_return_loan_raw_failed(_reader, &_loan_payloads, &_c_no_hashes, &_loan_infos, &_failed);\n");
            try self.writeI("return _rc;\n");
            self.indent_depth -= 1;
            try self.writeI("}\n");
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.writeI("out = std::move(_loan);\n");
            try self.writeI("return DDS_RETCODE_OK;\n");
            try self.write("}\n\n");

            try self.print("void {s}DataReader::ViewLoan::reset() noexcept {{\n", .{class_name});
            try self.writeI("view_.reset();\n");
            try self.writeI("if (active_ && reader_) {\n");
            self.indent_depth += 1;
            try self.writeI("DDS_OctetSeq _c_no_hashes = {};\n");
            try self.writeI("DDS_DataReader_return_loan_raw(reader_, &loan_payloads_, &_c_no_hashes, &loan_infos_);\n");
            try self.writeI("active_ = false;\n");
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.write("}\n\n");

            try self.emitBuilderWrappers(s, c_name, cpp_qname);
        }

        // close namespace opened above
        if (ns.len > 0) {
            var segs: std.ArrayListUnmanaged([]const u8) = .empty;
            defer segs.deinit(self.alloc);
            var it2 = std.mem.splitSequence(u8, ns, "::");
            while (it2.next()) |seg| try segs.append(self.alloc, seg);
            var i = segs.items.len;
            while (i > 0) {
                i -= 1;
                try self.print("}} // namespace {s}\n", .{segs.items[i]});
            }
            try self.write("\n");
        }
    }
};

test "cpp emitter gives the Annex E types their writer operations" {
    var parsed = try ir.parseRequest(std.testing.allocator, ir.annexETestRequest("cpp", "builtin_types.hpp"));
    defer parsed.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var files: std.ArrayListUnmanaged(ir.GeneratedFile) = .empty;
    try generate(arena.allocator(), &parsed.request, &files);
    var hpp: []const u8 = "";
    for (files.items) |f| if (std.mem.endsWith(u8, f.path, "_zzdds.hpp")) {
        hpp = f.content;
    };
    try ir.expectAnnexEWriters(try ir.annexESections(hpp, .{ "class StringDataWriter ", "class KeyedStringDataWriter ", "class BytesDataWriter ", "class KeyedBytesDataWriter " }));
}

test "C++ companions preserve module scope, inherited keys, filters and view helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture =
        \\{"protocol_version":1,"zidl_version":"0.5.6","language":"cpp","input_stem":"demo","input_path":"demo.idl",
        \\ "options":{"generate_views":true,"header_guard_prefix":"MY_","type_prefix":"P_","export_macro":"API"},
        \\ "plugin_options":{},"core_files":["demo.hpp"],"spec":{"items":[
        \\ {"kind":"struct","name":"Child","qualified_name":"A::B::Child","base":"A::Base","has_key":true,
        \\  "annotations":{"is_topic":true},"members":[
        \\  {"name":"ch","type":{"kind":"base","name":"char"}},
        \\  {"name":"count","type":{"kind":"base","name":"uint64"},"annotations":{"is_optional":true}},
        \\  {"name":"a","type":{"kind":"base","name":"float"}},
        \\  {"name":"b","type":{"kind":"base","name":"double"}},
        \\  {"name":"big","type":{"kind":"base","name":"long_double"}},
        \\  {"name":"label","type":{"kind":"string"}},
        \\  {"name":"wide","type":{"kind":"wstring"}},
        \\  {"name":"array","type":{"kind":"base","name":"int32"},"dimensions":[3]}]},
        \\ {"kind":"struct","name":"Plain","qualified_name":"Plain","has_key":false,"has_type_metadata":true,"annotations":{"is_topic":true},"members":[]},
        \\ {"kind":"struct","name":"App","qualified_name":"App","has_key":false,"annotations":{"is_topic":true,"extensibility":"appendable"},"members":[]}],
        \\ "type_table":{"A::Base":{"kind":"struct","name":"Base","qualified_name":"A::Base","has_key":true,
        \\ "members":[{"name":"id","type":{"kind":"base","name":"int32"},"annotations":{"is_key":true}}]}}}}
    ;
    var parsed = try ir.parseRequest(alloc, fixture);
    defer parsed.deinit();
    const req = &parsed.request;
    var files: std.ArrayListUnmanaged(ir.GeneratedFile) = .empty;
    try generate(alloc, req, &files);
    try std.testing.expectEqual(2, files.items.len);
    try std.testing.expectEqualStrings("demo_zzdds.hpp", files.items[0].path);
    try std.testing.expectEqualStrings("demo_zzdds.cpp", files.items[1].path);
    for ([_][]const u8{ "#ifndef MY_DEMO_ZZDDS_HPP", "namespace A {\nnamespace B {", "class API ChildDataWriter", "class API BuilderLoan", "class API Loan", "class API ViewLoan", "P_A_B_Child_get_field_from_cdr", "take_view", "~ViewLoan() { reset(); }", "loan_builder", "cancel_builder", "publish_builder" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, files.items[0].content, needle) != null);
    const src = files.items[1].content;
    for ([_][]const u8{ "_v.id", "key_holder.id", "_v.count.has_value()", "static_cast<unsigned char>(_v.ch)", "ZZDDS_FILTER_KIND_F32", "ZZDDS_FILTER_KIND_F64", "_v.big.bytes", "_v.label.data()", "zidl_cdr_wchar_to_utf8", "zidl_cdr_reserve_dheader_maybe", "zidl_cdr_patch_dheader_checked", "zidl_cdr_read_mutable_dheader", "P_A_B_Child_field_index(_field, _field_len, &_fi)", "P_A_B_Child_deserialize_selected(_r, _want, &_v)", "P_A_B_Child_deserialize_selected(&_r, P_A_B_Child_KEY_FIELD_MASK, &_tmp)", "P_A_B_Child_KEY_HASH_FORCE_MD5 != 0", "_matched = false;" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, src, needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "_v.array") == null);
    // Only Plain sets has_type_metadata.
    try std.testing.expect(std.mem.indexOf(u8, src, "if (_rc == 0) (void)zzdds_set_key_projection(participant, _name, Plain_project_key_from_cdr, nullptr, nullptr);\n    if (_rc == 0) (void)zzdds_register_type_metadata(participant, _name, ::Plain::_xtypes::type_information, sizeof ::Plain::_xtypes::type_information, ::Plain::_xtypes::type_objects, sizeof ::Plain::_xtypes::type_objects);\n    return _rc;") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, src, "zzdds_register_type_metadata"));

    files.clearRetainingCapacity();
    req.options = .{ .pragma_once = true, .split_files = true, .cpp_namespace = "app" };
    try generate(alloc, req, &files);
    try std.testing.expect(std.mem.indexOf(u8, files.items[0].content, "#include \"demo_all.hpp\"") != null);
    try std.testing.expect(std.mem.startsWith(u8, files.items[0].content, "#pragma once"));
    try std.testing.expect(std.mem.indexOf(u8, files.items[0].content, "::app::A::B::Child") != null);
    try std.testing.expect(std.mem.indexOf(u8, files.items[1].content, "sizeof ::app::Plain::_xtypes::type_objects);") != null);
    try std.testing.expect(std.mem.indexOf(u8, files.items[0].content, "take_view") == null);
    files.clearRetainingCapacity();
    req.options.no_typesupport = true;
    try generate(alloc, req, &files);
    try std.testing.expectEqual(0, files.items.len);
    req.options.no_typesupport = false;
    req.items = &.{};
    try generate(alloc, req, &files);
    try std.testing.expectEqual(0, files.items.len);
}

test "C++ companions decode whole mutable samples and frame keyless mutable keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fixture =
        \\{"protocol_version":1,"zidl_version":"0.6.4","language":"cpp","input_stem":"mut","input_path":"mut.idl",
        \\ "options":{},"plugin_options":{},"core_files":["mut.hpp"],"spec":{"items":[
        \\ {"kind":"struct","name":"MutKeyed","qualified_name":"MutKeyed","has_key":true,
        \\  "annotations":{"extensibility":"mutable","is_topic":true},"members":[
        \\  {"name":"id","type":{"kind":"base","name":"int32"},"annotations":{"is_key":true}},
        \\  {"name":"label","type":{"kind":"string"}}]},
        \\ {"kind":"struct","name":"MutKeyless","qualified_name":"MutKeyless","has_key":false,
        \\  "annotations":{"extensibility":"mutable","is_topic":true},"members":[
        \\  {"name":"v","type":{"kind":"base","name":"int32"}}]}],
        \\ "type_table":{}}}
    ;
    var parsed = try ir.parseRequest(alloc, fixture);
    defer parsed.deinit();
    var files: std.ArrayListUnmanaged(ir.GeneratedFile) = .empty;
    try generate(alloc, &parsed.request, &files);
    const src = files.items[1].content;
    for ([_][]const u8{ "_deserialize_selected", "_field_index", "_KEY_FIELD_MASK" }) |absent|
        try std.testing.expect(std.mem.indexOf(u8, src, absent) == null);
    for ([_][]const u8{
        "_rc = MutKeyed_deserialize(_r, &_v);",
        "zidl_cdr_reader_init(&_r, sample, sample_len) == 0 && MutKeyed_deserialize(&_r, &_tmp) == 0",
        "_key_only ? MutKeyed_deserialize_key(&_r, &_tmp) : MutKeyed_deserialize(&_r, &_tmp)",
        "int _rc = zidl_cdr_begin_mutable_write(_w, &_frame);",
        "_rc = zidl_cdr_end_mutable_write(_w, _frame);",
        "return zidl_cdr_skip_mutable(_r);",
    }) |needle| try std.testing.expect(std.mem.indexOf(u8, src, needle) != null);
}
