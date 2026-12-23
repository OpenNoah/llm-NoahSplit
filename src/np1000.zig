//! np1000-format package handling (create / extract / verify), ported 1:1
//! from np1000.cpp. Header codec, CRC variants and the log-formatting
//! quirks (std::hex carryover: from the 2nd segment on, `skip=`/`size=`
//! print in lowercase hex) are reproduced byte-exactly.
//!
//! Changes vs the C++ original (intentional):
//! - fstype 15 is named "nimg" (NP6800 NIMG container) instead of
//!   "unknown15"; both names parse back to 15.
//! - corrupt-input edge cases error out with a clear message instead of
//!   CRCing stale buffer contents (short reads) or indexing out of bounds
//!   (segment index > 31).
const std = @import("std");
const common = @import("common.zig");
const nimg = @import("nimg.zig");
const ubifs = @import("ubifs.zig");

const Io = std.Io;
const Err = common.Err;
const Fail = common.Fail;

pub const HEADER_SIZE = 2048;
pub const PKG_SIZE = 64;
pub const PKG_COUNT = 31;

// fstype values (np1000.cpp enum; 15 = NP6800 NIMG container)
pub const FsNone: u32 = 0;
pub const FsMsdos: u32 = 1;
pub const FsYaffs: u32 = 3;
pub const FsNand: u32 = 4;
pub const FsRaw: u32 = 6;
pub const FsNor: u32 = 7;
pub const FsUbifs: u32 = 8;
pub const FsNimg: u32 = 15;

/// np1000.cpp fstype(uint32_t), extended: 15 -> "nimg".
pub fn fstypeName(v: u32) []const u8 {
    return switch (v) {
        0 => "none",
        1 => "msdos",
        2 => "unknown2",
        3 => "yaffs",
        4 => "nand",
        5 => "unknown5",
        6 => "raw",
        7 => "nor",
        8 => "ubifs",
        15 => "nimg",
        else => "unknown", // caller appends the number (fstypeDisplay)
    };
}

var unknown_name_buf: [16]u8 = undefined;

/// Display name including the "unknownN" fallback (static scratch, like
/// the C++ `static char strbuf[64]`).
pub fn fstypeDisplay(efs: u32) []const u8 {
    const base = fstypeName(efs);
    if (!std.mem.eql(u8, base, "unknown")) return base;
    return std.fmt.bufPrint(&unknown_name_buf, "unknown{d}", .{efs}) catch "unknown";
}

/// np1000.cpp fstype(const std::string&), extended: "nimg" -> 15.
pub fn fstypeParse(str: []const u8) !u32 {
    const table = .{
        .{ "none", FsNone },
        .{ "msdos", FsMsdos },
        .{ "raw", FsRaw },
        .{ "nor", FsNor },
        .{ "yaffs", FsYaffs },
        .{ "nand", FsNand },
        .{ "ubifs", FsUbifs },
        .{ "nimg", FsNimg },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, str, entry[0])) return entry[1];
    }
    if (std.mem.startsWith(u8, str, "unknown")) {
        return common.strtoul_u32(str["unknown".len..]);
    }
    return error.UnknownFsType;
}

/// np1000.cpp tag_ubifs_leb_size() — the throw is commented out upstream:
/// unknown tags default to 252 KiB. Packages use it only for a volume that is
/// no UBIFS and has none before it, see ubifsLebSize().
pub fn tagUbifsLebSize(tag: []const u8) u64 {
    if (std.mem.eql(u8, tag, "np1300") or std.mem.eql(u8, tag, "np1500")) return 252 * 1024;
    if (std.mem.eql(u8, tag, "np1501") or std.mem.eql(u8, tag, "np1380") or std.mem.eql(u8, tag, "np2150") or std.mem.eql(u8, tag, "np5000")) return 504 * 1024;
    return 252 * 1024;
}

/// np1000.cpp tag_nand_size()
pub fn tagNandSize(err: *Err, tag: []const u8) Fail!struct { page: u64, oob: u64 } {
    if (std.mem.eql(u8, tag, "np1100")) return .{ .page = 2048, .oob = 64 };
    return err.set("Unknown NAND size for {s}", .{tag});
}

