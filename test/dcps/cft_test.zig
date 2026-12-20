//! Phase 32 ContentFilteredTopic tests: filter expression parser and evaluator.
//!
//! Tests are organized in three layers:
//!   1. Parser — verify the AST structure produced for various expressions.
//!   2. Evaluator — verify correct boolean results with mock FieldAccessors.
//!   3. Integration — CFT DataReader lifecycle and end-to-end sample filtering.

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const filter = zzdds.dcps.filter;
const FilterValue = filter.FilterValue;
const FieldAccessor = filter.FieldAccessor;
const AstNode = filter.AstNode;
const ContentFilteredTopicImpl = zzdds.dcps.ContentFilteredTopicImpl;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DataWriterImpl = zzdds.dcps.DataWriterImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const nil = zzdds.dcps;
const noop_security = zzdds.noop_security.noop_security_plugins;
const RtpsTimestamp = zzdds.util.time.RtpsTimestamp;
const history_mod = zzdds.rtps.history;
const TakenSample = zzdds.dcps.TakenSample;

const testing = std.testing;

// CDR encap header (little-endian) + one byte payload.
const NIL_KEY: [16]u8 = std.mem.zeroes([16]u8);
const NIL_IH: history_mod.InstanceHandle = history_mod.INSTANCE_HANDLE_NIL;

// ── Parser tests ──────────────────────────────────────────────────────────────

test "parse: empty expression returns null" {
    const alloc = testing.allocator;
    const result = try filter.parse(alloc, "");
    try testing.expectEqual(@as(?*AstNode, null), result);
}

test "parse: whitespace-only expression returns null" {
    const alloc = testing.allocator;
    const result = try filter.parse(alloc, "   ");
    try testing.expectEqual(@as(?*AstNode, null), result);
}

test "parse: simple equality produces compare node" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = 5")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .compare);
    try testing.expect(ast.compare.left == .field);
    try testing.expectEqualStrings("x", ast.compare.left.field);
    try testing.expectEqual(filter.RelOp.eq, ast.compare.op);
    try testing.expect(ast.compare.right == .literal);
    try testing.expectEqual(@as(i64, 5), ast.compare.right.literal.int);
}

test "parse: dotted field name" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "outer.inner = 1")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .compare);
    try testing.expectEqualStrings("outer.inner", ast.compare.left.field);
}

test "parse: BETWEEN expression" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x BETWEEN 1 AND 10")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .between);
    try testing.expectEqualStrings("x", ast.between.field);
    try testing.expect(!ast.between.negated);
    try testing.expectEqual(@as(i64, 1), ast.between.lo.literal.int);
    try testing.expectEqual(@as(i64, 10), ast.between.hi.literal.int);
}

test "parse: NOT BETWEEN expression" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x NOT BETWEEN 1 AND 10")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .between);
    try testing.expect(ast.between.negated);
}

test "parse: AND/OR precedence (AND binds tighter)" {
    const alloc = testing.allocator;
    // "a = 1 OR b = 2 AND c = 3" should be "a=1 OR (b=2 AND c=3)"
    const ast = (try filter.parse(alloc, "a = 1 OR b = 2 AND c = 3")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .logical_or);
    try testing.expect(ast.logical_or[0].* == .compare); // a = 1
    try testing.expect(ast.logical_or[1].* == .logical_and); // b=2 AND c=3
}

test "parse: NOT negation" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "NOT x = 5")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .logical_not);
    try testing.expect(ast.logical_not.* == .compare);
}

test "parse: parenthesized expression" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "(a = 1 OR b = 2) AND c = 3")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .logical_and);
    try testing.expect(ast.logical_and[0].* == .logical_or);
    try testing.expect(ast.logical_and[1].* == .compare);
}

test "parse: parameter operand %0" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.compare.right == .param);
    try testing.expectEqual(@as(u8, 0), ast.compare.right.param);
}

test "parse: string literal" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "name = 'hello'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.compare.right == .literal);
    try testing.expectEqualStrings("hello", ast.compare.right.literal.string);
}

test "parse: LIKE operator" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "name LIKE 'foo%'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    try testing.expect(ast.* == .compare);
    try testing.expectEqual(filter.RelOp.like, ast.compare.op);
}

test "parse: invalid expression returns error" {
    const alloc = testing.allocator;
    try testing.expectError(error.ParseError, filter.parse(alloc, "x ="));
}

test "parse: an error after a complete operand frees what was already built" {
    // testing.allocator reports any leaked AST nodes.
    try testing.expectError(error.ParseError, filter.parse(testing.allocator, "value = 1 AND"));
    try testing.expectError(error.ParseError, filter.parse(testing.allocator, "value = 1 OR value = 2 AND"));
    try testing.expectError(error.ParseError, filter.parse(testing.allocator, "NOT NOT value = 1 OR"));
}

test "parse: trailing garbage returns error" {
    const alloc = testing.allocator;
    try testing.expectError(error.ParseError, filter.parse(alloc, "x = 5 garbage"));
}

// ── Evaluator tests ───────────────────────────────────────────────────────────

// Mock accessor: maps field names to FilterValues from a comptime-known table.
const FieldEntry = struct { name: []const u8, value: FilterValue };

fn makeAccessor(fields: []const FieldEntry) FieldAccessor {
    return .{
        .ctx = @ptrCast(@constCast(fields.ptr)),
        .get = struct {
            fn get(ctx: *anyopaque, name: []const u8) ?FilterValue {
                // Recover slice from the pointer — length is embedded via a different mechanism.
                // Use a simpler approach: a fixed-size table wrapper.
                _ = ctx;
                _ = name;
                return null;
            }
        }.get,
    };
}

// A simpler accessor approach using a static helper struct.
const MockAccessor = struct {
    fields: []const FieldEntry,

    fn accessor(self: *const MockAccessor) FieldAccessor {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .get = &get,
        };
    }

    fn get(ctx: *anyopaque, name: []const u8) ?FilterValue {
        const self: *const MockAccessor = @ptrCast(@alignCast(ctx));
        for (self.fields) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }
};

