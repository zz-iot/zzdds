//! Discovery evidence by source (docs/design/broker/coexistence.md "One
//! graph, separately retained evidence", "Selecting content and freshness",
//! "Removal is not source loss").
//!
//! Each remote entity is known through one or more sources: direct SPDP and
//! SEDP, and the broker's view. Each source's evidence is held apart, with
//! its origin version and a digest of its content, and the participant
//! installs one record per entity: the highest revision any admitted source
//! holds. Installing it again, or losing one of several sources holding it,
//! changes nothing the participant sees. When only older evidence is left,
//! the entity is uninstalled rather than rolled back; newer evidence
//! installs it again. An origin's removal defeats lower revisions from every
//! source for as long as the entity is tracked.
//!
//! Evidence is admitted per source: discovered, then authorized, before it
//! counts. Today every source's evidence is authorized as it arrives; DDS
//! Security's authentication and permissions decide it here, for each source
//! alike, so that no source installs what another was denied.
//!
//! Evidence without an origin version, from a peer without the extension,
//! is installed each time it comes, as its source reports only changes; it
//! is not compared with versioned evidence: both for one entity is a
//! conflict, which keeps what was installed.
//!
//! The table decides; its owner tells the participant. Not thread-safe.

const std = @import("std");
const origin = @import("origin.zig");

pub const Version = origin.Version;

pub const Source = enum(u1) {
    direct,
    broker,
};

pub const Kind = enum { participant, writer, reader };

/// One source's evidence of an entity.
pub const Held = struct {
    version: ?Version,
    /// Of the entity's announced content, to tell same-revision records
    /// apart; zero when the source cannot give one.
    digest: u64 = 0,
};

/// What the participant is to do.
pub const Decision = enum {
    none,
    /// Install, or replace with, the record just put.
    install,
    /// Uninstall the entity: no admitted source holds what was installed.
    uninstall,
    /// Evidence disagrees with what is installed at the same revision, or
    /// cannot be compared with it: what was installed stays.
    conflict,
};

const Entry = struct {
    kind: Kind,
    held: [2]?Held = .{ null, null },
    /// Whether each source's evidence is admitted.
    authorized: [2]bool = .{ false, false },
    /// What the participant installed, or null.
    installed: ?Held = null,
    /// The highest version ever installed: evidence older than it does not
    /// install again once the entity is uninstalled.
    high: ?Held = null,
    /// The origin's highest removal, which lower revisions cannot pass.
    removed: ?Version = null,
};

