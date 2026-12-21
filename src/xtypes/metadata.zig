//! The type metadata a participant's topic types registered: what SEDP
//! announces as PID_TYPE_INFORMATION and what the TypeLookup service
//! answers with (DDS-XTypes 1.3 §7.6.3.2, §7.6.3.3).
//!
//! A registration is a type name, its TypeInformation and its
//! TypeIdentifierTypeObjectPairSeq: the two buffers zidl generates for a
//! topic type, XCDR2 little-endian without an encapsulation header. Both are
//! checked and copied. A type name keeps its first registration: the same
//! bytes again succeed, different ones fail, so what endpoints announced
//! stays true. Registrations last as long as the registry.

const std = @import("std");
const wire = @import("wire.zig");
const Mutex = @import("../util/mutex.zig").Mutex;
const assignability = @import("assignability.zig");

const TypeKey = wire.TypeKey;
const Reader = wire.Reader;
const Writer = wire.Writer;

/// TypeInformation member ids (1.3 §7.6.3.2.2).
const ID_MINIMAL: u32 = 0x1001;
const ID_COMPLETE: u32 = 0x1002;

pub const RegisterError = error{
    /// TypeInformation that doesn't parse, or whose types or dependencies
    /// the TypeObjects don't include.
    InvalidTypeInformation,
    /// A TypeObject table that doesn't parse.
    InvalidTypeObjects,
    /// The type name already has different metadata.
    ConflictingTypeMetadata,
    OutOfMemory,
};

/// One identifier TypeInformation lists, with its TypeObject's size.
pub const Dependency = struct { key: TypeKey, size: u32 };

const Topic = struct {
    key: TypeKey,
    dependencies: []Dependency,
};

/// A TypeIdentifierTypeObjectPair.
pub const Object = struct {
    key: TypeKey,
    /// The TypeObject, from its DHEADER: a slice of the buffer it was read
    /// from.
    bytes: []const u8,
};

const Entry = struct {
    type_name: []u8,
    type_information: []u8,
    type_objects: []u8,
    /// Minimal, then complete, when TypeInformation has it.
    topics: []Topic,
    objects: []Object,

    fn deinit(self: *Entry, alloc: std.mem.Allocator) void {
        for (self.topics) |t| alloc.free(t.dependencies);
        alloc.free(self.topics);
        alloc.free(self.objects);
        alloc.free(self.type_objects);
        alloc.free(self.type_information);
        alloc.free(self.type_name);
    }
};

