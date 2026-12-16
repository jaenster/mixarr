// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Media servers (Emby, Jellyfin, Plex): after Mixarr replaced a file, ask the server to
//! rescan exactly that file so the added track shows up without a full library scan.

const std = @import("std");
const lp = @import("loop.zig");
const hclient = @import("hclient.zig");
const store = @import("store.zig");

const A = std.mem.Allocator;
const log = std.log.scoped(.mserver);

pub const kinds = [_][]const u8{ "emby", "jellyfin", "plex" };

/// Translate a path as Mixarr sees it to the server's view, using the longest matching
/// "from=to" line. Unmapped paths are returned unchanged.
pub fn mapPath(a: A, map: []const u8, path: []const u8) ![]const u8 {
    var best_from: []const u8 = "";
    var best_to: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, map, "\r\n");
    while (it.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const from = std.mem.trimEnd(u8, std.mem.trim(u8, line[0..eq], " "), "/");
        const to = std.mem.trimEnd(u8, std.mem.trim(u8, line[eq + 1 ..], " "), "/");
        if (from.len == 0 or from.len <= best_from.len) continue;
        if (!std.mem.startsWith(u8, path, from)) continue;
        if (path.len > from.len and path[from.len] != '/') continue;
        best_from = from;
        best_to = to;
    }
    if (best_from.len == 0) return path;
    return std.mem.concat(a, u8, &.{ best_to, path[best_from.len..] });
}

fn authHeader(kind: []const u8) []const u8 {
    return if (std.mem.eql(u8, kind, "plex")) "X-Plex-Token" else "X-Emby-Token";
}

fn isPlex(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "plex");
}

/// Path prefix of the HTTP API: Emby serves under /emby, Jellyfin and Plex at the root.
fn apiBase(kind: []const u8) []const u8 {
    return if (std.mem.eql(u8, kind, "emby")) "/emby" else "";
}

pub const Done = *const fn (ctx: *anyopaque, server_id: i64, ok: bool, msg: []const u8) void;

/// Owns copies of everything a request chain needs; freed when the chain ends.
const Call = struct {
    loop: *lp.Loop,
    gpa: A,
    arena: std.heap.ArenaAllocator,
    srv: store.Store.Server,
    path: []const u8,
    ctx: *anyopaque,
    done: Done,

    fn create(loop: *lp.Loop, gpa: A, srv: store.Store.Server, path: []const u8, ctx: *anyopaque, done: Done) !*Call {
        const c = try gpa.create(Call);
        c.* = .{ .loop = loop, .gpa = gpa, .arena = .init(gpa), .srv = undefined, .path = "", .ctx = ctx, .done = done };
        const a = c.arena.allocator();
        c.srv = .{ .id = srv.id, .kind = try a.dupe(u8, srv.kind), .name = try a.dupe(u8, srv.name), .url = try a.dupe(u8, srv.url), .token = try a.dupe(u8, srv.token), .path_map = "" };
        c.path = try mapPath(a, srv.path_map, path);
        return c;
    }

    fn finish(c: *Call, ok: bool, msg: []const u8) void {
        c.done(c.ctx, c.srv.id, ok, msg);
        c.arena.deinit();
        c.gpa.destroy(c);
    }

    fn get(c: *Call, method: []const u8, path: []const u8, body: ?[]const u8, cb: hclient.Callback) void {
        hclient.requestAuth(c.loop, c.gpa, method, c.srv.url, path, authHeader(c.srv.kind), c.srv.token, body, 30, c, cb);
    }
};

// ---------------------------------------------------------------- test

pub fn testServer(loop: *lp.Loop, gpa: A, srv: store.Store.Server, ctx: *anyopaque, done: Done) void {
    const c = Call.create(loop, gpa, srv, "", ctx, done) catch return done(ctx, srv.id, false, "out of memory");
    const a = c.arena.allocator();
    const path = if (isPlex(srv.kind)) "/identity" else std.fmt.allocPrint(a, "{s}/System/Info", .{apiBase(srv.kind)}) catch return c.finish(false, "oom");
    c.get("GET", path, null, onTested);
}

fn onTested(ctx: *anyopaque, status: u16, body: []const u8) void {
    const c: *Call = @ptrCast(@alignCast(ctx));
    if (status != 200) return c.finish(false, statusText(c, status, body));
    const a = c.arena.allocator();
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return c.finish(true, "Connected");
    const root = if (isPlex(c.srv.kind)) field(v, "MediaContainer") else v;
    const name = str(root, if (isPlex(c.srv.kind)) "machineIdentifier" else "ServerName");
    const ver = str(root, if (isPlex(c.srv.kind)) "version" else "Version");
    c.finish(true, std.fmt.allocPrint(a, "Connected: {s} {s}", .{ name, ver }) catch "Connected");
}

// ---------------------------------------------------------------- rescan

/// Ask the server to rescan `path` (as Mixarr sees it).
pub fn rescanFile(loop: *lp.Loop, gpa: A, srv: store.Store.Server, path: []const u8, ctx: *anyopaque, done: Done) void {
    const c = Call.create(loop, gpa, srv, path, ctx, done) catch return done(ctx, srv.id, false, "out of memory");
    const a = c.arena.allocator();
    if (isPlex(srv.kind)) {
        // Plex scans per library section: find the section holding the file first.
        return c.get("GET", "/library/sections", null, onPlexSections);
    }
    // Emby/Jellyfin: find the item by its exact path and refresh it, which re-probes the
    // streams. "Library/Media/Updated" alone is accepted but does not reliably re-probe.
    const p = std.fmt.allocPrint(a, "{s}/Items?Recursive=true&Fields=Path&Path={s}", .{ apiBase(srv.kind), urlEncode(a, c.path) }) catch return c.finish(false, "oom");
    c.get("GET", p, null, onItemFound);
}

