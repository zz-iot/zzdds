//! TypeObjects fetched from peers with TypeLookup (DDS-XTypes 1.3
//! §7.6.3.3.4), kept by identifier once checked against it, and the walk
//! that finds which of a type's identifiers are still to be fetched.
//!
//! An identifier is a hash of its TypeObject (§7.3.4.9.2), so a TypeObject
//! that matches its identifier is the one every peer means by it, whoever
//! sent it. One that doesn't is dropped. A strongly connected component's
//! members are checked together: their identifiers share the hash of the
//! whole component, encoded with that hash zeroed.
//!
//! Minimal TypeObjects are asked for. A server may answer with complete
//! ones, saying which minimal identifier each is of (§7.6.3.3.4.2): the
//! minimal TypeObjects are then derived from them, which needs the complete
//! TypeObjects of the types they name, and hash to their own identifiers.
//! Nothing here locks: the owner does.

const std = @import("std");
const wire = @import("wire.zig");
const metadata = @import("metadata.zig");
const type_object = @import("type_object.zig");
const assignability = @import("assignability.zig");
const minimize = @import("minimize.zig");

const TypeKey = wire.TypeKey;
const Object = metadata.Object;
const Source = assignability.Source;
const TypeRef = type_object.TypeRef;
const Type = type_object.Type;

/// Whether `bytes` is the TypeObject hash identifier `key` names: the first
/// 14 bytes of the MD5 of its XCDR2 little-endian encoding.
pub fn hashMatches(key: [15]u8, bytes: []const u8) bool {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(bytes, &digest, .{});
    return std.mem.eql(u8, digest[0..14], key[1..15]);
}

/// Whether `members`, in index order, are the strongly connected component
/// `comp` names: the MD5 of them as one TypeObjectSeq, with the component's
/// own identifiers' hash zeroed, starts with that hash (§7.3.4.9.2 step 4).
pub fn componentMatches(alloc: std.mem.Allocator, comp: TypeKey.Scc, members: []const []const u8) error{OutOfMemory}!bool {
    return std.mem.eql(u8, &try componentHash(alloc, comp, members), &comp.hash);
}

/// The hash of a component's `members`, in index order: the MD5 of them as
/// one TypeObjectSeq, with the hash of `comp`'s identifiers in them zeroed.
fn componentHash(alloc: std.mem.Allocator, comp: TypeKey.Scc, members: []const []const u8) error{OutOfMemory}![14]u8 {
    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(alloc);
    // DHEADER and length.
    try seq.appendNTimes(alloc, 0, 8);
    std.mem.writeInt(u32, seq.items[4..8], @intCast(members.len), .little);
    // The component's identifiers inside its objects: the hash follows the
    // equivalence kind.
    var pattern: [15]u8 = undefined;
    pattern[0] = comp.kind;
    pattern[1..].* = comp.hash;
    for (members) |m| {
        try seq.appendNTimes(alloc, 0, (4 - seq.items.len % 4) % 4);
        const at = seq.items.len;
        try seq.appendSlice(alloc, m);
        const copy = seq.items[at..];
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, copy, i, &pattern)) |found| {
            @memset(copy[found + 1 ..][0..14], 0);
            i = found + pattern.len;
        }
    }
    std.mem.writeInt(u32, seq.items[0..4], @intCast(seq.items.len - 4), .little);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(seq.items, &digest, .{});
    return digest[0..14].*;
}

/// Whether `bytes`, a TypeObject from its DHEADER, is of equivalence kind
/// `kind`.
fn kindMatches(kind: u8, bytes: []const u8) bool {
    return bytes.len > 4 and bytes[4] == kind;
}

/// A TypeObject's minimal hash identifier.
fn minimalHashKey(bytes: []const u8) TypeKey {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(bytes, &digest, .{});
    var h: [15]u8 = undefined;
    h[0] = wire.EK_MINIMAL;
    h[1..].* = digest[0..14].*;
    return .{ .hash = h };
}

pub const Error = type_object.Error || error{
    /// A derived TypeObject didn't fit in the cache.
    CacheFull,
};

