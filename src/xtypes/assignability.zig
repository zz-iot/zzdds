//! Whether a DataReader's type is assignable from a DataWriter's
//! (DDS-XTypes 1.3 §7.2.4), judged on their minimal TypeObjects, which may
//! come from different places: the local registry, or what a TypeLookup
//! client fetched.
//!
//! Types that are equivalent (§7.3.4.7: the same minimal identifier) are
//! assignable without looking further. Otherwise the rules of §7.2.4.4 apply,
//! with aliases resolved, base types expanded into their derived types, and
//! member names compared by their minimal name hashes. A pair of types
//! already being checked is taken to be assignable, which ends recursion
//! through strongly connected components.
//!
//! Not judged, as minimal TypeObjects can't say:
//! - @ignore_literal_names, so enumerations always compare literal names;
//! - @non_serialized members, which minimal TypeObjects don't mark.
//!
//! Stricter than §7.2.4.4: enumerations must have the same bit bound, as
//! their serialized size follows it; bitsets must be equivalent; the key
//! member rules apply to a member that is a key on either side.
//!
//! Each decision is bounded in depth and in work, so types from a peer can't
//! exhaust the stack or the CPU: past either limit, it fails with Invalid.

const std = @import("std");
const wire = @import("wire.zig");
const to = @import("type_object.zig");

const TypeKey = wire.TypeKey;
const TypeRef = to.TypeRef;
const Type = to.Type;
const Member = to.Member;
const Case = to.Case;
const Extensibility = to.Extensibility;

/// Where the TypeObjects of one side's types come from.
pub const Source = struct {
    ctx: *const anyopaque,
    /// The minimal TypeObject of `key`, from its DHEADER, or null.
    objectFn: *const fn (ctx: *const anyopaque, key: TypeKey) ?[]const u8,

    pub fn object(self: Source, key: TypeKey) ?[]const u8 {
        return self.objectFn(self.ctx, key);
    }
};

/// TypeConsistencyEnforcementQosPolicy's assignability settings
/// (1.3 §7.6.3.4.1), at their defaults, and the data representation.
pub const Options = struct {
    ignore_sequence_bounds: bool = true,
    ignore_string_bounds: bool = true,
    ignore_member_names: bool = false,
    prevent_type_widening: bool = false,
    /// Appendable types are delimited only in encoding version 2 (§7.2.4.2).
    encoding_version_2: bool = true,
};

pub const Error = error{
    /// A TypeObject a decision needs is not in its side's source.
    Unresolved,
    /// A TypeObject that doesn't decode, or types beyond the limits below.
    Invalid,
    OutOfMemory,
};

/// The most work one decision does: a unit is a pair of types compared, a
/// member, case, label or literal looked at, or a byte of TypeObject decoded.
const max_work = 1 << 22;
/// The deepest nesting of types one decision follows. Each level takes up
/// to about 8 KB of stack: decide on a thread with 1 MB or more to spare.
const max_depth = 128;
/// The longest chain of aliases, or of base types, followed.
const max_chain = 64;

/// Whether `reader_type` is-assignable-from `writer_type`.
pub fn isAssignable(gpa: std.mem.Allocator, reader: Source, reader_type: TypeKey, writer: Source, writer_type: TypeKey, opts: Options) Error!bool {
    if (reader_type.eql(writer_type)) return true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var c: Checker = .{ .alloc = arena.allocator(), .sides = .{ .{ .source = reader }, .{ .source = writer } }, .opts = opts };
    return c.assignable(.{ .key = reader_type }, .{ .key = writer_type }, .top);
}

/// Which key rules apply to a pair of aggregated types: all of them, at the
/// topic type; none, for KeyErased member types; or those of KeyHolder
/// types, for key members.
const Mode = enum { top, erased, key_holder };

/// Hashes TypeKeys for hash maps.
pub const KeyContext = struct {
    pub fn hash(_: KeyContext, k: TypeKey) u32 {
        return hashKey(std.hash.Wyhash.init(0), k);
    }
    pub fn eql(_: KeyContext, a: TypeKey, b: TypeKey, _: usize) bool {
        return a.eql(b);
    }
};

fn hashKey(seed: std.hash.Wyhash, k: TypeKey) u32 {
    var h = seed;
    switch (k) {
        .hash => |x| h.update(&x),
        .scc => |s| {
            h.update(&.{s.kind});
            h.update(&s.hash);
            h.update(std.mem.asBytes(&s.length));
            h.update(std.mem.asBytes(&s.index));
        },
    }
    return @truncate(h.final());
}

/// Side 0 is the reader's (T1), side 1 the writer's (T2).
const Side = struct {
    source: Source,
    decoded: std.ArrayHashMapUnmanaged(TypeKey, *const Type, KeyContext, true) = .empty,
    /// Structures' members with their bases', by key.
    expanded: std.ArrayHashMapUnmanaged(TypeKey, []const Member, KeyContext, true) = .empty,
};