fn onItemFound(ctx: *anyopaque, status: u16, body: []const u8) void {
    const c: *Call = @ptrCast(@alignCast(ctx));
    const a = c.arena.allocator();
    const id: ?[]const u8 = blk: {
        if (status != 200) break :blk null;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch break :blk null;
        const items = field(v, "Items");
        if (items != .array or items.array.items.len != 1) break :blk null;
        const f = field(items.array.items[0], "Id");
        break :blk if (f == .string) f.string else null;
    };
    if (id) |item| {
        const p = std.fmt.allocPrint(a, "{s}/Items/{s}/Refresh", .{ apiBase(c.srv.kind), item }) catch return c.finish(false, "oom");
        log.info("{s}: refreshing item {s}", .{ c.srv.name, item });
        return c.get("POST", p, null, onRescanned);
    }
    // Not found as exactly one item (new file, or the server cannot filter by path): report the change instead.
    log.info("{s}: no single item for this path, reporting a file change", .{c.srv.name});
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(.{ .Updates = &[_]struct { Path: []const u8, UpdateType: []const u8 }{.{ .Path = c.path, .UpdateType = "Modified" }} }, .{}, &out.writer) catch return c.finish(false, "oom");
    const p = std.fmt.allocPrint(a, "{s}/Library/Media/Updated", .{apiBase(c.srv.kind)}) catch return c.finish(false, "oom");
    c.get("POST", p, out.written(), onRescanned);
}

fn urlEncode(a: A, s: []const u8) []const u8 {
    var q: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.') q.append(a, ch) catch {} else q.print(a, "%{X:0>2}", .{ch}) catch {};
    }
    return q.items;
}

fn onPlexSections(ctx: *anyopaque, status: u16, body: []const u8) void {
    const c: *Call = @ptrCast(@alignCast(ctx));
    if (status != 200) return c.finish(false, statusText(c, status, body));
    const a = c.arena.allocator();
    const key = plexSectionFor(a, body, c.path) catch null orelse return c.finish(false, "no Plex library contains this path (check the path mapping)");
    const dir = std.fs.path.dirname(c.path) orelse c.path;
    const p = std.fmt.allocPrint(a, "/library/sections/{s}/refresh?path={s}", .{ key, urlEncode(a, dir) }) catch return c.finish(false, "oom");
    c.get("GET", p, null, onRescanned);
}

/// Section key whose location is the longest prefix of `path`.
fn plexSectionFor(a: A, body: []const u8, path: []const u8) !?[]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const dirs = field(field(v, "MediaContainer"), "Directory");
    if (dirs != .array) return null;
    var best: ?[]const u8 = null;
    var best_len: usize = 0;
    for (dirs.array.items) |d| {
        const locs = field(d, "Location");
        if (locs != .array) continue;
        for (locs.array.items) |l| {
            const lp_ = std.mem.trimEnd(u8, str(l, "path"), "/");
            if (lp_.len == 0 or lp_.len <= best_len or !std.mem.startsWith(u8, path, lp_)) continue;
            if (path.len > lp_.len and path[lp_.len] != '/') continue;
            best = str(d, "key");
            best_len = lp_.len;
        }
    }
    return best;
}

fn onRescanned(ctx: *anyopaque, status: u16, body: []const u8) void {
    const c: *Call = @ptrCast(@alignCast(ctx));
    if (status >= 200 and status < 300) return c.finish(true, c.path);
    c.finish(false, statusText(c, status, body));
}

fn statusText(c: *Call, status: u16, body: []const u8) []const u8 {
    const a = c.arena.allocator();
    if (status == 401 or status == 403) return "unauthorized: check the API key / token";
    if (status == 0) return std.fmt.allocPrint(a, "cannot connect: {s}", .{body}) catch "cannot connect";
    return std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ status, body[0..@min(body.len, 120)] }) catch "error";
}

fn field(v: std.json.Value, k: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(k) orelse .null;
}

fn str(v: std.json.Value, k: []const u8) []const u8 {
    const f = field(v, k);
    return if (f == .string) f.string else "";
}

test "path mapping and plex section lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = "/movies=/data/movies\n/movies-4k=/data/movies-4k\n/tv = /data/series/\n";
    try std.testing.expectEqualStrings("/data/movies/X/x.mkv", try mapPath(a, map, "/movies/X/x.mkv"));
    try std.testing.expectEqualStrings("/data/movies-4k/X/x.mkv", try mapPath(a, map, "/movies-4k/X/x.mkv"));
    try std.testing.expectEqualStrings("/data/series/S/e.mkv", try mapPath(a, map, "/tv/S/e.mkv"));
    try std.testing.expectEqualStrings("/other/x.mkv", try mapPath(a, map, "/other/x.mkv"));
    const sections =
        \\{"MediaContainer":{"Directory":[{"key":"1","Location":[{"path":"/data/movies"}]},{"key":"2","Location":[{"path":"/data/movies-4k"},{"path":"/x"}]}]}}
    ;
    try std.testing.expectEqualStrings("2", (try plexSectionFor(a, sections, "/data/movies-4k/A/a.mkv")).?);
    try std.testing.expectEqualStrings("1", (try plexSectionFor(a, sections, "/data/movies/A/a.mkv")).?);
    try std.testing.expect((try plexSectionFor(a, sections, "/data/moviesX/a.mkv")) == null);
    try std.testing.expectEqualStrings("/a%20b/%5BX%5D.mkv", urlEncode(a, "/a b/[X].mkv"));
}
