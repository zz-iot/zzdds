//! The shared-memory payload segment (`docs/design/shmem-payload-segments.md`,
//! The segment and The reader table): memory a participant's writers
//! serialize large payloads into, so that readers on the same host can be
//! lent a payload where it lies rather than sent a copy.
//!
//! A segment is a control area and extents, shared objects named from the
//! owner's participant key (`platform.Object`). The owner (`Segment`) maps
//! them all read-write, cuts its extents into chunks, and alone frees and
//! reuses a chunk. A reader participant (`Remote`) maps the control area
//! read-write and extents read-only, claims an entry in the reader table, and
//! changes only that entry and its own counts in chunk headers.
//!
//! Every shared field is an atomic of 32 bits or less, as in the inbox, so
//! 32-bit targets have them all lock-free. Nothing in the control area can
//! make a reader read outside its mappings, and nothing a reader writes can
//! make the owner reuse a chunk another reader holds.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const Mutex = @import("../../util/mutex.zig").Mutex;

pub const Key = platform.Key;

/// The control area's layout version. Bump it whenever the layout or the
/// protocol over it changes.
pub const version: u32 = 1;

/// "zzsg", little-endian.
const magic: u32 = 0x6773_7a7a;

/// The header, the extent table and each reader-table entry start on a line
/// of this size, as the inbox's parts do.
const line = 128;

/// The smallest size class, and the step of chunk headers in a regular
/// extent: the chunk at offset `o` uses the header at `o / chunk_unit`.
pub const chunk_unit = 4096;

/// A slab: the part of a regular extent that serves one size class at a time.
/// Also the largest size class; a larger payload gets a dedicated extent.
pub const slab_bytes = 1024 * 1024;

/// Size classes: powers of two from `chunk_unit` to `slab_bytes`.
const classes = std.math.log2_int(u32, slab_bytes / chunk_unit) + 1;

/// More extents than a segment can have: every extent is at least
/// `slab_bytes`, and the cap is below 4 GiB.
pub const max_extents = 4096;

const A32 = std.atomic.Value(u32);
const A16 = std.atomic.Value(u16);

pub const Config = struct {
    /// Each regular extent: a multiple of 1 MiB.
    extent_bytes: u32 = 8 * 1024 * 1024,
    /// The cap on all extents, regular and dedicated: below 4 GiB, as a u32
    /// is, and at least one regular extent.
    max_bytes: u32 = 256 * 1024 * 1024,
    /// Reader-table entries: the most reader participants lent payloads at
    /// once.
    readers: u32 = 64,

    pub const max_readers = 1024;

    /// Within the limits. The largest control area, about 2 GiB, has a size
    /// a 32-bit `usize` holds; whether there is room to map it is for
    /// creating it to find.
    pub fn valid(self: Config) bool {
        if (self.readers < 1 or self.readers > max_readers) return false;
        if (self.extent_bytes < slab_bytes or self.extent_bytes % slab_bytes != 0) return false;
        return self.max_bytes >= self.extent_bytes;
    }

    comptime {
        std.debug.assert(Layout.of(max_readers, std.math.maxInt(u32)).size() <= std.math.maxInt(u32));
    }
};

/// Where the control area's parts are, from the reader count and the cap.
const Layout = struct {
    readers: u32,
    /// Extent-table entries.
    entries: u32,
    /// Chunk headers: one per `chunk_unit` of the cap, which is the most the
    /// extents can need, since a dedicated extent takes one header for at
    /// least a slab's bytes.
    headers: u32,
    header_size: u32,

    fn of(readers: u32, max_bytes: u32) Layout {
        return .{
            .readers = readers,
            .entries = @min(max_bytes / slab_bytes, max_extents),
            .headers = max_bytes / chunk_unit,
            // length and generation, then a u16 count per reader.
            .header_size = std.mem.alignForward(u32, 8 + 2 * readers, 4),
        };
    }

    const table_offset: u64 = line;
    const table_entry = 16;

    fn readersOffset(self: Layout) u64 {
        return std.mem.alignForward(u64, table_offset + @as(u64, self.entries) * table_entry, line);
    }

    fn headersOffset(self: Layout) u64 {
        return self.readersOffset() + @as(u64, self.readers) * line;
    }

    fn size(self: Layout) u64 {
        return self.headersOffset() + @as(u64, self.headers) * self.header_size;
    }
};

/// What an extent is, in its table entry.
const Kind = enum(u32) {
    /// Cut into slabs of size classes.
    regular = 1,
    /// One chunk, for one payload larger than a slab at a time.
    dedicated = 2,
    _,
};

/// A reader-table entry's state. Only the entry's reader sets the first
/// three, and only the owner sets `freeing`.
pub const State = enum(u2) {
    /// References may be lent to it.
    active = 0,
    /// It matches none of the owner's writers any more, and holds nothing:
    /// the owner frees it once nothing is lent to it.
    departing = 1,
    /// It can't map an extent: the owner sends to it inline from now on.
    copies_only = 2,
    /// Freed, or being freed. A reader that finds its entry so claims
    /// another, and one that claims the entry free sets it active.
    freeing = 3,
};

/// An entry's state word: its state in the low two bits, and above them the
/// times the entry has been freed. A reader that compares the whole word
/// acts only on a state of its own tenure, never a later holder's.
const Word = struct {
    fn state(w: u32) State {
        return @fromBackingInt(@as(u2, @truncate(w)));
    }

    fn with(w: u32, s: State) u32 {
        return (w & ~@as(u32, 3)) | @backingInt(s);
    }

    /// Freed once more.
    fn freed(w: u32) u32 {
        return with(w +% 4, .freeing);
    }
};

/// A reference to a chunk, as `PID_ZZDDS_PAYLOAD_REF` carries it, but for
/// the segment's key.
pub const Ref = struct {
    extent: u32,
    offset: u32,
    /// The payload's bytes.
    length: u32,
    generation: u32,
    /// The bytes lending it added to the reader's `outstanding`: what the
    /// reader gives back.
    charge: u32,
};