// ---------------------------------------------------------------------------
// header accessors (header_t layout: tag[8] ver[4] pad | 31 × 64-byte pkgs)
// ---------------------------------------------------------------------------

pub fn headerTag(h: []const u8) []const u8 {
    return common.cstr(h[0..8]);
}

pub fn headerVer(h: []const u8) u32 {
    return std.mem.readInt(u32, h[8..12], .little);
}

pub fn setHeaderVer(h: []u8, v: u32) void {
    std.mem.writeInt(u32, h[8..12], v, .little);
}

pub fn setHeaderTag(h: []u8, tag: []const u8) void {
    common.strncpy_zero(h[0..8], tag);
}

pub const PkgEntry = struct {
    i: usize, // 1-based segment index

    fn base(self: PkgEntry) usize {
        return 64 + (self.i - 1) * PKG_SIZE;
    }

    pub fn size(self: PkgEntry, h: []const u8) u32 {
        return std.mem.readInt(u32, h[self.base() + 0 ..][0..4], .little);
    }
    pub fn offset(self: PkgEntry, h: []const u8) u32 {
        return std.mem.readInt(u32, h[self.base() + 4 ..][0..4], .little);
    }
    pub fn ver(self: PkgEntry, h: []const u8) u32 {
        return std.mem.readInt(u32, h[self.base() + 8 ..][0..4], .little);
    }
    pub fn fstype(self: PkgEntry, h: []const u8) u32 {
        return std.mem.readInt(u32, h[self.base() + 12 ..][0..4], .little);
    }
    pub fn crc(self: PkgEntry, h: []const u8) u32 {
        return std.mem.readInt(u32, h[self.base() + 16 ..][0..4], .little);
    }
    pub fn dev(self: PkgEntry, h: []const u8) []const u8 {
        return h[self.base() + 20 .. self.base() + 64];
    }

    pub fn setSize(self: PkgEntry, h: []u8, v: u32) void {
        std.mem.writeInt(u32, h[self.base() + 0 ..][0..4], v, .little);
    }
    pub fn setOffset(self: PkgEntry, h: []u8, v: u32) void {
        std.mem.writeInt(u32, h[self.base() + 4 ..][0..4], v, .little);
    }
    pub fn setVer(self: PkgEntry, h: []u8, v: u32) void {
        std.mem.writeInt(u32, h[self.base() + 8 ..][0..4], v, .little);
    }
    pub fn setFstype(self: PkgEntry, h: []u8, v: u32) void {
        std.mem.writeInt(u32, h[self.base() + 12 ..][0..4], v, .little);
    }
    pub fn setCrc(self: PkgEntry, h: []u8, v: u32) void {
        std.mem.writeInt(u32, h[self.base() + 16 ..][0..4], v, .little);
    }
    pub fn setDev(self: PkgEntry, h: []u8, v: []const u8) void {
        common.strncpy_zero(h[self.base() + 20 .. self.base() + 64], v);
    }
};

// ---------------------------------------------------------------------------
// CRC (np1000.cpp np_crc32* variants), dispatched by fstype exactly like
// verify_crc32()/append(): ubifs -> LEB-aware, nand -> page-aware,
// everything else (incl. FsNimg) -> plain CRC over the whole file.
//
// yaffs segments come in two kinds, and nothing in the header tells them apart:
// the rule is compiled into the updater each package brings along (segment 3,
// /usr/local/bin/upgrade in its initrd). NP1000's and NP1100's checksums whole
// segments; NP1200's checksums the page data of yaffs and nand segments. Both
// NP1100 and NP1200 have the tag np1100, the updater compares only that.
// extract() accepts both and notes the second kind as "crc_oob=0" in the cfg,
// for create().
// ---------------------------------------------------------------------------

fn isUnmapBlock(buf: []const u8) bool {
    for (buf) |b| if (b != 0xff) return false;
    return true;
}