pub const Registry = struct {
    alloc: std.mem.Allocator,
    /// Guards `entries`. A leaf lock; entries never change once added.
    mu: Mutex = .{},
    entries: std.ArrayList(*Entry) = .empty,

    pub fn init(alloc: std.mem.Allocator) Registry {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Registry) void {
        for (self.entries.items) |e| destroyEntry(self.alloc, e);
        self.entries.deinit(self.alloc);
    }

    /// Checks and copies a type's metadata. Registering the same bytes for
    /// a type name again succeeds; different bytes fail.
    pub fn register(self: *Registry, type_name: []const u8, type_information: []const u8, type_objects: []const u8) RegisterError!void {
        const alloc = self.alloc;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.findLocked(type_name)) |e| return sameOrConflict(e, type_information, type_objects);
        }

        const entry = try buildEntry(alloc, type_name, type_information, type_objects);
        errdefer destroyEntry(alloc, entry);

        self.mu.lock();
        defer self.mu.unlock();
        // Registered meanwhile, on another thread.
        if (self.findLocked(type_name)) |e| {
            try sameOrConflict(e, type_information, type_objects);
            destroyEntry(alloc, entry);
            return;
        }
        try self.entries.append(alloc, entry);
    }

    /// The type's TypeInformation, or null. Valid as long as the registry.
    pub fn typeInformation(self: *Registry, type_name: []const u8) ?[]const u8 {
        self.mu.lock();
        defer self.mu.unlock();
        const e = self.findLocked(type_name) orelse return null;
        return e.type_information;
    }

    /// The type's minimal identifier, or null.
    pub fn minimalKey(self: *Registry, type_name: []const u8) ?TypeKey {
        self.mu.lock();
        defer self.mu.unlock();
        const e = self.findLocked(type_name) orelse return null;
        for (e.topics) |t| if (t.key.kind() == wire.EK_MINIMAL) return t.key;
        return null;
    }

    /// Writes a TypeIdentifierTypeObjectPairSeq of the requested types this
    /// registry has (1.3 §7.6.3.3.4.2): each type once, and a whole component
    /// as its members. Identifiers it doesn't have are left out.
    pub fn writeTypes(self: *Registry, w: *Writer, alloc: std.mem.Allocator, requested: []const TypeKey) !void {
        var found: std.ArrayList(Object) = .empty;
        defer found.deinit(alloc);
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (requested) |k| {
                if (isWholeComponent(k)) {
                    // The members registered, found by scanning: a request's
                    // component length is the peer's word, not a bound.
                    for (self.entries.items) |e| for (e.objects) |o| {
                        if (o.key == .scc and o.key.component().eql(k)) try appendUnique(alloc, &found, o);
                    };
                } else if (self.objectLocked(k)) |o| try appendUnique(alloc, &found, o);
            }
        }
        const seq = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(found.items.len));
        for (found.items) |o| {
            // TypeIdentifierTypeObjectPair is @final.
            try wire.writeIdentifier(w, alloc, o.key);
            try w.alignTo(alloc, 4);
            try w.bytes(alloc, o.bytes);
        }
        w.patch(seq);
    }

    /// Writes a TypeIdentifierWithSizeSeq of what the requested topic types
    /// depend on, as their TypeInformation lists it, each once. A recursive
    /// topic type is requested as its whole component (1.3 §7.6.3.3.4.1).
    /// Identifiers that are no registered topic type add nothing: their
    /// dependencies are among their topic type's.
    pub fn writeDependencies(self: *Registry, w: *Writer, alloc: std.mem.Allocator, requested: []const TypeKey) !void {
        var found: std.ArrayList(Dependency) = .empty;
        defer found.deinit(alloc);
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (requested) |k| for (self.entries.items) |e| for (e.topics) |t| {
                if (!t.key.eql(k) and !(isWholeComponent(k) and t.key.component().eql(k))) continue;
                for (t.dependencies) |d| {
                    for (found.items) |f| {
                        if (f.key.eql(d.key)) break;
                    } else try found.append(alloc, d);
                }
            };
        }
        const seq = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(found.items.len));
        for (found.items) |d| try writeWithSize(w, alloc, d);
        w.patch(seq);
    }

    fn findLocked(self: *Registry, type_name: []const u8) ?*Entry {
        for (self.entries.items) |e| if (std.mem.eql(u8, e.type_name, type_name)) return e;
        return null;
    }

    fn objectLocked(self: *Registry, k: TypeKey) ?Object {
        for (self.entries.items) |e| for (e.objects) |o| if (o.key.eql(k)) return o;
        return null;
    }

    /// The registered TypeObjects, as an assignability source. They live as
    /// long as the registry: entries are only added.
    pub fn source(self: *Registry) assignability.Source {
        return .{ .ctx = self, .objectFn = registryObject };
    }

    fn registryObject(ctx: *const anyopaque, key: TypeKey) ?[]const u8 {
        const self: *Registry = @ptrCast(@alignCast(@constCast(ctx)));
        self.mu.lock();
        defer self.mu.unlock();
        const o = self.objectLocked(key) orelse return null;
        return o.bytes;
    }
};

