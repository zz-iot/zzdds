//! zzdds origin versions on native discovery (docs/design/broker/coexistence.md
//! "Origin-version placement and canonical discovery content").
//!
//! A participant has one incarnation, and each of its discovery entities a
//! revision that grows with every committed change of its announced content.
//! Full SPDP and SEDP samples carry both in the vendor parameter
//! PID_ZZDDS_ORIGIN_VERSION (0x8003): the 16-octet incarnation at offset 0,
//! then the unsigned 64-bit revision at offset 16, in the ParameterList's byte
//! order. The must-understand bit is clear, so other vendors skip it.

const std = @import("std");
const WideValue = @import("../util/wide_value.zig").WideValue;

pub const pid: u16 = 0x8003;
pub const value_len: u16 = 24;
/// The parameter with its header.
pub const param_len: usize = 4 + value_len;

pub const Version = struct {
    incarnation: [16]u8,
    revision: u64,

    /// Both nonzero, as the extension requires.
    pub fn valid(self: Version) bool {
        return self.revision != 0 and !std.mem.allEqual(u8, &self.incarnation, 0);
    }

    /// The whole parameter, header included, in `endian` order.
    pub fn encode(self: Version, endian: std.builtin.Endian) [param_len]u8 {
        var out: [param_len]u8 = undefined;
        std.mem.writeInt(u16, out[0..2], pid, endian);
        std.mem.writeInt(u16, out[2..4], value_len, endian);
        out[4..20].* = self.incarnation;
        std.mem.writeInt(u64, out[20..28], self.revision, endian);
        return out;
    }

    /// The parameter's value, as `encode` writes after the header.
    pub fn value(self: Version, endian: std.builtin.Endian) [value_len]u8 {
        return self.encode(endian)[4..].*;
    }

    /// From a parameter value of exactly `value_len` bytes.
    pub fn decode(bytes: []const u8, endian: std.builtin.Endian) error{InvalidOriginVersion}!Version {
        if (bytes.len != value_len) return error.InvalidOriginVersion;
        const v: Version = .{ .incarnation = bytes[0..16].*, .revision = std.mem.readInt(u64, bytes[16..24], endian) };
        if (!v.valid()) return error.InvalidOriginVersion;
        return v;
    }
};

/// A participant's origin versions: its incarnation, and the revisions it
/// hands out, one per committed change of any of its discovery entities. One
/// counter for all of them keeps each entity's revisions increasing; the
/// values an entity skips are harmless.
pub const Clock = struct {
    incarnation: [16]u8,
    last: WideValue(u64) = .init(0),

    pub fn init(incarnation: [16]u8) Clock {
        return .{ .incarnation = incarnation };
    }

    /// The version of a change being committed now.
    pub fn next(self: *Clock) Version {
        return .{ .incarnation = self.incarnation, .revision = self.last.fetchAdd(1, .monotonic) + 1 };
    }
};

/// The origin version in `list`, a whole ParameterList in `endian` order
/// through its sentinel, as an inline QoS arrives: null when absent or when
/// there is no list. More than one, a malformed one, or a malformed list is
/// an error, as with `find`.
pub fn findInList(list: []const u8, endian: std.builtin.Endian) error{InvalidOriginVersion}!?Version {
    if (list.len == 0) return null;
    var found: ?Version = null;
    var at: usize = 0;
    while (list.len - at >= 4) {
        const id = std.mem.readInt(u16, list[at..][0..2], endian);
        const len = std.mem.readInt(u16, list[at + 2 ..][0..2], endian);
        at += 4;
        if (id == sentinel) return found;
        if (len > list.len - at) return error.InvalidOriginVersion;
        if (id == pid) {
            if (found != null) return error.InvalidOriginVersion;
            found = try Version.decode(list[at..][0..len], endian);
        }
        at = std.mem.alignForward(usize, at + len, 4);
        if (at > list.len) return error.InvalidOriginVersion;
    }
    return error.InvalidOriginVersion;
}

const sentinel: u16 = 0x0001;

