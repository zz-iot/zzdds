//! Host build tool that inspects linked freestanding ELFs for:
//!   1. Zero unresolved global/weak symbols (SHN_UNDEF)
//!   2. Zero 64-bit atomic libcalls (__atomic_*_8, __sync_*_8)
//!   3. Zero hosted OS / libc / OS-allocator symbols (pthread_, clock_gettime,
//!      nanosleep, getifaddrs, smp_allocator, c_allocator, page_allocator,
//!      Io.Threaded, PollBackend).

const std = @import("std");

const forbidden_substrings = [_][]const u8{
    "__atomic_load_8",
    "__atomic_store_8",
    "__atomic_exchange_8",
    "__atomic_compare_exchange_8",
    "__atomic_fetch_add_8",
    "__atomic_fetch_sub_8",
    "__atomic_fetch_or_8",
    "__atomic_fetch_and_8",
    "__atomic_fetch_xor_8",
    "__sync_val_compare_and_swap_8",
    "__sync_bool_compare_and_swap_8",
    "__sync_fetch_and_add_8",
    "__sync_fetch_and_sub_8",
    "pthread_",
    "clock_gettime",
    "nanosleep",
    "getifaddrs",
    "smp_allocator",
    "c_allocator",
    "page_allocator",
    "Io.Threaded",
    "PollBackend",
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    if (args.len < 2) {
        std.log.err("usage: check_elf <elf-path> [<elf-path>...]", .{});
        return error.InvalidArguments;
    }

    for (args[1..]) |path| {
        try verifyElf(io, alloc, path);
    }
}

fn verifyElf(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(bytes);

    if (bytes.len < @sizeOf(std.elf.Elf32_Ehdr) or !std.mem.eql(u8, bytes[0..4], std.elf.MAGIC)) {
        std.log.err("{s}: not a valid ELF file", .{path});
        return error.InvalidElf;
    }
    if (bytes[std.elf.EI_CLASS] != std.elf.ELFCLASS32) {
        std.log.err("{s}: expected 32-bit ELF (ELFCLASS32)", .{path});
        return error.ExpectedElf32;
    }

    const ehdr: *align(1) const std.elf.Elf32_Ehdr = @ptrCast(bytes.ptr);
    const shoff: usize = ehdr.e_shoff;
    const shentsize: usize = ehdr.e_shentsize;
    const shnum: usize = ehdr.e_shnum;
    if (shoff == 0 or shnum == 0 or shoff + shnum * shentsize > bytes.len) {
        std.log.err("{s}: missing or truncated section headers", .{path});
        return error.InvalidElf;
    }

    var found_symtab = false;
    var violations: usize = 0;

    for (0..shnum) |i| {
        const sh: *align(1) const std.elf.Elf32_Shdr = @ptrCast(bytes.ptr + shoff + i * shentsize);
        if (sh.sh_type != std.elf.SHT_SYMTAB) continue;
        found_symtab = true;

        const str_idx: usize = sh.sh_link;
        if (str_idx >= shnum) return error.InvalidElf;
        const str_sh: *align(1) const std.elf.Elf32_Shdr = @ptrCast(bytes.ptr + shoff + str_idx * shentsize);
        const strtab = bytes[str_sh.sh_offset .. str_sh.sh_offset + str_sh.sh_size];

        const sym_count = sh.sh_size / @sizeOf(std.elf.Elf32_Sym);
        for (1..sym_count) |si| {
            const sym: *align(1) const std.elf.Elf32_Sym = @ptrCast(bytes.ptr + sh.sh_offset + si * @sizeOf(std.elf.Elf32_Sym));
            if (sym.st_name >= strtab.len) continue;
            const name = std.mem.sliceTo(strtab[sym.st_name..], 0);
            if (name.len == 0) continue;

            const bind = sym.st_bind();
            if (sym.st_shndx == std.elf.SHN_UNDEF and (bind == std.elf.STB_GLOBAL or bind == std.elf.STB_WEAK)) {
                std.log.err("{s}: unresolved symbol '{s}'", .{ path, name });
                violations += 1;
            }
            for (forbidden_substrings) |needle| {
                if (std.mem.indexOf(u8, name, needle) != null) {
                    std.log.err("{s}: forbidden freestanding symbol '{s}' (matched '{s}')", .{ path, name, needle });
                    violations += 1;
                }
            }
        }
    }

    if (!found_symtab) {
        std.log.err("{s}: no SHT_SYMTAB section found (ensure strip=false)", .{path});
        return error.MissingSymtab;
    }
    if (violations > 0) {
        std.log.err("{s}: {d} freestanding ELF symbol violation(s)", .{ path, violations });
        return error.FreestandingSymbolViolation;
    }
}