/// A view of a control area's bytes, for the owner or a reader.
const Control = struct {
    base: [*]align(std.heap.page_size_min) u8,
    layout: Layout,

    /// Formats `bytes`, zeroed as a new mapping is, as an empty segment's
    /// control area.
    fn format(bytes: []align(std.heap.page_size_min) u8, config: Config) Control {
        const self: Control = .{ .base = bytes.ptr, .layout = Layout.of(config.readers, config.max_bytes) };
        std.debug.assert(bytes.len >= self.layout.size());
        self.at(A32, 4).store(version, .monotonic);
        self.at(A32, 8).store(config.readers, .monotonic);
        self.at(A32, 12).store(config.max_bytes, .monotonic);
        self.at(A32, 16).store(config.extent_bytes, .monotonic);
        // Last, so a reader that sees the magic sees the rest.
        self.at(A32, 0).store(magic, .release);
        return self;
    }

    /// Views a control area that its owner formatted, checking it is one that
    /// fits `bytes`.
    fn attach(bytes: []align(std.heap.page_size_min) u8) error{BadSegment}!Control {
        if (bytes.len < line) return error.BadSegment;
        const probe: Control = .{ .base = bytes.ptr, .layout = undefined };
        if (probe.at(A32, 0).load(.acquire) != magic) return error.BadSegment;
        if (probe.at(A32, 4).load(.monotonic) != version) return error.BadSegment;
        const readers = probe.at(A32, 8).load(.monotonic);
        const max_bytes = probe.at(A32, 12).load(.monotonic);
        if (readers < 1 or readers > Config.max_readers or max_bytes < slab_bytes) return error.BadSegment;
        const layout = Layout.of(readers, max_bytes);
        if (layout.size() > bytes.len) return error.BadSegment;
        return .{ .base = bytes.ptr, .layout = layout };
    }

    fn at(self: Control, comptime T: type, offset: u64) *T {
        return @ptrCast(@alignCast(self.base + @as(usize, @intCast(offset))));
    }

    /// Extents begun: only grows. Every extent below it may exist, finished
    /// or not.
    fn begun(self: Control) *A32 {
        return self.at(A32, 20);
    }

    /// Extent `i`'s size: 0 until it is finished, and then only it is read.
    fn extentSize(self: Control, i: u32) *A32 {
        return self.at(A32, Layout.table_offset + @as(u64, i) * Layout.table_entry);
    }

    fn extentKind(self: Control, i: u32) *A32 {
        return self.at(A32, Layout.table_offset + @as(u64, i) * Layout.table_entry + 4);
    }

    /// The index of extent `i`'s first chunk header.
    fn extentBase(self: Control, i: u32) *A32 {
        return self.at(A32, Layout.table_offset + @as(u64, i) * Layout.table_entry + 8);
    }

    /// Entry `e`'s holder: 0 when free, otherwise the reader's key.
    fn holder(self: Control, e: u32) *A32 {
        return self.at(A32, self.layout.readersOffset() + @as(u64, e) * line);
    }

    fn state(self: Control, e: u32) *A32 {
        return self.at(A32, self.layout.readersOffset() + @as(u64, e) * line + 4);
    }

    /// The bytes of chunks lent to entry `e`'s reader and not given back.
    fn outstanding(self: Control, e: u32) *A32 {
        return self.at(A32, self.layout.readersOffset() + @as(u64, e) * line + 8);
    }

    fn header(self: Control, h: u32) u64 {
        return self.layout.headersOffset() + @as(u64, h) * self.layout.header_size;
    }

    /// Chunk header `h`'s payload length.
    fn length(self: Control, h: u32) *A32 {
        return self.at(A32, self.header(h));
    }

    /// Chunk header `h`'s generation: bumped each time the chunk is freed.
    fn generation(self: Control, h: u32) *A32 {
        return self.at(A32, self.header(h) + 4);
    }

    /// The references to chunk `h` lent to entry `e`'s reader and not given
    /// back.
    fn count(self: Control, h: u32, e: u32) *A16 {
        return self.at(A16, self.header(h) + 8 + 2 * @as(u64, e));
    }

    /// The header of the chunk at `offset` in `extent`, if that is a chunk
    /// of a finished extent. Checks what the control area says, which a
    /// reader doesn't trust.
    fn headerOf(self: Control, extent: u32, offset: u32) ?u32 {
        if (extent >= self.layout.entries or extent >= self.begun().load(.acquire)) return null;
        const size = self.extentSize(extent).load(.acquire);
        if (size == 0 or offset >= size) return null;
        const rel: u32 = switch (@as(Kind, @fromBackingInt(@intCast(self.extentKind(extent).load(.monotonic))))) {
            .regular => if (offset % chunk_unit == 0) offset / chunk_unit else return null,
            .dedicated => if (offset == 0) 0 else return null,
            _ => return null,
        };
        const h = @as(u64, self.extentBase(extent).load(.monotonic)) + rel;
        return if (h < self.layout.headers) @intCast(h) else null;
    }
};

/// Subtracts `n` from `v`, stopping at 0: what a reader gives back can't
/// take a count below what was lent, whatever it sends.
fn subtractAtMost(comptime T: type, v: *std.atomic.Value(T), n: T) void {
    var cur = v.load(.monotonic);
    while (cur != 0) {
        // Release: the reader's reads of the chunk happen before the owner,
        // which acquires the count, can reuse it.
        cur = v.cmpxchgWeak(cur, cur -| n, .release, .monotonic) orelse return;
    }
}

// ── The owner ────────────────────────────────────────────────────────────────

/// A chunk the owner handed out: the caller holds it until `release`.
pub const Chunk = struct {
    extent: u32,
    offset: u32,
    /// What the chunk takes: its size class, or its dedicated extent's size.
    /// Lending it charges this much against a reader's quota.
    size: u32,
    /// The whole chunk, which the owner writes the payload into.
    bytes: []u8,
};

pub const Swept = struct {
    /// Retired chunks freed, their counts all zero.
    chunks: u32 = 0,
    /// Departed entries freed.
    entries: u32 = 0,
};