/// The origin version among retained unknown parameters, whose values are in
/// `endian` order: null when absent. More than one, or a malformed one, is
/// an error: the announcement claims the extension and breaks it.
pub fn find(params: anytype, endian: std.builtin.Endian) error{InvalidOriginVersion}!?Version {
    var found: ?Version = null;
    for (params) |p| {
        // A retained PL_CDR parameter or an inline QoS one.
        const p_pid: u16 = if (@TypeOf(p.pid) == u16) p.pid else @backingInt(p.pid);
        if (p_pid != pid) continue;
        if (found != null) return error.InvalidOriginVersion;
        found = try Version.decode(if (@hasField(@TypeOf(p), "bytes")) p.bytes else p.value, endian);
    }
    return found;
}

const testing = std.testing;

test "a version round trips in either byte order, at the offsets the design fixes" {
    const v: Version = .{ .incarnation = @splat(0xab), .revision = 0x0102030405060708 };
    const le = v.encode(.little);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0x80, 24, 0 }, le[0..4]);
    try testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, le[20..28]);
    try testing.expectEqual(v, try Version.decode(le[4..], .little));
    const be = v.encode(.big);
    try testing.expectEqualSlices(u8, &.{ 0x80, 0x03, 0, 24 }, be[0..4]);
    try testing.expectEqual(v, try Version.decode(be[4..], .big));
}

test "a zero incarnation or revision, or a wrong length, is not a version" {
    const ok: Version = .{ .incarnation = @splat(1), .revision = 1 };
    var zero_rev = ok.value(.little);
    @memset(zero_rev[16..], 0);
    try testing.expectError(error.InvalidOriginVersion, Version.decode(&zero_rev, .little));
    var zero_inc = ok.value(.little);
    @memset(zero_inc[0..16], 0);
    try testing.expectError(error.InvalidOriginVersion, Version.decode(&zero_inc, .little));
    const v = ok.value(.little);
    try testing.expectError(error.InvalidOriginVersion, Version.decode(v[0..20], .little));
}

test "find: absent, one, or a repeated parameter" {
    const P = struct { pid: u16, bytes: []const u8 };
    const v = (Version{ .incarnation = @splat(2), .revision = 9 }).value(.big);
    try testing.expectEqual(@as(?Version, null), try find(&[_]P{.{ .pid = 0x8001, .bytes = "x" }}, .big));
    try testing.expectEqual(@as(u64, 9), (try find(&[_]P{.{ .pid = pid, .bytes = &v }}, .big)).?.revision);
    try testing.expectError(error.InvalidOriginVersion, find(&[_]P{ .{ .pid = pid, .bytes = &v }, .{ .pid = pid, .bytes = &v } }, .big));
}

test "a clock hands out increasing revisions under one incarnation" {
    var c = Clock.init(@splat(7));
    const a = c.next();
    const b = c.next();
    try testing.expectEqual(@as(u64, 1), a.revision);
    try testing.expect(b.revision > a.revision);
    try testing.expectEqualSlices(u8, &a.incarnation, &b.incarnation);
}

test "findInList: a whole inline list, read through its sentinel" {
    const v: Version = .{ .incarnation = @splat(4), .revision = 5 };
    const end_le = [_]u8{ 1, 0, 0, 0 };
    const end_be = [_]u8{ 0, 1, 0, 0 };
    // A three-byte parameter is padded to four before the next.
    const odd = [_]u8{ 0x10, 0x80, 3, 0, 9, 9, 9, 0 };
    try std.testing.expectEqual(@as(?Version, null), try findInList(&.{}, .little));
    try std.testing.expectEqual(@as(?Version, null), try findInList(&(odd ++ end_le), .little));
    try std.testing.expectEqual(@as(?Version, v), try findInList(&(odd ++ v.encode(.little) ++ end_le), .little));
    try std.testing.expectEqual(@as(?Version, v), try findInList(&(v.encode(.big) ++ end_be), .big));
    for ([_][]const u8{
        &(v.encode(.little) ++ v.encode(.little) ++ end_le), // repeated
        &v.encode(.little), // no sentinel
        &(v.encode(.little) ++ [_]u8{ 1, 0 }), // a cut sentinel
        &[_]u8{ 0x10, 0x80, 8, 0, 1, 2, 3, 4 }, // past the end
        &[_]u8{ 0x10, 0x80, 3, 0, 1, 2, 3 }, // padding past the end
    }) |list| try std.testing.expectError(error.InvalidOriginVersion, findInList(list, .little));
}
