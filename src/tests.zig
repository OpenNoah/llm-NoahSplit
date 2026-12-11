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

test "nimg: encode/decode roundtrip (stored + zero blocks)" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var err: common.Err = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blk: u32 = 512; // small for the test; the vendor uses 32768
    // raw image: block0 data, block1 all zeros, block2 data
    const raw = try alloc.alloc(u8, 3 * blk);
    defer alloc.free(raw);
    @memset(raw, 0);
    for (raw[0..blk], 0..) |*b, i| b.* = @intCast(i & 0xff);
    for (raw[2 * blk .. 3 * blk], 0..) |*b, i| b.* = @intCast(0xff - (i & 0xff));

    var rawf = try tmp.dir.createFile(io, "t.raw", .{ .read = true });
    defer rawf.close(io);
    try rawf.writePositionalAll(io, raw, 0);

    var nf = try tmp.dir.createFile(io, "t.nimg", .{ .read = true });
    defer nf.close(io);
    try nimg.encode(alloc, &err, io, rawf, nf, blk);

    // header fields
    var hb: [32]u8 = undefined;
    _ = try nf.readPositionalAll(io, &hb, 0);
    try std.testing.expectEqualStrings(nimg.magic, hb[0..4]);
    try std.testing.expectEqual(blk, std.mem.readInt(u32, hb[4..8], .little));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, hb[8..12], .little));
    try std.testing.expectEqual(@as(u32, 3 * blk), std.mem.readInt(u32, hb[12..16], .little));
    // CRC chains over the STORED blocks only, in order (block1 skipped)
    const exp_crc = common.np_crc32(common.np_crc32(0, raw[0..blk]), raw[2 * blk .. 3 * blk]);
    try std.testing.expectEqual(exp_crc, std.mem.readInt(u32, hb[16..20], .little));

    // decode back: exact roundtrip, verification on
    var df = try tmp.dir.createFile(io, "t.out", .{ .read = true });
    defer df.close(io);
    const h = try nimg.decode(alloc, &err, io, nf, 0, try nf.length(io), df, true);
    try std.testing.expectEqual(blk, h.block_len);
    try std.testing.expectEqual(exp_crc, h.orgi_crc32);
    const got = try alloc.alloc(u8, 3 * blk);
    defer alloc.free(got);
    _ = try df.readPositionalAll(io, got, 0);
    try std.testing.expectEqualSlices(u8, raw, got);
    try std.testing.expectEqual(@as(u64, 3 * blk), try df.length(io));

    // corrupt a stored block -> decode with verify must fail
    try nf.writePositionalAll(io, "X", nimg.data_offset + 10);
    try std.testing.expectError(error.Fail, nimg.decode(alloc, &err, io, nf, 0, try nf.length(io), df, true));
}

test "nimg: encode pads a trailing partial block" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var err: common.Err = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blk: u32 = 512;
    // 2 full blocks + 100 nonzero bytes -> 3 blocks, last zero-padded
    const raw = try alloc.alloc(u8, 2 * blk + 100);
    defer alloc.free(raw);
    @memset(raw, 0x5a);

    var rawf = try tmp.dir.createFile(io, "t.raw", .{ .read = true });
    defer rawf.close(io);
    try rawf.writePositionalAll(io, raw, 0);

    var nf = try tmp.dir.createFile(io, "t.nimg", .{ .read = true });
    defer nf.close(io);
    try nimg.encode(alloc, &err, io, rawf, nf, blk);

    var df = try tmp.dir.createFile(io, "t.out", .{ .read = true });
    defer df.close(io);
    _ = try nimg.decode(alloc, &err, io, nf, 0, try nf.length(io), df, true);
    try std.testing.expectEqual(@as(u64, 3 * blk), try df.length(io));
    const got = try alloc.alloc(u8, 3 * blk);
    defer alloc.free(got);
    _ = try df.readPositionalAll(io, got, 0);
    try std.testing.expectEqualSlices(u8, raw, got[0 .. 2 * blk + 100]);
    for (got[2 * blk + 100 ..]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "nimg: all-zero image (no stored blocks) roundtrips" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var err: common.Err = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blk: u32 = 512;
    // the container file must still span the fixed 1 MiB pos region
    var rawf = try tmp.dir.createFile(io, "t.raw", .{ .read = true });
    defer rawf.close(io);
    try rawf.setLength(io, 2 * blk); // sparse zeros

    var nf = try tmp.dir.createFile(io, "t.nimg", .{ .read = true });
    defer nf.close(io);
    try nimg.encode(alloc, &err, io, rawf, nf, blk);
    try std.testing.expectEqual(nimg.data_offset, try nf.length(io));

    var df = try tmp.dir.createFile(io, "t.out", .{ .read = true });
    defer df.close(io);
    const h = try nimg.decode(alloc, &err, io, nf, 0, try nf.length(io), df, true);
    try std.testing.expectEqual(@as(u32, 2), h.pos_array_len);
    try std.testing.expectEqual(@as(u32, 0), h.orgi_crc32); // nothing stored
    try std.testing.expectEqual(@as(u64, 2 * blk), try df.length(io));
    const got = try alloc.alloc(u8, 2 * blk);
    defer alloc.free(got);
    _ = try df.readPositionalAll(io, got, 0);
    for (got) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "nimg: encode block_len validation + empty input" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var err: common.Err = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(io, "t", .{ .read = true });
    defer f.close(io);
    try std.testing.expectError(error.Fail, nimg.encode(alloc, &err, io, f, f, 0));
    try std.testing.expectError(error.Fail, nimg.encode(alloc, &err, io, f, f, 12)); // not % 8
    // empty input encodes fine: 0 blocks, container spans the pos region
    try nimg.encode(alloc, &err, io, f, f, 32768);
    try std.testing.expectEqual(nimg.data_offset, try f.length(io));
}