/// A participant's own segment.
pub const Segment = struct {
    gpa: std.mem.Allocator,
    dir: platform.Dir,
    key: Key,
    config: Config,
    control_mapping: platform.Mapping,
    control: Control,

    /// Over all that follows, and every write to the reader table and chunk
    /// headers the owner makes. Never held while waiting on anything.
    mu: Mutex = .{},
    /// Finished extents, by index.
    extents: std.ArrayListUnmanaged(Extent) = .empty,
    /// Their bytes, within `config.max_bytes`.
    bytes: u64 = 0,
    /// Chunk headers the extents use: each takes the next ones.
    headers_used: u32 = 0,
    /// Per size class, the slabs with a free chunk.
    partial: [classes]std.ArrayListUnmanaged(SlabId) = @splat(.empty),
    /// Slabs no class uses.
    free_slabs: std.ArrayListUnmanaged(SlabId) = .empty,
    /// Slabs in regular extents. Each list above has room for all of them,
    /// so a free never allocates.
    slabs: u32 = 0,
    /// Chunks released while still lent: freed once their counts are all
    /// zero.
    retired: std.ArrayListUnmanaged(ChunkId) = .empty,
    /// Chunks handed out and not yet freed. `retired` has room for them all.
    live: u32 = 0,
    /// For tests: the next extent fails once it has been begun.
    fail_next_extent: bool = false,

    const Extent = struct {
        mapping: platform.Mapping,
        size: u32,
        kind: Kind,
        /// Its first chunk header.
        base: u32,
        /// Regular: its slabs.
        slabs: []Slab,
        /// Dedicated: its chunk is handed out or retired.
        busy: bool = false,
    };

    const SlabId = packed struct { extent: u32, slab: u32 };
    const ChunkId = struct { extent: u32, offset: u32 };

    pub const CreateError = error{ InvalidConfig, OutOfMemory } || platform.MapError;

    /// Creates `key`'s control area, empty: extents come as chunks are
    /// needed. `dir`'s token must be set.
    pub fn create(gpa: std.mem.Allocator, dir: *const platform.Dir, key: Key, config: Config) CreateError!*Segment {
        if (!config.valid()) return error.InvalidConfig;
        const size: usize = @intCast(Layout.of(config.readers, config.max_bytes).size());
        const mapping = try platform.Mapping.create(dir, key, .control, size);
        errdefer {
            platform.removeObject(dir, key, .control);
            mapping.unmap();
        }
        const self = try gpa.create(Segment);
        self.* = .{
            .gpa = gpa,
            .dir = dir.*,
            .key = key,
            .config = config,
            .control_mapping = mapping,
            .control = Control.format(mapping.bytes, config),
        };
        return self;
    }

    /// Unmaps and removes the whole segment: the participant's clean close.
    /// Readers keep their mappings, which stay valid until they unmap them.
    pub fn destroy(self: *Segment) void {
        const begun = self.control.begun().load(.monotonic);
        self.abandon();
        var i: u32 = 0;
        while (i < begun) : (i += 1) platform.removeObject(&self.dir, self.key, .{ .extent = i });
        platform.removeObject(&self.dir, self.key, .control);
        self.gpa.destroy(self);
    }

    /// Unmaps everything and frees this process's memory, removing nothing:
    /// what a crash leaves.
    fn abandon(self: *Segment) void {
        for (self.extents.items) |e| {
            e.mapping.unmap();
            self.gpa.free(e.slabs);
        }
        self.extents.deinit(self.gpa);
        for (&self.partial) |*p| p.deinit(self.gpa);
        self.free_slabs.deinit(self.gpa);
        self.retired.deinit(self.gpa);
        self.control_mapping.unmap();
        self.mu.deinit();
    }

    pub const AllocError = error{
        /// No chunk fits under the cap, even after the retired chunks were
        /// scanned, or an extent couldn't be created.
        OutOfResources,
        OutOfMemory,
    };

    /// A chunk for a payload of `len` bytes, its length 0 until `setLength`.
    pub fn alloc(self: *Segment, len: usize) AllocError!Chunk {
        if (len > self.config.max_bytes) return error.OutOfResources;
        self.mu.lock();
        defer self.mu.unlock();
        try self.retired.ensureTotalCapacity(self.gpa, self.live + 1);
        if (len <= slab_bytes) {
            const c = classOf(len);
            if (self.fromClass(c)) |ch| return ch;
            if (self.scanRetired() > 0) if (self.fromClass(c)) |ch| return ch;
            _ = try self.grow(.regular, self.config.extent_bytes);
            return self.fromClass(c).?;
        }
        const need = std.mem.alignForward(u64, len, std.heap.pageSize());
        if (need > self.config.max_bytes) return error.OutOfResources;
        if (self.dedicated(@intCast(need))) |ch| return ch;
        if (self.scanRetired() > 0) if (self.dedicated(@intCast(need))) |ch| return ch;
        const i = try self.grow(.dedicated, @intCast(need));
        self.extents.items[i].busy = true;
        return self.handOut(i, 0, self.extents.items[i].size);
    }

    fn classOf(len: usize) u8 {
        if (len <= chunk_unit) return 0;
        return @intCast(std.math.log2_int_ceil(usize, len) - std.math.log2_int(usize, chunk_unit));
    }

    fn classSize(c: u8) u32 {
        return @as(u32, chunk_unit) << @intCast(c);
    }

    /// A free chunk of class `c`, from a slab that has one or a free slab.
    fn fromClass(self: *Segment, c: u8) ?Chunk {
        const list = &self.partial[c];
        if (list.items.len == 0) {
            const sid = self.free_slabs.pop() orelse return null;
            const slab = self.slabOf(sid);
            slab.* = .{ .class = c };
            slab.fill(slab_bytes / classSize(c));
            list.appendAssumeCapacity(sid);
        }
        const sid = list.items[list.items.len - 1];
        const slab = self.slabOf(sid);
        const i = slab.take();
        if (slab.full()) _ = list.pop();
        return self.handOut(sid.extent, sid.slab * slab_bytes + i * classSize(c), classSize(c));
    }

    /// The smallest free dedicated extent of at least `need` bytes.
    fn dedicated(self: *Segment, need: u32) ?Chunk {
        var best: ?u32 = null;
        for (self.extents.items, 0..) |e, i| {
            if (e.kind != .dedicated or e.busy or e.size < need) continue;
            if (best == null or e.size < self.extents.items[best.?].size) best = @intCast(i);
        }
        const i = best orelse return null;
        self.extents.items[i].busy = true;
        return self.handOut(i, 0, self.extents.items[i].size);
    }

    fn slabOf(self: *Segment, sid: SlabId) *Slab {
        return &self.extents.items[sid.extent].slabs[sid.slab];
    }

    fn handOut(self: *Segment, extent: u32, offset: u32, size: u32) Chunk {
        self.live += 1;
        self.control.length(self.headerOf(extent, offset)).store(0, .release);
        const e = &self.extents.items[extent];
        return .{ .extent = extent, .offset = offset, .size = size, .bytes = e.mapping.bytes[offset..][0..size] };
    }

    fn headerOf(self: *const Segment, extent: u32, offset: u32) u32 {
        const e = self.extents.items[extent];
        return e.base + if (e.kind == .regular) offset / chunk_unit else 0;
    }

    /// Creates the next extent, of `size` bytes, and returns its index.
    ///
    /// It adds one to the begun count first, then creates the object, and
    /// only then stores its size, which finishes it. A creation that fails
    /// leaves its entry unfinished, and the next one retries that entry, so
    /// failures never use up the table. A crash between the two leaves an
    /// object below the begun count, where the reaper finds it.
    fn grow(self: *Segment, kind: Kind, size: u32) AllocError!u32 {
        if (self.bytes + size > self.config.max_bytes) return error.OutOfResources;
        const index: u32 = @intCast(self.extents.items.len);
        // Within the table: every extent is at least a slab, so the cap is
        // reached first, but the table is never indexed past its end.
        if (index >= self.control.layout.entries) return error.OutOfResources;
        const headers: u32 = if (kind == .regular) size / chunk_unit else 1;
        if (self.headers_used + headers > self.control.layout.headers) return error.OutOfResources;

        // Room for everything a free will need, so that it never allocates.
        try self.extents.ensureUnusedCapacity(self.gpa, 1);
        const n_slabs: u32 = if (kind == .regular) size / slab_bytes else 0;
        const slabs = try self.gpa.alloc(Slab, n_slabs);
        errdefer self.gpa.free(slabs);
        @memset(slabs, .{});
        const total = self.slabs + n_slabs;
        try self.free_slabs.ensureTotalCapacity(self.gpa, total);
        for (&self.partial) |*p| try p.ensureTotalCapacity(self.gpa, total);

        const begun = self.control.begun();
        if (begun.load(.monotonic) == index) {
            begun.store(index + 1, .release);
        } else std.debug.assert(begun.load(.monotonic) == index + 1); // the last one failed

        if (self.fail_next_extent) {
            self.fail_next_extent = false;
            return error.OutOfResources;
        }
        const object: platform.Object = .{ .extent = index };
        const mapping = platform.Mapping.create(&self.dir, self.key, object, size) catch |err| switch (err) {
            // Left by an earlier participant with this key, whose reaper
            // stopped partway.
            error.AlreadyExists => blk: {
                platform.removeObject(&self.dir, self.key, object);
                break :blk platform.Mapping.create(&self.dir, self.key, object, size) catch return error.OutOfResources;
            },
            else => return error.OutOfResources,
        };
        self.control.extentKind(index).store(@backingInt(kind), .monotonic);
        self.control.extentBase(index).store(self.headers_used, .monotonic);
        // Last: a reader that sees the size sees the rest.
        self.control.extentSize(index).store(size, .release);

        self.extents.appendAssumeCapacity(.{ .mapping = mapping, .size = size, .kind = kind, .base = self.headers_used, .slabs = slabs });
        self.bytes += size;
        self.headers_used += headers;
        self.slabs = total;
        var s: u32 = n_slabs;
        while (s > 0) {
            s -= 1;
            self.free_slabs.appendAssumeCapacity(.{ .extent = index, .slab = s });
        }
        return index;
    }

    /// The chunk handed out whose bytes start at `ptr`: a loan coming back.
    /// Null if `ptr` starts no chunk handed out.
    pub fn chunkAt(self: *Segment, ptr: [*]const u8) ?Chunk {
        self.mu.lock();
        defer self.mu.unlock();
        const p = @intFromPtr(ptr);
        for (self.extents.items, 0..) |*e, i| {
            const base = @intFromPtr(e.mapping.bytes.ptr);
            if (p < base or p >= base + e.size) continue;
            const offset: u32 = @intCast(p - base);
            const size: u32 = switch (e.kind) {
                .dedicated => if (offset == 0 and e.busy) e.size else return null,
                .regular => blk: {
                    const slab = e.slabs[offset / slab_bytes];
                    if (slab.class == Slab.none) return null;
                    const cs = classSize(slab.class);
                    if (offset % cs != 0 or slab.isFree((offset % slab_bytes) / cs)) return null;
                    break :blk cs;
                },
                _ => unreachable,
            };
            return .{ .extent = @intCast(i), .offset = offset, .size = size, .bytes = e.mapping.bytes[offset..][0..size] };
        }
        return null;
    }

    /// Reader-table entries: the most readers lent to at once.
    pub fn entries(self: *const Segment) u32 {
        return self.config.readers;
    }

    /// Records the payload's length in `chunk`'s header, once it is written.
    pub fn setLength(self: *Segment, chunk: Chunk, len: u32) void {
        std.debug.assert(len <= chunk.size);
        self.mu.lock();
        defer self.mu.unlock();
        self.control.length(self.headerOf(chunk.extent, chunk.offset)).store(len, .release);
    }

    /// The last local holder lets `chunk` go. It is freed once no reader
    /// holds it, and until then retired.
    pub fn release(self: *Segment, chunk: Chunk) void {
        self.mu.lock();
        defer self.mu.unlock();
        const id: ChunkId = .{ .extent = chunk.extent, .offset = chunk.offset };
        if (self.unlent(id)) self.free(id) else self.retired.appendAssumeCapacity(id);
    }

    /// Whether no reader holds `id`: all its counts are zero.
    fn unlent(self: *const Segment, id: ChunkId) bool {
        const h = self.headerOf(id.extent, id.offset);
        var e: u32 = 0;
        while (e < self.config.readers) : (e += 1) {
            // Acquire: a reader's reads of the chunk happen before its give
            // back, and so before the chunk is reused.
            if (self.control.count(h, e).load(.acquire) != 0) return false;
        }
        return true;
    }

    /// Frees the retired chunks no reader holds any more.
    fn scanRetired(self: *Segment) u32 {
        var freed: u32 = 0;
        var i: usize = 0;
        while (i < self.retired.items.len) {
            const id = self.retired.items[i];
            if (!self.unlent(id)) {
                i += 1;
                continue;
            }
            _ = self.retired.swapRemove(i);
            self.free(id);
            freed += 1;
        }
        return freed;
    }

    /// Returns `id` to its size class or dedicated extent, with its
    /// generation bumped, so that a reference to its last use is refused.
    fn free(self: *Segment, id: ChunkId) void {
        const h = self.headerOf(id.extent, id.offset);
        const g = self.control.generation(h);
        g.store(g.load(.monotonic) +% 1, .release);
        self.control.length(h).store(0, .release);
        self.live -= 1;
        const e = &self.extents.items[id.extent];
        if (e.kind == .dedicated) {
            e.busy = false;
            return;
        }
        const sid: SlabId = .{ .extent = id.extent, .slab = id.offset / slab_bytes };
        const slab = self.slabOf(sid);
        const c = slab.class;
        const was_full = slab.full();
        slab.put((id.offset % slab_bytes) / classSize(c));
        if (slab.used == 0) {
            if (!was_full) {
                const list = &self.partial[c];
                const at = std.mem.indexOfScalar(SlabId, list.items, sid).?;
                _ = list.swapRemove(at);
            }
            slab.class = Slab.none;
            self.free_slabs.appendAssumeCapacity(sid);
        } else if (was_full) {
            self.partial[c].appendAssumeCapacity(sid);
        }
    }

    /// Frees what can be: retired chunks no reader holds, and departed
    /// entries with nothing lent. On the transport's sweep timer.
    pub fn sweep(self: *Segment) Swept {
        self.mu.lock();
        defer self.mu.unlock();
        var swept: Swept = .{ .chunks = self.scanRetired() };
        var e: u32 = 0;
        while (e < self.config.readers) : (e += 1) {
            const st = self.control.state(e);
            const w = st.load(.acquire);
            if (Word.state(w) != .departing) continue;
            if (self.control.outstanding(e).load(.acquire) != 0 or !self.entryUnlent(e)) continue;
            // Only if its reader hasn't rejoined meanwhile. From here it
            // can't, and the owner lends only to active entries, so its
            // counts stay zero.
            if (st.cmpxchgStrong(w, Word.with(w, .freeing), .acq_rel, .monotonic) != null) continue;
            self.clearEntry(e);
            swept.entries += 1;
        }
        return swept;
    }

    /// Whether every chunk's count for entry `e` is zero.
    fn entryUnlent(self: *const Segment, e: u32) bool {
        var h: u32 = 0;
        while (h < self.headers_used) : (h += 1) {
            if (self.control.count(h, e).load(.acquire) != 0) return false;
        }
        return true;
    }

    /// Zeroes entry `e`'s accounting and frees it. It stays `freeing`, with
    /// its freed count bumped, until its next holder sets it active: its
    /// last holder, rejoining, can't take it back.
    fn clearEntry(self: *Segment, e: u32) void {
        var h: u32 = 0;
        while (h < self.headers_used) : (h += 1) self.control.count(h, e).store(0, .monotonic);
        self.control.outstanding(e).store(0, .monotonic);
        // No reader changes a `freeing` word, and a dead one none at all.
        const st = self.control.state(e);
        st.store(Word.freed(st.load(.monotonic)), .monotonic);
        self.control.holder(e).store(0, .release);
    }

    /// Resets a dead reader's accounting: its count in every chunk header
    /// and its `outstanding` go to zero, its entry is freed, and the chunks
    /// only it held are freed. Only for an entry whose reader is dead: a
    /// live one's give-backs would then be counted against nothing.
    pub fn reset(self: *Segment, entry: u32) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.clearEntry(entry);
        _ = self.scanRetired();
    }

    /// The reader-table entry `key` holds and may be lent to: active.
    pub fn entryOf(self: *const Segment, key: Key) ?u32 {
        var e: u32 = 0;
        while (e < self.config.readers) : (e += 1) {
            if (self.control.holder(e).load(.acquire) == key and self.stateOf(e) == .active) return e;
        }
        return null;
    }

    /// The bytes lent to entry `e` and not given back.
    pub fn outstandingOf(self: *const Segment, e: u32) u32 {
        return self.control.outstanding(e).load(.acquire);
    }

    /// The reader-table entry `key` holds, whatever its state.
    pub fn entryHeldBy(self: *const Segment, key: Key) ?u32 {
        var e: u32 = 0;
        while (e < self.config.readers) : (e += 1) {
            if (self.control.holder(e).load(.acquire) == key) return e;
        }
        return null;
    }

    /// Entry `e`'s holder, 0 when free: for probing whether it lives.
    pub fn holderOf(self: *const Segment, e: u32) Key {
        return self.control.holder(e).load(.acquire);
    }

    pub fn stateOf(self: *const Segment, e: u32) State {
        return Word.state(self.control.state(e).load(.acquire));
    }

    /// Lends `chunk` to entry `entry`, held by `key`: adds one to its count
    /// in the chunk's header and the chunk's size to its `outstanding`, and
    /// returns the reference that carries them. Null, and nothing lent,
    /// unless the entry is `key`'s and active, the chunk's size fits within
    /// `quota` with what is lent already, and its count has room.
    pub fn lend(self: *Segment, entry: u32, key: Key, chunk: Chunk, quota: u32) ?Ref {
        self.mu.lock();
        defer self.mu.unlock();
        const ctl = self.control;
        if (ctl.holder(entry).load(.acquire) != key or self.stateOf(entry) != .active) return null;
        // Only the owner adds to these, under `mu`, so they can only have
        // shrunk by the time they are added to.
        const out = ctl.outstanding(entry);
        if (@as(u64, out.load(.monotonic)) + chunk.size > quota) return null;
        const h = self.headerOf(chunk.extent, chunk.offset);
        const count = ctl.count(h, entry);
        if (count.load(.monotonic) == std.math.maxInt(u16)) return null;
        _ = count.fetchAdd(1, .seq_cst);
        _ = out.fetchAdd(chunk.size, .seq_cst);
        // Its reader marks the entry departing before it reads
        // `outstanding`, to know whether anything is still on its way: so
        // either it sees this charge, or this sees the entry departing.
        if (Word.state(ctl.state(entry).load(.seq_cst)) != .active) {
            _ = count.fetchSub(1, .monotonic);
            _ = out.fetchSub(chunk.size, .monotonic);
            return null;
        }
        return .{
            .extent = chunk.extent,
            .offset = chunk.offset,
            .length = ctl.length(h).load(.monotonic),
            .generation = ctl.generation(h).load(.monotonic),
            .charge = chunk.size,
        };
    }

    /// Takes back what `lend` added for `ref`, whose message was dropped
    /// before its reader could read it. Nothing if the entry is no longer
    /// `key`'s: its accounting was reset meanwhile.
    pub fn takeBack(self: *Segment, entry: u32, key: Key, ref: Ref) void {
        self.mu.lock();
        defer self.mu.unlock();
        const ctl = self.control;
        if (ctl.holder(entry).load(.acquire) != key) return;
        subtractAtMost(u16, ctl.count(self.headerOf(ref.extent, ref.offset), entry), 1);
        subtractAtMost(u32, ctl.outstanding(entry), ref.charge);
    }
};