const Pair = struct {
    t1: TypeKey,
    t2: TypeKey,
    mode: Mode,

    const Context = struct {
        pub fn hash(_: Context, p: Pair) u32 {
            var h = std.hash.Wyhash.init(@backingInt(p.mode));
            h.update(std.mem.asBytes(&hashKey(std.hash.Wyhash.init(1), p.t1)));
            return hashKey(h, p.t2);
        }
        pub fn eql(_: Context, a: Pair, b: Pair, _: usize) bool {
            return a.mode == b.mode and a.t1.eql(b.t1) and a.t2.eql(b.t2);
        }
    };
};

/// A type with aliases resolved: described in place, or with a TypeObject.
const Resolved = struct {
    ref: TypeRef,
    key: ?TypeKey = null,
    type: ?*const Type = null,

    const Kind = enum { primitive, string, sequence, array, map, structure, union_, enumeration, bitmask, bitset };

    fn kind(self: Resolved) Kind {
        if (self.type) |t| return switch (t.*) {
            .alias => unreachable,
            .structure => .structure,
            .union_ => .union_,
            .enumeration => .enumeration,
            .bitmask => .bitmask,
            .bitset => .bitset,
            .sequence => .sequence,
            .array => .array,
            .map => .map,
        };
        return switch (self.ref) {
            .primitive => .primitive,
            .string => .string,
            .sequence => .sequence,
            .array => .array,
            .map => .map,
            .key => unreachable,
        };
    }

    fn sequence(self: Resolved) TypeRef.Sequence {
        return if (self.type) |t| t.sequence else self.ref.sequence;
    }

    fn array(self: Resolved) TypeRef.Array {
        return if (self.type) |t| t.array else self.ref.array;
    }

    fn map(self: Resolved) TypeRef.Map {
        return if (self.type) |t| t.map else self.ref.map;
    }
};