/// The TypeObjects of a TypeIdentifierTypeObjectPairSeq, by key, as an
/// assignability source. Borrows the buffer. A key listed twice keeps its
/// first object.
pub const ObjectTable = struct {
    objects: std.ArrayHashMapUnmanaged(TypeKey, []const u8, assignability.KeyContext, true) = .empty,

    pub fn init(alloc: std.mem.Allocator, type_objects: []const u8) RegisterError!ObjectTable {
        const parsed = try parseObjects(alloc, type_objects);
        defer alloc.free(parsed);
        var self: ObjectTable = .{};
        errdefer self.objects.deinit(alloc);
        try self.objects.ensureTotalCapacity(alloc, parsed.len);
        for (parsed) |o| {
            const gop = self.objects.getOrPutAssumeCapacity(o.key);
            if (!gop.found_existing) gop.value_ptr.* = o.bytes;
        }
        return self;
    }

    pub fn deinit(self: *ObjectTable, alloc: std.mem.Allocator) void {
        self.objects.deinit(alloc);
    }

    pub fn source(self: *const ObjectTable) assignability.Source {
        return .{ .ctx = self, .objectFn = object };
    }

    fn object(ctx: *const anyopaque, key: TypeKey) ?[]const u8 {
        const self: *const ObjectTable = @ptrCast(@alignCast(ctx));
        return self.objects.get(key);
    }
};

fn buildEntry(alloc: std.mem.Allocator, type_name: []const u8, type_information: []const u8, type_objects: []const u8) RegisterError!*Entry {
    const entry = try alloc.create(Entry);
    errdefer alloc.destroy(entry);
    entry.type_name = try alloc.dupe(u8, type_name);
    errdefer alloc.free(entry.type_name);
    entry.type_information = try alloc.dupe(u8, type_information);
    errdefer alloc.free(entry.type_information);
    entry.type_objects = try alloc.dupe(u8, type_objects);
    errdefer alloc.free(entry.type_objects);
    entry.objects = try parseObjects(alloc, entry.type_objects);
    errdefer alloc.free(entry.objects);
    entry.topics = try parseInformation(alloc, entry.type_information);
    errdefer {
        for (entry.topics) |t| alloc.free(t.dependencies);
        alloc.free(entry.topics);
    }
    for (entry.topics) |t| {
        if (!hasObjects(entry.objects, t.key)) return error.InvalidTypeInformation;
        for (t.dependencies) |d| if (!hasObjects(entry.objects, d.key)) return error.InvalidTypeInformation;
    }
    // A component is served whole or not at all (1.3 §7.6.3.3.4.2), so
    // every member of one must be here.
    for (entry.objects) |o| {
        if (o.key == .scc and !hasObjects(entry.objects, o.key.component())) return error.InvalidTypeObjects;
    }
    return entry;
}

fn destroyEntry(alloc: std.mem.Allocator, entry: *Entry) void {
    entry.deinit(alloc);
    alloc.destroy(entry);
}

fn sameOrConflict(e: *const Entry, type_information: []const u8, type_objects: []const u8) RegisterError!void {
    if (std.mem.eql(u8, e.type_information, type_information) and std.mem.eql(u8, e.type_objects, type_objects)) return;
    return error.ConflictingTypeMetadata;
}

fn isWholeComponent(k: TypeKey) bool {
    return k == .scc and k.scc.index == 0;
}

fn appendUnique(alloc: std.mem.Allocator, list: *std.ArrayList(Object), o: Object) !void {
    for (list.items) |x| if (x.key.eql(o.key)) return;
    try list.append(alloc, o);
}

/// Whether `objects` has the TypeObject of `k`: for a whole component,
/// those of all its members.
fn hasObjects(objects: []const Object, k: TypeKey) bool {
    if (isWholeComponent(k)) {
        // More members than objects can't all be here.
        if (k.scc.length > objects.len) return false;
        var m = k;
        m.scc.index = 1;
        while (m.scc.index <= k.scc.length) : (m.scc.index += 1) {
            if (!hasObjects(objects, m)) return false;
        }
        return true;
    }
    for (objects) |o| if (o.key.eql(k)) return true;
    return false;
}

/// TypeIdentfierWithSize (@appendable).
pub fn writeWithSize(w: *Writer, alloc: std.mem.Allocator, d: Dependency) !void {
    const dh = try w.reserve(alloc);
    try wire.writeIdentifier(w, alloc, d.key);
    try w.u32_(alloc, d.size);
    w.patch(dh);
}

fn readWithSize(r: *Reader) wire.Error!Dependency {
    const end = try r.dheader();
    const key = (try wire.readIdentifier(r)) orelse return error.Invalid;
    const size = try r.u32_();
    try r.skipTo(end);
    return .{ .key = key, .size = size };
}