test "eval: integer equality match" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = 42")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 42 } }};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(filter.eval(ast, mock.accessor(), &.{}));
}

test "eval: integer equality no-match" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = 42")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 99 } }};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(!filter.eval(ast, mock.accessor(), &.{}));
}

test "eval: BETWEEN inclusive bounds" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x BETWEEN 1 AND 10")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_in = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 5 } }};
    const mock_in = MockAccessor{ .fields = &fields_in };
    try testing.expect(filter.eval(ast, mock_in.accessor(), &.{}));
    // Boundary values
    const fields_lo = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 1 } }};
    const mock_lo = MockAccessor{ .fields = &fields_lo };
    try testing.expect(filter.eval(ast, mock_lo.accessor(), &.{}));
    const fields_hi = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 10 } }};
    const mock_hi = MockAccessor{ .fields = &fields_hi };
    try testing.expect(filter.eval(ast, mock_hi.accessor(), &.{}));
    // Out of range
    const fields_out = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 11 } }};
    const mock_out = MockAccessor{ .fields = &fields_out };
    try testing.expect(!filter.eval(ast, mock_out.accessor(), &.{}));
}

test "eval: NOT BETWEEN" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x NOT BETWEEN 1 AND 10")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_in = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 5 } }};
    const mock_in = MockAccessor{ .fields = &fields_in };
    try testing.expect(!filter.eval(ast, mock_in.accessor(), &.{}));
    const fields_out = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 11 } }};
    const mock_out = MockAccessor{ .fields = &fields_out };
    try testing.expect(filter.eval(ast, mock_out.accessor(), &.{}));
}

test "eval: AND requires both conditions" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x > 0 AND y < 10")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_both = [_]FieldEntry{
        .{ .name = "x", .value = .{ .int = 5 } },
        .{ .name = "y", .value = .{ .int = 3 } },
    };
    const mock_both = MockAccessor{ .fields = &fields_both };
    try testing.expect(filter.eval(ast, mock_both.accessor(), &.{}));
    const fields_one = [_]FieldEntry{
        .{ .name = "x", .value = .{ .int = 5 } },
        .{ .name = "y", .value = .{ .int = 15 } }, // fails
    };
    const mock_one = MockAccessor{ .fields = &fields_one };
    try testing.expect(!filter.eval(ast, mock_one.accessor(), &.{}));
}

test "eval: OR requires at least one condition" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = 1 OR x = 2")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields1 = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 1 } }};
    const mock1 = MockAccessor{ .fields = &fields1 };
    try testing.expect(filter.eval(ast, mock1.accessor(), &.{}));
    const fields2 = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 2 } }};
    const mock2 = MockAccessor{ .fields = &fields2 };
    try testing.expect(filter.eval(ast, mock2.accessor(), &.{}));
    const fields3 = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 3 } }};
    const mock3 = MockAccessor{ .fields = &fields3 };
    try testing.expect(!filter.eval(ast, mock3.accessor(), &.{}));
}

test "eval: NOT negates condition" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "NOT x = 5")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_match = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 5 } }};
    const mock_match = MockAccessor{ .fields = &fields_match };
    try testing.expect(!filter.eval(ast, mock_match.accessor(), &.{}));
    const fields_no = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 99 } }};
    const mock_no = MockAccessor{ .fields = &fields_no };
    try testing.expect(filter.eval(ast, mock_no.accessor(), &.{}));
}

test "eval: parameter substitution" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields = [_]FieldEntry{.{ .name = "x", .value = .{ .int = 7 } }};
    const mock = MockAccessor{ .fields = &fields };
    // param "7" should be parsed as numeric and compared to int 7
    try testing.expect(filter.eval(ast, mock.accessor(), &.{"7"}));
    try testing.expect(!filter.eval(ast, mock.accessor(), &.{"99"}));
}

test "eval: float32 field coerces decimal parameter to field precision" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "value = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields = [_]FieldEntry{.{ .name = "value", .value = .{ .float32 = 3.14159 } }};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(filter.eval(ast, mock.accessor(), &.{"3.14159"}));
    try testing.expect(!filter.eval(ast, mock.accessor(), &.{"3.14"}));
}

test "eval: float32 field matches inline decimal literal at field precision" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "value = 3.14159")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields = [_]FieldEntry{.{ .name = "value", .value = .{ .float32 = 3.14159 } }};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(filter.eval(ast, mock.accessor(), &.{}));
}

