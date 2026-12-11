//! ubifs.zig — read-only UBIFS access for Noah firmware packages.
//!
//! NP1501-family packages store their filesystem volumes as **ubirefimg**
//! containers: repeated `[u32 logical LEB index][LEB data]` chunks holding
//! only the mapped (written) LEBs of the volume; unmapped LEBs are simply
//! absent (erased = 0xFF on flash). Reference: OpenNoah/mtd-utils
//! `unubirefimg.c`. The on-flash format is UBIFS: node structures and
//! constants from the Linux kernel's `fs/ubifs/ubifs-media.h`; the LZO1X
//! decompressor is a port of the kernel's `lib/lzo/lzo1x_decompress_safe.c`
//! (the exact decoder UBIFS uses via the crypto API), GPL-2.0,
//! (C) Markus F.X.J. Oberhumer, kernel changes by Nitin Gupta / Richard
//! Purdie. ZLIB volumes use raw DEFLATE (no zlib wrapper).
//!
//! Layout constants (offsets within a node; `ch` = 24-byte common header:
//! magic, crc, sqnum:u64, len, node_type, group_type). Field offsets below
//! are relative to `node.data` = the node bytes AFTER the ch:
//!   SB (6):   key_hash@2 key_fmt@3 flags@4 min_io_size@8 leb_size@12
//!             leb_cnt@16 max_leb_cnt@20 max_bud_bytes@24:u64 fmt_version@56
//!             default_compr@60:u16 hash_algo@232:u16 uuid@84[16]  (abs: 26/27/28/32/36/40/44/48/80/84/256/108)
//!   MST (7):  highest_inum@0:u64 cmt_no@8:u64 flags@16 log_lnum@20
//!             root_lnum@24 root_offs@28 root_len@32 index_size@48:u64
//!             total_used@72:u64 leb_cnt@140
//!   INO (0):  key@0[16] creat_sqnum@16:u64 size@24:u64 atime_sec@32:u64
//!             ctime_sec@40:u64 mtime_sec@48:u64 atime_nsec@56 ctime_nsec@60
//!             mtime_nsec@64 nlink@68 uid@72 gid@76 mode@80 flags@84
//!             data_len@88 xattr_cnt@92 xattr_size@96 xattr_names@104
//!             compr_type@108:u16 inline data@136 (symlink target / dev desc)
//!   DENT(2):  key@0[16] inum@16:u64 pad@24 type@25 nlen@26:u16 cookie@28
//!             name@32 (node stores name + trailing NUL)
//!   DATA(1):  key@0[16] size@16:u32 (UNCOMPRESSED) compr_type@20:u16
//!             compr_size@22:u16 payload@24
//!   IDX (9):  child_cnt@0:u16 level@2:u16 branches@4:
//!             {lnum:u32 offs:u32 len:u32 key[8+hash_len]}
//!   key (8B used of 16): inum:u32@0, (type<<29)|value:u32@4
//!
//! Node CRC = JAMCRC (reflected CRC-32 table, init 0xFFFFFFFF, NO final
//! xor) over node[8..len] — matches ubidump.py's crc32() and the kernel.
//!
//! Compression types (kernel enum): 0=none, 1=lzo (raw LZO1X stream, output
//! size from the data node's `size` field), 2=zlib (raw DEFLATE), 3=zstd
//! (not supported — reported).

const std = @import("std");
const common = @import("common.zig");
const linux = std.os.linux;

const Io = std.Io;
const Err = common.Err;
const Fail = common.Fail;
const flate = std.compress.flate;

/// flate window buffer for decompressData (single-threaded tools)
var flate_buf: [flate.max_window_len]u8 = undefined;

pub const node_magic: u32 = 0x06101831;
pub const ch_size: usize = 24;
pub const max_node_len: usize = 24 + 4096 + 256; // ubidump's bound
pub const block_size: usize = 4096; // UBIFS_BLOCK_SIZE
pub const root_ino: u32 = 1; // UBIFS_ROOT_INO

// inode modes (mode >> 12)
pub const itype_fifo: u32 = 1;
pub const itype_chr: u32 = 2;
pub const itype_dir: u32 = 4;
pub const itype_blk: u32 = 6;
pub const itype_reg: u32 = 8;
pub const itype_lnk: u32 = 10;
pub const itype_sock: u32 = 12;

// dentry types
pub const ftype_dir: u8 = 1;

// compression types
pub const compr_none: u16 = 0;
pub const compr_lzo: u16 = 1;
pub const compr_zlib: u16 = 2;
pub const compr_zstd: u16 = 3;

// node types (ch.node_type)
pub const nt_ino: u8 = 0;
pub const nt_data: u8 = 1;
pub const nt_dent: u8 = 2;
pub const nt_xent: u8 = 3;
pub const nt_trun: u8 = 4;
pub const nt_pad: u8 = 5;
pub const nt_sb: u8 = 6;
pub const nt_mst: u8 = 7;
pub const nt_ref: u8 = 8;
pub const nt_idx: u8 = 9;
pub const nt_cs: u8 = 10;
pub const nt_orph: u8 = 11;

const AT_FDCWD: linux.fd_t = -100;
const S_IFIFO: linux.mode_t = 0x1000;
const S_IFCHR: linux.mode_t = 0x2000;
const S_IFDIR: linux.mode_t = 0x4000;
const S_IFBLK: linux.mode_t = 0x6000;
const S_IFREG: linux.mode_t = 0x8000;
const S_IFLNK: linux.mode_t = 0xA000;
// ---------------------------------------------------------------------------
// CRC — JAMCRC over node[8..len]
// ---------------------------------------------------------------------------

pub fn jamCrc32(data: []const u8) u32 {
    var c: u32 = 0xffffffff;
    for (data) |b| c = common.crc32_tab[(c ^ b) & 0xff] ^ (c >> 8);
    return c;
}

// ---------------------------------------------------------------------------
// LZO1X decompressor — port of Linux lib/lzo/lzo1x_decompress_safe.c
// ---------------------------------------------------------------------------

pub const LzoError = error{
    InputOverrun,
    OutputOverrun,
    LookbehindOverrun,
    InvalidData,
    NotConsumed,
};

const max_255_count: usize = std.math.maxInt(usize) / 255 - 2;

