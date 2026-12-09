//! np890-format extraction, ported 1:1 from np890.cpp: fixed-offset XOR
//! sections, three setup-layout variants, device/system tables, zlib/gzip
//! inflate chunks, and the XOR codec. Log formatting (hex carryover in the
//! fixed-section lines, dec everywhere after the setup banner) reproduced.
//!
//! Divergence vs C++ (corrupt-input edges only): zlib error message texts
//! differ (std flate errors vs zlib's), and short header reads error out
//! instead of reading stale buffers.
const std = @import("std");
const common = @import("common.zig");
const flate = std.compress.flate;

const Io = std.Io;
const Err = common.Err;
const Fail = common.Fail;

const SETUP_OFFSET: u64 = 0x30000;
const SETUP_READ_SIZE: usize = 168; // sizeof(union setup_t)

const Section = struct { file: []const u8, name: []const u8, offset: u32, size: u32 };

const sections = [_]Section{
    .{ .file = "ploader", .name = "Primary loader", .offset = 0, .size = 0x8000 },
    .{ .file = "sloader", .name = "Secondary loader", .offset = 0x8000, .size = 0x10000 },
    .{ .file = "updtool", .name = "Update tool", .offset = 0x18000, .size = 0x18000 },
};

const destinations = [9][]const u8{
    "/dev/_nand0",
    "/dev/_nand1",
    "/dev/_nand2",
    "/dev/_nand3",
    "/dev/_nand4",
    "/dev/_nand5",
    "/dev/_nand6",
    "/dev/_nand7",
    "/tmp/sysdata.img",
};

fn destination(alloc: std.mem.Allocator, v: u32) ![]const u8 {
    if (v < destinations.len) return destinations[v];
    return std.fmt.allocPrint(alloc, "unknown{d}.bin", .{v});
}

/// np890.cpp zlib_inflate(): strict single-shot inflate with gzip/zlib
/// auto-detection (inflateInit2(32+MAX_WBITS)).
fn zlibInflate(err: *Err, zbuf: []const u8, ubuf: []u8) Fail!void {
    const container: flate.Container = if (zbuf.len >= 2 and zbuf[0] == 0x1f and zbuf[1] == 0x8b)
        .gzip
    else
        .zlib;
    var input = Io.Reader.fixed(zbuf);
    var d = flate.Decompress.init(&input, container, &.{});
    var out = Io.Writer.fixed(ubuf);
    _ = d.reader.streamRemaining(&out) catch |e|
        return err.set("zlib inflate error: {t}", .{e});
    if (input.seek != zbuf.len)
        return err.set("zlib compressed size mismatch: {d} should be {d}", .{ input.seek, zbuf.len });
    if (out.end != ubuf.len)
        return err.set("zlib uncompressed size mismatch: {d} should be {d}", .{ out.end, ubuf.len });
}

fn readAt(err: *Err, io: Io, file: Io.File, buf: []u8, pos: u64, msg: []const u8) Fail!void {
    const n = file.readPositionalAll(io, buf, pos) catch
        return err.set("{s}", .{msg}); // I/O error ≈ read failure upstream
    if (n != buf.len) return err.set("{s}", .{msg});
}

fn readU32(err: *Err, io: Io, file: Io.File, pos: u64, msg: []const u8) Fail!u32 {
    var b: [4]u8 = undefined;
    try readAt(err, io, file, &b, pos, msg);
    return std.mem.readInt(u32, &b, .little);
}

fn u32at(b: []const u8, k: usize) u32 {
    return std.mem.readInt(u32, b[k * 4 ..][0..4], .little);
}