test "eval: exact i64 comparison above 2^53" {
    const alloc = testing.allocator;
    const ast_lit = (try filter.parse(alloc, "big = 9007199254740993")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_lit);
    const ast_param = (try filter.parse(alloc, "big = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_param);

    const exact = [_]FieldEntry{.{ .name = "big", .value = .{ .int = 9007199254740993 } }};
    const off_by_one = [_]FieldEntry{.{ .name = "big", .value = .{ .int = 9007199254740992 } }};
    try testing.expect(filter.eval(ast_lit, (MockAccessor{ .fields = &exact }).accessor(), &.{}));
    try testing.expect(!filter.eval(ast_lit, (MockAccessor{ .fields = &off_by_one }).accessor(), &.{}));
    try testing.expect(filter.eval(ast_param, (MockAccessor{ .fields = &exact }).accessor(), &.{"9007199254740993"}));
    try testing.expect(!filter.eval(ast_param, (MockAccessor{ .fields = &off_by_one }).accessor(), &.{"9007199254740993"}));
}

test "eval: exact u64 comparison above INT64_MAX" {
    const alloc = testing.allocator;
    const ast_lit = (try filter.parse(alloc, "u = 18446744073709551615")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_lit);
    const ast_param = (try filter.parse(alloc, "u = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_param);

    const max_u = [_]FieldEntry{.{ .name = "u", .value = .{ .uint = std.math.maxInt(u64) } }};
    const prev_u = [_]FieldEntry{.{ .name = "u", .value = .{ .uint = std.math.maxInt(u64) - 1 } }};
    try testing.expect(filter.eval(ast_lit, (MockAccessor{ .fields = &max_u }).accessor(), &.{}));
    try testing.expect(!filter.eval(ast_lit, (MockAccessor{ .fields = &prev_u }).accessor(), &.{}));
    try testing.expect(filter.eval(ast_param, (MockAccessor{ .fields = &max_u }).accessor(), &.{"18446744073709551615"}));
    try testing.expect(!filter.eval(ast_param, (MockAccessor{ .fields = &prev_u }).accessor(), &.{"18446744073709551615"}));
}

test "eval: mixed signed i64 and unsigned u64 comparisons" {
    const alloc = testing.allocator;
    const ast_lt = (try filter.parse(alloc, "s < u")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_lt);
    const ast_eq = (try filter.parse(alloc, "s = u")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_eq);

    // Negative signed < large unsigned (no unsigned wrap)
    const neg_vs_max = [_]FieldEntry{
        .{ .name = "s", .value = .{ .int = -1 } },
        .{ .name = "u", .value = .{ .uint = std.math.maxInt(u64) } },
    };
    try testing.expect(filter.eval(ast_lt, (MockAccessor{ .fields = &neg_vs_max }).accessor(), &.{}));
    try testing.expect(!filter.eval(ast_eq, (MockAccessor{ .fields = &neg_vs_max }).accessor(), &.{}));

    // Positive signed == unsigned
    const same = [_]FieldEntry{
        .{ .name = "s", .value = .{ .int = 42 } },
        .{ .name = "u", .value = .{ .uint = 42 } },
    };
    try testing.expect(!filter.eval(ast_lt, (MockAccessor{ .fields = &same }).accessor(), &.{}));
    try testing.expect(filter.eval(ast_eq, (MockAccessor{ .fields = &same }).accessor(), &.{}));
}

test "eval: lossless float128 comparisons beyond f64 precision" {
    const alloc = testing.allocator;
    const ast_lit = (try filter.parse(alloc, "ld = 1.0000000000000000000000001")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_lit);
    const ast_param = (try filter.parse(alloc, "ld > %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_param);

    const exact_val: f128 = try std.fmt.parseFloat(f128, "1.0000000000000000000000001");
    const one: f128 = 1.0;
    const f_exact = [_]FieldEntry{.{ .name = "ld", .value = .{ .float128 = exact_val } }};
    const f_one = [_]FieldEntry{.{ .name = "ld", .value = .{ .float128 = one } }};

    try testing.expect(filter.eval(ast_lit, (MockAccessor{ .fields = &f_exact }).accessor(), &.{}));
    try testing.expect(!filter.eval(ast_lit, (MockAccessor{ .fields = &f_one }).accessor(), &.{}));
    try testing.expect(filter.eval(ast_param, (MockAccessor{ .fields = &f_exact }).accessor(), &.{"1.0"}));
    try testing.expect(!filter.eval(ast_param, (MockAccessor{ .fields = &f_one }).accessor(), &.{"1.0"}));
}

test "eval: UTF-8 string equality and LIKE wildcards on multi-byte and invalid UTF-8" {
    const alloc = testing.allocator;
    const ast_eq = (try filter.parse(alloc, "w = 'café😀'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_eq);
    const ast_like = (try filter.parse(alloc, "w LIKE 'caf__'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_like);
    const ast_pct_two = (try filter.parse(alloc, "w LIKE '%__'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_pct_two);
    const ast_pct_three = (try filter.parse(alloc, "w LIKE '%___'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_pct_three);
    const ast_bad_utf8 = (try filter.parse(alloc, "w LIKE '_a'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_bad_utf8);

    const fields = [_]FieldEntry{.{ .name = "w", .value = .{ .string = "café😀" } }};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(filter.eval(ast_eq, mock.accessor(), &.{}));
    try testing.expect(filter.eval(ast_like, mock.accessor(), &.{}));

    // `%` must not split multi-byte UTF-8 characters.
    const cjk = [_]FieldEntry{.{ .name = "w", .value = .{ .string = "日" } }};
    try testing.expect(!filter.eval(ast_pct_two, (MockAccessor{ .fields = &cjk }).accessor(), &.{}));
    const emoji = [_]FieldEntry{.{ .name = "w", .value = .{ .string = "😀" } }};
    try testing.expect(!filter.eval(ast_pct_three, (MockAccessor{ .fields = &emoji }).accessor(), &.{}));

    // Invalid UTF-8 lead byte followed by ASCII 'a' consumes only 1 byte for `_`.
    const invalid = [_]FieldEntry{.{ .name = "w", .value = .{ .string = "\xC3a" } }};
    try testing.expect(filter.eval(ast_bad_utf8, (MockAccessor{ .fields = &invalid }).accessor(), &.{}));
}

test "eval: numeric-looking strings compare lexicographically as text" {
    const alloc = testing.allocator;
    const ast_gt = (try filter.parse(alloc, "s > '9'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_gt);
    const ast_eq = (try filter.parse(alloc, "s = '7'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast_eq);

    const ten = [_]FieldEntry{.{ .name = "s", .value = .{ .string = "10" } }};
    try testing.expect(!filter.eval(ast_gt, (MockAccessor{ .fields = &ten }).accessor(), &.{}));
    const padded = [_]FieldEntry{.{ .name = "s", .value = .{ .string = "007" } }};
    try testing.expect(!filter.eval(ast_eq, (MockAccessor{ .fields = &padded }).accessor(), &.{}));
}

test "eval: cross-type numeric comparisons (u64/i64/f32/f64/f128/param/float literal)" {
    const alloc = testing.allocator;
    const fields = [_]FieldEntry{
        .{ .name = "i", .value = .{ .int = 9007199254740993 } },
        .{ .name = "neg", .value = .{ .int = -5 } },
        .{ .name = "u", .value = .{ .uint = 42 } },
        .{ .name = "f32v", .value = .{ .float32 = 42.0 } },
        .{ .name = "f64v", .value = .{ .float = 9007199254740992.0 } },
        .{ .name = "f64small", .value = .{ .float = 42.0 } },
        .{ .name = "f128v", .value = .{ .float128 = 42.0 } },
    };
    const mock = MockAccessor{ .fields = &fields };

    // uint on left vs int on right (both negative and positive)
    const u_gt_neg = (try filter.parse(alloc, "u > neg")) orelse return error.NullAst;
    defer filter.freeAst(alloc, u_gt_neg);
    try testing.expect(filter.eval(u_gt_neg, mock.accessor(), &.{}));

    const u_lt_i = (try filter.parse(alloc, "u < i")) orelse return error.NullAst;
    defer filter.freeAst(alloc, u_lt_i);
    try testing.expect(filter.eval(u_lt_i, mock.accessor(), &.{}));

    // f64 vs i64 above 2^53 (exact via f128 promotion)
    const f64_lt_i = (try filter.parse(alloc, "f64v < i")) orelse return error.NullAst;
    defer filter.freeAst(alloc, f64_lt_i);
    try testing.expect(filter.eval(f64_lt_i, mock.accessor(), &.{}));

    // f64 vs float literal and string param
    const f64_eq_lit = (try filter.parse(alloc, "f64small = 42.0 AND f64small = %0")) orelse return error.NullAst;
    defer filter.freeAst(alloc, f64_eq_lit);
    try testing.expect(filter.eval(f64_eq_lit, mock.accessor(), &.{"42.0"}));

    // int vs decimal param, param on left vs int on right (integer & decimal), and int vs float literal
    const int_param_mix = (try filter.parse(alloc, "u > %0 AND %1 = u AND %0 < u AND u < 42.5")) orelse return error.NullAst;
    defer filter.freeAst(alloc, int_param_mix);
    try testing.expect(filter.eval(int_param_mix, mock.accessor(), &.{ "41.5", "42" }));

    // f128 vs int, uint, f32, f64
    const f128_cross = (try filter.parse(alloc, "f128v > neg AND f128v = u AND f128v = f32v AND f128v = f64small")) orelse return error.NullAst;
    defer filter.freeAst(alloc, f128_cross);
    try testing.expect(filter.eval(f128_cross, mock.accessor(), &.{}));

    // f32 vs int, uint, f64
    const f32_cross = (try filter.parse(alloc, "f32v > neg AND f32v = u AND f32v = f64small")) orelse return error.NullAst;
    defer filter.freeAst(alloc, f32_cross);
    try testing.expect(filter.eval(f32_cross, mock.accessor(), &.{}));
}

test "eval: LIKE wildcard matching" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "name LIKE 'foo%'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_yes = [_]FieldEntry{.{ .name = "name", .value = .{ .string = "foobar" } }};
    const mock_yes = MockAccessor{ .fields = &fields_yes };
    try testing.expect(filter.eval(ast, mock_yes.accessor(), &.{}));
    const fields_no = [_]FieldEntry{.{ .name = "name", .value = .{ .string = "barfoo" } }};
    const mock_no = MockAccessor{ .fields = &fields_no };
    try testing.expect(!filter.eval(ast, mock_no.accessor(), &.{}));
}

test "eval: LIKE underscore wildcard" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "name LIKE 'f_o'")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    const fields_yes = [_]FieldEntry{.{ .name = "name", .value = .{ .string = "foo" } }};
    const mock_yes = MockAccessor{ .fields = &fields_yes };
    try testing.expect(filter.eval(ast, mock_yes.accessor(), &.{}));
    const fields_no = [_]FieldEntry{.{ .name = "name", .value = .{ .string = "fo" } }};
    const mock_no = MockAccessor{ .fields = &fields_no };
    try testing.expect(!filter.eval(ast, mock_no.accessor(), &.{}));
}

test "eval: unknown field passes through (err-open)" {
    const alloc = testing.allocator;
    const ast = (try filter.parse(alloc, "x = 5")) orelse return error.NullAst;
    defer filter.freeAst(alloc, ast);
    // Accessor returns null for all fields.
    const empty = [_]FieldEntry{};
    const mock = MockAccessor{ .fields = &empty };
    // On field-not-found, eval passes the sample through.
    try testing.expect(filter.eval(ast, mock.accessor(), &.{}));
}

test "eval: null AST always passes" {
    const fields = [_]FieldEntry{};
    const mock = MockAccessor{ .fields = &fields };
    try testing.expect(filter.eval(null, mock.accessor(), &.{}));
}

// ── Integration tests ─────────────────────────────────────────────────────────

// Fixture for the integration test (identical to other dcps test fixtures).
const Fixture = struct {
    alloc: std.mem.Allocator,
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,

    t_w: *zzdds.intraprocess.MemoryTransport,
    d_w: *zzdds.intraprocess.DirectDiscovery,
    factory_w: *DomainParticipantFactoryImpl,
    dp_w: DDS.DomainParticipant,
    pub_w: DDS.Publisher,
    topic_w: DDS.Topic,

    t_r: *zzdds.intraprocess.MemoryTransport,
    d_r: *zzdds.intraprocess.DirectDiscovery,
    factory_r: *DomainParticipantFactoryImpl,
    dp_r: DDS.DomainParticipant,
    sub_r: DDS.Subscriber,
    topic_r: DDS.Topic,

    fn init(alloc: std.mem.Allocator) !Fixture {
        const mr = try std.heap.page_allocator.create(ManualRuntime);
        errdefer std.heap.page_allocator.destroy(mr);
        mr.init();
        errdefer mr.deinit();
        var delivery = try IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();
        const t_w = try delivery.newTransport();
        errdefer t_w.deinit();
        const d_w = try delivery.newDiscovery();
        errdefer d_w.deinit();
        const factory_w = try DomainParticipantFactoryImpl.init(alloc, t_w.transport(), d_w.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory_w.deinit();
        const dp_w = factory_w.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const pub_w = dp_w.create_publisher(.{}, null, 0);
        const topic_w = dp_w.create_topic("CftTopic", "CftType", .{}, null, 0);

        const t_r = try delivery.newTransport();
        errdefer t_r.deinit();
        const d_r = try delivery.newDiscovery();
        errdefer d_r.deinit();
        const factory_r = try DomainParticipantFactoryImpl.init(alloc, t_r.transport(), d_r.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory_r.deinit();
        const dp_r = factory_r.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const sub_r = dp_r.create_subscriber(.{}, null, 0);
        const topic_r = dp_r.create_topic("CftTopic", "CftType", .{}, null, 0);

        return .{
            .mr = mr,
            .alloc = alloc,
            .delivery = delivery,
            .t_w = t_w,
            .d_w = d_w,
            .factory_w = factory_w,
            .dp_w = dp_w,
            .pub_w = pub_w,
            .topic_w = topic_w,
            .t_r = t_r,
            .d_r = d_r,
            .factory_r = factory_r,
            .dp_r = dp_r,
            .sub_r = sub_r,
            .topic_r = topic_r,
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.factory_w.toDDSFactory().delete_participant(self.dp_w);
        _ = self.factory_r.toDDSFactory().delete_participant(self.dp_r);
        self.mr.settle();
        self.factory_w.deinit();
        self.factory_r.deinit();
        self.d_w.deinit();
        self.d_r.deinit();
        self.t_w.deinit();
        self.t_r.deinit();
        self.delivery.deinit();
        self.mr.deinit();
        std.heap.page_allocator.destroy(self.mr);
    }

    /// Delivers what was sent so far (a no-op on the default build).
    fn settle(self: *Fixture) void {
        self.mr.settle();
    }
};

// CDR accessor for our test payload:
//   bytes 0-3: CDR encap header (ignored)
//   byte  4:   u8 "value" field
const CdrCtx = struct { data: []const u8 };
fn cdrGet(ctx: *anyopaque, name: []const u8) ?FilterValue {
    const c: *const CdrCtx = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, name, "value")) {
        if (c.data.len > 4) return .{ .int = c.data[4] };
    }
    return null;
}

fn makeCdrAccessor(ctx: *CdrCtx) FieldAccessor {
    return .{ .ctx = ctx, .get = &cdrGet };
}

test "cft: ContentFilteredTopicImpl lifecycle and expression parsing" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // Create a ContentFilteredTopic with a filter expression.
    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftFiltered",
        fx.topic_r,
        "value = 66",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);

    // Retrieve the impl and verify the expression was stored.
    try testing.expectEqualStrings("value = 66", cft_dds.get_filter_expression());

    // The parsed_expr should be non-null (content_subscription_profile = true by default).
    const cft_impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));
    try testing.expect(cft_impl.parsed_expr != null);
}

test "cft: matchSample evaluates filter against field accessor" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // Filter: value = 66 (0x42).
    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftFiltered2",
        fx.topic_r,
        "value = 66",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    // Matching payload: byte 4 = 0x42 = 66.
    const match_payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x42 };
    var ctx_match = CdrCtx{ .data = &match_payload };
    try testing.expect(cft.matchSample(makeCdrAccessor(&ctx_match)));

    // Non-matching payload: byte 4 = 0x63 = 99.
    const no_match_payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x63 };
    var ctx_no = CdrCtx{ .data = &no_match_payload };
    try testing.expect(!cft.matchSample(makeCdrAccessor(&ctx_no)));
}

test "cft: end-to-end sample delivery with post-take filtering" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // Create CFT DataReader subscribed to topic_r via a ContentFilteredTopic.
    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftE2E",
        fx.topic_r,
        "value > 70",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    const cft_td = cft.toTopicDescription();
    const dr_raw = fx.sub_r.create_datareader(cft_td, .{}, null, 0);
    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    const dw: *DataWriterImpl = @ptrCast(@alignCast(dw_raw.ptr));

    // Write payload with value = 0x42 = 66 (should NOT pass "value > 70").
    const low_payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x42 }; // 66
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &low_payload);
    fx.settle();

    // Write payload with value = 0x80 = 128 (should pass "value > 70").
    const high_payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x80 }; // 128
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &high_payload);
    fx.settle();

    // Drain all samples, apply the CFT filter manually (typed-wrapper style).
    var passing = std.ArrayListUnmanaged(TakenSample).empty;
    defer {
        for (passing.items) |s| alloc.free(s.data);
        passing.deinit(alloc);
    }
    while (dr.takeRaw()) |sample| {
        var ctx = CdrCtx{ .data = sample.data };
        if (cft.matchSample(makeCdrAccessor(&ctx))) {
            try passing.append(alloc, sample);
        } else {
            alloc.free(sample.data);
        }
    }

    try testing.expectEqual(@as(usize, 1), passing.items.len);
    try testing.expectEqual(@as(u8, 0x80), passing.items[0].data[4]);
}

test "cft: set_expression_parameters updates params" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftParams",
        fx.topic_r,
        "value = %0",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);

    // Update the parameter.
    var new_param_strs: [1][*:0]const u8 = .{"99"};
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_param_strs), ._length = 1, ._maximum = 1, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, cft_dds.vtable.set_expression_parameters(cft_dds.ptr, &new_params));

    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));
    try testing.expectEqual(@as(usize, 1), cft.expr_params.items.len);
    try testing.expectEqualStrings("99", cft.expr_params.items[0]);
}