test "create: contiguous layout + ubifs LEB-aware CRC (np1501 style)" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var err: common.Err = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // create() works on paths relative to the cwd; the tmpDir lives at
    // <cwd>/.zig-cache/tmp/<sub_path>
    var dirbuf: [64]u8 = undefined;
    const reldir = std.fmt.bufPrint(&dirbuf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]}) catch unreachable;

    const leb: usize = 504 * 1024; // tag np1501 -> 504 KiB LEB

    // segment 1: fstype nor, 1000 bytes — NOT a multiple of 512, so the C++
    // copy(..., 512) would pad it; the vendor layout stays contiguous
    const segA = try alloc.alloc(u8, 1000);
    defer alloc.free(segA);
    @memset(segA, 0x5a);

    // segment 2: fstype ubifs in ubirefimg form: [u32 skips][LEB] x2 —
    // first LEB data (0x41), second LEB unmapped (all 0xff -> CRC-excluded)
    const segB = try alloc.alloc(u8, 2 * (4 + leb));
    defer alloc.free(segB);
    std.mem.writeInt(u32, segB[0..4], 0, .little);
    @memset(segB[4 .. 4 + leb], 0x41);
    std.mem.writeInt(u32, segB[4 + leb ..][0..4], 0, .little);
    @memset(segB[8 + leb ..], 0xff);

    var fa = try tmp.dir.createFile(io, "segA.bin", .{ .read = true });
    defer fa.close(io);
    try fa.writePositionalAll(io, segA, 0);
    var fb = try tmp.dir.createFile(io, "segB.bin", .{ .read = true });
    defer fb.close(io);
    try fb.writePositionalAll(io, segB, 0);

    const cfg =
        "[header]\n" ++
        "tag=np1501\n" ++
        "ver=0x00000001\n" ++
        "[pkg]\n" ++
        "idx=1\n" ++
        "include=1\n" ++
        "file=segA.bin\n" ++
        "ver=0x00000001\n" ++
        "dev=0\n" ++
        "fstype=nor\n" ++
        "[pkg]\n" ++
        "idx=2\n" ++
        "include=1\n" ++
        "file=segB.bin\n" ++
        "ver=0x00000001\n" ++
        "dev=/dev/ubi0_0\n" ++
        "fstype=ubifs\n";
    var fc = try tmp.dir.createFile(io, "pkg.cfg", .{ .read = true });
    defer fc.close(io);
    try fc.writePositionalAll(io, cfg, 0);

    var cfgbuf: [128]u8 = undefined;
    const cfg_rel = std.fmt.bufPrint(&cfgbuf, "{s}/pkg.cfg", .{reldir}) catch unreachable;
    var outbuf: [128]u8 = undefined;
    const out_rel = std.fmt.bufPrint(&outbuf, "{s}/out.bin", .{reldir}) catch unreachable;

    try np1000.create(alloc, io, &err, cfg_rel, out_rel);

    const of = try tmp.dir.openFile(io, "out.bin", .{});
    defer of.close(io);
    // exact size: header + segments back-to-back, NO 512-alignment padding
    try std.testing.expectEqual(@as(u64, 2048 + 1000 + 2 * (4 + leb)), try of.length(io));

    var hb: [2048]u8 = undefined;
    _ = try of.readPositionalAll(io, &hb, 0);
    common.codec_swap(&hb); // create() rewrites the header encrypted

    const e1 = hb[64..128];
    const e2 = hb[128..192];
    const u32v = struct {
        fn get(b: []const u8, o: usize) u32 {
            return std.mem.readInt(u32, b[o..][0..4], .little);
        }
    }.get;

    // entry 1 (nor @ slot 1): size, offset 2048, fstype 7, plain CRC
    try std.testing.expectEqual(@as(u32, 1000), u32v(e1, 0));
    try std.testing.expectEqual(@as(u32, 2048), u32v(e1, 4));
    try std.testing.expectEqual(@as(u32, 7), u32v(e1, 12));
    try std.testing.expectEqual(common.np_crc32(0, segA), u32v(e1, 16));

    // entry 2 (ubifs @ slot 2): CONTIGUOUS offset (2048+1000, not 512-padded
    // 3584), fstype 8, LEB-aware CRC over the data LEB only
    const bsize: u32 = @intCast(2 * (4 + leb));
    try std.testing.expectEqual(bsize, u32v(e2, 0));
    try std.testing.expectEqual(@as(u32, 3048), u32v(e2, 4));
    try std.testing.expectEqual(@as(u32, 8), u32v(e2, 12));
    try std.testing.expectEqual(common.np_crc32(0, segB[4 .. 4 + leb]), u32v(e2, 16));
}