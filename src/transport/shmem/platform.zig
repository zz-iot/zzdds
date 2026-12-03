//! The shared-memory inbox transport's platform layer
//! (`docs/design/shmem-inbox-transport.md`): the per-user directory and its
//! host token and key counter, named shared objects, lock files and sweeps,
//! and the AF_UNIX stream sockets the doorbell uses. Linux, macOS and
//! Windows. Nothing here knows the inbox's layout.
//!
//! Every name a participant owns comes from its key: in the directory
//! `<key>.lock` and `<key>.sock` (and on Linux the inbox, `<key>.inbox`),
//! where `<key>` is 8 lowercase hex digits. Files being written before
//! they are linked or renamed into place are `<random>.tmp`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const sock = @import("../../util/sock.zig");
const guid_gen = @import("../../util/guid_gen.zig");
const log = @import("../../log.zig");
const segment = @import("segment.zig");

const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();

/// Whether this platform has the transport.
pub const supported = is_linux or is_darwin or is_windows;

/// A participant's key: nonzero, from the directory's key counter
/// (`takeKey`), and unique among the directory's live participants. It names
/// everything the participant owns.
pub const Key = u32;

/// A key written as 8 hex digits.
const key_digits = 8;

/// For tests: a random key, which no participant of a fresh directory holds.
pub fn randomKey() Key {
    while (true) {
        const k: Key = @truncate(randomU64());
        if (k != 0) return k;
    }
}

fn randomU64() u64 {
    var b: [8]u8 = undefined;
    guid_gen.fillOsRandom(&b);
    return std.mem.readInt(u64, &b, .little);
}

// ── Paths ────────────────────────────────────────────────────────────────────

const sep: u8 = if (is_windows) '\\' else '/';

const lock_suffix = ".lock";
const socket_suffix = ".sock";
const temp_suffix = ".tmp";
const inbox_suffix = ".inbox";
const host_name = "host";
const keys_name = "keys";

/// The longest socket path, without its NUL: 107 bytes, 103 on macOS.
pub const max_socket_path = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len - 1;

/// The longest directory path: one that leaves room for `<key>.sock` in a
/// socket path.
pub const max_dir_path = max_socket_path - (1 + key_digits + socket_suffix.len);

/// Room for any path in the directory, with its NUL, and for any object
/// name.
const path_cap = max_dir_path + 1 + key_digits + inbox_suffix.len + 1;

const PathBuf = [path_cap]u8;

fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) std.fmt.BufPrintError![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

// ── Platform bindings ────────────────────────────────────────────────────────

const win = if (is_windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    const BOOL = c_int;
    const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));

    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(
        name: [*:0]const u16,
        access: u32,
        share: u32,
        security: ?*anyopaque,
        disposition: u32,
        flags: u32,
        template: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: u32, read: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileSizeEx(h: HANDLE, size: *i64) callconv(.winapi) BOOL;
    extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, len: u32) callconv(.winapi) u32;
    extern "kernel32" fn SetHandleInformation(h: HANDLE, mask: u32, flags: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileMappingW(
        file: HANDLE,
        security: ?*anyopaque,
        protect: u32,
        size_high: u32,
        size_low: u32,
        name: ?[*:0]const u16,
    ) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn OpenFileMappingW(access: u32, inherit: BOOL, name: [*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn MapViewOfFile(h: HANDLE, access: u32, offset_high: u32, offset_low: u32, len: usize) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn UnmapViewOfFile(addr: *const anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn VirtualQuery(addr: *const anyopaque, info: *MEMORY_BASIC_INFORMATION, len: usize) callconv(.winapi) usize;

    const MEMORY_BASIC_INFORMATION = extern struct {
        base: ?*anyopaque,
        allocation_base: ?*anyopaque,
        allocation_protect: u32,
        partition_id: u16,
        region_size: usize,
        state: u32,
        protect: u32,
        type: u32,
    };

    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const DELETE: u32 = 0x00010000;
    const FILE_SHARE_READ: u32 = 1;
    const FILE_SHARE_WRITE: u32 = 2;
    const FILE_SHARE_DELETE: u32 = 4;
    const CREATE_NEW: u32 = 1;
    const OPEN_EXISTING: u32 = 3;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    const FILE_ATTRIBUTE_TEMPORARY: u32 = 0x100;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    const FILE_FLAG_DELETE_ON_CLOSE: u32 = 0x04000000;
    const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;
    const HANDLE_FLAG_INHERIT: u32 = 1;
    const PAGE_READWRITE: u32 = 4;
    const FILE_MAP_WRITE: u32 = 2;
    const FILE_MAP_READ: u32 = 4;

    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_PATH_NOT_FOUND: u32 = 3;
    const ERROR_ACCESS_DENIED: u32 = 5;
    const ERROR_SHARING_VIOLATION: u32 = 32;
    const ERROR_FILE_EXISTS: u32 = 80;
    const ERROR_ALREADY_EXISTS: u32 = 183;

    /// `path` as a NUL-terminated WTF-16 string in `out`.
    fn wide(out: *[path_cap]u16, path: []const u8) [:0]const u16 {
        const n = std.unicode.wtf8ToWtf16Le(out[0 .. out.len - 1], path) catch unreachable; // paths are checked ASCII
        out[n] = 0;
        return out[0..n :0];
    }

    // Access control: who may use the directory and the host token.

    const PSID = *anyopaque;

    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn GetTokenInformation(token: HANDLE, class: c_int, info: ?*anyopaque, len: u32, needed: *u32) callconv(.winapi) BOOL;
    extern "advapi32" fn GetNamedSecurityInfoW(
        name: [*:0]const u16,
        object_type: c_int,
        info: u32,
        owner: ?*?PSID,
        group: ?*?PSID,
        dacl: ?*?*ACL,
        sacl: ?*?*ACL,
        descriptor: *?*anyopaque,
    ) callconv(.winapi) u32;
    extern "advapi32" fn GetSecurityInfo(
        h: HANDLE,
        object_type: c_int,
        info: u32,
        owner: ?*?PSID,
        group: ?*?PSID,
        dacl: ?*?*ACL,
        sacl: ?*?*ACL,
        descriptor: *?*anyopaque,
    ) callconv(.winapi) u32;
    extern "advapi32" fn GetAce(acl: *ACL, index: u32, ace: *?*ACE_HEADER) callconv(.winapi) BOOL;
    extern "advapi32" fn EqualSid(a: PSID, b: PSID) callconv(.winapi) BOOL;
    extern "advapi32" fn IsWellKnownSid(sid: PSID, kind: c_int) callconv(.winapi) BOOL;
    extern "advapi32" fn ConvertSidToStringSidW(sid: PSID, out: *?[*:0]u16) callconv(.winapi) BOOL;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(
        sddl: [*:0]const u16,
        revision: u32,
        descriptor: *?*anyopaque,
        len: ?*u32,
    ) callconv(.winapi) BOOL;

    const ACL = extern struct { revision: u8, sbz1: u8, size: u16, ace_count: u16, sbz2: u16 };
    const ACE_HEADER = extern struct { type: u8, flags: u8, size: u16 };
    /// ACCESS_ALLOWED_ACE and ACCESS_ALLOWED_CALLBACK_ACE: the SID follows the mask.
    const ALLOWED_ACE = extern struct { header: ACE_HEADER, mask: u32, sid_start: u32 };
    const SECURITY_ATTRIBUTES = extern struct { len: u32, descriptor: ?*anyopaque, inherit: BOOL };

    const TOKEN_QUERY: u32 = 0x0008;
    const TokenUser: c_int = 1;
    const SE_FILE_OBJECT: c_int = 1;
    const OWNER_SECURITY_INFORMATION: u32 = 1;
    const DACL_SECURITY_INFORMATION: u32 = 4;
    const SDDL_REVISION_1: u32 = 1;
    const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
    const ACCESS_ALLOWED_OBJECT_ACE_TYPE: u8 = 5;
    const ACCESS_ALLOWED_CALLBACK_ACE_TYPE: u8 = 9;
    const ACCESS_ALLOWED_CALLBACK_OBJECT_ACE_TYPE: u8 = 11;
    const INHERIT_ONLY_ACE: u8 = 0x08;
    const WinLocalSystemSid: c_int = 22;
    const WinBuiltinAdministratorsSid: c_int = 26;

    /// This process's user, in `buf`.
    fn userSid(buf: *align(8) [256]u8) ?PSID {
        var token: HANDLE = undefined;
        if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return null;
        defer _ = CloseHandle(token);
        var needed: u32 = 0;
        if (GetTokenInformation(token, TokenUser, buf, buf.len, &needed) == 0) return null;
        // TOKEN_USER starts with the SID's address.
        return @as(*const ?PSID, @ptrCast(buf)).*;
    }

    /// The user, SYSTEM, Administrators or TrustedInstaller (which owns the
    /// system drive's root): whom a directory, or one above it, may admit.
    fn trusted(sid: PSID, user: PSID) bool {
        return EqualSid(sid, user) != 0 or
            IsWellKnownSid(sid, WinLocalSystemSid) != 0 or
            IsWellKnownSid(sid, WinBuiltinAdministratorsSid) != 0 or
            isTrustedInstaller(sid);
    }

    fn isTrustedInstaller(sid: PSID) bool {
        var s: ?[*:0]u16 = null;
        if (ConvertSidToStringSidW(sid, &s) == 0) return false;
        defer _ = LocalFree(s);
        const want = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464");
        return std.mem.eql(u16, std.mem.span(s.?), want);
    }

    const FILE_DELETE_CHILD: u32 = 0x40;
    const WRITE_DAC: u32 = 0x40000;
    const WRITE_OWNER: u32 = 0x80000;
    const GENERIC_ALL: u32 = 0x10000000;

    /// What lets someone rename or replace a directory, or what it holds, or
    /// grant themselves that.
    const replace_rights = DELETE | FILE_DELETE_CHILD | WRITE_DAC | WRITE_OWNER | GENERIC_ALL;

    /// A security descriptor from `sddl`, `{u}` standing for this user's
    /// SID. The caller frees it with LocalFree.
    fn securityDescriptor(comptime sddl: []const u8) ?*anyopaque {
        var sid_buf: [256]u8 align(8) = undefined;
        const user = userSid(&sid_buf) orelse return null;
        var user_w: ?[*:0]u16 = null;
        if (ConvertSidToStringSidW(user, &user_w) == 0) return null;
        defer _ = LocalFree(user_w);
        var user_s: [256]u8 = undefined;
        const user_len = std.unicode.wtf16LeToWtf8(&user_s, std.mem.span(user_w.?));
        var text: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&text, sddl, .{ .u = user_s[0..user_len] }) catch return null;
        var text_w: [512]u16 = undefined;
        const n = std.unicode.wtf8ToWtf16Le(text_w[0 .. text_w.len - 1], s) catch return null;
        text_w[n] = 0;
        var sd: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(text_w[0..n :0], SDDL_REVISION_1, &sd, null) == 0) return null;
        return sd;
    }

    /// Creates `path` with the access control `sddl` describes. False if it
    /// can't be built or created; ERROR_ALREADY_EXISTS when it exists is
    /// left in GetLastError.
    fn createDir(path: [:0]const u16, comptime sddl: []const u8) bool {
        const sd = securityDescriptor(sddl) orelse return false;
        defer _ = LocalFree(sd);
        var sa: SECURITY_ATTRIBUTES = .{ .len = @sizeOf(SECURITY_ATTRIBUTES), .descriptor = sd, .inherit = 0 };
        return CreateDirectoryW(path, &sa) != 0;
    }

    /// The SDDL for a directory only this user, SYSTEM and Administrators
    /// can use, protected from its parent's and inherited by everything
    /// created in it.
    const private_sddl = "D:P(A;OICI;FA;;;{[u]s})(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";

    /// Whether the file or directory at `path` is private: see `admitsOnly`.
    /// Null if its access control can't be read.
    fn isPrivate(path: [:0]const u16) ?bool {
        return pathAdmitsOnly(path, null);
    }

    /// Whether only trusted principals can rename or replace the directory
    /// `path`, or what it holds. Null if its access control can't be read.
    fn guardsChildren(path: [:0]const u16) ?bool {
        return pathAdmitsOnly(path, replace_rights);
    }

    fn pathAdmitsOnly(path: [:0]const u16, rights: ?u32) ?bool {
        var owner: ?PSID = null;
        var dacl: ?*ACL = null;
        var sd: ?*anyopaque = null;
        if (GetNamedSecurityInfoW(path, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, null, &dacl, null, &sd) != 0) return null;
        defer _ = LocalFree(sd);
        return admitsOnly(owner, dacl, rights);
    }

    /// Whether the open file `h` is private: see `admitsOnly`.
    fn handleIsPrivate(h: HANDLE) ?bool {
        var owner: ?PSID = null;
        var dacl: ?*ACL = null;
        var sd: ?*anyopaque = null;
        if (GetSecurityInfo(h, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, null, &dacl, null, &sd) != 0) return null;
        defer _ = LocalFree(sd);
        return admitsOnly(owner, dacl, null);
    }

    /// Whether `owner` is trusted and `dacl` gives no one else any of
    /// `rights`, or with `rights` null any access at all.
    fn admitsOnly(owner: ?PSID, dacl: ?*ACL, rights: ?u32) ?bool {
        var sid_buf: [256]u8 align(8) = undefined;
        const user = userSid(&sid_buf) orelse return null;
        if (!trusted(owner orelse return false, user)) return false;
        // No list admits everyone.
        const acl = dacl orelse return false;
        var i: u32 = 0;
        while (i < acl.ace_count) : (i += 1) {
            var header: ?*ACE_HEADER = null;
            if (GetAce(acl, i, &header) == 0) return null;
            const h = header.?;
            if (h.flags & INHERIT_ONLY_ACE != 0) continue; // not for this object itself
            switch (h.type) {
                ACCESS_ALLOWED_ACE_TYPE, ACCESS_ALLOWED_CALLBACK_ACE_TYPE => {
                    const ace: *ALLOWED_ACE = @ptrCast(@alignCast(h));
                    if (rights) |r| if (ace.mask & r == 0) continue;
                    if (!trusted(@ptrCast(&ace.sid_start), user)) return false;
                },
                ACCESS_ALLOWED_OBJECT_ACE_TYPE, ACCESS_ALLOWED_CALLBACK_OBJECT_ACE_TYPE => {
                    // The mask follows the header, as in ALLOWED_ACE.
                    const ace: *ALLOWED_ACE = @ptrCast(@alignCast(h));
                    if (rights) |r| if (ace.mask & r == 0) continue;
                    return false;
                },
                else => {}, // denials, audits
            }
        }
        return true;
    }

    fn notFound(err: u32) bool {
        return err == ERROR_FILE_NOT_FOUND or err == ERROR_PATH_NOT_FOUND;
    }
} else struct {};

/// An open file: a descriptor, or a Windows handle.
const File = if (is_windows) win.HANDLE else c.fd_t;

fn closeFile(f: File) void {
    if (comptime is_windows) _ = win.CloseHandle(f) else _ = c.close(f);
}

fn errno() posix.E {
    return posix.errno(@as(c_int, -1));
}

const lock_ex_nb: c_int = posix.LOCK.EX | posix.LOCK.NB;

/// `blocks`: 512-byte blocks allocated.
const FileInfo = struct { uid: u32, mode: u32, size: u64, blocks: u64 };

fn fileInfo(fd: c.fd_t) ?FileInfo {
    if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        const empty_path: u32 = 0x1000; // AT_EMPTY_PATH: `fd` itself
        if (c.statx(fd, "", empty_path, .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true, .BLOCKS = true }, &stx) != 0) return null;
        return .{ .uid = stx.uid, .mode = stx.mode, .size = stx.size, .blocks = stx.blocks };
    }
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return null;
    return .{ .uid = st.uid, .mode = st.mode, .size = @intCast(st.size), .blocks = @intCast(st.blocks) };
}

