const std = @import("std");
const builtin = @import("builtin");

// A library opened by the system's loader: dlopen on Linux, macOS and the BSDs (the host links
// libc), LoadLibraryExW on Windows. The system does the loading; this only hides which one.
const DynLib = @This();

handle: *anyopaque,

const windows = builtin.os.tag == .windows;


// ################################################################################ //
// # OPENING                                                                      # //
// ################################################################################ //

pub fn open(path: []const u8) error{NameTooLong, OpenFailed}!DynLib {
    if(windows) {
        var buf: [std.Io.Dir.max_path_bytes:0]u16 = undefined;
        if(path.len >= buf.len) return error.NameTooLong;
        const len = std.unicode.wtf8ToWtf16Le(&buf, path) catch return error.OpenFailed;
        buf[len] = 0;
        return .{.handle = LoadLibraryExW(buf[0..len :0], null, 0) orelse return error.OpenFailed};
    }
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if(path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return .{.handle = std.c.dlopen(buf[0..path.len :0], .{.NOW = true}) orelse return error.OpenFailed};
}

pub fn lookup(lib: DynLib, comptime T: type, name: [:0]const u8) ?T {
    const symbol = if(windows) GetProcAddress(lib.handle, name) else std.c.dlsym(lib.handle, name);
    return @ptrCast(@alignCast(symbol orelse return null));
}

pub fn close(lib: *DynLib) void {
    if(windows) _ = FreeLibrary(lib.handle) else _ = std.c.dlclose(lib.handle);
    lib.* = undefined;
}

// why the last open failed, in the system's words
pub fn failure() []const u8 {
    if(windows) return "LoadLibraryExW failed";
    return std.mem.span(std.c.dlerror() orelse return "dlopen failed");
}

extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;


// ################################################################################ //
// # NEEDS                                                                        # //
// ################################################################################ //

// What a library file says about itself, read from its bytes without loading it: its own name
// (ELF DT_SONAME, Mach-O LC_ID_DYLIB, PE export name) and the libraries it needs (DT_NEEDED,
// LC_LOAD_DYLIB and kin, PE imports and delay imports). Names point into the bytes.
pub const Needs = struct {
    format: Format,
    name: ?[]const u8,
    libraries: []const []const u8,

    pub fn deinit(n: *Needs, gpa: std.mem.Allocator) void {
        gpa.free(n.libraries);
        n.* = undefined;
    }
};

pub const Format = enum { elf, pe, macho };

pub fn needs(gpa: std.mem.Allocator, bytes: []const u8) error{BadFormat, OutOfMemory}!Needs {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var out: Needs = .{.format = undefined, .name = null, .libraries = &.{}};
    if(bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) {
        out.format = .elf;
        out.name = try elf(gpa, bytes, &list);
    } else if(bytes.len >= 2 and std.mem.eql(u8, bytes[0..2], "MZ")) {
        out.format = .pe;
        out.name = try pe(gpa, bytes, &list);
    } else {
        out.format = .macho;
        out.name = try macho(gpa, bytes, &list);
    }
    out.libraries = try list.toOwnedSlice(gpa);
    return out;
}

const Reader = struct {
    bytes: []const u8,
    endian: std.builtin.Endian,

    fn int(r: Reader, comptime T: type, at: u64) error{BadFormat}!T {
        if(at > r.bytes.len or r.bytes.len - at < @sizeOf(T)) return error.BadFormat;
        return std.mem.readInt(T, r.bytes[@intCast(at)..][0..@sizeOf(T)], r.endian);
    }

    // a NUL-terminated string starting at `at`, not past `end`
    fn str(r: Reader, at: u64, end: u64) error{BadFormat}![]const u8 {
        const limit = @min(end, r.bytes.len);
        if(at >= limit) return error.BadFormat;
        const s = r.bytes[@intCast(at)..@intCast(limit)];
        return s[0..(std.mem.indexOfScalar(u8, s, 0) orelse return error.BadFormat)];
    }
};

fn elf(gpa: std.mem.Allocator, bytes: []const u8, list: *std.ArrayList([]const u8)) error{BadFormat, OutOfMemory}!?[]const u8 {
    if(bytes.len < 64 or bytes[4] != 2) return error.BadFormat; // 64-bit only, as keel
    const r: Reader = .{.bytes = bytes, .endian = if(bytes[5] == 1) .little else .big};
    const phoff = try r.int(u64, 32);
    const phentsize = try r.int(u16, 54);
    const phnum = try r.int(u16, 56);

    var dynamic: ?struct { offset: u64, size: u64 } = null;
    for (0..phnum) |i| {
        const ph = phoff + i * phentsize;
        if(try r.int(u32, ph) == 2) dynamic = .{.offset = try r.int(u64, ph + 8), .size = try r.int(u64, ph + 32)};
    }
    const dyn = dynamic orelse return null;

    var strtab: ?u64 = null;
    var strsz: u64 = 0;
    var soname: ?u64 = null;
    var i: u64 = 0;
    while(i + 16 <= dyn.size) : (i += 16) {
        const tag = try r.int(i64, dyn.offset + i);
        const val = try r.int(u64, dyn.offset + i + 8);
        switch(tag) {
            0 => break,
            5 => strtab = val,
            10 => strsz = val,
            14 => soname = val,
            else => {},
        }
    }
    // DT_STRTAB is an address: find the PT_LOAD holding it
    const table = try elfOffset(r, phoff, phentsize, phnum, strtab orelse return error.BadFormat);
    i = 0;
    while(i + 16 <= dyn.size) : (i += 16) {
        const tag = try r.int(i64, dyn.offset + i);
        if(tag == 0) break;
        if(tag == 1) try list.append(gpa, try r.str(table + try r.int(u64, dyn.offset + i + 8), table + strsz));
    }
    return if(soname) |s| try r.str(table + s, table + strsz) else null;
}

fn elfOffset(r: Reader, phoff: u64, phentsize: u16, phnum: u16, addr: u64) error{BadFormat}!u64 {
    for (0..phnum) |i| {
        const ph = phoff + i * phentsize;
        if(try r.int(u32, ph) != 1) continue;
        const vaddr = try r.int(u64, ph + 16);
        if(addr >= vaddr and addr - vaddr < try r.int(u64, ph + 32)) return addr - vaddr + try r.int(u64, ph + 8);
    }
    return error.BadFormat;
}

fn pe(gpa: std.mem.Allocator, bytes: []const u8, list: *std.ArrayList([]const u8)) error{BadFormat, OutOfMemory}!?[]const u8 {
    const r: Reader = .{.bytes = bytes, .endian = .little};
    const coff = @as(u64, try r.int(u32, 0x3c)) + 4;
    if(try r.int(u32, coff - 4) != 0x4550) return error.BadFormat; // "PE\0\0"
    const sections = try r.int(u16, coff + 2);
    const opt = coff + 20;
    const opt_size = try r.int(u16, coff + 16);
    if(try r.int(u16, opt) != 0x20b) return error.BadFormat; // PE32+, 64-bit only
    const dirs = try r.int(u32, opt + 108);
    const at: Pe = .{.r = r, .table = opt + opt_size, .count = sections};

    if(dirs > 1) {
        if(try at.offset(try r.int(u32, opt + 112 + 8))) |imports| {
            var d = imports;
            while(try r.int(u32, d + 12) != 0) : (d += 20) try list.append(gpa, try at.str(try r.int(u32, d + 12)));
        }
    }
    if(dirs > 13) {
        if(try at.offset(try r.int(u32, opt + 112 + 13 * 8))) |delayed| {
            var d = delayed;
            while(try r.int(u32, d + 4) != 0) : (d += 32) try list.append(gpa, try at.str(try r.int(u32, d + 4)));
        }
    }
    if(dirs > 0) {
        if(try at.offset(try r.int(u32, opt + 112))) |exports| return try at.str(try r.int(u32, exports + 12));
    }
    return null;
}

const Pe = struct {
    r: Reader,
    table: u64,
    count: u16,

    // a relative virtual address to a file offset, through the section table; 0 means absent
    fn offset(p: Pe, rva: u32) error{BadFormat}!?u64 {
        if(rva == 0) return null;
        for (0..p.count) |i| {
            const s = p.table + i * 40;
            const va = try p.r.int(u32, s + 12);
            const size = @max(try p.r.int(u32, s + 8), try p.r.int(u32, s + 16));
            if(rva >= va and rva - va < size) return @as(u64, rva - va) + try p.r.int(u32, s + 20);
        }
        return error.BadFormat;
    }

    fn str(p: Pe, rva: u32) error{BadFormat}![]const u8 {
        return p.r.str((try p.offset(rva)) orelse return error.BadFormat, p.r.bytes.len);
    }
};

fn macho(gpa: std.mem.Allocator, bytes: []const u8, list: *std.ArrayList([]const u8)) error{BadFormat, OutOfMemory}!?[]const u8 {
    const be: Reader = .{.bytes = bytes, .endian = .big};
    const magic = try be.int(u32, 0);
    // a universal file: the slice for this machine
    if(magic == 0xcafebabe or magic == 0xcafebabf) {
        const wide = magic == 0xcafebabf;
        const want: u32 = switch(builtin.cpu.arch) {
            .x86_64 => 0x01000007,
            .aarch64 => 0x0100000c,
            else => return error.BadFormat,
        };
        for (0..try be.int(u32, 4)) |i| {
            const arch = 8 + i * @as(u64, if(wide) 32 else 20);
            if(try be.int(u32, arch) != want) continue;
            const start = if(wide) try be.int(u64, arch + 8) else try be.int(u32, arch + 8);
            const size = if(wide) try be.int(u64, arch + 16) else try be.int(u32, arch + 12);
            if(start > bytes.len or bytes.len - start < size) return error.BadFormat;
            return macho(gpa, bytes[@intCast(start)..@intCast(start + size)], list);
        }
        return error.BadFormat;
    }

    const r: Reader = .{.bytes = bytes, .endian = .little};
    if(try r.int(u32, 0) != 0xfeedfacf) return error.BadFormat; // 64-bit only
    var cmd: u64 = 32;
    var name: ?[]const u8 = null;
    for (0..try r.int(u32, 16)) |_| {
        const kind = try r.int(u32, cmd);
        const size = try r.int(u32, cmd + 4);
        if(size < 8) return error.BadFormat;
        switch(kind) {
            // LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB
            0xc, 0x80000018, 0x8000001f, 0x20, 0x80000023 => try list.append(gpa, try r.str(cmd + try r.int(u32, cmd + 8), cmd + size)),
            0xd => name = try r.str(cmd + try r.int(u32, cmd + 8), cmd + size), // LC_ID_DYLIB
            else => {},
        }
        cmd += size;
    }
    return name;
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

test "needs refuses what isn't a library" {
    try testing.expectError(error.BadFormat, needs(testing.allocator, "not a library at all"));
    try testing.expectError(error.BadFormat, needs(testing.allocator, "\x7fELF"));
    try testing.expectError(error.BadFormat, needs(testing.allocator, "MZ"));
}
