//! nimg — convert between NIMG containers (mkpkg package fstype 15, vendor
//! name "ext3_qc") and raw disk images. The container is a sparse *encoder*,
//! not a compressor: all-zero blocks are not stored. Format reference:
//! src/nimg.zig and np6800p/upgrade-re/RESEARCH.md.
//!
//! Usage:
//!     nimg decode segment.nimg raw.img [--no-verify]
//!     nimg encode raw.img segment.nimg [--block=32768]
//!     nimg info segment.nimg
const std = @import("std");
const common = @import("common.zig");
const nimg = @import("nimg.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const argv0 = if (args.len > 0) args[0] else "nimg";

    var help = args.len < 2;
    var cmd: []const u8 = "";
    var in: []const u8 = "";
    var out: []const u8 = "";
    var verify = true;
    var block_len: u32 = 32768; // vendor default

    if (args.len >= 2) {
        cmd = args[1];
        for (args[2..]) |arg| {
            if (!std.mem.startsWith(u8, arg, "--")) {
                if (in.len == 0) {
                    in = arg;
                } else if (out.len == 0) {
                    out = arg;
                } else {
                    try common.eprint(io, "Extra argument: {s}\n", .{arg});
                    help = true;
                }
            } else if (std.mem.eql(u8, arg, "--no-verify")) {
                verify = false;
            } else if (std.mem.startsWith(u8, arg, "--block=")) {
                block_len = common.strtoul_u32(arg[8..]);
            } else if (std.mem.eql(u8, arg, "--help")) {
                help = true;
            } else {
                try common.eprint(io, "Unknown argument: {s}\n", .{arg});
                help = true;
            }
        }
    }

    const is_decode = std.mem.eql(u8, cmd, "decode");
    const is_encode = std.mem.eql(u8, cmd, "encode");
    const is_info = std.mem.eql(u8, cmd, "info");
    if (!is_decode and !is_encode and !is_info) help = true;
    if (in.len == 0) help = true;
    if ((is_decode or is_encode) and out.len == 0) help = true;

    if (help) {
        try common.oprint(io,
            \\Usage:
            \\    {s} decode input.nimg output.img [--no-verify]
            \\    {s} encode input.img  output.nimg [--block=32768]
            \\    {s} info   input.nimg
            \\
            \\decode: NIMG container -> raw image. Verifies orgi_crc32 over
            \\        the stored blocks (the device-side write_qc check)
            \\        unless --no-verify. The raw image is zero-padded to a
            \\        multiple of block_len (pos_array_len x block_len).
            \\encode: raw image -> NIMG container, in the canonical minimal
            \\        sparse form: every all-zero block becomes a skip entry.
            \\        Vendor containers may also STORE all-zero blocks (an
            \\        encoder quirk observed in upgrade-1.0.9.bin), so
            \\        re-encoded output is smaller and not byte-identical to
            \\        vendor files — but it decodes to the same image.
            \\        A trailing partial block is zero-padded.
            \\info:   header + block summary (fast; verifies no CRCs).
        , .{ argv0, argv0, argv0 });
        return 1;
    }

    var err: common.Err = .{};
    run(io, arena, &err, cmd, in, out, verify, block_len) catch |e| switch (e) {
        error.Fail => {
            try common.eprint(io, "Error: {s}\n", .{err.slice()});
            return 1;
        },
        else => {
            try common.eprint(io, "Error: {t}\n", .{e});
            return 1;
        },
    };
    return 0;
}

fn run(
    io: std.Io,
    arena: std.mem.Allocator,
    err: *common.Err,
    cmd: []const u8,
    in: []const u8,
    out: []const u8,
    verify: bool,
    block_len: u32,
) !void {
    const cwd = std.Io.Dir.cwd();
    const is_encode = std.mem.eql(u8, cmd, "encode");
    const is_info = std.mem.eql(u8, cmd, "info");

    if (is_encode) {
        const sin = cwd.openFile(io, in, .{}) catch
            return err.set("Could not open input file {s}", .{in});
        defer sin.close(io);
        const sout = cwd.createFile(io, out, .{}) catch
            return err.set("Could not open output file {s}", .{out});
        defer sout.close(io);
        try nimg.encode(arena, err, io, sin, sout, block_len);
        return;
    }

    const sin = cwd.openFile(io, in, .{}) catch
        return err.set("Could not open input file {s}", .{in});
    defer sin.close(io);
    const insize = try sin.length(io);

    if (is_info) {
        const inf = try nimg.info(arena, err, io, sin, insize);
        const decoded = @as(u64, inf.h.pos_array_len) * inf.h.block_len;
        try common.oprint(io,
            \\block_len=    {d}
            \\pos_array_len={d}
            \\orgi_length=  {d} (0x{x:0>8})
            \\orgi_crc32=   0x{x:0>8}
            \\stored=       {d} blocks
            \\zero=         {d} blocks
            \\data_bytes=   {d}
            \\file_size=    {d}
            \\decoded_size= {d} bytes ({d:.2} GiB)
            \\
        , .{
            inf.h.block_len,
            inf.h.pos_array_len,
            inf.h.orgi_length,
            inf.h.orgi_length,
            inf.h.orgi_crc32,
            inf.stored,
            inf.skipped,
            inf.data_bytes,
            inf.file_size,
            decoded,
            @as(f64, @floatFromInt(decoded)) / (1024.0 * 1024.0 * 1024.0),
        });
        return;
    }

    // decode
    const sout = cwd.createFile(io, out, .{}) catch
        return err.set("Could not open output file {s}", .{out});
    defer sout.close(io);
    _ = try nimg.decode(arena, err, io, sin, 0, insize, sout, verify);
}