/// The most complete-to-minimal hints kept.
pub const max_hints = 1024;
/// Deepest chain of types derived from complete TypeObjects.
const max_derive_depth = 64;

/// Checked TypeObjects by identifier, with the participants that sent them.
pub const Cache = struct {
    alloc: std.mem.Allocator,
    entries: std.ArrayHashMapUnmanaged(TypeKey, Entry, assignability.KeyContext, true) = .empty,
    /// The cached objects' bytes, together.
    size: usize = 0,
    /// The most `size` may grow to.
    max_size: usize,

    /// A server's word that a complete identifier names the type a minimal
    /// one does, from its reply's complete_to_minimal.
    hints: std.ArrayList(Hint) = .empty,

    const Entry = struct {
        object: []u8,
        /// GUID prefixes of the participants that sent it.
        suppliers: std.ArrayList([12]u8) = .empty,
    };

    const Hint = struct { supplier: [12]u8, minimal: TypeKey, complete: TypeKey };

    pub const Added = struct {
        /// Objects now cached, or that were and now have this supplier too.
        kept: usize = 0,
        /// Objects that don't match their identifiers, or are of a component
        /// not sent whole.
        mismatched: usize = 0,
        /// Objects left out for want of room.
        full: usize = 0,
    };

    pub fn init(alloc: std.mem.Allocator, max_size: usize) Cache {
        return .{ .alloc = alloc, .max_size = max_size };
    }

    pub fn deinit(self: *Cache) void {
        for (self.entries.values()) |*e| self.freeEntry(e);
        self.entries.deinit(self.alloc);
        self.hints.deinit(self.alloc);
    }

    /// Records `supplier`'s word that `complete` is of the type `minimal`
    /// names. The oldest hint goes when there are `max_hints`.
    pub fn hint(self: *Cache, supplier: [12]u8, minimal: TypeKey, complete: TypeKey) error{OutOfMemory}!void {
        if (minimal.kind() != wire.EK_MINIMAL or complete.kind() != wire.EK_COMPLETE or std.meta.activeTag(minimal) != std.meta.activeTag(complete)) return;
        for (self.hints.items) |*h| {
            if (std.mem.eql(u8, &h.supplier, &supplier) and h.minimal.eql(minimal)) {
                h.complete = complete;
                return;
            }
        }
        if (self.hints.items.len == max_hints) _ = self.hints.orderedRemove(0);
        try self.hints.append(self.alloc, .{ .supplier = supplier, .minimal = minimal, .complete = complete });
    }

    /// The complete identifier `supplier` gave for `minimal`: for a
    /// component member, from what it gave for the member or the component.
    fn hintFor(self: *const Cache, supplier: [12]u8, minimal: TypeKey) ?TypeKey {
        for ([_]TypeKey{ minimal, minimal.component() }) |want| {
            for (self.hints.items) |h| {
                if (!std.mem.eql(u8, &h.supplier, &supplier) or !h.minimal.eql(want)) continue;
                var c = h.complete;
                if (c == .scc) c.scc.index = minimal.scc.index;
                return c;
            }
        }
        return null;
    }

    fn freeEntry(self: *Cache, e: *Entry) void {
        self.size -= e.object.len;
        self.alloc.free(e.object);
        e.suppliers.deinit(self.alloc);
    }

    pub fn get(self: *const Cache, key: TypeKey) ?[]const u8 {
        const e = self.entries.getPtr(key) orelse return null;
        return e.object;
    }

    pub fn source(self: *const Cache) Source {
        return .{ .ctx = self, .objectFn = object };
    }

    fn object(ctx: *const anyopaque, key: TypeKey) ?[]const u8 {
        const self: *const Cache = @ptrCast(@alignCast(ctx));
        return self.get(key);
    }

    /// Keeps what `supplier` sent that matches its identifier. A component's
    /// members are kept only all together.
    pub fn add(self: *Cache, supplier: [12]u8, objects: []const Object) error{OutOfMemory}!Added {
        var out: Added = .{};
        for (objects, 0..) |o, i| switch (o.key) {
            .hash => |h| {
                if (!kindMatches(h[0], o.bytes) or !hashMatches(h, o.bytes)) {
                    out.mismatched += 1;
                    continue;
                }
                try self.keep(supplier, &.{o}, &out);
            },
            .scc => |s| {
                // Each component once, from its first member.
                const comp = o.key.component();
                const first = for (objects[0..i]) |p| {
                    if (p.key == .scc and p.key.component().eql(comp)) break false;
                } else true;
                if (!first) continue;
                try self.addComponent(supplier, s, objects[i..], &out);
            },
        };
        return out;
    }

    fn addComponent(self: *Cache, supplier: [12]u8, comp: TypeKey.Scc, rest: []const Object, out: *Added) error{OutOfMemory}!void {
        var members: std.ArrayList(Object) = .empty;
        defer members.deinit(self.alloc);
        for (rest) |o| {
            if (o.key == .scc and o.key.component().eql((TypeKey{ .scc = comp }).component())) try members.append(self.alloc, o);
        }
        const n = members.items.len;
        // Each index from 1 to the component's length, once.
        const whole = comp.length == n and blk: {
            std.mem.sort(Object, members.items, {}, struct {
                fn lessThan(_: void, a: Object, b: Object) bool {
                    return a.key.scc.index < b.key.scc.index;
                }
            }.lessThan);
            for (members.items, 1..) |m, want| if (m.key.scc.index != want) break :blk false;
            break :blk true;
        };
        if (whole) {
            const bytes = try self.alloc.alloc([]const u8, n);
            defer self.alloc.free(bytes);
            var kinds = true;
            for (bytes, members.items) |*b, m| {
                b.* = m.bytes;
                kinds = kinds and kindMatches(comp.kind, m.bytes);
            }
            if (kinds and try componentMatches(self.alloc, comp, bytes)) return self.keep(supplier, members.items, out);
        }
        out.mismatched += n;
    }

    /// Keeps `objects`, all or none, as `supplier`'s.
    fn keep(self: *Cache, supplier: [12]u8, objects: []const Object, out: *Added) error{OutOfMemory}!void {
        var grow: usize = 0;
        for (objects) |o| {
            if (self.entries.get(o.key) == null) grow += o.bytes.len;
        }
        if (self.size + grow > self.max_size) {
            out.full += objects.len;
            return;
        }
        try self.entries.ensureUnusedCapacity(self.alloc, objects.len);
        for (objects) |o| {
            const gop = self.entries.getOrPutAssumeCapacity(o.key);
            if (!gop.found_existing) {
                const copy = self.alloc.dupe(u8, o.bytes) catch |err| {
                    self.entries.swapRemoveAt(gop.index);
                    return err;
                };
                gop.value_ptr.* = .{ .object = copy };
                self.size += copy.len;
            }
            const e = gop.value_ptr;
            for (e.suppliers.items) |p| {
                if (std.mem.eql(u8, &p, &supplier)) break;
            } else try e.suppliers.append(self.alloc, supplier);
            out.kept += 1;
        }
    }

    /// Forgets `supplier`: what only it sent is dropped, with its hints.
    pub fn dropSupplier(self: *Cache, supplier: [12]u8) void {
        var h: usize = 0;
        while (h < self.hints.items.len) {
            if (std.mem.eql(u8, &self.hints.items[h].supplier, &supplier)) {
                _ = self.hints.orderedRemove(h);
            } else h += 1;
        }
        var i: usize = 0;
        while (i < self.entries.count()) {
            const e = &self.entries.values()[i];
            for (e.suppliers.items, 0..) |p, j| {
                if (std.mem.eql(u8, &p, &supplier)) {
                    _ = e.suppliers.swapRemove(j);
                    break;
                }
            }
            if (e.suppliers.items.len == 0) {
                self.freeEntry(e);
                self.entries.swapRemoveAt(i);
            } else i += 1;
        }
    }
};