const Checker = struct {
    alloc: std.mem.Allocator,
    sides: [2]Side,
    opts: Options,
    /// Decided pairs, and (null) those being decided. A pair being decided
    /// counts as assignable, and what depends on it is decided on that
    /// assumption: sound only within one decision, whose result is the
    /// conjunction of every check it makes.
    memo: std.ArrayHashMapUnmanaged(Pair, ?bool, Pair.Context, true) = .empty,
    work: usize = 0,
    budget: usize = max_work,
    depth: usize = 0,

    fn charge(self: *Checker, units: usize) Error!void {
        self.work +|= units;
        if (self.work > self.budget) return error.Invalid;
    }

    fn decode(self: *Checker, side: u1, key: TypeKey) Error!*const Type {
        const s = &self.sides[side];
        if (s.decoded.get(key)) |t| return t;
        const bytes = s.source.object(key) orelse return error.Unresolved;
        try self.charge(bytes.len);
        const t = try self.alloc.create(Type);
        t.* = to.decodeObject(self.alloc, bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Invalid,
        };
        try s.decoded.put(self.alloc, key, t);
        return t;
    }

    fn resolve(self: *Checker, side: u1, ref: TypeRef) Error!Resolved {
        var r = ref;
        for (0..max_chain) |_| {
            const key = switch (r) {
                .key => |k| k,
                else => return .{ .ref = r },
            };
            const t = try self.decode(side, key);
            switch (t.*) {
                .alias => |target| r = target,
                else => return .{ .ref = r, .key = key, .type = t },
            }
        }
        return error.Invalid;
    }

    /// T1 (`r1`, the reader's) is-assignable-from T2 (`r2`, the writer's).
    fn assignable(self: *Checker, r1: TypeRef, r2: TypeRef, mode: Mode) Error!bool {
        try self.charge(1);
        if (self.depth == max_depth) return error.Invalid;
        if (r1 == .key and r2 == .key and r1.key.eql(r2.key)) return true;
        self.depth += 1;
        defer self.depth -= 1;
        const a = try self.resolve(0, r1);
        const b = try self.resolve(1, r2);
        const k1 = a.key orelse return self.compare(a, b, mode);
        const k2 = b.key orelse return self.compare(a, b, mode);
        if (k1.eql(k2)) return true;
        const pair: Pair = .{ .t1 = k1, .t2 = k2, .mode = mode };
        const gop = try self.memo.getOrPut(self.alloc, pair);
        if (gop.found_existing) return gop.value_ptr.* orelse true;
        gop.value_ptr.* = null;
        const result = try self.compare(a, b, mode);
        self.memo.getPtr(pair).?.* = result;
        return result;
    }

    /// Strongly assignable (§7.2.4.3): equivalent, or assignable from a
    /// delimited type.
    fn strongly(self: *Checker, r1: TypeRef, r2: TypeRef) Error!bool {
        if (try self.equivalent(r1, r2, 0)) return true;
        const b = try self.resolve(1, r2);
        return try self.assignable(r1, r2, .erased) and try self.delimited(1, b, 0);
    }

    /// Whether two types are the same, aliases resolved: equivalent types
    /// (§7.3.4.7, §7.2.4.4.3).
    fn equivalent(self: *Checker, a: TypeRef, b: TypeRef, depth: usize) Error!bool {
        try self.charge(1);
        if (depth > max_chain) return error.Invalid;
        // Equal keys name the same TypeObject: neither side need have it.
        if (a == .key and b == .key and a.key.eql(b.key)) return true;
        const ra = try self.resolve(0, a);
        const rb = try self.resolve(1, b);
        if (ra.key) |k| return rb.key != null and rb.key.?.eql(k);
        if (rb.key != null) return false;
        const x = ra.ref;
        const y = rb.ref;
        return switch (x) {
            .primitive => |p| y == .primitive and y.primitive == p,
            .string => |t| y == .string and y.string.wide == t.wide and y.string.bound == t.bound,
            .sequence => |t| y == .sequence and y.sequence.bound == t.bound and
                try self.equivalent(t.element.*, y.sequence.element.*, depth + 1),
            .array => |t| y == .array and std.mem.eql(u32, t.dims, y.array.dims) and
                try self.equivalent(t.element.*, y.array.element.*, depth + 1),
            .map => |t| y == .map and y.map.bound == t.bound and
                try self.equivalent(t.key.*, y.map.key.*, depth + 1) and
                try self.equivalent(t.element.*, y.map.element.*, depth + 1),
            .key => unreachable,
        };
    }

    /// Whether a type is delimited (§7.2.4.2).
    fn delimited(self: *Checker, side: u1, t: Resolved, depth: usize) Error!bool {
        try self.charge(1);
        if (depth > max_chain) return error.Invalid;
        return switch (t.kind()) {
            .primitive, .string, .enumeration, .bitmask => true,
            .sequence => self.delimited(side, try self.resolve(side, t.sequence().element.*), depth + 1),
            .array => self.delimited(side, try self.resolve(side, t.array().element.*), depth + 1),
            .map => try self.delimited(side, try self.resolve(side, t.map().key.*), depth + 1) and
                try self.delimited(side, try self.resolve(side, t.map().element.*), depth + 1),
            .structure => self.extensibilityDelimited(t.type.?.structure.extensibility),
            .union_ => self.extensibilityDelimited(t.type.?.union_.extensibility),
            .bitset => false,
        };
    }

    fn extensibilityDelimited(self: *const Checker, ext: Extensibility) bool {
        return switch (ext) {
            .final => false,
            .appendable => self.opts.encoding_version_2,
            .mutable => true,
        };
    }

    fn compare(self: *Checker, a: Resolved, b: Resolved, mode: Mode) Error!bool {
        const ka = a.kind();
        const kb = b.kind();
        // Unsigned integers and bitmasks of the same size (Tables 15, 18).
        if (ka == .primitive and kb == .bitmask) return uintHoldsBitmask(a.ref.primitive, b.type.?.bitmask.bit_bound);
        if (ka == .bitmask and kb == .primitive) return uintHoldsBitmask(b.ref.primitive, a.type.?.bitmask.bit_bound);
        if (ka != kb) return false;
        switch (ka) {
            .primitive => return a.ref.primitive == b.ref.primitive,
            .string => {
                const s1 = a.ref.string;
                const s2 = b.ref.string;
                if (s1.wide != s2.wide) return false;
                return self.opts.ignore_string_bounds or boundHolds(s1.bound, s2.bound);
            },
            .sequence => {
                const s1 = a.sequence();
                const s2 = b.sequence();
                if (!self.opts.ignore_sequence_bounds and !boundHolds(s1.bound, s2.bound)) return false;
                return self.strongly(s1.element.*, s2.element.*);
            },
            .array => {
                const x1 = a.array();
                const x2 = b.array();
                if (!std.mem.eql(u32, x1.dims, x2.dims)) return false;
                return self.strongly(x1.element.*, x2.element.*);
            },
            .map => {
                const m1 = a.map();
                const m2 = b.map();
                return try self.strongly(m1.key.*, m2.key.*) and try self.strongly(m1.element.*, m2.element.*);
            },
            .enumeration => return self.enumAssignable(a.type.?.enumeration, b.type.?.enumeration),
            .bitmask => return a.type.?.bitmask.bit_bound == b.type.?.bitmask.bit_bound,
            .structure => return self.structAssignable(a, b, mode),
            .union_ => {
                const v1 = &a.type.?.union_;
                const v2 = &b.type.?.union_;
                // A key holder's union was compared KeyErased already, as
                // the member it holds.
                if (mode == .key_holder) return self.unionKeyAssignable(v1, v2);
                return self.unionAssignable(v1, v2, mode);
            },
            // Equivalent bitsets were taken above.
            .bitset => return false,
        }
    }

    /// A structure's members with its bases' first (§7.2.4.4.8: "expanded").
    fn expand(self: *Checker, side: u1, key: TypeKey, s: *const Type.Structure) Error![]const Member {
        if (s.base == null) return s.members;
        if (self.sides[side].expanded.get(key)) |m| return m;
        var chain: [max_chain]*const Type.Structure = undefined;
        var n: usize = 0;
        var total: usize = 0;
        var cur = s;
        while (true) {
            if (n == max_chain) return error.Invalid;
            chain[n] = cur;
            n += 1;
            total += cur.members.len;
            const base = cur.base orelse break;
            const r = try self.resolve(side, base);
            if (r.kind() != .structure) return error.Invalid;
            cur = &r.type.?.structure;
        }
        // Copies cost more than the members' bytes in.
        try self.charge(total *| 16);
        const out = try self.alloc.alloc(Member, total);
        var at: usize = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            @memcpy(out[at..][0..chain[i].members.len], chain[i].members);
            at += chain[i].members.len;
        }
        try self.sides[side].expanded.put(self.alloc, key, out);
        return out;
    }

    fn structAssignable(self: *Checker, a: Resolved, b: Resolved, mode: Mode) Error!bool {
        const s1 = &a.type.?.structure;
        const s2 = &b.type.?.structure;
        if (s1.extensibility != s2.extensibility) return false;
        var m1 = try self.expand(0, a.key.?, s1);
        var m2 = try self.expand(1, b.key.?, s2);
        // Key flags as this mode sees them: KeyHolder(T) keeps only key
        // members, or makes every member a key when none is (§7.2.2.4.7).
        var all_keys = [2]bool{ false, false };
        if (mode == .key_holder) {
            m1 = try self.keyHolder(m1, &all_keys[0]);
            m2 = try self.keyHolder(m2, &all_keys[1]);
        }
        const keys = mode != .erased;
        const ix1 = try self.index(m1);
        const ix2 = try self.index(m2);

        if (!self.opts.ignore_member_names) {
            for (m1) |x| if (!ix2.agrees(m2, x.id, x.name_hash)) return false;
        }

        var common = false;
        for (m2) |y| {
            const x = ix1.byId(m1, y.id) orelse {
                // A member T1 lacks: allowed unless it must be understood, is
                // a key, or would widen T1.
                if (y.flags & to.IS_OPTIONAL == 0 and
                    (y.flags & to.IS_MUST_UNDERSTAND != 0 or self.opts.prevent_type_widening)) return false;
                if (keys and isKey(y, all_keys[1])) return false;
                continue;
            };
            common = true;
            if (s1.extensibility == .mutable and !try self.assignable(x.type, y.type, .erased)) return false;
            if (keys and (isKey(x, all_keys[0]) or isKey(y, all_keys[1]))) {
                if (!try self.keyMemberAssignable(x.type, y.type)) return false;
            }
        }
        if (!common) return false;
        for (m1) |x| {
            if (ix2.byId(m2, x.id) != null) continue;
            if (x.flags & to.IS_OPTIONAL == 0 and x.flags & to.IS_MUST_UNDERSTAND != 0) return false;
            if (keys and isKey(x, all_keys[0])) return false;
        }

        switch (s1.extensibility) {
            .mutable => {},
            .appendable, .final => {
                if (s1.extensibility == .final and m1.len != m2.len) return false;
                for (m1[0..@min(m1.len, m2.len)], m2[0..@min(m1.len, m2.len)]) |x, y| {
                    if (x.id != y.id or (x.flags & to.IS_OPTIONAL) != (y.flags & to.IS_OPTIONAL)) return false;
                    if (!try self.strongly(x.type, y.type)) return false;
                }
            },
        }
        return true;
    }

    fn keyHolder(self: *Checker, members: []const Member, all_keys: *bool) Error![]const Member {
        var n: usize = 0;
        for (members) |m| {
            if (m.flags & to.IS_KEY != 0) n += 1;
        }
        if (n == 0) {
            all_keys.* = true;
            return members;
        }
        const out = try self.alloc.alloc(Member, n);
        var i: usize = 0;
        for (members) |m| {
            if (m.flags & to.IS_KEY == 0) continue;
            out[i] = m;
            i += 1;
        }
        return out;
    }

    /// The rules for a key member's type beyond assignability (§7.2.4.4.8):
    /// key values T2 can hold, T1 must hold too.
    fn keyMemberAssignable(self: *Checker, r1: TypeRef, r2: TypeRef) Error!bool {
        // Equal keys name the same TypeObject: neither side need have it.
        if (r1 == .key and r2 == .key and r1.key.eql(r2.key)) return true;
        const a = try self.resolve(0, r1);
        const b = try self.resolve(1, r2);
        if (a.key != null and b.key != null and a.key.?.eql(b.key.?)) return true;
        const ka = a.kind();
        if (ka != b.kind()) return true; // the member check decides
        return switch (ka) {
            .string => boundHolds(a.ref.string.bound, b.ref.string.bound),
            .sequence => boundHolds(a.sequence().bound, b.sequence().bound),
            .map => boundHolds(a.map().bound, b.map().bound),
            .enumeration => self.literalsContained(a.type.?.enumeration, b.type.?.enumeration),
            .structure, .union_ => self.assignable(r1, r2, .key_holder),
            else => true,
        };
    }

    /// A union key member: every discriminator value that selects a member
    /// of T2's selects one of T1's whose key holder is assignable from it.
    /// KeyHolder of a union keyed on its discriminator is the discriminator.
    fn unionKeyAssignable(self: *Checker, v1: *const Type.Union, v2: *const Type.Union) Error!bool {
        const keyed = v2.discriminator_flags & to.IS_KEY != 0;
        if ((v1.discriminator_flags & to.IS_KEY != 0) != keyed) return false;
        if (keyed) return self.keyMemberAssignable(v1.discriminator, v2.discriminator);
        const l1 = try self.labels(v1.cases);
        const l2 = try self.labels(v2.cases);
        const d1 = defaultCase(v1.cases);
        const d2 = defaultCase(v2.cases);
        for (v2.cases) |y| for (y.labels) |l| {
            const x = l1.caseOf(v1.cases, l) orelse d1 orelse return false;
            if (!try self.assignable(x.type, y.type, .key_holder)) return false;
        };
        const y = d2 orelse return true;
        // Values no label of T2's names.
        for (v1.cases) |x| for (x.labels) |l| {
            if (l2.caseOf(v2.cases, l) != null) continue;
            if (!try self.assignable(x.type, y.type, .key_holder)) return false;
        };
        const x = d1 orelse return self.labelsCoverAll(v1, l1);
        return self.assignable(x.type, y.type, .key_holder);
    }

    /// Whether a union's labels name every value of its discriminator: only
    /// possible for booleans and enumerations.
    fn labelsCoverAll(self: *Checker, v: *const Type.Union, l: Labels) Error!bool {
        const d = try self.resolve(0, v.discriminator);
        switch (d.kind()) {
            .primitive => return d.ref.primitive == to.TK_BOOLEAN and l.map.contains(0) and l.map.contains(1),
            .enumeration => {
                const e = d.type.?.enumeration;
                try self.charge(e.literals.len);
                for (e.literals) |lit| if (!l.map.contains(lit.value)) return false;
                return true;
            },
            else => return false,
        }
    }

    fn unionAssignable(self: *Checker, v1: *const Type.Union, v2: *const Type.Union, mode: Mode) Error!bool {
        if (v1.extensibility != v2.extensibility) return false;
        if (!try self.strongly(v1.discriminator, v2.discriminator)) return false;
        // KeyErased(T) takes the key off the discriminator (§7.2.2.4.6); a
        // key holder's is checked by unionKeyAssignable.
        if (mode == .top and (v1.discriminator_flags & to.IS_KEY) != (v2.discriminator_flags & to.IS_KEY)) return false;

        const ix2 = try self.index(v2.cases);
        if (!self.opts.ignore_member_names) {
            for (v1.cases) |x| if (!ix2.agrees(v2.cases, x.id, x.name_hash)) return false;
        }
        const l1 = try self.labels(v1.cases);
        const l2 = try self.labels(v2.cases);
        const d1 = defaultCase(v1.cases);
        const d2 = defaultCase(v2.cases);
        for (v2.cases) |y| for (y.labels) |l| {
            const x = l1.caseOf(v1.cases, l) orelse d1 orelse continue;
            if (!try self.assignable(x.type, y.type, .erased)) return false;
        };
        if (d2) |y| for (v1.cases) |x| for (x.labels) |l| {
            if (l2.caseOf(v2.cases, l) != null) continue;
            if (!try self.assignable(x.type, y.type, .erased)) return false;
        };
        if (d1 != null and d2 != null and !try self.assignable(d1.?.type, d2.?.type, .erased)) return false;

        var common = false;
        for (v1.cases) |x| for (x.labels) |l| {
            if (l2.map.contains(l)) common = true else if (v1.extensibility == .final) return false;
        };
        if (v1.extensibility == .final) {
            // The same labels, and a default on both sides or neither.
            return (d1 == null) == (d2 == null) and l1.map.count() == l2.map.count();
        }
        return common;
    }

    /// Table 18. 1.3 leaves EnumTypeFlag unused, so a sender may give no
    /// extensibility: one side's then stands for both.
    fn enumAssignable(self: *Checker, e1: Type.Enumeration, e2: Type.Enumeration) Error!bool {
        if (e1.bit_bound != e2.bit_bound) return false;
        if (e1.extensibility != null and e2.extensibility != null and e1.extensibility != e2.extensibility) return false;
        const ix2 = try self.index(e2.literals);
        for (e1.literals) |x| if (!ix2.agrees(e2.literals, @bitCast(x.value), x.name_hash)) return false;
        if ((e1.extensibility orelse e2.extensibility) == .final) {
            return e1.literals.len == e2.literals.len and try self.literalsContained(e1, e2);
        }
        return true;
    }

    /// Every literal of `e2` is one of `e1`'s, by value and name.
    fn literalsContained(self: *Checker, e1: Type.Enumeration, e2: Type.Enumeration) Error!bool {
        const ix1 = try self.index(e1.literals);
        for (e2.literals) |y| {
            const x = ix1.byId(e1.literals, @bitCast(y.value)) orelse return false;
            if (!std.mem.eql(u8, &x.name_hash, &y.name_hash)) return false;
        }
        return true;
    }

    /// Members, cases or literals by id (a literal's value), which doesn't
    /// repeat within one type, and by name hash, which may: distinct names
    /// can share a 4-byte hash.
    fn index(self: *Checker, items: anytype) Error!Index {
        try self.charge(items.len *| 16);
        var ix: Index = .{};
        try ix.by_id.ensureTotalCapacity(self.alloc, @intCast(items.len));
        try ix.by_name.ensureTotalCapacity(self.alloc, @intCast(items.len));
        for (items, 0..) |it, i| {
            const at: u32 = @intCast(i);
            if (ix.by_id.fetchPutAssumeCapacity(idOf(it), at) != null) return error.Invalid;
            const gop = ix.by_name.getOrPutAssumeCapacity(it.name_hash);
            gop.value_ptr.* = if (gop.found_existing) Index.ambiguous else at;
        }
        return ix;
    }

    /// A union's cases by label; no label selects two cases.
    fn labels(self: *Checker, cases: []const Case) Error!Labels {
        var n: usize = 0;
        for (cases) |c| n += c.labels.len;
        try self.charge(n *| 16);
        var l: Labels = .{};
        try l.map.ensureTotalCapacity(self.alloc, @intCast(n));
        for (cases, 0..) |c, i| for (c.labels) |label| {
            if (l.map.fetchPutAssumeCapacity(label, @intCast(i)) != null) return error.Invalid;
        };
        return l;
    }
};

