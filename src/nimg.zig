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