fn writeAll(f: File, bytes: []const u8) bool {
    if (comptime is_windows) {
        var written: u32 = 0;
        return win.WriteFile(f, bytes.ptr, @intCast(bytes.len), &written, null) != 0 and written == bytes.len;
    }
    return c.write(f, bytes.ptr, bytes.len) == @as(isize, @intCast(bytes.len));
}

// ── The directory ────────────────────────────────────────────────────────────

pub const DirError = error{
    /// No directory was configured, and the platform default's parent
    /// ($TMPDIR on macOS, %LOCALAPPDATA% on Windows) is unknown.
    NoDefaultDirectory,
    /// The path leaves no room for `<key>.sock` in a socket path, or on
    /// Windows isn't ASCII.
    BadPath,
    /// The directory couldn't be created or opened.
    Unavailable,
    /// The directory is a symlink, not a directory, another user's, or open
    /// to other users, or one above it would let another user replace it.
    Unsafe,
};

/// The per-user directory: lock files, doorbell sockets, the host token, the
/// key counter, and on Linux the inboxes.
pub const Dir = struct {
    buf: [max_dir_path]u8 = undefined,
    len: usize = 0,
    /// The directory's host token, set from `hostToken` before any shared
    /// object is named: macOS and Windows object names carry it, since they
    /// live outside the directory.
    token: u64 = 0,

    /// Opens `override`, or when it is empty the platform default, creating
    /// it if needed, and checks that only this user can use it or replace it.
    pub fn open(override: []const u8) DirError!Dir {
        var dir: Dir = .{};
        if (override.len > 0) try dir.set(override) else try dir.setDefault();
        try dir.ensure();
        return dir;
    }

    pub fn path(self: *const Dir) []const u8 {
        return self.buf[0..self.len];
    }

    /// `<dir>/<key><suffix>`, NUL-terminated, in `out`.
    fn entry(self: *const Dir, out: *PathBuf, key: Key, suffix: []const u8) [:0]const u8 {
        return printZ(out, "{s}{c}{x:0>8}{s}", .{ self.path(), sep, key, suffix }) catch unreachable;
    }

    /// `<dir>/<name>`, NUL-terminated, in `out`.
    fn named(self: *const Dir, out: *PathBuf, name: []const u8) ?[:0]const u8 {
        return printZ(out, "{s}{c}{s}", .{ self.path(), sep, name }) catch null;
    }

    fn set(self: *Dir, p: []const u8) DirError!void {
        var trimmed = p;
        while (trimmed.len > 1 and isSep(trimmed[trimmed.len - 1])) trimmed.len -= 1;
        // Sweeps open it by absolute path; on Windows that needs a drive or share.
        if (!std.fs.path.isAbsolute(trimmed) or (is_windows and std.fs.path.diskDesignatorWindows(trimmed).len == 0)) {
            log.transport.warn("shared memory: directory '{s}' is not an absolute path", .{trimmed});
            return error.BadPath;
        }
        if (trimmed.len > max_dir_path) {
            log.transport.warn("shared memory: directory '{s}' is {d} bytes; at most {d} leave room for its socket paths", .{ trimmed, trimmed.len, max_dir_path });
            return error.BadPath;
        }
        // Windows AF_UNIX paths are tested ASCII only.
        if (is_windows) for (trimmed) |b| if (b >= 0x80) {
            log.transport.warn("shared memory: directory '{s}' isn't ASCII", .{trimmed});
            return error.BadPath;
        };
        // Windows checks the directories above this one by its path, which
        // must name them. (POSIX resolves it first.)
        if (is_windows) {
            var it = std.mem.tokenizeAny(u8, trimmed, "/\\");
            while (it.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
                log.transport.warn("shared memory: directory '{s}' has a '.' or '..' component", .{trimmed});
                return error.BadPath;
            };
        }
        @memcpy(self.buf[0..trimmed.len], trimmed);
        self.len = trimmed.len;
    }

    fn isSep(b: u8) bool {
        return b == '/' or (is_windows and b == '\\');
    }

    /// Linux `/dev/shm/zzdds-<uid>`, macOS `$TMPDIR/zzdds`, Windows
    /// `%LOCALAPPDATA%\zzdds`.
    fn setDefault(self: *Dir) DirError!void {
        var buf: [path_cap]u8 = undefined;
        const p = if (comptime is_linux)
            std.fmt.bufPrint(&buf, "/dev/shm/zzdds-{d}", .{c.geteuid()}) catch unreachable
        else if (comptime is_darwin) blk: {
            const tmp = std.mem.span(c.getenv("TMPDIR") orelse break :blk std.fmt.bufPrint(&buf, "/tmp/zzdds-{d}", .{c.geteuid()}) catch unreachable);
            if (tmp.len == 0) break :blk std.fmt.bufPrint(&buf, "/tmp/zzdds-{d}", .{c.geteuid()}) catch unreachable;
            const base = std.mem.trimEnd(u8, tmp, "/");
            break :blk std.fmt.bufPrint(&buf, "{s}/zzdds", .{base}) catch return error.BadPath;
        } else if (comptime is_windows) blk: {
            var wbuf: [path_cap]u16 = undefined;
            const name = std.unicode.utf8ToUtf16LeStringLiteral("LOCALAPPDATA");
            const n = win.GetEnvironmentVariableW(name, &wbuf, wbuf.len);
            if (n == 0) return error.NoDefaultDirectory;
            if (n >= wbuf.len) return error.BadPath;
            var base: [path_cap * 3]u8 = undefined;
            const len = std.unicode.wtf16LeToWtf8(&base, wbuf[0..n]);
            break :blk std.fmt.bufPrint(&buf, "{s}\\zzdds", .{std.mem.trimEnd(u8, base[0..len], "\\")}) catch return error.BadPath;
        } else return error.NoDefaultDirectory;
        try self.set(p);
    }

    fn ensure(self: *Dir) DirError!void {
        var buf: PathBuf = undefined;
        const z = printZ(&buf, "{s}", .{self.path()}) catch unreachable;
        if (comptime is_windows) {
            var w: [path_cap]u16 = undefined;
            const wz = win.wide(&w, z);
            if (!win.createDir(wz, win.private_sddl) and win.GetLastError() != win.ERROR_ALREADY_EXISTS) {
                log.transport.warn("shared memory: cannot create directory '{s}' (error {d})", .{ z, win.GetLastError() });
                return error.Unavailable;
            }
            const attrs = win.GetFileAttributesW(wz);
            if (attrs == win.INVALID_FILE_ATTRIBUTES) return error.Unavailable;
            if (attrs & win.FILE_ATTRIBUTE_DIRECTORY == 0 or attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0) {
                log.transport.warn("shared memory: '{s}' is not a plain directory", .{z});
                return error.Unsafe;
            }
            const private = win.isPrivate(wz) orelse {
                log.transport.warn("shared memory: cannot read the access control of directory '{s}'", .{z});
                return error.Unavailable;
            };
            if (!private) {
                log.transport.warn("shared memory: directory '{s}' is open to other users, or owned by one", .{z});
                return error.Unsafe;
            }
            return self.checkAncestors();
        }
        if (c.mkdir(z, 0o700) != 0 and errno() != .EXIST) {
            log.transport.warn("shared memory: cannot create directory '{s}' ({t})", .{ z, errno() });
            return error.Unavailable;
        }
        // The directory itself may not be a link.
        const unresolved = c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
        if (unresolved < 0) {
            const e = errno();
            log.transport.warn("shared memory: cannot open directory '{s}' ({t})", .{ z, e });
            return if (e == .LOOP or e == .NOTDIR) error.Unsafe else error.Unavailable;
        }
        _ = c.close(unresolved);
        // A link the configured path leads through could change after a
        // check. So the path is resolved first, and all that follows checks
        // and uses the resolved path, which leads through no links.
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.mem.span(c.realpath(z, &real) orelse return error.Unavailable);
        if (!std.mem.eql(u8, resolved, self.path())) try self.set(resolved);
        const rz = printZ(&buf, "{s}", .{self.path()}) catch unreachable;
        const fd = c.open(rz, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
        if (fd < 0) {
            const e = errno();
            log.transport.warn("shared memory: cannot open directory '{s}' ({t})", .{ rz, e });
            return if (e == .LOOP or e == .NOTDIR) error.Unsafe else error.Unavailable;
        }
        defer _ = c.close(fd);
        const info = fileInfo(fd) orelse return error.Unavailable;
        if (info.uid != c.geteuid()) {
            log.transport.warn("shared memory: directory '{s}' belongs to another user", .{rz});
            return error.Unsafe;
        }
        if (info.mode & 0o077 != 0) {
            log.transport.warn("shared memory: directory '{s}' is open to other users (mode {o})", .{ rz, info.mode & 0o777 });
            return error.Unsafe;
        }
        return self.checkAncestors();
    }

    /// The directory is checked, then used by its path. So each directory
    /// above it must let no other user rename or replace what it holds:
    /// - POSIX: it belongs to root or this user, and only they can write it,
    ///   unless it is sticky (as `/dev/shm` and `/tmp` are), where no one
    ///   can rename another's entries.
    /// - Windows: it is not a link, its owner is trusted, and it grants no
    ///   one else the rights to delete, rename or replace what it holds, or
    ///   to change its access control.
    fn checkAncestors(self: *const Dir) DirError!void {
        var p: []const u8 = self.path();
        while (std.fs.path.dirname(p)) |parent| : (p = parent) {
            var buf: PathBuf = undefined;
            const z = printZ(&buf, "{s}", .{parent}) catch unreachable;
            const safe = if (comptime is_windows) blk: {
                var w: [path_cap]u16 = undefined;
                const wz = win.wide(&w, z);
                const attrs = win.GetFileAttributesW(wz);
                if (attrs == win.INVALID_FILE_ATTRIBUTES) return error.Unavailable;
                if (attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0) break :blk false;
                break :blk win.guardsChildren(wz) orelse return error.Unavailable;
            } else blk: {
                const fd = c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
                if (fd < 0) break :blk false;
                defer _ = c.close(fd);
                const info = fileInfo(fd) orelse return error.Unavailable;
                const sticky = 0o1000;
                break :blk (info.uid == 0 or info.uid == c.geteuid()) and
                    (info.mode & 0o022 == 0 or info.mode & sticky != 0);
            };
            if (!safe) {
                log.transport.warn("shared memory: directory '{s}' lies in '{s}', where another user could replace it", .{ self.path(), parent });
                return error.Unsafe;
            }
        }
    }
};

// ── Temporary files ──────────────────────────────────────────────────────────

/// A file under a random `.tmp` name, written before it is linked or renamed
/// into place. A sweep removes one its writer no longer holds: on POSIX one
/// whose lock it can take, on Windows one no one has open. So a sweep can
/// remove it between its creation and its lock (POSIX), or after its writer
/// closes it (Windows); the rename then finds it gone, and the writer tries
/// again.
const Temp = struct {
    file: File,
    buf: PathBuf,
    len: usize,

    fn create(dir: *const Dir) error{Unavailable}!Temp {
        var t: Temp = .{ .file = undefined, .buf = undefined, .len = 0 };
        const p = dir.entry(&t.buf, @truncate(randomU64()), temp_suffix);
        t.len = p.len;
        if (comptime is_windows) {
            var w: [path_cap]u16 = undefined;
            const h = win.CreateFileW(
                win.wide(&w, p),
                win.GENERIC_READ | win.GENERIC_WRITE,
                0,
                null,
                win.CREATE_NEW,
                win.FILE_ATTRIBUTE_TEMPORARY,
                null,
            );
            if (h == win.INVALID_HANDLE_VALUE) return error.Unavailable;
            t.file = h;
            return t;
        }
        const fd = c.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.Unavailable;
        if (c.flock(fd, lock_ex_nb) != 0) {
            // A sweep took it first, and removes it.
            _ = c.close(fd);
            return error.Unavailable;
        }
        t.file = fd;
        return t;
    }

    fn path(self: *const Temp) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// Closes and removes it.
    fn discard(self: *const Temp) void {
        if (comptime is_windows) {
            closeFile(self.file);
            var w: [path_cap]u16 = undefined;
            _ = win.DeleteFileW(win.wide(&w, self.path()));
        } else {
            _ = c.unlink(self.path());
            _ = c.close(self.file);
        }
    }
};

// ── Private files: the host token and the key counter ────────────────────────

/// A file another user could have written, perhaps while the directory was
/// open to them, is refused.
fn untrusted(p: []const u8) error{Untrusted} {
    log.transport.warn("shared memory: '{s}' is another user's, or they can change it", .{p});
    return error.Untrusted;
}

/// Opens `<dir>/<name>` to read, and if `writable` to write too. Null when
/// there is none.
fn openPrivate(dir: *const Dir, name: []const u8, writable: bool) error{ Unavailable, Untrusted }!?File {
    var buf: PathBuf = undefined;
    const p = dir.named(&buf, name).?;
    if (comptime is_windows) {
        var w: [path_cap]u16 = undefined;
        const h = win.CreateFileW(
            win.wide(&w, p),
            win.GENERIC_READ | if (writable) win.GENERIC_WRITE else 0,
            win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
            null,
            win.OPEN_EXISTING,
            0,
            null,
        );
        if (h == win.INVALID_HANDLE_VALUE) {
            return if (win.notFound(win.GetLastError())) null else error.Unavailable;
        }
        errdefer closeFile(h);
        if (!(win.handleIsPrivate(h) orelse return error.Unavailable)) return untrusted(p);
        return h;
    }
    const fd = c.open(p, .{ .ACCMODE = if (writable) .RDWR else .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return if (errno() == .NOENT) null else error.Unavailable;
    errdefer _ = c.close(fd);
    const info = fileInfo(fd) orelse return error.Unavailable;
    if (info.uid != c.geteuid() or info.mode & 0o022 != 0) return untrusted(p);
    return fd;
}

/// Writes `bytes` to a temporary file and links it into place as
/// `<dir>/<name>`, unless another participant's is there first. Fails when
/// a sweep removed the temporary file, to be tried again.
fn publishPrivate(dir: *const Dir, name: []const u8, bytes: []const u8) error{Unavailable}!void {
    const tmp = try Temp.create(dir);
    if (!writeAll(tmp.file, bytes)) {
        tmp.discard();
        return error.Unavailable;
    }
    var buf: PathBuf = undefined;
    const p = dir.named(&buf, name).?;
    if (comptime is_windows) {
        closeFile(tmp.file);
        var wf: [path_cap]u16 = undefined;
        var wt: [path_cap]u16 = undefined;
        // Without MOVEFILE_REPLACE_EXISTING: fails if one is in place.
        if (win.MoveFileExW(win.wide(&wf, tmp.path()), win.wide(&wt, p), 0) != 0) return;
        const err = win.GetLastError();
        _ = win.DeleteFileW(win.wide(&wf, tmp.path()));
        if (err == win.ERROR_ALREADY_EXISTS or err == win.ERROR_FILE_EXISTS) return;
        return error.Unavailable;
    }
    // link fails if one is in place, where rename would replace it.
    const rc = c.link(tmp.path(), p);
    const e = errno();
    tmp.discard();
    if (rc != 0 and e != .EXIST) return error.Unavailable;
}

// ── The host token ───────────────────────────────────────────────────────────

pub const TokenError = error{
    Unavailable,
    /// `<dir>/host` doesn't hold a token, or another user could have
    /// written it.
    BadToken,
};

/// The directory's host token, which the first participant to look for it
/// creates. Two processes see the same token exactly when they share the
/// directory. Set `dir.token` from it before naming any shared object.
pub fn hostToken(dir: *const Dir) TokenError!u64 {
    var attempt: u32 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (try readToken(dir)) |t| return t;
        var token = randomU64();
        while (token == 0) token = randomU64();
        var text: [17]u8 = undefined;
        _ = std.fmt.bufPrint(&text, "{x:0>16}\n", .{token}) catch unreachable;
        publishPrivate(dir, host_name, &text) catch continue;
    }
    return error.Unavailable;
}

/// Null when there is no token yet.
fn readToken(dir: *const Dir) TokenError!?u64 {
    const f = (openPrivate(dir, host_name, false) catch |err| return switch (err) {
        error.Untrusted => error.BadToken,
        error.Unavailable => error.Unavailable,
    }) orelse return null;
    defer closeFile(f);
    var text: [17]u8 = undefined;
    var n: usize = 0;
    if (comptime is_windows) {
        var got: u32 = 0;
        if (win.ReadFile(f, &text, text.len, &got, null) == 0) return error.Unavailable;
        n = got;
    } else {
        const got = c.read(f, &text, text.len);
        if (got < 0) return error.Unavailable;
        n = @intCast(got);
    }
    if (n < 16) return error.BadToken;
    const token = std.fmt.parseInt(u64, text[0..16], 16) catch return error.BadToken;
    return if (token == 0) error.BadToken else token;
}

// ── The key counter ──────────────────────────────────────────────────────────

pub const KeyError = error{
    Unavailable,
    /// `<dir>/keys` isn't a counter, or another user could have written it.
    BadKeys,
};

/// Keys tried before giving up: each one passed over is a live
/// participant's, or one starting or leaving.
const max_key_attempts = 1024;

/// Takes this participant's key from `<dir>/keys`, and its lock file, which
/// makes the key its own. The counter is one 32-bit word, the next key,
/// which every participant maps and takes its key from with one
/// fetch-and-add, skipping 0. It repeats a key only after 2^32 participants
/// of this directory, and a key whose lock file is in place is passed over,
/// so no two live participants share one.
pub fn takeKey(dir: *const Dir) KeyError!LockFile {
    const counter = try KeyCounter.map(dir);
    defer counter.unmap();
    var attempt: u32 = 0;
    while (attempt < max_key_attempts) : (attempt += 1) {
        const key = counter.next.fetchAdd(1, .monotonic);
        if (key == 0) continue;
        return LockFile.acquire(dir, key) catch |err| switch (err) {
            error.Taken => continue,
            error.Unavailable => return error.Unavailable,
        };
    }
    return error.Unavailable;
}

/// `<dir>/keys`, mapped. The word is in this host's byte order, and starts
/// at 1.
const KeyCounter = struct {
    next: *std.atomic.Value(u32),

    const size = @sizeOf(u32);

    /// Maps the counter, which the first participant to look for it
    /// creates.
    fn map(dir: *const Dir) KeyError!KeyCounter {
        var attempt: u32 = 0;
        while (attempt < 4) : (attempt += 1) {
            const f = (openPrivate(dir, keys_name, true) catch |err| return switch (err) {
                error.Untrusted => error.BadKeys,
                error.Unavailable => error.Unavailable,
            }) orelse {
                publishPrivate(dir, keys_name, &std.mem.toBytes(@as(u32, 1))) catch {};
                continue;
            };
            defer closeFile(f);
            return mapFile(f);
        }
        return error.Unavailable;
    }

    fn mapFile(f: File) KeyError!KeyCounter {
        if (comptime is_windows) {
            // A mapping larger than the file would grow it.
            var len: i64 = 0;
            if (win.GetFileSizeEx(f, &len) == 0) return error.Unavailable;
            if (len != size) return error.BadKeys;
            const m = win.CreateFileMappingW(f, null, win.PAGE_READWRITE, 0, size, null) orelse return error.Unavailable;
            defer closeFile(m);
            const p = win.MapViewOfFile(m, win.FILE_MAP_READ | win.FILE_MAP_WRITE, 0, 0, size) orelse return error.Unavailable;
            return .{ .next = @ptrCast(@alignCast(p)) };
        }
        const info = fileInfo(f) orelse return error.Unavailable;
        // Touching a page past the end of the file faults.
        if (info.size != size) return error.BadKeys;
        const p = c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, f, 0);
        if (p == c.MAP_FAILED) return error.Unavailable;
        return .{ .next = @ptrCast(@alignCast(p)) };
    }

    fn unmap(self: KeyCounter) void {
        if (comptime is_windows) {
            _ = win.UnmapViewOfFile(self.next);
        } else {
            _ = c.munmap(@ptrCast(@alignCast(self.next)), size);
        }
    }
};

// ── Lock files ───────────────────────────────────────────────────────────────

/// `<key>.lock`, held for the participant's life. It is in place before the
/// participant creates anything else its key names, or announces its
/// locator.
///
/// - POSIX: an `flock`ed file, created and locked under a temporary name
///   and then linked into place, so a sweep never finds it unlocked while
///   its owner lives. Linked, not renamed: a link fails when a lock file is
///   already there, where a rename would replace it.
/// - Windows: a file created only if none is there, opened with no sharing
///   and deleted on close, so the kernel removes it when its owner exits,
///   crash included.
pub const LockFile = struct {
    file: File,
    key: Key,

    pub const Error = error{
        /// `key`'s lock file is already there: another participant's,
        /// living, starting or leaving.
        Taken,
        Unavailable,
    };

    pub fn acquire(dir: *const Dir, key: Key) Error!LockFile {
        var buf: PathBuf = undefined;
        const p = dir.entry(&buf, key, lock_suffix);
        if (comptime is_windows) {
            var w: [path_cap]u16 = undefined;
            const h = win.CreateFileW(
                win.wide(&w, p),
                win.GENERIC_READ | win.DELETE,
                0,
                null,
                win.CREATE_NEW,
                win.FILE_ATTRIBUTE_TEMPORARY | win.FILE_FLAG_DELETE_ON_CLOSE,
                null,
            );
            if (h == win.INVALID_HANDLE_VALUE) return switch (win.GetLastError()) {
                // There, held open, or being deleted by its closing owner.
                win.ERROR_FILE_EXISTS,
                win.ERROR_ALREADY_EXISTS,
                win.ERROR_SHARING_VIOLATION,
                win.ERROR_ACCESS_DENIED,
                => error.Taken,
                else => error.Unavailable,
            };
            return .{ .file = h, .key = key };
        }
        var attempt: u32 = 0;
        while (attempt < 4) : (attempt += 1) {
            const tmp = Temp.create(dir) catch continue;
            if (c.link(tmp.path(), p) == 0) {
                _ = c.unlink(tmp.path());
                return .{ .file = tmp.file, .key = key };
            }
            const e = errno();
            tmp.discard();
            switch (e) {
                .EXIST => return error.Taken,
                // A sweep removed the temporary file before it was locked.
                .NOENT => continue,
                else => return error.Unavailable,
            }
        }
        return error.Unavailable;
    }

    /// For tests: lets the lock go as a crash does. On POSIX the file stays,
    /// unlocked, for a sweep to find; on Windows the kernel removes it.
    pub fn abandon(self: LockFile) void {
        closeFile(self.file);
    }

    /// Removes the lock file: the participant's last step, after it has
    /// removed its socket and shared objects.
    pub fn release(self: LockFile, dir: *const Dir) void {
        if (comptime !is_windows) {
            var buf: PathBuf = undefined;
            _ = c.unlink(dir.entry(&buf, self.key, lock_suffix));
        }
        closeFile(self.file);
    }
};

pub const Liveness = union(enum) {
    /// The participant holds its lock file.
    alive,
    /// No lock file: the participant left or died, and its lock file is
    /// gone. On Windows its socket may remain until a sweep.
    gone,
    /// POSIX: the participant died, and this caller took its lock, which
    /// makes it the one reaper.
    dead: Reaper,
};

/// Whether the participant `key` lives, from its lock file. On POSIX, a
/// lock that can be taken is a dead participant's, and the caller must
/// `reap` it.
pub fn probe(dir: *const Dir, key: Key) Liveness {
    var buf: PathBuf = undefined;
    const p = dir.entry(&buf, key, lock_suffix);
    if (comptime is_windows) {
        var w: [path_cap]u16 = undefined;
        if (win.GetFileAttributesW(win.wide(&w, p)) != win.INVALID_FILE_ATTRIBUTES) return .alive;
        return if (win.notFound(win.GetLastError())) .gone else .alive;
    }
    const fd = c.open(p, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return if (errno() == .NOENT) .gone else .alive;
    if (c.flock(fd, lock_ex_nb) != 0) {
        _ = c.close(fd);
        return .alive;
    }
    return .{ .dead = .{ .file = fd, .key = key } };
}

/// The lock of a dead participant, held while its remains are removed.
pub const Reaper = struct {
    file: File,
    key: Key,

    /// Removes the participant's shared objects (its inbox and segment),
    /// socket and lock file, in that order, then gives up its lock.
    pub fn reap(self: Reaper, dir: *const Dir) void {
        removeObject(dir, self.key, .inbox);
        segment.remove(dir, self.key);
        var buf: PathBuf = undefined;
        if (comptime !is_windows) {
            _ = c.unlink(dir.entry(&buf, self.key, socket_suffix));
            _ = c.unlink(dir.entry(&buf, self.key, lock_suffix));
        }
        closeFile(self.file);
    }
};

// ── Sweeps ───────────────────────────────────────────────────────────────────

pub const Swept = struct {
    /// Dead participants whose remains were removed.
    participants: u32 = 0,
    /// Temporary files left by a participant that died writing them.
    temporaries: u32 = 0,
};

/// Removes what crashed participants left in the directory, other than
/// `own`'s:
/// - POSIX: each lock file whose lock can be taken is a dead participant's;
///   its inbox, segment, socket and lock file are removed.
/// - Windows: the kernel has removed a dead participant's lock file and
///   shared objects; a `<key>.sock` with no `<key>.lock` is deleted.
/// - Both: a temporary file its writer no longer holds is removed.
pub fn sweep(dir: *const Dir, own: Key) Swept {
    var swept: Swept = .{};
    const io = std.Io.Threaded.global_single_threaded.io();
    var d = std.Io.Dir.openDirAbsolute(io, dir.path(), .{ .iterate = true }) catch return swept;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const key, const suffix = parseEntry(e.name) orelse continue;
        if (std.mem.eql(u8, suffix, temp_suffix)) {
            if (removeTemp(dir, e.name)) swept.temporaries += 1;
            continue;
        }
        if (key == own) continue;
        if (comptime is_windows) {
            if (!std.mem.eql(u8, suffix, socket_suffix) or probe(dir, key) != .gone) continue;
            var buf: PathBuf = undefined;
            var w: [path_cap]u16 = undefined;
            if (win.DeleteFileW(win.wide(&w, dir.entry(&buf, key, socket_suffix))) != 0) swept.participants += 1;
        } else {
            if (!std.mem.eql(u8, suffix, lock_suffix)) continue;
            switch (probe(dir, key)) {
                .dead => |r| {
                    r.reap(dir);
                    swept.participants += 1;
                },
                .alive, .gone => {},
            }
        }
    }
    return swept;
}

/// `<8 hex digits><suffix>`.
fn parseEntry(name: []const u8) ?struct { Key, []const u8 } {
    if (name.len <= key_digits) return null;
    for (name[0..key_digits]) |b| switch (b) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return .{ std.fmt.parseInt(Key, name[0..key_digits], 16) catch return null, name[key_digits..] };
}

fn removeTemp(dir: *const Dir, name: []const u8) bool {
    var buf: PathBuf = undefined;
    const p = dir.named(&buf, name) orelse return false;
    if (comptime is_windows) {
        // Fails while its writer has it open.
        var w: [path_cap]u16 = undefined;
        return win.DeleteFileW(win.wide(&w, p)) != 0;
    }
    const fd = c.open(p, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return false;
    defer _ = c.close(fd);
    if (c.flock(fd, lock_ex_nb) != 0) return false;
    return c.unlink(p) == 0;
}

// ── Shared objects ───────────────────────────────────────────────────────────

/// The shared objects a participant owns: its inbox, and with payloads its
/// segment's control area and extents (`segment.zig`).
pub const Object = union(enum) {
    inbox,
    control,
    /// The segment's extent of this index, below 4096.
    extent: u32,

    /// | | Linux, in the directory | macOS | Windows |
    /// |---|---|---|---|
    /// | inbox | `<key>.inbox` | `/zz<token><key>i` | `Local\zzdds-<token>-<key>-inbox` |
    /// | control | `<key>.ctl` | `/zz<token><key>c` | `Local\zzdds-<token>-<key>-ctl` |
    /// | extent n | `<key>.x<n>` | `/zz<token><key>x<n>` | `Local\zzdds-<token>-<key>-x<n>` |
    ///
    /// `n` is in hex. Linux's live on tmpfs for the default directory,
    /// macOS's are POSIX shared memory, whose names are at most 31 bytes,
    /// and Windows's are pagefile-backed mappings.
    ///
    /// A key is unique only in its directory, and macOS and Windows names
    /// live outside it, in a namespace shared by the whole machine or logon
    /// session, so they carry the directory's host token too.
    fn name(self: Object, dir: *const Dir, out: *PathBuf, key: Key) [:0]const u8 {
        if (comptime !is_linux) std.debug.assert(dir.token != 0);
        if (self == .extent) std.debug.assert(self.extent < 0x1000);
        if (comptime is_linux) return switch (self) {
            .inbox => dir.entry(out, key, inbox_suffix),
            .control => printZ(out, "{s}{c}{x:0>8}.ctl", .{ dir.path(), sep, key }) catch unreachable,
            .extent => |n| printZ(out, "{s}{c}{x:0>8}.x{x}", .{ dir.path(), sep, key, n }) catch unreachable,
        };
        if (comptime is_darwin) return switch (self) {
            .inbox => printZ(out, "/zz{x:0>16}{x:0>8}i", .{ dir.token, key }) catch unreachable,
            .control => printZ(out, "/zz{x:0>16}{x:0>8}c", .{ dir.token, key }) catch unreachable,
            .extent => |n| printZ(out, "/zz{x:0>16}{x:0>8}x{x}", .{ dir.token, key, n }) catch unreachable,
        };
        return switch (self) {
            .inbox => printZ(out, "Local\\zzdds-{x:0>16}-{x:0>8}-inbox", .{ dir.token, key }) catch unreachable,
            .control => printZ(out, "Local\\zzdds-{x:0>16}-{x:0>8}-ctl", .{ dir.token, key }) catch unreachable,
            .extent => |n| printZ(out, "Local\\zzdds-{x:0>16}-{x:0>8}-x{x}", .{ dir.token, key, n }) catch unreachable,
        };
    }
};

pub const MapError = error{
    /// `create`: the object already exists.
    AlreadyExists,
    /// `open`: there is no such object.
    NotFound,
    Unavailable,
};

/// A shared object mapped into this process: read and write, or with
/// `openReadOnly` read only, where a write faults.
pub const Mapping = struct {
    bytes: []align(std.heap.page_size_min) u8,
    /// Windows: the mapping's handle. A named object loses its name when its
    /// last handle closes, even while views of it remain, so every mapping
    /// keeps one.
    section: if (is_windows) win.HANDLE else void,

    /// Creates `key`'s `object` of `requested` bytes rounded up to whole
    /// pages, zeroed, and maps it. `bytes.len` is the rounded size, which
    /// `open` reports too.
    pub fn create(dir: *const Dir, key: Key, object: Object, requested: usize) MapError!Mapping {
        const size = std.mem.alignForward(usize, @max(requested, 1), std.heap.pageSize());
        var buf: PathBuf = undefined;
        const n = object.name(dir, &buf, key);
        if (comptime is_windows) {
            var w: [path_cap]u16 = undefined;
            const wide64: u64 = size;
            const h = win.CreateFileMappingW(
                win.INVALID_HANDLE_VALUE,
                null,
                win.PAGE_READWRITE,
                @truncate(wide64 >> 32),
                @truncate(wide64),
                win.wide(&w, n),
            ) orelse return error.Unavailable;
            if (win.GetLastError() == win.ERROR_ALREADY_EXISTS) {
                closeFile(h);
                return error.AlreadyExists;
            }
            return mapView(h, size, true);
        }
        const fd = if (comptime is_darwin)
            c.shm_open(n, @bitCast(c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }), @as(c_uint, 0o600))
        else
            c.open(n, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return if (errno() == .EXIST) error.AlreadyExists else error.Unavailable;
        defer _ = c.close(fd);
        errdefer removeObject(dir, key, object);
        if (comptime is_linux) {
            try reserve(fd, size);
        } else if (c.ftruncate(fd, @intCast(size)) != 0) return error.Unavailable;
        return mapFd(fd, size, true);
    }

    /// Linux: sizes the file with all its pages allocated now. A sparse file
    /// on a tmpfs that later fills would fault with SIGBUS on the first
    /// touch of a page; this way creating it fails instead. A file system
    /// that can't allocate ahead gets a sparse file.
    fn reserve(fd: c.fd_t, size: usize) MapError!void {
        if (c.fallocate(fd, 0, 0, @intCast(size)) == 0) return;
        if (errno() != .OPNOTSUPP or c.ftruncate(fd, @intCast(size)) != 0) return error.Unavailable;
    }

    /// Maps all of `key`'s `object`, read and write.
    pub fn open(dir: *const Dir, key: Key, object: Object) MapError!Mapping {
        return openAs(dir, key, object, true);
    }

    /// Maps all of `key`'s `object`, read only: opened and mapped so, so this
    /// process can't change it.
    pub fn openReadOnly(dir: *const Dir, key: Key, object: Object) MapError!Mapping {
        return openAs(dir, key, object, false);
    }

    fn openAs(dir: *const Dir, key: Key, object: Object, writable: bool) MapError!Mapping {
        var buf: PathBuf = undefined;
        const n = object.name(dir, &buf, key);
        if (comptime is_windows) {
            var w: [path_cap]u16 = undefined;
            const access = win.FILE_MAP_READ | if (writable) win.FILE_MAP_WRITE else 0;
            const h = win.OpenFileMappingW(access, 0, win.wide(&w, n)) orelse
                return if (win.notFound(win.GetLastError())) error.NotFound else error.Unavailable;
            return mapView(h, 0, writable);
        }
        const mode: c.O = .{ .ACCMODE = if (writable) .RDWR else .RDONLY };
        const fd = if (comptime is_darwin)
            c.shm_open(n, @bitCast(mode), @as(c_uint, 0))
        else
            c.open(n, .{ .ACCMODE = mode.ACCMODE, .NOFOLLOW = true, .CLOEXEC = true });
        if (fd < 0) return if (errno() == .NOENT) error.NotFound else error.Unavailable;
        defer _ = c.close(fd);
        const info = fileInfo(fd) orelse return error.Unavailable;
        if (info.size == 0) return error.Unavailable;
        return mapFd(fd, @intCast(info.size), writable);
    }

    pub fn unmap(self: Mapping) void {
        if (comptime is_windows) {
            _ = win.UnmapViewOfFile(self.bytes.ptr);
            closeFile(self.section);
        } else {
            _ = c.munmap(self.bytes.ptr, self.bytes.len);
        }
    }

    fn mapFd(fd: c.fd_t, size: usize, writable: bool) MapError!Mapping {
        const p = c.mmap(null, size, .{ .READ = true, .WRITE = writable }, .{ .TYPE = .SHARED }, fd, 0);
        if (p == c.MAP_FAILED) return error.Unavailable;
        const base: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
        return .{ .bytes = base[0..size], .section = {} };
    }

    /// Takes `h`. `size` 0: the whole mapping.
    fn mapView(h: win.HANDLE, size: usize, writable: bool) MapError!Mapping {
        errdefer closeFile(h);
        const access = win.FILE_MAP_READ | if (writable) win.FILE_MAP_WRITE else 0;
        const p = win.MapViewOfFile(h, access, 0, 0, size) orelse return error.Unavailable;
        var len = size;
        if (len == 0) {
            var info: win.MEMORY_BASIC_INFORMATION = undefined;
            if (win.VirtualQuery(p, &info, @sizeOf(win.MEMORY_BASIC_INFORMATION)) == 0) {
                _ = win.UnmapViewOfFile(p);
                return error.Unavailable;
            }
            len = info.region_size;
        }
        const base: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
        return .{ .bytes = base[0..len], .section = h };
    }
};

/// For tests, POSIX only: creates `key`'s `object` empty, as a crash between
/// creating and sizing it leaves it.
pub fn createEmptyForTest(dir: *const Dir, key: Key, object: Object) !void {
    if (comptime is_windows) @compileError("POSIX only");
    var buf: PathBuf = undefined;
    const n = object.name(dir, &buf, key);
    const fd = if (comptime is_darwin)
        c.shm_open(n, @bitCast(c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }), @as(c_uint, 0o600))
    else
        c.open(n, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.Unavailable;
    _ = c.close(fd);
}

/// Removes `key`'s `object` by name. Mappings of it stay valid until
/// unmapped. Windows has nothing to remove: the kernel frees a mapping when
/// its last view and handle close.
pub fn removeObject(dir: *const Dir, key: Key, object: Object) void {
    if (comptime is_windows) return;
    var buf: PathBuf = undefined;
    const n = object.name(dir, &buf, key);
    if (comptime is_darwin) _ = c.shm_unlink(n) else _ = c.unlink(n);
}

// ── Doorbell sockets ─────────────────────────────────────────────────────────

const SocketAddress = struct { addr: posix.sockaddr.un, len: posix.socklen_t };

fn socketAddress(dir: *const Dir, key: Key) SocketAddress {
    var buf: PathBuf = undefined;
    const p = dir.entry(&buf, key, socket_suffix);
    var a: SocketAddress = .{ .addr = .{ .family = posix.AF.UNIX, .path = @splat(0) }, .len = 0 };
    @memcpy(a.addr.path[0..p.len], p); // fits: the directory's length is checked
    a.len = @intCast(@offsetOf(posix.sockaddr.un, "path") + p.len + 1);
    return a;
}

/// A nonblocking AF_UNIX stream socket that a child process doesn't
/// inherit, and that on macOS raises no SIGPIPE.
fn openStream() error{Unavailable}!posix.socket_t {
    const flags: u32 = if (is_linux) posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK else 0;
    const fd = sock.open(posix.AF.UNIX, posix.SOCK.STREAM | flags) catch return error.Unavailable;
    errdefer sock.close(fd);
    try prepare(fd);
    return fd;
}

/// Makes `fd` nonblocking and uninheritable.
fn prepare(fd: posix.socket_t) error{Unavailable}!void {
    sock.setNonblocking(fd) catch return error.Unavailable;
    if (comptime is_windows) {
        if (win.SetHandleInformation(fd, win.HANDLE_FLAG_INHERIT, 0) == 0) return error.Unavailable;
    } else if (comptime !is_linux) {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.Unavailable;
    }
    if (comptime is_darwin) {
        const so_nosigpipe: u32 = 0x1022;
        var on: c_int = 1;
        _ = c.setsockopt(fd, posix.SOL.SOCKET, so_nosigpipe, &on, @sizeOf(c_int));
    }
}

/// The doorbell's listening socket, `<key>.sock`.
pub const Listener = struct {
    fd: posix.socket_t,
    key: Key,

    pub fn open(dir: *const Dir, key: Key, backlog: u31) error{Unavailable}!Listener {
        const fd = try openStream();
        errdefer sock.close(fd);
        const a = socketAddress(dir, key);
        if (c.bind(fd, @ptrCast(&a.addr), a.len) != 0) return error.Unavailable;
        if (c.listen(fd, backlog) != 0) {
            removeSocketFile(dir, key);
            return error.Unavailable;
        }
        return .{ .fd = fd, .key = key };
    }

    /// The next connection waiting, nonblocking and uninheritable; null when
    /// none is.
    pub fn accept(self: Listener) error{Unavailable}!?posix.socket_t {
        while (true) {
            const rc = if (comptime is_linux)
                c.accept4(self.fd, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK)
            else
                c.accept(self.fd, null, null);
            if (rc < 0) switch (sock.lastError()) {
                .would_block => return null,
                .interrupted, .connection_aborted => continue,
                else => return error.Unavailable,
            };
            const fd = sock.handle(rc);
            prepare(fd) catch {
                sock.close(fd);
                return error.Unavailable;
            };
            return fd;
        }
    }

    /// Closes the socket and removes its file.
    pub fn close(self: Listener, dir: *const Dir) void {
        sock.close(self.fd);
        removeSocketFile(dir, self.key);
    }
};

fn removeSocketFile(dir: *const Dir, key: Key) void {
    var buf: PathBuf = undefined;
    const p = dir.entry(&buf, key, socket_suffix);
    if (comptime is_windows) {
        var w: [path_cap]u16 = undefined;
        _ = win.DeleteFileW(win.wide(&w, p));
    } else {
        _ = c.unlink(p);
    }
}

pub const ConnectError = error{
    /// No listener, or its backlog is full.
    Refused,
    Unavailable,
};

/// Connects to `key`'s doorbell, nonblocking and uninheritable. A connect
/// completes against the listener's backlog, whether or not its owner is
/// running. On POSIX it succeeds or fails at once; on Windows it completes
/// a moment later, and this waits up to `wait_ms` for that.
pub fn connect(dir: *const Dir, key: Key, wait_ms: i32) ConnectError!posix.socket_t {
    const fd = openStream() catch return error.Unavailable;
    errdefer sock.close(fd);
    const a = socketAddress(dir, key);
    if (c.connect(fd, @ptrCast(&a.addr), a.len) == 0) return fd;
    if (!sock.connectPending(sock.lastError())) return error.Refused;
    var fds = [_]sock.PollFd{.{ .fd = sock.pollHandle(fd), .events = sock.POLL.OUT, .revents = 0 }};
    if (sock.poll(&fds, wait_ms) == 0) return error.Refused;
    var err: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&err), &len) != 0 or err != 0) return error.Refused;
    return fd;
}