/// TypeIdentifierTypeObjectPairSeq: every pair names its type by hash or
/// component member, and its TypeObject lies within the buffer.
fn parseObjects(alloc: std.mem.Allocator, buf: []const u8) RegisterError![]Object {
    return parseObjectsWire(alloc, buf) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidTypeObjects,
    };
}

fn parseObjectsWire(alloc: std.mem.Allocator, buf: []const u8) (wire.Error || error{OutOfMemory})![]Object {
    var r: Reader = .{ .buf = buf };
    const objects = try readObjects(alloc, &r, buf.len);
    if (r.pos != buf.len) {
        alloc.free(objects);
        return error.Invalid;
    }
    return objects;
}

/// Reads a TypeIdentifierTypeObjectPairSeq that ends by `limit`. The
/// objects are slices of `r.buf`.
pub fn readObjects(alloc: std.mem.Allocator, r: *Reader, limit: usize) (wire.Error || error{OutOfMemory})![]Object {
    const end = try r.dheader();
    if (end > limit) return error.Invalid;
    const n = try r.u32_();
    // Each pair takes at least 20 bytes: a 15-byte hash, padding, a DHEADER.
    if (r.pos > end or n > (end - r.pos) / 20) return error.Invalid;
    const objects = try alloc.alloc(Object, n);
    errdefer alloc.free(objects);
    for (objects) |*o| {
        const key = (try wire.readIdentifier(r)) orelse return error.Invalid;
        if (key == .scc and key.scc.index == 0) return error.Invalid;
        try r.alignTo(4);
        const start = r.pos;
        const object_end = try r.dheader();
        if (object_end > end) return error.Invalid;
        try r.skipTo(object_end);
        o.* = .{ .key = key, .bytes = r.buf[start..object_end] };
    }
    if (r.pos != end) return error.Invalid;
    return objects;
}

/// TypeInformation: a @mutable struct of TypeIdentifierWithDependencies,
/// minimal and complete. Topic types must have a TypeObject: an identifier
/// that describes its type itself names no topic type.
fn parseInformation(alloc: std.mem.Allocator, buf: []const u8) RegisterError![]Topic {
    return parseInformationWire(alloc, buf) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidTypeInformation,
    };
}

fn parseInformationWire(alloc: std.mem.Allocator, buf: []const u8) (wire.Error || error{OutOfMemory})![]Topic {
    var topics: std.ArrayList(Topic) = .empty;
    errdefer {
        for (topics.items) |t| alloc.free(t.dependencies);
        topics.deinit(alloc);
    }
    var r: Reader = .{ .buf = buf };
    const end = try r.dheader();
    if (end != buf.len) return error.Invalid;
    var seen_minimal = false;
    while (try wire.nextMember(&r, end)) |m| {
        r.pos = m.start;
        const expect: u8 = switch (m.id) {
            ID_MINIMAL => wire.EK_MINIMAL,
            ID_COMPLETE => wire.EK_COMPLETE,
            else => {
                try r.skipTo(m.end);
                continue;
            },
        };
        for (topics.items) |t| if (t.key.kind() == expect) return error.Invalid;
        // TypeIdentifierWithDependencies (@appendable).
        const twd_end = try r.dheader();
        if (twd_end > m.end) return error.Invalid;
        const own = try readWithSize(&r);
        if (own.key.kind() != expect) return error.Invalid;
        _ = try r.i32_(); // dependent_typeid_count, which may exceed the list
        const seq_end = try r.dheader();
        const n = try r.u32_();
        // Each TypeIdentifierWithSize takes at least 24 bytes.
        if (r.pos > seq_end or n > (seq_end - r.pos) / 24) return error.Invalid;
        const deps = try alloc.alloc(Dependency, n);
        errdefer alloc.free(deps);
        for (deps) |*d| {
            d.* = try readWithSize(&r);
            if (d.key.kind() != expect) return error.Invalid;
        }
        if (r.pos != seq_end) return error.Invalid;
        try r.skipTo(twd_end);
        try r.skipTo(m.end);
        try topics.append(alloc, .{ .key = own.key, .dependencies = deps });
        if (expect == wire.EK_MINIMAL) seen_minimal = true;
    }
    if (!seen_minimal) return error.Invalid;
    return topics.toOwnedSlice(alloc);
}