pub fn crcFile(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    file: Io.File,
    base: u64,
    size: u64,
    fsty: u32,
    tag: []const u8,
    leb: u64, // LEB size, for ubifs only
) anyerror!u32 {
    const block4m: usize = 4 * 1024 * 1024;
    const buf = try alloc.alloc(u8, block4m);
    defer alloc.free(buf);

    var crc: u32 = 0;
    var remaining = size;
    var pos = base;
    switch (fsty) {
        FsUbifs => {
            const block = leb + 4;
            while (remaining >= 4) {
                const s: usize = @intCast(@min(block, remaining));
                const n = try file.readPositionalAll(io, buf[0..s], pos);
                if (n != s) return err.set("Unexpected EOF", .{});
                const data = buf[4..s];
                if (!isUnmapBlock(data)) crc = common.np_crc32(crc, data);
                remaining -= s;
                pos += s;
            }
        },
        FsNand => {
            const t = try tagNandSize(err, tag);
            const block = t.page + t.oob;
            const page_len: usize = @intCast(t.page);
            while (remaining >= 4) {
                const s: usize = @intCast(@min(block, remaining));
                const n = try file.readPositionalAll(io, buf[0..s], pos);
                if (n != s) return err.set("Unexpected EOF", .{});
                crc = common.np_crc32(crc, buf[0..@min(s, page_len)]);
                remaining -= s;
                pos += s;
            }
        },
        else => {
            // FsNimg and every other/unknown type: plain CRC over the whole
            // container. For NP6800 NIMG segments this matches the stored
            // package-header CRC (verified against upgrade-1.0.9.bin).
            while (remaining > 0) {
                const s: usize = @intCast(@min(block4m, remaining));
                const n = try file.readPositionalAll(io, buf[0..s], pos);
                if (n != s) return err.set("Unexpected EOF", .{});
                crc = common.np_crc32(crc, buf[0..n]);
                remaining -= n;
                pos += n;
            }
        },
    }
    return crc;
}

/// LEB size from the UBIFS superblock at the start of a ubirefimg segment, null
/// if there is none (the FAT user disk) or it does not fit the segment. The user
/// disk has the LEB size of the volumes before it: they share one UBI device.
fn ubifsLebSize(io: Io, file: Io.File, base: u64, size: u64) !?u64 {
    var b: [44]u8 = undefined; // LEB number, then the superblock node
    if (size < b.len or try file.readPositionalAll(io, &b, base) != b.len) return null;
    if (std.mem.readInt(u32, b[4..8], .little) != ubifs.node_magic or b[4 + 20] != ubifs.nt_sb) return null;
    const leb = std.mem.readInt(u32, b[4 + 36 ..][0..4], .little);
    if (leb < 15 * 1024 or leb > 2 * 1024 * 1024 or size % (@as(u64, leb) + 4) != 0) return null;
    return leb;
}

/// Is `want` the CRC of the segment's page data without the OOB areas?
/// False if the page size of the tag is unknown or the size is not whole pages.
fn pageDataCrcIs(
    alloc: std.mem.Allocator,
    err: *Err,
    io: Io,
    file: Io.File,
    size: u64,
    tag: []const u8,
    want: u32,
) !bool {
    var unknown: Err = .{};
    const t = tagNandSize(&unknown, tag) catch return false;
    if (size % (t.page + t.oob) != 0) return false;
    return try crcFile(alloc, err, io, file, 0, size, FsNand, tag, 0) == want;
}

// ---------------------------------------------------------------------------
// extract (np1000.cpp extract_1000)
// ---------------------------------------------------------------------------