pub const IoError = error{
    /// Nothing can be read, or written, without waiting.
    WouldBlock,
    /// The peer closed its end, or died.
    Closed,
};

/// Writes what the connection takes of `bytes` now.
pub fn write(fd: posix.socket_t, bytes: []const u8) IoError!usize {
    while (true) {
        const n: isize = if (comptime is_windows) blk: {
            var b = [1]sock.ws.WSABUF{.{ .len = @intCast(bytes.len), .buf = bytes.ptr }};
            var sent: u32 = 0;
            break :blk if (sock.ws.WSASend(fd, &b, 1, &sent, 0, null, null) == 0) sent else -1;
        } else c.send(fd, bytes.ptr, bytes.len, if (is_linux) 0x4000 else 0); // MSG_NOSIGNAL
        if (n >= 0) return @intCast(n);
        switch (sock.lastError()) {
            .interrupted => continue,
            .would_block => return error.WouldBlock,
            else => return error.Closed,
        }
    }
}

/// Reads what the connection holds, up to `buf.len` bytes.
pub fn read(fd: posix.socket_t, buf: []u8) IoError!usize {
    while (true) {
        const n = c.recv(fd, buf.ptr, buf.len, 0);
        if (n > 0) return @intCast(n);
        if (n == 0) return error.Closed;
        switch (sock.lastError()) {
            .interrupted => continue,
            .would_block => return error.WouldBlock,
            else => return error.Closed,
        }
    }
}

