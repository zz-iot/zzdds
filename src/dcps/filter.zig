//! ContentFilteredTopic filter expression parser and evaluator.
//!
//! Implements the SQL-subset grammar from DDS v1.4 Annex B for filter_expression.
//! Gated by the `content_subscription_profile` build option.  When the option is
//! false, `parse` returns null and `eval` passes every sample through.

const std = @import("std");
const build_opts = @import("build_options");

// ── Public types ──────────────────────────────────────────────────────────────

/// A value extracted from a data sample field or a filter literal.
pub const FilterValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float32: f32,
    float: f64,
    float128: f128,
};

/// Vtable for looking up named field values from a sample.
/// The implementation is provided by the typed DataReader layer;
/// `field` may be a dot-separated path (e.g. "outer.inner").
pub const FieldAccessor = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, field: []const u8) ?FilterValue,
};

/// Bundles a `TypeSupport.get_field`-shaped callback (extracts a named field
/// from a raw, not-yet-deserialized CDR payload) with the `ctx` it must be
/// invoked with — the same `ctx` a registration's `compute_key_hash` uses,
/// not a second one. Threaded as one unit through
/// `ParticipantCbs.get_field_fn` → `DataReaderImpl.get_field_fn` →
/// `CftFilterState`/`QueryConditionImpl.matchSample` so no call site has to
/// separately track which `ctx` pairs with which function pointer.
///
/// `scratch` exists because an implementation necessarily deserializes
/// `payload` into a *local* value to read a field out of it — if a returned
/// `FilterValue.string` pointed into that local, it would dangle the instant
/// the function returns, before the caller (still inside the same
/// synchronous filter-evaluation call) ever reads it. Every implementation
/// must copy matched string bytes into `scratch` (caller-owned, allocated
/// one frame up so it outlives this one call) rather than returning a
/// pointer into its own locals — same discipline as the C-ABI's
/// `zzdds_get_field_from_cdr_fn`, applied here too since the hazard is
/// identical in pure Zig.
pub const CdrFieldGetter = struct {
    ctx: *anyopaque,
    /// Optional independent context pin owned by the DataReader. Getter copies
    /// used synchronously under that reader's lock borrow this reference.
    retain: ?*const fn (*anyopaque) void = null,
    release: ?*const fn (*anyopaque) void = null,
    func: *const fn (ctx: *anyopaque, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue,

    /// Optional, synchronous, side-effect-free projection on the same context.
    /// Return false to retry with func when a failure cannot be attributed to
    /// a field. A null result on success means just that field is unavailable.
    get_fields: ?BatchGetter = null,

    pub fn get(self: CdrFieldGetter, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue {
        return self.func(self.ctx, payload, field, scratch);
    }
};

/// One caller-owned result per distinct name. Copy strings into this slot's
/// scratch before destroying the decoded sample. Never retain these slices.
pub const FieldResult = struct {
    value: ?FilterValue = null,
    scratch: [ScratchPool.SLOT_SIZE]u8 = undefined,
};

/// names and results have equal lengths. Each name occurs once, in order
/// of first use. The input, names, and result slots are borrowed for the call.
pub const BatchGetter = *const fn (
    ctx: *anyopaque,
    payload: []const u8,
    names: []const []const u8,
    results: []FieldResult,
) bool;

/// Borrows names from the expression just like the AST. Keep at most 2 KiB
/// of string scratch per batch. Wider expressions use scalar evaluation.
pub const FieldPlan = struct {
    pub const capacity = 8;
    names: [capacity][]const u8 = undefined,
    len: usize = 0,
    repeated: bool = false,
    overflow: bool = false,

    fn add(self: *FieldPlan, name: []const u8) void {
        if (self.overflow) return;
        for (self.names[0..self.len]) |existing| {
            if (std.mem.eql(u8, name, existing)) {
                self.repeated = true;
                return;
            }
        }
        if (self.len == capacity) {
            self.overflow = true;
            return;
        }
        self.names[self.len] = name;
        self.len += 1;
    }
};

const Batch = struct {
    names: []const []const u8,
    results: [FieldPlan.capacity]FieldResult = undefined,

    fn get(ctx: *anyopaque, field: []const u8) ?FilterValue {
        const self: *const Batch = @ptrCast(@alignCast(ctx));
        for (self.names, 0..) |name, i| {
            if (std.mem.eql(u8, field, name)) return self.results[i].value;
        }
        return null;
    }

    // Keep the large scratch buffers off the scalar path. A failed batch
    // returns before starting scalar evaluation, so the buffers never overlap.
    noinline fn run(node: ?*const AstNode, params: []const []const u8, names: []const []const u8, payload: []const u8, ctx: *anyopaque, project: BatchGetter) ?bool {
        var batch = Batch{ .names = names };
        const results = batch.results[0..names.len];
        for (results) |*slot| slot.value = null;
        if (!project(ctx, payload, names, results)) return null;
        return eval(node, .{ .ctx = &batch, .get = get }, params);
    }
};

const Scalar = struct {
    payload: []const u8,
    getter: CdrFieldGetter,
    pool: ScratchPool = .{},

    fn get(ctx: *anyopaque, field: []const u8) ?FilterValue {
        const self: *Scalar = @ptrCast(@alignCast(ctx));
        return self.getter.get(self.payload, field, self.pool.nextSlot());
    }

    noinline fn run(node: ?*const AstNode, params: []const []const u8, payload: []const u8, getter: CdrFieldGetter) bool {
        var scalar = Scalar{ .payload = payload, .getter = getter };
        return eval(node, .{ .ctx = &scalar, .get = get }, params);
    }
};

/// Caller holds the expression/parameter lock and borrows the current getter.
/// The evaluator still decides which missing fields matter via short circuiting.
pub fn evalCdr(node: ?*const AstNode, plan: *const FieldPlan, params: []const []const u8, payload: []const u8, getter: CdrFieldGetter) bool {
    if (getter.get_fields) |project| {
        if (!plan.overflow and (plan.len > 1 or plan.repeated)) {
            if (Batch.run(node, params, plan.names[0..plan.len], payload, getter.ctx, project)) |matches| return matches;
        }
    }
    return Scalar.run(node, params, payload, getter);
}

/// Small round-robin pool of fixed-size scratch buffers for `CdrFieldGetter`
/// string results, one per `matches()`/`matchSample()` call. Bounds "how many
/// distinct field lookups' string values can be alive at once" to `SLOTS`
/// instead of needing precise per-expression dependency tracking: a single
/// `compare`/`between` AST node resolves at most 3 operands (a field plus a
/// BETWEEN lo/hi, each independently possibly a field) before comparing any
/// of them, and separate AND/OR clauses evaluate strictly left-to-right
/// (Zig's `and`/`or` short-circuits), so their scratch use never overlaps —
/// `SLOTS` only ever needs to cover the worst case *within* one compare node.
pub const ScratchPool = struct {
    const SLOT_SIZE = 256;
    const SLOTS = 4;

    bufs: [SLOTS][SLOT_SIZE]u8 = undefined,
    next: usize = 0,

    pub fn nextSlot(self: *ScratchPool) []u8 {
        const slot = &self.bufs[self.next % SLOTS];
        self.next += 1;
        return slot;
    }
};

/// Relational operator.
pub const RelOp = enum { eq, ne, lt, le, gt, ge, like };

/// Pre-parsed floating-point literal values at each supported precision,
/// avoiding both per-sample re-parsing and double-rounding.
pub const FloatLiteral = struct {
    f32_val: f32,
    f64_val: f64,
    f128_val: f128,
};

/// One side of a comparison or a BETWEEN range bound.
pub const Operand = union(enum) {
    /// Dot-separated field name; borrows from the filter expression string.
    field: []const u8,
    /// %n parameter reference (n < 100).
    param: u8,
    /// Inline literal value.
    literal: FilterValue,
    /// Inline floating-point literal, pre-parsed at f32 / f64 / f128 precision.
    float_literal: FloatLiteral,
};

/// A node in the parsed filter expression AST.
/// All nodes are heap-allocated; free with `freeAst`.
pub const AstNode = union(enum) {
    compare: Compare,
    between: Between,
    logical_and: [2]*AstNode,
    logical_or: [2]*AstNode,
    logical_not: *AstNode,

    pub const Compare = struct {
        left: Operand,
        op: RelOp,
        right: Operand,
    };

    pub const Between = struct {
        /// Field name; borrows from the filter expression string.
        field: []const u8,
        negated: bool,
        lo: Operand,
        hi: Operand,
    };
};

// ── API ───────────────────────────────────────────────────────────────────────

/// Parse a filter_expression string into an AST.
///
/// Returns `null` when the content-subscription profile is disabled or the
/// expression string is empty (a null/empty expression means "no filter").
/// Caller must free the returned tree with `freeAst` when done.
pub fn parse(alloc: std.mem.Allocator, expr: []const u8) !?*AstNode {
    return parseWithPlan(alloc, expr, null);
}

pub fn parseWithPlan(alloc: std.mem.Allocator, expr: []const u8, plan: ?*FieldPlan) !?*AstNode {
    if (plan) |out| out.* = .{};
    if (!build_opts.content_subscription_profile) return null;
    const trimmed = std.mem.trim(u8, expr, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    var p = Parser.init(alloc, trimmed);
    p.plan = plan;
    const root = try p.parseExpr();
    errdefer freeAst(alloc, root);
    if (p.lex.nextToken().kind != .eof) return error.ParseError;
    return root;
}

/// Recursively free an AST returned by `parse`.
pub fn freeAst(alloc: std.mem.Allocator, node: *AstNode) void {
    switch (node.*) {
        .compare, .between => {},
        .logical_and => |ch| {
            freeAst(alloc, ch[0]);
            freeAst(alloc, ch[1]);
        },
        .logical_or => |ch| {
            freeAst(alloc, ch[0]);
            freeAst(alloc, ch[1]);
        },
        .logical_not => |ch| freeAst(alloc, ch),
    }
    alloc.destroy(node);
}

/// Evaluate a filter expression against a sample.
///
/// `node` is the parsed expression (from `parse`); `null` means no filter →
/// every sample matches.  `params` is the ordered list of expression parameters
/// (%0, %1, ...).  On evaluation error (unknown field, type mismatch, etc.) the
/// sample is passed through rather than silently dropped.
pub fn eval(
    node: ?*const AstNode,
    accessor: FieldAccessor,
    params: []const []const u8,
) bool {
    const n = node orelse return true;
    if (!build_opts.content_subscription_profile) return true;
    return evalNode(n, accessor, params) catch true;
}

// ── Lexer ─────────────────────────────────────────────────────────────────────

const TK = enum {
    ident,
    param,
    int,
    float,
    string,
    op_eq,
    op_ne,
    op_lt,
    op_le,
    op_gt,
    op_ge,
    kw_and,
    kw_or,
    kw_not,
    kw_between,
    kw_like,
    lparen,
    rparen,
    eof,
    invalid,
};

const Token = struct {
    kind: TK,
    /// Slice into the original expression string.
    text: []const u8,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Lexer) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos]))
            self.pos += 1;
    }

    fn nextToken(self: *Lexer) Token {
        self.skipWs();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };
        const start = self.pos;
        const c = self.src[self.pos];

        // Two-character operators.
        if (self.pos + 1 < self.src.len) {
            const two = self.src[self.pos .. self.pos + 2];
            if (std.mem.eql(u8, two, "<>")) {
                self.pos += 2;
                return .{ .kind = .op_ne, .text = two };
            }
            if (std.mem.eql(u8, two, "<=")) {
                self.pos += 2;
                return .{ .kind = .op_le, .text = two };
            }
            if (std.mem.eql(u8, two, ">=")) {
                self.pos += 2;
                return .{ .kind = .op_ge, .text = two };
            }
        }

        switch (c) {
            '=' => {
                self.pos += 1;
                return tok(.op_eq, self.src[start..self.pos]);
            },
            '<' => {
                self.pos += 1;
                return tok(.op_lt, self.src[start..self.pos]);
            },
            '>' => {
                self.pos += 1;
                return tok(.op_gt, self.src[start..self.pos]);
            },
            '(' => {
                self.pos += 1;
                return tok(.lparen, self.src[start..self.pos]);
            },
            ')' => {
                self.pos += 1;
                return tok(.rparen, self.src[start..self.pos]);
            },
            // %n parameter.
            '%' => {
                self.pos += 1;
                while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos]))
                    self.pos += 1;
                return tok(.param, self.src[start..self.pos]);
            },
            // String literal: 'content' — strip quotes in parseOperand.
            '\'' => {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\'')
                    self.pos += 1;
                if (self.pos < self.src.len) self.pos += 1; // closing '
                return tok(.string, self.src[start..self.pos]);
            },
            else => {
                // Number: optional leading minus then digits, optional decimal, optional exponent.
                if (std.ascii.isDigit(c) or
                    (c == '-' and self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1])))
                {
                    if (c == '-') self.pos += 1;
                    while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos]))
                        self.pos += 1;
                    var is_float = false;
                    if (self.pos < self.src.len and self.src[self.pos] == '.') {
                        is_float = true;
                        self.pos += 1;
                        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos]))
                            self.pos += 1;
                    }
                    if (self.pos < self.src.len and
                        (self.src[self.pos] == 'e' or self.src[self.pos] == 'E'))
                    {
                        is_float = true;
                        self.pos += 1;
                        if (self.pos < self.src.len and
                            (self.src[self.pos] == '+' or self.src[self.pos] == '-'))
                            self.pos += 1;
                        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos]))
                            self.pos += 1;
                    }
                    return tok(if (is_float) .float else .int, self.src[start..self.pos]);
                }
                // Identifier or keyword.
                // Field names may contain dots (outer.inner), so consume the full path here.
                if (std.ascii.isAlphabetic(c) or c == '_') {
                    self.pos += 1;
                    while (self.pos < self.src.len and
                        (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_'))
                        self.pos += 1;
                    // Consume dot-separated suffixes: identifier ('.' identifier)*
                    while (self.pos + 1 < self.src.len and
                        self.src[self.pos] == '.' and
                        (std.ascii.isAlphabetic(self.src[self.pos + 1]) or
                            self.src[self.pos + 1] == '_'))
                    {
                        self.pos += 1; // '.'
                        while (self.pos < self.src.len and
                            (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_'))
                            self.pos += 1;
                    }
                    const text = self.src[start..self.pos];
                    const kind: TK =
                        if (std.ascii.eqlIgnoreCase(text, "AND")) .kw_and else if (std.ascii.eqlIgnoreCase(text, "OR")) .kw_or else if (std.ascii.eqlIgnoreCase(text, "NOT")) .kw_not else if (std.ascii.eqlIgnoreCase(text, "BETWEEN")) .kw_between else if (std.ascii.eqlIgnoreCase(text, "LIKE")) .kw_like else .ident;
                    return tok(kind, text);
                }
                self.pos += 1;
                return tok(.invalid, self.src[start..self.pos]);
            },
        }
    }

    fn peekToken(self: *Lexer) Token {
        const saved = self.pos;
        const t = self.nextToken();
        self.pos = saved;
        return t;
    }

    fn peekKind(self: *Lexer) TK {
        return self.peekToken().kind;
    }
};