test "cft: set_expression_parameters OOM mid-loop preserves old params" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftOomParams",
        fx.topic_r,
        "value = %0 AND value = %1",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);

    // Establish initial params so there's something to preserve.
    var p0_strs = [1][*:0]const u8{"42"};
    var p0 = DDS.StringSeq{ ._buffer = @ptrCast(&p0_strs), ._length = 1, ._maximum = 1, ._release = false };
    _ = cft_dds.vtable.set_expression_parameters(cft_dds.ptr, &p0);

    const cft_impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));
    try testing.expectEqual(@as(usize, 1), cft_impl.expr_params.items.len);

    // Inject a FailingAllocator: fail_index=0 fails the very first dupe in the loop,
    // exercising the path where no tmp allocations succeeded yet.
    var fa = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const saved_alloc = cft_impl.alloc;
    cft_impl.alloc = fa.allocator();

    var new_strs = [2][*:0]const u8{ "new_x", "new_y" };
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 2, ._maximum = 2, ._release = false };
    const rc = cft_dds.vtable.set_expression_parameters(cft_dds.ptr, &new_params);

    cft_impl.alloc = saved_alloc; // restore before deinit

    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc);
    // Old params must be intact.
    try testing.expectEqual(@as(usize, 1), cft_impl.expr_params.items.len);
    try testing.expectEqualStrings("42", cft_impl.expr_params.items[0]);
}