pub const closeSocket = sock.close;

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// For tests: a fresh directory beside the platform default, removed with
/// all it holds. Its token is random, with no `<dir>/host` written, so that
/// tests can name shared objects and still race for the token file.
pub const TestDir = struct {
    dir: Dir,

    pub fn init() !TestDir {
        var base: Dir = .{};
        try base.setDefault();
        var buf: [path_cap]u8 = undefined;
        const p = try std.fmt.bufPrint(&buf, "{s}-{x:0>6}", .{ base.path(), @as(u24, @truncate(randomU64())) });
        var dir = try Dir.open(p);
        dir.token = randomU64() | 1;
        return .{ .dir = dir };
    }

    pub fn deinit(self: *TestDir) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().deleteTree(io, self.dir.path()) catch {};
    }

    fn exists(self: *const TestDir, key: Key, suffix: []const u8) bool {
        var buf: PathBuf = undefined;
        const p = self.dir.entry(&buf, key, suffix);
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().access(io, p, .{}) catch return false;
        return true;
    }
};

test "keys come from the counter in turn, passing over one whose lock file is in place" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const a = try takeKey(&t.dir);
    defer a.release(&t.dir);
    try testing.expectEqual(@as(Key, 1), a.key);
    try testing.expectError(error.Taken, LockFile.acquire(&t.dir, a.key));
    // Key 2's lock file is in place, so the counter's next key is passed over.
    const held = try LockFile.acquire(&t.dir, 2);
    defer held.release(&t.dir);
    const b = try takeKey(&t.dir);
    defer b.release(&t.dir);
    try testing.expectEqual(@as(Key, 3), b.key);
    try testing.expectEqual(Swept{}, sweep(&t.dir, 0)); // no temporary files left
}