fn tok(kind: TK, text: []const u8) Token {
    return .{ .kind = kind, .text = text };
}

// ── Parser ────────────────────────────────────────────────────────────────────

const Parser = struct {
    alloc: std.mem.Allocator,
    lex: Lexer,
    plan: ?*FieldPlan = null,

    fn init(alloc: std.mem.Allocator, src: []const u8) Parser {
        return .{ .alloc = alloc, .lex = .{ .src = src } };
    }

    // expr = or_expr
    fn parseExpr(self: *Parser) anyerror!*AstNode {
        return self.parseOr();
    }

    // or_expr = and_expr ('OR' and_expr)*
    fn parseOr(self: *Parser) anyerror!*AstNode {
        var left = try self.parseAnd();
        // Frees whatever `left` holds when a later step fails.
        errdefer freeAst(self.alloc, left);
        while (self.lex.peekKind() == .kw_or) {
            _ = self.lex.nextToken();
            const right = try self.parseAnd();
            errdefer freeAst(self.alloc, right);
            const node = try self.alloc.create(AstNode);
            node.* = .{ .logical_or = .{ left, right } };
            left = node;
        }
        return left;
    }

    // and_expr = not_expr ('AND' not_expr)*
    // Note: 'AND' inside a BETWEEN range is consumed by parsePredicate before
    // we return here, so no ambiguity arises.
    fn parseAnd(self: *Parser) anyerror!*AstNode {
        var left = try self.parseNot();
        // Frees whatever `left` holds when a later step fails.
        errdefer freeAst(self.alloc, left);
        while (self.lex.peekKind() == .kw_and) {
            _ = self.lex.nextToken();
            const right = try self.parseNot();
            errdefer freeAst(self.alloc, right);
            const node = try self.alloc.create(AstNode);
            node.* = .{ .logical_and = .{ left, right } };
            left = node;
        }
        return left;
    }

    // not_expr = 'NOT' not_expr | primary
    fn parseNot(self: *Parser) anyerror!*AstNode {
        if (self.lex.peekKind() == .kw_not) {
            _ = self.lex.nextToken();
            const child = try self.parseNot();
            errdefer freeAst(self.alloc, child);
            const node = try self.alloc.create(AstNode);
            node.* = .{ .logical_not = child };
            return node;
        }
        return self.parsePrimary();
    }

    // primary = '(' expr ')' | predicate
    fn parsePrimary(self: *Parser) anyerror!*AstNode {
        if (self.lex.peekKind() == .lparen) {
            _ = self.lex.nextToken();
            const inner = try self.parseExpr();
            errdefer freeAst(self.alloc, inner);
            if (self.lex.nextToken().kind != .rparen) return error.ParseError;
            return inner;
        }
        return self.parsePredicate();
    }

    // predicate = ComparisonPredicate | BetweenPredicate
    fn parsePredicate(self: *Parser) anyerror!*AstNode {
        const left = try self.parseOperand();

        // BETWEEN / NOT BETWEEN are only valid with a field on the left.
        if (left == .field) {
            if (self.lex.peekKind() == .kw_between) {
                _ = self.lex.nextToken();
                return self.parseBetweenRest(left.field, false);
            }
            if (self.lex.peekKind() == .kw_not) {
                // Two-token lookahead: NOT BETWEEN.
                const saved = self.lex.pos;
                _ = self.lex.nextToken(); // consume NOT
                if (self.lex.peekKind() == .kw_between) {
                    _ = self.lex.nextToken(); // consume BETWEEN
                    return self.parseBetweenRest(left.field, true);
                }
                self.lex.pos = saved; // restore — NOT is not part of this predicate
            }
        }

        const op = try self.parseRelOp();
        const right = try self.parseOperand();
        const node = try self.alloc.create(AstNode);
        node.* = .{ .compare = .{ .left = left, .op = op, .right = right } };
        return node;
    }

    fn parseBetweenRest(self: *Parser, field: []const u8, negated: bool) anyerror!*AstNode {
        const lo = try self.parseOperand();
        if (self.lex.nextToken().kind != .kw_and) return error.ParseError;
        const hi = try self.parseOperand();
        const node = try self.alloc.create(AstNode);
        node.* = .{ .between = .{ .field = field, .negated = negated, .lo = lo, .hi = hi } };
        return node;
    }

    fn parseRelOp(self: *Parser) !RelOp {
        return switch (self.lex.nextToken().kind) {
            .op_eq => .eq,
            .op_ne => .ne,
            .op_lt => .lt,
            .op_le => .le,
            .op_gt => .gt,
            .op_ge => .ge,
            .kw_like => .like,
            else => error.ParseError,
        };
    }

    fn parseOperand(self: *Parser) !Operand {
        const t = self.lex.nextToken();
        return switch (t.kind) {
            .ident => blk: {
                if (self.plan) |plan| plan.add(t.text);
                break :blk .{ .field = t.text };
            },
            .param => blk: {
                // text is "%n" — parse the decimal index after '%'
                const idx = std.fmt.parseInt(u8, t.text[1..], 10) catch return error.ParseError;
                break :blk .{ .param = idx };
            },
            .int => blk: {
                if (std.fmt.parseInt(i64, t.text, 10)) |v| {
                    break :blk .{ .literal = .{ .int = v } };
                } else |err| {
                    if (err == error.Overflow and t.text.len > 0 and t.text[0] != '-') {
                        const u = std.fmt.parseInt(u64, t.text, 10) catch return error.ParseError;
                        break :blk .{ .literal = .{ .uint = u } };
                    }
                    return error.ParseError;
                }
            },
            .float => blk: {
                const f128_val = std.fmt.parseFloat(f128, t.text) catch return error.ParseError;
                const f64_val = std.fmt.parseFloat(f64, t.text) catch return error.ParseError;
                const f32_val = std.fmt.parseFloat(f32, t.text) catch return error.ParseError;
                break :blk .{ .float_literal = .{
                    .f32_val = f32_val,
                    .f64_val = f64_val,
                    .f128_val = f128_val,
                } };
            },
            // Strip the surrounding single quotes.
            .string => blk: {
                const s = if (t.text.len >= 2) t.text[1 .. t.text.len - 1] else "";
                break :blk .{ .literal = .{ .string = s } };
            },
            else => error.ParseError,
        };
    }
};