pub fn extract(
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    in_path: []const u8,
    out_cfg: []const u8,
    ext: bool,
) !void {
    const cwd = Io.Dir.cwd();
    const in_file = cwd.openFile(io, in_path, .{}) catch
        return err.set("Could not open input file {s}", .{in_path});
    defer in_file.close(io);

    const header = try alloc.alloc(u8, HEADER_SIZE);
    defer alloc.free(header);
    const hn = try in_file.readPositionalAll(io, header, 0);
    if (hn != HEADER_SIZE) return err.set("Unexpected EOF from {s}", .{in_path});
    common.codec_swap(header);

    const tag = headerTag(header);

    const cfg_file = cwd.createFile(io, out_cfg, .{}) catch
        return err.set("Could not open output file {s}", .{out_cfg});
    defer cfg_file.close(io); // runs last (LIFO): flush defer below runs first
    var cfg_fw = cfg_file.writer(io, &cfg_buf_static);
    const cw = &cfg_fw.interface;
    defer cw.flush() catch {};

    // Prescan: unused (size==0) package slots may carry vendor garbage
    // bytes (observed on NP6800: entry 4 is fully populated with junk) —
    // capture them so create() reproduces the original header byte-exact.
    const SlotHex = struct { idx: usize, hex: []const u8 };
    var slot_hexes = std.ArrayList(SlotHex).empty;
    defer {
        for (slot_hexes.items) |sh| alloc.free(sh.hex);
        slot_hexes.deinit(alloc);
    }
    {
        var si: usize = 1;
        while (si <= PKG_COUNT) : (si += 1) {
            const se = PkgEntry{ .i = si };
            if (se.size(header) != 0) continue;
            const slot = header[64 + (si - 1) * PKG_SIZE .. 64 + si * PKG_SIZE];
            if (allZero(slot)) continue;
            try slot_hexes.append(alloc, .{ .idx = si, .hex = try toHex(alloc, slot) });
        }
    }

    try cw.print("[header]\n", .{});
    try cw.print("tag={s}\n", .{tag});
    try cw.print("ver=0x{x:0>8}\n", .{headerVer(header)});
    // Optional: vendor-reserved header bytes (12..64) — recorded only when
    // non-zero; create() consumes them for a byte-identical repack.
    if (!allZero(header[12..64])) {
        const reserved_hex = try toHex(alloc, header[12..64]);
        defer alloc.free(reserved_hex);
        try cw.print("reserved={s}\n", .{reserved_hex});
    }
    // Optional: raw unused package slots (slotNN = 128 hex chars)
    for (slot_hexes.items) |sh| {
        try cw.print("slot{d:0>2}={s}\n", .{ sh.idx, sh.hex });
    }

    const out_dir = std.fs.path.dirname(out_cfg);

    var i: usize = 1;
    var first = true;
    var leb = tagUbifsLebSize(tag); // until a segment tells
    while (i <= PKG_COUNT) : (i += 1) {
        const e = PkgEntry{ .i = i };
        const esize = e.size(header);
        if (esize == 0) continue;
        const eoff = e.offset(header);
        const ever = e.ver(header);
        const efs = e.fstype(header);
        const ecrc = e.crc(header);
        const edev = common.cstr(e.dev(header));

        var nn_buf: [8]u8 = undefined;
        const nn = std.fmt.bufPrint(&nn_buf, "{d:0>2}", .{i}) catch unreachable;

        // NIMG: in --extract mode, full device-equivalent verification
        // (orgi_crc32 over the stored blocks — what write_qc checks
        // against the flashed partition), from the input file at the
        // segment offset. In --info mode only the cheap 32-byte header
        // parse (for the named cfg keys); --info verifies no CRCs.
        var nimg_hdr: ?nimg.Header = null;
        if (efs == FsNimg) {
            nimg_hdr = if (ext)
                try nimg.verify(alloc, err, io, in_file, eoff, esize)
            else
                try nimg.parseHeader(err, io, in_file, eoff);
        }

        try cw.print("\n[pkg]\n", .{});
        try cw.print("name=sgmnt{s}\n", .{nn});
        try cw.print("idx={d}\n", .{i});
        try cw.print("include=1\n", .{});
        try cw.print("file=segment{s}.bin\n", .{nn});
        try cw.print("ver=0x{x:0>8}\n", .{ever});
        try cw.print("dev={s}\n", .{edev});
        // Optional: raw 44-byte dev field (string + NUL + vendor-reserved
        // tail) — recorded only when the tail is non-zero; the exact
        // carrier for byte-identical repacks.
        const dev_field = e.dev(header);
        const slen = @min(edev.len + 1, dev_field.len);
        if (!allZero(dev_field[slen..])) {
            const devraw_hex = try toHex(alloc, dev_field);
            defer alloc.free(devraw_hex);
            try cw.print("devraw={s}\n", .{devraw_hex});
        }
        // Optional, named: the vendor NIMG stash fields mkpkg uses — proper
        // names from the device tool (image->pos_array_len / orgi_crc32).
        if (nimg_hdr) |h| {
            try cw.print("nimg_blocks={d}\n", .{h.pos_array_len});
            try cw.print("nimg_crc32=0x{x:0>8}\n", .{h.orgi_crc32});
        }
        try cw.print("fstype={s}\n", .{fstypeDisplay(efs)});
        // Optional key (was a C++ comment "# crc="): create() checks it.
        try cw.print("crc=0x{x:0>8}\n", .{ecrc});

        if (ext) {
            const seg_name = try std.fmt.allocPrint(alloc, "segment{s}.bin", .{nn});
            defer alloc.free(seg_name);
            const seg_path = try common.pathJoin(alloc, out_dir, seg_name);
            defer alloc.free(seg_path);

            const seg_file = cwd.createFile(io, seg_path, .{}) catch
                return err.set("Could not open output file {s}", .{seg_path});
            defer seg_file.close(io);
            var seg_fw = seg_file.writer(io, &seg_buf_static);
            const sw = &seg_fw.interface;

            // stderr log — hex carryover quirk: first segment decimal, rest hex
            if (first) {
                try common.eprint(io, "if={s} of={s} skip={d} size={d} crc=0x{x:0>8}\n", .{ in_path, seg_path, eoff, esize, ecrc });
            } else {
                try common.eprint(io, "if={s} of={s} skip={x} size={x} crc=0x{x:0>8}\n", .{ in_path, seg_path, eoff, esize, ecrc });
            }
            first = false;

            // stream-copy esize bytes from eoff (align 1: no padding)
            const chunk = try alloc.alloc(u8, 4 * 1024 * 1024);
            defer alloc.free(chunk);
            var remaining: u64 = esize;
            var pos: u64 = eoff;
            while (remaining > 0) {
                const want: usize = @intCast(@min(chunk.len, remaining));
                const n = try in_file.readPositionalAll(io, chunk[0..want], pos);
                if (n != want) return err.set("Unexpected EOF from {s}", .{in_path});
                try sw.writeAll(chunk[0..n]);
                remaining -= n;
                pos += n;
            }
            try sw.flush();

            // verify CRC by re-reading the written file (verify_crc32)
            const vfile = cwd.openFile(io, seg_path, .{}) catch
                return err.set("Could not open input file {s}", .{seg_path});
            defer vfile.close(io);
            if (efs == FsUbifs) leb = try ubifsLebSize(io, vfile, 0, esize) orelse leb;
            const vcrc = try crcFile(alloc, err, io, vfile, 0, esize, efs, tag, leb);
            if (vcrc != ecrc) {
                if (efs != FsYaffs or !try pageDataCrcIs(alloc, err, io, vfile, esize, tag, ecrc))
                    return err.set("Checksum mismatch!", .{});
                try cw.print("crc_oob=0\n", .{});
            }
        }
        // --info writes no segments and verifies no CRCs (fast metadata
        // dump, C++ parity)
    }
    try cw.flush();
}

