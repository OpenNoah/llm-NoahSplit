//! Unit tests for the shared primitives (run: `zig build test`).
const std = @import("std");
const common = @import("common.zig");
const np1000 = @import("np1000.zig");
const nimg = @import("nimg.zig");

test "crc32 known vector" {
    // Standard CRC-32 (IEEE) check value
    try std.testing.expectEqual(@as(u32, 0xCBF43926), common.crc32(0, "123456789"));
    try std.testing.expectEqual(@as(u32, 0), common.crc32(0, ""));
}

test "np_crc32 chaining matches C++ semantics" {
    // np_crc32(0, x) == crc32(0, x) ^ ... — verify against the C++ formula
    // directly: 0xffffffff ^ crc32(0 ^ 0xffffffff, x)
    const data = "hello noah";
    const expect = 0xffffffff ^ common.crc32(0 ^ 0xffffffff, data);
    try std.testing.expectEqual(expect, common.np_crc32(0, data));
}

test "codec_swap is an involution" {
    var buf = [_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef };
    const orig = buf;
    common.codec_swap(&buf);
    common.codec_swap(&buf);
    try std.testing.expectEqualSlices(u8, &orig, &buf);
}

test "codec_swap matches C++ 2-bit swap" {
    // LE u64 = 1 (bit0 set): ((v & 0x5555..) << 1) moves bit0 -> bit1
    var buf = std.mem.zeroes([8]u8);
    buf[0] = 0x01;
    common.codec_swap(&buf);
    try std.testing.expectEqual(@as(u8, 0x02), buf[0]);
    // 0xff: ((0xff & 0xaa) >> 1) | ((0xff & 0x55) << 1) = 0x55 | 0xaa = 0xff
    buf[0] = 0xff;
    common.codec_swap(&buf);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
    // 0x02 (bit1) -> bit0: adjacent bits swap places
    buf[0] = 0x02;
    common.codec_swap(&buf);
    try std.testing.expectEqual(@as(u8, 0x01), buf[0]);
}

test "codec_xor pattern cycling" {
    var err: common.Err = .{};
    const pat = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    var buf = std.mem.zeroes([16]u8);
    try common.codec_xor(&err, &buf, &pat);
    try std.testing.expectEqual(@as(u8, 0x11), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x88), buf[7]);
    try std.testing.expectEqual(@as(u8, 0x11), buf[8]); // restarts each call, cycles within
    try std.testing.expectEqual(@as(u8, 0x88), buf[15]);
    // non-multiple-of-8 input errors like the C++ throw
    var bad = std.mem.zeroes([9]u8);
    try std.testing.expectError(error.Fail, common.codec_xor(&err, &bad, &pat));
}

test "fstype name/parse roundtrip incl. nimg" {
    try std.testing.expectEqualStrings("nimg", np1000.fstypeName(15));
    try std.testing.expectEqual(@as(u32, 15), try np1000.fstypeParse("nimg"));
    try std.testing.expectEqual(@as(u32, 15), try np1000.fstypeParse("unknown15"));
    try std.testing.expectEqualStrings("nimg", np1000.fstypeDisplay(15));
    try std.testing.expectEqualStrings("nor", np1000.fstypeDisplay(7));
    try std.testing.expectEqualStrings("unknown9", np1000.fstypeDisplay(9));
}

test "strtoul base-0 semantics" {
    try std.testing.expectEqual(@as(u32, 0x10), common.strtoul_u32("0x10"));
    try std.testing.expectEqual(@as(u32, 8), common.strtoul_u32("010"));
    try std.testing.expectEqual(@as(u32, 10), common.strtoul_u32("10"));
    try std.testing.expectEqual(@as(u32, 255), common.strtoul_u32("0xffjunk"));
    try std.testing.expectEqual(@as(u32, 0), common.strtoul_u32("junk"));
}

test "tag ubifs leb sizes" {
    try std.testing.expectEqual(@as(u64, 252 * 1024), np1000.tagUbifsLebSize("np1500"));
    try std.testing.expectEqual(@as(u64, 504 * 1024), np1000.tagUbifsLebSize("np1501"));
    try std.testing.expectEqual(@as(u64, 252 * 1024), np1000.tagUbifsLebSize("np6800")); // default
}

test "nimg: vendor CRC vector (init 0, no xorout)" {
    // Same table as zlib CRC-32 but different init/final: distinct from
    // zlib.crc32("123456789") == 0xCBF43926. Verified empirically against
    // seg06 orgi_crc32 of upgrade-1.0.9.bin (see upgrade-re/RESEARCH.md).
    try std.testing.expectEqual(@as(u32, 0x2dfd2d88), common.np_crc32(0, "123456789"));
}

test "nimg: parse + verify synthetic image" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const block_len: u32 = 32768;
    const pa_len: u32 = 4;
    // blocks: 0 stored, 1 skip, 2 stored, 3 skip
    const blockA = try alloc.alloc(u8, block_len);
    defer alloc.free(blockA);
    const blockB = try alloc.alloc(u8, block_len);
    defer alloc.free(blockB);
    @memset(blockA, 0x41);
    @memset(blockB, 0x42);

    // Place the NIMG at a non-zero base inside a larger file (extraction
    // verifies segments at their package offset — base != 0 in practice).
    const base: u64 = 4096;
    var f = try tmp.dir.createFile(io, "t.img", .{ .read = true });
    defer f.close(io);

    var hdr = std.mem.zeroes([32]u8);
    @memcpy(hdr[0..4], nimg.magic);
    std.mem.writeInt(u32, hdr[4..8], block_len, .little);
    std.mem.writeInt(u32, hdr[8..12], pa_len, .little);
    std.mem.writeInt(u32, hdr[12..16], pa_len * block_len, .little);
    const crc = common.np_crc32(common.np_crc32(0, blockA), blockB);
    std.mem.writeInt(u32, hdr[16..20], crc, .little);
    try f.writePositionalAll(io, &hdr, base);

    var pa: [16]u8 = undefined;
    std.mem.writeInt(u32, pa[0..4], 0, .little);
    std.mem.writeInt(u32, pa[4..8], 0x80000001, .little);
    std.mem.writeInt(u32, pa[8..12], 2, .little);
    std.mem.writeInt(u32, pa[12..16], 0x80000003, .little);
    try f.writePositionalAll(io, &pa, base + nimg.header_size);

    try f.writePositionalAll(io, blockA, base + nimg.data_offset);
    try f.writePositionalAll(io, blockB, base + nimg.data_offset + block_len);

    const seg_size = nimg.data_offset + 2 * @as(u64, block_len);
    var err: common.Err = .{};
    const h = try nimg.verify(alloc, &err, io, f, base, seg_size);
    try std.testing.expectEqual(block_len, h.block_len);
    try std.testing.expectEqual(pa_len, h.pos_array_len);
    try std.testing.expectEqual(crc, h.orgi_crc32);

    // corrupt one stored byte -> orgi_crc32 mismatch
    try f.writePositionalAll(io, "X", base + nimg.data_offset + 100);
    try std.testing.expectError(error.Fail, nimg.verify(alloc, &err, io, f, base, seg_size));
}