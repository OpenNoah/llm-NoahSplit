//! pkginfo — dump np1000 package header info (CLI port of info.c).
//! Note: the fstype naming table differs from mkpkg's (info.c only names
//! 0/6/7/8; extended here with 15 = "nimg").
const std = @import("std");
const common = @import("common.zig");

const HEADER_SIZE = 2048;
const PKG_COUNT = 31;

/// info.c fstype(): names for 0/6/7/8 only, "unknownN" otherwise
/// (+ 15 -> "nimg", added with the NP6800 NIMG naming).
fn fstypeDisplay(v: u32, buf: []u8) []const u8 {
    return switch (v) {
        0 => "none",
        6 => "raw",
        7 => "nor",
        8 => "ubifs",
        15 => "nimg",
        else => std.fmt.bufPrint(buf, "unknown{d}", .{v}) catch "unknown?",
    };
}

fn errnoOf(e: anyerror) u32 {
    return switch (e) {
        error.FileNotFound => 2, // ENOENT
        error.AccessDenied => 13, // EACCES
        error.BadFileDescriptor => 9, // EBADF
        error.IsDir => 21, // EISDIR
        error.NotDir => 20, // ENOTDIR
        error.NameTooLong => 36, // ENAMETOOLONG
        error.SymLinkLoop => 40, // ELOOP
        error.ProcessFdQuotaExceeded => 23, // ENFILE
        error.SystemFdQuotaExceeded => 23, // EMFILE
        error.NoDevice => 19, // ENODEV
        error.NoSpaceLeft => 28, // ENOSPC
        error.DeviceBusy => 16, // EBUSY
        else => 0,
    };
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const argv0 = if (args.len > 0) args[0] else "pkginfo";

    var in: []const u8 = "";
    var help = false;
    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (in.len == 0) {
                in = arg;
            } else {
                try common.eprint(io, "Extra argument: {s}\n", .{arg});
                help = true;
            }
        } else if (std.mem.eql(u8, arg, "--help")) {
            help = true;
        } else {
            try common.eprint(io, "Unknown argument: {s}\n", .{arg});
            help = true;
        }
    }
    if (in.len == 0) help = true;

    if (help) {
        try common.oprint(io, "Usage:\n    {s} input.bin\n", .{argv0});
        return 1;
    }

    const file = std.Io.Dir.cwd().openFile(io, in, .{}) catch |e| {
        try common.eprint(io, "Could not open input file {s}: {d}\n", .{ in, errnoOf(e) });
        return 1;
    };
    defer file.close(io);

    const header = try arena.alloc(u8, HEADER_SIZE);
    const n = file.readPositionalAll(io, header, 0) catch |e| {
        try common.eprint(io, "Error reading from file {s}: {d}\n", .{ in, errnoOf(e) });
        return 1;
    };
    if (n != HEADER_SIZE) {
        // C++ prints a stale errno here (read() short-returns set none) -> 0
        try common.eprint(io, "Error reading from file {s}: {d}\n", .{ in, 0 });
        return 1;
    }
    common.codec_swap(header);

    var fsty_buf: [16]u8 = undefined;

    const tag = common.cstr(header[0..8]);
    const ver = std.mem.readInt(u32, header[8..12], .little);
    try common.oprint(io, "{s}\t0x{x:0>8}\n", .{ tag, ver });

    var i: usize = 1;
    while (i <= PKG_COUNT) : (i += 1) {
        const base = 64 + (i - 1) * 64;
        const size = std.mem.readInt(u32, header[base + 0 ..][0..4], .little);
        if (size == 0) continue;
        const offset = std.mem.readInt(u32, header[base + 4 ..][0..4], .little);
        const pver = std.mem.readInt(u32, header[base + 8 ..][0..4], .little);
        const pfs = std.mem.readInt(u32, header[base + 12 ..][0..4], .little);
        const crc = std.mem.readInt(u32, header[base + 16 ..][0..4], .little);
        const dev = common.cstr(header[base + 20 .. base + 64]);
        try common.oprint(io, "{d}\t0x{x:0>8}\t{s}", .{ i, pver, dev });
        try common.oprint(io, "\t{s}\t0x{x:0>8}\t0x{x:0>8}\t0x{x:0>8}\n", .{ fstypeDisplay(pfs, &fsty_buf), offset, size, crc });
    }
    return 0;
}