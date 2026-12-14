const std = @import("std");
const sys = @import("sys.zig");
const media = @import("media.zig");

fn out(s: []const u8) void {
    sys.writeAll(1, s) catch {};
}

fn printArgv(a: std.mem.Allocator, argv: []const []const u8) !void {
    var line: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i > 0) try line.append(a, ' ');
        try line.append(a, '\'');
        for (arg) |c| {
            if (c == '\'') try line.appendSlice(a, "'\\''") else try line.append(a, c);
        }
        try line.append(a, '\'');
    }
    try line.append(a, '\n');
    out(line.items);
}

/// `mixarr plan <preset> <src> < probe.json`: print plan and the ffmpeg commands (dry run).
fn planCmd(a: std.mem.Allocator, preset_key: []const u8, src: []const u8) !void {
    var json: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try sys.read(0, &buf);
        if (n == 0) break;
        try json.appendSlice(a, buf[0..n]);
    }
    const pr = try media.parseProbe(a, json.items);
    const prof = (media.findPreset(preset_key) orelse return error.UnknownPreset).profile;
    const adds = try media.plan(a, pr.tracks, prof);
    out(try std.fmt.allocPrint(a, "# tracks: {s}\n# plan:   {s}\n", .{ try media.describeTracks(a, pr.tracks), try media.describePlan(a, adds) }));
    if (adds.len == 0) return;

    out("# local (single pass)\n");
    try printArgv(a, try media.muxArgs(a, src, null, .encode_from_source, pr.tracks, adds, prof, "out-local.mkv"));

    var srcs: std.ArrayList(u32) = .empty;
    var specs: std.ArrayList(media.EncodeSpec) = .empty;
    for (adds) |ad| {
        const k = std.mem.indexOfScalar(u32, srcs.items, ad.src) orelse blk: {
            try srcs.append(a, ad.src);
            break :blk srcs.items.len - 1;
        };
        try specs.append(a, .{ .input = @intCast(k), .codec = ad.codec, .channels = ad.channels, .bitrate = ad.bitrate });
    }
    out("# remote: extract | encode > enc.mka, then mux\n");
    try printArgv(a, try media.extractArgs(a, src, srcs.items));
    try printArgv(a, try media.encodeArgs(a, specs.items));
    try printArgv(a, try media.muxArgs(a, src, "enc.mka", .second_input, pr.tracks, adds, prof, "out-remote.mkv"));
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len >= 4 and std.mem.eql(u8, args[1], "plan")) return planCmd(a, args[2], args[3]);
    out("usage: mixarr plan <preset> <file> < ffprobe.json\n");
}

test {
    std.testing.refAllDecls(@import("sys.zig"));
    std.testing.refAllDecls(@import("loop.zig"));
    std.testing.refAllDecls(@import("db.zig"));
    std.testing.refAllDecls(@import("media.zig"));
    std.testing.refAllDecls(@import("loop.zig").Loop);
    std.testing.refAllDecls(@import("proc.zig"));
    std.testing.refAllDecls(@import("proc.zig").Proc);
    std.testing.refAllDecls(@import("http.zig"));
    std.testing.refAllDecls(@import("http.zig").Conn);
    std.testing.refAllDecls(@import("http.zig").Server);
    std.testing.refAllDecls(@import("ds.zig"));
    std.testing.refAllDecls(@import("store.zig"));
    std.testing.refAllDecls(@import("store.zig").Store);
    std.testing.refAllDecls(@import("arr.zig"));
    std.testing.refAllDecls(@import("hclient.zig"));
    std.testing.refAllDecls(@import("db.zig").Db);
    std.testing.refAllDecls(@import("db.zig").Stmt);
}
