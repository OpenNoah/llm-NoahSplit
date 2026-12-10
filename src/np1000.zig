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
/// unknown tags default to 252 KiB.
pub fn tagUbifsLebSize(tag: []const u8) u64 {
    if (std.mem.eql(u8, tag, "np1300") or std.mem.eql(u8, tag, "np1500")) return 252 * 1024;
    if (std.mem.eql(u8, tag, "np1501") or std.mem.eql(u8, tag, "np1380") or std.mem.eql(u8, tag, "np2150")) return 504 * 1024;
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
    size: u64,
    fsty: u32,
    tag: []const u8,
) anyerror!u32 {
    const block4m: usize = 4 * 1024 * 1024;
    const buf = try alloc.alloc(u8, block4m);
    defer alloc.free(buf);

    var crc: u32 = 0;
    var remaining = size;
    var pos: u64 = 0;
    switch (fsty) {
        FsUbifs => {
            const leb = tagUbifsLebSize(tag);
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

    try cw.print("[header]\n", .{});
    try cw.print("tag={s}\n", .{tag});
    try cw.print("ver=0x{x:0>8}\n", .{headerVer(header)});

    const out_dir = std.fs.path.dirname(out_cfg);

    var i: usize = 1;
    var first = true;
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

        try cw.print("\n[pkg]\n", .{});
        try cw.print("name=sgmnt{s}\n", .{nn});
        try cw.print("idx={d}\n", .{i});
        try cw.print("include=1\n", .{});
        try cw.print("file=segment{s}.bin\n", .{nn});
        try cw.print("ver=0x{x:0>8}\n", .{ever});
        try cw.print("dev={s}\n", .{edev});
        try cw.print("fstype={s}\n", .{fstypeDisplay(efs)});
        try cw.print("# crc=0x{x:0>8}\n", .{ecrc});

        if (!ext) continue;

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
        defer {} // keep seg_fw alive until here (close defer runs after)

        // verify CRC by re-reading the written file (verify_crc32)
        const vfile = cwd.openFile(io, seg_path, .{}) catch
            return err.set("Could not open input file {s}", .{seg_path});
        defer vfile.close(io);
        const vcrc = try crcFile(alloc, err, io, vfile, esize, efs, tag);
        if (vcrc != ecrc) return err.set("Checksum mismatch!", .{});

        if (efs == FsNimg) {
            // Device-equivalent NIMG verification: orgi_crc32 over the
            // stored blocks (what write_qc checks against the flashed
            // partition). Silent on success. See
            // np6800p/upgrade-re/RESEARCH.md. Verified against the input
            // file at the segment offset — same bytes just written.
            _ = try nimg.verify(alloc, err, io, in_file, eoff, esize);
        }
    }
    try cw.flush();
}

var cfg_buf_static: [4096]u8 = undefined;
var seg_buf_static: [65536]u8 = undefined;

// ---------------------------------------------------------------------------
// create (np1000.cpp create_1000)
// ---------------------------------------------------------------------------

const PkgCfg = struct {
    idx: u32 = 0,
    include: u32 = 0,
    ver: u32 = 0,
    fsty: u32 = 0,
    file: []const u8 = "",
    dev: []const u8 = "",
    crc: u32 = 0,
    crcovw: bool = false,
};

const CreateCtx = struct {
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    header: []u8,
    tag: []const u8,
    parent: ?[]const u8,
    out_bin: []const u8,
    ow: *Io.Writer,
    pos: *u64,
    template_mode: bool = false,
    first_append: bool = true,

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

        if (self.template_mode) {
            // Preserve the template's reserved dev bytes: the vendor stashes
            // NIMG pos_array_len (dev+26) / orgi_crc32 (dev+30) and an
            // unknown u32 (dev+34) there. Overlay the cfg dev string + NUL;
            // for NIMG segments refresh the stash from the segment's actual
            // header (content may have changed).
            const field = self.header[ent.base() + 20 .. ent.base() + 64];
            const n = @min(pc.dev.len, field.len - 1);
            @memcpy(field[0..n], pc.dev[0..n]);
            field[n] = 0;
            if (pc.fsty == FsNimg) {
                const h = try nimg.parseHeader(self.err, self.io, sbin, 0);
                nimg.writeStash(field, h);
            }
        } else {
            ent.setDev(self.header, pc.dev); // C++ parity: zero the tail
        }

        const flen = try sbin.length(self.io);
        const ssize: u32 = @truncate(flen); // C++ uint32_t truncation
        ent.setSize(self.header, ssize);

        // stderr log — same hex carryover quirk as extract
        if (self.first_append) {
            try common.eprint(self.io, "if={s} of={s} seek={d} size={d}", .{ filename, self.out_bin, self.pos.*, ssize });
        } else {
            try common.eprint(self.io, "if={s} of={s} seek={x} size={x}", .{ filename, self.out_bin, self.pos.*, ssize });
        }

        // copy ssize bytes with 512-byte alignment padding
        const zeroes = std.mem.zeroes([512]u8);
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
        const padding: usize = @intCast((512 - (@as(u64, ssize) % 512)) % 512);
        if (padding > 0) {
            try self.ow.writeAll(zeroes[0..padding]);
            self.pos.* += padding;
        }

        const crc = try crcFile(self.alloc, self.err, self.io, sbin, ssize, pc.fsty, self.tag);
        try common.eprint(self.io, " crc=0x{x:0>8}\n", .{crc});
        ent.setCrc(self.header, if (pc.crcovw) pc.crc else crc);

        pc.include = 0;
        pc.crcovw = false;
        self.first_append = false;
    }
};

pub fn create(
    alloc: std.mem.Allocator,
    io: Io,
    err: *Err,
    cfg_path: []const u8,
    out_bin: []const u8,
    template_path: ?[]const u8,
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
    if (template_path) |tp| {
        // Start from the template's header (decoded) so vendor-reserved
        // bytes survive; cfg fields are applied on top.
        const tf = cwd.openFile(io, tp, .{}) catch
            return err.set("Could not open input file {s}", .{tp});
        defer tf.close(io);
        const tn = try tf.readPositionalAll(io, header, 0);
        if (tn != HEADER_SIZE) return err.set("Unexpected EOF from {s}", .{tp});
        common.codec_swap(header); // stored encoded; work decoded
    } else {
        @memset(header, 0);
    }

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
        .tag = headerTag(header),
        .parent = std.fs.path.dirname(cfg_path),
        .out_bin = out_bin,
        .ow = ow,
        .pos = &pos,
        .template_mode = template_path != null,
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
            } else if (std.mem.startsWith(u8, line, "fstype=")) {
                pc.fsty = fstypeParse(line[7..]) catch
                    return err.set("Unrecognised filesystem type: {s}", .{line[7..]});
            } else if (std.mem.startsWith(u8, line, "crc=")) {
                pc.crc = common.strtoul_u32(line[4..]);
                pc.crcovw = true;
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