const Index = struct {
    by_id: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    by_name: std.AutoHashMapUnmanaged([4]u8, u32) = .empty,

    /// A name hash several items share.
    const ambiguous = std.math.maxInt(u32);

    fn byId(self: Index, items: anytype, id: u32) ?@typeInfo(@TypeOf(items)).pointer.child {
        return items[self.by_id.get(id) orelse return null];
    }

    /// Whether the item with `id`, if any, has `name`, and the item with
    /// `name`, if any and if only one, has `id`.
    fn agrees(self: Index, items: anytype, id: u32, name: [4]u8) bool {
        if (self.by_id.get(id)) |j| if (!std.mem.eql(u8, &items[j].name_hash, &name)) return false;
        if (self.by_name.get(name)) |j| if (j != ambiguous and idOf(items[j]) != id) return false;
        return true;
    }
};

const Labels = struct {
    map: std.AutoHashMapUnmanaged(i32, u32) = .empty,

    fn caseOf(self: Labels, cases: []const Case, label: i32) ?Case {
        return cases[self.map.get(label) orelse return null];
    }
};

fn idOf(item: anytype) u32 {
    return if (@TypeOf(item) == to.Literal) @bitCast(item.value) else item.id;
}

fn isKey(m: Member, all_keys: bool) bool {
    return all_keys or m.flags & to.IS_KEY != 0;
}