fn lzoCopyLits(ip: *usize, op: *usize, in: []const u8, out: []u8, t: usize) LzoError!void {
    // match_next tail: NEED_IP(t+3) then NEED_OP(t) (C order)
    if (in.len - ip.* < t + 3) return error.InputOverrun;
    if (out.len - op.* < t) return error.OutputOverrun;
    @memcpy(out[op.*..][0..t], in[ip.*..][0..t]);
    ip.* += t;
    op.* += t;
}

fn lzoCopyLitRun(ip: *usize, op: *usize, in: []const u8, out: []u8, t: usize) LzoError!void {
    // copy_literal_run: NEED_OP(t) then NEED_IP(t+3) (C order)
    if (out.len - op.* < t) return error.OutputOverrun;
    if (in.len - ip.* < t + 3) return error.InputOverrun;
    @memcpy(out[op.*..][0..t], in[ip.*..][0..t]);
    ip.* += t;
    op.* += t;
}

fn lzoMatchCopy(op: *usize, m_pos: i64, t: usize, out: []u8) LzoError!void {
    if (out.len - op.* < t) return error.OutputOverrun;
    const src: usize = @intCast(m_pos); // callers check m_pos >= 0
    if (@as(i64, @intCast(op.*)) - m_pos < 8) {
        // close match: byte-wise (handles overlap)
        var k: usize = 0;
        while (k < t) : (k += 1) out[op.* + k] = out[src + k];
    } else {
        // distance >= 8: chunks of 8, memmove is overlap-safe
        var k: usize = 0;
        while (k < t) : (k += 8) {
            const n = @min(@as(usize, 8), t - k);
            @memmove(out[op.* + k ..][0..n], out[src + k ..][0..n]);
        }
    }
    op.* += t;
}

/// Decompress a raw LZO1X stream into `out` (out.len = expected output size,
/// which UBIFS stores in the data node's `size` field).
pub fn lzo1xDecompress(in: []const u8, out: []u8) LzoError!usize {
    if (in.len < 3) return error.InputOverrun;
    var ip: usize = 0;
    var op: usize = 0;
    var t: usize = 0;
    var next: usize = 0;
    var state: usize = 0;
    var m_pos: i64 = 0;
    var bitstream_version: u8 = 0;

    if (in.len >= 5 and in[0] == 17) {
        bitstream_version = in[1];
        ip = 2;
    }

    // initial M1 header
    if (in[ip] > 17) {
        t = in[ip] - 17;
        ip += 1;
        if (t < 4) {
            next = t;
            state = next;
            try lzoCopyLits(&ip, &op, in, out, next);
        } else {
            try lzoCopyLitRun(&ip, &op, in, out, t);
            state = 4;
        }
    }

    while (true) {
        if (ip >= in.len) return error.InputOverrun; // t = *ip++
        t = in[ip];
        ip += 1;
        if (t < 16) {
            if (state == 0) {
                if (t == 0) {
                    // M1-0: long literal run via 0x00 run-count
                    const ip_last = ip;
                    while (ip < in.len and in[ip] == 0) ip += 1;
                    if (ip >= in.len) return error.InputOverrun;
                    const offset = ip - ip_last;
                    if (offset > max_255_count) return error.InvalidData;
                    t += offset * 255 + 15 + in[ip];
                    ip += 1;
                }
                t += 3;
                try lzoCopyLitRun(&ip, &op, in, out, t);
                state = 4;
                continue;
            } else if (state != 4) {
                // M1: short match
                next = t & 3;
                if (ip >= in.len) return error.InputOverrun;
                m_pos = @as(i64, @intCast(op)) - 1 -
                    @as(i64, @intCast(t >> 2)) - @as(i64, in[ip]) * 4;
                ip += 1;
                if (m_pos < 0) return error.LookbehindOverrun;
                if (out.len - op < 2) return error.OutputOverrun;
                const mp: usize = @intCast(m_pos);
                out[op] = out[mp];
                out[op + 1] = out[mp + 1];
                op += 2;
                state = next;
                try lzoCopyLits(&ip, &op, in, out, next);
                continue;
            } else {
                // M2: long match, fixed length 3
                next = t & 3;
                if (ip >= in.len) return error.InputOverrun;
                m_pos = @as(i64, @intCast(op)) - (1 + 0x800) -
                    @as(i64, @intCast(t >> 2)) - @as(i64, in[ip]) * 4;
                ip += 1;
                t = 3;
                if (m_pos < 0) return error.LookbehindOverrun;
                try lzoMatchCopy(&op, m_pos, t, out);
                state = next;
                try lzoCopyLits(&ip, &op, in, out, next);
                continue;
            }
        } else if (t >= 64) {
            // M3: length 3..8
            next = t & 3;
            if (ip >= in.len) return error.InputOverrun;
            m_pos = @as(i64, @intCast(op)) - 1 -
                @as(i64, @intCast((t >> 2) & 7)) - @as(i64, in[ip]) * 8;
            ip += 1;
            t = (t >> 5) + 1;
            if (m_pos < 0) return error.LookbehindOverrun;
            try lzoMatchCopy(&op, m_pos, t, out);
            state = next;
            try lzoCopyLits(&ip, &op, in, out, next);
            continue;
        } else if (t >= 32) {
            // M4: length 2..34 (+ M4-0 extension)
            t = (t & 31) + 2;
            if (t == 2) {
                const ip_last = ip;
                while (ip < in.len and in[ip] == 0) ip += 1;
                if (ip >= in.len) return error.InputOverrun;
                const offset = ip - ip_last;
                if (offset > max_255_count) return error.InvalidData;
                t += offset * 255 + 31 + in[ip];
                ip += 1;
            }
            if (in.len - ip < 2) return error.InputOverrun;
            next = std.mem.readInt(u16, in[ip..][0..2], .little);
            ip += 2;
            m_pos = @as(i64, @intCast(op)) - 1 - @as(i64, @intCast(next >> 2));
            next &= 3;
            if (m_pos < 0) return error.LookbehindOverrun;
            try lzoMatchCopy(&op, m_pos, t, out);
            state = next;
            try lzoCopyLits(&ip, &op, in, out, next);
            continue;
        } else {
            // 16..31: A4/A5 (+ kernel bitstream RLE extension)
            if (in.len - ip < 2) return error.InputOverrun;
            next = std.mem.readInt(u16, in[ip..][0..2], .little);
            if ((next & 0xfffc) == 0xfffc and (t & 0xf8) == 0x18 and
                bitstream_version != 0)
            {
                if (in.len - ip < 3) return error.InputOverrun;
                t &= 7;
                t |= @as(usize, in[ip + 2]) << 3;
                t += 4; // MIN_ZERO_RUN_LENGTH
                if (out.len - op < t) return error.OutputOverrun;
                @memset(out[op..][0..t], 0);
                op += t;
                next &= 3;
                ip += 3;
                state = next;
                try lzoCopyLits(&ip, &op, in, out, next);
                continue;
            }
            m_pos = @as(i64, @intCast(op));
            m_pos -= @as(i64, @intCast((t & 8) << 11));
            t = (t & 7) + 2;
            if (t == 2) {
                // A5-0 extension
                const ip_last = ip;
                while (ip < in.len and in[ip] == 0) ip += 1;
                if (ip >= in.len) return error.InputOverrun;
                const offset = ip - ip_last;
                if (offset > max_255_count) return error.InvalidData;
                t += offset * 255 + 7 + in[ip];
                ip += 1;
                if (in.len - ip < 2) return error.InputOverrun;
                next = std.mem.readInt(u16, in[ip..][0..2], .little);
            }
            ip += 2;
            m_pos -= @as(i64, @intCast(next >> 2));
            next &= 3;
            if (m_pos == @as(i64, @intCast(op))) break; // eof marker
            m_pos -= 0x4000;
            if (m_pos < 0) return error.LookbehindOverrun;
            try lzoMatchCopy(&op, m_pos, t, out);
            state = next;
            try lzoCopyLits(&ip, &op, in, out, next);
            continue;
        }
    }

    // eof_found
    return if (t != 3) error.InvalidData
    else if (ip == in.len) op
    else if (ip < in.len) error.NotConsumed
    else error.InputOverrun;
}

