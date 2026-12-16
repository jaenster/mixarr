// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Tiny async HTTP/1.1 client (plain http, for *arr APIs on the LAN). One request per connection.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");

/// status 0 means a network-level failure; `body` then holds the reason.
pub const Callback = *const fn (ctx: *anyopaque, status: u16, body: []const u8) void;

pub const Url = struct { host: []const u8, port: u16, base: []const u8 };

pub fn parseUrl(url: []const u8) !Url {
    const rest = if (std.mem.startsWith(u8, url, "http://")) url[7..] else if (std.mem.startsWith(u8, url, "https://")) return error.HttpsUnsupported else url;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const hostport = rest[0..slash];
    const base = std.mem.trimEnd(u8, rest[slash..], "/");
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
        return .{ .host = hostport[0..c], .port = try std.fmt.parseInt(u16, hostport[c + 1 ..], 10), .base = base };
    }
    return .{ .host = hostport, .port = 80, .base = base };
}

const Req = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    w: lp.Watch,
    timer: lp.Watch,
    connected: bool = false,
    out: []u8,
    out_off: usize = 0,
    in: std.ArrayList(u8) = .empty,
    ctx: *anyopaque,
    cb: Callback,
    done: bool = false,

    fn onSock(w: *lp.Watch, ev: u32) void {
        const r: *Req = @fieldParentPtr("w", w);
        if (!r.connected) {
            if (!sys.connectResult(w.fd)) return r.finish(0, "connection refused");
            r.connected = true;
        }
        if (ev & lp.OUT != 0 and r.out_off < r.out.len) {
            while (r.out_off < r.out.len) {
                r.out_off += sys.send(w.fd, r.out[r.out_off..]) catch |e| switch (e) {
                    error.WouldBlock => return,
                    else => return r.finish(0, "send failed"),
                };
            }
            r.loop.mod(w, lp.IN | lp.RDHUP);
        }
        if (ev & (lp.IN | lp.HUP | lp.RDHUP | lp.ERR) == 0) return;
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = sys.read(w.fd, &buf) catch |e| switch (e) {
                error.WouldBlock => return,
                else => return r.finish(0, "read failed"),
            };
            if (n == 0) return r.complete();
            r.in.appendSlice(r.gpa, buf[0..n]) catch return r.finish(0, "out of memory");
            if (r.in.items.len > 256 * 1024 * 1024) return r.finish(0, "response too large");
        }
    }

    fn onTimer(w: *lp.Watch, _: u32) void {
        const r: *Req = @fieldParentPtr("timer", w);
        r.finish(0, "timed out");
    }

    fn complete(r: *Req) void {
        const resp = parseResponse(r.gpa, r.in.items) catch return r.finish(0, "bad response");
        defer r.gpa.free(resp.body);
        r.finish(resp.status, resp.body);
    }

    fn finish(r: *Req, status: u16, body: []const u8) void {
        if (r.done) return;
        r.done = true;
        r.loop.remove(&r.w);
        r.loop.remove(&r.timer);
        r.cb(r.ctx, status, body);
        r.loop.deferFree(r, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const r: *Req = @ptrCast(@alignCast(ctx));
        r.gpa.free(r.out);
        r.in.deinit(r.gpa);
        r.gpa.destroy(r);
    }
};

/// Request authenticated with Sonarr/Radarr's X-Api-Key header.
pub fn request(loop: *lp.Loop, gpa: std.mem.Allocator, method: []const u8, url: []const u8, path: []const u8, api_key: []const u8, body: ?[]const u8, timeout_s: i64, ctx: *anyopaque, cb: Callback) void {
    requestAuth(loop, gpa, method, url, path, "X-Api-Key", api_key, body, timeout_s, ctx, cb);
}

/// Request with a custom auth header (X-Emby-Token, X-Plex-Token, ...).
pub fn requestAuth(loop: *lp.Loop, gpa: std.mem.Allocator, method: []const u8, url: []const u8, path: []const u8, auth_header: []const u8, token: []const u8, body: ?[]const u8, timeout_s: i64, ctx: *anyopaque, cb: Callback) void {
    start(loop, gpa, method, url, path, auth_header, token, body, timeout_s, ctx, cb) catch |e| cb(ctx, 0, @errorName(e));
}