/// Sources asked in order: the first that has an object gives it.
pub const Chain = struct {
    sources: []const Source,

    pub fn source(self: *const Chain) Source {
        return .{ .ctx = self, .objectFn = object };
    }

    fn object(ctx: *const anyopaque, key: TypeKey) ?[]const u8 {
        const self: *const Chain = @ptrCast(@alignCast(ctx));
        for (self.sources) |s| if (s.object(key)) |b| return b;
        return null;
    }
};

/// The most TypeObjects one walk visits.
pub const max_types = 4096;

/// Appends to `out` the identifiers to ask `supplier` for so that `root`'s
/// type is whole, each once: the minimal ones neither `cache` nor `local`
/// has, or, for those `supplier` answered with complete TypeObjects, the
/// complete ones their minimal TypeObjects are still to be derived from. A
/// component member is listed as its whole component (index 0), which is
/// how it is asked for. Minimal TypeObjects derived on the way are cached
/// as `supplier`'s.
///
/// Invalid when an object found doesn't decode, a derived one isn't of the
/// identifier `supplier` said, or the type needs more than `max_types`.
pub fn missing(alloc: std.mem.Allocator, cache: *Cache, supplier: [12]u8, local: Source, root: TypeKey, out: *std.ArrayList(TypeKey)) Error!void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var d: Deriver = .{ .a = arena.allocator(), .alloc = alloc, .cache = cache, .supplier = supplier, .local = local, .out = out };
    const from = d.chain();
    var seen: std.ArrayHashMapUnmanaged(TypeKey, void, assignability.KeyContext, true) = .empty;
    var queue: std.ArrayList(TypeKey) = .empty;
    try queue.append(d.a, root);
    while (queue.pop()) |k| {
        const gop = try seen.getOrPut(d.a, k);
        if (gop.found_existing) continue;
        if (seen.count() > max_types) return error.Invalid;
        const bytes = from.object(k) orelse blk: {
            const c = cache.hintFor(supplier, k) orelse {
                try addOnce(alloc, out, k.component());
                continue;
            };
            const got = try d.derive(c, 0) orelse continue;
            if (!got.eql(k)) return error.Invalid;
            break :blk from.object(k) orelse return error.CacheFull;
        };
        const t = try type_object.decodeObject(d.a, bytes);
        try references(d.a, t, &queue);
    }
}

