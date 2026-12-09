//! conv — stdin→stdout 2-bit-swap codec filter (CLI port of conv.c).
//! Block semantics match the C original: 2048-byte blocks, short tail
//! zero-padded for the codec, only the real bytes written out.
const std = @import("std");
const common = @import("common.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var buf: [2048]u8 = undefined;
    while (true) {
        // C++: while ((s = read(STDIN, buf, 2048)) > 0) — one read per block
        const n = std.Io.File.stdin().readStreaming(io, &.{&buf}) catch break;
        if (n <= 0) break;
        if (n < buf.len) @memset(buf[n..], 0);
        common.codec_swap(&buf);
        // C++ ignores write() errors; keep going
        std.Io.File.stdout().writeStreamingAll(io, buf[0..n]) catch {};
    }
    return 0;
}