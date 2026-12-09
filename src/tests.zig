//! Unit tests for the shared primitives (run: `zig build test`).
const std = @import("std");
const common = @import("common.zig");
const np1000 = @import("np1000.zig");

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