//! ubifs — extract files from UBIFS volume containers.
//!
//! Accepts both container forms:
//!   - **ubirefimg**: the `[u32 LEB index][LEB data]` segments of
//!     np1501-family packages (as written by `mkpkg --extract`)
//!   - a raw volume image (e.g. `unubirefimg` output)
//!
//! Usage:
//!     ubifs extract SEGMENT DIR [--no-preserve]
//!     ubifs unref SEGMENT OUT.img [--tag=TAG]
//!     ubifs info SEGMENT
const std = @import("std");
const common = @import("common.zig");
const np1000 = @import("np1000.zig");
const ubifs = @import("ubifs.zig");

const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const argv0 = if (args.len > 0) args[0] else "ubifs";

    var help = args.len < 2;
    var cmd: []const u8 = "";
    var seg: []const u8 = "";
    var arg2: []const u8 = "";
    var preserve = true;
    var tag: ?[]const u8 = null;

    if (args.len >= 2) {
        cmd = args[1];
        for (args[2..]) |arg| {
            if (!std.mem.startsWith(u8, arg, "--")) {
                if (seg.len == 0) {
                    seg = arg;
                } else if (arg2.len == 0) {
                    arg2 = arg;
                } else {
                    try common.eprint(io, "Extra argument: {s}\n", .{arg});
                    help = true;
                }
            } else if (std.mem.eql(u8, arg, "--no-preserve")) {
                preserve = false;
            } else if (std.mem.startsWith(u8, arg, "--tag=")) {
                tag = arg[6..];
            } else if (std.mem.eql(u8, arg, "--help")) {
                help = true;
            } else {
                try common.eprint(io, "Unknown argument: {s}\n", .{arg});
                help = true;
            }
        }
    }

    const is_extract = std.mem.eql(u8, cmd, "extract");
    const is_unref = std.mem.eql(u8, cmd, "unref");
    const is_info = std.mem.eql(u8, cmd, "info");
    if (!is_extract and !is_unref and !is_info) help = true;
    if (seg.len == 0) help = true;
    if ((is_extract or is_unref) and arg2.len == 0) help = true;
    if (is_info and arg2.len != 0) help = true;

    if (help) {
        try common.oprint(io,
            \\Usage:
            \\    {s} extract SEGMENT DIR [--no-preserve]
            \\    {s} unref   SEGMENT OUT.img [--tag=TAG]
            \\    {s} info    SEGMENT
            \\
            \\SEGMENT is a ubirefimg container (the ubifs segments of
            \\np1501-family packages, as written by mkpkg --extract) or a
            \\raw UBIFS volume image.
            \\
            \\extract: walk the filesystem b-tree and write every entry into
            \\         DIR. Permissions/timestamps/ownership are preserved
            \\         by default (--no-preserve skips them; chown and device
            \\         nodes need root). Hard links are written as separate
            \\         copies; sockets are skipped.
            \\unref:   materialize the full volume image (unmapped LEBs
            \\         0xFF-filled, like unubirefimg). UBIFS volumes are
            \\         auto-detected; for non-UBIFS ubirefimg volumes (e.g.
            \\         the FAT32 udisk of np1501) pass --tag=TAG to take the
            \\         LEB size from the package tag.
            \\info:    container + superblock + master node summary.
        , .{ argv0, argv0, argv0 });
        return 1;
    }

    var err: common.Err = .{};
    run(io, arena, &err, is_unref, !is_extract and !is_unref, seg, arg2, preserve, tag) catch |e| switch (e) {
        error.Fail => {
            try common.eprint(io, "Error: {s}\n", .{err.slice()});
            return 1;
        },
        else => {
            try common.eprint(io, "Error: {t}\n", .{e});
            return 1;
        },
    };
    return 0;
}

fn comprName(c: u16) []const u8 {
    return switch (c) {
        ubifs.compr_none => "none",
        ubifs.compr_lzo => "lzo",
        ubifs.compr_zlib => "zlib",
        ubifs.compr_zstd => "zstd",
        else => "unknown",
    };
}