// ── Evaluator ─────────────────────────────────────────────────────────────────

const EvalError = error{ FieldNotFound, TypeMismatch, ParamOutOfRange };

fn evalNode(node: *const AstNode, acc: FieldAccessor, params: []const []const u8) EvalError!bool {
    return switch (node.*) {
        .compare => |c| evalCompare(c, acc, params),
        .between => |b| evalBetween(b, acc, params),
        .logical_and => |ch| (try evalNode(ch[0], acc, params)) and
            (try evalNode(ch[1], acc, params)),
        .logical_or => |ch| (try evalNode(ch[0], acc, params)) or
            (try evalNode(ch[1], acc, params)),
        .logical_not => |ch| !(try evalNode(ch, acc, params)),
    };
}

const EvalValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float32: f32,
    float: f64,
    float128: f128,
    float_literal: FloatLiteral,

    fn fromFilterValue(v: FilterValue) EvalValue {
        return switch (v) {
            .string => |s| .{ .string = s },
            .int => |i| .{ .int = i },
            .uint => |u| .{ .uint = u },
            .float32 => |f| .{ .float32 = f },
            .float => |f| .{ .float = f },
            .float128 => |f| .{ .float128 = f },
        };
    }

    fn isInt(self: EvalValue) bool {
        return self == .int or self == .uint;
    }
};