fn defaultCase(cases: []const Case) ?Case {
    for (cases) |c| if (c.flags & to.IS_DEFAULT != 0) return c;
    return null;
}

/// A bound of `b1` holds every value of one of `b2`; 0 is unbounded.
fn boundHolds(b1: u32, b2: u32) bool {
    if (b1 == 0) return true;
    return b2 != 0 and b1 >= b2;
}

/// Table 15 and 18: an unsigned integer and a bitmask of the same size.
fn uintHoldsBitmask(primitive: u8, bit_bound: u16) bool {
    return switch (primitive) {
        to.TK_UINT8 => bit_bound >= 1 and bit_bound <= 8,
        to.TK_UINT16 => bit_bound >= 9 and bit_bound <= 16,
        to.TK_UINT32 => bit_bound >= 17 and bit_bound <= 32,
        to.TK_UINT64 => bit_bound >= 33 and bit_bound <= 64,
        else => false,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const Writer = wire.Writer;

fn testKey(n: u16) TypeKey {
    var h: [15]u8 = @splat(0);
    h[0] = wire.EK_MINIMAL;
    h[1] = @truncate(n);
    h[2] = @truncate(n >> 8);
    return .{ .hash = h };
}

/// TypeObjects by key, built by hand.
const Objects = struct {
    keys: std.ArrayList(TypeKey) = .empty,
    bytes: std.ArrayList([]const u8) = .empty,

    fn source(self: *const Objects) Source {
        return .{ .ctx = self, .objectFn = get };
    }

    fn get(ctx: *const anyopaque, key: TypeKey) ?[]const u8 {
        const self: *const Objects = @ptrCast(@alignCast(ctx));
        for (self.keys.items, self.bytes.items) |k, b| if (k.eql(key)) return b;
        return null;
    }

    fn add(self: *Objects, a: std.mem.Allocator, key: TypeKey, bytes: []const u8) !void {
        try self.keys.append(a, key);
        try self.bytes.append(a, bytes);
    }
};

fn writeU16(w: *Writer, a: std.mem.Allocator, v: u16) !void {
    try w.alignTo(a, 2);
    try w.bytes(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, v)));
}

