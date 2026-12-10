//! NIMG container (package fstype 15, vendor name "ext3_qc") — a sparse
//! encoded disk image used by NP6800-family packages. Full format and
//! provenance: np6800p/upgrade-re/RESEARCH.md.
//!
//! Layout (all offsets relative to the segment start):
//!   +0x000000  32-byte header: "NIMG", block_len, pos_array_len,
//!              orgi_length, orgi_crc32
//!   +0x000020  pos_array region: fixed 1 MiB; first pos_array_len x u32:
//!                >= 0               stored block (value == block index)
//!                < 0 (0x80000000|i) zero/skip block, not stored
//!   +0x100000  data region: stored blocks verbatim (raw image content, no
//!              compression), block_len bytes each, in block-index order
//!
//! orgi_crc32 = vendor CRC-32 (init 0, no final xor — exactly
//! common.np_crc32) over the stored blocks, i.e. over the contiguous data
//! region. The device-side write_qc() verifies it against the flashed
//! partition the same way.
const std = @import("std");
const common = @import("common.zig");

const Io = std.Io;
const Err = common.Err;
const Fail = common.Fail;

pub const magic = "NIMG";
pub const header_size: u64 = 32;
pub const pos_region_size: u64 = 0xfffe0;
/// Data region start = header + pos region (the device reader freads
/// 0xfffe0 bytes right after the 32-byte header, fixing this offset).
pub const data_offset: u64 = header_size + pos_region_size;
pub const max_pos_entries: u64 = pos_region_size / 4;

pub const Header = struct {
    block_len: u32,
    pos_array_len: u32,
    orgi_length: u32,
    orgi_crc32: u32,
};

/// Read + sanity-check the 32-byte NIMG header at `base`.
pub fn parseHeader(err: *Err, io: Io, file: Io.File, base: u64) anyerror!Header {
    var b: [header_size]u8 = undefined;
    const n = file.readPositionalAll(io, &b, base) catch
        return err.set("NIMG: could not read header", .{});
    if (n != header_size) return err.set("NIMG: short header", .{});
    if (!std.mem.eql(u8, b[0..4], magic)) return err.set("NIMG: bad magic", .{});
    const h = Header{
        .block_len = std.mem.readInt(u32, b[4..8], .little),
        .pos_array_len = std.mem.readInt(u32, b[8..12], .little),
        .orgi_length = std.mem.readInt(u32, b[12..16], .little),
        .orgi_crc32 = std.mem.readInt(u32, b[16..20], .little),
    };
    if (h.block_len == 0 or h.block_len % 8 != 0)
        return err.set("NIMG: bad block_len {d}", .{h.block_len});
    if (h.pos_array_len > max_pos_entries)
        return err.set("NIMG: bad pos_array_len {d}", .{h.pos_array_len});
    return h;
}

/// Parse pos_array and verify orgi_crc32 over the stored-block data region,
/// exactly like the device-side write_qc() verify pass. `size` is the total
/// segment size (package header field); `base` the segment's file offset.
/// Silent on success; returns the header on success.
pub fn verify(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    file: Io.File,
    base: u64,
    size: u64,
) anyerror!Header {
    const h = try parseHeader(err, io, file, base);

    const entries = try alloc.alloc(u32, h.pos_array_len);
    defer alloc.free(entries);
    const en = file.readPositionalAll(io, std.mem.sliceAsBytes(entries), base + header_size) catch
        return err.set("NIMG: could not read pos_array", .{});
    if (en != entries.len * 4) return err.set("NIMG: short pos_array", .{});

    var stored: u64 = 0;
    for (entries) |v| {
        if (v & 0x80000000 == 0) stored += 1;
    }
    const want_data = stored *| @as(u64, h.block_len);
    if (size < data_offset)
        return err.set("NIMG: segment smaller than pos_array region", .{});
    const have_data = size - data_offset; // `size` is segment-relative
    if (have_data != want_data)
        return err.set("NIMG: data region size mismatch: have {d}, want {d}", .{ have_data, want_data });

    // Vendor CRC-32 (init 0, no xorout) over the contiguous data region —
    // stored blocks are laid out back-to-back, so one pass suffices.
    const chunk = try alloc.alloc(u8, 4 << 20);
    defer alloc.free(chunk);
    var crc: u32 = 0;
    var remaining = want_data;
    var pos = base + data_offset;
    while (remaining > 0) {
        const s: usize = @intCast(@min(chunk.len, remaining));
        const got = file.readPositionalAll(io, chunk[0..s], pos) catch
            return err.set("NIMG: could not read data region", .{});
        if (got != s) return err.set("NIMG: short read in data region", .{});
        crc = common.np_crc32(crc, chunk[0..got]);
        remaining -= got;
        pos += got;
    }
    if (crc != h.orgi_crc32)
        return err.set("NIMG orgi_crc32 mismatch: computed {x:0>8}, header {x:0>8}", .{ crc, h.orgi_crc32 });
    return h;
}