fn addOnce(alloc: std.mem.Allocator, out: *std.ArrayList(TypeKey), k: TypeKey) error{OutOfMemory}!void {
    for (out.items) |o| {
        if (o.eql(k)) return;
    }
    try out.append(alloc, k);
}

/// Minimal TypeObjects derived from complete ones, for one walk.
const Deriver = struct {
    /// The walk's arena.
    a: std.mem.Allocator,
    /// `out`'s allocator.
    alloc: std.mem.Allocator,
    cache: *Cache,
    supplier: [12]u8,
    local: Source,
    out: *std.ArrayList(TypeKey),
    /// Complete identifier to the minimal one derived; null while it is
    /// being derived, or when it can't be yet.
    memo: std.ArrayHashMapUnmanaged(TypeKey, ?TypeKey, assignability.KeyContext, true) = .empty,
    sources: [2]Source = undefined,
    chained: Chain = undefined,

    fn chain(self: *Deriver) Source {
        self.sources = .{ self.cache.source(), self.local };
        self.chained = .{ .sources = &self.sources };
        return self.chained.source();
    }

    /// The minimal identifier of the type the complete identifier `c`
    /// names, its minimal TypeObject and those of the types it names cached;
    /// null when complete TypeObjects that takes are missing, which are
    /// listed in `out`.
    fn derive(self: *Deriver, c: TypeKey, depth: usize) Error!?TypeKey {
        if (c.kind() != wire.EK_COMPLETE) return error.Invalid;
        if (self.memo.get(c)) |done| return done;
        if (depth > max_derive_depth or self.memo.count() > max_types) return error.Invalid;
        switch (c) {
            .hash => {
                try self.memo.put(self.a, c, null);
                const bytes = self.chained.source().object(c) orelse {
                    try addOnce(self.alloc, self.out, c);
                    return null;
                };
                if (!try self.deriveNamed(bytes, null, depth)) return null;
                const min = self.convert(bytes, null, undefined) catch |err| return unmapped(err);
                const k = minimalHashKey(min);
                try self.keep(&.{.{ .key = k, .bytes = min }});
                try self.memo.put(self.a, c, k);
                return k;
            },
            .scc => |s| {
                try self.deriveComponent(s, depth);
                return self.memo.get(c) orelse null;
            },
        }
    }

    /// Derives the types `bytes`, a complete TypeObject, names, but for
    /// those of the component `own`. Returns whether all were.
    fn deriveNamed(self: *Deriver, bytes: []const u8, own: ?TypeKey.Scc, depth: usize) Error!bool {
        var refs: std.ArrayList(TypeKey) = .empty;
        minimize.references(self.a, bytes, &refs) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Invalid,
        };
        var all = true;
        for (refs.items) |r| {
            if (own) |o| if (r == .scc and sameComponent(r.scc, o)) continue;
            if (try self.derive(r, depth + 1) == null) all = false;
        }
        return all;
    }

    /// Derives every member of the complete component `s`.
    fn deriveComponent(self: *Deriver, s: TypeKey.Scc, depth: usize) Error!void {
        if (s.length < 1 or s.length > max_types) return error.Invalid;
        const n: usize = @intCast(s.length);
        for (1..n + 1) |i| {
            var member = s;
            member.index = @intCast(i);
            try self.memo.put(self.a, .{ .scc = member }, null);
        }
        const members = try self.a.alloc([]const u8, n);
        for (members, 1..) |*m, i| {
            var member = s;
            member.index = @intCast(i);
            m.* = self.chained.source().object(.{ .scc = member }) orelse {
                var whole = s;
                whole.index = 0;
                try addOnce(self.alloc, self.out, .{ .scc = whole });
                return;
            };
        }
        var all = true;
        for (members) |m| {
            if (!try self.deriveNamed(m, s, depth)) all = false;
        }
        if (!all) return;
        // Built naming the component with a zero hash, hashed together, and
        // rebuilt with the hash (§7.3.4.9.2 step 4), as for complete ones.
        var minimal: TypeKey.Scc = .{ .kind = wire.EK_MINIMAL, .hash = @splat(0), .length = s.length, .index = 0 };
        const zeroed = try self.a.alloc([]const u8, n);
        for (zeroed, members) |*z, m| z.* = self.convert(m, s, minimal) catch |err| return unmapped(err);
        minimal.hash = try componentHash(self.a, minimal, zeroed);
        const objects = try self.a.alloc(Object, n);
        for (objects, members, 1..) |*o, m, i| {
            var k = minimal;
            k.index = @intCast(i);
            o.* = .{ .key = .{ .scc = k }, .bytes = self.convert(m, s, minimal) catch |err| return unmapped(err) };
        }
        try self.keep(objects);
        for (objects, 1..) |o, i| {
            var member = s;
            member.index = @intCast(i);
            try self.memo.put(self.a, .{ .scc = member }, o.key);
        }
    }

    /// `complete` as a minimal TypeObject: identifiers of the component
    /// `own` become those of `minimal`, others what they were derived to.
    fn convert(self: *Deriver, complete: []const u8, own: ?TypeKey.Scc, minimal: TypeKey.Scc) minimize.Error![]u8 {
        const Map = struct {
            d: *Deriver,
            own: ?TypeKey.Scc,
            minimal: TypeKey.Scc,

            fn map(ctx: *anyopaque, k: TypeKey) error{OutOfMemory}!?TypeKey {
                const m: *@This() = @ptrCast(@alignCast(ctx));
                if (m.own) |o| if (k == .scc and sameComponent(k.scc, o)) {
                    var out = m.minimal;
                    out.index = k.scc.index;
                    return .{ .scc = out };
                };
                return m.d.memo.get(k) orelse null;
            }
        };
        var m: Map = .{ .d = self, .own = own, .minimal = minimal };
        return minimize.minimize(self.a, complete, .{ .ctx = &m, .mapFn = Map.map });
    }

    /// Caches derived TypeObjects as the supplier's, unless known locally.
    fn keep(self: *Deriver, objects: []const Object) Error!void {
        var known = true;
        for (objects) |o| known = known and self.local.object(o.key) != null;
        if (known) return;
        var added: Cache.Added = .{};
        try self.cache.keep(self.supplier, objects, &added);
        if (added.full != 0) return error.CacheFull;
    }

    fn unmapped(err: minimize.Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Every identifier named was derived first.
            error.Unmapped => error.Invalid,
            else => |e| e,
        };
    }
};