fn start(loop: *lp.Loop, gpa: std.mem.Allocator, method: []const u8, url: []const u8, path: []const u8, auth_header: []const u8, token: []const u8, body: ?[]const u8, timeout_s: i64, ctx: *anyopaque, cb: Callback) !void {
    const u = try parseUrl(url);
    const b = body orelse "";
    const out = try std.fmt.allocPrint(gpa, "{s} {s}{s} HTTP/1.1\r\nHost: {s}\r\n{s}: {s}\r\nAccept: application/json\r\nConnection: close\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{
        method, u.base, path, u.host, auth_header, token, if (body != null) "Content-Type: application/json\r\n" else "", b.len, b,
    });
    errdefer gpa.free(out);
    const fd = try sys.connectStart(u.host, u.port);
    errdefer sys.close(fd);
    const tfd = try sys.timerOnce(timeout_s);
    errdefer sys.close(tfd);
    const r = try gpa.create(Req);
    r.* = .{ .loop = loop, .gpa = gpa, .w = .{ .fd = fd, .cb = Req.onSock }, .timer = .{ .fd = tfd, .cb = Req.onTimer }, .out = out, .ctx = ctx, .cb = cb };
    try loop.add(&r.w, lp.OUT | lp.IN | lp.RDHUP);
    try loop.add(&r.timer, lp.IN);
}

const Response = struct { status: u16, body: []u8 };

/// Parse a full response read until EOF; handles chunked and Content-Length bodies.
pub fn parseResponse(gpa: std.mem.Allocator, raw: []const u8) !Response {
    const he = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.Bad;
    const head = raw[0..he];
    var body = raw[he + 4 ..];
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.")) return error.Bad;
    const status = try std.fmt.parseInt(u16, head[9..12], 10);
    var chunked = false;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |l| {
        const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const k = std.mem.trim(u8, l[0..c], " ");
        const v = std.mem.trim(u8, l[c + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") and std.ascii.findIgnoreCase(v, "chunked") != null) chunked = true;
        if (std.ascii.eqlIgnoreCase(k, "content-length")) {
            const n = std.fmt.parseInt(usize, v, 10) catch body.len;
            body = body[0..@min(n, body.len)];
        }
    }
    if (!chunked) return .{ .status = status, .body = try gpa.dupe(u8, body) };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = body;
    while (true) {
        const le = std.mem.indexOf(u8, rest, "\r\n") orelse break;
        const size_s = std.mem.trim(u8, rest[0..le], " ");
        const semi = std.mem.indexOfScalar(u8, size_s, ';') orelse size_s.len;
        const size = std.fmt.parseInt(usize, size_s[0..semi], 16) catch break;
        if (size == 0) break;
        rest = rest[le + 2 ..];
        if (rest.len < size) {
            try out.appendSlice(gpa, rest);
            break;
        }
        try out.appendSlice(gpa, rest[0..size]);
        rest = rest[@min(size + 2, rest.len)..];
    }
    return .{ .status = status, .body = try out.toOwnedSlice(gpa) };
}

test "parse url and response" {
    const u = try parseUrl("http://radarr:7878/radarr/");
    try std.testing.expectEqualStrings("radarr", u.host);
    try std.testing.expectEqual(@as(u16, 7878), u.port);
    try std.testing.expectEqualStrings("/radarr", u.base);
    const gpa = std.testing.allocator;
    const r = try parseResponse(gpa, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n[1,2\r\n2\r\n,3\r\n1\r\n]\r\n0\r\n\r\n");
    defer gpa.free(r.body);
    try std.testing.expectEqualStrings("[1,2,3]", r.body);
    const r2 = try parseResponse(gpa, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\nno");
    defer gpa.free(r2.body);
    try std.testing.expectEqual(@as(u16, 401), r2.status);
}