test "the key counter passes over 0 when it wraps" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const counter = try KeyCounter.map(&t.dir);
    counter.next.store(std.math.maxInt(Key), .monotonic);
    counter.unmap();
    const a = try takeKey(&t.dir);
    defer a.release(&t.dir);
    try testing.expectEqual(@as(Key, std.math.maxInt(Key)), a.key);
    const b = try takeKey(&t.dir);
    defer b.release(&t.dir);
    try testing.expectEqual(@as(Key, 1), b.key);
}

test "threads racing for keys each take their own, from one counter" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var locks: [8]?LockFile = @splat(null);
    var threads: [locks.len]std.Thread = undefined;
    for (&threads, &locks) |*th, *l| {
        th.* = try std.Thread.spawn(.{}, struct {
            fn run(dir: *const Dir, out: *?LockFile) void {
                out.* = takeKey(dir) catch null;
            }
        }.run, .{ &t.dir, l });
    }
    for (threads) |th| th.join();
    var seen: [locks.len + 1]bool = @splat(false);
    for (locks) |l| {
        const k = l.?.key;
        // One counter, created once: the keys are 1 to 8.
        try testing.expect(k >= 1 and k <= locks.len and !seen[k]);
        seen[k] = true;
        l.?.release(&t.dir);
    }
    try testing.expectEqual(Swept{}, sweep(&t.dir, 0));
}