fn resolveOperand(op: Operand, acc: FieldAccessor, params: []const []const u8) EvalError!EvalValue {
    return switch (op) {
        .field => |name| EvalValue.fromFilterValue(acc.get(acc.ctx, name) orelse return error.FieldNotFound),
        .param => |idx| blk: {
            if (idx >= params.len) return error.ParamOutOfRange;
            break :blk .{ .string = params[idx] };
        },
        .literal => |v| EvalValue.fromFilterValue(v),
        .float_literal => |s| .{ .float_literal = s },
    };
}

fn evalCompare(c: AstNode.Compare, acc: FieldAccessor, params: []const []const u8) EvalError!bool {
    const lv = try resolveOperand(c.left, acc, params);
    const rv = try resolveOperand(c.right, acc, params);
    return compareValues(lv, c.op, rv);
}

fn evalBetween(b: AstNode.Between, acc: FieldAccessor, params: []const []const u8) EvalError!bool {
    const fv = EvalValue.fromFilterValue(acc.get(acc.ctx, b.field) orelse return error.FieldNotFound);
    const lo = try resolveOperand(b.lo, acc, params);
    const hi = try resolveOperand(b.hi, acc, params);
    // field BETWEEN lo AND hi  ≡  field >= lo AND field <= hi
    const in_range = (try compareValues(fv, .ge, lo)) and (try compareValues(fv, .le, hi));
    return if (b.negated) !in_range else in_range;
}

