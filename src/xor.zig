//! xor — standalone XOR-pattern extractor (CLI port of xor.cpp).
const std = @import("std");
const common = @import("common.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const argv0 = if (args.len > 0) args[0] else "xor";

    var in: []const u8 = "";
    var out: []const u8 = "";
    var pattern: ?[]const u8 = null;
    var offset: u64 = 0;
    var size: u64 = 0;
    var help = false;

    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (in.len == 0) {
                in = arg;
            } else if (out.len == 0) {
                out = arg;
            } else {
                try common.eprint(io, "Extra argument: {s}\n", .{arg});
                help = true;
            }
        } else if (std.mem.eql(u8, arg, "--pattern=np890")) {
            pattern = &common.pattern_890;
        } else if (std.mem.startsWith(u8, arg, "--offset=")) {
            offset = common.strtoul_u64(arg[9..]);
        } else if (std.mem.startsWith(u8, arg, "--size=")) {
            size = common.strtoul_u64(arg[7..]);
        } else if (std.mem.eql(u8, arg, "--help")) {
            help = true;
        } else {
            try common.eprint(io, "Unknown argument: {s}\n", .{arg});
            help = true;
        }
    }
    if (pattern == null or out.len == 0) help = true;

    if (help) {
        try common.oprint(io,
            \\Usage:
            \\    {s} --pattern=np890 [--offset=8192] [--size=2048] input.bin output.bin
            \\Available XOR patterns: np890
        , .{argv0});
        return 1;
    }

    var err: common.Err = .{};
    extract(io, &err, in, out, pattern.?, offset, size) catch |e| switch (e) {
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

fn extract(
    io: std.Io,
    err: *common.Err,
    in_path: []const u8,
    out_path: []const u8,
    pattern: []const u8,
    offset: u64,
    size: u64,
) !void {
    const cwd = std.Io.Dir.cwd();
    const sin = cwd.openFile(io, in_path, .{}) catch
        return err.set("Could not open input file {s}", .{in_path});
    defer sin.close(io);

    const sout = cwd.createFile(io, out_path, .{}) catch
        return err.set("Could not open output file {s}", .{out_path});
    defer sout.close(io);
    var fw = sout.writer(io, &buf_static);
    const w = &fw.interface;
    defer w.flush() catch {};

    var cursor = offset;
    var remaining = size;
    while (true) {
        // C++ stream read errors surface as gcount==0 (EOF-like)
        const n = sin.readPositionalAll(io, buf2_static[0..4096], cursor) catch 0;
        if (n == 0) break;
        const wsize: usize = if (remaining != 0)
            @intCast(@min(remaining, n))
        else
            n;
        const bsize8 = (wsize + 7) / 8 * 8;
        try common.codec_xor(err, buf2_static[0..bsize8], pattern);
        try w.writeAll(buf2_static[0..wsize]);
        cursor += n;
        if (remaining != 0) {
            remaining -= wsize;
            if (remaining == 0) break;
        }
    }
    try w.flush();
}

var buf_static: [65536]u8 = undefined;
var buf2_static align(8) = std.mem.zeroes([4096 + 8]u8);