/// Which chunks of a slab are free: one bit each, up to 256 of `chunk_unit`.
const Slab = struct {
    class: u8 = none,
    used: u16 = 0,
    free: [8]u32 = @splat(0),

    const none = std.math.maxInt(u8);

    /// Marks its first `n` chunks free.
    fn fill(self: *Slab, n: u32) void {
        var i: u32 = 0;
        while (i < n) : (i += 1) self.free[i / 32] |= @as(u32, 1) << @intCast(i % 32);
    }

    fn full(self: *const Slab) bool {
        for (self.free) |w| if (w != 0) return false;
        return true;
    }

    /// Takes the first free chunk.
    fn take(self: *Slab) u32 {
        for (&self.free, 0..) |*w, i| {
            if (w.* == 0) continue;
            const b: u5 = @intCast(@ctz(w.*));
            w.* &= ~(@as(u32, 1) << b);
            self.used += 1;
            return @as(u32, @intCast(i)) * 32 + b;
        }
        unreachable;
    }

    fn isFree(self: *const Slab, i: u32) bool {
        return self.free[i / 32] & (@as(u32, 1) << @intCast(i % 32)) != 0;
    }

    fn put(self: *Slab, i: u32) void {
        self.free[i / 32] |= @as(u32, 1) << @intCast(i % 32);
        self.used -= 1;
    }
};