test "cft: set_expression_parameters OOM after first string duped preserves old params" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic(
        "CftOomMid",
        fx.topic_r,
        "value = %0 AND value = %1",
        &DDS.StringSeq{},
    );
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);

    var p0_strs = [1][*:0]const u8{"99"};
    var p0 = DDS.StringSeq{ ._buffer = @ptrCast(&p0_strs), ._length = 1, ._maximum = 1, ._release = false };
    _ = cft_dds.vtable.set_expression_parameters(cft_dds.ptr, &p0);

    const cft_impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    // fail_index=2: first dupe (alloc 0) and first append's capacity alloc (alloc 1) succeed,
    // second dupe (alloc 2) fails — exercises mid-loop cleanup of the partial tmp list.
    var fa = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 2 });
    const saved_alloc = cft_impl.alloc;
    cft_impl.alloc = fa.allocator();

    var new_strs = [2][*:0]const u8{ "new_a", "new_b" };
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 2, ._maximum = 2, ._release = false };
    const rc = cft_dds.vtable.set_expression_parameters(cft_dds.ptr, &new_params);

    cft_impl.alloc = saved_alloc;

    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc);
    try testing.expectEqual(@as(usize, 1), cft_impl.expr_params.items.len);
    try testing.expectEqualStrings("99", cft_impl.expr_params.items[0]);
}