// ---------------------------------------------------------------------------
// decompression dispatch (data node payloads)
// ---------------------------------------------------------------------------

/// Decompress `data` (node payload) into `out` (out.len >= out_len); writes
/// exactly `out_len` bytes. `what` = context for error messages.
pub fn decompressData(err: *Err, what: []const u8, data: []const u8, out_len: u32, compr: u16, out: []u8) Fail!void {
    if (out.len < out_len) return err.set("{s}: output buffer too small", .{what});
    switch (compr) {
        compr_none => {
            if (data.len < out_len) return err.set("{s}: short none-compr data", .{what});
            @memcpy(out[0..out_len], data[0..out_len]);
        },
        compr_lzo => {
            const n = lzo1xDecompress(data, out[0..out_len]) catch |e| {
                return err.set("{s}: LZO decompress failed: {s}", .{ what, @errorName(e) });
            };
            if (n != out_len) return err.set("{s}: LZO size mismatch: {d} != {d}", .{ what, n, out_len });
        },
        compr_zlib => {
            // raw DEFLATE (ubidump: zlib.decompress(data, -MAX_WBITS));
            // std's flate needs a real window buffer (static, like the
            // other tools' scratch buffers — single-threaded extraction)
            var r = Io.Reader.fixed(data);
            var d = flate.Decompress.init(&r, .raw, &flate_buf);
            d.reader.readSliceAll(out[0..out_len]) catch
                return err.set("{s}: DEFLATE decompress failed", .{what});
        },
        compr_zstd => return err.set("{s}: ZSTD-compressed data not supported", .{what}),
        else => return err.set("{s}: unknown compression type {d}", .{ what, compr }),
    }
}

// ---------------------------------------------------------------------------
// node header + superblock + container
// ---------------------------------------------------------------------------

pub const Ch = struct {
    crc: u32,
    sqnum: u64,
    len: u32,
    node_type: u8,
    group_type: u8,
};

pub fn parseCh(b: []const u8) !Ch {
    if (b.len < ch_size) return error.ShortNode;
    if (std.mem.readInt(u32, b[0..4], .little) != node_magic) return error.BadMagic;
    const len = std.mem.readInt(u32, b[16..20], .little);
    if (len < ch_size or len > max_node_len) return error.BadNodeLen;
    return .{
        .crc = std.mem.readInt(u32, b[4..8], .little),
        .sqnum = std.mem.readInt(u64, b[8..16], .little),
        .len = len,
        .node_type = b[20],
        .group_type = b[21],
    };
}