/// Write the stash values a package header carries for a NIMG segment
/// (dev+26 = pos_array_len, dev+30 = orgi_crc32) into a 44-byte dev field.
pub fn writeStash(dev: []u8, h: Header) void {
    std.mem.writeInt(u32, dev[26..30], h.pos_array_len, .little);
    std.mem.writeInt(u32, dev[30..34], h.orgi_crc32, .little);
}

/// Read the pos_array entries at `base + header_size`.
fn readPosArray(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    file: Io.File,
    base: u64,
    h: Header,
) ![]u32 {
    const entries = try alloc.alloc(u32, h.pos_array_len);
    const en = file.readPositionalAll(io, std.mem.sliceAsBytes(entries), base + header_size) catch
        return err.set("NIMG: could not read pos_array", .{});
    if (en != entries.len * 4) return err.set("NIMG: short pos_array", .{});
    return entries;
}

fn countStored(entries: []const u32) u64 {
    var stored: u64 = 0;
    for (entries) |v| {
        if (v & 0x80000000 == 0) stored += 1;
    }
    return stored;
}

/// Data-region size check shared by verify/decode. `size` is the container
/// size (segment-relative, as the package header stores it).
fn checkDataSize(err: *Err, stored: u64, block_len: u32, size: u64) !u64 {
    if (size < data_offset)
        return err.set("NIMG: segment smaller than pos_array region", .{});
    const want = stored *| @as(u64, block_len);
    const have = size - data_offset;
    if (have != want)
        return err.set("NIMG: data region size mismatch: have {d}, want {d}", .{ have, want });
    return want;
}

/// Decode: NIMG container at `base` (size `size`) -> raw image file.
/// Streams pos_array_len x block_len bytes: stored blocks verbatim, skipped
/// blocks as zeros. With `do_verify`, chains the vendor CRC-32 over the
/// stored blocks while writing and checks orgi_crc32 at the end (single
/// pass).
pub fn decode(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    in_file: Io.File,
    base: u64,
    size: u64,
    out_file: Io.File,
    do_verify: bool,
) !Header {
    const h = try parseHeader(err, io, in_file, base);
    const entries = try readPosArray(alloc, err, io, in_file, base, h);
    defer alloc.free(entries);
    _ = try checkDataSize(err, countStored(entries), h.block_len, size);

    // block buffer (stack for the vendor's 32 KiB; heap otherwise) and a
    // separate writer buffer — writeAll must not alias the block buffer
    var blk: [32768]u8 = undefined;
    const block: []u8 = if (h.block_len == blk.len)
        &blk
    else
        try alloc.alloc(u8, h.block_len);
    defer if (block.len != blk.len) alloc.free(block);

    var out_fw = out_file.writer(io, &dec_buf_static);
    const ow = &out_fw.interface;
    defer ow.flush() catch {};

    var crc: u32 = 0;
    var dpos = base + data_offset;
    for (entries) |v| {
        if (v & 0x80000000 == 0) {
            const n = in_file.readPositionalAll(io, block, dpos) catch
                return err.set("NIMG: could not read data region", .{});
            if (n != block.len) return err.set("NIMG: short read in data region", .{});
            if (do_verify) crc = common.np_crc32(crc, block);
            try ow.writeAll(block);
            dpos += block.len;
        } else {
            @memset(block, 0);
            try ow.writeAll(block);
        }
    }
    try ow.flush();

    if (do_verify and crc != h.orgi_crc32)
        return err.set("NIMG orgi_crc32 mismatch: computed {x:0>8}, header {x:0>8}", .{ crc, h.orgi_crc32 });
    return h;
}

var dec_buf_static: [65536]u8 = undefined;