fn run(
    io: Io,
    arena: std.mem.Allocator,
    err: *common.Err,
    is_unref: bool,
    is_info: bool,
    seg: []const u8,
    arg2: []const u8,
    preserve: bool,
    tag: ?[]const u8,
) !void {
    const cwd = Io.Dir.cwd();
    const file = cwd.openFile(io, seg, .{}) catch
        return err.set("Could not open input file {s}", .{seg});
    defer file.close(io);
    const fsize = try file.length(io);

    var cont = if (is_unref and tag != null) blk: {
        // non-UBIFS ubirefimg volume (e.g. the FAT32 udisk): LEB size from
        // the package tag, no superblock parsing
        const leb: u32 = @intCast(np1000.tagUbifsLebSize(tag.?));
        break :blk ubifs.contOpenRefimgRaw(file, fsize, io, arena, leb) catch |e| switch (e) {
            error.BadRefimgSize => return err.set(
                "{s}: not a ubirefimg container for tag {s} (LEB {d})", .{ seg, tag.?, leb },
            ),
            else => return e,
        };
    } else ubifs.contOpen(file, fsize, io, arena) catch |e| switch (e) {
        error.NotUbifs => {
            if (is_unref) return err.set(
                "{s} is not a UBIFS volume — for non-UBIFS ubirefimg volumes (e.g. the FAT32 udisk) pass --tag=TAG",
                .{seg},
            );
            return err.set(
                "{s} is neither a UBIFS volume image nor a ubirefimg container",
                .{seg},
            );
        },
        else => return e,
    };
    defer cont.deinit(arena);

    if (is_unref) {
        try ubifs.unref(cont, io, arg2, arena);
        try common.oprint(io, "wrote {s} ({d} bytes)\n", .{ arg2, cont.leb_cnt * cont.sb.leb_size });
        return;
    }

    const nodebuf = try arena.alloc(u8, ubifs.max_node_len + 64);
    const mst = ubifs.findMaster(cont, io, nodebuf, arena) catch |e| switch (e) {
        error.NoMasterNode, error.NoUsableMaster =>
            return err.set("{s}: no usable master node ({s})", .{ seg, @errorName(e) }),
        else => return e,
    };

    if (is_info) {
        const info = ubifs.containerInfo(cont, mst);
        try common.oprint(io,
            \\container:  {s}
            \\file size:  {d} bytes
            \\LEB size:   {d} (stride {d})
            \\chunks:     {d}
            \\LEB slots:  {d} ({d} stored, {d} gaps)
            \\sb:         leb_cnt={d} max_leb_cnt={d} min_io_size={d} fmt_version={d}
            \\            default_compr={s} flags={x} key_hash={d} key_fmt={d}
            \\            uuid={x}
            \\mst:        [{d}:{x}] cmt_no={d} sqnum={d}
            \\            root=[{d}:{x}] len={d} highest_inum={d}
            \\            index_size={d} total_used={d} leb_cnt={d}
            \\
        , .{
            info.kind,
            info.fsize,
            cont.sb.leb_size,
            cont.stride,
            info.chunks,
            info.leb_cnt,
            info.leb_cnt - info.gaps,
            info.gaps,
            cont.sb.leb_cnt,
            cont.sb.max_leb_cnt,
            cont.sb.min_io_size,
            cont.sb.fmt_version,
            comprName(cont.sb.default_compr),
            cont.sb.flags,
            cont.sb.key_hash,
            cont.sb.key_fmt,
            cont.sb.uuid,
            mst.lnum,
            mst.offs,
            mst.cmt_no,
            mst.sqnum,
            mst.root_lnum,
            mst.root_offs,
            mst.root_len,
            mst.highest_inum,
            mst.index_size,
            mst.total_used,
            mst.leb_cnt,
        });
        return;
    }

    // extract
    const fs = try ubifs.walk(cont, io, mst, arena);

    cwd.createDirPath(io, arg2) catch
        return err.set("Could not create output directory {s}", .{arg2});
    const out_dir = cwd.openDir(io, arg2, .{}) catch
        return err.set("Could not open output directory {s}", .{arg2});
    const out_abs = try cwd.realPathFileAlloc(io, arg2, arena);

    const rep = try ubifs.extract(cont, io, &fs, out_dir, out_abs, preserve, arena, err);
    try common.oprint(io,
        \\extracted: {d} files ({d} bytes), {d} dirs, {d} symlinks, {d} fifos, {d} device nodes
        \\skipped:   {d} sockets, {d} missing inodes, {d} missing data blocks, {d} chown failures
        \\
    , .{
        rep.files, rep.bytes_written, rep.dirs, rep.symlinks, rep.fifos, rep.devices,
        rep.skipped_sockets, rep.missing_inodes, rep.missing_blocks, rep.chown_failures,
    });
}