var cfg_buf_static: [4096]u8 = undefined;
var seg_buf_static: [65536]u8 = undefined;

// ---------------------------------------------------------------------------
// helpers: hex codec for the optional extended-cfg keys + zero test
// ---------------------------------------------------------------------------

fn allZero(b: []const u8) bool {
    for (b) |x| if (x != 0) return false;
    return true;
}

fn toHex(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try alloc.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 15];
    }
    return out;
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn parseHexInto(err: *Err, s: []const u8, out: []u8, what: []const u8) Fail!void {
    if (s.len != out.len * 2)
        return err.set("Invalid {s}= hex: {d} chars, want {d}", .{ what, s.len, out.len * 2 });
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const h = hexVal(s[i * 2]) orelse return err.set("Invalid {s}= hex char {d}", .{ what, i * 2 });
        const l = hexVal(s[i * 2 + 1]) orelse return err.set("Invalid {s}= hex char {d}", .{ what, i * 2 + 1 });
        out[i] = h << 4 | l;
    }
}

/// Match "slotNN=" (NN = 01..31): returns the 1-based slot index.
fn slotKey(line: []const u8) ?usize {
    if (line.len < 7 or !std.mem.startsWith(u8, line, "slot")) return null;
    const d0 = line[4];
    const d1 = line[5];
    if (d0 < '0' or d0 > '9' or d1 < '0' or d1 > '9') return null;
    if (line[6] != '=') return null;
    const idx = (d0 - '0') * 10 + (d1 - '0');
    if (idx < 1 or idx > PKG_COUNT) return null;
    return idx;
}

