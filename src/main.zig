//! mkpkg — create/extract/info for Noah upgrade.bin packages
//! (CLI port of main.cpp; formats in np1000.zig / np890.zig).
const std = @import("std");
const common = @import("common.zig");
const np1000 = @import("np1000.zig");
const np890 = @import("np890.zig");

const Type = enum { np1000, np890 };
const Op = enum { create, extract, info };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const argv0 = if (args.len > 0) args[0] else "mkpkg";

    var in: []const u8 = "";
    var out: []const u8 = "";
    var template_path: ?[]const u8 = null;
    var type_: Type = .np1000;
    var op: Op = .create;
    var help = false;

    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (in.len == 0) {
                in = arg;
            } else if (out.len == 0) {
                out = arg;
            } else {
                try common.eprint(io, "Extra argument: {s}\n", .{arg});
                help = true;
            }
        } else if (std.mem.eql(u8, arg, "--type=np890")) {
            type_ = .np890;
        } else if (std.mem.eql(u8, arg, "--type=np1000")) {
            type_ = .np1000;
        } else if (std.mem.startsWith(u8, arg, "--template=")) {
            // Zig extension (no C++ counterpart): preserve the template
            // file's vendor-reserved header bytes for a byte-identical
            // repack of unchanged content.
            template_path = arg["--template=".len..];
        } else if (std.mem.eql(u8, arg, "--create")) {
            op = .create;
        } else if (std.mem.eql(u8, arg, "--extract")) {
            op = .extract;
        } else if (std.mem.eql(u8, arg, "--info")) {
            op = .info;
        } else if (std.mem.eql(u8, arg, "--help")) {
            help = true;
        } else {
            try common.eprint(io, "Unknown argument: {s}\n", .{arg});
            help = true;
        }
    }
    if (out.len == 0) help = true;

    if (help) {
        try common.oprint(io,
            \\Usage:
            \\    {s} [--type=np1000] [--create] input.pkg output.bin
            \\    {s} [--type=np1000] [--info|--extract] input.bin output.pkg
            \\Available types: np890, np1000
        , .{ argv0, argv0 });
        return 1;
    }

    var err: common.Err = .{};
    run(gpa, io, &err, type_, op, in, out, template_path) catch |e| switch (e) {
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

fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    err: *common.Err,
    type_: Type,
    op: Op,
    in: []const u8,
    out: []const u8,
    template_path: ?[]const u8,
) !void {
    if (type_ == .np890) {
        if (op == .create) return err.set("Unsupported operation", .{});
        try np890.extract(alloc, io, err, in, out, op == .extract);
    } else {
        if (op == .create) {
            try np1000.create(alloc, io, err, in, out, template_path);
        } else {
            try np1000.extract(alloc, io, err, in, out, op == .extract);
        }
    }
}