pub fn u32At(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
pub fn u16At(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
pub fn u64At(b: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, b[o..][0..8], .little);
}

pub const SbInfo = struct {
    key_hash: u8,
    key_fmt: u8,
    flags: u32,
    min_io_size: u32,
    leb_size: u32,
    leb_cnt: u32,
    max_leb_cnt: u32,
    fmt_version: u32,
    default_compr: u16,
    uuid: [16]u8,
};

pub const SbParsed = struct { sb: SbInfo, hash_len: usize };

/// Parse a superblock node (4096 bytes, type 6, CRC-checked).
pub fn parseSb(buf: []const u8) !SbParsed {
    if (buf.len < 4096) return error.ShortNode;
    const ch = try parseCh(buf);
    if (ch.node_type != nt_sb or ch.len != 4096) return error.NotSuperblock;
    if (jamCrc32(buf[8..ch.len]) != ch.crc) return error.BadNodeCrc;
    const leb_size = u32At(buf, 36);
    if (leb_size < 15 * 1024) return error.BadLebSize; // UBIFS_MIN_LEB_SZ
    var hash_len: usize = 0;
    if (u32At(buf, 28) & 0x20 != 0) {
        // UBIFS_FLG_AUTHENTICATION: hash_algo follows the two 64-byte HMACs
        const algo = u16At(buf, 256);
        hash_len = switch (algo) {
            2 => 20,
            4 => 32,
            5 => 48,
            6 => 64,
            else => return error.UnsupportedAuthHash,
        };
    }
    var sb = SbInfo{
        .key_hash = buf[26],
        .key_fmt = buf[27],
        .flags = u32At(buf, 28),
        .min_io_size = u32At(buf, 32),
        .leb_size = leb_size,
        .leb_cnt = u32At(buf, 40),
        .max_leb_cnt = u32At(buf, 44),
        .fmt_version = u32At(buf, 80),
        .default_compr = u16At(buf, 84),
        .uuid = undefined,
    };
    @memcpy(&sb.uuid, buf[108..124]);
    return .{ .sb = sb, .hash_len = hash_len };
}

pub const ContKind = enum { raw_volume, ubirefimg };

pub const Cont = struct {
    kind: ContKind,
    file: Io.File,
    fsize: u64,
    sb: SbInfo,
    hash_len: usize,
    stride: u64, // bytes per LEB slot in the file
    doff: u64, // LEB data offset within a slot
    /// per-LEB file offset of the LEB data; maxInt == gap (unmapped/erased).
    /// raw volumes: null (identity mapping, all LEBs present)
    leb_off: ?[]const u64,
    leb_cnt: u64, // slots (ubirefimg: max stored index + 1)

    pub fn nodePos(self: Cont, lnum: u64) ?u64 {
        if (lnum >= self.leb_cnt) return null;
        const map = self.leb_off orelse return lnum * self.stride; // raw volume
        const o = map[lnum];
        if (o == std.math.maxInt(u64)) return null; // gap: erased LEB
        return o;
    }

    pub fn deinit(self: *Cont, alloc: std.mem.Allocator) void {
        if (self.leb_off) |m| alloc.free(m);
    }
};

fn readU32At(file: Io.File, io: Io, pos: u64) !u32 {
    var b: [4]u8 = undefined;
    const n = file.readPositionalAll(io, &b, pos) catch return error.ReadFailed;
    if (n != 4) return error.ReadFailed;
    return std.mem.readInt(u32, b[0..4], .little);
}

/// Open + sniff a UBIFS volume image: either a raw volume image (LEB stride
/// = leb_size, superblock at 0) or a ubirefimg container ([u32 lnum][LEB]
/// chunks, superblock at 4).
pub fn contOpen(file: Io.File, fsize: u64, io: Io, alloc: std.mem.Allocator) !Cont {
    var head: [8]u8 = undefined;
    const hn = file.readPositionalAll(io, &head, 0) catch return error.ReadFailed;
    if (hn != 8) return error.ReadFailed;
    const m0 = std.mem.readInt(u32, head[0..4], .little);
    const m4 = std.mem.readInt(u32, head[4..8], .little);

    var kind: ContKind = undefined;
    var sbpos: u64 = undefined;
    if (m0 == node_magic) {
        kind = .raw_volume;
        sbpos = 0;
    } else if (m4 == node_magic and m0 == 0) {
        kind = .ubirefimg;
        sbpos = 4;
    } else {
        return error.NotUbifs;
    }

    // superblock (4096 bytes always fit: min LEB = 15 KiB)
    var sbbuf: [4096]u8 = undefined;
    const sn = file.readPositionalAll(io, &sbbuf, sbpos) catch return error.ReadFailed;
    if (sn != 4096) return error.ReadFailed;
    const parsed = try parseSb(&sbbuf);

    const stride: u64 = if (kind == .raw_volume)
        parsed.sb.leb_size
    else
        @as(u64, parsed.sb.leb_size) + 4;
    const doff: u64 = if (kind == .raw_volume) 0 else 4;

    var cont = Cont{
        .kind = kind,
        .file = file,
        .fsize = fsize,
        .sb = parsed.sb,
        .hash_len = parsed.hash_len,
        .stride = stride,
        .doff = doff,
        .leb_off = null,
        .leb_cnt = 0,
    };

    if (kind == .raw_volume) {
        if (fsize == 0 or fsize % stride != 0) return error.BadRawSize;
        cont.leb_cnt = fsize / stride;
        return cont;
    }

    // ubirefimg: walk the chunks, build the LEB map. The file is exactly
    // nchunks x stride bytes ([u32 lnum][LEB] per chunk).
    if (fsize == 0 or fsize % stride != 0) return error.BadRefimgSize;
    const nchunks = fsize / stride;
    // map is indexed by LEB number: size = the superblock's LEB count
    // (chunk count can be smaller — unmapped LEBs are simply absent)
    const map = try alloc.alloc(u64, parsed.sb.leb_cnt);
    errdefer alloc.free(map); // on error paths; on success cont owns it
    @memset(map, std.math.maxInt(u64));
    var prev: u64 = 0;
    for (0..nchunks) |c| {
        const lnum = try readU32At(file, io, @as(u64, c) * stride);
        if (c != 0 and lnum <= prev) return error.BadRefimgOrder; // must increase
        prev = lnum;
        if (lnum >= parsed.sb.leb_cnt) return error.RefimgLnumOverflow;
        map[lnum] = @as(u64, c) * stride + doff;
    }
    cont.leb_off = map;
    cont.leb_cnt = prev + 1;
    return cont;
}

/// Open a ubirefimg container WITHOUT parsing a UBIFS superblock — for
/// non-UBIFS volumes stored in refimg form (e.g. the NP1501 seg10 FAT32
/// udisk). The LEB size must come from elsewhere (the package tag).
pub fn contOpenRefimgRaw(file: Io.File, fsize: u64, io: Io, alloc: std.mem.Allocator, leb_size: u32) !Cont {
    if (leb_size < 15 * 1024) return error.BadLebSize;
    const stride: u64 = @as(u64, leb_size) + 4;
    if (fsize == 0 or fsize % stride != 0) return error.BadRefimgSize;
    const nchunks = fsize / stride;
    // pass 1: collect lnems (validating the strictly-increasing order)
    const lnems = try alloc.alloc(u32, nchunks);
    defer alloc.free(lnems);
    var prev: u64 = 0;
    for (0..nchunks) |c| {
        const lnum = try readU32At(file, io, @as(u64, c) * stride);
        if (c != 0 and lnum <= prev) return error.BadRefimgOrder;
        prev = lnum;
        lnems[c] = lnum;
    }
    // pass 2: fill the map
    const map = try alloc.alloc(u64, prev + 1);
    @memset(map, std.math.maxInt(u64));
    for (0..nchunks) |c| map[lnems[c]] = @as(u64, c) * stride + 4;
    return Cont{
        .kind = .ubirefimg,
        .file = file,
        .fsize = fsize,
        .sb = .{
            .key_hash = 0,
            .key_fmt = 0,
            .flags = 0,
            .min_io_size = 512,
            .leb_size = leb_size,
            .leb_cnt = 0,
            .max_leb_cnt = 0,
            .fmt_version = 0,
            .default_compr = 0,
            .uuid = std.mem.zeroes([16]u8),
        },
        .hash_len = 0,
        .stride = stride,
        .doff = 4,
        .leb_off = map,
        .leb_cnt = prev + 1,
    };
}

// ---------------------------------------------------------------------------
// node reader (CRC-verified)
// ---------------------------------------------------------------------------

/// A node read into `buf` (buf.len >= max_node_len); `data` points past the
/// 24-byte ch.
pub const Node = struct {
    ch: Ch,
    lnum: u64,
    offs: u64,
    full: []const u8, // buf[0..ch.len]
    data: []const u8, // full[ch_size..]
};

pub fn readNodeAt(cont: Cont, io: Io, lnum: u64, offs: u64, buf: []u8, keytype_check: bool) !Node {
    const base = cont.nodePos(lnum) orelse return error.NodeInGap;
    if (offs + ch_size > cont.sb.leb_size) return error.BadNodeOffset;
    const chb = buf[0..ch_size];
    const n1 = cont.file.readPositionalAll(io, chb, base + offs) catch return error.ReadFailed;
    if (n1 != ch_size) return error.ReadFailed;
    const ch = try parseCh(chb);
    if (offs + ch.len > cont.sb.leb_size) return error.BadNodeLen;
    const body = buf[ch_size..ch.len];
    const n2 = cont.file.readPositionalAll(io, body, base + offs + ch_size) catch return error.ReadFailed;
    if (n2 != ch.len - ch_size) return error.ReadFailed;
    if (jamCrc32(buf[8..ch.len]) != ch.crc) return error.BadNodeCrc;
    const node = Node{
        .ch = ch,
        .lnum = lnum,
        .offs = offs,
        .full = buf[0..ch.len],
        .data = buf[ch_size..ch.len],
    };
    if (keytype_check) {
        // keyed node types must agree with the key's 3-bit type field
        switch (ch.node_type) {
            nt_ino, nt_data, nt_dent, nt_xent => {
                const ktype = u32At(node.data, 4) >> 29;
                if (ktype != ch.node_type) return error.KeyTypeMismatch;
            },
            else => {},
        }
    }
    return node;
}

// ---------------------------------------------------------------------------
// master node discovery (ubidump.py logic)
// ---------------------------------------------------------------------------

pub const Mst = struct {
    lnum: u64,
    offs: u64,
    highest_inum: u64,
    cmt_no: u64,
    flags: u32,
    log_lnum: u32,
    root_lnum: u32,
    root_offs: u32,
    root_len: u32,
    index_size: u64,
    total_used: u64,
    leb_cnt: u32,
    sqnum: u64,
};

pub fn findMaster(cont: Cont, io: Io, buf: []u8, alloc: std.mem.Allocator) !Mst {
    const step = @max(@as(u64, 512), cont.sb.min_io_size);
    var cands = std.ArrayList(Mst).empty;
    defer cands.deinit(alloc);

    for ([_]u64{ 1, 2 }) |lnum| {
        if (cont.nodePos(lnum) == null) continue;
        var offs: u64 = 0;
        while (offs + 512 <= cont.sb.leb_size) : (offs += step) {
            const node = readNodeAt(cont, io, lnum, offs, buf, false) catch continue;
            if (node.ch.node_type != nt_mst) continue;
            try cands.append(alloc, .{
                .lnum = lnum,
                .offs = offs,
                .highest_inum = u64At(node.data, 0),
                .cmt_no = u64At(node.data, 8),
                .flags = u32At(node.data, 16),
                .log_lnum = u32At(node.data, 20),
                .root_lnum = u32At(node.data, 24),
                .root_offs = u32At(node.data, 28),
                .root_len = u32At(node.data, 32),
                .index_size = u64At(node.data, 48),
                .total_used = u64At(node.data, 72),
                .leb_cnt = u32At(node.data, 140),
                .sqnum = node.ch.sqnum,
            });
        }
    }
    if (cands.items.len == 0) return error.NoMasterNode;

    // newest (cmt_no, sqnum) first, whose root reads as a valid IDX node
    std.mem.sort(Mst, cands.items, {}, struct {
        fn lt(_: void, a: Mst, b: Mst) bool {
            if (a.cmt_no != b.cmt_no) return a.cmt_no > b.cmt_no;
            return a.sqnum > b.sqnum;
        }
    }.lt);
    for (cands.items) |cand| {
        const root = readNodeAt(cont, io, cand.root_lnum, cand.root_offs, buf, false) catch continue;
        if (root.ch.node_type == nt_idx) return cand;
    }
    return error.NoUsableMaster;
}

// ---------------------------------------------------------------------------
// b-tree walk
// ---------------------------------------------------------------------------

pub const InoRec = struct {
    size: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    nlink: u32,
    atime_sec: u64,
    atime_nsec: u32,
    mtime_sec: u64,
    mtime_nsec: u32,
    inline_data: []const u8, // symlink target / dev descriptor (owned)
    sqnum: u64,
};

pub const DentRec = struct {
    name: []const u8, // owned
    inum: u32,
    type: u8,
    sqnum: u64,
};

pub const DataRec = struct {
    lnum: u64,
    offs: u64,
    usize: u32,
    compr: u16,
    clen: u32,
    sqnum: u64,
};

pub const Fs = struct {
    inos: std.AutoHashMap(u32, InoRec),
    dents: std.AutoHashMap(u32, std.ArrayList(DentRec)),
    data: std.AutoHashMap(u64, DataRec), // (inum << 32) | block
    counts: [16]u64 = std.mem.zeroes([16]u64), // nodes seen per type
    xattr_cnt: u64 = 0,

    pub fn deinit(self: *Fs, alloc: std.mem.Allocator) void {
        var it = self.inos.valueIterator();
        while (it.next()) |v| alloc.free(v.inline_data);
        self.inos.deinit();
        var dit = self.dents.valueIterator();
        while (dit.next()) |list| {
            for (list.items) |d| alloc.free(d.name);
            list.deinit(alloc);
        }
        self.dents.deinit();
        self.data.deinit();
    }
};

const NameIdx = std.AutoHashMap(u32, std.StringHashMap(u32));

const Walker = struct {
    cont: Cont,
    io: Io,
    alloc: std.mem.Allocator,
    fs: *Fs,
    buf: []u8,
    name_idx: *NameIdx, // per-directory dedup of duplicate dent names

    fn putIno(self: *Walker, inum: u32, rec: InoRec) !void {
        const gop = try self.fs.inos.getOrPut(inum);
        if (gop.found_existing) {
            if (rec.sqnum > gop.value_ptr.sqnum) {
                self.alloc.free(gop.value_ptr.inline_data);
                gop.value_ptr.* = rec;
            } else {
                self.alloc.free(rec.inline_data);
            }
        } else {
            gop.value_ptr.* = rec;
        }
    }

    fn putDent(self: *Walker, parent: u32, rec: DentRec) !void {
        const gpe = try self.fs.dents.getOrPut(parent);
        if (!gpe.found_existing) {
            gpe.value_ptr.* = .empty;
            const gpn = try self.name_idx.getOrPut(parent);
            gpn.value_ptr.* = std.StringHashMap(u32).init(self.alloc);
        }
        const list = gpe.value_ptr;
        const idx = self.name_idx.getPtr(parent).?;
        if (idx.get(rec.name)) |old_i| {
            // duplicate name: keep the newer version (robustness; a
            // consistent committed b-tree has no duplicates)
            if (rec.sqnum > list.items[old_i].sqnum) {
                self.alloc.free(list.items[old_i].name);
                list.items[old_i] = rec;
            } else {
                self.alloc.free(rec.name);
            }
            return;
        }
        try idx.put(rec.name, @intCast(list.items.len));
        try list.append(self.alloc, rec);
    }

    fn putData(self: *Walker, inum: u32, block: u32, rec: DataRec) !void {
        const key = (@as(u64, inum) << 32) | block;
        const gop = try self.fs.data.getOrPut(key);
        if (gop.found_existing) {
            if (rec.sqnum > gop.value_ptr.sqnum) gop.value_ptr.* = rec;
        } else {
            gop.value_ptr.* = rec;
        }
    }

    fn visit(self: *Walker, lnum: u64, offs: u64, depth: u32) !void {
        if (depth > 32) return error.BtreeTooDeep;
        const node = try readNodeAt(self.cont, self.io, lnum, offs, self.buf, true);
        self.fs.counts[node.ch.node_type] += 1;
        switch (node.ch.node_type) {
            nt_idx => {
                const child_cnt = u16At(node.data, 0);
                const bstride: usize = 12 + 8 + self.cont.hash_len;
                if (4 + @as(usize, child_cnt) * bstride > node.data.len) return error.BadBranch;
                // Snapshot the branch coordinates BEFORE recursing: node.data
                // aliases the shared buffer, which child reads overwrite.
                const Branch = struct { lnum: u32, offs: u32 };
                const branches = try self.alloc.alloc(Branch, child_cnt);
                defer self.alloc.free(branches);
                for (0..child_cnt) |i| {
                    const bo: usize = 4 + i * bstride;
                    branches[i] = .{
                        .lnum = u32At(node.data, bo),
                        .offs = u32At(node.data, bo + 4),
                    };
                }
                for (branches) |b| try self.visit(b.lnum, b.offs, depth + 1);
            },
            nt_ino => {
                if (node.data.len < 136) return error.BadInoNode;
                const inum = u32At(node.data, 0);
                const data_len = u32At(node.data, 88);
                if (node.data.len < 136 + data_len) return error.BadInoNode;
                const inline_data = try self.alloc.dupe(u8, node.data[136..][0..data_len]);
                try self.putIno(inum, .{
                    .size = u64At(node.data, 24),
                    .mode = u32At(node.data, 80),
                    .uid = u32At(node.data, 72),
                    .gid = u32At(node.data, 76),
                    .nlink = u32At(node.data, 68),
                    .atime_sec = u64At(node.data, 32),
                    .atime_nsec = u32At(node.data, 56),
                    .mtime_sec = u64At(node.data, 48),
                    .mtime_nsec = u32At(node.data, 64),
                    .inline_data = inline_data,
                    .sqnum = node.ch.sqnum,
                });
            },
            nt_data => {
                if (node.data.len < 24) return error.BadDataNode;
                const inum = u32At(node.data, 0);
                const block = u32At(node.data, 4) & 0x1fffffff;
                const sz = u32At(node.data, 16);
                const compr = u16At(node.data, 20);
                const clen: u32 = @intCast(node.ch.len - ch_size - 24);
                if (clen > node.data.len - 24) return error.BadDataNode;
                try self.putData(inum, block, .{
                    .lnum = lnum,
                    .offs = offs,
                    .usize = sz,
                    .compr = compr,
                    .clen = clen,
                    .sqnum = node.ch.sqnum,
                });
            },
            nt_dent => {
                if (node.data.len < 32) return error.BadDentNode;
                const parent = u32At(node.data, 0); // key inum = owning dir
                const cinum: u32 = @intCast(u64At(node.data, 16));
                const dtype = node.data[25];
                const nlen = u16At(node.data, 26);
                if (node.data.len < 32 + nlen + 1) return error.BadDentNode;
                const name = try self.alloc.dupe(u8, node.data[32..][0..nlen]);
                try self.putDent(parent, .{
                    .name = name,
                    .inum = cinum,
                    .type = dtype,
                    .sqnum = node.ch.sqnum,
                });
            },
            nt_xent => self.fs.xattr_cnt += 1,
            else => {}, // trun/pad/ref/cs/orph/...: counted, skipped
        }
    }
};

fn freeNameIdx(ni: *NameIdx) void {
    var it = ni.valueIterator();
    while (it.next()) |v| v.deinit();
    ni.deinit();
}

pub fn walk(cont: Cont, io: Io, mst: Mst, alloc: std.mem.Allocator) !Fs {
    const buf = try alloc.alloc(u8, max_node_len + 64);
    var fs = Fs{
        .inos = std.AutoHashMap(u32, InoRec).init(alloc),
        .dents = std.AutoHashMap(u32, std.ArrayList(DentRec)).init(alloc),
        .data = std.AutoHashMap(u64, DataRec).init(alloc),
    };
    var ni = NameIdx.init(alloc);
    var w = Walker{
        .cont = cont,
        .io = io,
        .alloc = alloc,
        .fs = &fs,
        .buf = buf,
        .name_idx = &ni,
    };
    w.visit(mst.root_lnum, mst.root_offs, 0) catch |e| {
        freeNameIdx(&ni);
        fs.deinit(alloc);
        alloc.free(buf);
        return e;
    };
    freeNameIdx(&ni);
    alloc.free(buf);
    return fs;
}

// ---------------------------------------------------------------------------
// extractor
// ---------------------------------------------------------------------------

pub const Report = struct {
    dirs: u64 = 0,
    files: u64 = 0,
    symlinks: u64 = 0,
    fifos: u64 = 0,
    devices: u64 = 0,
    skipped_sockets: u64 = 0,
    missing_inodes: u64 = 0,
    missing_blocks: u64 = 0,
    chown_failures: u64 = 0,
    bytes_written: u64 = 0,
    warnings: u64 = 0,
};

const Ex = struct {
    cont: Cont,
    io: Io,
    alloc: std.mem.Allocator,
    fs: *const Fs,
    err: *Err,
    out_dir: Io.Dir,
    out_abs: []const u8, // absolute path of out_dir (no trailing slash)
    pbuf: []u8, // absolute-path scratch for syscalls
    tbuf: []u8, // NUL-terminated symlink target scratch
    nodebuf: []u8,
    decomp: []u8,
    cur: std.ArrayList(u8), // current relative path (no trailing slash)
    stack: std.ArrayList(u32), // inums on the current path (cycle guard)
    rep: Report = .{},
    preserve: bool,

    fn absPath(self: *Ex, rel: []const u8) Fail![:0]u8 {
        const need = self.out_abs.len + 1 + rel.len;
        if (self.pbuf.len < need + 1) return self.err.set("path too long", .{});
        @memcpy(self.pbuf[0..self.out_abs.len], self.out_abs);
        self.pbuf[self.out_abs.len] = '/';
        @memcpy(self.pbuf[self.out_abs.len + 1 .. need], rel);
        self.pbuf[need] = 0;
        return self.pbuf[0..need :0];
    }

    fn warn(self: *Ex, comptime fmt: []const u8, args: anytype) void {
        self.rep.warnings += 1;
        if (self.rep.warnings <= 20) {
            common.eprint(self.io, "WARNING: " ++ fmt ++ "\n", args) catch {};
        } else if (self.rep.warnings == 21) {
            common.eprint(self.io, "WARNING: further warnings suppressed\n", .{}) catch {};
        }
    }

    fn setAttrs(self: *Ex, abs: [:0]const u8, rec: InoRec) void {
        if (!self.preserve) return;
        const perm = rec.mode & 0o7777;
        _ = linux.chmod(abs.ptr, perm); // type bits ignored by the kernel
        if (linux.chown(abs.ptr, rec.uid, rec.gid) != 0) {
            self.rep.chown_failures += 1; // non-root: expected
        }
        const times: [2]linux.timespec = .{
            .{ .sec = clampSec(rec.atime_sec), .nsec = @intCast(rec.atime_nsec) },
            .{ .sec = clampSec(rec.mtime_sec), .nsec = @intCast(rec.mtime_nsec) },
        };
        _ = linux.utimensat(AT_FDCWD, abs.ptr, &times, 0);
    }

    fn walkDir(self: *Ex, inum: u32, depth: u32) !void {
        if (depth > 64) return self.err.set("directory nesting too deep", .{});
        // cycle guard (corrupt hardlinked dirs)
        for (self.stack.items) |s| {
            if (s == inum) {
                self.warn("directory inode {d} already on the path — skipped", .{inum});
                return;
            }
        }
        try self.stack.append(self.alloc, inum);
        defer _ = self.stack.pop();

        const list = self.fs.dents.get(inum) orelse return; // empty directory
        for (list.items) |dent| {
            if (dent.inum == 0) continue; // deleted entry
            const child = self.fs.inos.get(dent.inum) orelse {
                self.rep.missing_inodes += 1;
                self.warn("inode {d} of '{s}' not found — skipped", .{ dent.inum, dent.name });
                continue;
            };
            const mark = self.cur.items.len;
            defer self.cur.shrinkRetainingCapacity(mark);
            if (self.cur.items.len > 0) try self.cur.append(self.alloc, '/');
            try self.cur.appendSlice(self.alloc, dent.name);

            const rel = self.cur.items;
            const typ = child.mode >> 12;
            switch (typ) {
                itype_dir => {
                    const abs = try self.absPath(rel);
                    const rc = linux.mkdir(abs.ptr, child.mode & 0o7777 | S_IFDIR);
                    if (rc != 0) {
                        const e = linux.errno(rc);
                        // EEXIST: hardlinked or pre-existing dir — fine
                        if (e != .EXIST) {
                            return self.err.set("mkdir {s} failed: {s}", .{ rel, @tagName(e) });
                        }
                    }
                    self.rep.dirs += 1;
                    self.setAttrs(abs, child);
                    if (dent.type == ftype_dir) try self.walkDir(dent.inum, depth + 1);
                },
                itype_reg => try self.writeFile(rel, dent.inum, child),
                itype_lnk => {
                    const abs = try self.absPath(rel);
                    // symlink target must be NUL-terminated
                    if (child.inline_data.len >= self.tbuf.len) {
                        self.warn("symlink {s} target too long — skipped", .{rel});
                        continue;
                    }
                    @memcpy(self.tbuf[0..child.inline_data.len], child.inline_data);
                    self.tbuf[child.inline_data.len] = 0;
                    const rc = linux.symlink(self.tbuf[0..child.inline_data.len :0].ptr, abs.ptr);
                    if (rc != 0) {
                        const e = linux.errno(rc);
                        if (e == .EXIST) {
                            self.warn("symlink {s} already exists", .{rel});
                        } else {
                            self.warn("symlink {s} failed: {s}", .{ rel, @tagName(e) });
                        }
                    } else {
                        self.rep.symlinks += 1;
                    }
                    // symlinks get no timestamps/permissions (like ubidump)
                },
                itype_fifo => {
                    const abs = try self.absPath(rel);
                    const rc = linux.mknod(abs.ptr, 0o666 | S_IFIFO, 0);
                    if (self.mknodeOk(rc, rel)) self.rep.fifos += 1;
                },
                itype_chr, itype_blk => {
                    const abs = try self.absPath(rel);
                    // Device descriptor: the kernel's "new" encoding
                    // (new_encode_dev) — the same value mknod(2) takes.
                    // data_len is 4 ("new") or 8 ("huge"); since
                    // huge_encode_dev == new_encode_dev (include/linux/
                    // kdev_t.h), the low LE u32 is the answer either way
                    // (kernel: fs/ubifs/super.c new_decode_dev(le32_to_cpu
                    // (dev->new)) / huge_decode_dev(le64_to_cpu(dev->huge))).
                    // (ubidump.py reads bytes 0/1 as major/minor — wrong;
                    // it never runs mknod as non-root.)
                    const d = child.inline_data;
                    if (d.len < 4) {
                        self.warn("device node {s}: bad descriptor length {d} — skipped", .{ rel, d.len });
                        continue;
                    }
                    const dev = std.mem.readInt(u32, d[0..4], .little);
                    const tbit = if (typ == itype_chr) S_IFCHR else S_IFBLK;
                    const rc = linux.mknod(abs.ptr, (child.mode & 0o7777) | tbit, dev);
                    if (self.mknodeOk(rc, rel)) self.rep.devices += 1;
                },
                itype_sock => {
                    self.rep.skipped_sockets += 1;
                    self.warn("socket {s} skipped (not supported)", .{rel});
                },
                else => self.warn("unknown inode type {d} for '{s}' — skipped", .{ typ, rel }),
            }
        }
    }

    /// mknod result handling: true = created (or already present); warns otherwise.
    fn mknodeOk(self: *Ex, rc: usize, rel: []const u8) bool {
        if (rc == 0) return true;
        const e = linux.errno(rc);
        if (e == .EXIST) return true; // already there
        if (e == .PERM or e == .ACCES) {
            self.warn("mknod {s} denied (need root?) — skipped", .{rel});
            return false;
        }
        self.warn("mknod {s} failed: {s}", .{ rel, @tagName(e) });
        return false;
    }

    fn writeFile(self: *Ex, rel: []const u8, inum: u32, child: InoRec) !void {
        const f = self.out_dir.createFile(self.io, rel, .{ .truncate = true, .read = true }) catch |e| {
            return self.err.set("create {s} failed: {s}", .{ rel, @errorName(e) });
        };
        defer f.close(self.io);
        const nblocks = (child.size + block_size - 1) / block_size;
        var b: u64 = 0;
        while (b < nblocks) : (b += 1) {
            const key = (@as(u64, inum) << 32) | b;
            const rec = self.fs.data.get(key) orelse {
                self.rep.missing_blocks += 1;
                continue; // hole: stays zero after setLength
            };
            const node = readNodeAt(self.cont, self.io, rec.lnum, rec.offs, self.nodebuf, true) catch |e| {
                return self.err.set("node {d}:{d} of '{s}' unreadable: {s}", .{ rec.lnum, rec.offs, rel, @errorName(e) });
            };
            if (node.data.len < 24 + rec.clen) return self.err.set("short data node for '{s}'", .{rel});
            try decompressData(self.err, rel, node.data[24..][0..rec.clen], rec.usize, rec.compr, self.decomp);
            f.writePositionalAll(self.io, self.decomp[0..rec.usize], b * block_size) catch
                return self.err.set("write {s} failed", .{rel});
            self.rep.bytes_written += rec.usize;
        }
        f.setLength(self.io, child.size) catch
            return self.err.set("setLength {s} failed", .{rel});
        self.rep.files += 1;
        const abs = try self.absPath(rel);
        self.setAttrs(abs, child);
    }
};

fn clampSec(s: u64) i64 {
    if (s > std.math.maxInt(i64)) return std.math.maxInt(i64);
    return @intCast(s);
}

/// Extract the filesystem rooted at inum 1 into `out_dir` (already created
/// and open). `out_abs` = absolute path of out_dir (for the chmod/chown/
/// utimensat/mkdir/symlink/mknod syscalls). preserve=false skips metadata.
pub fn extract(
    cont: Cont,
    io: Io,
    fs: *const Fs,
    out_dir: Io.Dir,
    out_abs: []const u8,
    preserve: bool,
    alloc: std.mem.Allocator,
    err: *Err,
) !Report {
    if (fs.inos.get(root_ino) == null) return err.set("root inode {d} not found", .{root_ino});
    var ex = Ex{
        .cont = cont,
        .io = io,
        .alloc = alloc,
        .fs = fs,
        .err = err,
        .out_dir = out_dir,
        .out_abs = out_abs,
        .pbuf = try alloc.alloc(u8, out_abs.len + 65536),
        .tbuf = try alloc.alloc(u8, block_size + 8),
        .nodebuf = try alloc.alloc(u8, max_node_len + 64),
        .decomp = try alloc.alloc(u8, block_size + 64),
        .cur = .empty,
        .stack = .empty,
        .preserve = preserve,
    };
    defer {
        alloc.free(ex.pbuf);
        alloc.free(ex.tbuf);
        alloc.free(ex.nodebuf);
        alloc.free(ex.decomp);
        ex.cur.deinit(alloc);
        ex.stack.deinit(alloc);
    }
    try ex.walkDir(root_ino, 0);
    return ex.rep;
}

// ---------------------------------------------------------------------------
// unref — materialize the volume image (0xFF-filled gaps, unubirefimg output)
// ---------------------------------------------------------------------------

pub fn unref(cont: Cont, io: Io, out_path: []const u8, alloc: std.mem.Allocator) !void {
    const cwd = Io.Dir.cwd();
    const sout = cwd.createFile(io, out_path, .{}) catch
        return error.CannotCreateOutput;
    defer sout.close(io);
    const buf = try alloc.alloc(u8, cont.sb.leb_size);
    defer alloc.free(buf);
    var wbuf: [65536]u8 = undefined;
    var fw = sout.writer(io, &wbuf);
    const w = &fw.interface;
    for (0..cont.leb_cnt) |lnum| {
        const l: u64 = @intCast(lnum);
        if (cont.nodePos(l)) |pos| {
            const n = cont.file.readPositionalAll(io, buf, pos) catch
                return error.ReadFailed;
            if (n != buf.len) return error.ReadFailed;
        } else {
            @memset(buf, 0xff); // unmapped LEB = erased flash
        }
        try w.writeAll(buf);
    }
    try w.flush();
}

// ---------------------------------------------------------------------------
// info
// ---------------------------------------------------------------------------

pub const InfoLine = struct {
    kind: []const u8,
    fsize: u64,
    chunks: u64,
    leb_cnt: u64,
    sb: SbInfo,
    mst: ?Mst,
    gaps: u64,
};

pub fn containerInfo(cont: Cont, mst: ?Mst) InfoLine {
    var gaps: u64 = 0;
    if (cont.leb_off) |m| {
        for (m) |o| {
            if (o == std.math.maxInt(u64)) gaps += 1;
        }
    }
    const chunks: u64 = if (cont.kind == .ubirefimg)
        cont.fsize / cont.stride
    else
        cont.leb_cnt;
    return .{
        .kind = if (cont.kind == .raw_volume) "raw volume image" else "ubirefimg",
        .fsize = cont.fsize,
        .chunks = chunks,
        .leb_cnt = cont.leb_cnt,
        .sb = cont.sb,
        .mst = mst,
        .gaps = gaps,
    };
}