// ---------------------------------------------------------------------------
// create (np1000.cpp create_1000)
//
// Extended cfg keys (all OPTIONAL — zig extension; the C++ create rejects
// unknown keys): reserved=/devraw= carry the vendor-reserved header bytes
// for byte-identical repacks; nimg_blocks=/nimg_crc32= name the vendor NIMG
// stash fields mkpkg uses (checked against the segment when present).
// crc_oob=0 (yaffs only) leaves the OOB areas out of the computed CRC.
// crc= semantics differ from C++: the computed CRC is always written; a
// cfg crc= is CHECKED against it (mismatch = error), not substituted.
// ---------------------------------------------------------------------------

const PkgCfg = struct {
    idx: u32 = 0,
    include: u32 = 0,
    ver: u32 = 0,
    fsty: u32 = 0,
    file: []const u8 = "",
    dev: []const u8 = "",
    crc: ?u32 = null, // optional check value (not an override)
    devraw: ?[44]u8 = null,
    nimg_blocks: ?u32 = null,
    nimg_crc32: ?u32 = null,
    crc_oob: bool = true, // yaffs: does the CRC cover the OOB areas?
};

const CreateCtx = struct {
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    header: []u8,
    parent: ?[]const u8,
    out_bin: []const u8,
    ow: *Io.Writer,
    pos: *u64,
    first_append: bool = true,
    leb: ?u64 = null, // LEB size of the last UBIFS segment

    /// fappend(): flush the pending [pkg] config into header + data.
    fn fappend(self: *CreateCtx, pc: *PkgCfg) !void {
        if (pc.include == 0) return;
        if (pc.idx < 1 or pc.idx > PKG_COUNT)
            return self.err.set("Invalid package index {d}", .{pc.idx});
        const ent = PkgEntry{ .i = pc.idx };
        ent.setOffset(self.header, @truncate(self.pos.*));
        ent.setVer(self.header, pc.ver);
        ent.setFstype(self.header, pc.fsty);

        const filename = try common.pathJoin(self.alloc, self.parent, pc.file);
        defer self.alloc.free(filename);
        const sbin = Io.Dir.cwd().openFile(self.io, filename, .{}) catch
            return self.err.set("Could not open input file {s}", .{filename});
        defer sbin.close(self.io);

        const flen = try sbin.length(self.io);
        const ssize: u32 = @truncate(flen); // C++ uint32_t truncation
        ent.setSize(self.header, ssize);

        // dev field: raw cfg bytes (when given) as the base — preserving
        // the vendor stash — with the cfg dev string overlaid; without
        // devraw the field is zero-filled (C++ parity).
        const field = self.header[ent.base() + 20 .. ent.base() + 64];
        if (pc.devraw) |raw| {
            @memcpy(field, &raw);
            if (pc.dev.len != 0) {
                const n = @min(pc.dev.len, field.len - 1);
                @memcpy(field[0..n], pc.dev[0..n]);
                field[n] = 0;
            }
        } else {
            ent.setDev(self.header, pc.dev);
        }

        // NIMG segments: full device-equivalent verification at create time
        // (orgi_crc32 over the stored blocks), named-key consistency check,
        // and stash refresh from the segment's actual NIMG header.
        if (pc.fsty == FsNimg) {
            const h = try nimg.verify(self.alloc, self.err, self.io, sbin, 0, ssize);
            if (pc.nimg_blocks) |v| {
                if (v != h.pos_array_len)
                    return self.err.set("nimg_blocks={d} disagrees with {s} (NIMG pos_array_len={d})", .{ v, filename, h.pos_array_len });
            }
            if (pc.nimg_crc32) |v| {
                if (v != h.orgi_crc32)
                    return self.err.set("nimg_crc32=0x{x:0>8} disagrees with {s} (NIMG orgi_crc32=0x{x:0>8})", .{ v, filename, h.orgi_crc32 });
            }
            if (pc.devraw != null) nimg.writeStash(field, h);
        } else if (pc.nimg_blocks != null or pc.nimg_crc32 != null) {
            return self.err.set("nimg_blocks/nimg_crc32 require fstype=nimg (segment {d})", .{pc.idx});
        }

        // stderr log — same hex carryover quirk as extract
        if (self.first_append) {
            try common.eprint(self.io, "if={s} of={s} seek={d} size={d}", .{ filename, self.out_bin, self.pos.*, ssize });
        } else {
            try common.eprint(self.io, "if={s} of={s} seek={x} size={x}", .{ filename, self.out_bin, self.pos.*, ssize });
        }

        // copy ssize bytes — contiguous, no padding. The vendor packages lay
        // segments back-to-back (every entry offset == previous end exactly,
        // last end == file size), and the C++ copy(..., 512) "align for
        // mount" padding broke byte-identity for any package with segment
        // sizes that are not multiples of 512 (e.g. np1501, whose ubifs
        // segments are 4+504KiB ubirefimg chunks). Device-side reading is
        // offset-driven from the header entry, so contiguity is safe.
        const chunk = try self.alloc.alloc(u8, 4 * 1024 * 1024);
        defer self.alloc.free(chunk);
        var remaining: u64 = ssize;
        var cpos: u64 = 0;
        while (remaining > 0) {
            const want: usize = @intCast(@min(chunk.len, remaining));
            const n = try sbin.readPositionalAll(self.io, chunk[0..want], cpos);
            if (n != want) return self.err.set("Unexpected EOF from {s}", .{filename});
            try self.ow.writeAll(chunk[0..n]);
            remaining -= n;
            cpos += n;
            self.pos.* += n;
        }

        // always calculate the CRC; a cfg crc= is checked, not substituted
        if (!pc.crc_oob and pc.fsty != FsYaffs)
            return self.err.set("crc_oob=0 requires fstype=yaffs (segment {d})", .{pc.idx});
        const crc_type = if (pc.crc_oob) pc.fsty else FsNand;
        const tag = headerTag(self.header);
        if (pc.fsty == FsUbifs) self.leb = try ubifsLebSize(self.io, sbin, 0, ssize) orelse self.leb;
        const crc = try crcFile(self.alloc, self.err, self.io, sbin, 0, ssize, crc_type, tag, self.leb orelse tagUbifsLebSize(tag));
        if (pc.crc) |want| {
            if (want != crc)
                return self.err.set("crc=0x{x:0>8} disagrees with computed CRC 0x{x:0>8} for {s}", .{ want, crc, filename });
        }
        try common.eprint(self.io, " crc=0x{x:0>8}\n", .{crc});
        ent.setCrc(self.header, crc);

        pc.include = 0;
        pc.crc = null;
        pc.devraw = null;
        pc.nimg_blocks = null;
        pc.nimg_crc32 = null;
        pc.crc_oob = true;
        self.first_append = false;
    }
};