/// Removes `key`'s segment by name: every extent below the begun count its
/// control area records, finished or not, then the control area. For the
/// reaper of a dead participant; nothing on Windows, where the kernel removed
/// them when the participant's process ended.
pub fn remove(dir: *const platform.Dir, key: Key) void {
    if (comptime builtin.os.tag == .windows) return;
    // A control area that can't be mapped, empty after a crash while it was
    // created, has no extents: they come only after it is formatted. Its
    // name is removed all the same.
    const begun: u32 = blk: {
        const mapping = platform.Mapping.openReadOnly(dir, key, .control) catch break :blk 0;
        defer mapping.unmap();
        const ctl = Control.attach(mapping.bytes) catch break :blk 0;
        break :blk @min(ctl.begun().load(.acquire), max_extents);
    };
    var i: u32 = 0;
    while (i < begun) : (i += 1) platform.removeObject(dir, key, .{ .extent = i });
    platform.removeObject(dir, key, .control);
}

// ── A reader ─────────────────────────────────────────────────────────────────

/// A reader participant's view of another participant's segment: its
/// control area, and the extents references have named, mapped read-only
/// as they are first needed.
pub const Remote = struct {
    gpa: std.mem.Allocator,
    dir: platform.Dir,
    /// The segment's owner.
    key: Key,
    control_mapping: platform.Mapping,
    control: Control,
    /// Over `extents`.
    mu: Mutex = .{},
    extents: []?platform.Mapping,

    pub const AttachError = error{
        /// The owner has no segment.
        NotFound,
        /// Its control area couldn't be mapped.
        Unavailable,
        /// It isn't a control area of this layout version.
        BadSegment,
        OutOfMemory,
    };

    /// Maps `key`'s control area, read-write.
    pub fn attach(alloc: std.mem.Allocator, dir: *const platform.Dir, key: Key) AttachError!*Remote {
        const mapping = platform.Mapping.open(dir, key, .control) catch |err| return switch (err) {
            error.NotFound => error.NotFound,
            else => error.Unavailable,
        };
        errdefer mapping.unmap();
        const control = try Control.attach(mapping.bytes);
        const extents = try alloc.alloc(?platform.Mapping, control.layout.entries);
        errdefer alloc.free(extents);
        @memset(extents, null);
        const self = try alloc.create(Remote);
        self.* = .{ .gpa = alloc, .dir = dir.*, .key = key, .control_mapping = mapping, .control = control, .extents = extents };
        return self;
    }

    /// Unmaps the segment. Nothing read from it may be used afterwards.
    pub fn deinit(self: *Remote) void {
        for (self.extents) |m| if (m) |mapping| mapping.unmap();
        self.gpa.free(self.extents);
        self.control_mapping.unmap();
        self.mu.deinit();
        self.gpa.destroy(self);
    }

    /// Claims an entry for the reader `own`: the one it holds already,
    /// rejoined if it had departed, or else a free one. Null when every
    /// entry is someone else's.
    pub fn claim(self: *Remote, own: Key) ?u32 {
        std.debug.assert(own != 0);
        const ctl = self.control;
        var e: u32 = 0;
        while (e < ctl.layout.readers) : (e += 1) {
            const st = ctl.state(e);
            // The state word, then the holder. Only `own` makes itself the
            // holder, and it is here, so a holder of `own` now means the
            // word was read in `own`'s tenure.
            const w = st.load(.acquire);
            if (ctl.holder(e).load(.acquire) != own) continue;
            switch (Word.state(w)) {
                .active, .copies_only => return e,
                // Only from the word read: the owner frees it only from
                // departing, so one of the two wins, and once freed its
                // count has moved on.
                .departing => if (st.cmpxchgStrong(w, Word.with(w, .active), .acq_rel, .acquire) == null) return e,
                // Being freed: another one, below.
                .freeing => {},
            }
        }
        e = 0;
        while (e < ctl.layout.readers) : (e += 1) {
            // Acquire: the owner reset the entry before it freed it.
            if (ctl.holder(e).cmpxchgStrong(0, own, .acq_rel, .acquire) != null) continue;
            // Freed as `freeing`, or never used; its holder alone changes
            // it now.
            const st = ctl.state(e);
            st.store(Word.with(st.load(.monotonic), .active), .release);
            return e;
        }
        return null;
    }

    /// Marks `entry` departing: its reader matches none of the owner's
    /// writers any more, and holds nothing of the segment.
    pub fn depart(self: *Remote, entry: u32) void {
        self.setState(entry, .departing);
    }

    /// Marks `entry` copies-only: its reader can't map an extent, so the
    /// owner sends to it inline from now on.
    pub fn markCopiesOnly(self: *Remote, entry: u32) void {
        self.setState(entry, .copies_only);
    }

    /// The bytes lent to `entry` and not yet given back. Read after
    /// `depart`, it can only shrink: see `Segment.lend`.
    pub fn outstandingOf(self: *const Remote, entry: u32) u32 {
        return self.control.outstanding(entry).load(.seq_cst);
    }

    fn setState(self: *Remote, entry: u32, to: State) void {
        const st = self.control.state(entry);
        var cur = st.load(.acquire);
        // Never out of `freeing`, which is the owner's. Sequentially
        // consistent, for `depart` against `Segment.lend`.
        while (Word.state(cur) != .freeing) {
            cur = st.cmpxchgWeak(cur, Word.with(cur, to), .seq_cst, .acquire) orelse return;
        }
    }

    pub fn stateOf(self: *const Remote, entry: u32) State {
        return Word.state(self.control.state(entry).load(.acquire));
    }

    pub const ResolveError = error{
        /// The reference names no chunk the segment has lent: the wrong
        /// generation or length, or outside every finished extent.
        Refused,
        /// Its extent couldn't be mapped.
        Unmappable,
    };

    /// The payload `ref` names, mapping its extent read-only if needed. Valid
    /// until the reference is given back.
    pub fn resolve(self: *Remote, ref: Ref) ResolveError![]const u8 {
        const ctl = self.control;
        const h = ctl.headerOf(ref.extent, ref.offset) orelse return error.Refused;
        const size = ctl.extentSize(ref.extent).load(.acquire);
        if (ref.length > size - ref.offset) return error.Refused;
        if (ctl.generation(h).load(.acquire) != ref.generation or ctl.length(h).load(.acquire) != ref.length) return error.Refused;
        const bytes = try self.extent(ref.extent, size);
        return bytes[ref.offset..][0..ref.length];
    }

    fn extent(self: *Remote, i: u32, size: u32) error{Unmappable}![]const u8 {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.extents[i]) |m| return m.bytes;
        const m = platform.Mapping.openReadOnly(&self.dir, self.key, .{ .extent = i }) catch return error.Unmappable;
        if (m.bytes.len < size) {
            m.unmap();
            return error.Unmappable;
        }
        self.extents[i] = m;
        return m.bytes;
    }

    /// Gives back what lending `ref` to `entry` took: one from its count in
    /// the chunk's header, then `ref.charge` from its `outstanding`. Each is
    /// one atomic operation, so a crash leaves each done or not. A reference
    /// naming no chunk gives back only its charge.
    pub fn giveBack(self: *Remote, entry: u32, ref: Ref) void {
        const ctl = self.control;
        if (ctl.headerOf(ref.extent, ref.offset)) |h| subtractAtMost(u16, ctl.count(h, entry), 1);
        subtractAtMost(u32, ctl.outstanding(entry), ref.charge);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Two extents of 2 MiB, four readers.
const small: Config = .{ .extent_bytes = 2 * slab_bytes, .max_bytes = 8 * slab_bytes, .readers = 4 };

const Fixture = struct {
    t: platform.TestDir,
    key: Key,
    seg: *Segment,

    fn init(config: Config) !Fixture {
        var t = try platform.TestDir.init();
        errdefer t.deinit();
        const key = platform.randomKey();
        return .{ .t = t, .key = key, .seg = try Segment.create(testing.allocator, &t.dir, key, config) };
    }

    fn deinit(self: *Fixture) void {
        self.seg.destroy();
        self.t.deinit();
    }

    fn remote(self: *Fixture) !*Remote {
        return Remote.attach(testing.allocator, &self.t.dir, self.key);
    }
};

/// Allocates a chunk, writes `fill` through it and records its length.
fn written(seg: *Segment, len: usize, fill: u8) !Chunk {
    const ch = try seg.alloc(len);
    @memset(ch.bytes[0..len], fill);
    seg.setLength(ch, @intCast(len));
    return ch;
}

test "configurations outside the limits are invalid" {
    try testing.expect((Config{}).valid());
    try testing.expect(small.valid());
    try testing.expect(!(Config{ .readers = 0 }).valid());
    try testing.expect(!(Config{ .readers = Config.max_readers + 1 }).valid());
    try testing.expect(!(Config{ .extent_bytes = slab_bytes + chunk_unit }).valid());
    try testing.expect(!(Config{ .extent_bytes = 0 }).valid());
    try testing.expect(!(Config{ .extent_bytes = 16 * slab_bytes, .max_bytes = 8 * slab_bytes }).valid());
    // The cap below 4 GiB, with the most readers: about 2 GiB of chunk
    // headers, a size even a 32-bit target holds.
    const most: Config = .{ .max_bytes = std.math.maxInt(u32), .readers = Config.max_readers };
    try testing.expect(most.valid());
    try testing.expect(Layout.of(most.readers, most.max_bytes).size() > 2 * 1024 * 1024 * 1024);
    // The default's control area: about 8.5 MiB for 256 MiB.
    const l = Layout.of(64, 256 * slab_bytes);
    try testing.expectEqual(@as(u32, 136), l.header_size);
    try testing.expect(l.size() > 8 * slab_bytes and l.size() < 9 * slab_bytes);
}

test "chunks come from size classes, and a slab freed serves another class" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const a = try seg.alloc(100);
    const b = try seg.alloc(5000);
    const c = try seg.alloc(chunk_unit);
    try testing.expectEqual(@as(u32, chunk_unit), a.size);
    try testing.expectEqual(@as(u32, 2 * chunk_unit), b.size);
    try testing.expectEqual(@as(u32, chunk_unit), c.size);
    // a and c share a slab; b's class has one of its own.
    try testing.expectEqual(a.offset / slab_bytes, c.offset / slab_bytes);
    try testing.expectEqual(a.offset + chunk_unit, c.offset);
    try testing.expect(b.offset / slab_bytes != a.offset / slab_bytes);
    try testing.expectEqual(@as(usize, 1), seg.extents.items.len);

    // With a and c free, their slab serves 1 MiB.
    seg.release(a);
    seg.release(c);
    const d = try seg.alloc(slab_bytes);
    try testing.expectEqual(@as(u32, slab_bytes), d.size);
    try testing.expectEqual(a.offset / slab_bytes * slab_bytes, d.offset);
    try testing.expectEqual(@as(usize, 1), seg.extents.items.len);
    // Both slabs in use: a new class needs a new extent.
    const e = try seg.alloc(16 * 1024);
    try testing.expectEqual(@as(u32, 1), e.extent);
    seg.release(b);
    seg.release(d);
    seg.release(e);
    try testing.expectEqual(@as(u32, 0), seg.live);
    try testing.expectEqual(@as(usize, 4), seg.free_slabs.items.len);
}