// ── zzdds::ContentFilteredTopic::set_filter_expression ───────────────────────

fn valueField(_: *anyopaque, payload: []const u8, field: []const u8, _: []u8) ?FilterValue {
    if (std.mem.eql(u8, field, "value") and payload.len > 4) return .{ .int = payload[4] };
    return null;
}
fn zeroKeyHash(_: *anyopaque, _: []const u8) [16]u8 {
    return std.mem.zeroes([16]u8);
}

fn takeValues(alloc: std.mem.Allocator, dr: *DataReaderImpl) !std.ArrayListUnmanaged(u8) {
    var values: std.ArrayListUnmanaged(u8) = .empty;
    errdefer values.deinit(alloc);
    while (dr.takeRaw()) |sample| {
        defer alloc.free(sample.data);
        try values.append(alloc, sample.data[4]);
    }
    return values;
}

test "cft: set_filter_expression switches a live reader's filter and keeps its match" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // A get_field getter makes the reader filter on receipt.
    const dp_r_impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_r.ptr));
    _ = dp_r_impl.registerTypeSupport("CftType", .{
        .ctx = undefined,
        .compute_key_hash = zeroKeyHash,
        .get_field = valueField,
    });

    const cft_dds = fx.dp_r.create_contentfilteredtopic("CftSwitch", fx.topic_r, "value > 70", &DDS.StringSeq{});
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const zcft = zzdds.asZzddsContentFilteredTopic(cft_dds) orelse return error.TestUnexpectedResult;
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    // KEEP_ALL, so each phase's samples are all still there to take.
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    const dr_raw = fx.sub_r.create_datareader(cft.toTopicDescription(), dr_qos, null, 0);
    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));
    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    const dw: *DataWriterImpl = @ptrCast(@alignCast(dw_raw.ptr));

    const low = [_]u8{ 0x00, 0x01, 0x00, 0x00, 66 };
    const high = [_]u8{ 0x00, 0x01, 0x00, 0x00, 128 };
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &low);
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &high);
    fx.settle();
    var before = try takeValues(alloc, dr);
    defer before.deinit(alloc);
    try testing.expectEqualSlices(u8, &.{128}, before.items);

    const old_expr = cft_dds.get_filter_expression();
    var params_strs = [1][*:0]const u8{"70"};
    var params = DDS.StringSeq{ ._buffer = @ptrCast(&params_strs), ._length = 1, ._maximum = 1, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, zcft.vtable.set_filter_expression(zcft.ptr, "value < %0", &params));
    try testing.expectEqualStrings("value < %0", cft_dds.get_filter_expression());
    // A pointer returned before the change still reads the old expression.
    try testing.expectEqualStrings("value > 70", old_expr);

    // Same reader, same match: only the filter changed.
    var status = DDS.SubscriptionMatchedStatus{};
    _ = dr_raw.vtable.get_subscription_matched_status(dr_raw.ptr, &status);
    try testing.expectEqual(@as(i32, 1), status.current_count);
    try testing.expectEqual(@as(i32, 1), status.total_count);

    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &low);
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &high);
    fx.settle();
    var after = try takeValues(alloc, dr);
    defer after.deinit(alloc);
    try testing.expectEqualSlices(u8, &.{66}, after.items);

    // An empty expression passes everything.
    try testing.expectEqual(DDS.RETCODE_OK, zcft.vtable.set_filter_expression(zcft.ptr, "", null));
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &low);
    _ = try dw.writeRaw(.alive, RtpsTimestamp.now(), NIL_KEY, &high);
    fx.settle();
    var all = try takeValues(alloc, dr);
    defer all.deinit(alloc);
    try testing.expectEqualSlices(u8, &.{ 66, 128 }, all.items);
}