/// Encode: raw image file -> NIMG container.
/// Blocks of `block_len`: all-zero -> skip entry (0x80000000|i), else stored
/// verbatim (value == block index, vendor convention). A trailing partial
/// block is zero-padded (the decoded image is always a multiple of
/// block_len). Two passes over the input: pass 1 classifies blocks
/// (bitmap) and chains the CRC over stored blocks; pass 2 writes the pos
/// region, header and data.
pub fn encode(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    sin: Io.File,
    sout: Io.File,
    block_len: u32,
) !void {
    if (block_len == 0 or block_len % 8 != 0)
        return err.set("bad block_len {d}", .{block_len});
    const insize = try sin.length(io);
    const nb = (insize + block_len - 1) / block_len; // ceil; last block zero-padded
    if (nb > max_pos_entries)
        return err.set("image too large: {d} blocks > {d} (1 MiB pos_array limit)", .{ nb, max_pos_entries });

    // pass 1: classify + CRC over stored blocks
    const bit_mask = [_]u8{ 1, 2, 4, 8, 16, 32, 64, 128 };
    const bitmap = try alloc.alloc(u8, (nb + 7) / 8);
    defer alloc.free(bitmap);
    @memset(bitmap, 0);
    const chunk = try alloc.alloc(u8, block_len);
    defer alloc.free(chunk);
    var crc: u32 = 0;
    var stored: u64 = 0;
    {
        var i: u64 = 0;
        var pos: u64 = 0;
        while (i < nb) : (i += 1) {
            const want: usize = @min(block_len, @as(u64, insize) - pos);
            const n = try sin.readPositionalAll(io, chunk[0..want], pos);
            if (n != want) return err.set("Unexpected EOF reading input", .{});
            const rest = block_len - want;
            if (rest != 0) @memset(chunk[want..block_len], 0);
            var nz = false;
            for (chunk) |b| if (b != 0) { nz = true; break; };
            if (nz) {
                bitmap[i / 8] |= bit_mask[i % 8];
                crc = common.np_crc32(crc, chunk);
                stored += 1;
            }
            pos += want;
        }
    }

    const h = Header{
        .block_len = block_len,
        .pos_array_len = @intCast(nb),
        // u32 field: truncated mod 2^32 for decoded sizes > 4 GiB — the
        // vendor does the same (entry 9: 192000 x 32768 = 5.86 GiB decodes
        // to orgi_length 1996488704 == 6291456000 mod 2^32)
        .orgi_length = @truncate(nb * @as(u64, block_len)),
        .orgi_crc32 = crc,
    };

    // pos_array entries: stored -> index, skip -> 0x80000000|index
    const entries = try alloc.alloc(u32, nb);
    defer alloc.free(entries);
    for (entries, 0..) |*e, i| {
        const is_stored = (bitmap[i / 8] & bit_mask[i % 8]) != 0;
        e.* = if (is_stored) @intCast(i) else 0x80000000 | @as(u32, @intCast(i));
    }
    if (nb != 0) try sout.writePositionalAll(io, std.mem.sliceAsBytes(entries), header_size);

    // header
    var hdr: [header_size]u8 = undefined;
    @memcpy(hdr[0..4], magic);
    std.mem.writeInt(u32, hdr[4..8], h.block_len, .little);
    std.mem.writeInt(u32, hdr[8..12], h.pos_array_len, .little);
    std.mem.writeInt(u32, hdr[12..16], h.orgi_length, .little);
    std.mem.writeInt(u32, hdr[16..20], h.orgi_crc32, .little);
    @memset(hdr[20..header_size], 0);
    try sout.writePositionalAll(io, &hdr, 0);

    // The pos region is a fixed 1 MiB in the format (the device reader
    // freads 0xfffe0 bytes right after the header): make sure the file
    // spans it even when no block is stored (all-zero image).
    if (stored == 0) try sout.setLength(io, data_offset);

    // pass 2: data region — stored blocks verbatim, in order
    var dpos: u64 = data_offset;
    {
        var i: u64 = 0;
        var pos: u64 = 0;
        while (i < nb) : (i += 1) {
            const is_stored = (bitmap[i / 8] & bit_mask[i % 8]) != 0;
            const want: usize = @min(block_len, @as(u64, insize) - pos);
            if (is_stored) {
                if (want != block_len) @memset(chunk[want..block_len], 0);
                if (want != 0) {
                    const n = try sin.readPositionalAll(io, chunk[0..want], pos);
                    if (n != want) return err.set("Unexpected EOF reading input", .{});
                }
                try sout.writePositionalAll(io, chunk[0..block_len], dpos);
                dpos += block_len;
            }
            pos += want;
        }
    }
}

/// Header + summary info for `--info` style dumping.
pub const Info = struct {
    h: Header,
    stored: u64,
    skipped: u64,
    data_bytes: u64,
    file_size: u64,
};

pub fn info(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    file: Io.File,
    size: u64,
) !Info {
    const h = try parseHeader(err, io, file, 0);
    const entries = try readPosArray(alloc, err, io, file, 0, h);
    defer alloc.free(entries);
    const stored = countStored(entries);
    const have = if (size >= data_offset) size - data_offset else 0;
    return .{
        .h = h,
        .stored = stored,
        .skipped = @as(u64, h.pos_array_len) - stored,
        .data_bytes = have,
        .file_size = size,
    };
}