/// np890.cpp copy(): sequential/positional section copier with optional XOR
/// pattern and zlib-chunk inflate mode.
fn copy890(
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    file: Io.File,
    cursor: *u64,
    out_dir: ?[]const u8,
    filename: []const u8,
    offset: ?u64,
    size: u32,
    align_: u64,
    codec: i32,
    ext: bool,
    inflate: bool,
) !void {
    if (offset) |o| cursor.* = o;

    // Select XOR pattern (codec < 0 -> np890 pattern; else 8× low byte)
    var xpattern: [8]u8 = undefined;
    const px: []const u8 = if (codec < 0)
        &common.pattern_890
    else blk: {
        @memset(&xpattern, @truncate(@as(u32, @bitCast(@as(i32, codec)))));
        break :blk &xpattern;
    };

    // Output file (C++ opens unconditionally but only uses it when ext;
    // failure is an error only in ext mode)
    var out_file: ?Io.File = null;
    var ow: ?*Io.Writer = null;
    if (ext) {
        const path = try common.pathJoin(alloc, out_dir, filename);
        defer alloc.free(path);
        const f = Io.Dir.cwd().createFile(io, path, .{}) catch
            return err.set("Could not open output file {s}", .{path});
        out_file = f;
        out_fw = f.writer(io, &out_buf_static);
        ow = &out_fw.interface;
    }
    defer if (out_file) |f| {
        if (ow) |w| w.flush() catch {};
        f.close(io);
    };

    const block4m: usize = 4 * 1024 * 1024;

    if (inflate) {
        while (true) {
            const uncompressed = try readU32(err, io, file, cursor.*, "Could not read uncompressed size");
            cursor.* += 4;
            const zsize = try readU32(err, io, file, cursor.*, "Could not read compressed size");
            cursor.* += 4;
            if (uncompressed == 0) return; // No padding applied
            const asize32: u32 = (zsize +% 7) & ~@as(u32, 7); // C++ u32 wrap semantics
            const asize: usize = @intCast(asize32);
            const zbuf = try alloc.alloc(u8, asize);
            defer alloc.free(zbuf);
            if (zsize != 0) {
                const zbuf_in = try alloc.alloc(u8, zsize);
                defer alloc.free(zbuf_in);
                try readAt(err, io, file, zbuf_in, cursor.*, "Could not read zlib data");
                cursor.* += zsize;
                @memcpy(zbuf[0..zsize], zbuf_in);
            }
            // XOR over the 8-aligned size (tail is zeros here; upstream
            // leaves it uninitialised — unobservable)
            try common.codec_xor(err, zbuf, px);
            const ubuf = try alloc.alloc(u8, uncompressed);
            defer alloc.free(ubuf);
            try zlibInflate(err, zbuf[0..zsize], ubuf);
            if (ow) |w| try w.writeAll(ubuf);
        }
    }

    // Raw loop
    var rsize: u64 = size;
    const buf = try alloc.alloc(u8, block4m + 8);
    defer alloc.free(buf);
    var bsize: usize = if (rsize != 0) @intCast(@min(rsize, block4m)) else block4m;
    while (true) {
        const want = @min(bsize, buf.len);
        // C++ stream read errors surface as gcount==0 (EOF-like)
        const read = file.readPositionalAll(io, buf[0..want], cursor.*) catch 0;
        if (read == 0) break;
        const bsize8 = (read + 7) / 8 * 8;
        try common.codec_xor(err, buf[0..bsize8], px);
        if (ow) |w| try w.writeAll(buf[0..read]);
        cursor.* += read;
        if (rsize != 0) {
            rsize -= read;
            if (rsize == 0) break;
            bsize = @intCast(@min(rsize, bsize));
        }
    }
    if (rsize != 0) return err.set("Unexpected end of file", .{});

    const padding: u64 = (align_ - (@as(u64, size) % align_)) % align_;
    if (ow) |w| {
        if (padding > 0) {
            const zeroes = std.mem.zeroes([512]u8);
            const p: usize = @intCast(padding);
            try w.writeAll(zeroes[0..p]);
        }
    }
}

var out_buf_static: [65536]u8 = undefined;
var out_fw: Io.File.Writer = undefined;