fn applyOrder(order: std.math.Order, op: RelOp) bool {
    return switch (op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order == .lt or order == .eq,
        .gt => order == .gt,
        .ge => order == .gt or order == .eq,
        .like => unreachable,
    };
}

fn compareFloats(comptime T: type, lf: T, op: RelOp, rf: T) bool {
    return switch (op) {
        .eq => lf == rf,
        .ne => lf != rf,
        .lt => lf < rf,
        .le => lf <= rf,
        .gt => lf > rf,
        .ge => lf >= rf,
        .like => unreachable,
    };
}

fn compareIntValues(left: EvalValue, op: RelOp, right: EvalValue) bool {
    const order: std.math.Order = switch (left) {
        .int => |a| switch (right) {
            .int => |b| std.math.order(a, b),
            .uint => |b| if (a < 0) .lt else std.math.order(@as(u64, @intCast(a)), b),
            else => unreachable,
        },
        .uint => |a| switch (right) {
            .int => |b| if (b < 0) .gt else std.math.order(a, @as(u64, @intCast(b))),
            .uint => |b| std.math.order(a, b),
            else => unreachable,
        },
        else => unreachable,
    };
    return applyOrder(order, op);
}

fn parseIntValue(s: []const u8) ?EvalValue {
    if (std.fmt.parseInt(i64, s, 10)) |v| {
        return .{ .int = v };
    } else |err| {
        if (err == error.Overflow and s.len > 0 and s[0] != '-') {
            const u = std.fmt.parseInt(u64, s, 10) catch return null;
            return .{ .uint = u };
        }
        return null;
    }
}