test "a payload larger than a slab gets a dedicated extent, reused once free" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const x = try seg.alloc(3 * slab_bytes);
    try testing.expectEqual(@as(u32, 0), x.offset);
    try testing.expectEqual(@as(u32, 3 * slab_bytes), x.size);
    try testing.expectEqual(Kind.dedicated, seg.extents.items[x.extent].kind);
    seg.release(x);
    // A smaller one fits the free extent.
    const y = try seg.alloc(2 * slab_bytes);
    try testing.expectEqual(x.extent, y.extent);
    try testing.expectEqual(@as(u32, 3 * slab_bytes), y.size);
    // Another while y is held: a second dedicated extent, rounded to pages.
    const z = try seg.alloc(3 * slab_bytes + 1);
    try testing.expect(z.extent != y.extent);
    try testing.expectEqual(std.mem.alignForward(u32, 3 * slab_bytes + 1, @intCast(std.heap.pageSize())), z.size);
    // 6 MiB and a page of the 8 MiB cap used: no room for another.
    try testing.expectError(error.OutOfResources, seg.alloc(2 * slab_bytes));
    try testing.expectError(error.OutOfResources, seg.alloc(9 * slab_bytes));
    seg.release(y);
    seg.release(z);
}

test "the segment grows by extents up to its cap, and no further" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    var held: [8]Chunk = undefined;
    for (&held) |*h| h.* = try seg.alloc(slab_bytes);
    try testing.expectError(error.OutOfResources, seg.alloc(1));
    try testing.expectEqual(@as(usize, 4), seg.extents.items.len);
    try testing.expectEqual(@as(u64, small.max_bytes), seg.bytes);
    try testing.expectEqual(@as(u32, 4), seg.control.begun().load(.monotonic));
    seg.release(held[5]);
    const again = try seg.alloc(1);
    try testing.expectEqual(held[5].offset, again.offset);
    try testing.expectEqual(held[5].extent, again.extent);
    seg.release(again);
    for (held, 0..) |h, i| if (i != 5) seg.release(h);
}