/// Whether `k` is a member of the component `of`.
fn sameComponent(k: TypeKey.Scc, of: TypeKey.Scc) bool {
    return k.kind == of.kind and k.length == of.length and std.mem.eql(u8, &k.hash, &of.hash);
}

/// Pushes the identifiers `t` names directly.
fn references(a: std.mem.Allocator, t: Type, queue: *std.ArrayList(TypeKey)) error{OutOfMemory}!void {
    switch (t) {
        .alias => |r| try refKeys(a, r, queue),
        .structure => |s| {
            if (s.base) |b| try refKeys(a, b, queue);
            for (s.members) |m| try refKeys(a, m.type, queue);
        },
        .union_ => |u| {
            try refKeys(a, u.discriminator, queue);
            for (u.cases) |c| try refKeys(a, c.type, queue);
        },
        .sequence => |s| try refKeys(a, s.element.*, queue),
        .array => |x| try refKeys(a, x.element.*, queue),
        .map => |m| {
            try refKeys(a, m.key.*, queue);
            try refKeys(a, m.element.*, queue);
        },
        .enumeration, .bitmask, .bitset => {},
    }
}

fn refKeys(a: std.mem.Allocator, r: TypeRef, queue: *std.ArrayList(TypeKey)) error{OutOfMemory}!void {
    switch (r) {
        .key => |k| try queue.append(a, k),
        .sequence => |s| try refKeys(a, s.element.*, queue),
        .array => |x| try refKeys(a, x.element.*, queue),
        .map => |m| {
            try refKeys(a, m.key.*, queue);
            try refKeys(a, m.element.*, queue);
        },
        .primitive, .string => {},
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const Writer = wire.Writer;
const to = type_object;

/// A minimal appendable struct TypeObject whose members are `refs`.
fn structObject(a: std.mem.Allocator, refs: []const TypeKey) ![]u8 {
    var w: Writer = .{};
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.u8_(a, to.TK_STRUCTURE);
    try w.alignTo(a, 2);
    try w.bytes(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, to.IS_APPENDABLE)));
    const header = try w.reserve(a);
    try w.u8_(a, to.TK_NONE);
    w.patch(header);
    const seq = try w.reserve(a);
    try w.u32_(a, @intCast(refs.len + 1));
    for (refs, 0..) |k, i| {
        const me = try w.reserve(a);
        try w.u32_(a, @intCast(i));
        try w.bytes(a, &.{ 0, 0 });
        try wire.writeIdentifier(&w, a, k);
        try w.bytes(a, &std.mem.toBytes(@as(u32, @intCast(i))));
        w.patch(me);
    }
    // And a long, which names nothing.
    const me = try w.reserve(a);
    try w.u32_(a, @intCast(refs.len));
    try w.bytes(a, &.{ 0, 0, 0x04 });
    try w.bytes(a, &.{ 9, 9, 9, 9 });
    w.patch(me);
    w.patch(seq);
    w.patch(dh);
    return w.buf.items;
}