test "cft: set_filter_expression rejects a malformed expression and keeps the filter" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var p_strs = [1][*:0]const u8{"66"};
    var p = DDS.StringSeq{ ._buffer = @ptrCast(&p_strs), ._length = 1, ._maximum = 1, ._release = false };
    const cft_dds = fx.dp_r.create_contentfilteredtopic("CftBad", fx.topic_r, "value = %0", &p);
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const zcft = zzdds.asZzddsContentFilteredTopic(cft_dds) orelse return error.TestUnexpectedResult;
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, zcft.vtable.set_filter_expression(zcft.ptr, "value = = 1", null));
    try testing.expectEqualStrings("value = %0", cft_dds.get_filter_expression());
    try testing.expectEqual(@as(usize, 1), cft.expr_params.items.len);
    const sixty_six = [_]u8{ 0x00, 0x01, 0x00, 0x00, 66 };
    var ctx = CdrCtx{ .data = &sixty_six };
    try testing.expect(cft.matchSample(makeCdrAccessor(&ctx)));
}

test "cft: set_filter_expression out of memory at any allocation leaves the filter unchanged" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic("CftOomExpr", fx.topic_r, "value = 66", &DDS.StringSeq{});
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));
    const saved_alloc = cft.alloc;

    var new_strs = [2][*:0]const u8{ "1", "2" };
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 2, ._maximum = 2, ._release = false };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(saved_alloc, .{ .fail_index = fail_index });
        cft.alloc = fa.allocator();
        const rc = cft.setFilterExpression("value = %0 OR value = %1", &new_params);
        cft.alloc = saved_alloc;
        if (rc == DDS.RETCODE_OK) break;
        try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc);
        try testing.expectEqualStrings("value = 66", cft_dds.get_filter_expression());
        try testing.expectEqual(@as(usize, 0), cft.expr_params.items.len);
    }
    try testing.expect(fail_index > 0);
    try testing.expectEqualStrings("value = %0 OR value = %1", cft_dds.get_filter_expression());
    try testing.expectEqual(@as(usize, 2), cft.expr_params.items.len);
}

test "cft: asZzddsContentFilteredTopic rejects a foreign handle" {
    try testing.expect(zzdds.asZzddsContentFilteredTopic(zzdds.dcps.nil_cft) == null);
}

// Proves that wiring a real TypeSupport.get_field (no codegen involved: a
// hand-written closure over an intentionally trivial payload) is enough, on
// its own, for the reader's cft_filter to activate and filter, string fields
// included.
test "cft: TypeSupport.get_field wires cft_filter automatically: reader delivers only matching samples" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const GetField = struct {
        // A fake wire format for this test only: byte 0 = "x" (int), byte 1 =
        // "color"'s length, bytes 2.. = "color"'s bytes. get_field's contract
        // doesn't care how the payload is structured; the string exercises
        // the scratch path, which exists to keep a string from dangling.
        fn get(_: *anyopaque, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue {
            if (std.mem.eql(u8, field, "x")) {
                if (payload.len > 0) return .{ .int = payload[0] };
                return null;
            }
            if (std.mem.eql(u8, field, "color")) {
                if (payload.len < 2) return null;
                const len = payload[1];
                if (payload.len < 2 + @as(usize, len) or len > scratch.len) return null;
                @memcpy(scratch[0..len], payload[2 .. 2 + len]);
                return .{ .string = scratch[0..len] };
            }
            return null;
        }
        fn keyHash(_: *anyopaque, _: []const u8) [16]u8 {
            return std.mem.zeroes([16]u8);
        }
    };

    // Only the reader's participant needs it: filtering happens on receipt.
    try testing.expect(zzdds.registerTypeSupport(fx.dp_r, "CftType", .{
        .ctx = undefined,
        .compute_key_hash = GetField.keyHash,
        .get_field = GetField.get,
    }));

    const cft = fx.dp_r.create_contentfilteredtopic("CftAuto", fx.topic_r, "x = 5 AND color = 'RED'", null);
    try testing.expect(cft.ptr != nil.NIL_PTR);
    defer _ = fx.dp_r.delete_contentfilteredtopic(cft);

    // KEEP_ALL on both sides: the writes share one (zero) key.
    var dw_qos = DDS.DataWriterQos{};
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    const dw = fx.pub_w.create_datawriter(fx.topic_w, dw_qos, null, 0);
    const dr = fx.sub_r.create_datareader(cft.vtable.as_TopicDescription(cft.ptr), dr_qos, null, 0);
    fx.settle();

    const matching = [_]u8{ 5, 3, 'R', 'E', 'D' };
    const wrong_x = [_]u8{ 6, 3, 'R', 'E', 'D' };
    const wrong_color = [_]u8{ 5, 3, 'B', 'L', 'U' };
    try zzdds.writeRaw(dw, .alive, NIL_KEY, &matching);
    try zzdds.writeRaw(dw, .alive, NIL_KEY, &wrong_x);
    try zzdds.writeRaw(dw, .alive, NIL_KEY, &wrong_color);
    fx.settle();

    // Without cft_filter wired up, all three would come through.
    const first = zzdds.takeRaw(dr) orelse return error.TestUnexpectedResult;
    defer first.deinit();
    try testing.expectEqualSlices(u8, &matching, first.data);
    try testing.expect(zzdds.takeRaw(dr) == null);
}