pub const Table = struct {
    alloc: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged([16]u8, Entry) = .empty,

    pub fn init(alloc: std.mem.Allocator) Table {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Table) void {
        self.entries.deinit(self.alloc);
    }

    /// Whether the participant has `guid` installed.
    pub fn isInstalled(self: *const Table, guid: [16]u8) bool {
        const e = self.entries.getPtr(guid) orelse return false;
        return e.installed != null;
    }

    /// A source's evidence of `guid`, admitted or not: its record, if this
    /// installs it, is the participant's.
    pub fn put(self: *Table, guid: [16]u8, kind: Kind, source: Source, held: Held, authorized: bool) error{OutOfMemory}!Decision {
        const gop = try self.entries.getOrPut(self.alloc, guid);
        if (!gop.found_existing) gop.value_ptr.* = .{ .kind = kind };
        const e = gop.value_ptr;
        const s = @backingInt(source);
        if (held.version) |v| {
            // Defeated by the origin's removal.
            if (e.removed) |r| if (comparable(v, r) and v.revision <= r.revision) return .none;
            // A source's own evidence only moves forward.
            if (e.held[s]) |old| if (old.version) |ov| if (comparable(v, ov) and v.revision < ov.revision) return .none;
        }
        e.held[s] = held;
        e.authorized[s] = authorized;
        return decide(e, held, authorized);
    }

    fn decide(e: *Entry, put_held: Held, put_authorized: bool) Decision {
        const installed = e.installed orelse {
            if (!put_authorized) return .none;
            // Versioned and unversioned evidence for one entity: neither is
            // installed over the other.
            if (mixed(e)) return .conflict;
            // Not older than what was once installed: no rollback after the
            // newer evidence went.
            if (put_held.version) |v| if (e.high) |h| if (h.version) |hv| if (comparable(v, hv)) {
                if (v.revision < hv.revision) return .none;
                if (v.revision == hv.revision and !sameContent(put_held, h)) return .conflict;
            };
            install(e, put_held);
            return .install;
        };
        if (!put_authorized) {
            // What it held no longer counts: as a withdrawal.
            return if (sustained(e, installed)) .none else blk: {
                e.installed = null;
                break :blk .uninstall;
            };
        }
        const iv = installed.version orelse {
            if (put_held.version != null) return .conflict;
            install(e, put_held);
            return .install;
        };
        const v = put_held.version orelse return .conflict;
        if (!comparable(v, iv)) return .conflict;
        if (v.revision > iv.revision) {
            install(e, put_held);
            return .install;
        }
        if (v.revision < iv.revision) return .none;
        // The same revision: the same content, or a conflict.
        if (!sameContent(put_held, installed)) return .conflict;
        return .none;
    }

    fn install(e: *Entry, held: Held) void {
        e.installed = held;
        if (raises(held, e.high)) e.high = held;
    }

    /// Whether `held` is a new high: newer, or of another incarnation.
    fn raises(held: Held, high: ?Held) bool {
        const h = high orelse return true;
        const v = held.version orelse return false;
        const hv = h.version orelse return true;
        return !comparable(v, hv) or v.revision > hv.revision;
    }

    /// A source no longer holds evidence of `guid`: its view withdrew it, or
    /// its lease or session ended. Not the origin's removal.
    pub fn withdraw(self: *Table, guid: [16]u8, source: Source) Decision {
        const e = self.entries.getPtr(guid) orelse return .none;
        const s = @backingInt(source);
        e.held[s] = null;
        e.authorized[s] = false;
        const installed = e.installed orelse {
            self.forgetIfIdle(guid, e);
            return .none;
        };
        if (sustained(e, installed)) return .none;
        e.installed = null;
        self.forgetIfIdle(guid, e);
        return .uninstall;
    }

    /// The origin removed `guid` at `removal`: it defeats every source's
    /// lower revisions, and uninstalls it.
    pub fn remove(self: *Table, guid: [16]u8, kind: Kind, removal: Version) error{OutOfMemory}!Decision {
        const gop = try self.entries.getOrPut(self.alloc, guid);
        if (!gop.found_existing) gop.value_ptr.* = .{ .kind = kind };
        const e = gop.value_ptr;
        if (e.removed) |r| if (comparable(removal, r) and removal.revision <= r.revision) return .none;
        e.removed = removal;
        for (&e.held, &e.authorized) |*h, *a| if (h.*) |held| if (held.version) |v| {
            if (comparable(v, removal) and v.revision < removal.revision) {
                h.* = null;
                a.* = false;
            }
        };
        const installed = e.installed orelse return .none;
        if (sustained(e, installed)) return .none;
        e.installed = null;
        return .uninstall;
    }

    /// The participant uninstalled `prefix`'s participant, and with it its
    /// endpoints. What a source still holds stays, guards included, so that
    /// it cannot revive an older version; the rest is forgotten.
    pub fn uninstallParticipant(self: *Table, prefix: [12]u8) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (!std.mem.eql(u8, kv.key_ptr[0..12], &prefix)) continue;
            kv.value_ptr.installed = null;
            // Removal leaves a tombstone in the slot: iteration goes on.
            if (kv.value_ptr.held[0] == null and kv.value_ptr.held[1] == null) self.entries.removeByPtr(kv.key_ptr);
        }
    }

    /// The entities under `prefix` that `source` holds evidence of.
    pub fn heldBy(self: *const Table, alloc: std.mem.Allocator, prefix: [12]u8, source: Source) error{OutOfMemory}![]struct { [16]u8, Kind } {
        var out: std.ArrayList(struct { [16]u8, Kind }) = .empty;
        errdefer out.deinit(alloc);
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (!std.mem.eql(u8, kv.key_ptr[0..12], &prefix)) continue;
            if (kv.value_ptr.held[@backingInt(source)] != null) try out.append(alloc, .{ kv.key_ptr.*, kv.value_ptr.kind });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Nothing held, nothing installed and no guard: nothing to remember.
    fn forgetIfIdle(self: *Table, guid: [16]u8, e: *const Entry) void {
        if (e.held[0] == null and e.held[1] == null and e.installed == null and e.removed == null)
            _ = self.entries.remove(guid);
    }
};