pub fn create(
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    cfg_path: []const u8,
    out_bin: []const u8,
) !void {
    const cwd = Io.Dir.cwd();
    const cfg_file = cwd.openFile(io, cfg_path, .{}) catch
        return err.set("Could not open input file {s}", .{cfg_path});
    defer cfg_file.close(io);
    const cfg_len = try cfg_file.length(io);
    const cfg_data = try alloc.alloc(u8, @intCast(cfg_len));
    defer alloc.free(cfg_data);
    _ = try cfg_file.readPositionalAll(io, cfg_data, 0);

    const header = try alloc.alloc(u8, HEADER_SIZE);
    defer alloc.free(header);
    @memset(header, 0);

    const out_file = cwd.createFile(io, out_bin, .{}) catch
        return err.set("Could not open output file {s}", .{out_bin});
    defer out_file.close(io);
    var out_fw = out_file.writer(io, &out_buf_static);
    const ow = &out_fw.interface;
    defer ow.flush() catch {};

    // write the zero header up front (C++ rewrites it encrypted at the end;
    // net file content is identical)
    try ow.writeAll(header);
    var pos: u64 = HEADER_SIZE;

    var ctx = CreateCtx{
        .alloc = alloc,
        .io = io,
        .err = err,
        .header = header,
        .parent = std.fs.path.dirname(cfg_path),
        .out_bin = out_bin,
        .ow = ow,
        .pos = &pos,
    };

    var op_header = true;
    var lnum: u32 = 0;
    var pc: PkgCfg = .{};

    // std::getline semantics: pieces between '\n'; a trailing '\n' yields no
    // extra line (splitScalar's final empty piece is skipped as an empty
    // line; lnum impact is unobservable since no line follows).
    var it = std.mem.splitScalar(u8, cfg_data, '\n');
    while (it.next()) |line| {
        lnum += 1;
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, line, "[header]")) {
            op_header = true;
        } else if (std.mem.eql(u8, line, "[pkg]")) {
            try ctx.fappend(&pc);
            op_header = false;
        } else if (op_header) {
            if (std.mem.startsWith(u8, line, "tag=")) {
                setHeaderTag(header, line[4..]);
            } else if (std.mem.startsWith(u8, line, "ver=")) {
                setHeaderVer(header, common.strtoul_u32(line[4..]));
            } else if (std.mem.startsWith(u8, line, "reserved=")) {
                // optional: vendor-reserved header bytes 12..64
                var r: [52]u8 = undefined;
                try parseHexInto(err, line["reserved=".len..], &r, "reserved");
                @memcpy(header[12..64], &r);
            } else if (slotKey(line)) |sidx| {
                // optional: raw bytes of an unused (size==0) package slot
                var r: [PKG_SIZE]u8 = undefined;
                try parseHexInto(err, line[7..], &r, "slot");
                @memcpy(header[64 + (sidx - 1) * PKG_SIZE .. 64 + sidx * PKG_SIZE], &r);
            } else {
                return err.set("Unrecognised header configuration at {s}:{d}: {s}", .{ cfg_path, lnum, line });
            }
        } else {
            if (std.mem.startsWith(u8, line, "name=")) {
                // ignored
            } else if (std.mem.startsWith(u8, line, "idx=")) {
                pc.idx = common.strtoul_u32(line[4..]);
            } else if (std.mem.startsWith(u8, line, "include=")) {
                pc.include = common.strtoul_u32(line[8..]);
            } else if (std.mem.startsWith(u8, line, "file=")) {
                pc.file = line[5..];
            } else if (std.mem.startsWith(u8, line, "ver=")) {
                pc.ver = common.strtoul_u32(line[4..]);
            } else if (std.mem.startsWith(u8, line, "dev=")) {
                pc.dev = line[4..];
            } else if (std.mem.startsWith(u8, line, "devraw=")) {
                // optional: exact 44-byte dev field
                var r: [44]u8 = undefined;
                try parseHexInto(err, line["devraw=".len..], &r, "devraw");
                pc.devraw = r;
            } else if (std.mem.startsWith(u8, line, "nimg_blocks=")) {
                // optional: vendor stash pos_array_len (checked vs segment)
                pc.nimg_blocks = common.strtoul_u32(line["nimg_blocks=".len..]);
            } else if (std.mem.startsWith(u8, line, "nimg_crc32=")) {
                // optional: vendor stash orgi_crc32 (checked vs segment)
                pc.nimg_crc32 = common.strtoul_u32(line["nimg_crc32=".len..]);
            } else if (std.mem.startsWith(u8, line, "crc_oob=")) {
                // optional: 0 = the CRC covers the page data only (yaffs)
                pc.crc_oob = common.strtoul_u32(line["crc_oob=".len..]) != 0;
            } else if (std.mem.startsWith(u8, line, "fstype=")) {
                pc.fsty = fstypeParse(line[7..]) catch
                    return err.set("Unrecognised filesystem type: {s}", .{line[7..]});
            } else if (std.mem.startsWith(u8, line, "crc=")) {
                // optional: CHECK value (not an override, unlike C++)
                pc.crc = common.strtoul_u32(line[4..]);
            } else {
                return err.set("Unrecognised package configuration at {s}:{d}: {s}", .{ cfg_path, lnum, line });
            }
        }
    }
    try ctx.fappend(&pc);

    try ow.flush();

    // Encrypt and update header (rewrite bytes 0..2048)
    common.codec_swap(header);
    try out_file.writePositionalAll(io, header, 0);
}

var out_buf_static: [65536]u8 = undefined;