fn compareValues(left: EvalValue, op: RelOp, right: EvalValue) EvalError!bool {
    if (op == .like) {
        const pattern = switch (right) {
            .string => |s| s,
            else => return error.TypeMismatch,
        };
        const value = switch (left) {
            .string => |s| s,
            else => return error.TypeMismatch,
        };
        return matchLike(pattern, value);
    }

    // 1. Lossless binary128 comparison whenever either side is f128.
    //    f128's 113-bit significand represents every i64, u64, f32, and f64 exactly.
    if (left == .float128 or right == .float128) {
        const lf = asNumeric128(left) orelse return error.TypeMismatch;
        const rf = asNumeric128(right) orelse return error.TypeMismatch;
        return compareFloats(f128, lf, op, rf);
    }

    // 2. Compare at f32 precision when either side is f32 (so 3.14159f matches
    //    the decimal parameter "3.14159" or literal 3.14159).
    if (left == .float32 or right == .float32) {
        const lf = asNumeric32(left) orelse return error.TypeMismatch;
        const rf = asNumeric32(right) orelse return error.TypeMismatch;
        return compareFloats(f32, lf, op, rf);
    }

    // 3. When comparing f64 with a 64-bit integer, promote both to f128 so
    //    neither the f64 nor integers above 2^53 lose precision.
    if ((left == .float and right.isInt()) or (right == .float and left.isInt())) {
        const lf = asNumeric128(left) orelse return error.TypeMismatch;
        const rf = asNumeric128(right) orelse return error.TypeMismatch;
        return compareFloats(f128, lf, op, rf);
    }

    // 4. Compare at f64 precision when either side is f64.
    if (left == .float or right == .float) {
        const lf = asNumeric64(left) orelse return error.TypeMismatch;
        const rf = asNumeric64(right) orelse return error.TypeMismatch;
        return compareFloats(f64, lf, op, rf);
    }

    // 5. Exact 64-bit signed/unsigned integer comparison.
    if (left.isInt() and right.isInt()) {
        return compareIntValues(left, op, right);
    }
    if (left.isInt() and right == .string) {
        if (parseIntValue(right.string)) |rv| return compareIntValues(left, op, rv);
        const lf = asNumeric128(left) orelse return error.TypeMismatch;
        const rf = asNumeric128(right) orelse return error.TypeMismatch;
        return compareFloats(f128, lf, op, rf);
    }
    if (right.isInt() and left == .string) {
        if (parseIntValue(left.string)) |lv| return compareIntValues(lv, op, right);
        const lf = asNumeric128(left) orelse return error.TypeMismatch;
        const rf = asNumeric128(right) orelse return error.TypeMismatch;
        return compareFloats(f128, lf, op, rf);
    }

    // 6. Float literal against integer, string, or another float literal.
    if (left == .float_literal or right == .float_literal) {
        const lf = asNumeric128(left) orelse return error.TypeMismatch;
        const rf = asNumeric128(right) orelse return error.TypeMismatch;
        return compareFloats(f128, lf, op, rf);
    }

    // 7. String comparison (UTF-8 byte order).
    const ls = asString(left) orelse return error.TypeMismatch;
    const rs = asString(right) orelse return error.TypeMismatch;
    return applyOrder(std.mem.order(u8, ls, rs), op);
}

