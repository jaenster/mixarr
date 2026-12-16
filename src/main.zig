// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
const std = @import("std");
const sys = @import("sys.zig");
const media = @import("media.zig");
const App = @import("app.zig").App;
const worker = @import("worker.zig");
const hclient = @import("hclient.zig");
const auth = @import("auth.zig");

const usage =
    \\mixarr - adds the audio tracks your devices can play
    \\
    \\  mixarr serve     controller + web UI      (MIXARR_DATA=/config, MIXARR_HTTP_PORT=7880, MIXARR_WORKER_PORT=7881,
    \\                   MIXARR_WEBHOOK_BASE=http://mixarr:7880, MIXARR_WORKER_ADDR=host:port shown in the UI,
    \\                   MIXARR_PASSWORD=initial password, MIXARR_TRUSTED_PROXIES=10.42.0.0/16,...)
    \\  mixarr worker    remote encoder           (MIXARR_CONTROLLER=host:7881, MIXARR_TOKEN, MIXARR_SLOTS=1, MIXARR_NAME)
    \\  mixarr reset-password   enable password login with a new random password (prints it)
    \\  mixarr plan <preset> <file> < ffprobe.json    dry run: print plan and ffmpeg commands
    \\
;

fn out(s: []const u8) void {
    sys.writeAll(1, s) catch {};
}

fn env(init: std.process.Init, key: []const u8, default: []const u8) []const u8 {
    return init.environ_map.get(key) orelse default;
}

fn envInt(init: std.process.Init, comptime T: type, key: []const u8, default: T) T {
    const v = init.environ_map.get(key) orelse return default;
    return std.fmt.parseInt(T, v, 10) catch default;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cmd = if (args.len > 1) args[1] else "";
    sys.ignoreSigpipe();

    if (std.mem.eql(u8, cmd, "serve")) {
        const data = env(init, "MIXARR_DATA", "/config");
        const db_path = try std.fmt.allocPrintSentinel(a, "{s}/mixarr.db", .{data}, 0);
        const http_port = envInt(init, u16, "MIXARR_HTTP_PORT", 7880);
        const worker_port = envInt(init, u16, "MIXARR_WORKER_PORT", 7881);
        // Single-threaded: the general purpose allocator needs no locking.
        const gpa = std.heap.c_allocator;
        const app = try a.create(App);
        try app.init(gpa, init.io, db_path, http_port, worker_port);
        app.trusted = try auth.parseCidrs(a, env(init, "MIXARR_TRUSTED_PROXIES", ""));
        try @import("login.zig").init(app, a, env(init, "MIXARR_PASSWORD", ""));
        app.webhook_base = std.mem.trimEnd(u8, env(init, "MIXARR_WEBHOOK_BASE", ""), "/");
        app.worker_addr = env(init, "MIXARR_WORKER_ADDR", "");
        std.log.info("mixarr listening on :{d} (web) and :{d} (workers), data in {s}", .{ http_port, worker_port, data });
        app.loop.run();
    } else if (std.mem.eql(u8, cmd, "worker")) {
        const ctl = env(init, "MIXARR_CONTROLLER", "");
        const colon = std.mem.lastIndexOfScalar(u8, ctl, ':') orelse {
            out("MIXARR_CONTROLLER must be host:port\n");
            std.process.exit(2);
        };
        const token = env(init, "MIXARR_TOKEN", "");
        if (token.len == 0) {
            out("MIXARR_TOKEN is required (see Workers in the web UI)\n");
            std.process.exit(2);
        }
        try worker.run(std.heap.c_allocator, .{
            .host = ctl[0..colon],
            .port = std.fmt.parseInt(u16, ctl[colon + 1 ..], 10) catch 7881,
            .token = token,
            .name = env(init, "MIXARR_NAME", env(init, "HOSTNAME", "worker")),
        }, envInt(init, usize, "MIXARR_SLOTS", 1));
    } else if (std.mem.eql(u8, cmd, "fetch")) {
        fetchCmd(a, init.io) catch |e| {
            out(@errorName(e));
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, cmd, "reset-password")) {
        const data = env(init, "MIXARR_DATA", "/config");
        const db_path = try std.fmt.allocPrintSentinel(a, "{s}/mixarr.db", .{data}, 0);
        var st = try @import("store.zig").Store.open(db_path);
        const pw = try auth.resetPassword(a, &st, init.io);
        out(try std.fmt.allocPrint(a, "Password login enabled. User: {s}  Password: {s}\n", .{ (try st.setting(a, "auth_user")) orelse "admin", pw }));
    } else if (std.mem.eql(u8, cmd, "plan") and args.len >= 4) {
        try planCmd(a, args[2], args[3]);
    } else {
        out(usage);
    }
}