/// Whether an admitted source still holds what is installed.
fn sustained(e: *const Entry, installed: Held) bool {
    for (e.held, e.authorized) |h, a| {
        const held = h orelse continue;
        if (!a) continue;
        if (installed.version) |iv| {
            const v = held.version orelse continue;
            // The same version, with the same content.
            if (comparable(v, iv) and v.revision == iv.revision and sameContent(held, installed)) return true;
        } else if (held.version == null) return true;
    }
    return false;
}

/// Whether the entity has both versioned and unversioned admitted evidence.
fn mixed(e: *const Entry) bool {
    var versioned = false;
    var unversioned = false;
    for (e.held, e.authorized) |h, a| {
        const held = h orelse continue;
        if (!a) continue;
        if (held.version != null) versioned = true else unversioned = true;
    }
    return versioned and unversioned;
}

/// Whether two records of one version can be the same content: a zero
/// digest, which a source could not give, matches any.
fn sameContent(a: Held, b: Held) bool {
    return a.digest == 0 or b.digest == 0 or a.digest == b.digest;
}

/// Revisions compare only within one incarnation.
fn comparable(a: Version, b: Version) bool {
    return std.mem.eql(u8, &a.incarnation, &b.incarnation);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

const inc: [16]u8 = @splat(0x31);
const writer_guid: [16]u8 = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 2 };

fn at(revision: u64, digest: u64) Held {
    return .{ .version = .{ .incarnation = inc, .revision = revision }, .digest = digest };
}

test "one install per revision whichever source brings it; losing one source of it changes nothing" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    // The broker's copy of the same version: nothing new.
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0xa), true));
    try testing.expectEqual(Decision.none, t.withdraw(writer_guid, .direct));
    try testing.expect(t.isInstalled(writer_guid));
    // A newer revision from either source replaces it.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(9, 0xb), true));
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .broker));
    try testing.expect(!t.isInstalled(writer_guid));
    try testing.expectEqual(@as(usize, 0), t.entries.count());
}

test "a delayed older record never rolls an entity back; with only older evidence left it is uninstalled" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    // Direct SEDP installs revision 8; a delayed broker view holds 7.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(7, 0x9), true));
    // Direct evidence expires: 7 is not installed in its place.
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .direct));
    try testing.expect(!t.isInstalled(writer_guid));
    // The broker catches up: installed again.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(8, 0xa), true));
    // A source's own older record is ignored.
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(7, 0x9), true));
    try testing.expectEqual(@as(u64, 8), t.entries.get(writer_guid).?.held[1].?.version.?.revision);
}

test "the same revision with other content is a conflict that keeps what was installed" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    try testing.expectEqual(Decision.conflict, try t.put(writer_guid, .writer, .broker, at(8, 0xb), true));
    try testing.expectEqual(@as(u64, 0xa), t.entries.get(writer_guid).?.installed.?.digest);
    // A digest a source cannot give matches anything.
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0), true));
    // Another incarnation is not compared.
    var other = at(9, 0xc);
    other.version.?.incarnation = @splat(0x32);
    try testing.expectEqual(Decision.conflict, try t.put(writer_guid, .writer, .broker, other, true));
}