test "a lent chunk stays retired until given back, then is freed with its generation bumped" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    const reader: Key = 7;
    const entry = r.claim(reader).?;
    try testing.expectEqual(@as(?u32, entry), seg.entryOf(reader));

    const ch = try written(seg, 3000, 0xab);
    const ref = seg.lend(entry, reader, ch, 1 << 20).?;
    try testing.expectEqual(Ref{ .extent = ch.extent, .offset = ch.offset, .length = 3000, .generation = 0, .charge = chunk_unit }, ref);
    const bytes = try r.resolve(ref);
    try testing.expectEqual(@as(usize, 3000), bytes.len);
    for (bytes) |b| try testing.expectEqual(@as(u8, 0xab), b);

    // Released by the writer while the reader holds it: retired, not reused.
    seg.release(ch);
    try testing.expectEqual(@as(usize, 1), seg.retired.items.len);
    const other = try seg.alloc(100);
    try testing.expect(other.offset != ch.offset);
    try testing.expectEqual(Swept{}, seg.sweep());
    try testing.expectEqualSlices(u8, bytes, (try r.resolve(ref)));

    r.giveBack(entry, ref);
    try testing.expectEqual(@as(u32, 0), seg.control.outstanding(entry).load(.monotonic));
    try testing.expectEqual(Swept{ .chunks = 1 }, seg.sweep());
    try testing.expectError(error.Refused, r.resolve(ref));
    const reused = try seg.alloc(100);
    try testing.expectEqual(ch.offset, reused.offset);
    seg.release(other);
    seg.release(reused);
}

test "a reference is refused when stale, or outside every finished extent" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const r = try f.remote();
    defer r.deinit();
    const entry = r.claim(7).?;
    const ch = try written(f.seg, 9000, 1);
    defer f.seg.release(ch);
    const ref = f.seg.lend(entry, 7, ch, 1 << 20).?;
    defer r.giveBack(entry, ref);
    _ = try r.resolve(ref);

    var bad = ref;
    bad.generation +%= 1;
    try testing.expectError(error.Refused, r.resolve(bad));
    bad = ref;
    bad.length -= 1;
    try testing.expectError(error.Refused, r.resolve(bad));
    bad = ref;
    bad.offset += 1; // not a chunk's start
    try testing.expectError(error.Refused, r.resolve(bad));
    bad = ref;
    bad.offset = small.extent_bytes; // past its extent
    try testing.expectError(error.Refused, r.resolve(bad));
    bad = ref;
    bad.extent = 1; // not begun
    try testing.expectError(error.Refused, r.resolve(bad));
    bad = ref;
    bad.extent = std.math.maxInt(u32);
    try testing.expectError(error.Refused, r.resolve(bad));
    // A length the chunk's header agrees with, but past its extent's end.
    bad = ref;
    bad.offset = small.extent_bytes - chunk_unit;
    bad.length = 2 * chunk_unit;
    try testing.expectError(error.Refused, r.resolve(bad));
}

test "lending stops at the quota, at the count's limit, and for an entry not active" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    const entry = r.claim(7).?;
    const ch = try written(seg, 5000, 1);
    defer seg.release(ch);
    // An 8 KiB chunk against a 12 KiB quota: once, not twice.
    const ref = seg.lend(entry, 7, ch, 12 * 1024).?;
    try testing.expectEqual(@as(?Ref, null), seg.lend(entry, 7, ch, 12 * 1024));
    // Not the entry's holder.
    try testing.expectEqual(@as(?Ref, null), seg.lend(entry, 8, ch, 1 << 20));
    // The count's limit.
    const count = seg.control.count(seg.headerOf(ch.extent, ch.offset), entry);
    count.store(std.math.maxInt(u16), .monotonic);
    try testing.expectEqual(@as(?Ref, null), seg.lend(entry, 7, ch, 1 << 20));
    count.store(1, .monotonic);
    // A dropped message takes back what lending took.
    seg.takeBack(entry, 7, ref);
    try testing.expectEqual(@as(u16, 0), count.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), seg.control.outstanding(entry).load(.monotonic));

    r.markCopiesOnly(entry);
    try testing.expectEqual(State.copies_only, seg.stateOf(entry));
    try testing.expectEqual(@as(?u32, null), seg.entryOf(7));
    try testing.expectEqual(@as(?Ref, null), seg.lend(entry, 7, ch, 1 << 20));
    // Claiming again keeps it copies-only.
    try testing.expectEqual(@as(?u32, entry), r.claim(7));
    try testing.expectEqual(State.copies_only, r.stateOf(entry));
}

test "entries are claimed once per reader, and a departed one is freed once nothing is lent" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    var keys: [small.readers]Key = undefined;
    for (&keys, 0..) |*k, i| {
        k.* = @intCast(10 + i);
        try testing.expectEqual(@as(?u32, @intCast(i)), r.claim(k.*));
    }
    try testing.expectEqual(@as(?u32, 1), r.claim(keys[1])); // already held
    try testing.expectEqual(@as(?u32, null), r.claim(99)); // full

    // Departing with a chunk still lent: kept until it comes back.
    const ch = try written(seg, 100, 1);
    const ref = seg.lend(0, keys[0], ch, 1 << 20).?;
    seg.release(ch);
    r.depart(0);
    try testing.expectEqual(@as(?u32, null), seg.entryOf(keys[0]));
    try testing.expectEqual(Swept{}, seg.sweep());
    try testing.expectEqual(keys[0], seg.holderOf(0));
    r.giveBack(0, ref);
    try testing.expectEqual(Swept{ .chunks = 1, .entries = 1 }, seg.sweep());
    try testing.expectEqual(@as(Key, 0), seg.holderOf(0));
    try testing.expectEqual(@as(?u32, 0), r.claim(99));
    try testing.expectEqual(State.active, r.stateOf(0));

    // A reader that departs and matches again rejoins its entry.
    r.depart(2);
    try testing.expectEqual(@as(?u32, 2), r.claim(keys[2]));
    try testing.expectEqual(@as(?u32, 2), seg.entryOf(keys[2]));
    try testing.expectEqual(Swept{}, seg.sweep());

    // One the owner is freeing can't be rejoined: its reader claims
    // another.
    r.depart(3);
    const st = seg.control.state(3);
    st.store(Word.with(st.load(.monotonic), .freeing), .monotonic);
    try testing.expectEqual(@as(?u32, null), r.claim(keys[3]));
    // Freed, it stays `freeing` until claimed.
    seg.mu.lock();
    seg.clearEntry(3);
    seg.mu.unlock();
    try testing.expectEqual(State.freeing, seg.stateOf(3));
    try testing.expectEqual(@as(?u32, 3), r.claim(keys[3]));
    try testing.expectEqual(State.active, seg.stateOf(3));
}

test "a reader rejoining late can't take back an entry freed and claimed since" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    const a: Key = 7;
    const b: Key = 8;
    const entry = r.claim(a).?;
    r.depart(entry);
    // What a's claim read, before the owner freed the entry and b claimed
    // and departed it.
    const seen = seg.control.state(entry).load(.acquire);
    try testing.expectEqual(Swept{ .entries = 1 }, seg.sweep());
    try testing.expectEqual(@as(?u32, entry), r.claim(b));
    r.depart(entry);
    try testing.expectEqual(State.departing, Word.state(seen));
    try testing.expectEqual(State.departing, seg.stateOf(entry));
    // a's rejoin, from the word it read, fails; b's entry stays departing.
    const st = seg.control.state(entry);
    try testing.expect(st.cmpxchgStrong(seen, Word.with(seen, .active), .acq_rel, .acquire) != null);
    try testing.expectEqual(State.departing, seg.stateOf(entry));
    // a, claiming now, gets an entry of its own.
    const other = r.claim(a).?;
    try testing.expect(other != entry);
    try testing.expectEqual(State.departing, seg.stateOf(entry));
    try testing.expectEqual(b, seg.holderOf(entry));
}

test "a dead reader's accounting is reset, freeing the chunks only it held" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    const dead = r.claim(7).?;
    const live = r.claim(8).?;
    const a = try written(seg, 100, 1);
    const b = try written(seg, 100, 2);
    _ = seg.lend(dead, 7, a, 1 << 20).?;
    _ = seg.lend(dead, 7, a, 1 << 20).?;
    _ = seg.lend(dead, 7, b, 1 << 20).?;
    const kept = seg.lend(live, 8, b, 1 << 20).?;
    seg.release(a);
    seg.release(b);
    try testing.expectEqual(@as(usize, 2), seg.retired.items.len);

    seg.reset(dead);
    try testing.expectEqual(@as(Key, 0), seg.holderOf(dead));
    try testing.expectEqual(@as(u32, 0), seg.control.outstanding(dead).load(.monotonic));
    // a was only the dead reader's; b is still the live one's.
    try testing.expectEqual(@as(usize, 1), seg.retired.items.len);
    try testing.expectEqual(b.offset, seg.retired.items[0].offset);
    try testing.expectEqual(@as(u32, chunk_unit), seg.control.outstanding(live).load(.monotonic));
    r.giveBack(live, kept);
    try testing.expectEqual(Swept{ .chunks = 1 }, seg.sweep());
}