fn asNumeric128(v: EvalValue) ?f128 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .uint => |u| @floatFromInt(u),
        .float32 => |f| @floatCast(f),
        .float => |f| @floatCast(f),
        .float128 => |f| f,
        .float_literal => |fl| fl.f128_val,
        .string => |s| std.fmt.parseFloat(f128, s) catch null,
    };
}

/// Coerce an EvalValue to f64 for numeric comparison (called only after
/// f128, f32, and f64-vs-int/uint cases have already been handled).
fn asNumeric64(v: EvalValue) ?f64 {
    return switch (v) {
        .float => |f| f,
        .float_literal => |fl| fl.f64_val,
        .string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => unreachable,
    };
}

/// Coerce an EvalValue to f32 for numeric comparison (called only after
/// f128 has already been handled).
fn asNumeric32(v: EvalValue) ?f32 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .uint => |u| @floatFromInt(u),
        .float32 => |f| f,
        .float => |f| @floatCast(f),
        .float_literal => |fl| fl.f32_val,
        .string => |s| std.fmt.parseFloat(f32, s) catch null,
        .float128 => unreachable,
    };
}

fn asString(v: EvalValue) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Byte length of the next valid UTF-8 codepoint at `s[0..]`, or 1 if `s`
/// does not begin with a valid UTF-8 sequence.
fn nextUtf8CharLen(s: []const u8) usize {
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return 1;
    if (len > s.len) return 1;
    _ = std.unicode.utf8Decode(s[0..len]) catch return 1;
    return len;
}

/// SQL LIKE pattern matching.  `%` matches any sequence of characters;
/// `_` matches exactly one UTF-8 codepoint (or one byte if invalid UTF-8).
/// Case-sensitive.
fn matchLike(pattern: []const u8, value: []const u8) bool {
    if (pattern.len == 0) return value.len == 0;
    if (pattern[0] == '%') {
        // `%` at end of pattern matches the rest of value.
        if (pattern.len == 1) return true;
        // Try matching remainder of pattern at every UTF-8 character boundary.
        var i: usize = 0;
        while (true) {
            if (matchLike(pattern[1..], value[i..])) return true;
            if (i == value.len) return false;
            i += nextUtf8CharLen(value[i..]);
        }
    }
    if (value.len == 0) return false;
    if (pattern[0] == '_') {
        return matchLike(pattern[1..], value[nextUtf8CharLen(value)..]);
    }
    if (pattern[0] == value[0]) {
        return matchLike(pattern[1..], value[1..]);
    }
    return false;
}