/// The minimal type identifiers TypeInformation lists the minimal topic
/// type as depending on, as a peer announced them; the list may be short of
/// all of them. Null when TypeInformation doesn't parse.
pub fn minimalDependencies(alloc: std.mem.Allocator, type_information: []const u8) error{OutOfMemory}!?[]TypeKey {
    const topics = parseInformationWire(alloc, type_information) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer {
        for (topics) |t| alloc.free(t.dependencies);
        alloc.free(topics);
    }
    for (topics) |t| {
        if (t.key.kind() != wire.EK_MINIMAL) continue;
        const keys = try alloc.alloc(TypeKey, t.dependencies.len);
        for (keys, t.dependencies) |*k, d| k.* = d.key;
        return keys;
    }
    return null;
}

/// The minimal type identifier in TypeInformation, as a peer announced it,
/// or null when it doesn't parse. Read little-endian, as implementations
/// send it: TypeInformation in a big-endian parameter list gives null.
pub fn minimalKeyOf(type_information: []const u8) ?TypeKey {
    return keyOf(type_information, ID_MINIMAL, wire.EK_MINIMAL);
}

/// The complete type identifier in TypeInformation, as `minimalKeyOf`.
pub fn completeKeyOf(type_information: []const u8) ?TypeKey {
    return keyOf(type_information, ID_COMPLETE, wire.EK_COMPLETE);
}