test "an origin removal defeats lower revisions from every source" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0xa), true));
    const removal: Version = .{ .incarnation = inc, .revision = 9 };
    try testing.expectEqual(Decision.uninstall, try t.remove(writer_guid, .writer, removal));
    // The broker's stale record, again: defeated.
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0xa), true));
    try testing.expect(!t.isInstalled(writer_guid));
    // A removal seen before its endpoint still guards it.
    const g2: [16]u8 = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 2, 2 };
    try testing.expectEqual(Decision.none, try t.remove(g2, .writer, removal));
    try testing.expectEqual(Decision.none, try t.put(g2, .writer, .direct, at(5, 0x1), true));
    // A newer revision than the removal installs (a fresh incarnation's
    // endpoint would; v1 origins never reuse the GUID).
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(10, 0xb), true));
    // Uninstalling the participant keeps what a source holds, with its
    // guard, and forgets the rest.
    t.uninstallParticipant(writer_guid[0..12].*);
    try testing.expectEqual(@as(usize, 1), t.entries.count());
    try testing.expect(!t.isInstalled(writer_guid));
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    // Put again by its source, it is installed anew.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(10, 0xb), true));
}

test "unauthorized evidence installs nothing and no longer sustains what it held" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0xa), false));
    try testing.expect(!t.isInstalled(writer_guid));
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    // The broker's copy, denied, does not keep it once direct is gone.
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .direct));
    // Admitted, it installs.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(8, 0xa), true));
    // Its admission revoked: uninstalled.
    try testing.expectEqual(Decision.uninstall, try t.put(writer_guid, .writer, .broker, at(8, 0xa), false));
}

test "evidence without a version installs each time it comes, and is not mixed with versioned evidence" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, .{ .version = null }, true));
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, .{ .version = null }, true));
    try testing.expectEqual(Decision.conflict, try t.put(writer_guid, .writer, .broker, at(3, 0), true));
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .direct));
    // Only the versioned evidence left, it is not installed in a conflict's
    // wake until it is put again.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(4, 0), true));
}

test "the entities a source holds under a participant" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    const p: [16]u8 = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 0xc1 };
    _ = try t.put(p, .participant, .direct, at(1, 0), true);
    _ = try t.put(writer_guid, .writer, .broker, at(2, 0), true);
    const direct = try t.heldBy(testing.allocator, p[0..12].*, .direct);
    defer testing.allocator.free(direct);
    try testing.expectEqual(@as(usize, 1), direct.len);
    try testing.expectEqual(Kind.participant, direct[0][1]);
}

test "with the newest evidence gone, older evidence does not install again" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    // Broker 7, replaced by direct 10, which then expires.
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(7, 0x7), true));
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(10, 0xa), true));
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .direct));
    // The broker catches up only to 8: still older than what was installed.
    try testing.expectEqual(Decision.none, try t.put(writer_guid, .writer, .broker, at(8, 0x8), true));
    try testing.expect(!t.isInstalled(writer_guid));
    // At 10, other content: a conflict. The same content installs.
    try testing.expectEqual(Decision.conflict, try t.put(writer_guid, .writer, .broker, at(10, 0xb), true));
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .broker, at(10, 0xa), true));
}

test "evidence of the same version with other content does not keep the installed record" {
    var t = Table.init(testing.allocator);
    defer t.deinit();
    try testing.expectEqual(Decision.install, try t.put(writer_guid, .writer, .direct, at(8, 0xa), true));
    try testing.expectEqual(Decision.conflict, try t.put(writer_guid, .writer, .broker, at(8, 0xb), true));
    try testing.expectEqual(Decision.uninstall, t.withdraw(writer_guid, .direct));
}