test "a key counter that isn't one word, or that another user could change, is refused" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    try publishPrivate(&t.dir, keys_name, "ab");
    try testing.expectError(error.BadKeys, takeKey(&t.dir));
    if (comptime is_windows) return;

    var u = try TestDir.init();
    defer u.deinit();
    (try takeKey(&u.dir)).release(&u.dir);
    var buf: PathBuf = undefined;
    try testing.expectEqual(@as(c_int, 0), c.chmod(u.dir.named(&buf, keys_name).?, 0o666));
    try testing.expectError(error.BadKeys, takeKey(&u.dir));
}

test "the directory is created private, and opens again" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    _ = try Dir.open(t.dir.path());
    if (comptime !is_windows) {
        var buf: PathBuf = undefined;
        const z = printZ(&buf, "{s}", .{t.dir.path()}) catch unreachable;
        const fd = c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
        defer _ = c.close(fd);
        try testing.expectEqual(@as(u32, 0), fileInfo(fd).?.mode & 0o077);
    }
}

test "on Windows, a directory admitting other users is refused" {
    if (comptime !is_windows) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var buf: [path_cap]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}-open", .{t.dir.path()});
    var w: [path_cap]u16 = undefined;
    // Everyone (WD) may use it.
    try testing.expect(win.createDir(win.wide(&w, p), "D:P(A;OICI;FA;;;{[u]s})(A;OICI;FA;;;WD)"));
    defer {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().deleteTree(io, p) catch {};
    }
    try testing.expectEqual(@as(?bool, false), win.isPrivate(win.wide(&w, p)));
    try testing.expectError(error.Unsafe, Dir.open(p));
    try testing.expectEqual(@as(?bool, true), win.isPrivate(win.wide(&w, t.dir.path())));
}