fn keyOf(type_information: []const u8, id: u32, kind: u8) ?TypeKey {
    var r: Reader = .{ .buf = type_information };
    const end = r.dheader() catch return null;
    while (wire.nextMember(&r, end) catch return null) |m| {
        if (m.id == id) {
            r.pos = m.start;
            _ = r.dheader() catch return null;
            const own = readWithSize(&r) catch return null;
            return if (own.key.kind() == kind) own.key else null;
        }
        r.skipTo(m.end) catch return null;
    }
    return null;
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Metadata built the way zidl builds it: for test types whose TypeObjects
/// are arbitrary bytes behind a DHEADER.
pub const TestMetadata = struct {
    type_information: []u8,
    type_objects: []u8,

    pub fn deinit(self: TestMetadata, alloc: std.mem.Allocator) void {
        alloc.free(self.type_information);
        alloc.free(self.type_objects);
    }

    pub const Type = struct { key: TypeKey, object: []const u8 };

    /// `minimal[0]` and `complete[0]` are the topic types; the rest are
    /// their dependencies.
    pub fn build(alloc: std.mem.Allocator, minimal: []const Type, complete: []const Type) !TestMetadata {
        var info: Writer = .{};
        errdefer info.deinit(alloc);
        const dh = try info.reserve(alloc);
        inline for (.{ ID_MINIMAL, ID_COMPLETE }, 0..) |id, i| {
            const types = if (i == 0) minimal else complete;
            const m = try info.member(alloc, id);
            const twd = try info.reserve(alloc);
            try writeWithSize(&info, alloc, .{ .key = types[0].key, .size = objectSize(types[0].object) });
            try info.i32_(alloc, @intCast(types.len - 1));
            const seq = try info.reserve(alloc);
            try info.u32_(alloc, @intCast(types.len - 1));
            for (types[1..]) |t| try writeWithSize(&info, alloc, .{ .key = t.key, .size = objectSize(t.object) });
            info.patch(seq);
            info.patch(twd);
            info.patch(m);
        }
        info.patch(dh);

        var pairs: Writer = .{};
        errdefer pairs.deinit(alloc);
        const seq = try pairs.reserve(alloc);
        try pairs.u32_(alloc, @intCast(minimal.len + complete.len));
        for ([_][]const Type{ minimal, complete }) |types| for (types) |t| {
            try wire.writeIdentifier(&pairs, alloc, t.key);
            const odh = try pairs.reserve(alloc);
            try pairs.bytes(alloc, t.object);
            pairs.patch(odh);
        };
        pairs.patch(seq);
        const type_objects = try pairs.buf.toOwnedSlice(alloc);
        errdefer alloc.free(type_objects);
        return .{ .type_information = try info.buf.toOwnedSlice(alloc), .type_objects = type_objects };
    }

    fn objectSize(object: []const u8) u32 {
        return @intCast(4 + object.len);
    }
};

pub fn testHash(kind: u8, fill: u8) TypeKey {
    var h: [15]u8 = @splat(fill);
    h[0] = kind;
    return .{ .hash = h };
}

fn readPairs(alloc: std.mem.Allocator, bytes: []const u8) ![]Object {
    return parseObjectsWire(alloc, bytes);
}

test "registered metadata is announced and served by identifier" {
    const alloc = testing.allocator;
    const md = try TestMetadata.build(alloc, &.{
        .{ .key = testHash(wire.EK_MINIMAL, 1), .object = "topic-min" },
        .{ .key = testHash(wire.EK_MINIMAL, 2), .object = "dep-min" },
    }, &.{
        .{ .key = testHash(wire.EK_COMPLETE, 1), .object = "topic-complete" },
        .{ .key = testHash(wire.EK_COMPLETE, 2), .object = "dep-complete" },
    });
    defer md.deinit(alloc);

    var reg = Registry.init(alloc);
    defer reg.deinit();
    try reg.register("T", md.type_information, md.type_objects);
    try testing.expectEqualSlices(u8, md.type_information, reg.typeInformation("T").?);
    try testing.expect(reg.typeInformation("U") == null);
    try testing.expect(reg.minimalKey("T").?.eql(testHash(wire.EK_MINIMAL, 1)));
    try testing.expect(minimalKeyOf(md.type_information).?.eql(testHash(wire.EK_MINIMAL, 1)));
    try testing.expect(minimalKeyOf(md.type_information[0..10]) == null);
    // The same bytes again succeed; different ones don't.
    try reg.register("T", md.type_information, md.type_objects);
    try testing.expectError(error.ConflictingTypeMetadata, reg.register("T", md.type_information, md.type_objects[0 .. md.type_objects.len - 1]));

    // getTypes: known types once each, unknown ones left out, at an offset
    // that changes padding.
    var w: Writer = .{};
    defer w.deinit(alloc);
    try w.bytes(alloc, &.{ 0, 0, 0 });
    w.origin = 3;
    try reg.writeTypes(&w, alloc, &.{ testHash(wire.EK_COMPLETE, 2), testHash(wire.EK_MINIMAL, 9), testHash(wire.EK_COMPLETE, 2), testHash(wire.EK_MINIMAL, 1) });
    const got = try readPairs(alloc, w.buf.items[3..]);
    defer alloc.free(got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expect(got[0].key.eql(testHash(wire.EK_COMPLETE, 2)));
    try testing.expectEqualStrings("dep-complete", got[0].bytes[4..]);
    try testing.expect(got[1].key.eql(testHash(wire.EK_MINIMAL, 1)));

    // getTypeDependencies: a topic type's, from its TypeInformation.
    var dw: Writer = .{};
    defer dw.deinit(alloc);
    try reg.writeDependencies(&dw, alloc, &.{ testHash(wire.EK_MINIMAL, 1), testHash(wire.EK_MINIMAL, 2) });
    var r: Reader = .{ .buf = dw.buf.items };
    _ = try r.dheader();
    try testing.expectEqual(@as(u32, 1), try r.u32_());
    const d = try readWithSize(&r);
    try testing.expect(d.key.eql(testHash(wire.EK_MINIMAL, 2)));
    try testing.expectEqual(@as(u32, 4 + "dep-min".len), d.size);
}

test "a whole component is served as its members" {
    const alloc = testing.allocator;
    const member = struct {
        fn key(kind: u8, index: i32) TypeKey {
            return .{ .scc = .{ .kind = kind, .hash = @splat(7), .length = 2, .index = index } };
        }
    }.key;
    // Recursive topic type: announced as its member, with the component's
    // other member listed as a dependency.
    const info_types_min = [_]TestMetadata.Type{
        .{ .key = member(wire.EK_MINIMAL, 1), .object = "node" },
        .{ .key = member(wire.EK_MINIMAL, 2), .object = "seq" },
    };
    const md = try TestMetadata.build(alloc, &info_types_min, &.{
        .{ .key = member(wire.EK_COMPLETE, 1), .object = "node-c" },
        .{ .key = member(wire.EK_COMPLETE, 2), .object = "seq-c" },
    });
    defer md.deinit(alloc);
    var reg = Registry.init(alloc);
    defer reg.deinit();
    try reg.register("Node", md.type_information, md.type_objects);

    var w: Writer = .{};
    defer w.deinit(alloc);
    try reg.writeTypes(&w, alloc, &.{member(wire.EK_MINIMAL, 0)});
    const got = try readPairs(alloc, w.buf.items);
    defer alloc.free(got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expect(got[0].key.eql(member(wire.EK_MINIMAL, 1)));
    try testing.expect(got[1].key.eql(member(wire.EK_MINIMAL, 2)));

    // A request's component length is not counted up to: one claiming the
    // largest length names another component, answered at once with nothing.
    var huge = member(wire.EK_MINIMAL, 0);
    huge.scc.length = std.math.maxInt(i32);
    var w2: Writer = .{};
    defer w2.deinit(alloc);
    try reg.writeTypes(&w2, alloc, &.{huge});
    const none = try readPairs(alloc, w2.buf.items);
    defer alloc.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "metadata that doesn't parse, or misses a dependency's TypeObject, is rejected" {
    const alloc = testing.allocator;
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const md = try TestMetadata.build(alloc, &.{
        .{ .key = testHash(wire.EK_MINIMAL, 1), .object = "a" },
        .{ .key = testHash(wire.EK_MINIMAL, 2), .object = "b" },
    }, &.{.{ .key = testHash(wire.EK_COMPLETE, 1), .object = "c" }});
    defer md.deinit(alloc);
    try testing.expectError(error.InvalidTypeInformation, reg.register("T", md.type_information[0 .. md.type_information.len - 2], md.type_objects));
    try testing.expectError(error.InvalidTypeObjects, reg.register("T", md.type_information, md.type_objects[0 .. md.type_objects.len - 1]));
    try testing.expectError(error.InvalidTypeObjects, reg.register("T", md.type_information, &.{}));

    // A TypeObject table without the dependency the TypeInformation lists.
    const other = try TestMetadata.build(alloc, &.{.{ .key = testHash(wire.EK_MINIMAL, 1), .object = "a" }}, &.{.{ .key = testHash(wire.EK_COMPLETE, 1), .object = "c" }});
    defer other.deinit(alloc);
    try testing.expectError(error.InvalidTypeInformation, reg.register("T", md.type_information, other.type_objects));
    try testing.expect(reg.typeInformation("T") == null);
    // Fine on its own.
    try reg.register("T", other.type_information, other.type_objects);

    // One member of a two-member component: it couldn't be served whole.
    const half: TypeKey = .{ .scc = .{ .kind = wire.EK_MINIMAL, .hash = @splat(9), .length = 2, .index = 1 } };
    var half_c = half;
    half_c.scc.kind = wire.EK_COMPLETE;
    const partial = try TestMetadata.build(alloc, &.{.{ .key = half, .object = "m1" }}, &.{.{ .key = half_c, .object = "m1-c" }});
    defer partial.deinit(alloc);
    try testing.expectError(error.InvalidTypeObjects, reg.register("P", partial.type_information, partial.type_objects));
}

test "registration failing to allocate leaves nothing behind" {
    const alloc = testing.allocator;
    const md = try TestMetadata.build(alloc, &.{
        .{ .key = testHash(wire.EK_MINIMAL, 1), .object = "a" },
        .{ .key = testHash(wire.EK_MINIMAL, 2), .object = "b" },
    }, &.{.{ .key = testHash(wire.EK_COMPLETE, 1), .object = "c" }});
    defer md.deinit(alloc);
    const Ctx = struct {
        fn run(a: std.mem.Allocator, m: TestMetadata) !void {
            var reg = Registry.init(a);
            defer reg.deinit();
            try reg.register("T", m.type_information, m.type_objects);
        }
    };
    try testing.checkAllAllocationFailures(alloc, Ctx.run, .{md});
}