fn has(keys: []const TypeKey, k: TypeKey) bool {
    for (keys) |x| if (x.eql(k)) return true;
    return false;
}

fn keyOf(bytes: []const u8) TypeKey {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(bytes, &digest, .{});
    var h: [15]u8 = undefined;
    h[0] = wire.EK_MINIMAL;
    h[1..].* = digest[0..14].*;
    return .{ .hash = h };
}

fn scc(hash: [14]u8, index: i32) TypeKey {
    return .{ .scc = .{ .kind = wire.EK_MINIMAL, .hash = hash, .length = 2, .index = index } };
}

/// Two structs that name each other, as zidl identifies them: built with a
/// zero hash, hashed together, rebuilt with the hash.
fn component(a: std.mem.Allocator) ![2]Object {
    const zero: [14]u8 = @splat(0);
    const first = [_][]const u8{
        try structObject(a, &.{scc(zero, 2)}),
        try structObject(a, &.{scc(zero, 1)}),
    };
    var seq: Writer = .{};
    const dh = try seq.reserve(a);
    try seq.u32_(a, 2);
    for (first) |o| {
        try seq.alignTo(a, 4);
        try seq.bytes(a, o);
    }
    seq.patch(dh);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(seq.buf.items, &digest, .{});
    const hash = digest[0..14].*;
    return .{
        .{ .key = scc(hash, 1), .bytes = try structObject(a, &.{scc(hash, 2)}) },
        .{ .key = scc(hash, 2), .bytes = try structObject(a, &.{scc(hash, 1)}) },
    };
}