const TestMember = struct {
    id: u32,
    ref: union(enum) { primitive: u8, sequence_of: TypeKey, key: TypeKey },
    flags: u16 = 0,
    /// The id's bytes when null.
    name: ?[4]u8 = null,
};

fn structObject(a: std.mem.Allocator, base: ?TypeKey, members: []const TestMember) ![]const u8 {
    var w: Writer = .{};
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.u8_(a, to.TK_STRUCTURE);
    try writeU16(&w, a, to.IS_APPENDABLE);
    const header = try w.reserve(a);
    if (base) |b| try wire.writeIdentifier(&w, a, b) else try w.u8_(a, to.TK_NONE);
    w.patch(header);
    const seq = try w.reserve(a);
    try w.u32_(a, @intCast(members.len));
    for (members) |m| {
        const me = try w.reserve(a);
        try w.u32_(a, m.id);
        try writeU16(&w, a, m.flags);
        switch (m.ref) {
            .primitive => |p| try w.u8_(a, p),
            .key => |k| try wire.writeIdentifier(&w, a, k),
            .sequence_of => |k| {
                try w.u8_(a, 0x80); // TI_PLAIN_SEQUENCE_SMALL
                try w.u8_(a, wire.EK_MINIMAL);
                try writeU16(&w, a, 1);
                try w.u8_(a, 0);
                try wire.writeIdentifier(&w, a, k);
            },
        }
        try w.bytes(a, &(m.name orelse std.mem.toBytes(m.id))); // name hash
        w.patch(me);
    }
    w.patch(seq);
    w.patch(dh);
    return w.buf.items;
}