const BatchProbe = struct {
    calls: usize = 0,
    singles: usize = 0,
    count: usize = 0,
    fail: bool = false,

    fn getter(self: *BatchProbe) filter.CdrFieldGetter {
        return .{ .ctx = self, .func = single, .get_fields = batch };
    }

    fn value(name: []const u8, scratch: []u8) ?FilterValue {
        if (std.mem.eql(u8, name, "missing")) return null;
        if (name.len == 1) {
            scratch[0] = name[0];
            return .{ .string = scratch[0..1] };
        }
        return .{ .int = if (std.mem.eql(u8, name, "low")) 1 else if (std.mem.eql(u8, name, "high")) 3 else 2 };
    }

    fn single(ctx: *anyopaque, _: []const u8, name: []const u8, scratch: []u8) ?FilterValue {
        const self: *BatchProbe = @ptrCast(@alignCast(ctx));
        self.singles += 1;
        return value(name, scratch);
    }

    fn batch(ctx: *anyopaque, _: []const u8, names: []const []const u8, results: []filter.FieldResult) bool {
        const self: *BatchProbe = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.count = names.len;
        for (names, results) |name, *result| result.value = value(name, &result.scratch);
        return !self.fail;
    }
};

test "cft: batch fields track expression swaps and preserve short circuit and fallback" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const topic = fx.dp_r.create_contentfilteredtopic("BatchPlan", fx.topic_r, "item BETWEEN low AND high AND item > %0", null);
    defer _ = fx.dp_r.delete_contentfilteredtopic(topic);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(topic.ptr));
    if (cft.parsed_expr == null) return error.SkipZigTest;
    var probe = BatchProbe{};
    var args = [_][*:0]const u8{"1"};
    var params = DDS.StringSeq{ ._buffer = @ptrCast(&args), ._length = 1, ._maximum = 1 };
    try testing.expectEqual(DDS.RETCODE_OK, topic.vtable.set_expression_parameters(topic.ptr, &params));
    try testing.expect(cft.matchCdr("", probe.getter()));
    try testing.expectEqual(3, probe.count);
    try testing.expectEqual(1, probe.calls);
    args[0] = "3";
    try testing.expectEqual(DDS.RETCODE_OK, topic.vtable.set_expression_parameters(topic.ptr, &params));
    try testing.expect(!cft.matchCdr("", probe.getter()));
    try testing.expectEqual(2, probe.calls);
    try testing.expectEqual(0, probe.singles);

    try testing.expectEqual(DDS.RETCODE_OK, cft.setFilterExpression("item < low AND missing = 1", null));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, cft.setFilterExpression("other =", null));
    // A missing field on the skipped branch must not cause fail-open delivery.
    try testing.expect(!cft.matchCdr("", probe.getter()));
    try testing.expectEqual(3, probe.count);
    probe.fail = true;
    try testing.expect(!cft.matchCdr("", probe.getter()));
    try testing.expectEqual(2, probe.singles);
    try testing.expectEqual(4, probe.calls);
    probe.fail = false;
    try testing.expectEqual(DDS.RETCODE_OK, cft.setFilterExpression("item = 2 AND missing = 1", null));
    try testing.expect(cft.matchCdr("", probe.getter()));
    try testing.expectEqual(2, probe.count);
    try testing.expectEqual(DDS.RETCODE_OK, cft.setFilterExpression("item = item", null));
    try testing.expect(cft.matchCdr("", probe.getter()));
    try testing.expectEqual(1, probe.count);
    try testing.expectEqual(6, probe.calls);
    // Each evaluation uses the current registration, even for the same AST.
    var scalar = probe.getter();
    scalar.get_fields = null;
    try testing.expect(cft.matchCdr("", scalar));
    try testing.expectEqual(4, probe.singles);
    try testing.expectEqual(DDS.RETCODE_OK, cft.setFilterExpression("item > 3", null));
    try testing.expect(!cft.matchCdr("", probe.getter()));
    try testing.expectEqual(5, probe.singles);
}

test "filter: batch strings stay distinct across clauses, overflow stays scalar" {
    for ([_][]const u8{
        "a < b AND c < d AND e < f AND g < h AND a < h",
        "a < b AND c < d AND e < f AND g < h AND a < i",
    }, 0..) |expression, i| {
        var plan: filter.FieldPlan = .{};
        const node = try filter.parseWithPlan(testing.allocator, expression, &plan) orelse return error.SkipZigTest;
        defer filter.freeAst(testing.allocator, node);
        var probe = BatchProbe{};
        try testing.expect(filter.evalCdr(node, &plan, &.{}, "", probe.getter()));
        try testing.expectEqual(1 - i, probe.calls);
        try testing.expectEqual(i * 10, probe.singles);
    }
}

test "filter: simultaneous evaluations share only the field plan" {
    const Worker = struct {
        node: *const AstNode,
        plan: *const filter.FieldPlan,
        payload: []const u8,
        passed: bool = false,

        fn project(_: *anyopaque, payload: []const u8, _: []const []const u8, results: []filter.FieldResult) bool {
            for (results) |*slot| {
                slot.scratch[0] = payload[0];
                slot.value = .{ .string = slot.scratch[0..1] };
            }
            return true;
        }

        fn run(self: *@This()) void {
            const getter = filter.CdrFieldGetter{ .ctx = self, .func = valueField, .get_fields = project };
            for (0..1000) |_| {
                if (!filter.evalCdr(self.node, self.plan, &.{self.payload}, self.payload, getter)) return;
            }
            self.passed = true;
        }
    };
    var plan: filter.FieldPlan = .{};
    const node = try filter.parseWithPlan(testing.allocator, "a = %0 AND b = %0 AND a = b", &plan) orelse return error.SkipZigTest;
    defer filter.freeAst(testing.allocator, node);
    var left = Worker{ .node = node, .plan = &plan, .payload = "x" };
    var right = Worker{ .node = node, .plan = &plan, .payload = "y" };
    const worker = try std.Thread.spawn(.{}, Worker.run, .{&left});
    right.run();
    worker.join();
    try testing.expect(left.passed and right.passed);
}