test "objects are kept only when they match their identifiers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache = Cache.init(testing.allocator, 1 << 20);
    defer cache.deinit();

    const leaf = try structObject(a, &.{});
    const comp = try component(a);
    const other = try structObject(a, &.{keyOf(leaf)});
    var wrong_kind = keyOf(leaf);
    wrong_kind.hash[0] = wire.EK_COMPLETE;
    const added = try cache.add(@splat(1), &.{
        .{ .key = keyOf(leaf), .bytes = leaf },
        .{ .key = keyOf(leaf), .bytes = other }, // claims leaf's identifier
        .{ .key = wrong_kind, .bytes = leaf },
        comp[1],
        comp[0],
    });
    try testing.expectEqual(Cache.Added{ .kept = 3, .mismatched = 2 }, added);
    try testing.expectEqualSlices(u8, leaf, cache.get(keyOf(leaf)).?);
    try testing.expectEqualSlices(u8, comp[0].bytes, cache.get(comp[0].key).?);

    // A component sent short, altered, or under another hash is dropped whole.
    var short = Cache.init(testing.allocator, 1 << 20);
    defer short.deinit();
    try testing.expectEqual(Cache.Added{ .mismatched = 1 }, try short.add(@splat(1), &.{comp[0]}));
    const altered = try a.dupe(u8, comp[1].bytes);
    altered[altered.len - 1] ^= 1;
    try testing.expectEqual(Cache.Added{ .mismatched = 2 }, try short.add(@splat(1), &.{ comp[0], .{ .key = comp[1].key, .bytes = altered } }));
    var forged = comp;
    forged[0].key.scc.hash[0] ^= 1;
    forged[1].key.scc.hash[0] ^= 1;
    try testing.expectEqual(Cache.Added{ .mismatched = 2 }, try short.add(@splat(1), &forged));
    var twice = comp;
    twice[1].key.scc.index = 1;
    try testing.expectEqual(Cache.Added{ .mismatched = 2 }, try short.add(@splat(1), &twice));
    try testing.expectEqual(@as(usize, 0), short.entries.count());
}

test "an object stays while a participant that sent it does, and the cache is bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leaf = try structObject(a, &.{});
    const other = try structObject(a, &.{keyOf(leaf)});
    var cache = Cache.init(testing.allocator, leaf.len + other.len);
    defer cache.deinit();

    _ = try cache.add(@splat(1), &.{.{ .key = keyOf(leaf), .bytes = leaf }});
    _ = try cache.add(@splat(2), &.{ .{ .key = keyOf(leaf), .bytes = leaf }, .{ .key = keyOf(other), .bytes = other } });
    try testing.expectEqual(leaf.len + other.len, cache.size);
    // Full: nothing more fits, but what's there gains suppliers.
    const more = try structObject(a, &.{ keyOf(leaf), keyOf(leaf) });
    try testing.expectEqual(Cache.Added{ .kept = 1, .full = 1 }, try cache.add(@splat(3), &.{ .{ .key = keyOf(leaf), .bytes = leaf }, .{ .key = keyOf(more), .bytes = more } }));

    cache.dropSupplier(@splat(2));
    try testing.expect(cache.get(keyOf(other)) == null);
    try testing.expect(cache.get(keyOf(leaf)) != null);
    cache.dropSupplier(@splat(1));
    try testing.expect(cache.get(keyOf(leaf)) != null);
    cache.dropSupplier(@splat(3));
    try testing.expect(cache.get(keyOf(leaf)) == null);
    try testing.expectEqual(@as(usize, 0), cache.size);
}