fn readStdin(a: std.mem.Allocator) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try sys.read(0, &buf);
        if (n == 0) break;
        try data.appendSlice(a, buf[0..n]);
    }
    return data.items;
}

/// `mixarr fetch < spec`: one https request (see hclient.writeSpec); prints the status line and the body.
fn fetchCmd(a: std.mem.Allocator, io: std.Io) !void {
    const spec = try hclient.parseSpec(a, try readStdin(a));
    var client: std.http.Client = .{ .allocator = a, .io = io };
    var body: std.Io.Writer.Allocating = .init(a);
    const method = std.meta.stringToEnum(std.http.Method, spec.method) orelse return error.BadMethod;
    const res = try client.fetch(.{
        .location = .{ .url = spec.url },
        .method = method,
        .payload = spec.body,
        .extra_headers = spec.headers,
        .response_writer = &body.writer,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    out(try std.fmt.allocPrint(a, "{d}\n", .{@intFromEnum(res.status)}));
    out(body.written());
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
    const pr = try media.parseProbe(a, try readStdin(a));
    const prof = (media.findPreset(preset_key) orelse return error.UnknownPreset).profile;
    const adds = try media.plan(a, pr.tracks, prof);
    out(try std.fmt.allocPrint(a, "# tracks: {s}\n# plan:   {s}\n", .{ try media.describeTracks(a, pr.tracks), try media.describePlan(a, adds) }));
    if (adds.len == 0) return;

    out("# local (single pass)\n");
    try printArgv(a, try media.muxArgs(a, src, null, .encode_from_source, pr.tracks, adds, prof, .mkv, "out-local.mkv"));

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
    try printArgv(a, try media.muxArgs(a, src, "enc.mka", .second_input, pr.tracks, adds, prof, .mkv, "out-remote.mkv"));
}

test {
    std.testing.refAllDecls(@import("sys.zig"));
    std.testing.refAllDecls(@import("loop.zig"));
    std.testing.refAllDecls(@import("db.zig"));
    std.testing.refAllDecls(@import("media.zig"));
    std.testing.refAllDecls(@import("proc.zig"));
    std.testing.refAllDecls(@import("http.zig"));
    std.testing.refAllDecls(@import("ds.zig"));
    std.testing.refAllDecls(@import("store.zig"));
    std.testing.refAllDecls(@import("arr.zig"));
    std.testing.refAllDecls(@import("hclient.zig"));
    std.testing.refAllDecls(@import("mserver.zig"));
    std.testing.refAllDecls(@import("auth.zig"));
    std.testing.refAllDecls(@import("login.zig"));
    std.testing.refAllDecls(@import("proto.zig"));
    std.testing.refAllDecls(@import("peer.zig"));
    std.testing.refAllDecls(@import("loop.zig").Loop);
    std.testing.refAllDecls(@import("proc.zig").Proc);
    std.testing.refAllDecls(@import("http.zig").Conn);
    std.testing.refAllDecls(@import("http.zig").Server);
    std.testing.refAllDecls(@import("store.zig").Store);
    std.testing.refAllDecls(@import("db.zig").Db);
    std.testing.refAllDecls(@import("db.zig").Stmt);
    std.testing.refAllDecls(@import("peer.zig").Peer);
    std.testing.refAllDecls(@import("worker.zig").Slot);
    std.testing.refAllDecls(@import("jobs.zig").Runner);
    std.testing.refAllDecls(@import("jobs.zig").Run);
    std.testing.refAllDecls(@import("app.zig").App);
}