test "a directory open to other users, or a symlink, is refused" {
    if (comptime is_windows) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var buf: PathBuf = undefined;
    const z = printZ(&buf, "{s}", .{t.dir.path()}) catch unreachable;
    try testing.expectEqual(@as(c_int, 0), c.chmod(z, 0o755));
    try testing.expectError(error.Unsafe, Dir.open(t.dir.path()));
    try testing.expectEqual(@as(c_int, 0), c.chmod(z, 0o700));

    var lbuf: PathBuf = undefined;
    const link = printZ(&lbuf, "{s}-link", .{t.dir.path()}) catch unreachable;
    try testing.expectEqual(@as(c_int, 0), c.symlink(z, link));
    defer _ = c.unlink(link);
    try testing.expectError(error.Unsafe, Dir.open(link));
}

test "a directory too long for its socket paths is refused" {
    const root = if (is_windows) "C:\\" else "/";
    const long = root ++ @as([max_dir_path + 1 - root.len]u8, @splat('d'));
    try testing.expectError(error.BadPath, Dir.open(long));
    var dir: Dir = .{};
    try dir.set(long[0..max_dir_path]);
    const a = socketAddress(&dir, std.math.maxInt(Key));
    try testing.expectEqual(@as(u8, 0), a.addr.path[max_socket_path]);
    try testing.expect(a.addr.path[max_socket_path - 1] != 0);
}

test "a relative directory is refused" {
    try testing.expectError(error.BadPath, Dir.open("shmem"));
    try testing.expectError(error.BadPath, Dir.open("./shmem"));
    if (comptime is_windows) try testing.expectError(error.BadPath, Dir.open("\\shmem"));
}

test "a directory inside one where another user could replace it is refused" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var pbuf: [path_cap]u8 = undefined;
    const parent = try std.fmt.bufPrint(&pbuf, "{s}-w", .{t.dir.path()});
    defer {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    }
    var w: [path_cap]u16 = undefined;
    if (comptime is_windows) {
        // Everyone (WD) may rename what it holds.
        try testing.expect(win.createDir(win.wide(&w, parent), "D:P(A;;FA;;;{[u]s})(A;;FA;;;WD)"));
    } else {
        var zbuf: PathBuf = undefined;
        const z = printZ(&zbuf, "{s}", .{parent}) catch unreachable;
        try testing.expectEqual(@as(c_int, 0), c.mkdir(z, 0o700));
        try testing.expectEqual(@as(c_int, 0), c.chmod(z, 0o777)); // not sticky
    }
    var cbuf: [path_cap]u8 = undefined;
    const child = try std.fmt.bufPrint(&cbuf, "{s}{c}d", .{ parent, sep });
    try testing.expectError(error.Unsafe, Dir.open(child));
    if (comptime !is_windows) {
        // Sticky, it is safe.
        var zbuf: PathBuf = undefined;
        try testing.expectEqual(@as(c_int, 0), c.chmod(printZ(&zbuf, "{s}", .{parent}) catch unreachable, 0o1777));
        _ = try Dir.open(child);
    }
}

test "a path leading through a link is resolved, and checked and used where it leads" {
    if (comptime is_windows or !supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var lbuf: PathBuf = undefined;
    const link = printZ(&lbuf, "{s}-l", .{t.dir.path()}) catch unreachable;
    var tbuf: PathBuf = undefined;
    try testing.expectEqual(@as(c_int, 0), c.symlink(printZ(&tbuf, "{s}", .{t.dir.path()}) catch unreachable, link));
    defer _ = c.unlink(link);
    var cbuf: [path_cap]u8 = undefined;
    const d = try Dir.open(try std.fmt.bufPrint(&cbuf, "{s}/s", .{link}));
    var want: [path_cap]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/s", .{t.dir.path()}), d.path());
}

test "a host token another user could have written is refused" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var buf: PathBuf = undefined;
    const p = t.dir.named(&buf, host_name).?;
    const text = "0123456789abcdef\n";
    if (comptime is_windows) {
        // Everyone (WD) may change it.
        const sd = win.securityDescriptor("D:P(A;;FA;;;{[u]s})(A;;FA;;;WD)").?;
        defer _ = win.LocalFree(sd);
        var sa: win.SECURITY_ATTRIBUTES = .{ .len = @sizeOf(win.SECURITY_ATTRIBUTES), .descriptor = sd, .inherit = 0 };
        var w: [path_cap]u16 = undefined;
        const h = win.CreateFileW(win.wide(&w, p), win.GENERIC_WRITE, 0, &sa, win.CREATE_NEW, 0, null);
        try testing.expect(h != win.INVALID_HANDLE_VALUE);
        try testing.expect(writeAll(h, text));
        closeFile(h);
    } else {
        const fd = c.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c_uint, 0o600));
        try testing.expect(fd >= 0);
        try testing.expect(writeAll(fd, text));
        try testing.expectEqual(@as(c_int, 0), c.fchmod(fd, 0o666));
        _ = c.close(fd);
    }
    try testing.expectError(error.BadToken, hostToken(&t.dir));
}