fn aliasObject(a: std.mem.Allocator, target: TypeKey) ![]const u8 {
    var w: Writer = .{};
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.u8_(a, to.TK_ALIAS);
    try writeU16(&w, a, 0);
    w.patch(try w.reserve(a));
    const body = try w.reserve(a);
    try writeU16(&w, a, 0);
    try wire.writeIdentifier(&w, a, target);
    w.patch(body);
    w.patch(dh);
    return w.buf.items;
}

const long: u8 = 0x04;

test "alias and base cycles fail as invalid" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var objs: Objects = .{};
    try objs.add(a, testKey(1), try aliasObject(a, testKey(1)));
    try objs.add(a, testKey(2), try structObject(a, testKey(2), &.{.{ .id = 0, .ref = .{ .primitive = long } }}));
    try objs.add(a, testKey(3), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .primitive = long } }}));
    try testing.expectError(error.Invalid, isAssignable(testing.allocator, objs.source(), testKey(1), objs.source(), testKey(3), .{}));
    try testing.expectError(error.Invalid, isAssignable(testing.allocator, objs.source(), testKey(2), objs.source(), testKey(3), .{}));
}

test "deep and wide types fail as invalid rather than exhaust stack or time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A recursive reader against a writer chain of distinct types.
    var objs: Objects = .{};
    const reader = testKey(0);
    try objs.add(a, reader, try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .primitive = long } },
        .{ .id = 1, .ref = .{ .sequence_of = reader } },
    }));
    const levels = 300;
    for (1..levels) |i| try objs.add(a, testKey(@intCast(i)), try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .primitive = long } },
        .{ .id = 1, .ref = .{ .sequence_of = testKey(@intCast(i + 1)) } },
    }));
    try objs.add(a, testKey(levels), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .primitive = long } }}));
    try testing.expectError(error.Invalid, isAssignable(testing.allocator, objs.source(), reader, objs.source(), testKey(1), .{}));
    // A short chain decides.
    try testing.expect(try isAssignable(testing.allocator, objs.source(), reader, objs.source(), testKey(levels - 10), .{}));

    // Wide structures are compared in linear time, within the budget, and
    // fail as invalid past it.
    const n = 20000;
    const wide = try a.alloc(TestMember, n);
    for (wide, 0..) |*m, i| m.* = .{ .id = @intCast(i), .ref = .{ .primitive = long } };
    var big: Objects = .{};
    try big.add(a, testKey(1), try structObject(a, null, wide));
    wide[n - 1].ref = .{ .primitive = 0x05 };
    try big.add(a, testKey(2), try structObject(a, null, wide));
    try testing.expect(!try isAssignable(testing.allocator, big.source(), testKey(1), big.source(), testKey(2), .{}));
    var c = testChecker(a, big.source());
    c.budget = n;
    try testing.expectError(error.Invalid, c.assignable(.{ .key = testKey(1) }, .{ .key = testKey(2) }, .top));
}

fn testChecker(a: std.mem.Allocator, source: Source) Checker {
    return .{ .alloc = a, .sides = .{ .{ .source = source }, .{ .source = source } }, .opts = .{} };
}

test "an enumeration without extensibility takes the other side's" {
    const lit = [_]to.Literal{ .{ .value = 0, .flags = 0, .name_hash = .{ 1, 0, 0, 0 } }, .{ .value = 1, .flags = 0, .name_hash = .{ 2, 0, 0, 0 } } };
    const unset: Type.Enumeration = .{ .extensibility = null, .bit_bound = 32, .literals = &lit };
    const final: Type.Enumeration = .{ .extensibility = .final, .bit_bound = 32, .literals = lit[0..1] };
    const appendable: Type.Enumeration = .{ .extensibility = .appendable, .bit_bound = 32, .literals = lit[0..1] };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const empty: Objects = .{};
    var c = testChecker(arena.allocator(), empty.source());
    try testing.expect(!try c.enumAssignable(unset, final));
    try testing.expect(try c.enumAssignable(unset, appendable));
    try testing.expect(try c.enumAssignable(unset, unset));
}