test "the walk lists what a type needs that no source has" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leaf = try structObject(a, &.{});
    const comp = try component(a);
    const top = try structObject(a, &.{ keyOf(leaf), comp[0].key, keyOf(leaf) });
    var local = Cache.init(testing.allocator, 1 << 20);
    defer local.deinit();
    var fetched = Cache.init(testing.allocator, 1 << 20);
    defer fetched.deinit();

    var out: std.ArrayList(TypeKey) = .empty;
    defer out.deinit(testing.allocator);
    try missing(testing.allocator, &fetched, @splat(1), local.source(), keyOf(top), &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].eql(keyOf(top)));

    _ = try fetched.add(@splat(1), &.{.{ .key = keyOf(top), .bytes = top }});
    out.clearRetainingCapacity();
    try missing(testing.allocator, &fetched, @splat(1), local.source(), keyOf(top), &out);
    // Each once; the component as a whole.
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expect(has(out.items, comp[0].key.component()));
    try testing.expect(has(out.items, keyOf(leaf)));

    _ = try local.add(@splat(0), &.{.{ .key = keyOf(leaf), .bytes = leaf }});
    _ = try fetched.add(@splat(1), &comp);
    out.clearRetainingCapacity();
    try missing(testing.allocator, &fetched, @splat(1), local.source(), keyOf(top), &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // An object that doesn't decode.
    var bad = Cache.init(testing.allocator, 1 << 20);
    defer bad.deinit();
    const junk = "\x04\x00\x00\x00\xf1\x99\x00\x00";
    _ = try bad.add(@splat(1), &.{.{ .key = keyOf(junk), .bytes = junk }});
    try testing.expectError(error.Invalid, missing(testing.allocator, &bad, @splat(1), local.source(), keyOf(junk), &out));
}

test "hints are a server's own, for the identifiers it was asked, and bounded" {
    var cache = Cache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    var c_hash: [15]u8 = @splat(0xC0);
    c_hash[0] = wire.EK_COMPLETE;
    var m_hash: [15]u8 = @splat(0x30);
    m_hash[0] = wire.EK_MINIMAL;
    const c: TypeKey = .{ .hash = c_hash };
    const m: TypeKey = .{ .hash = m_hash };
    const m_scc = scc(@splat(0x31), 0);
    var c_scc = m_scc;
    c_scc.scc.kind = wire.EK_COMPLETE;

    // Kinds the wrong way round, or one a hash and one a component: no hint.
    try cache.hint(@splat(1), c, m);
    try cache.hint(@splat(1), m, c_scc);
    try testing.expectEqual(@as(usize, 0), cache.hints.items.len);

    try cache.hint(@splat(1), m, m.component()); // not complete: ignored
    try cache.hint(@splat(1), m, c);
    try cache.hint(@splat(1), m, c); // replaced, not added
    try cache.hint(@splat(1), m_scc, c_scc);
    try testing.expectEqual(@as(usize, 2), cache.hints.items.len);
    try testing.expect(cache.hintFor(@splat(1), m).?.eql(c));
    try testing.expect(cache.hintFor(@splat(2), m) == null);
    // A component member, from the hint for its component.
    var member = c_scc;
    member.scc.index = 2;
    try testing.expect(cache.hintFor(@splat(1), scc(@splat(0x31), 2)).?.eql(member));

    // The oldest goes first.
    for (0..max_hints) |i| {
        var h = m_hash;
        std.mem.writeInt(u32, h[1..5], @intCast(i), .little);
        try cache.hint(@splat(3), .{ .hash = h }, c);
    }
    try testing.expectEqual(@as(usize, max_hints), cache.hints.items.len);
    try testing.expect(cache.hintFor(@splat(1), m) == null);
    cache.dropSupplier(@splat(3));
    try testing.expectEqual(@as(usize, 0), cache.hints.items.len);
}