test "the host token is created once, and every thread reads the same one" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var tokens: [8]u64 = @splat(0);
    var threads: [tokens.len]std.Thread = undefined;
    for (&threads, &tokens) |*th, *tok| {
        th.* = try std.Thread.spawn(.{}, struct {
            fn run(dir: *const Dir, out: *u64) void {
                out.* = hostToken(dir) catch 0;
            }
        }.run, .{ &t.dir, tok });
    }
    for (threads) |th| th.join();
    try testing.expect(tokens[0] != 0);
    for (tokens) |tok| try testing.expectEqual(tokens[0], tok);
    try testing.expectEqual(tokens[0], try hostToken(&t.dir));
    try testing.expectEqual(Swept{}, sweep(&t.dir, 0)); // no temporary files left
}

test "a mapping is shared by name, and is gone once removed and unmapped" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const size = 64 * 1024;
    const a = try Mapping.create(&t.dir, key, .inbox, size);
    try testing.expectError(error.AlreadyExists, Mapping.create(&t.dir, key, .inbox, size));
    const b = try Mapping.open(&t.dir, key, .inbox);
    try testing.expectEqual(@as(usize, size), b.bytes.len);
    try testing.expectEqual(@as(u8, 0), b.bytes[size - 1]);
    a.bytes[100] = 0x5a;
    try testing.expectEqual(@as(u8, 0x5a), b.bytes[100]);
    removeObject(&t.dir, key, .inbox);
    a.unmap();
    b.bytes[101] = 1; // still mapped
    b.unmap();
    try testing.expectError(error.NotFound, Mapping.open(&t.dir, key, .inbox));
}

test "a mapping's size is rounded up to whole pages, and opening it reports the same" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const page = std.heap.pageSize();
    const a = try Mapping.create(&t.dir, key, .inbox, page + 1);
    defer {
        removeObject(&t.dir, key, .inbox);
        a.unmap();
    }
    try testing.expectEqual(2 * page, a.bytes.len);
    const b = try Mapping.open(&t.dir, key, .inbox);
    defer b.unmap();
    try testing.expectEqual(a.bytes.len, b.bytes.len);
}

test "two directories' participants with the same key have objects of their own" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    var u = try TestDir.init();
    defer u.deinit();
    const key = randomKey();
    const a = try Mapping.create(&t.dir, key, .inbox, 4096);
    defer {
        removeObject(&t.dir, key, .inbox);
        a.unmap();
    }
    const b = try Mapping.create(&u.dir, key, .inbox, 4096);
    defer {
        removeObject(&u.dir, key, .inbox);
        b.unmap();
    }
    a.bytes[0] = 1;
    try testing.expectEqual(@as(u8, 0), b.bytes[0]);
}

test "a participant's objects have names of their own, and open read-only too" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const objects = [_]Object{ .inbox, .control, .{ .extent = 0 }, .{ .extent = 0xfff } };
    var made: [objects.len]Mapping = undefined;
    for (objects, &made, 0..) |o, *m, i| {
        m.* = try Mapping.create(&t.dir, key, o, 4096);
        m.bytes[0] = @intCast(i + 1);
    }
    defer for (objects, made) |o, m| {
        removeObject(&t.dir, key, o);
        m.unmap();
    };
    for (objects, 0..) |o, i| {
        const r = try Mapping.openReadOnly(&t.dir, key, o);
        defer r.unmap();
        try testing.expectEqual(@as(u8, @intCast(i + 1)), r.bytes[0]);
        made[i].bytes[1] = 9;
        try testing.expectEqual(@as(u8, 9), r.bytes[1]);
    }
    // macOS names are at most 31 bytes, with the largest extent index.
    var buf: PathBuf = undefined;
    const n = (Object{ .extent = 0xfff }).name(&t.dir, &buf, std.math.maxInt(Key));
    if (comptime is_darwin) try testing.expectEqual(@as(usize, 31), n.len);
    try testing.expectError(error.NotFound, Mapping.openReadOnly(&t.dir, key, .{ .extent = 1 }));
}

test "on Linux, a mapping is allocated in full when it is created" {
    if (!is_linux) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const size = 1024 * 1024;
    const a = try Mapping.create(&t.dir, key, .inbox, size);
    defer {
        removeObject(&t.dir, key, .inbox);
        a.unmap();
    }
    var buf: PathBuf = undefined;
    const fd = c.open(t.dir.entry(&buf, key, inbox_suffix), .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const info = fileInfo(fd).?;
    try testing.expectEqual(@as(u64, size), info.size);
    try testing.expect(info.blocks * 512 >= size);
}

test "a held lock file is alive, and a released one gone" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    try testing.expectEqual(Liveness.gone, probe(&t.dir, key));
    const lock = try LockFile.acquire(&t.dir, key);
    try testing.expectEqual(Liveness.alive, probe(&t.dir, key));
    try testing.expectEqual(Swept{}, sweep(&t.dir, 0));
    try testing.expect(t.exists(key, lock_suffix));
    lock.release(&t.dir);
    try testing.expectEqual(Liveness.gone, probe(&t.dir, key));
    try testing.expect(!t.exists(key, lock_suffix));
}

/// What a participant that crashed leaves: its lock file unheld (POSIX) or
/// gone (Windows), its socket file and its inbox.
fn leaveCrashedParticipant(t: *TestDir, key: Key) !void {
    const lock = try LockFile.acquire(&t.dir, key);
    const l = try Listener.open(&t.dir, key, 4);
    const m = try Mapping.create(&t.dir, key, .inbox, 4096);
    sock.close(l.fd);
    m.unmap();
    closeFile(lock.file);
}

test "a sweep removes a dead participant's remains, and leaves a live one's" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const dead = randomKey();
    try leaveCrashedParticipant(&t, dead);
    try testing.expect(t.exists(dead, socket_suffix));

    const live = randomKey();
    const lock = try LockFile.acquire(&t.dir, live);
    const l = try Listener.open(&t.dir, live, 4);
    const m = try Mapping.create(&t.dir, live, .inbox, 4096);
    defer {
        removeObject(&t.dir, live, .inbox);
        m.unmap();
        l.close(&t.dir);
        lock.release(&t.dir);
    }

    try testing.expectEqual(Swept{ .participants = 1 }, sweep(&t.dir, live));
    try testing.expect(!t.exists(dead, socket_suffix));
    try testing.expect(!t.exists(dead, lock_suffix));
    try testing.expectError(error.NotFound, Mapping.open(&t.dir, dead, .inbox));
    try testing.expectEqual(Liveness.gone, probe(&t.dir, dead));

    try testing.expect(t.exists(live, socket_suffix));
    try testing.expect(t.exists(live, lock_suffix));
    const again = try Mapping.open(&t.dir, live, .inbox);
    again.unmap();
    try testing.expectEqual(Swept{}, sweep(&t.dir, live));
}

test "probing a dead participant's lock elects one reaper" {
    if (comptime is_windows or !supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    try leaveCrashedParticipant(&t, key);
    const first = probe(&t.dir, key);
    try testing.expect(first == .dead);
    try testing.expectEqual(Liveness.alive, probe(&t.dir, key)); // its lock is held
    first.dead.reap(&t.dir);
    try testing.expectEqual(Liveness.gone, probe(&t.dir, key));
}

test "a sweep removes a temporary file only once its writer lets go" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const tmp = try Temp.create(&t.dir);
    try testing.expectEqual(Swept{}, sweep(&t.dir, 0));
    closeFile(tmp.file);
    try testing.expectEqual(Swept{ .temporaries = 1 }, sweep(&t.dir, 0));
}

test "a doorbell connects with its owner not accepting, rings, and reports a hang-up both ways" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const l = try Listener.open(&t.dir, key, 4);
    defer l.close(&t.dir);
    try testing.expectEqual(@as(?posix.socket_t, null), try l.accept());

    // From the owner's own thread, before it accepts.
    const producer = try connect(&t.dir, key, 100);
    var lp = [_]sock.PollFd{.{ .fd = sock.pollHandle(l.fd), .events = sock.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), sock.poll(&lp, 1000));
    const consumer = (try l.accept()).?;
    defer closeSocket(consumer);

    var cp = [_]sock.PollFd{.{ .fd = sock.pollHandle(consumer), .events = sock.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), sock.poll(&cp, 0));
    try testing.expectEqual(@as(usize, 1), try write(producer, &.{1}));
    try testing.expectEqual(@as(usize, 1), sock.poll(&cp, 1000));
    var buf: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try read(consumer, &buf));
    try testing.expectError(error.WouldBlock, read(consumer, &buf));
    cp[0].revents = 0;
    try testing.expectEqual(@as(usize, 0), sock.poll(&cp, 0));

    // The producer goes: the consumer is woken, and reads the end.
    closeSocket(producer);
    try testing.expectEqual(@as(usize, 1), sock.poll(&cp, 1000));
    try testing.expectError(error.Closed, read(consumer, &buf));

    // The consumer goes: the producer's connection reports it.
    const second = try connect(&t.dir, key, 100);
    defer closeSocket(second);
    const accepted = (try l.accept()).?;
    closeSocket(accepted);
    var sp = [_]sock.PollFd{.{ .fd = sock.pollHandle(second), .events = sock.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), sock.poll(&sp, 1000));
    try testing.expectError(error.Closed, read(second, &buf));
}

test "a connect to a missing doorbell is refused" {
    if (!supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    try testing.expectError(error.Refused, connect(&t.dir, randomKey(), 100));
}

test "a connect to a full backlog is refused at once on POSIX" {
    if (comptime is_windows or !supported) return error.SkipZigTest;
    var t = try TestDir.init();
    defer t.deinit();
    const key = randomKey();
    const l = try Listener.open(&t.dir, key, 1);
    defer l.close(&t.dir);
    var held: [64]posix.socket_t = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |fd| closeSocket(fd);
    while (n < held.len) : (n += 1) {
        held[n] = connect(&t.dir, key, 0) catch |err| {
            try testing.expectEqual(error.Refused, err);
            break;
        };
    }
    try testing.expect(n > 0 and n < held.len);
}