test "a union keyed on its discriminator holds only the discriminator" {
    const empty: Objects = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var c = testChecker(arena.allocator(), empty.source());
    const cases = [_]Case{.{ .id = 1, .flags = 0, .type = .{ .primitive = long }, .labels = &.{1}, .name_hash = .{ 1, 0, 0, 0 } }};
    const other = [_]Case{.{ .id = 1, .flags = 0, .type = .{ .primitive = 0x05 }, .labels = &.{1}, .name_hash = .{ 1, 0, 0, 0 } }};
    const keyed: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = to.IS_KEY, .discriminator = .{ .primitive = long }, .cases = &cases };
    const keyed_other: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = to.IS_KEY, .discriminator = .{ .primitive = long }, .cases = &other };
    const plain: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = 0, .discriminator = .{ .primitive = long }, .cases = &cases };
    try testing.expect(!try c.unionKeyAssignable(&keyed, &plain));
    try testing.expect(!try c.unionKeyAssignable(&plain, &keyed));
    // Cases don't count in a key keyed on the discriminator.
    try testing.expect(try c.unionKeyAssignable(&keyed, &keyed_other));
    try testing.expect(try c.unionKeyAssignable(&plain, &plain));
    // A union topic type's discriminator key counts; a member's doesn't.
    try testing.expect(!try c.unionAssignable(&keyed, &plain, .top));
    try testing.expect(try c.unionAssignable(&keyed, &plain, .erased));

    // A default case on T2 needs one on T1, unless T1's labels name every
    // value of its discriminator.
    const by_bool = [_]Case{
        .{ .id = 1, .flags = 0, .type = .{ .primitive = long }, .labels = &.{0}, .name_hash = .{ 1, 0, 0, 0 } },
        .{ .id = 2, .flags = 0, .type = .{ .primitive = long }, .labels = &.{1}, .name_hash = .{ 2, 0, 0, 0 } },
    };
    const with_default = [_]Case{
        .{ .id = 1, .flags = 0, .type = .{ .primitive = long }, .labels = &.{0}, .name_hash = .{ 1, 0, 0, 0 } },
        .{ .id = 2, .flags = to.IS_DEFAULT, .type = .{ .primitive = long }, .labels = &.{}, .name_hash = .{ 2, 0, 0, 0 } },
    };
    const boolean: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = 0, .discriminator = .{ .primitive = to.TK_BOOLEAN }, .cases = &by_bool };
    const int_cases: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = 0, .discriminator = .{ .primitive = long }, .cases = &by_bool };
    const defaulted: Type.Union = .{ .extensibility = .appendable, .discriminator_flags = 0, .discriminator = .{ .primitive = to.TK_BOOLEAN }, .cases = &with_default };
    try testing.expect(try c.unionKeyAssignable(&boolean, &defaulted));
    try testing.expect(!try c.unionKeyAssignable(&int_cases, &defaulted));
}

test "members whose names share a hash still compare" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const same: [4]u8 = .{ 9, 9, 9, 9 };
    var objs: Objects = .{};
    try objs.add(a, testKey(1), try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .primitive = long }, .name = same },
        .{ .id = 1, .ref = .{ .primitive = long }, .name = same },
    }));
    try objs.add(a, testKey(2), try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .primitive = long }, .name = same },
        .{ .id = 1, .ref = .{ .primitive = long }, .name = same },
        .{ .id = 2, .ref = .{ .primitive = long } },
    }));
    try testing.expect(try isAssignable(testing.allocator, objs.source(), testKey(1), objs.source(), testKey(2), .{}));
    try testing.expect(try isAssignable(testing.allocator, objs.source(), testKey(1), objs.source(), testKey(2), .{ .ignore_member_names = true }));
}

test "equal keys need no TypeObject on either side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Both sides name the same element type, which only the reader has.
    var reader: Objects = .{};
    var writer: Objects = .{};
    try reader.add(a, testKey(9), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .primitive = long } }}));
    try reader.add(a, testKey(1), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .sequence_of = testKey(9) } }}));
    try writer.add(a, testKey(2), try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .sequence_of = testKey(9) } },
        .{ .id = 1, .ref = .{ .primitive = long } },
    }));
    try testing.expect(try isAssignable(testing.allocator, reader.source(), testKey(1), writer.source(), testKey(2), .{}));
}

test "a type missing from its side is unresolved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reader: Objects = .{};
    var writer: Objects = .{};
    try reader.add(a, testKey(1), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .sequence_of = testKey(9) } }}));
    try writer.add(a, testKey(2), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .sequence_of = testKey(8) } }}));
    // The element types differ and neither side has its own.
    try testing.expectError(error.Unresolved, isAssignable(testing.allocator, reader.source(), testKey(1), writer.source(), testKey(2), .{}));
    // Nor does either side have the other's top-level type.
    try testing.expectError(error.Unresolved, isAssignable(testing.allocator, reader.source(), testKey(2), writer.source(), testKey(1), .{}));
}

test "a key member of equal keys needs no TypeObject" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Both key members name a type neither side has.
    var reader: Objects = .{};
    var writer: Objects = .{};
    try reader.add(a, testKey(1), try structObject(a, null, &.{.{ .id = 0, .ref = .{ .key = testKey(9) }, .flags = to.IS_KEY }}));
    try writer.add(a, testKey(2), try structObject(a, null, &.{
        .{ .id = 0, .ref = .{ .key = testKey(9) }, .flags = to.IS_KEY },
        .{ .id = 1, .ref = .{ .primitive = long } },
    }));
    try testing.expect(try isAssignable(testing.allocator, reader.source(), testKey(1), writer.source(), testKey(2), .{}));
}