pub fn extract(
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    in_path: []const u8,
    out_path: []const u8,
    ext: bool,
) !void {
    const cwd = Io.Dir.cwd();
    const sin = cwd.openFile(io, in_path, .{}) catch
        return err.set("Could not open input file {s}", .{in_path});
    defer sin.close(io);

    const sout = cwd.createFile(io, out_path, .{}) catch
        return err.set("Could not open output file {s}", .{out_path});
    defer sout.close(io);
    var log_fw = sout.writer(io, &log_buf_static);
    const w = &log_fw.interface;
    defer w.flush() catch {};

    const out_dir = std.fs.path.dirname(out_path);

    // Sections at constant offsets (hex carryover starts with the first one)
    try w.print("Fixed offset encrypted sections\n", .{});
    var cursor: u64 = 0;
    for (sections) |sec| {
        try copy890(alloc, io, err, sin, &cursor, out_dir, sec.file, sec.offset, sec.size, 1, -1, ext, false);
        try w.print("{s}\toffset\t0x{x}\tsize\t0x{x}\t{s}\n", .{ sec.file, sec.offset, sec.size, sec.name });
    }

    // Setup information at 0x30000 (three layout variants)
    const setup = try alloc.alloc(u8, SETUP_READ_SIZE);
    defer alloc.free(setup);
    try readAt(err, io, sin, setup, SETUP_OFFSET, "Could not read setup information");

    // setup.type after branch resolution: 1=early, 0=newer, 2=v02
    var setup_type: u32 = undefined;
    var advance: u64 = undefined;
    if (setup[64] != 'n') {
        // Early version: menu layout at offset 0
        setup_type = 1;
        advance = 72; // sizeof(setup.menu.raw)
        try w.print("\nMenu Information\n", .{});
        try w.print("    Date:        {s}\n", .{common.cstr(setup[0..32])});
        try w.print("    Auto run:    {d}\n", .{u32at(setup, 8)});
        try w.print("    Quiet:       {d}\n", .{u32at(setup, 9)});
        try w.print("    Reserved[0]: {d}\n", .{u32at(setup, 10)});
        try w.print("    Reserved[1]: {d}\n", .{u32at(setup, 11)});
        try w.print("    Keep logs:   {d}\n", .{u32at(setup, 12)});
        try w.print("    Dump NAND:   {d}\n", .{u32at(setup, 13)});
        try w.print("    Reserved[2]: {d}\n", .{u32at(setup, 14)});
        try w.print("    Reserved[3]: {d}\n", .{u32at(setup, 15)});
        try w.print("    Reserved[4]: {d}\n", .{u32at(setup, 16)});
        try w.print("    Reserved[5]: {d}\n", .{u32at(setup, 17)});
    } else if (u32at(setup, 35) != 0) {
        // Newer version
        setup_type = 0;
        advance = 140; // sizeof(setup.raw)
        try w.print("\nSetup Information\n", .{});
        try w.print("    Version:   {s}\n", .{common.cstr(setup[0..32])});
        try w.print("    Date:      {s}\n", .{common.cstr(setup[32..64])});
        try w.print("    Model:     {s}\n", .{common.cstr(setup[64..96])});
        try w.print("    Hostname:  {s}\n", .{common.cstr(setup[96..128])});
        try w.print("    Auto run:  {d}\n", .{u32at(setup, 32)});
        try w.print("    Keep logs: {d}\n", .{u32at(setup, 33)});
        try w.print("    Dump NAND: {d}\n", .{u32at(setup, 34)});
    } else {
        // Version 1.1.02
        setup_type = 2;
        advance = 168; // sizeof(setup.v02.raw)
        try w.print("\nSetup Information\n", .{});
        try w.print("    Version:     {s}\n", .{common.cstr(setup[0..32])});
        try w.print("    Date:        {s}\n", .{common.cstr(setup[32..64])});
        try w.print("    Model:       {s}\n", .{common.cstr(setup[64..96])});
        try w.print("    Hostname:    {s}\n", .{common.cstr(setup[96..128])});
        try w.print("    Auto run:    {d}\n", .{u32at(setup, 32)});
        try w.print("    Quiet:       {d}\n", .{u32at(setup, 33)});
        try w.print("    Reserved[0]: {d}\n", .{u32at(setup, 34)});
        try w.print("    Reserved[1]: {d}\n", .{u32at(setup, 35)});
        try w.print("    Keep logs:   {d}\n", .{u32at(setup, 36)});
        try w.print("    Dump NAND:   {d}\n", .{u32at(setup, 37)});
        try w.print("    Reserved[2]: {d}\n", .{u32at(setup, 38)});
        try w.print("    Reserved[3]: {d}\n", .{u32at(setup, 39)});
        try w.print("    Reserved[4]: {d}\n", .{u32at(setup, 40)});
        try w.print("    Reserved[5]: {d}\n", .{u32at(setup, 41)});
    }
    cursor = SETUP_OFFSET + advance;

    // Device information
    const ndev = try readU32(err, io, sin, cursor, "Could not read number of devices");
    cursor += 4;
    if (ndev > 10) return err.set("Too many devices: {d}", .{ndev}); // upstream fpos[10] would read OOB
    const devs = try alloc.alloc([7]u32, ndev);
    defer alloc.free(devs);
    for (devs) |*dev| {
        var b: [28]u8 = undefined;
        try readAt(err, io, sin, &b, cursor, "Could not read device information");
        cursor += 28;
        for (dev, 0..) |*f, k| f.* = u32at(&b, k);
    }

    // System data section
    const nsys = try readU32(err, io, sin, cursor, "Could not read number of system data sections");
    cursor += 4;
    try w.print("\nSystem file sections\n", .{});
    for (0..nsys) |i| {
        var b: [20]u8 = undefined;
        try readAt(err, io, sin, &b, cursor, "Could not read system data section");
        cursor += 20;
        const index = u32at(&b, 0);
        const ssize = u32at(&b, 1);
        const rawsize = u32at(&b, 2);
        const compressed = u32at(&b, 3);
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "sys{d}{s}", .{ i, if (compressed != 0) ".gz" else ".bin" }) catch unreachable;
        try w.print("    sys{d}\n", .{i});
        try w.print("        Index:             {d}\n", .{index});
        try w.print("        Data size:         {d}\n", .{ssize});
        try w.print("        Uncompressed size: {d}\n", .{rawsize});
        try w.print("        Compressed:        {d}\n", .{compressed});
        try w.print("        Dumped file:       {s}\n", .{name});
        try copy890(alloc, io, err, sin, &cursor, out_dir, name, null, ssize, 1, 0, ext, false);
    }

    // File offset table
    var fpos = std.mem.zeroes([10]u32);
    {
        var b: [40]u8 = undefined;
        try readAt(err, io, sin, &b, cursor, "Could not read file offset table");
        cursor += 40;
        for (&fpos, 0..) |*f, k| f.* = u32at(&b, k);
    }

    // Dump device data section
    try w.print("\nDevice Information\n", .{});
    for (devs, 0..) |dev, i| {
        const dest_full = try destination(alloc, dev[1]);
        defer if (dev[1] >= destinations.len) alloc.free(dest_full);
        const offset = fpos[i];
        try w.print("    dev{d}\n", .{i});
        try w.print("        Type:              {d}\n", .{dev[0]});
        try w.print("        Destination:       {s}\n", .{dest_full});
        try w.print("        Data size:         {d}\n", .{dev[2]});
        try w.print("        Uncompressed size: {d}\n", .{dev[3]});
        try w.print("        Compressed:        {d}\n", .{dev[4]});
        try w.print("        XOR pattern:       {d}\n", .{dev[5]});
        try w.print("        Checksum:          {d}\n", .{dev[6]});
        try w.print("        Offset:            {d}\n", .{offset});
        // filename = basename(destination) + suffix rule
        const base = std.fs.path.basename(dest_full);
        var name_buf: [64]u8 = undefined;
        const name = if (setup_type == 1 and dev[4] != 0)
            std.fmt.bufPrint(&name_buf, "{s}.gz", .{base}) catch unreachable
        else if (std.mem.indexOfScalar(u8, base, '.') == null)
            std.fmt.bufPrint(&name_buf, "{s}.bin", .{base}) catch unreachable
        else
            base;
        try w.print("        Dumped file:       {s}\n", .{name});
        const codec_i32: i32 = @bitCast(dev[5]);
        const inflate = setup_type != 1 and dev[4] != 0;
        try copy890(alloc, io, err, sin, &cursor, out_dir, name, offset, dev[2], 1, codec_i32, ext, inflate);
    }

    try w.flush();
}

var log_buf_static: [65536]u8 = undefined;