test "a failed extent creation is retried at the same index" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const seg = f.seg;
    seg.fail_next_extent = true;
    try testing.expectError(error.OutOfResources, seg.alloc(100));
    try testing.expectEqual(@as(u32, 1), seg.control.begun().load(.monotonic));
    try testing.expectEqual(@as(u32, 0), seg.control.extentSize(0).load(.monotonic));
    const r = try f.remote();
    defer r.deinit();
    try testing.expectError(error.Refused, r.resolve(.{ .extent = 0, .offset = 0, .length = 0, .generation = 0, .charge = 0 }));

    const ch = try seg.alloc(100);
    defer seg.release(ch);
    try testing.expectEqual(@as(u32, 0), ch.extent);
    try testing.expectEqual(@as(u32, 1), seg.control.begun().load(.monotonic));
    try testing.expectEqual(small.extent_bytes, seg.control.extentSize(0).load(.monotonic));
}

test "a reaper removes a dead participant's extents, finished or not, and its control area" {
    if (!platform.supported) return error.SkipZigTest;
    var t = try platform.TestDir.init();
    defer t.deinit();
    const lock = try platform.takeKey(&t.dir);
    const key = lock.key;
    const seg = try Segment.create(testing.allocator, &t.dir, key, small);
    _ = try seg.alloc(100);
    _ = try seg.alloc(3 * slab_bytes);
    // Crashed while creating extent 2: begun, its object made, unfinished.
    seg.control.begun().store(3, .release);
    const unfinished = try platform.Mapping.create(&t.dir, key, .{ .extent = 2 }, slab_bytes);
    unfinished.unmap();
    // The participant dies: nothing removed, its lock let go. On Windows the
    // kernel frees what its process had open.
    seg.abandon();
    testing.allocator.destroy(seg);
    lock.abandon();
    const swept = platform.sweep(&t.dir, 0);
    if (comptime builtin.os.tag != .windows) try testing.expectEqual(@as(u32, 1), swept.participants);
    for ([_]platform.Object{ .control, .{ .extent = 0 }, .{ .extent = 1 }, .{ .extent = 2 } }) |o| {
        try testing.expectError(error.NotFound, platform.Mapping.open(&t.dir, key, o));
    }
}

test "a reaper removes a control area left empty, created but never sized" {
    if (!platform.supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var t = try platform.TestDir.init();
    defer t.deinit();
    const key = platform.randomKey();
    try platform.createEmptyForTest(&t.dir, key, .control);
    try testing.expectError(error.Unavailable, platform.Mapping.openReadOnly(&t.dir, key, .control));
    remove(&t.dir, key);
    try testing.expectError(error.NotFound, platform.Mapping.openReadOnly(&t.dir, key, .control));
}

test "a reader maps extents read-only, and sees what the owner writes" {
    if (!platform.supported) return error.SkipZigTest;
    var f = try Fixture.init(small);
    defer f.deinit();
    const r = try f.remote();
    defer r.deinit();
    const entry = r.claim(7).?;
    const ch = try written(f.seg, 3 * slab_bytes, 5);
    defer f.seg.release(ch);
    const ref = f.seg.lend(entry, 7, ch, std.math.maxInt(u32)).?;
    defer r.giveBack(entry, ref);
    const bytes = try r.resolve(ref);
    try testing.expectEqual(@as(u8, 5), bytes[bytes.len - 1]);
    ch.bytes[0] = 6;
    try testing.expectEqual(@as(u8, 6), bytes[0]);
    // An extent removed before it was mapped can't be. (On Windows nothing
    // is removed while the owner has it open.)
    if (comptime builtin.os.tag != .windows) {
        const other = try written(f.seg, 100, 1);
        defer f.seg.release(other);
        const r2 = try f.remote();
        defer r2.deinit();
        const e2 = r2.claim(8).?;
        const ref2 = f.seg.lend(e2, 8, other, 1 << 20).?;
        defer r2.giveBack(e2, ref2);
        platform.removeObject(&f.t.dir, f.key, .{ .extent = other.extent });
        try testing.expectError(error.Unmappable, r2.resolve(ref2));
    }
}

test "a reader's give-backs race the owner's reuse without a held chunk changing" {
    if (!platform.supported) return error.SkipZigTest;
    // Two 512 KiB chunks in all, so every chunk is reused as soon as it is
    // freed.
    var f = try Fixture.init(.{ .extent_bytes = slab_bytes, .max_bytes = slab_bytes, .readers = 2 });
    defer f.deinit();
    const seg = f.seg;
    const r = try f.remote();
    defer r.deinit();
    const entry = r.claim(7).?;
    const rounds = 2000;
    const len = 512 * 1024;
    const Shared = struct {
        /// References in flight, owner to reader.
        slots: [4]Ref = undefined,
        head: std.atomic.Value(u32) = .init(0),
        tail: std.atomic.Value(u32) = .init(0),
        bad: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn read(self: *@This(), remote: *Remote, e: u32) void {
            var n: u32 = 0;
            while (n < rounds) {
                if (self.tail.load(.acquire) == self.head.load(.monotonic)) {
                    if (self.done.load(.monotonic)) return;
                    std.Thread.yield() catch {};
                    continue;
                }
                const ref = self.slots[self.head.load(.monotonic) % self.slots.len];
                const fill: u8 = @truncate(ref.generation +% ref.offset / len);
                const bytes = remote.resolve(ref) catch {
                    self.bad.store(true, .monotonic);
                    return;
                };
                // Read it twice, a yield apart: the owner may run meanwhile.
                for (bytes) |b| if (b != fill) self.bad.store(true, .monotonic);
                std.Thread.yield() catch {};
                for (bytes) |b| if (b != fill) self.bad.store(true, .monotonic);
                remote.giveBack(e, ref);
                _ = self.head.fetchAdd(1, .release);
                n += 1;
            }
        }
    };
    var s: Shared = .{};
    const th = try std.Thread.spawn(.{}, Shared.read, .{ &s, r, entry });
    defer {
        s.done.store(true, .monotonic);
        th.join();
    }
    var n: u32 = 0;
    while (n < rounds) {
        if (s.bad.load(.monotonic)) break;
        if (s.tail.load(.monotonic) -% s.head.load(.acquire) == s.slots.len) {
            std.Thread.yield() catch {};
            continue;
        }
        const ch = seg.alloc(len) catch |err| switch (err) {
            error.OutOfResources => {
                _ = seg.sweep();
                std.Thread.yield() catch {};
                continue;
            },
            else => return err,
        };
        const gen = seg.control.generation(seg.headerOf(ch.extent, ch.offset)).load(.monotonic);
        @memset(ch.bytes[0..len], @truncate(gen +% ch.offset / len));
        seg.setLength(ch, len);
        const ref = seg.lend(entry, 7, ch, std.math.maxInt(u32)).?;
        seg.release(ch);
        s.slots[s.tail.load(.monotonic) % s.slots.len] = ref;
        _ = s.tail.fetchAdd(1, .release);
        n += 1;
    }
    while (s.head.load(.acquire) != s.tail.load(.monotonic) and !s.bad.load(.monotonic)) std.Thread.yield() catch {};
    try testing.expect(!s.bad.load(.monotonic));
    _ = seg.sweep();
    try testing.expectEqual(@as(u32, 0), seg.live);
}
